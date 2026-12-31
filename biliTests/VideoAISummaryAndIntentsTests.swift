import CoreSpotlight
import XCTest
@testable import bili

final class VideoAISummaryAndIntentsTests: XCTestCase {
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
