import XCTest
@testable import bili

nonisolated final class WatchLaterAndFavoritesRecoveryTests: XCTestCase {
    func testWatchLaterFilterClassification() {
        let items = [
            WatchLaterEntry(id: 1, progress: 0, duration: 120),
            WatchLaterEntry(id: 2, progress: 45, duration: 120),
            WatchLaterEntry(id: 3, progress: -1, duration: 120),
            WatchLaterEntry(id: 4, progress: 117, duration: 120),
            WatchLaterEntry(id: 5, progress: 0, duration: 3)
        ]

        XCTAssertEqual(
            WatchLaterQueuePlanner.filter(items: items, mode: .all).map(\.id),
            [1, 2, 3, 4, 5]
        )
        XCTAssertEqual(
            WatchLaterQueuePlanner.filter(items: items, mode: .unwatched).map(\.id),
            [1, 5]
        )
        XCTAssertEqual(
            WatchLaterQueuePlanner.filter(items: items, mode: .inProgress).map(\.id),
            [2]
        )
        XCTAssertEqual(
            WatchLaterQueuePlanner.filter(items: items, mode: .watched).map(\.id),
            [3, 4]
        )
    }

    func testSequentialAndReverseNextItemSelection() {
        let items = [
            WatchLaterEntry(id: 10, progress: 0, duration: 100),
            WatchLaterEntry(id: 20, progress: 0, duration: 100),
            WatchLaterEntry(id: 30, progress: 0, duration: 100)
        ]

        XCTAssertEqual(
            WatchLaterQueuePlanner.nextItem(after: 10, in: items, mode: .sequential)?.id,
            20
        )
        XCTAssertNil(
            WatchLaterQueuePlanner.nextItem(after: 30, in: items, mode: .sequential)
        )
        XCTAssertEqual(
            WatchLaterQueuePlanner.nextItem(after: 30, in: items, mode: .reverse)?.id,
            20
        )
        XCTAssertNil(
            WatchLaterQueuePlanner.nextItem(after: 10, in: items, mode: .reverse)
        )
    }

    func testRandomNextItemAvoidsVisitedUntilExhausted() {
        let items = [
            WatchLaterEntry(id: 1, progress: 0, duration: 100),
            WatchLaterEntry(id: 2, progress: 0, duration: 100),
            WatchLaterEntry(id: 3, progress: 0, duration: 100)
        ]

        let next = WatchLaterQueuePlanner.nextItem(
            after: 1,
            in: items,
            mode: .random,
            visitedIDs: [2]
        )
        XCTAssertEqual(next?.id, 3)

        let exhaustedNext = WatchLaterQueuePlanner.nextItem(
            after: 1,
            in: items,
            mode: .random,
            visitedIDs: [1, 2, 3]
        )
        XCTAssertNotNil(exhaustedNext)
        XCTAssertNotEqual(exhaustedNext?.id, 1)
    }

    func testShouldAutoRemoveOnFinishIsIdempotent() {
        var removed: Set<Int64> = []
        XCTAssertTrue(
            WatchLaterQueuePlanner.shouldAutoRemoveOnFinish(itemID: 42, alreadyRemovedIDs: removed)
        )
        removed.insert(42)
        XCTAssertFalse(
            WatchLaterQueuePlanner.shouldAutoRemoveOnFinish(itemID: 42, alreadyRemovedIDs: removed)
        )
    }

    func testBatchChunkingOf25Items() {
        let items = Array(1...25)
        let chunks = FavoritesBatchChunker.chunks(of: items)
        XCTAssertEqual(chunks.map(\.count), [12, 12, 1])
        XCTAssertEqual(chunks.flatMap { $0 }, items)
    }

    func testDeduplicatedIDsPreservesOrder() {
        let ids: [Int64] = [3, 1, 3, 2, 1, 4, 2]
        XCTAssertEqual(FavoritesBatchChunker.deduplicatedIDs(ids), [3, 1, 2, 4])
    }

    func testBiliplusJSONParsing() {
        let json = """
        {
          "aid": 170001,
          "bvid": "BV17x411w7KC",
          "title": "Recovered from Biliplus",
          "pic": "//i0.hdslb.com/bfs/archive/cover.jpg",
          "author": "UP-One"
        }
        """.data(using: .utf8)!

        var expectedComponents = URLComponents()
        expectedComponents.scheme = "https"
        expectedComponents.host = "i0.hdslb.com"
        expectedComponents.path = "/bfs/archive/cover.jpg"

        let metadata = DeadVideoRecoveryService.parseBiliplusResponse(json)
        XCTAssertEqual(
            metadata,
            RecoveredDeadVideoMetadata(
                aid: 170001,
                bvid: "BV17x411w7KC",
                title: "Recovered from Biliplus",
                coverURL: expectedComponents.url,
                authorName: "UP-One",
                source: .biliplus
            )
        )
    }

    func testJijidownJSONParsing() {
        var httpComponents = URLComponents()
        httpComponents.scheme = "http"
        httpComponents.host = "i1.hdslb.com"
        httpComponents.path = "/bfs/archive/jiji.jpg"
        let rawHTTP = httpComponents.string ?? ""

        let json = """
        {
          "code": 0,
          "data": {
            "aid": 999888,
            "bvid": "BV1xx411c7mD",
            "title": "Recovered from Jijidown",
            "img": "\(rawHTTP)",
            "up_name": "UP-Two"
          }
        }
        """.data(using: .utf8)!

        var expectedComponents = URLComponents()
        expectedComponents.scheme = "https"
        expectedComponents.host = "i1.hdslb.com"
        expectedComponents.path = "/bfs/archive/jiji.jpg"

        let metadata = DeadVideoRecoveryService.parseJijidownResponse(json)
        XCTAssertEqual(
            metadata,
            RecoveredDeadVideoMetadata(
                aid: 999888,
                bvid: "BV1xx411c7mD",
                title: "Recovered from Jijidown",
                coverURL: expectedComponents.url,
                authorName: "UP-Two",
                source: .jijidown
            )
        )
    }

    func testBiliplusAndJijidownRejectErrorPayloads() {
        let errorJSON = #"{"code":-404,"title":""}"#.data(using: .utf8)!
        XCTAssertNil(DeadVideoRecoveryService.parseBiliplusResponse(errorJSON))
        XCTAssertNil(DeadVideoRecoveryService.parseJijidownResponse(errorJSON))
    }
}
