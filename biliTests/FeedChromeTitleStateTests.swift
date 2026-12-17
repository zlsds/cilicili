import SwiftUI
import UIKit
import XCTest

@testable import bili

final class FeedChromeTitleStateTests: XCTestCase {
    private let restingInset: CGFloat = 118
    func testProgressClampsAtFadeDistance() {
        XCTAssertEqual(FeedChromeTitleState.progress(forContentOffsetY: -12), 0)
        XCTAssertEqual(FeedChromeTitleState.progress(forContentOffsetY: 0), 0)
        XCTAssertEqual(
            FeedChromeTitleState.progress(forContentOffsetY: FeedChromeTitleState.fadeDistance / 2), 0.5,
            accuracy: 0.0001)
        XCTAssertEqual(FeedChromeTitleState.progress(forContentOffsetY: FeedChromeTitleState.fadeDistance), 1)
        XCTAssertEqual(FeedChromeTitleState.progress(forContentOffsetY: 400), 1)
    }
    func testStateIgnoresNegativeOffsetsAndSmallDeltas() {
        let state = FeedChromeTitleState()
        state.update(scrollSum: -40, insetsTop: restingInset)
        XCTAssertEqual(state.progress, 0)
        state.update(scrollSum: FeedChromeTitleState.fadeDistance / 2, insetsTop: restingInset)
        XCTAssertEqual(state.progress, 0.5, accuracy: 0.0001)
        state.update(scrollSum: FeedChromeTitleState.fadeDistance / 2 + 0.05, insetsTop: restingInset)
        XCTAssertEqual(state.progress, 0.5, accuracy: 0.0001)
    }
    func testResetRestoresVisibleTitle() {
        let state = FeedChromeTitleState()
        state.update(scrollSum: FeedChromeTitleState.fadeDistance, insetsTop: restingInset)
        XCTAssertEqual(state.progress, 1)
        state.reset()
        XCTAssertEqual(state.progress, 0)
    }
    func testRefreshInsetInflationFreezesTitleVisible() {
        let state = FeedChromeTitleState()
        // Establish the resting inset.
        state.update(scrollSum: 0, insetsTop: restingInset)
        // Pull-to-refresh inflates the top inset while the raw offset has not
        // compensated, so the sum reads as a downward scroll. The title must
        // stay visible instead of flickering out.
        state.update(scrollSum: 60, insetsTop: restingInset + 60)
        XCTAssertEqual(state.progress, 0)
        state.update(scrollSum: 16, insetsTop: restingInset + 60)
        XCTAssertEqual(state.progress, 0)
        // Once the inset settles back, normal scroll-driven fading resumes.
        state.update(scrollSum: 0, insetsTop: restingInset)
        state.update(scrollSum: FeedChromeTitleState.fadeDistance, insetsTop: restingInset)
        XCTAssertEqual(state.progress, 1)
    }
    func testExplicitRefreshFlagAlsoFreezesTitle() {
        let state = FeedChromeTitleState()
        state.update(scrollSum: 0, insetsTop: restingInset)
        state.update(scrollSum: FeedChromeTitleState.fadeDistance, insetsTop: restingInset)
        XCTAssertEqual(state.progress, 1)
        state.update(scrollSum: 400, insetsTop: restingInset, isRefreshing: true)
        XCTAssertEqual(state.progress, 0)
    }
    func testLayoutInsetIncreaseAfterInitialMountDoesNotDeadlockScrollFade() {
        let state = FeedChromeTitleState()
        // Frame 1 mounts with small top inset (e.g. 12pt) before horizontal navigation bar settles at 94pt.
        state.update(scrollSum: 0, insetsTop: 12)
        // Genuine pull-to-refresh small scrollSum <= insetDelta stays visible.
        state.update(scrollSum: 40, insetsTop: 94)
        XCTAssertEqual(state.progress, 0)
        // Real downward user scroll past the inset delta adopts the new baseline and fades out.
        state.update(scrollSum: 130, insetsTop: 94)
        XCTAssertEqual(state.progress, 1)
    }

    func testDynamicTitleScrollPolicyFixesTitleOnlyOnIPad() {
        XCTAssertTrue(DynamicTitleScrollPolicy.keepsTitleFixedOnScroll(userInterfaceIdiom: .pad))
        XCTAssertFalse(DynamicTitleScrollPolicy.keepsTitleFixedOnScroll(userInterfaceIdiom: .phone))
        XCTAssertEqual(
            DynamicTitleScrollPolicy.effectiveTitleProgress(rawProgress: 0.75, userInterfaceIdiom: .pad), 0)
        XCTAssertEqual(
            DynamicTitleScrollPolicy.effectiveTitleProgress(rawProgress: 0.75, userInterfaceIdiom: .phone), 0.75,
            accuracy: 0.0001)
    }

    @MainActor
    func testDynamicTitleScrollPolicyKeepsTitleStateFixedAcrossIPadLayoutsAndScroll() {
        let state = FeedChromeTitleState()
        XCTAssertNil(DynamicTitleScrollPolicy.scrollDrivenTitleState(state, userInterfaceIdiom: .pad))
        XCTAssertTrue(DynamicTitleScrollPolicy.scrollDrivenTitleState(state, userInterfaceIdiom: .phone) === state)

        // Wide landscape, wide portrait (sidebar), and narrow split view / Slide Over on iPad all use `.pad`.
        for (width, expectsSidebar) in [(CGFloat(1194), true), (CGFloat(834), true), (CGFloat(375), false), (CGFloat(320), false)] {
            let sizeClass: UserInterfaceSizeClass = expectsSidebar ? .regular : .compact
            XCTAssertEqual(
                DynamicFollowingRailLayoutPolicy.usesSidebar(
                    containerWidth: width, horizontalSizeClass: sizeClass, userInterfaceIdiom: .pad),
                expectsSidebar)
            DynamicTitleScrollPolicy.applyScrollSample(
                to: state, scrollSum: 120, insetsTop: restingInset, isRefreshing: false, userInterfaceIdiom: .pad)
            XCTAssertEqual(state.progress, 0, "iPad width \(width) scrolling must keep dynamic title fixed")
            XCTAssertFalse(state.isCompactPillActive)
        }

        // If state had prior non-zero progress, iPad scroll sample resets it back to fixed visible state.
        state.update(scrollSum: FeedChromeTitleState.fadeDistance, insetsTop: restingInset)
        XCTAssertEqual(state.progress, 1)
        DynamicTitleScrollPolicy.applyScrollSample(
            to: state, scrollSum: 80, insetsTop: restingInset, isRefreshing: false, userInterfaceIdiom: .pad)
        XCTAssertEqual(state.progress, 0)
        XCTAssertFalse(state.isCompactPillActive)
    }

    @MainActor
    func testDynamicTitleScrollPolicyPreservesIPhoneScrollDrivenFade() {
        let state = FeedChromeTitleState()
        DynamicTitleScrollPolicy.applyScrollSample(
            to: state, scrollSum: 0, insetsTop: restingInset, isRefreshing: false, userInterfaceIdiom: .phone)
        XCTAssertEqual(state.progress, 0)

        DynamicTitleScrollPolicy.applyScrollSample(
            to: state, scrollSum: FeedChromeTitleState.fadeDistance / 2, insetsTop: restingInset, isRefreshing: false,
            userInterfaceIdiom: .phone)
        XCTAssertEqual(state.progress, 0.5, accuracy: 0.0001)

        DynamicTitleScrollPolicy.applyScrollSample(
            to: state, scrollSum: FeedChromeTitleState.fadeDistance, insetsTop: restingInset, isRefreshing: false,
            userInterfaceIdiom: .phone)
        XCTAssertEqual(state.progress, 1)
        XCTAssertTrue(state.isCompactPillActive)
    }

    @MainActor
    func testDynamicTitleScrollPolicyFixesIPhoneSelectedUPAndRestoresAllFeedBehavior() {
        XCTAssertTrue(
            DynamicTitleScrollPolicy.keepsTitleFixedOnScroll(userInterfaceIdiom: .phone, hasSelectedUP: true))
        XCTAssertFalse(
            DynamicTitleScrollPolicy.keepsTitleFixedOnScroll(userInterfaceIdiom: .phone, hasSelectedUP: false))
        XCTAssertEqual(
            DynamicTitleScrollPolicy.effectiveTitleProgress(
                rawProgress: 0.85, userInterfaceIdiom: .phone, hasSelectedUP: true),
            0)

        let state = FeedChromeTitleState()
        // 1. User scrolls down in 「全部动态」 so title fades out (progress == 1).
        DynamicTitleScrollPolicy.applyScrollSample(
            to: state, scrollSum: FeedChromeTitleState.fadeDistance, insetsTop: restingInset, isRefreshing: false,
            userInterfaceIdiom: .phone, hasSelectedUP: false)
        XCTAssertEqual(state.progress, 1)
        XCTAssertTrue(state.isCompactPillActive)

        // 2. Selecting an UP on iPhone disconnects scroll input and resets stored progress/baseline.
        XCTAssertNil(
            DynamicTitleScrollPolicy.scrollDrivenTitleState(
                state, userInterfaceIdiom: .phone, hasSelectedUP: true))
        state.resetBaseline()
        XCTAssertEqual(state.progress, 0)
        XCTAssertFalse(state.isCompactPillActive)

        // Even if a scroll sample arrives while UP is selected, title stays fixed and visible.
        let pinnedHeaderInset = restingInset + 56
        DynamicTitleScrollPolicy.applyScrollSample(
            to: state, scrollSum: 240, insetsTop: pinnedHeaderInset, isRefreshing: false,
            userInterfaceIdiom: .phone, hasSelectedUP: true)
        XCTAssertEqual(state.progress, 0)
        XCTAssertFalse(state.isCompactPillActive)

        // 3. Returning to 「全部动态」 reconnects scroll input, resets baseline, and restores normal fade.
        XCTAssertTrue(
            DynamicTitleScrollPolicy.scrollDrivenTitleState(
                state, userInterfaceIdiom: .phone, hasSelectedUP: false) === state)
        state.resetBaseline()
        DynamicTitleScrollPolicy.applyScrollSample(
            to: state, scrollSum: 0, insetsTop: restingInset, isRefreshing: false,
            userInterfaceIdiom: .phone, hasSelectedUP: false)
        XCTAssertEqual(state.progress, 0)
        DynamicTitleScrollPolicy.applyScrollSample(
            to: state, scrollSum: FeedChromeTitleState.fadeDistance / 2, insetsTop: restingInset, isRefreshing: false,
            userInterfaceIdiom: .phone, hasSelectedUP: false)
        XCTAssertEqual(state.progress, 0.5, accuracy: 0.0001)
        DynamicTitleScrollPolicy.applyScrollSample(
            to: state, scrollSum: FeedChromeTitleState.fadeDistance, insetsTop: restingInset, isRefreshing: false,
            userInterfaceIdiom: .phone, hasSelectedUP: false)
        XCTAssertEqual(state.progress, 1)
        XCTAssertTrue(state.isCompactPillActive)
    }
}
