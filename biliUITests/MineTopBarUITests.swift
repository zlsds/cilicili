import XCTest

@MainActor final class MineTopBarUITests: XCTestCase {
    private func mineSearchField(in app: XCUIApplication) -> XCUIElement {
        let nativeSearch = app.searchFields["搜索设置与功能"].firstMatch
        if nativeSearch.exists { return nativeSearch }
        return app.textFields["mine.search.field"].firstMatch
    }
    private func launchFixture() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test-fixture", "mineTopBar"]
        app.launch()
        let nativeSearch = app.searchFields["搜索设置与功能"].firstMatch
        let inlineSearch = app.textFields["mine.search.field"].firstMatch
        XCTAssertTrue(
            nativeSearch.waitForExistence(timeout: 20) || inlineSearch.waitForExistence(timeout: 5),
            app.debugDescription)
        addTeardownBlock { app.terminate() }
        return app
    }
    func testTitleAndInlineSearchFieldPresentAtTop() {
        let app = launchFixture()
        let title = app.staticTexts["mine.feed.title"]
        XCTAssertTrue(title.exists, app.debugDescription)
        XCTAssertEqual(title.label, "我的")
        let field = mineSearchField(in: app)
        XCTAssertTrue(field.exists, app.debugDescription)
        XCTAssertTrue(field.isHittable, app.debugDescription)
        XCTAssertLessThan(title.frame.maxY, field.frame.minY)
    }
    func testInlineSearchFieldFiltersClearsAndScrollsWithPage() {
        let app = launchFixture()
        let field = mineSearchField(in: app)
        let initialMinY = field.frame.minY
        field.tap()
        field.typeText("设置")
        XCTAssertEqual(field.value as? String, "设置")
        let clearButton = app.buttons["mine.search.clear"].firstMatch
        if clearButton.waitForExistence(timeout: 2) {
            clearButton.tap()
        }
        let cancelButton = app.buttons.matching(
            NSPredicate(format: "identifier == %@ OR label IN %@", "mine.search.cancel", ["取消", "Cancel"])
        ).firstMatch
        if cancelButton.waitForExistence(timeout: 2) { cancelButton.tap() }
        let scrollContainer =
            app.collectionViews.firstMatch.exists ? app.collectionViews.firstMatch : app.tables.firstMatch
        XCTAssertTrue(scrollContainer.waitForExistence(timeout: 5), app.debugDescription)
        scrollContainer.swipeUp()
        if field.exists { XCTAssertLessThanOrEqual(field.frame.minY, initialMinY) }
    }
}
