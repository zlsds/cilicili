import Foundation
import SwiftUI
import XCTest

@testable import bili

final class PlayerSeekUndoStateTests: XCTestCase {
    private let a = PlayerSeekUndoScope.mobile(generation: 1, network: 2)
    private let b = PlayerSeekUndoScope.mobile(generation: 2, network: 2)
    private let changedNetwork = PlayerSeekUndoScope.mobile(generation: 1, network: 3)

    func testTapAndDragRetainActualOriginalOnlyOnCommit() {
        var state = PlayerSeekUndoState()
        let t = ContinuousClock.now
        state.begin(time: 45, scope: a, now: t)
        state.begin(time: 87, scope: a, now: t) // preview must not replace capture
        XCTAssertNil(state.entry)
        state.commit(progress: 0.80, duration: 200, scope: a, now: t)
        XCTAssertEqual(state.entry?.originalTime, 45)
        XCTAssertEqual(state.take(duration: 200, scope: a, now: t), 0.225)
        XCTAssertNil(state.take(duration: 200, scope: a, now: t))
    }

    func testConsecutiveCommitsExtendOneOriginalAndExpiryStartsFresh() {
        var state = PlayerSeekUndoState()
        let t = ContinuousClock.now
        state.begin(time: 20, scope: a, now: t)
        state.commit(progress: 0.5, duration: 100, scope: a, now: t)
        state.begin(time: 50, scope: a, now: t.advanced(by: .seconds(6)))
        state.commit(progress: 0.8, duration: 100, scope: a, now: t.advanced(by: .seconds(6)))
        XCTAssertEqual(state.entry?.originalTime, 20)
        XCTAssertEqual(state.entry?.expiresAt, t.advanced(by: .seconds(14)))
        state.expire(now: t.advanced(by: .seconds(14)))
        XCTAssertNil(state.entry)
        state.begin(time: 88, scope: a, now: t.advanced(by: .seconds(15)))
        state.commit(progress: 0.2, duration: 100, scope: a, now: t.advanced(by: .seconds(15)))
        XCTAssertEqual(state.entry?.originalTime, 88)
    }

    func testCancelledPreviewAndAutomaticCommitCannotCreateUndo() {
        var state = PlayerSeekUndoState()
        let t = ContinuousClock.now
        state.commit(progress: 0.5, duration: 100, scope: a, now: t)
        XCTAssertNil(state.entry)
        state.begin(time: 20, scope: a, now: t)
        state.cancel()
        state.commit(progress: 0.5, duration: 100, scope: a, now: t)
        XCTAssertNil(state.entry)
        state.begin(time: 20, scope: a, now: t)
        state.commit(progress: 0.201, duration: 100, scope: a, now: t)
        XCTAssertNil(state.entry)
    }

    func testUndoPlacementUsesMeasuredGapOnlyWhenSafe() {
        func fits(_ width: CGFloat, center: Bool = false, row: CGFloat = 34,
                  spacing: CGFloat = 8, overflow: CGFloat = 2) -> Bool {
            PlayerSeekUndoPlacementPolicy.canUseControlRowGap(
                width: width, hasCenterAccessory: center, rowHeight: row,
                verticalSpacing: spacing, sliderBottomHitOverflow: overflow)
        }
        XCTAssertFalse(fits(147))
        XCTAssertTrue(fits(148))
        XCTAssertTrue(fits(220))
        XCTAssertFalse(fits(220, center: true))
        XCTAssertFalse(fits(220, row: 32, spacing: 6))
        XCTAssertTrue(fits(220, row: 32, spacing: 8))
        XCTAssertFalse(fits(220, row: 34, spacing: 6, overflow: 8))
        XCTAssertTrue(fits(220, row: 44, spacing: 8, overflow: 8))
        XCTAssertEqual(PlayerSeekUndoPlacementPolicy.touchHeight, 44)
        XCTAssertGreaterThanOrEqual(PlayerSeekUndoPlacementPolicy.fallbackClearance, 14)
    }

    @MainActor func testUndoGapKeepsSharedAdaptiveSelectorHitClearance() {
        let rows: [PlayerNativeControlMetrics] = [
            .portrait, .landscape,
            .adaptive(for: CGSize(width: 390, height: 844)),
            .adaptive(for: CGSize(width: 1194, height: 834), horizontalSizeClass: .regular),
        ]
        let enoughWidth = PlayerSeekUndoPlacementPolicy.minimumGapWidth
        let sliderOverflow: CGFloat = 2
        for metrics in rows {
            // The selector now draws at the existing transport row height,
            // but still reserves the same 44pt touch envelope around it.
            let spacing = max(0, (PlayerSeekUndoPlacementPolicy.touchHeight - metrics.controlHeight) / 2) + sliderOverflow
            XCTAssertTrue(PlayerSeekUndoPlacementPolicy.canUseControlRowGap(
                width: enoughWidth, hasCenterAccessory: false, rowHeight: metrics.controlHeight,
                verticalSpacing: spacing, sliderBottomHitOverflow: sliderOverflow))
            XCTAssertFalse(PlayerSeekUndoPlacementPolicy.canUseControlRowGap(
                width: enoughWidth - 1, hasCenterAccessory: false, rowHeight: metrics.controlHeight,
                verticalSpacing: spacing, sliderBottomHitOverflow: sliderOverflow))
            XCTAssertFalse(PlayerSeekUndoPlacementPolicy.canUseControlRowGap(
                width: enoughWidth, hasCenterAccessory: false, rowHeight: metrics.controlHeight,
                verticalSpacing: spacing - 1, sliderBottomHitOverflow: sliderOverflow))
        }
    }

    func testScopeMismatchAndDurationShrinkFailClosedOrClamp() {
        var state = PlayerSeekUndoState()
        let t = ContinuousClock.now
        state.begin(time: 20, scope: a, now: t)
        state.commit(progress: 0.5, duration: 100, scope: b, now: t)
        XCTAssertNil(state.entry)
        state.begin(time: 55, scope: a, now: t)
        state.commit(progress: 0.1, duration: 100, scope: a, now: t)
        XCTAssertNil(state.take(duration: 100, scope: changedNetwork, now: t))
        XCTAssertNil(state.entry)
        let mac = PlayerSeekUndoScope.desktop(attempt: UUID(), network: 2)
        let replacement = PlayerSeekUndoScope.desktop(attempt: UUID(), network: 2)
        state.begin(time: 55, scope: mac, now: t)
        state.commit(progress: 0.1, duration: 100, scope: mac, now: t)
        XCTAssertNil(state.take(duration: 100, scope: replacement, now: t))
        state.begin(time: 55, scope: mac, now: t)
        state.commit(progress: 0.1, duration: 100, scope: mac, now: t)
        XCTAssertEqual(state.take(duration: 30, scope: mac, now: t), 1)
        XCTAssertNil(state.entry)
    }

    func testSeekUndoPresentationMatchesUnifiedReturnNoticeCopyAndStyle() {
        XCTAssertEqual(PlayerSeekUndoPresentation.timestampText(for: 0), "00:00")
        XCTAssertEqual(PlayerSeekUndoPresentation.timestampText(for: 142), "02:22")
        XCTAssertEqual(PlayerSeekUndoPresentation.timestampText(for: 3742), "1:02:22")
        XCTAssertEqual(PlayerSeekUndoPresentation.returnTitle(for: 0), "回到 00:00")
        XCTAssertEqual(PlayerSeekUndoPresentation.returnTitle(for: 141.7), "回到 02:22")
        XCTAssertEqual(PlayerSeekUndoPresentation.returnTitle(for: 3742), "回到 1:02:22")
        XCTAssertEqual(PlayerSeekUndoPresentation.returnTitle(for: -5), "回到 00:00")
        XCTAssertEqual(PlayerSeekUndoPresentation.returnTitle(for: .nan), "回到 00:00")
        XCTAssertEqual(PlayerActionNoticeStyle.glassMinHeight, 40)
        XCTAssertEqual(PlayerActionNoticeStyle.touchMinHeight, 44)
        XCTAssertEqual(PlayerActionNoticeStyle.overlayBottomPaddingWithControls, 106)
        XCTAssertEqual(PlayerActionNoticeStyle.overlayBottomPaddingWithoutControls, 20)
        XCTAssertEqual(PlayerActionNoticeStyle.noticeStackSpacing, 8)
    }

    func testLandscapeFullscreenSponsorNoticeClearsSeekUndoPillWithZeroOverlap() {
        let bottomInset: CGFloat = 21
        let standardControlsTop = bottomInset + 2 + 44 + 8 + PlayerNativeProgressSlider.bottomEdgeLayoutHeight
        let seekUndoTopStandard = standardControlsTop
            + PlayerSeekUndoPlacementPolicy.fallbackClearance
            + PlayerSeekUndoPlacementPolicy.touchHeight
        let chapterProgressControlsTop = bottomInset + 2 + 44 + 8 + 44
        let seekUndoTopWithChapterChip = chapterProgressControlsTop
            + PlayerSeekUndoPlacementPolicy.fallbackClearance
            + PlayerSeekUndoPlacementPolicy.touchHeight

        // When state.contentInsets.bottom == 0 in landscape fullscreen, fullscreenBottomInset lifts SponsorBlock.
        let sponsorBottom = PlayerActionNoticeStyle.sponsorBottomClearance(
            contentBottomInset: 0,
            fullscreenBottomInset: bottomInset,
            controlsBottomLift: 0,
            showsActivePlaybackControls: true,
            hasActiveSeekUndo: true)
        XCTAssertEqual(sponsorBottom, 179)
        XCTAssertGreaterThanOrEqual(sponsorBottom, seekUndoTopStandard)
        XCTAssertGreaterThanOrEqual(sponsorBottom, seekUndoTopWithChapterChip)

        let sponsorWithoutSeekUndo = PlayerActionNoticeStyle.sponsorBottomClearance(
            contentBottomInset: 0,
            fullscreenBottomInset: bottomInset,
            controlsBottomLift: 0,
            showsActivePlaybackControls: true,
            hasActiveSeekUndo: false)
        XCTAssertEqual(sponsorWithoutSeekUndo, 127)
        XCTAssertGreaterThan(sponsorWithoutSeekUndo, chapterProgressControlsTop)
    }
}
