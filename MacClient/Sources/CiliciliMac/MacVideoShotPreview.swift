import AppKit
import CoreGraphics
import SwiftUI

/// Right-column Inspector panels for Mac non-fullscreen video detail.
/// Replaces cramped text-only `.popover` lists with a full-height rich thumbnail inspector
/// that never obscures the left 16:9 video player.
nonisolated enum MacRightInspectorPanel: String, CaseIterable, Identifiable, Equatable, Sendable {
    case comments = "评论"
    case chapters = "章节"
    case episodes = "选集"

    var id: String { rawValue }
}

/// Deterministic state machine for Mac right-column Inspector transitions.
nonisolated struct MacRightInspectorStateMachine: Equatable, Sendable {
    private(set) var activePanel: MacRightInspectorPanel = .comments

    static func availablePanels(hasChapters: Bool, hasEpisodes: Bool) -> [MacRightInspectorPanel] {
        var result: [MacRightInspectorPanel] = [.comments]
        if hasChapters { result.append(.chapters) }
        if hasEpisodes { result.append(.episodes) }
        return result
    }

    mutating func select(_ panel: MacRightInspectorPanel, hasChapters: Bool, hasEpisodes: Bool) {
        let available = Self.availablePanels(hasChapters: hasChapters, hasEpisodes: hasEpisodes)
        guard available.contains(panel) else {
            activePanel = .comments
            return
        }
        activePanel = panel
    }

    mutating func toggle(_ panel: MacRightInspectorPanel, hasChapters: Bool, hasEpisodes: Bool) {
        if activePanel == panel {
            activePanel = .comments
        } else {
            select(panel, hasChapters: hasChapters, hasEpisodes: hasEpisodes)
        }
    }

    mutating func returnToComments() {
        activePanel = .comments
    }

    /// Handles explicit Comments triggers (shortcut, fullscreen shelf "评论", detail tab).
    /// Always returns the inspector to `.comments`; returns `true` when the comments pane
    /// should remain open (either newly opened or returned from `.chapters`/`.episodes`),
    /// and `false` only when toggling off an already-active Comments view.
    mutating func handleCommentsShortcut(isCurrentlyShowingComments: Bool) -> Bool {
        if activePanel != .comments {
            activePanel = .comments
            return true
        }
        return !isCurrentlyShowingComments
    }

    mutating func reconcile(hasChapters: Bool, hasEpisodes: Bool) {
        let available = Self.availablePanels(hasChapters: hasChapters, hasEpisodes: hasEpisodes)
        if !available.contains(activePanel) {
            activePanel = .comments
        }
    }

    mutating func resetForNewVideo() {
        activePanel = .comments
    }
}

struct MacSeekPreviewState: Equatable {
    enum Mode: Equatable {
        case hover
        case scrub
    }
    let mode: Mode
    let progress: Double
    let duration: TimeInterval
    let image: NSImage?
    let aspectRatio: CGFloat?
    let isLoading: Bool

    var currentTime: TimeInterval { min(max(progress, 0), 1) * duration }

    static func == (lhs: MacSeekPreviewState, rhs: MacSeekPreviewState) -> Bool {
        lhs.mode == rhs.mode
            && abs(lhs.progress - rhs.progress) < 0.0001
            && abs(lhs.duration - rhs.duration) < 0.001
            && lhs.image === rhs.image
            && lhs.aspectRatio == rhs.aspectRatio
            && lhs.isLoading == rhs.isLoading
    }
}

/// Cross-platform `VideoShot` metadata + `CGImage` sprite cache/cropper adapted for macOS AppKit.
/// Shares `VideoShotMetadata`, `VideoShotTile`, `SharedVideoShotSpriteCropper`, and
/// `PlayerChapterThumbnailResolution` with iOS/iPadOS with zero business-logic duplication.
@MainActor final class MacVideoShotPreviewStore: ObservableObject {
    @Published private(set) var presentation: MacSeekPreviewState?

    private enum MetadataState {
        case idle
        case loading
        case ready(VideoShotMetadata)
        case unavailable
    }

    private let maxCachedSprites = 6
    private let maxCachedFrames = 32
    private var metadataContext: PlayerSeekPreviewContext?
    private var metadataState: MetadataState = .idle
    private var metadataTask: Task<Void, Never>?
    private var metadataGeneration: UInt64 = 0

    private var spriteCache: [URL: CGImage] = [:]
    private var spriteCacheOrder: [URL] = []
    private var spriteTasks: [URL: Task<CGImage?, Never>] = [:]
    private var frameCache: [VideoShotTile: NSImage] = [:]
    private var frameCacheOrder: [VideoShotTile] = []

    private var activeMode: MacSeekPreviewState.Mode?
    private var activeProgress: Double = 0
    private var activeDuration: TimeInterval = 0
    private var activeTile: VideoShotTile?
    private var activeImage: NSImage?
    private var imageTask: Task<Void, Never>?
    private var imageGeneration: UInt64 = 0
    private var loadingSpriteURL: URL?

    deinit {
        metadataTask?.cancel()
        imageTask?.cancel()
        spriteTasks.values.forEach { $0.cancel() }
    }

    func reset() {
        metadataGeneration &+= 1
        metadataTask?.cancel()
        metadataTask = nil
        imageGeneration &+= 1
        imageTask?.cancel()
        imageTask = nil
        spriteTasks.values.forEach { $0.cancel() }
        spriteTasks.removeAll()
        loadingSpriteURL = nil
        metadataContext = nil
        metadataState = .idle
        activeMode = nil
        activeProgress = 0
        activeDuration = 0
        activeTile = nil
        activeImage = nil
        presentation = nil
        spriteCache.removeAll()
        spriteCacheOrder.removeAll()
        frameCache.removeAll()
        frameCacheOrder.removeAll()
    }

    func beginScrub(
        bvid: String?, cid: Int?, progress: Double, duration: TimeInterval, catalog: DesktopCatalog
    ) {
        updateInteractive(mode: .scrub, bvid: bvid, cid: cid, progress: progress, duration: duration, catalog: catalog)
    }

    func updateScrub(
        bvid: String?, cid: Int?, progress: Double, duration: TimeInterval, catalog: DesktopCatalog
    ) {
        updateInteractive(mode: .scrub, bvid: bvid, cid: cid, progress: progress, duration: duration, catalog: catalog)
    }

    func endScrub() {
        guard activeMode == .scrub else { return }
        clearInteractivePresentation()
    }

    func updateHover(
        bvid: String?, cid: Int?, progress: Double, duration: TimeInterval, catalog: DesktopCatalog
    ) {
        // Active scrubbing takes precedence over passive pointer hover.
        guard activeMode != .scrub else { return }
        updateInteractive(mode: .hover, bvid: bvid, cid: cid, progress: progress, duration: duration, catalog: catalog)
    }

    func endHover() {
        guard activeMode == .hover else { return }
        clearInteractivePresentation()
    }

    /// Loads a 16:9 chapter thumbnail prioritizing official `chapter.imgURL`,
    /// falling back to the shared `videoshot` sprite crop at `chapter.start`.
    func chapterThumbnail(
        chapter: VideoChapterTimeline.Chapter,
        bvid: String,
        cid: Int,
        catalog: DesktopCatalog
    ) async -> NSImage? {
        let context = PlayerSeekPreviewContext(bvid: bvid, cid: cid)
        let resolution = PlayerChapterThumbnailResolution.resolve(
            chapter: chapter, hasVideoShotContext: context != nil)
        switch resolution {
        case .officialURL(let url):
            if let cgImage = try? await MacPublicImageStore.image(at: url, limit: 360), !Task.isCancelled {
                return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            }
            guard !Task.isCancelled, let context else { return nil }
            return await loadVideoShotFrame(context: context, time: chapter.start, catalog: catalog)
        case .videoShot(let time):
            guard let context else { return nil }
            return await loadVideoShotFrame(context: context, time: time, catalog: catalog)
        case .none:
            return nil
        }
    }

    private func updateInteractive(
        mode: MacSeekPreviewState.Mode,
        bvid: String?,
        cid: Int?,
        progress: Double,
        duration: TimeInterval,
        catalog: DesktopCatalog
    ) {
        guard duration.isFinite, duration > 0, progress.isFinite else {
            clearInteractivePresentation()
            return
        }
        let clamped = min(max(progress, 0), 1)
        let context = bvid.flatMap { PlayerSeekPreviewContext(bvid: $0, cid: cid) }
        if let context {
            ensureContext(context)
            if case .idle = metadataState {
                startMetadataLoad(context: context, catalog: catalog)
            }
        }
        activeMode = mode
        activeProgress = clamped
        activeDuration = duration

        if let context, context == metadataContext, case .ready(let metadata) = metadataState,
           let nextTile = metadata.tile(for: clamped * duration)
        {
            if nextTile != activeTile {
                activeTile = nextTile
                if let cached = frameCache[nextTile] {
                    activeImage = cached
                } else {
                    activeImage = nil
                    loadSpriteFrame(for: nextTile, context: context)
                }
            }
        } else {
            activeTile = nil
            activeImage = nil
        }
        publishPresentation()
    }

    private func clearInteractivePresentation() {
        activeMode = nil
        activeTile = nil
        activeImage = nil
        imageGeneration &+= 1
        imageTask?.cancel()
        imageTask = nil
        loadingSpriteURL = nil
        presentation = nil
    }

    private func ensureContext(_ context: PlayerSeekPreviewContext) {
        guard metadataContext != context else { return }
        metadataGeneration &+= 1
        metadataTask?.cancel()
        metadataTask = nil
        imageGeneration &+= 1
        imageTask?.cancel()
        imageTask = nil
        spriteTasks.values.forEach { $0.cancel() }
        spriteTasks.removeAll()
        loadingSpriteURL = nil
        metadataContext = context
        metadataState = .idle
        activeTile = nil
        activeImage = nil
        spriteCache.removeAll()
        spriteCacheOrder.removeAll()
        frameCache.removeAll()
        frameCacheOrder.removeAll()
    }

    private func startMetadataLoad(context: PlayerSeekPreviewContext, catalog: DesktopCatalog) {
        metadataGeneration &+= 1
        let generation = metadataGeneration
        metadataState = .loading
        let auth = catalog.snapshot(BiliRequestAccountUse.commentWeb.purpose)
        let scope = PlaybackCDNRouteHealthScope.current()
        metadataTask = Task { @MainActor [weak self] in
            do {
                let metadata = try await catalog.fetchVideoShot(
                    bvid: context.bvid, cid: context.cid, auth: auth, scope: scope)
                guard let self, !Task.isCancelled, self.metadataGeneration == generation,
                      self.metadataContext == context else { return }
                self.metadataTask = nil
                self.metadataState = metadata.isUsable ? .ready(metadata) : .unavailable
                self.refreshTileAfterMetadataReady(context: context)
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.metadataGeneration == generation, self.metadataContext == context else { return }
                self.metadataTask = nil
                self.metadataState = .unavailable
                self.publishPresentation()
            }
        }
    }

    private func refreshTileAfterMetadataReady(context: PlayerSeekPreviewContext) {
        guard activeMode != nil, activeDuration > 0, context == metadataContext else { return }
        if case .ready(let metadata) = metadataState,
           let tile = metadata.tile(for: activeProgress * activeDuration)
        {
            activeTile = tile
            if let cached = frameCache[tile] {
                activeImage = cached
            } else {
                activeImage = nil
                loadSpriteFrame(for: tile, context: context)
            }
        }
        publishPresentation()
    }

    private func loadSpriteFrame(for tile: VideoShotTile, context: PlayerSeekPreviewContext) {
        if let cachedSprite = spriteCache[tile.sourceURL] {
            cropAndApply(sprite: cachedSprite, tile: tile, context: context)
            return
        }
        if imageTask != nil, loadingSpriteURL == tile.sourceURL { return }
        imageGeneration &+= 1
        let generation = imageGeneration
        imageTask?.cancel()
        loadingSpriteURL = tile.sourceURL
        imageTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let sprite = await self.fetchSpriteCoalesced(url: tile.sourceURL, context: context)
            guard !Task.isCancelled, self.imageGeneration == generation,
                  self.metadataContext == context else { return }
            self.loadingSpriteURL = nil
            self.imageTask = nil
            guard let sprite else {
                self.publishPresentation()
                return
            }
            if let currentTile = self.activeTile, currentTile.sourceURL == tile.sourceURL {
                self.cropAndApply(sprite: sprite, tile: currentTile, context: context)
            }
        }
    }

    private func fetchSpriteCoalesced(url: URL, context: PlayerSeekPreviewContext) async -> CGImage? {
        if let cached = spriteCache[url] { return cached }
        if let existing = spriteTasks[url] {
            return await existing.value
        }
        let task = Task<CGImage?, Never> { @MainActor [weak self] in
            let fetched = try? await MacPublicImageStore.fullImage(at: url)
            guard let self else { return fetched }
            if self.metadataContext == context, let fetched {
                self.cacheSprite(fetched, for: url)
            }
            return fetched
        }
        spriteTasks[url] = task
        let result = await task.value
        if spriteTasks[url] == task {
            spriteTasks[url] = nil
        }
        return result
    }

    private func cropAndApply(sprite: CGImage, tile: VideoShotTile, context: PlayerSeekPreviewContext) {
        guard let cropped = SharedVideoShotSpriteCropper.crop(sprite: sprite, tile: tile) else {
            publishPresentation()
            return
        }
        let image = NSImage(cgImage: cropped, size: NSSize(width: cropped.width, height: cropped.height))
        cacheFrame(image, for: tile)
        if metadataContext == context, activeTile == tile {
            activeImage = image
            publishPresentation()
        }
    }

    private func loadVideoShotFrame(
        context: PlayerSeekPreviewContext, time: TimeInterval, catalog: DesktopCatalog
    ) async -> NSImage? {
        guard !Task.isCancelled, time.isFinite, time >= 0 else { return nil }
        ensureContext(context)
        if case .idle = metadataState {
            startMetadataLoad(context: context, catalog: catalog)
        }
        if metadataContext == context, let pending = metadataTask {
            await pending.value
        }
        guard !Task.isCancelled, metadataContext == context,
              case .ready(let metadata) = metadataState,
              let tile = metadata.tile(for: time)
        else { return nil }
        if let cached = frameCache[tile] { return cached }
        guard let sprite = await fetchSpriteCoalesced(url: tile.sourceURL, context: context),
              !Task.isCancelled, metadataContext == context else { return nil }
        guard let cropped = SharedVideoShotSpriteCropper.crop(sprite: sprite, tile: tile) else { return nil }
        let image = NSImage(cgImage: cropped, size: NSSize(width: cropped.width, height: cropped.height))
        cacheFrame(image, for: tile)
        return image
    }

    private func cacheSprite(_ image: CGImage, for url: URL) {
        spriteCache[url] = image
        spriteCacheOrder.removeAll { $0 == url }
        spriteCacheOrder.append(url)
        while spriteCacheOrder.count > maxCachedSprites {
            spriteCache[spriteCacheOrder.removeFirst()] = nil
        }
    }

    private func cacheFrame(_ image: NSImage, for tile: VideoShotTile) {
        frameCache[tile] = image
        frameCacheOrder.removeAll { $0 == tile }
        frameCacheOrder.append(tile)
        while frameCacheOrder.count > maxCachedFrames {
            frameCache[frameCacheOrder.removeFirst()] = nil
        }
    }

    private func publishPresentation() {
        guard let mode = activeMode, activeDuration > 0 else {
            presentation = nil
            return
        }
        let aspectRatio: CGFloat? = if case .ready(let metadata) = metadataState { metadata.previewAspectRatio } else { nil }
        let isLoading: Bool = switch metadataState {
        case .loading: true
        case .ready: activeTile != nil && activeImage == nil && imageTask != nil
        case .idle, .unavailable: false
        }
        presentation = MacSeekPreviewState(
            mode: mode,
            progress: activeProgress,
            duration: activeDuration,
            image: activeImage,
            aspectRatio: aspectRatio,
            isLoading: isLoading
        )
    }
}

struct MacSeekPreviewOverlay: View {
    @ObservedObject var store: MacVideoShotPreviewStore
    let chapterTimeline: VideoChapterTimeline?
    let isFullscreen: Bool
    let containerWidth: CGFloat
    let trackHorizontalInset: CGFloat
    let bottomClearance: CGFloat

    var body: some View {
        if let state = store.presentation {
            let placement = PlayerSeekPreviewLayoutGeometry.resolve(
                containerWidth: containerWidth,
                progress: state.progress,
                isFullscreen: isFullscreen,
                aspectRatio: state.aspectRatio,
                trackLeadingInset: trackHorizontalInset,
                trackTrailingInset: trackHorizontalInset,
                bottomClearance: bottomClearance,
                edgePadding: isFullscreen ? 18 : 10
            )
            let chapterTitle = PlayerSeekPreviewLayoutGeometry.activeChapterTitle(
                at: state.currentTime, timeline: chapterTimeline)
            let leadingInset = max(0, placement.centerX - placement.cardWidth / 2)
            VStack(spacing: isFullscreen ? 6 : 4) {
                if let image = state.image {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: placement.previewSize.width, height: placement.previewSize.height)
                        .clipped()
                        .clipShape(RoundedRectangle(cornerRadius: isFullscreen ? 7 : 6, style: .continuous))
                } else if state.isLoading {
                    ZStack {
                        RoundedRectangle(cornerRadius: isFullscreen ? 7 : 6, style: .continuous)
                            .fill(Color.black.opacity(0.32))
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                    }
                    .frame(width: placement.previewSize.width, height: placement.previewSize.height)
                }
                Text(PlayerSeekPreviewFormatter.formattedDuration(state.currentTime))
                    .font((isFullscreen ? Font.footnote : Font.caption).weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if let chapterTitle, !chapterTitle.isEmpty {
                    Text(chapterTitle)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.white.opacity(0.90))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: placement.previewSize.width)
                }
            }
            .padding(.horizontal, isFullscreen ? PlayerSeekPreviewLayoutGeometry.fullscreenHorizontalPadding : PlayerSeekPreviewLayoutGeometry.compactHorizontalPadding)
            .padding(.vertical, isFullscreen ? 8 : 6)
            .background {
                RoundedRectangle(cornerRadius: isFullscreen ? 12 : 10, style: .continuous)
                    .fill(.black.opacity(0.76))
                    .overlay {
                        RoundedRectangle(cornerRadius: isFullscreen ? 12 : 10, style: .continuous)
                            .strokeBorder(.white.opacity(0.18), lineWidth: 0.75)
                    }
            }
            .shadow(color: .black.opacity(0.36), radius: 10, y: 4)
            .padding(.leading, leadingInset)
            .padding(.bottom, placement.bottomOffset)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            .allowsHitTesting(false)
            .accessibilityIdentifier("ui.mac.player.seekPreview")
        }
    }
}

struct MacChapterThumbnailView: View {
    private struct RequestKey: Hashable {
        let bvid: String
        let cid: Int
        let start: TimeInterval
        let imgURL: String?
    }
    let chapter: VideoChapterTimeline.Chapter
    let bvid: String
    let cid: Int
    let catalog: DesktopCatalog
    let store: MacVideoShotPreviewStore
    @State private var image: NSImage?
    @State private var loadedKey: RequestKey?

    private var requestKey: RequestKey {
        RequestKey(bvid: bvid, cid: cid, start: chapter.start, imgURL: chapter.imgURL)
    }

    var body: some View {
        ZStack {
            Rectangle().fill(Color.secondary.opacity(0.18))
            Image(systemName: "play.rectangle")
                .font(.caption)
                .foregroundStyle(.secondary.opacity(0.7))
            if let image, loadedKey == requestKey {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            }
        }
        .task(id: requestKey) {
            image = nil
            loadedKey = nil
            let fetched = await store.chapterThumbnail(
                chapter: chapter, bvid: bvid, cid: cid, catalog: catalog)
            guard !Task.isCancelled else { return }
            image = fetched
            loadedKey = requestKey
        }
        .accessibilityHidden(true)
    }
}

/// Right-column Inspector switcher on Mac non-fullscreen detail view.
/// Smoothly toggles between Comments, Chapters (with 16:9 thumbnails), and Episodes/Parts/Collection
/// (with `firstFrame` / cover 16:9 thumbnails) while keeping the left 16:9 video player untouched.
struct MacRightInspectorView<CommentsContent: View>: View {
    @ObservedObject var state: WindowState
    @Binding var inspectorState: MacRightInspectorStateMachine
    let split: Bool
    @ViewBuilder let commentsContent: () -> CommentsContent

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var searchQuery = ""
    @State private var isReverseOrder = false
    @State private var locateTrigger = 0

    private var chapters: [VideoChapterTimeline.Chapter] {
        state.chapterTimeline?.chapters ?? []
    }

    private var pages: [VideoPage] {
        MacEpisodeListSelection.multiPageItems(from: state.currentDetail?.pages)
    }

    private var collectionEntries: [MacEpisodeListSelection.CollectionEntry] {
        state.currentDetail?.ugcSeason.map { MacEpisodeListSelection.playableCollectionEntries(from: $0) } ?? []
    }

    private var pgcEpisodes: [VideoItem] {
        state.currentDetail?.pgcEpisodes ?? []
    }

    private var hasChapters: Bool { !chapters.isEmpty }
    private var hasEpisodes: Bool {
        pgcEpisodes.count > 1 || collectionEntries.count > 1 || !pages.isEmpty
    }

    private var availablePanels: [MacRightInspectorPanel] {
        MacRightInspectorStateMachine.availablePanels(hasChapters: hasChapters, hasEpisodes: hasEpisodes)
    }

    private var episodesPanelTitle: String {
        if pgcEpisodes.count > 1 { return "分集" }
        if collectionEntries.count > 1 { return "合集" }
        if !pages.isEmpty { return "分P" }
        return "选集"
    }

    private var accentColor: Color { Color.macDetailAccent(for: colorScheme) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if availablePanels.count > 1 {
                inspectorHeaderBar
            }
            switch inspectorState.activePanel {
            case .comments:
                commentsContent()
            case .chapters:
                chaptersInspector
            case .episodes:
                episodesInspector
            }
        }
        .onChange(of: availablePanels) { _, _ in
            inspectorState.reconcile(hasChapters: hasChapters, hasEpisodes: hasEpisodes)
        }
        .onChange(of: inspectorState.activePanel) { _, _ in
            searchQuery = ""
        }
        .accessibilityIdentifier("ui.mac.player.inspector")
    }

    private var inspectorHeaderBar: some View {
        HStack(spacing: 8) {
            Picker("右侧面板", selection: Binding(
                get: { inspectorState.activePanel },
                set: { next in
                    let update = { inspectorState.select(next, hasChapters: hasChapters, hasEpisodes: hasEpisodes) }
                    if reduceMotion { update() } else { withAnimation(.easeInOut(duration: 0.18), update) }
                }
            )) {
                ForEach(availablePanels) { panel in
                    Text(panelLabel(for: panel)).tag(panel)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityIdentifier("ui.mac.player.inspector.picker")

            if inspectorState.activePanel != .comments {
                Button {
                    let update = { inspectorState.returnToComments() }
                    if reduceMotion { update() } else { withAnimation(.easeInOut(duration: 0.18), update) }
                } label: {
                    Image(systemName: "bubble.left.and.bubble.right")
                        .font(.callout)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("返回评论")
                .accessibilityLabel("返回评论")
                .accessibilityIdentifier("ui.mac.player.inspector.backToComments")
            }
        }
    }

    private func panelLabel(for panel: MacRightInspectorPanel) -> String {
        switch panel {
        case .comments:
            return "评论"
        case .chapters:
            return "章节 (\(chapters.count))"
        case .episodes:
            let count = pgcEpisodes.count > 1 ? pgcEpisodes.count
                : (collectionEntries.count > 1 ? collectionEntries.count : pages.count)
            return "\(episodesPanelTitle) (\(count))"
        }
    }

    private var filteredChapters: [VideoChapterTimeline.Chapter] {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return chapters }
        return chapters.filter {
            $0.title.localizedStandardContains(trimmed)
                || BrowserWindow.clock($0.start).localizedStandardContains(trimmed)
        }
    }

    private var chaptersInspector: some View {
        let currentChapterID = state.chapterTimeline?.current(at: state.position)?.id
        return VStack(alignment: .leading, spacing: 8) {
            inspectorControlsRow(
                searchPlaceholder: "搜索章节",
                showsSearch: chapters.count >= 6,
                showsReverse: false,
                canLocate: currentChapterID != nil
            )
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(filteredChapters) { chapter in
                            let isCurrent = currentChapterID == chapter.id
                            Button {
                                jumpToChapter(chapter)
                            } label: {
                                HStack(alignment: .center, spacing: 10) {
                                    if let movie = state.current, let cid = state.chapterTimeline?.cid {
                                        MacChapterThumbnailView(
                                            chapter: chapter,
                                            bvid: movie.bvid,
                                            cid: cid,
                                            catalog: state.catalog,
                                            store: state.videoShotPreview
                                        )
                                        .frame(width: 96, height: 54)
                                        .clipped()
                                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                                        .overlay(alignment: .bottomTrailing) {
                                            Text(BrowserWindow.clock(chapter.start))
                                                .font(.caption2.weight(.semibold).monospacedDigit())
                                                .foregroundStyle(.white)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1.5)
                                                .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 4))
                                                .padding(3)
                                        }
                                    }
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(chapter.title)
                                            .font(.callout.weight(isCurrent ? .semibold : .regular))
                                            .foregroundStyle(isCurrent ? accentColor : .primary)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.leading)
                                        HStack(spacing: 6) {
                                            if isCurrent {
                                                Label("正在播放", systemImage: "waveform")
                                                    .font(.caption.weight(.semibold))
                                                    .foregroundStyle(accentColor)
                                            } else {
                                                let span = max(0, chapter.end - chapter.start)
                                                if span > 0 {
                                                    Text(BrowserWindow.clock(span))
                                                        .font(.caption.monospacedDigit())
                                                        .foregroundStyle(.secondary)
                                                }
                                            }
                                        }
                                    }
                                    Spacer(minLength: 0)
                                }
                                .padding(7)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    isCurrent ? accentColor.opacity(0.12) : Color.primary.opacity(0.03),
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                )
                                .overlay {
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(
                                            isCurrent ? accentColor.opacity(0.38) : Color.primary.opacity(0.06),
                                            lineWidth: isCurrent ? 1 : 0.5)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(isCurrent ? .isSelected : [])
                            .id(chapter.id)
                        }
                    }
                    .padding(.bottom, 12)
                }
                .onAppear {
                    if let currentChapterID { proxy.scrollTo(currentChapterID, anchor: .center) }
                }
                .onChange(of: locateTrigger) { _, _ in
                    if let currentChapterID {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                            proxy.scrollTo(currentChapterID, anchor: .center)
                        }
                    }
                }
            }
        }
        .accessibilityIdentifier("ui.mac.player.inspector.chapters")
    }

    private var episodesInspector: some View {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let currentMovie = state.current
        let totalCount = pgcEpisodes.count > 1 ? pgcEpisodes.count
            : (collectionEntries.count > 1 ? collectionEntries.count : pages.count)
        return VStack(alignment: .leading, spacing: 8) {
            inspectorControlsRow(
                searchPlaceholder: "搜索\(episodesPanelTitle)",
                showsSearch: totalCount >= 6,
                showsReverse: true,
                canLocate: true
            )
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        if pgcEpisodes.count > 1 {
                            let items = (isReverseOrder ? Array(pgcEpisodes.reversed()) : pgcEpisodes).filter {
                                trimmed.isEmpty || $0.title.localizedStandardContains(trimmed)
                            }
                            ForEach(items, id: \.pgcEpisodeID) { ep in
                                let selected = currentMovie?.pgcEpisodeID != nil && ep.pgcEpisodeID == currentMovie?.pgcEpisodeID
                                episodeCardRow(
                                    title: ep.title,
                                    coverURL: ep.pic,
                                    duration: ep.duration.map { BrowserWindow.clock(Double($0)) },
                                    subtitle: nil,
                                    isSelected: selected
                                ) {
                                    if !selected { state.open(Movie(ep), userTap: true) }
                                }
                                .id("pgc-\(ep.pgcEpisodeID ?? 0)")
                            }
                        } else if collectionEntries.count > 1, let currentMovie {
                            let raw = isReverseOrder ? Array(collectionEntries.reversed()) : collectionEntries
                            let items = raw.filter {
                                trimmed.isEmpty || $0.title.localizedStandardContains(trimmed)
                            }
                            ForEach(items, id: \.item.bvid) { entry in
                                let selected = MacEpisodeListSelection.isCollectionSelected(
                                    episodeBVID: entry.item.bvid, currentBVID: currentMovie.bvid)
                                episodeCardRow(
                                    title: entry.title,
                                    coverURL: entry.item.pic ?? state.currentDetail?.ugcSeason?.normalizedCover,
                                    duration: entry.item.duration.map { BrowserWindow.clock(Double($0)) },
                                    subtitle: nil,
                                    isSelected: selected
                                ) {
                                    if !selected { state.open(Movie(entry.item), userTap: true) }
                                }
                                .id("col-\(entry.item.bvid)")
                            }
                        } else if !pages.isEmpty, let currentMovie {
                            let raw = isReverseOrder ? Array(pages.reversed()) : pages
                            let items = raw.filter { page in
                                trimmed.isEmpty
                                    || MacEpisodeListSelection.pageTitle(page).localizedStandardContains(trimmed)
                            }
                            ForEach(items) { page in
                                let selected = MacEpisodeListSelection.isPageSelected(
                                    pageCID: page.cid, currentCID: state.currentCID)
                                episodeCardRow(
                                    title: MacEpisodeListSelection.pageTitle(page),
                                    coverURL: page.normalizedFirstFrameURL ?? currentMovie.pic,
                                    duration: page.duration.map { BrowserWindow.clock(Double($0)) },
                                    subtitle: "P\(page.page ?? 1)",
                                    isSelected: selected
                                ) {
                                    if !selected { state.open(currentMovie, preferredCID: page.cid) }
                                }
                                .id("page-\(page.cid)")
                            }
                        }
                    }
                    .padding(.bottom, 12)
                }
                .onAppear { scrollToCurrentEpisode(using: proxy, animated: false) }
                .onChange(of: locateTrigger) { _, _ in scrollToCurrentEpisode(using: proxy, animated: true) }
            }
        }
        .accessibilityIdentifier("ui.mac.player.inspector.episodes")
    }

    private func scrollToCurrentEpisode(using proxy: ScrollViewProxy, animated: Bool) {
        let targetID: String? = {
            if pgcEpisodes.count > 1, let epID = state.current?.pgcEpisodeID { return "pgc-\(epID)" }
            if collectionEntries.count > 1, let bvid = state.current?.bvid { return "col-\(bvid)" }
            if !pages.isEmpty, let cid = state.currentCID { return "page-\(cid)" }
            return nil
        }()
        guard let targetID else { return }
        if animated && !reduceMotion {
            withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(targetID, anchor: .center) }
        } else {
            proxy.scrollTo(targetID, anchor: .center)
        }
    }

    private func episodeCardRow(
        title: String,
        coverURL: String?,
        duration: String?,
        subtitle: String?,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        let resolvedURL = coverURL.flatMap { URL(string: $0.normalizedBiliURL()) }.flatMap { $0.scheme == "https" ? $0 : nil }
        return Button(action: action) {
            HStack(alignment: .center, spacing: 10) {
                ZStack {
                    Rectangle().fill(Color.secondary.opacity(0.18))
                    if let resolvedURL {
                        MacPublicMediaImage(url: resolvedURL, pixelLimit: 320) { phase in
                            if let image = phase.image {
                                image.resizable().scaledToFill()
                            } else {
                                Image(systemName: "play.rectangle")
                                    .font(.caption)
                                    .foregroundStyle(.secondary.opacity(0.7))
                            }
                        }
                    } else {
                        Image(systemName: "play.rectangle")
                            .font(.caption)
                            .foregroundStyle(.secondary.opacity(0.7))
                    }
                }
                .frame(width: 96, height: 54)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(alignment: .bottomTrailing) {
                    if let duration, !duration.isEmpty {
                        Text(duration)
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 4))
                            .padding(3)
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.callout.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(isSelected ? accentColor : .primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    HStack(spacing: 6) {
                        if isSelected {
                            Label("正在播放", systemImage: "waveform")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(accentColor)
                        } else if let subtitle {
                            Text(subtitle)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isSelected ? accentColor.opacity(0.12) : Color.primary.opacity(0.03),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        isSelected ? accentColor.opacity(0.38) : Color.primary.opacity(0.06),
                        lineWidth: isSelected ? 1 : 0.5)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func inspectorControlsRow(
        searchPlaceholder: String,
        showsSearch: Bool,
        showsReverse: Bool,
        canLocate: Bool
    ) -> some View {
        HStack(spacing: 6) {
            if showsSearch {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField(searchPlaceholder, text: $searchQuery)
                        .textFieldStyle(.plain)
                        .font(.callout)
                    if !searchQuery.isEmpty {
                        Button { searchQuery = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else {
                Spacer(minLength: 0)
            }
            if canLocate {
                Button {
                    searchQuery = ""
                    locateTrigger &+= 1
                } label: {
                    Image(systemName: "scope")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("定位到当前播放")
                .accessibilityLabel("定位到当前播放")
                .accessibilityIdentifier("ui.mac.player.inspector.locate")
            }
            if showsReverse {
                Button {
                    isReverseOrder.toggle()
                } label: {
                    Image(systemName: isReverseOrder ? "arrow.down" : "arrow.up")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(isReverseOrder ? "切换为正序" : "切换为倒序")
                .accessibilityLabel(isReverseOrder ? "切换为正序" : "切换为倒序")
                .accessibilityIdentifier("ui.mac.player.inspector.order")
            }
        }
    }

    private func jumpToChapter(_ chapter: VideoChapterTimeline.Chapter) {
        guard state.ready, let timeline = state.chapterTimeline,
              let progress = timeline.progress(for: chapter) else { return }
        if let scope = state.seekUndoScope {
            state.seekUndo.begin(time: state.position, scope: scope)
            state.seekUndo.commit(progress: progress, duration: timeline.duration, scope: scope)
        }
        state.seekAbsolute(progress * timeline.duration)
    }
}
