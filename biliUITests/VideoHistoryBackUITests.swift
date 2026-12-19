import XCTest

final class VideoHistoryBackUITests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }
    @MainActor func testShortTapStepsBackOneVideo() {
        let app = launch()
        app.buttons["history.fixture.open"].tap()
        next(in: app)
        next(in: app)
        back(in: app).tap()
        XCTAssertTrue(app.staticTexts["history.fixture.title"].waitForExistence(timeout: 3))
        XCTAssertEqual(app.staticTexts["history.fixture.title"].label, "Video B")
        back(in: app).tap()
        XCTAssertEqual(app.staticTexts["history.fixture.title"].label, "Video A")
        back(in: app).tap()
        XCTAssertTrue(app.buttons["history.fixture.open"].waitForExistence(timeout: 3))
    }
    @MainActor func testShortTapPreservesInstanceAndCommentSelection() {
        let app = launch()
        app.buttons["history.fixture.open"].tap()
        next(in: app)
        let instance = app.staticTexts["history.fixture.instance"].label
        app.buttons["评论"].firstMatch.tap()
        next(in: app)
        back(in: app).tap()
        XCTAssertTrue(app.buttons["history.fixture.next"].waitForExistence(timeout: 3))
        XCTAssertEqual(app.staticTexts["history.fixture.instance"].label, instance)
        XCTAssertEqual(app.staticTexts["history.fixture.selection"].label, "comments")
    }
    @MainActor func testLongPressFromVideoChainReturnsToOriginOnce() {
        let app = launch()
        app.buttons["history.fixture.open"].tap()
        next(in: app)
        next(in: app)
        back(in: app).press(forDuration: 1)
        XCTAssertTrue(app.buttons["history.fixture.open"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.staticTexts["history.fixture.title"].exists)
        XCTAssertFalse(app.buttons["video.detail.history.depth.2"].exists)
    }
    @MainActor func testLongPressFromSingleVideoReturnsToOrigin() {
        let app = launch()
        app.buttons["history.fixture.open"].tap()
        XCTAssertTrue(app.buttons["history.fixture.next"].waitForExistence(timeout: 3))
        back(in: app).press(forDuration: 1)
        XCTAssertTrue(app.buttons["history.fixture.open"].waitForExistence(timeout: 3))
    }
    @MainActor func testLongPressPreservesOriginalEntryFilterAndCommentsTab() {
        let app = launch(extra: ["--history-dynamic"])
        let filter = app.buttons["history.fixture.filter"]
        XCTAssertTrue(filter.waitForExistence(timeout: 3))
        XCTAssertEqual(filter.label, "筛选：全部")
        filter.tap()
        XCTAssertEqual(filter.label, "筛选：仅视频")
        app.buttons["history.fixture.open"].tap()
        next(in: app)
        app.buttons["评论"].firstMatch.tap()
        back(in: app).press(forDuration: 1)
        XCTAssertTrue(app.buttons["history.fixture.open"].waitForExistence(timeout: 3))
        XCTAssertEqual(app.buttons["history.fixture.filter"].label, "筛选：仅视频")
    }
    @MainActor func testMixedLongPressReturnsToNonVideoPrefixAndEdgeSwipeStillWorks() {
        let app = launch(extra: ["--history-mixed"])
        app.buttons["history.fixture.open"].tap()
        app.buttons["history.fixture.owner"].tap()
        app.buttons["history.fixture.video"].tap()
        next(in: app)
        back(in: app).press(forDuration: 1)
        XCTAssertTrue(app.buttons["history.fixture.video"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.staticTexts["history.fixture.title"].exists)
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: 0.5))
        start.press(
            forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)),
            withVelocity: .slow, thenHoldForDuration: 0.2)
        XCTAssertTrue(
            app.buttons["history.fixture.owner"].waitForExistence(timeout: 8),
            "System edge swipe did not return to the uploader page.\n\(app.debugDescription)")
    }
    @MainActor func testNonVideoBackKeepsHistoryMenu() {
        let app = launch(extra: ["--history-mixed", "--history-non-video-back"])
        app.buttons["history.fixture.open"].tap()
        app.buttons["history.fixture.owner"].tap()
        let nonVideoBack = app.buttons["navigation.bottomBar.back"]
        XCTAssertTrue(nonVideoBack.waitForExistence(timeout: 3), app.debugDescription)
        nonVideoBack.press(forDuration: 1)
        let previous = app.buttons["video.detail.history.depth.1"]
        XCTAssertTrue(previous.waitForExistence(timeout: 3), app.debugDescription)
        XCTAssertEqual(previous.label, "搜索结果")
        XCTAssertEqual(app.buttons["video.detail.history.depth.0"].label, "搜索")
        previous.tap()
        XCTAssertTrue(app.buttons["history.fixture.owner"].waitForExistence(timeout: 3))
    }
    @MainActor func testProfileSheetVideoLongPressDoesNotExitCoveredRootVideo() {
        let app = launch(extra: ["--history-profile-sheet"])
        app.buttons["history.fixture.open"].tap()
        XCTAssertTrue(title("Video A", in: app).waitForExistence(timeout: 3), app.debugDescription)
        let rootInstance = app.staticTexts["history.fixture.instance"].label
        let openProfile = app.buttons["history.fixture.profile.open"]
        XCTAssertTrue(openProfile.waitForExistence(timeout: 3), app.debugDescription)
        openProfile.tap()
        XCTAssertTrue(app.staticTexts["history.fixture.profile"].waitForExistence(timeout: 3), app.debugDescription)
        let profileVideo = app.buttons["history.fixture.profile.video"]
        XCTAssertTrue(profileVideo.waitForExistence(timeout: 3), app.debugDescription)
        profileVideo.tap()
        XCTAssertTrue(title("Video Profile B", in: app).waitForExistence(timeout: 3), app.debugDescription)
        let profileBack = app.buttons["video.detail.history-back"].firstMatch
        XCTAssertTrue(profileBack.waitForExistence(timeout: 3), app.debugDescription)
        profileBack.press(forDuration: 1)
        let close = app.buttons["history.fixture.profile.close"]
        XCTAssertTrue(close.waitForExistence(timeout: 3), app.debugDescription)
        close.tap()
        XCTAssertTrue(title("Video A", in: app).waitForExistence(timeout: 3), app.debugDescription)
        XCTAssertFalse(title("Video Profile B", in: app).exists)
        XCTAssertTrue(
            app.staticTexts.matching(
                NSPredicate(format: "identifier == %@ AND label == %@", "history.fixture.instance", rootInstance)
            ).firstMatch.exists, app.debugDescription)
        XCTAssertFalse(app.buttons["history.fixture.open"].exists)
    }
    @MainActor private func launch(extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test-fixture", "historyBack", "--ui-test-enable-animations"] + extra
        app.launch()
        XCTAssertTrue(app.buttons["history.fixture.open"].waitForExistence(timeout: 5))
        return app
    }
    @MainActor private func back(in app: XCUIApplication) -> XCUIElement {
        let button = app.buttons["video.detail.history-back"]
        XCTAssertTrue(button.waitForExistence(timeout: 3))
        return button
    }
    @MainActor private func next(in app: XCUIApplication) {
        let button = app.buttons["history.fixture.next"]
        XCTAssertTrue(button.waitForExistence(timeout: 3))
        button.tap()
    }
    @MainActor private func title(_ label: String, in app: XCUIApplication) -> XCUIElement {
        app.staticTexts.matching(
            NSPredicate(format: "identifier == %@ AND label == %@", "history.fixture.title", label)
        ).firstMatch
    }
}
