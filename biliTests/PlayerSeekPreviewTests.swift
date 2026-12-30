import XCTest

@testable import bili

final class PlayerSeekPreviewTests: XCTestCase {
    func testVideoShotTileMatchesReferenceIndexOffset() throws {
        let metadata = VideoShotMetadata(
            imageColumnCount: 2, imageRowCount: 2, imageColumnSize: 160, imageRowSize: 90,
            imageURLs: ["//i0.hdslb.com/bfs/archive/preview.jpg"], index: [0, 10, 20, 30, 40])
        let atTenSeconds = try XCTUnwrap(metadata.tile(for: 10))
        let atTwentySeconds = try XCTUnwrap(metadata.tile(for: 20))
        XCTAssertEqual(atTenSeconds.frameIndex, 0)
        XCTAssertEqual(atTenSeconds.column, 0)
        XCTAssertEqual(atTenSeconds.row, 0)
        XCTAssertEqual(atTwentySeconds.frameIndex, 1)
        XCTAssertEqual(atTwentySeconds.column, 1)
        XCTAssertEqual(atTwentySeconds.row, 0)
        XCTAssertEqual(atTwentySeconds.sourceURL.absoluteString, "https://i0.hdslb.com/bfs/archive/preview.jpg")
    }
    func testVideoShotTileMovesToNextSpriteAfterGridCapacity() throws {
        let metadata = VideoShotMetadata(
            imageColumnCount: 2, imageRowCount: 2, imageColumnSize: 160, imageRowSize: 90,
            imageURLs: ["https://i0.hdslb.com/bfs/archive/first.jpg", "https://i0.hdslb.com/bfs/archive/second.jpg"],
            index: Array(stride(from: 0, through: 90, by: 10)))
        let tile = try XCTUnwrap(metadata.tile(for: 60))
        XCTAssertEqual(tile.frameIndex, 5)
        XCTAssertEqual(tile.column, 1)
        XCTAssertEqual(tile.row, 0)
        XCTAssertEqual(tile.sourceURL.lastPathComponent, "second.jpg")
    }
    func testVideoShotTileClampsToLastAvailableFrame() throws {
        let metadata = VideoShotMetadata(
            imageColumnCount: 2, imageRowCount: 1, imageColumnSize: 160, imageRowSize: 90,
            imageURLs: ["https://i0.hdslb.com/bfs/archive/preview.jpg"], index: [0, 10, 20, 30, 40])
        let tile = try XCTUnwrap(metadata.tile(for: 10_000))
        XCTAssertEqual(tile.frameIndex, 1)
        XCTAssertEqual(tile.column, 1)
        XCTAssertEqual(tile.row, 0)
    }
    func testPreviewContextRequiresVideoIdentityAndCID() {
        XCTAssertNil(PlayerSeekPreviewContext(bvid: "", cid: 1))
        XCTAssertNil(PlayerSeekPreviewContext(bvid: "BV1test", cid: 0))
        XCTAssertEqual(PlayerSeekPreviewContext(bvid: " BV1test ", cid: 42)?.bvid, "BV1test")
    }
    func testVideoShotBinarySearchMatchesLinearCountAcrossBoundaries() throws {
        let metadata = VideoShotMetadata(
            imageColumnCount: 10, imageRowCount: 10, imageColumnSize: 160, imageRowSize: 90,
            imageURLs: ["https://i0.hdslb.com/bfs/archive/preview.jpg"], index: [0, 5, 10, 15, 20, 30, 40])
        for t in [-1.0, 0.0, 4.9, 5.0, 14.9, 15.0, 25.0, 40.0, 100.0] {
            let expectedMatched = metadata.index.lazy.filter { TimeInterval($0) <= t }.count
            let expectedFrame = max(0, expectedMatched - 2)
            let tile = try XCTUnwrap(metadata.tile(for: t))
            XCTAssertEqual(tile.frameIndex, expectedFrame, "Mismatch at t=\(t)")
        }
    }

    @MainActor func testVideoPageFirstFrameDecodingNormalizesProtocolRelativeAndMissingFields() throws {
        let json = """
        [
          {"cid":101,"page":1,"part":"开场","duration":120,"first_frame":"//i0.hdslb.com/bfs/storyff/p1.jpg"},
          {"cid":102,"page":2,"part":"正片","duration":240,"first_frame":"http://i1.hdslb.com/bfs/storyff/p2.jpg"},
          {"cid":103,"page":3,"part":"尾声","duration":90,"first_frame":"   "},
          {"cid":104,"page":4,"part":"无首帧","duration":60}
        ]
        """
        let pages = try JSONDecoder().decode([VideoPage].self, from: Data(json.utf8))
        XCTAssertEqual(pages.count, 4)
        XCTAssertEqual(pages[0].firstFrame, "https://i0.hdslb.com/bfs/storyff/p1.jpg")
        XCTAssertEqual(pages[0].normalizedFirstFrameURL, "https://i0.hdslb.com/bfs/storyff/p1.jpg")
        XCTAssertEqual(pages[1].firstFrame, "https://i1.hdslb.com/bfs/storyff/p2.jpg")
        XCTAssertNil(pages[2].firstFrame)
        XCTAssertNil(pages[3].firstFrame)

        // Selection item prioritizes page.firstFrame over fallback cover
        let itemWithFrame = VideoDetailCompactSelectionItem(
            page: pages[0], isSelected: false, fallbackCoverURL: "https://i0.hdslb.com/cover.jpg")
        XCTAssertEqual(itemWithFrame.coverURLString, "https://i0.hdslb.com/bfs/storyff/p1.jpg")
        let itemWithoutFrame = VideoDetailCompactSelectionItem(
            page: pages[3], isSelected: false, fallbackCoverURL: "https://i0.hdslb.com/cover.jpg")
        XCTAssertEqual(itemWithoutFrame.coverURLString, "https://i0.hdslb.com/cover.jpg")
    }

    func testSharedVideoShotSpriteCropperComputesExactRectAndRejectsInvalidTiles() throws {
        let tile = VideoShotTile(
            sourceURL: URL(string: "https://i0.hdslb.com/bfs/videoshot/sheet.jpg")!,
            frameIndex: 13, column: 3, row: 1, columnCount: 10, rowCount: 10)
        let rect = try XCTUnwrap(SharedVideoShotSpriteCropper.cropRect(imageWidth: 1600, imageHeight: 900, tile: tile))
        XCTAssertEqual(rect, CGRect(x: 480, y: 90, width: 160, height: 90))

        let outOfBounds = VideoShotTile(
            sourceURL: tile.sourceURL, frameIndex: 100, column: 10, row: 0, columnCount: 10, rowCount: 10)
        XCTAssertNil(SharedVideoShotSpriteCropper.cropRect(imageWidth: 1600, imageHeight: 900, tile: outOfBounds))
        XCTAssertNil(SharedVideoShotSpriteCropper.cropRect(imageWidth: 0, imageHeight: 900, tile: tile))
    }

    func testChapterThumbnailResolutionPrioritizesOfficialImgURLOverVideoShot() throws {
        let withOfficial = VideoChapterTimeline.Chapter(
            start: 15, end: 45, title: "实测", imgURL: "//i0.hdslb.com/bfs/chapter/c1.jpg")
        let resolvedOfficial = PlayerChapterThumbnailResolution.resolve(chapter: withOfficial, hasVideoShotContext: true)
        XCTAssertEqual(
            resolvedOfficial,
            .officialURL(URL(string: "https://i0.hdslb.com/bfs/chapter/c1.jpg")!))

        let withoutOfficial = VideoChapterTimeline.Chapter(start: 60, end: 120, title: "总结")
        XCTAssertEqual(
            PlayerChapterThumbnailResolution.resolve(chapter: withoutOfficial, hasVideoShotContext: true),
            .videoShot(60))
        XCTAssertEqual(
            PlayerChapterThumbnailResolution.resolve(chapter: withoutOfficial, hasVideoShotContext: false),
            .none)
    }

    func testNonFullscreenSeekPreviewLayoutIsCompactAndClampedInsideBounds() throws {
        let left = PlayerSeekPreviewLayoutGeometry.resolve(
            containerWidth: 393, progress: 0.0, isFullscreen: false, aspectRatio: 16.0 / 9.0, bottomClearance: 42)
        XCTAssertTrue(left.usesCompactStyle)
        XCTAssertEqual(left.previewSize, CGSize(width: 128, height: 72))
        XCTAssertEqual(left.cardWidth, 144)
        XCTAssertEqual(left.centerX, 82, accuracy: 0.01) // 144/2 + 10 edge padding

        let mid = PlayerSeekPreviewLayoutGeometry.resolve(
            containerWidth: 393, progress: 0.5, isFullscreen: false, aspectRatio: 16.0 / 9.0, bottomClearance: 42)
        XCTAssertEqual(mid.centerX, 196.5, accuracy: 0.01)

        let right = PlayerSeekPreviewLayoutGeometry.resolve(
            containerWidth: 393, progress: 1.0, isFullscreen: false, aspectRatio: 16.0 / 9.0, bottomClearance: 42)
        XCTAssertEqual(right.centerX, 311, accuracy: 0.01) // 393 - 144/2 - 10 edge padding
        XCTAssertLessThanOrEqual(right.centerX + right.cardWidth / 2, 393)

        let fullscreen = PlayerSeekPreviewLayoutGeometry.resolve(
            containerWidth: 852, progress: 0.5, isFullscreen: true, aspectRatio: 16.0 / 9.0)
        XCTAssertFalse(fullscreen.usesCompactStyle)
        XCTAssertEqual(fullscreen.previewSize, CGSize(width: 160, height: 90))
    }

    func testActiveChapterTitleResolvesAtScrubTimestamp() {
        let timeline = VideoChapterTimeline(
            cid: 10,
            chapters: [
                .init(start: 0, end: 30, title: "开场"),
                .init(start: 30, end: 90, title: "核心对比"),
            ],
            duration: 90)
        XCTAssertEqual(PlayerSeekPreviewLayoutGeometry.activeChapterTitle(at: 12, timeline: timeline), "开场")
        XCTAssertEqual(PlayerSeekPreviewLayoutGeometry.activeChapterTitle(at: 45, timeline: timeline), "核心对比")
        XCTAssertNil(PlayerSeekPreviewLayoutGeometry.activeChapterTitle(at: 45, timeline: nil))
    }
}
