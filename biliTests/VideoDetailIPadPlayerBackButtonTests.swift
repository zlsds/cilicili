import UIKit
import XCTest
@testable import bili

final class VideoDetailIPadPlayerBackButtonTests: XCTestCase {
    func testEmbeddedTopLeadingBackButtonVisibilityPolicy() {
        XCTAssertFalse(
            VideoDetailIPadPlayerBackButtonPolicy.showsEmbeddedTopLeadingBackButton(
                userInterfaceIdiom: .pad,
                isPortraitFeedChromeActive: false,
                showsFullscreenStatusControls: false,
                hasBackAction: true
            )
        )
        XCTAssertFalse(
            VideoDetailIPadPlayerBackButtonPolicy.showsEmbeddedTopLeadingBackButton(
                userInterfaceIdiom: .phone,
                isPortraitFeedChromeActive: false,
                showsFullscreenStatusControls: false,
                hasBackAction: true
            )
        )
        XCTAssertFalse(
            VideoDetailIPadPlayerBackButtonPolicy.showsEmbeddedTopLeadingBackButton(
                userInterfaceIdiom: .pad,
                isPortraitFeedChromeActive: true,
                showsFullscreenStatusControls: false,
                hasBackAction: true
            )
        )
        XCTAssertFalse(
            VideoDetailIPadPlayerBackButtonPolicy.showsEmbeddedTopLeadingBackButton(
                userInterfaceIdiom: .pad,
                isPortraitFeedChromeActive: false,
                showsFullscreenStatusControls: true,
                hasBackAction: true
            )
        )
        XCTAssertFalse(
            VideoDetailIPadPlayerBackButtonPolicy.showsEmbeddedTopLeadingBackButton(
                userInterfaceIdiom: .pad,
                isPortraitFeedChromeActive: false,
                showsFullscreenStatusControls: false,
                hasBackAction: false
            )
        )
    }

    func testFullscreenStatusBarBackButtonVisibilityAndShortTapPolicy() {
        XCTAssertTrue(
            VideoDetailIPadPlayerBackButtonPolicy.showsFullscreenStatusBarBackButton(
                userInterfaceIdiom: .pad,
                hasBackAction: true
            )
        )
        XCTAssertFalse(
            VideoDetailIPadPlayerBackButtonPolicy.showsFullscreenStatusBarBackButton(
                userInterfaceIdiom: .phone,
                hasBackAction: true
            )
        )
        XCTAssertFalse(
            VideoDetailIPadPlayerBackButtonPolicy.showsFullscreenStatusBarBackButton(
                userInterfaceIdiom: .pad,
                hasBackAction: false
            )
        )
        XCTAssertEqual(
            VideoDetailIPadPlayerBackButtonPolicy.shortTapActionKind(isFullscreenActive: false),
            .navigateBack
        )
        XCTAssertEqual(
            VideoDetailIPadPlayerBackButtonPolicy.shortTapActionKind(isFullscreenActive: true),
            .exitFullscreen
        )
    }
}
