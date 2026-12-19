import CoreGraphics
import Foundation
import XCTest

@testable import bili

final class VideoDetailRelatedPaginationTests: XCTestCase {
    private func makeVideo(_ bvid: String, title: String? = nil) -> VideoItem {
        VideoItem(
            bvid: bvid, aid: nil, title: title ?? "Video \(bvid)", pic: nil, desc: nil, duration: 120,
            pubdate: nil, owner: nil, stat: nil, cid: nil, pages: nil, dimension: nil, ugcSeason: nil)
    }

    func testPaginatesOnlyCurrentBVIDPoolInBatchesOfSixAndStopsWhenExhausted() {
        var engine = VideoDetailRelatedPaginationEngine()
        let pool = (1...15).map { makeVideo("BV1rel\($0)") }

        engine.applyInitialPool(pool, currentBVID: "BV1current")
        XCTAssertEqual(engine.displayed.map(\.bvid), (1...6).map { "BV1rel\($0)" })
        XCTAssertEqual(engine.bufferedPool.count, 9)
        XCTAssertTrue(engine.hasMore)
        XCTAssertFalse(engine.isExhausted)

        // Batch 2: appends 6 locally with zero extra network calls.
        XCTAssertEqual(engine.loadNextBatch(), 6)
        XCTAssertEqual(engine.displayed.map(\.bvid), (1...12).map { "BV1rel\($0)" })
        XCTAssertEqual(engine.bufferedPool.count, 3)
        XCTAssertTrue(engine.hasMore)
        XCTAssertFalse(engine.isExhausted)

        // Batch 3: appends remaining 3 and marks exhausted cleanly (no seed continuation).
        XCTAssertEqual(engine.loadNextBatch(), 3)
        XCTAssertEqual(engine.displayed.map(\.bvid), (1...15).map { "BV1rel\($0)" })
        XCTAssertTrue(engine.bufferedPool.isEmpty)
        XCTAssertFalse(engine.hasMore)
        XCTAssertTrue(engine.isExhausted)

        // Repeated calls after exhaustion do nothing.
        XCTAssertEqual(engine.loadNextBatch(), 0)
        XCTAssertEqual(engine.displayed.count, 15)
    }

    func testBackgroundRefreshPreservesDisplayedPrefixAndBuffersOnlyNewItems() {
        var engine = VideoDetailRelatedPaginationEngine()
        engine.applyInitialPool((1...10).map { makeVideo("BV1a\($0)") }, currentBVID: "BV1cur")
        XCTAssertEqual(engine.loadNextBatch(), 4)
        XCTAssertTrue(engine.isExhausted)

        let refreshed = [makeVideo("BV1a9"), makeVideo("BV1new1"), makeVideo("BV1a1"), makeVideo("BV1new2")]
        engine.applyInitialPool(refreshed, currentBVID: "BV1cur")
        XCTAssertEqual(engine.displayed.map(\.bvid), (1...10).map { "BV1a\($0)" })
        XCTAssertEqual(engine.bufferedPool.map(\.bvid), ["BV1new1", "BV1new2"])
        XCTAssertTrue(engine.hasMore)
        XCTAssertFalse(engine.isExhausted)
    }

    func testVideoSwitchAndFallbackResetPaginationPoolCleanly() {
        var engine = VideoDetailRelatedPaginationEngine()
        engine.applyInitialPool((1...10).map { makeVideo("BV1A\($0)") }, currentBVID: "BV1A")
        _ = engine.loadNextBatch()
        XCTAssertEqual(engine.displayed.count, 10)

        // Fallback reset guarantees global fallback items never enter the real pagination pool.
        engine.reset()
        XCTAssertTrue(engine.displayed.isEmpty)
        XCTAssertFalse(engine.hasMore)
        XCTAssertFalse(engine.isExhausted)
        XCTAssertEqual(engine.loadNextBatch(), 0)

        // Real video B pool starts cleanly at 6 + 2 buffered.
        engine.applyInitialPool((1...8).map { makeVideo("BV1B\($0)") }, currentBVID: "BV1B")
        XCTAssertEqual(engine.displayed.map(\.bvid), (1...6).map { "BV1B\($0)" })
        XCTAssertEqual(engine.bufferedPool.map(\.bvid), ["BV1B7", "BV1B8"])
    }

    func testScrollTriggerProtectsIPadShortContentLayoutUpdatesAndRepeatedNearBottomStorms() {
        // iPad wide view where 6 items fit within 1 viewport (contentHeight <= viewportHeight): never storms.
        XCTAssertFalse(
            VideoDetailRelatedScrollTriggerPolicy.shouldTriggerLoadMore(
                contentOffsetY: 30, topInset: 0, bottomInset: 20, contentHeight: 720, viewportHeight: 900,
                hasUserScrolled: true, isActivelyScrolling: true, isUpdatingView: false,
                lastTriggeredContentHeight: nil))

        // Layout pass (`isUpdatingView == true`) or passive non-scrolling callback (`isActivelyScrolling == false`): blocked.
        XCTAssertFalse(
            VideoDetailRelatedScrollTriggerPolicy.shouldTriggerLoadMore(
                contentOffsetY: 420, topInset: 0, bottomInset: 60, contentHeight: 1400, viewportHeight: 800,
                hasUserScrolled: true, isActivelyScrolling: true, isUpdatingView: true,
                lastTriggeredContentHeight: nil))
        XCTAssertFalse(
            VideoDetailRelatedScrollTriggerPolicy.shouldTriggerLoadMore(
                contentOffsetY: 420, topInset: 0, bottomInset: 60, contentHeight: 1400, viewportHeight: 800,
                hasUserScrolled: true, isActivelyScrolling: false, isUpdatingView: false,
                lastTriggeredContentHeight: nil))

        // Active user scroll near bottom triggers once, then latches at the same contentHeight.
        XCTAssertTrue(
            VideoDetailRelatedScrollTriggerPolicy.shouldTriggerLoadMore(
                contentOffsetY: 420, topInset: 0, bottomInset: 60, contentHeight: 1400, viewportHeight: 800,
                hasUserScrolled: true, isActivelyScrolling: true, isUpdatingView: false,
                lastTriggeredContentHeight: nil))
        XCTAssertFalse(
            VideoDetailRelatedScrollTriggerPolicy.shouldTriggerLoadMore(
                contentOffsetY: 435, topInset: 0, bottomInset: 60, contentHeight: 1400, viewportHeight: 800,
                hasUserScrolled: true, isActivelyScrolling: true, isUpdatingView: false,
                lastTriggeredContentHeight: 1400))

        // Latch clears only after layout grows contentHeight or user scrolls well away from bottom.
        XCTAssertTrue(
            VideoDetailRelatedScrollTriggerPolicy.shouldResetTriggerLatch(
                contentOffsetY: 435, bottomInset: 60, contentHeight: 1950, viewportHeight: 800,
                lastTriggeredContentHeight: 1400))
    }

    @MainActor
    func testExpandedDisplayedRelatedDoesNotInflateAutoPlayOrListenQueueCap() {
        var engine = VideoDetailRelatedPaginationEngine()
        let pool = (1...18).map { makeVideo("BV1q\($0)") }
        engine.applyInitialPool(pool, currentBVID: "BV1anchor")
        _ = engine.loadNextBatch()
        _ = engine.loadNextBatch()
        XCTAssertEqual(engine.displayed.count, 18)

        let playbackQueue = VideoDetailViewModel.playbackQueueRelated(from: engine.displayed)
        XCTAssertEqual(playbackQueue.count, VideoDetailViewModel.relatedRecommendationsLimit)
        XCTAssertEqual(playbackQueue.map(\.bvid), (1...6).map { "BV1q\($0)" })

        // When all original 6 related items were visited, auto-play must pause rather than pulling items 7...18.
        let visitedFirstSix = Set((1...6).map { "BV1q\($0)" })
        let action = VideoPlaybackCompletionResolver.resolve(
            order: .autoPlayRelated, detail: makeVideo("BV1anchor"), selectedCID: nil, pgcSeasonInfo: nil,
            relatedVideos: playbackQueue, visitedRelatedKeys: visitedFirstSix)
        XCTAssertEqual(action, .pause)
    }

    func testShortInitialPoolTopsUpDisplayedToSixOnSubsequentRefreshForSameBVID() {
        var engine = VideoDetailRelatedPaginationEngine()
        engine.applyInitialPool((1...3).map { makeVideo("BV1s\($0)") }, currentBVID: "BV1short")
        XCTAssertEqual(engine.displayed.map(\.bvid), ["BV1s1", "BV1s2", "BV1s3"])
        XCTAssertTrue(engine.bufferedPool.isEmpty)

        // Forced network refresh brings 8 fresh items for the same BVID: top up displayed to 6 and buffer 5.
        engine.applyInitialPool((1...8).map { makeVideo("BV1f\($0)") }, currentBVID: "BV1short")
        XCTAssertEqual(
            engine.displayed.map(\.bvid),
            ["BV1s1", "BV1s2", "BV1s3", "BV1f1", "BV1f2", "BV1f3"])
        XCTAssertEqual(engine.bufferedPool.map(\.bvid), ["BV1f4", "BV1f5", "BV1f6", "BV1f7", "BV1f8"])
        XCTAssertTrue(engine.hasMore)
        XCTAssertFalse(engine.isExhausted)
    }
}
