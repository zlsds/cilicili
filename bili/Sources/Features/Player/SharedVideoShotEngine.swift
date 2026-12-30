import CoreGraphics
import Foundation

nonisolated struct PlayerSeekPreviewContext: Hashable, Sendable {
    let bvid: String
    let cid: Int
    init?(bvid: String, cid: Int?) {
        let normalizedBVID = bvid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedBVID.isEmpty, let cid, cid > 0 else { return nil }
        self.bvid = normalizedBVID
        self.cid = cid
    }
}

nonisolated struct VideoShotTile: Hashable, Sendable {
    let sourceURL: URL
    let frameIndex, column, row, columnCount, rowCount: Int
}

nonisolated enum VideoShotRequest {
    static let path = "/x/player/videoshot"
    static func query(bvid: String, cid: Int) throws -> (normalizedBVID: String, query: [String: String], referer: String) {
        let normalizedBVID = BiliVideoID.canonicalPlayableID(bvid)
        guard !normalizedBVID.isEmpty, cid > 0 else { throw BiliAPIError.missingPayload }
        let idParam = BiliVideoID.webViewIdentifierQueryItem(for: normalizedBVID)
        return (
            normalizedBVID: normalizedBVID,
            query: [idParam.key: idParam.value, "cid": String(cid), "index": "1"],
            referer: "https://www.bilibili.com/video/\(normalizedBVID)"
        )
    }
}

nonisolated struct VideoShotMetadata: Decodable, Equatable, Sendable {
    let imageColumnCount, imageRowCount: Int
    let imageColumnSize, imageRowSize: Double
    let imageURLs: [String]
    let index: [Int]
    private let isIndexSortedAscending: Bool

    init(
        imageColumnCount: Int, imageRowCount: Int, imageColumnSize: Double, imageRowSize: Double,
        imageURLs: [String], index: [Int]
    ) {
        self.imageColumnCount = imageColumnCount
        self.imageRowCount = imageRowCount
        self.imageColumnSize = imageColumnSize
        self.imageRowSize = imageRowSize
        self.imageURLs = imageURLs
        self.index = index
        self.isIndexSortedAscending = Self.isSortedAscending(index)
    }

    enum CodingKeys: String, CodingKey {
        case imageColumnCount = "img_x_len"
        case imageRowCount = "img_y_len"
        case imageColumnSize = "img_x_size"
        case imageRowSize = "img_y_size"
        case imageURLs = "image"
        case index
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        imageColumnCount = try container.decodeIfPresent(Int.self, forKey: .imageColumnCount) ?? 0
        imageRowCount = try container.decodeIfPresent(Int.self, forKey: .imageRowCount) ?? 0
        imageColumnSize = try container.decodeIfPresent(Double.self, forKey: .imageColumnSize) ?? 0
        imageRowSize = try container.decodeIfPresent(Double.self, forKey: .imageRowSize) ?? 0
        imageURLs = try container.decodeIfPresent([String].self, forKey: .imageURLs) ?? []
        let decodedIndex = try container.decodeIfPresent([Int].self, forKey: .index) ?? []
        index = decodedIndex
        isIndexSortedAscending = Self.isSortedAscending(decodedIndex)
    }

    private static func isSortedAscending(_ values: [Int]) -> Bool {
        guard values.count > 1 else { return true }
        for i in 1..<values.count where values[i] < values[i - 1] { return false }
        return true
    }

    private static func upperBoundCount(in values: [Int], seconds: TimeInterval) -> Int {
        var low = 0
        var high = values.count
        while low < high {
            let mid = (low + high) / 2
            if TimeInterval(values[mid]) <= seconds { low = mid + 1 } else { high = mid }
        }
        return low
    }

    var isUsable: Bool { imageColumnCount > 0 && imageRowCount > 0 && !imageURLs.isEmpty && !index.isEmpty }

    var previewAspectRatio: CGFloat? {
        imageColumnSize > 0 && imageRowSize > 0 ? CGFloat(imageColumnSize / imageRowSize) : nil
    }

    func tile(for seconds: TimeInterval) -> VideoShotTile? {
        guard isUsable else { return nil }
        let matchedIndexCount = isIndexSortedAscending
            ? Self.upperBoundCount(in: index, seconds: seconds)
            : index.lazy.filter { TimeInterval($0) <= seconds }.count
        let framesPerImage = imageColumnCount * imageRowCount
        guard framesPerImage > 0 else { return nil }
        let frameIndex = min(max(matchedIndexCount - 2, 0), imageURLs.count * framesPerImage - 1)
        let imageIndex = frameIndex / framesPerImage
        guard imageURLs.indices.contains(imageIndex),
              let sourceURL = URL(
                  string: imageURLs[imageIndex].trimmingCharacters(in: .whitespacesAndNewlines).normalizedBiliURL())
        else { return nil }
        let frameInImage = frameIndex % framesPerImage
        return VideoShotTile(
            sourceURL: sourceURL,
            frameIndex: frameIndex,
            column: frameInImage % imageColumnCount,
            row: frameInImage / imageColumnCount,
            columnCount: imageColumnCount,
            rowCount: imageRowCount
        )
    }
}

nonisolated enum SharedVideoShotSpriteCropper {
    static func cropRect(imageWidth: Int, imageHeight: Int, tile: VideoShotTile) -> CGRect? {
        guard imageWidth > 0, imageHeight > 0,
              tile.columnCount > 0, tile.rowCount > 0,
              tile.column >= 0, tile.column < tile.columnCount,
              tile.row >= 0, tile.row < tile.rowCount
        else { return nil }
        let cellWidth = CGFloat(imageWidth) / CGFloat(tile.columnCount)
        let cellHeight = CGFloat(imageHeight) / CGFloat(tile.rowCount)
        guard cellWidth >= 1, cellHeight >= 1 else { return nil }
        let rect = CGRect(
            x: CGFloat(tile.column) * cellWidth,
            y: CGFloat(tile.row) * cellHeight,
            width: cellWidth,
            height: cellHeight
        ).integral
        let bounds = CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight)
        let clamped = rect.intersection(bounds)
        return clamped.width >= 1 && clamped.height >= 1 ? clamped : nil
    }

    static func crop(sprite: CGImage, tile: VideoShotTile) -> CGImage? {
        guard let rect = cropRect(imageWidth: sprite.width, imageHeight: sprite.height, tile: tile) else { return nil }
        return sprite.cropping(to: rect)
    }
}

nonisolated enum PlayerSeekPreviewFormatter {
    static func formattedDuration(_ value: TimeInterval) -> String {
        let seconds = max(Int(value.rounded()), 0)
        let hours = seconds / 3600
        let minutes = (seconds % 3600) / 60
        let remainingSeconds = seconds % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, remainingSeconds)
            : String(format: "%02d:%02d", minutes, remainingSeconds)
    }

    static func formattedDelta(currentTime: TimeInterval, anchorTime: TimeInterval) -> String? {
        let deltaSeconds = Int(currentTime.rounded()) - Int(anchorTime.rounded())
        guard deltaSeconds != 0 else { return nil }
        let sign = deltaSeconds > 0 ? "+" : "-"
        return "\(sign)\(formattedDuration(TimeInterval(abs(deltaSeconds))))"
    }

    static func fineScrubHint(for scale: Double) -> String? {
        guard scale.isFinite, scale < 0.99 else { return nil }
        if scale <= 0.30 { return "逐帧微调 · 0.25× 精确定位" }
        return "精细拖动 · 0.5× 半速定位"
    }
}

/// Resolves thumbnail priority for chapter cards across iPhone, iPad, and Mac:
/// official chapter `imgURL` first, then `videoshot` sprite frame at `chapter.start`.
nonisolated enum PlayerChapterThumbnailResolution {
    enum Source: Equatable, Sendable {
        case officialURL(URL)
        case videoShot(TimeInterval)
        case none
    }

    static func resolve(chapter: VideoChapterTimeline.Chapter, hasVideoShotContext: Bool) -> Source {
        if let raw = chapter.imgURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty,
           let url = URL(string: raw.normalizedBiliURL()),
           url.scheme?.lowercased() == "https",
           url.host != nil
        {
            return .officialURL(url)
        }
        if hasVideoShotContext, chapter.start.isFinite, chapter.start >= 0 {
            return .videoShot(chapter.start)
        }
        return .none
    }
}

/// Shared layout geometry for floating seek/hover preview overlays across platforms.
/// Non-fullscreen uses a compact 128×72 thumbnail anchored above the progress bar and
/// clamped horizontally inside player bounds so the 16:9 video center remains unobstructed.
nonisolated enum PlayerSeekPreviewLayoutGeometry {
    static let compactPreviewWidth: CGFloat = 128
    static let fullscreenPreviewWidth: CGFloat = 160
    static let compactHorizontalPadding: CGFloat = 8
    static let fullscreenHorizontalPadding: CGFloat = 12

    struct Placement: Equatable, Sendable {
        let previewSize: CGSize
        let cardWidth: CGFloat
        let centerX: CGFloat
        let bottomOffset: CGFloat
        let usesCompactStyle: Bool
    }

    static func previewSize(isFullscreen: Bool, aspectRatio: CGFloat?) -> CGSize {
        let width = isFullscreen ? fullscreenPreviewWidth : compactPreviewWidth
        let resolvedAspect: CGFloat = {
            if let aspectRatio, aspectRatio.isFinite, aspectRatio > 0.2 { return aspectRatio }
            return 16.0 / 9.0
        }()
        let rawHeight = width / resolvedAspect
        let clampedHeight = isFullscreen
            ? min(max(rawHeight, 64), 112)
            : min(max(rawHeight, 52), 90)
        return CGSize(width: width, height: clampedHeight.rounded())
    }

    static func resolve(
        containerWidth: CGFloat,
        progress: Double,
        isFullscreen: Bool,
        aspectRatio: CGFloat?,
        trackLeadingInset: CGFloat = 0,
        trackTrailingInset: CGFloat = 0,
        bottomClearance: CGFloat = 46,
        edgePadding: CGFloat = 10
    ) -> Placement {
        let size = previewSize(isFullscreen: isFullscreen, aspectRatio: aspectRatio)
        let horizontalPadding = isFullscreen ? fullscreenHorizontalPadding : compactHorizontalPadding
        let cardWidth = size.width + horizontalPadding * 2
        let clampedProgress = progress.isFinite ? min(max(progress, 0), 1) : 0
        let safeWidth = max(containerWidth, 0)
        let effectiveLeading = max(0, trackLeadingInset)
        let effectiveTrailing = max(0, trackTrailingInset)
        let trackWidth = max(0, safeWidth - effectiveLeading - effectiveTrailing)
        let targetX = effectiveLeading + trackWidth * CGFloat(clampedProgress)
        let halfCard = cardWidth / 2
        let minCenter = min(safeWidth / 2, halfCard + edgePadding)
        let maxCenter = max(safeWidth / 2, safeWidth - halfCard - edgePadding)
        let clampedCenterX = min(max(targetX, minCenter), maxCenter)
        return Placement(
            previewSize: size,
            cardWidth: cardWidth,
            centerX: clampedCenterX,
            bottomOffset: max(0, bottomClearance),
            usesCompactStyle: !isFullscreen
        )
    }

    static func activeChapterTitle(at time: TimeInterval, timeline: VideoChapterTimeline?) -> String? {
        guard let timeline, time.isFinite, time >= 0 else { return nil }
        let title = timeline.current(at: time)?.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return title?.isEmpty == false ? title : nil
    }
}

/// Anchoring & grid adaptation policy for the unified Chapter/Episode switcher sheet.
/// Never obscures the 16:9 video player in non-fullscreen modes.
nonisolated enum PlayerChapterEpisodeSheetPlacementPolicy {
    enum TriggerSource: Equatable, Sendable {
        case chapterControl
        case episodeRail
    }

    enum AnchorMode: Equatable, Sendable {
        case belowPlayer
        case splitCommentsColumn
        case splitPlayerColumn
    }

    static let twoColumnPortraitMinimumWidth: CGFloat = 540

    static func anchorMode(
        isTwoColumnSplit: Bool,
        isFullscreenLayout: Bool,
        trigger: TriggerSource
    ) -> AnchorMode {
        guard !isFullscreenLayout else { return .belowPlayer }
        guard isTwoColumnSplit else { return .belowPlayer }
        switch trigger {
        case .chapterControl: return .splitCommentsColumn
        case .episodeRail: return .splitPlayerColumn
        }
    }

    static func usesTwoColumnGrid(
        sheetWidth: CGFloat,
        isSplitPlayerSelectionSheet: Bool,
        isSplitPlayerTwoColumnGridEnabled: Bool,
        isAccessibilitySize: Bool,
        itemCount: Int
    ) -> Bool {
        guard !isAccessibilitySize, itemCount >= 2 else { return false }
        if isSplitPlayerSelectionSheet {
            return isSplitPlayerTwoColumnGridEnabled
        }
        return sheetWidth >= twoColumnPortraitMinimumWidth
    }
}
