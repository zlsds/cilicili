import CoreGraphics
import XCTest

@testable import bili

final class LowThresholdPullToRefreshTests: XCTestCase {
    func testTriggerThresholdIsStrictlyLowerThanDefaultUIKitThreshold() {
        XCTAssertLessThan(LowThresholdPullToRefreshPolicy.triggerOverscrollDistance, 65)
        XCTAssertEqual(LowThresholdPullToRefreshPolicy.triggerOverscrollDistance, 52)
        XCTAssertEqual(LowThresholdPullToRefreshPolicy.minimumDragDownTranslation, 42)
        XCTAssertEqual(LowThresholdPullToRefreshPolicy.maximumHorizontalRatio, 0.65)
    }

    func testTriggersAtThresholdWithIntentionalDownwardVerticalDrag() {
        XCTAssertTrue(
            LowThresholdPullToRefreshPolicy.shouldArm(
                topOverscroll: 52,
                verticalTranslation: 42,
                horizontalTranslation: 0,
                isAlreadyRefreshing: false))
        XCTAssertTrue(
            LowThresholdPullToRefreshPolicy.shouldTrigger(
                topOverscroll: 52,
                verticalTranslation: 42,
                horizontalTranslation: 0,
                isAlreadyRefreshing: false))
        XCTAssertTrue(
            LowThresholdPullToRefreshPolicy.shouldTrigger(
                topOverscroll: 68,
                verticalTranslation: 90,
                horizontalTranslation: -24,
                isAlreadyRefreshing: false))
    }

    func testDoesNotTriggerBelowOverscrollOrTranslationThreshold() {
        XCTAssertFalse(
            LowThresholdPullToRefreshPolicy.shouldTrigger(
                topOverscroll: 51.5,
                verticalTranslation: 80,
                horizontalTranslation: 0,
                isAlreadyRefreshing: false))
        XCTAssertFalse(
            LowThresholdPullToRefreshPolicy.shouldTrigger(
                topOverscroll: 60,
                verticalTranslation: 41.5,
                horizontalTranslation: 0,
                isAlreadyRefreshing: false))
    }

    func testRejectsHorizontalAndDiagonalSwipes() {
        XCTAssertFalse(
            LowThresholdPullToRefreshPolicy.shouldTrigger(
                topOverscroll: 60,
                verticalTranslation: 60,
                horizontalTranslation: 40, // 40 > 60 * 0.65 (39)
                isAlreadyRefreshing: false))
        XCTAssertFalse(
            LowThresholdPullToRefreshPolicy.shouldTrigger(
                topOverscroll: 60,
                verticalTranslation: 60,
                horizontalTranslation: -40,
                isAlreadyRefreshing: false))
        XCTAssertTrue(
            LowThresholdPullToRefreshPolicy.shouldTrigger(
                topOverscroll: 60,
                verticalTranslation: 60,
                horizontalTranslation: 39, // 39 <= 60 * 0.65 (39)
                isAlreadyRefreshing: false))
    }

    func testRejectsWhenAlreadyRefreshingUpwardOrNonFinite() {
        XCTAssertFalse(
            LowThresholdPullToRefreshPolicy.shouldTrigger(
                topOverscroll: 80,
                verticalTranslation: 100,
                horizontalTranslation: 0,
                isAlreadyRefreshing: true))
        XCTAssertFalse(
            LowThresholdPullToRefreshPolicy.shouldTrigger(
                topOverscroll: 80,
                verticalTranslation: -50,
                horizontalTranslation: 0,
                isAlreadyRefreshing: false))
        XCTAssertFalse(
            LowThresholdPullToRefreshPolicy.shouldTrigger(
                topOverscroll: .nan,
                verticalTranslation: 80,
                horizontalTranslation: 0,
                isAlreadyRefreshing: false))
        XCTAssertFalse(
            LowThresholdPullToRefreshPolicy.shouldTrigger(
                topOverscroll: 80,
                verticalTranslation: .infinity,
                horizontalTranslation: 0,
                isAlreadyRefreshing: false))
        XCTAssertFalse(
            LowThresholdPullToRefreshPolicy.shouldTrigger(
                topOverscroll: 80,
                verticalTranslation: 80,
                horizontalTranslation: .nan,
                isAlreadyRefreshing: false))
    }
}
