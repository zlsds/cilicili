import CoreSpotlight
import XCTest
@testable import bili

final class VideoAISummaryAndIntentsTests: XCTestCase {
    func testDecodesSummaryWithOutlineAndTimestampFormatting() throws {
        let json = """
        {
          "code": 0,
          "model_result": {
            "result_type": 2,
            "summary": "  本期视频介绍了Swift 6并发模型。  ",
            "outline": [
              {
                "title": "并发基础",
                "timestamp": 0,
                "part_outline": [
                  { "timestamp": 15, "content": "Sendable概述" },
                  { "timestamp": 125, "content": "隔离域检查" }
                ]
              },
              {
                "title": "长视频章节",
                "timestamp": 3661,
                "part_outline": [
                  { "timestamp": 3720, "content": "实战迁移" }
                ]
              }
            ]
          },
          "stid": "1234567890",
          "status": 1,
          "like_num": 42,
          "dislike_num": 1
        }
        """
        let payload = try JSONDecoder().decode(BiliAISummaryPayload.self, from: Data(json.utf8))
        let summary = try XCTUnwrap(payload.toDomainModel())
        XCTAssertEqual(summary.resultType, 2)
        XCTAssertEqual(summary.summary, "本期视频介绍了Swift 6并发模型。")
        XCTAssertEqual(summary.outline.count, 2)
        XCTAssertEqual(summary.outline[0].formattedTimestamp, "00:00")
        XCTAssertEqual(summary.outline[0].parts[1].formattedTimestamp, "02:05")
        XCTAssertEqual(summary.outline[1].formattedTimestamp, "1:01:01")
    }

    func testReturnsNilWhenSummaryUnavailable() throws {
        let emptyJSON = """
        { "code": 1, "model_result": null }
        """
        let payload = try JSONDecoder().decode(BiliAISummaryPayload.self, from: Data(emptyJSON.utf8))
        XCTAssertNil(payload.toDomainModel())
    }

    func testPlaybackRateStepperBoundaries() {
        XCTAssertEqual(PlayerPlaybackRateStepper.stepUp(from: 1.0), 1.25)
        XCTAssertEqual(PlayerPlaybackRateStepper.stepDown(from: 1.0), 0.75)
        XCTAssertEqual(PlayerPlaybackRateStepper.stepDown(from: 0.5), 0.5)
        XCTAssertEqual(PlayerPlaybackRateStepper.stepUp(from: 2.0), 2.0)
    }

    func testSpotlightIdentifierRoundTrip() {
        let bvid = "BV1xx411c7mD"
        let id = CiliciliSpotlightIndexer.uniqueIdentifier(for: bvid)
        XCTAssertEqual(id, "bvid:BV1xx411c7mD")
        XCTAssertEqual(CiliciliSpotlightIndexer.bvid(fromUniqueIdentifier: id), bvid)
        let activity = NSUserActivity(activityType: CSSearchableItemActionType)
        activity.userInfo = [CSSearchableItemActivityIdentifier: id]
        XCTAssertEqual(CiliciliSpotlightIndexer.bvid(from: activity), bvid)
    }

    func testAppIntentDestinationParsing() {
        let n = Notification(
            name: .ciliciliAppIntentNavigation,
            userInfo: [CiliciliAppIntentDestination.userInfoKey: CiliciliAppIntentDestination.watchLater])
        XCTAssertEqual(CiliciliAppIntentDestination.from(notification: n), .watchLater)
    }
}
