import XCTest

@testable import bili

final class MPVStartupMilestonesTests: XCTestCase {
    func testCaptureRequiresExplicitDiagnosticsAndOnDemandVideo() {
        XCTAssertFalse(MPVStartupMilestones.shouldCapture(
            diagnosticsEnabled: false, isAudioOnly: false, isLiveStream: false))
        XCTAssertFalse(MPVStartupMilestones.shouldCapture(
            diagnosticsEnabled: true, isAudioOnly: true, isLiveStream: false))
        XCTAssertFalse(MPVStartupMilestones.shouldCapture(
            diagnosticsEnabled: true, isAudioOnly: false, isLiveStream: true))
        XCTAssertTrue(MPVStartupMilestones.shouldCapture(
            diagnosticsEnabled: true, isAudioOnly: false, isLiveStream: false))
    }

    func testTimingsUseLoadSubmissionAndFirstOccurrenceOfEachMilestone() {
        var trace = MPVStartupMilestones(loadSubmittedAt: 10)
        trace.record(.fileLoaded, at: 10.25)
        trace.record(.fileLoaded, at: 10.5)
        trace.record(.videoReconfigured, at: 10.125)
        trace.record(.unpauseRequested, at: 10.375)

        XCTAssertEqual(trace.fields(frameAt: 10.625, sawPlaybackRestart: true), [
            "loadToFileLoadedMs": "250.0",
            "loadToVideoReconfiguredMs": "125.0",
            "loadToUnpauseRequestedMs": "375.0",
            "loadToFrameSignalMs": "625.0",
            "frameSignal": "playbackRestart",
        ])
    }

    func testMissingOrOutOfWindowMilestonesAreNotReportedAsZero() {
        var trace = MPVStartupMilestones(loadSubmittedAt: 10)
        trace.record(.fileLoaded, at: 9)
        trace.record(.unpauseRequested, at: 11)

        XCTAssertEqual(trace.fields(frameAt: 10.5, sawPlaybackRestart: false), [
            "loadToFrameSignalMs": "500.0",
            "frameSignal": "timePos",
        ])
    }
}
