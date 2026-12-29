import XCTest

@testable import bili

final class PlayerHorizontalSeekSensitivityTests: XCTestCase {
    @MainActor func testDurationCurvePreservesEstablishedSlowSpan() {
        for (duration, span) in [(15.0, 15.0), (60, 60), (1_380, 100), (2_700, 120), (7_200, 359)] {
            XCTAssertEqual(PlayerHorizontalSeekSensitivity.secondsPerFullWidth(duration: duration), span)
        }
        XCTAssertEqual(PlayerHorizontalSeekSensitivity.secondsPerFullWidth(duration: nil), 90)
    }
    @MainActor func testSeekPreviewTracksSmallMovementsOnLongVideos() {
        let clock = PlayerPlaybackClock()
        clock.update(time: 3_600, duration: 7_200, force: true)
        clock.updateSeekPreview(progress: 0.5, force: true)
        clock.updateSeekPreview(progress: 0.5001)
        XCTAssertEqual(clock.seekPreviewProgress, 0.5001)
    }
    @MainActor func testBoundedVelocityGain() {
        for duration in [15.0, 240, 1_800, 7_200, 14_400] {
            let base = PlayerHorizontalSeekSensitivity.secondsPerFullWidth(duration: duration)
            let slow = PlayerHorizontalSeekSensitivity.effectiveSecondsPerFullWidth(
                duration: duration, widthsPerSecond: 0.25)
            let fast = PlayerHorizontalSeekSensitivity.effectiveSecondsPerFullWidth(
                duration: duration, widthsPerSecond: 2.5)
            XCTAssertEqual(slow, base)
            XCTAssertGreaterThanOrEqual(fast, base)
            XCTAssertLessThanOrEqual(fast, min(duration, base * 2, 600))
            if duration > 60 { XCTAssertGreaterThan(fast, base * 1.4) }
        }
    }

    @MainActor func testEqualRelativeDistanceAcrossViewportsAndInputFrequencies() {
        func drag(width: CGFloat, frequency: Int, duration: Double, gestureTime: Double) -> Double {
            var filter = PlayerSeekVelocityFilter()
            var progress = 0.25
            let count = max(2, Int((Double(frequency) * gestureTime).rounded()))
            let dt = gestureTime / Double(count)
            let dx = width * 0.6 / CGFloat(count)
            for i in 1...count {
                progress = filter.progress(from: progress, stepDX: dx, width: width,
                    duration: duration, horizontalVelocity: dx / dt, at: Double(i) * dt)
            }
            return (progress - 0.25) * duration
        }
        for duration in [240.0, 1_800, 7_200, 14_400] {
            let slow = drag(width: 400, frequency: 60, duration: duration, gestureTime: 2)
            let fast = drag(width: 400, frequency: 60, duration: duration, gestureTime: 0.25)
            XCTAssertGreaterThan(fast, slow * 1.15)
            for width: CGFloat in [390, 507, 844, 1_200] {
                XCTAssertEqual(drag(width: width, frequency: 60, duration: duration, gestureTime: 0.25),
                               fast, accuracy: 0.0001)
                for hz in [30, 60, 120] {
                    XCTAssertEqual(drag(width: width, frequency: hz, duration: duration, gestureTime: 0.25),
                                   fast, accuracy: fast * 0.10)
                }
            }
        }
    }

    @MainActor func testReversalPauseInvalidSamplesAndBounds() {
        var filter = PlayerSeekVelocityFilter()
        XCTAssertEqual(filter.update(1_000, stepDX: 25, width: 400, at: 0), 0)
        for i in 1...10 { _ = filter.update(1_000, stepDX: 25, width: 400, at: Double(i) * 0.025) }
        XCTAssertEqual(filter.update(-1_000, stepDX: -25, width: 400, at: 0.275), 0)
        XCTAssertEqual(filter.update(1_000, stepDX: -25, width: 400, at: 0.3), 0)
        XCTAssertEqual(filter.update(-1_000, stepDX: -25, width: 400, at: 0.6), 0)
        XCTAssertEqual(filter.update(-1_000, stepDX: -25, width: 400, at: 0.59), 0)
        XCTAssertEqual(filter.update(.infinity, stepDX: -25, width: 400, at: 0.65), 0)
        XCTAssertEqual(filter.progress(from: 0.99, stepDX: 400, width: 400,
            duration: 120, horizontalVelocity: 1_000, at: 0.7), 1)
        XCTAssertEqual(filter.progress(from: 0.01, stepDX: -400, width: 400,
            duration: 120, horizontalVelocity: -1_000, at: 0.75), 0)
        XCTAssertEqual(filter.progress(from: 0.5, stepDX: 20, width: 0,
            duration: 120, horizontalVelocity: 1_000, at: 0.8), 0.5)
    }
}
