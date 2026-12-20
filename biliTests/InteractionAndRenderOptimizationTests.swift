import CoreGraphics
import Foundation
import XCTest

@testable import bili

final class InteractionAndRenderOptimizationTests: XCTestCase {
    @MainActor
    func testSearchTitleScrollSampleQuantizesAndClampsPastFadeZone() {
        let maxSum = FeedChromeTitleState.fadeDistance + 4
        let stepA = SearchTitleScrollSample.quantized(sum: 10.1, insetsTop: 59.2)
        let stepB = SearchTitleScrollSample.quantized(sum: 10.2, insetsTop: 59.1)
        let stepC = SearchTitleScrollSample.quantized(sum: 10.6, insetsTop: 59.2)
        XCTAssertEqual(stepA, stepB, "Within the fade zone, samples within a 0.5pt bucket should match")
        XCTAssertNotEqual(stepA, stepC, "Distinct 0.5pt steps in the fade zone should be preserved")
        XCTAssertEqual(stepA.insetsTop, 59.0, accuracy: 0.001)

        let deepA = SearchTitleScrollSample.quantized(sum: maxSum + 12, insetsTop: 59)
        let deepB = SearchTitleScrollSample.quantized(sum: maxSum + 4_200, insetsTop: 59)
        XCTAssertEqual(deepA, deepB, "Samples past fadeDistance + 4 should clamp to stop deep-scroll churn")
        XCTAssertEqual(deepA.sum, maxSum, accuracy: 0.001)
    }

    @MainActor
    func testAccountLibraryTitleScrollSampleQuantizesAndClampsPastFadeZone() {
        let maxSum = FeedChromeTitleState.fadeDistance + 4
        let stepA = AccountLibraryTitleScrollSample.quantized(sum: 8.1, insetsTop: 47.2)
        let stepB = AccountLibraryTitleScrollSample.quantized(sum: 8.2, insetsTop: 47.1)
        let stepC = AccountLibraryTitleScrollSample.quantized(sum: 8.6, insetsTop: 47.2)
        XCTAssertEqual(stepA, stepB)
        XCTAssertNotEqual(stepA, stepC)
        XCTAssertEqual(stepA.insetsTop, 47.0, accuracy: 0.001)

        let deepA = AccountLibraryTitleScrollSample.quantized(sum: maxSum + 1, insetsTop: 47)
        let deepB = AccountLibraryTitleScrollSample.quantized(sum: maxSum + 9_000, insetsTop: 47)
        XCTAssertEqual(deepA, deepB)
        XCTAssertEqual(deepA.sum, maxSum, accuracy: 0.001)
    }

    func testDynamicWaterfallCardVisualModelEqualityAndChangeDetection() {
        let coverURL = URL(string: "https://i0.hdslb.com/bfs/archive/cover.jpg@480w_300h.webp")!
        let request = DynamicWaterfallCoverRequest(url: coverURL, fallbackURL: nil, targetPixelSize: 480)
        let base = DynamicWaterfallCardVisualModel(
            cellID: "dyn-1", cardWidth: 180, uniformVideoCardHeight: false, cardCornerRadius: 16,
            headline: "测试动态标题", authorName: "测试 UP", coverRequest: request, aspectRatio: 1.6,
            badgeText: "番剧", isLiveBadge: false, durationText: "03:21", isForward: false,
            forcesHighContrastBadge: false, titleHeight: 38, textOnlyHeight: nil)
        let identical = DynamicWaterfallCardVisualModel(
            cellID: "dyn-1", cardWidth: 180, uniformVideoCardHeight: false, cardCornerRadius: 16,
            headline: "测试动态标题", authorName: "测试 UP", coverRequest: request, aspectRatio: 1.6,
            badgeText: "番剧", isLiveBadge: false, durationText: "03:21", isForward: false,
            forcesHighContrastBadge: false, titleHeight: 38, textOnlyHeight: nil)
        XCTAssertEqual(base, identical)

        let headlineChanged = DynamicWaterfallCardVisualModel(
            cellID: "dyn-1", cardWidth: 180, uniformVideoCardHeight: false, cardCornerRadius: 16,
            headline: "更新后的标题", authorName: "测试 UP", coverRequest: request, aspectRatio: 1.6,
            badgeText: "番剧", isLiveBadge: false, durationText: "03:21", isForward: false,
            forcesHighContrastBadge: false, titleHeight: 38, textOnlyHeight: nil)
        XCTAssertNotEqual(base, headlineChanged)

        let badgeChanged = DynamicWaterfallCardVisualModel(
            cellID: "dyn-1", cardWidth: 180, uniformVideoCardHeight: false, cardCornerRadius: 16,
            headline: "测试动态标题", authorName: "测试 UP", coverRequest: request, aspectRatio: 1.6,
            badgeText: "直播中", isLiveBadge: true, durationText: "03:21", isForward: false,
            forcesHighContrastBadge: false, titleHeight: 38, textOnlyHeight: nil)
        XCTAssertNotEqual(base, badgeChanged)

        let widthChanged = DynamicWaterfallCardVisualModel(
            cellID: "dyn-1", cardWidth: 220, uniformVideoCardHeight: false, cardCornerRadius: 16,
            headline: "测试动态标题", authorName: "测试 UP", coverRequest: request, aspectRatio: 1.6,
            badgeText: "番剧", isLiveBadge: false, durationText: "03:21", isForward: false,
            forcesHighContrastBadge: false, titleHeight: 38, textOnlyHeight: nil)
        XCTAssertNotEqual(base, widthChanged)
    }

    func testPlayerNativeProgressSliderClampedProgress() {
        XCTAssertEqual(PlayerNativeProgressSlider.clampedProgress(-0.25), 0, accuracy: 0.0001)
        XCTAssertEqual(PlayerNativeProgressSlider.clampedProgress(0), 0, accuracy: 0.0001)
        XCTAssertEqual(PlayerNativeProgressSlider.clampedProgress(0.42), 0.42, accuracy: 0.0001)
        XCTAssertEqual(PlayerNativeProgressSlider.clampedProgress(1), 1, accuracy: 0.0001)
        XCTAssertEqual(PlayerNativeProgressSlider.clampedProgress(1.8), 1, accuracy: 0.0001)
        XCTAssertEqual(PlayerNativeProgressSlider.clampedProgress(.nan), 0, accuracy: 0.0001)
        XCTAssertEqual(PlayerNativeProgressSlider.clampedProgress(.infinity), 0, accuracy: 0.0001)
        XCTAssertEqual(PlayerNativeProgressSlider.clampedProgress(-.infinity), 0, accuracy: 0.0001)
    }
}
