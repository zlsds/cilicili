import CoreGraphics
import XCTest

@testable import bili

final class PlayerHUDAndComposerPolishTests: XCTestCase {
    // MARK: - PlayerLevelTracker

    func testLevelTrackerBrightnessAndVolumeSensitivityMultipliers() {
        var brightness = PlayerLevelTracker(start: 0.5, target: .brightness)
        XCTAssertEqual(brightness.sensitivity, 0.5, accuracy: 0.0001)
        XCTAssertEqual(brightness.update(progress: 0.4), 0.7, accuracy: 0.0001)
        XCTAssertEqual(brightness.update(progress: 0.0), 0.5, accuracy: 0.0001)

        var volume = PlayerLevelTracker(start: 0.2, target: .volume)
        XCTAssertEqual(volume.sensitivity, 1.5, accuracy: 0.0001)
        XCTAssertEqual(volume.update(progress: 0.2), 0.5, accuracy: 0.0001)
        XCTAssertEqual(volume.update(progress: 0.4), 0.8, accuracy: 0.0001)
    }

    func testLevelTrackerUpperOvershootReversesImmediatelyWithZeroDeadTravel() {
        var volume = PlayerLevelTracker(start: 0.5, target: .volume)
        // Reach max (0.5 + 0.5 * 1.5 = 1.25 -> 1.0)
        XCTAssertEqual(volume.update(progress: 0.5), 1.0, accuracy: 0.0001)
        // Keep dragging well past the top edge
        XCTAssertEqual(volume.update(progress: 1.2), 1.0, accuracy: 0.0001)
        // Reverse by 0.1 of container height -> must drop immediately by 0.15
        XCTAssertEqual(volume.update(progress: 1.1), 0.85, accuracy: 0.0001)
        XCTAssertEqual(volume.update(progress: 1.0), 0.70, accuracy: 0.0001)
    }

    func testLevelTrackerLowerOvershootReversesImmediatelyWithZeroDeadTravel() {
        var volume = PlayerLevelTracker(start: 0.2, target: .volume)
        // Drag far below 0
        XCTAssertEqual(volume.update(progress: -0.5), 0.0, accuracy: 0.0001)
        XCTAssertEqual(volume.update(progress: -1.0), 0.0, accuracy: 0.0001)
        // Reverse upward by 0.1 -> must rise immediately by 0.15
        XCTAssertEqual(volume.update(progress: -0.9), 0.15, accuracy: 0.0001)
    }

    func testLevelTrackerHandlesNonFiniteInputsAndOutOfRangeStart() {
        var clampedHigh = PlayerLevelTracker(start: 1.8, sensitivity: 1.0)
        XCTAssertEqual(clampedHigh.update(progress: 0), 1.0, accuracy: 0.0001)
        XCTAssertEqual(clampedHigh.update(progress: .nan), 1.0, accuracy: 0.0001)
        XCTAssertEqual(clampedHigh.update(progress: .infinity), 1.0, accuracy: 0.0001)

        var clampedLow = PlayerLevelTracker(start: -0.5, sensitivity: -2.0)
        XCTAssertEqual(clampedLow.sensitivity, 1.0, accuracy: 0.0001)
        XCTAssertEqual(clampedLow.update(progress: 0.25), 0.25, accuracy: 0.0001)
    }

    func testLevelTrackerMidRangeDirectionReversalReanchorsCleanly() {
        var brightness = PlayerLevelTracker(start: 0.5, target: .brightness)
        XCTAssertEqual(brightness.update(progress: 0.4), 0.7, accuracy: 0.0001)
        XCTAssertEqual(brightness.update(progress: 0.2), 0.6, accuracy: 0.0001)
        XCTAssertEqual(brightness.update(progress: 0.6), 0.8, accuracy: 0.0001)
    }

    // MARK: - PlayerHorizontalSeekSensitivity.seekSpan

    func testSeekSpanScalesGracefullyAcrossDurations() {
        XCTAssertEqual(PlayerHorizontalSeekSensitivity.seekSpan(forDuration: 0, containerWidth: 390), 0)
        XCTAssertEqual(PlayerHorizontalSeekSensitivity.seekSpan(forDuration: -10, containerWidth: 390), 0)
        XCTAssertEqual(PlayerHorizontalSeekSensitivity.seekSpan(forDuration: .nan, containerWidth: 390), 0)
        XCTAssertEqual(PlayerHorizontalSeekSensitivity.seekSpan(forDuration: 120, containerWidth: 0), 0)

        // Short clips stay exact (1:1 full-width precision)
        XCTAssertEqual(PlayerHorizontalSeekSensitivity.seekSpan(forDuration: 15, containerWidth: 390), 15)
        XCTAssertEqual(PlayerHorizontalSeekSensitivity.seekSpan(forDuration: 45, containerWidth: 390), 45)

        // Reference checkpoints on the LiLite curve
        let at23Min = PlayerHorizontalSeekSensitivity.seekSpan(forDuration: 1_380, containerWidth: 844)
        let at45Min = PlayerHorizontalSeekSensitivity.seekSpan(forDuration: 2_700, containerWidth: 844)
        let at4Hours = PlayerHorizontalSeekSensitivity.seekSpan(forDuration: 14_400, containerWidth: 844)
        XCTAssertEqual(at23Min, 100, accuracy: 1)
        XCTAssertEqual(at45Min, 120, accuracy: 1)
        XCTAssertGreaterThan(at4Hours, 350)
        XCTAssertLessThan(at4Hours, 410)

        // Monotonic non-decreasing progression
        let samples: [TimeInterval] = [10, 30, 60, 180, 600, 1_380, 2_700, 5_400, 14_400]
        var previous: TimeInterval = 0
        for duration in samples {
            let span = PlayerHorizontalSeekSensitivity.seekSpan(forDuration: duration, containerWidth: 390)
            XCTAssertGreaterThanOrEqual(span, previous, "seekSpan must not decrease at duration=\(duration)")
            XCTAssertLessThanOrEqual(span, duration)
            previous = span
        }
    }

    // MARK: - PlayerFormatChipInfo & PlayerLevelIndicatorState

    func testFormatChipInfoFormattingAndEmptyDetection() {
        XCTAssertNil(PlayerFormatChipInfo.from(diagnostics: .empty))

        XCTAssertEqual(PlayerFormatChipInfo.normalizedCodecName("avc1.640028"), "H.264")
        XCTAssertEqual(PlayerFormatChipInfo.normalizedCodecName("hev1.1.6.L150"), "HEVC")
        XCTAssertEqual(PlayerFormatChipInfo.normalizedCodecName("av01.0.08M.08"), "AV1")
        XCTAssertEqual(PlayerFormatChipInfo.normalizedCodecName("mp4a.40.2"), "AAC")
        XCTAssertEqual(PlayerFormatChipInfo.normalizedCodecName("fLaC"), "FLAC")
        XCTAssertEqual(PlayerFormatChipInfo.normalizedCodecName("ec-3"), "Dolby Digital+")
        XCTAssertEqual(PlayerFormatChipInfo.normalizedCodecName("ac-3"), "Dolby Digital")

        XCTAssertEqual(PlayerFormatChipInfo.formattedBitrate(8_240_000), "8.2 Mbps")
        XCTAssertEqual(PlayerFormatChipInfo.formattedBitrate(320_000), "320 kbps")
        XCTAssertEqual(PlayerFormatChipInfo.formattedBitrate(512), "512 bps")
        XCTAssertNil(PlayerFormatChipInfo.formattedBitrate(0))
        XCTAssertNil(PlayerFormatChipInfo.formattedBitrate(nil))

        var diagnostics = PlayerEngineDiagnostics.empty
        diagnostics.resolution = "3840x2160"
        diagnostics.dynamicRange = .hdr10
        diagnostics.codec = "HEVC"
        diagnostics.frameRate = "60fps"
        diagnostics.bandwidth = 12_500_000
        diagnostics.audioCodecIdentifier = "fLaC"

        let info = PlayerFormatChipInfo.from(diagnostics: diagnostics)
        XCTAssertEqual(info?.headline, "3840x2160 · HDR")
        XCTAssertEqual(info?.detailLine, "HEVC · 60fps · 12.5 Mbps")
        XCTAssertEqual(info?.audioBadge, "FLAC")
        XCTAssertEqual(info?.accessibilitySummary, "3840x2160 · HDR，HEVC · 60fps · 12.5 Mbps，音频 FLAC")

        let over = PlayerLevelIndicatorState(target: .volume, value: 1.5)
        let nan = PlayerLevelIndicatorState(target: .brightness, value: .nan)
        XCTAssertEqual(over.value, 1.0, accuracy: 0.0001)
        XCTAssertEqual(nan.value, 0.0, accuracy: 0.0001)
    }

    // MARK: - RichCommentComposerLayoutPolicy.emoteInputHeight

    func testEmoteInputHeightMatchesLiveKeyboardHeightWithMinimum() {
        // Tall keyboard height (already includes home indicator): preserved directly as 336
        XCTAssertEqual(
            RichCommentComposerLayoutPolicy.emoteInputHeight(keyboardHeight: 336, safeAreaBottom: 34),
            336,
            accuracy: 0.001
        )
        // Compact keyboard above minimum: preserved as 291 without subtracting safe area twice
        XCTAssertEqual(
            RichCommentComposerLayoutPolicy.emoteInputHeight(keyboardHeight: 291, safeAreaBottom: 34),
            291,
            accuracy: 0.001
        )
        // Legacy 216pt / zero / non-finite values clamp safely to 280
        XCTAssertEqual(
            RichCommentComposerLayoutPolicy.emoteInputHeight(keyboardHeight: 216, safeAreaBottom: 0),
            280,
            accuracy: 0.001
        )
        XCTAssertEqual(
            RichCommentComposerLayoutPolicy.emoteInputHeight(keyboardHeight: 0, safeAreaBottom: 34),
            280,
            accuracy: 0.001
        )
        XCTAssertEqual(
            RichCommentComposerLayoutPolicy.emoteInputHeight(keyboardHeight: .nan, safeAreaBottom: .infinity),
            280,
            accuracy: 0.001
        )
    }

    // MARK: - VideoDetailFullscreenContentFreezePolicy

    func testFullscreenContentFreezePolicyDefersDetailOnlyWhenNeeded() {
        XCTAssertFalse(
            VideoDetailFullscreenContentFreezePolicy.shouldDeferDetailContentUpdates(
                baseDeferred: false, isBackgroundRenderFreezeActive: false, isFullscreenContentFreezeActive: false))
        XCTAssertTrue(
            VideoDetailFullscreenContentFreezePolicy.shouldDeferDetailContentUpdates(
                baseDeferred: true, isBackgroundRenderFreezeActive: false, isFullscreenContentFreezeActive: false))
        XCTAssertTrue(
            VideoDetailFullscreenContentFreezePolicy.shouldDeferDetailContentUpdates(
                baseDeferred: false, isBackgroundRenderFreezeActive: true, isFullscreenContentFreezeActive: false))
        XCTAssertTrue(
            VideoDetailFullscreenContentFreezePolicy.shouldDeferDetailContentUpdates(
                baseDeferred: false, isBackgroundRenderFreezeActive: false, isFullscreenContentFreezeActive: true))
    }

    // MARK: - afterTouch

    @MainActor func testAfterTouchDefersActionToNextMainRunLoopTurn() async {
        let expectation = expectation(description: "afterTouch executes asynchronously")
        var didRunSynchronously = false
        PlayerPlaybackControlsVisibilityModel.afterTouch {
            didRunSynchronously = true
            expectation.fulfill()
        }
        XCTAssertFalse(didRunSynchronously)
        await fulfillment(of: [expectation], timeout: 1.0)
        XCTAssertTrue(didRunSynchronously)
    }
}
