import XCTest

@testable import bili

final class MPVPacingDiagnosticsTests: XCTestCase {
    private var tracker = MPVPacingDiagnostics(enabled: true)!
    private var properties = [String: String]()
    private let drawable = CGSize(width: 1320, height: 990)

    @discardableResult
    private func split(_ boundary: MPVPacingDiagnostics.Boundary, at time: Double) -> String? {
        tracker.transition(boundary, at: time, drawable: drawable) { self.properties[$0] }
    }

    private func window(_ time: Double) throws -> [String: String] {
        let line = try XCTUnwrap(tracker.sample(at: time, drawable: drawable) { self.properties[$0] })
        XCTAssertTrue(line.hasPrefix("event=mpvDiagV2 "))
        XCTAssertFalse(line.contains("\n"))
        return Dictionary(uniqueKeysWithValues: line.split(separator: " ").compactMap {
            let pair = $0.split(separator: "=", maxSplits: 1)
            return pair.count == 2 ? (String(pair[0]), String(pair[1])) : nil
        })
    }

    func testFullDurationIncludesTrailingStallAndEmptyWindows() throws {
        split(.load(rate: 1), at: 10)
        let empty = try window(11)
        XCTAssertEqual(empty["presFps"], "0.00")
        XCTAssertEqual(empty["stallMs"], "1000.00")
        tracker.record(presentedTime: 11.1, segment: 1)
        tracker.record(presentedTime: 11.2, segment: 1)
        let partial = try window(11.5)
        XCTAssertEqual(partial["presFps"], "4.00")
        XCTAssertEqual(partial["stallMs"], "300.00")
        let stalled = try window(12.5)
        XCTAssertEqual(stalled["presented"], "0")
        XCTAssertEqual(stalled["stallMs"], "1300.00")
        XCTAssertEqual(stalled["p95Ms"], "na")
    }

    func testIntervalsCrossWindowsExactlyOnce() throws {
        split(.load(rate: 1), at: 10)
        for time in [10.90, 10.94] { tracker.record(presentedTime: time, segment: 1) }
        let first = try window(11)
        XCTAssertEqual(first["intervals"], "1")
        XCTAssertEqual(first["ge40"], "1")
        for time in [11.00, 11.01, 11.03] { tracker.record(presentedTime: time, segment: 1) }
        let second = try window(12)
        XCTAssertEqual(second["intervals"], "3")
        XCTAssertEqual(second["p50Ms"], "20.00")
        XCTAssertEqual(second["p95Ms"], "60.00")
        XCTAssertEqual(second["maxMs"], "60.00")
        XCTAssertEqual(second["ge40"], "1")
        XCTAssertEqual(second["ge60"], "1")
        XCTAssertEqual(try window(13)["intervals"], "0")
        tracker.record(presentedTime: 13.03, segment: 1)
        XCTAssertEqual(try window(14)["maxMs"], "2000.00")
    }

    func testUnpresentedAndNonMonotonicDoNotCorruptTime() throws {
        split(.load(rate: 1), at: 10)
        for time in [10.1, 0, -1, 10.1, 10.05, 10.12, 0] {
            tracker.record(presentedTime: time, segment: 1)
        }
        let result = try window(11)
        XCTAssertEqual(result["unpresented"], "3")
        XCTAssertEqual(result["nonMono"], "2")
        XCTAssertEqual(result["presented"], "2")
        XCTAssertEqual(result["intervals"], "1")
        XCTAssertEqual(result["maxMs"], "20.00")
        XCTAssertEqual(result["stallMs"], "880.00")
    }

    func testBoundariesFlushAndDiscardPriorCounterAndFrameBaselines() throws {
        let steps: [(MPVPacingDiagnostics.Boundary, String)] = [
            (.load(rate: 1), "load"), (.resume, "resume"), (.rate(3), "rate"),
            (.seek, "seek"), (.pause, "pause"), (.resume, "resume"), (.load(rate: 1), "load"),
        ]
        for (index, step) in steps.enumerated() {
            let now = Double(index * 3 + 10)
            let closing = split(step.0, at: now)
            if index > 0 {
                XCTAssertTrue(try XCTUnwrap(closing).contains("seg=\(index) "))
                XCTAssertTrue(try XCTUnwrap(closing).hasSuffix("end=\(step.1) nextSeg=\(index + 1)"))
            }
            XCTAssertEqual(tracker.segment, index + 1)
            tracker.record(presentedTime: now + 0.1, segment: index)
            tracker.record(presentedTime: now + 0.2, segment: index + 1)
            properties["frame-drop-count"] = "80"
            properties["decoder-frame-drop-count"] = "10"
            let first = try window(now + 1)
            XCTAssertEqual(first["reason"], step.1)
            XCTAssertEqual(first["voDropD"], "na")
            XCTAssertEqual(first["decDropD"], "na")
            XCTAssertEqual(first["presented"], "1")
            XCTAssertEqual(first["intervals"], "0")
            if step.1 == "rate" {
                XCTAssertNil(split(.rate(3), at: now + 1.1))
                XCTAssertNil(split(.rate(3.0005), at: now + 1.2))
            }
            if step.1 == "pause" { XCTAssertNil(split(.pause, at: now + 1.3)) }
            if step.1 == "resume" { XCTAssertNil(split(.resume, at: now + 1.4)) }
            properties["frame-drop-count"] = "84"
            properties["decoder-frame-drop-count"] = "11"
            let second = try window(now + 2)
            XCTAssertEqual(second["voDropD"], "4")
            XCTAssertEqual(second["decDropD"], "1")
        }
        XCTAssertTrue(try XCTUnwrap(split(.stop, at: 31)).hasSuffix("end=stop nextSeg=8"))
        XCTAssertEqual(tracker.reason, "stop")
        XCTAssertNil(tracker.sample(at: 32, drawable: drawable) { _ in XCTFail(); return nil })
    }

    func testAppliedRateAtBoundaryDoesNotRelabelTheClosingWindow() throws {
        split(.load(rate: 1), at: 10)
        split(.resume, at: 11)
        properties["speed"] = "3"
        let closing = try XCTUnwrap(split(.rate(3), at: 11.5))
        XCTAssertTrue(closing.contains("winMs=500.00 segRate=1.00 paused=false"))
        XCTAssertTrue(closing.contains(" speed=3.00 "))
        XCTAssertEqual(try window(12.5)["segRate"], "3.00")
    }

    func testCounterDecreasesAndMissingSamplesRebaselineIndependently() throws {
        split(.load(rate: 1), at: 10)
        properties = ["frame-drop-count": "100", "decoder-frame-drop-count": "22"]
        _ = try window(11)
        properties = ["frame-drop-count": "1", "decoder-frame-drop-count": "24"]
        let reset = try window(12)
        XCTAssertEqual(reset["voDrop"], "1")
        XCTAssertEqual(reset["voDropD"], "reset")
        XCTAssertEqual(reset["decDropD"], "2")
        properties = ["frame-drop-count": "3", "decoder-frame-drop-count": "0"]
        let next = try window(13)
        XCTAssertEqual(next["voDropD"], "2")
        XCTAssertEqual(next["decDropD"], "reset")
        properties = [:]
        XCTAssertEqual(try window(14)["voDrop"], "na")
        properties = ["frame-drop-count": "8"]
        XCTAssertEqual(try window(15)["voDropD"], "na")
    }

    func testCacheAndMPVContextUseIndependentProperties() throws {
        split(.load(rate: 3), at: 10)
        properties = ["cache-buffering-state": "34", "paused-for-cache": "no", "avsync": "-0.012",
                      "hwdec-current": "videotoolbox", "hwdec-interop": "videotoolbox",
                      "demuxer-cache-duration": "1.5", "container-fps": "60", "speed": "3"]
        let result = try window(11)
        XCTAssertEqual(result["pausedForCache"], "false")
        XCTAssertEqual(result["cacheBuf"], "34.00")
        XCTAssertEqual(result["cacheDurS"], "1.50")
        XCTAssertEqual(result["avsyncMs"], "-12.00")
        XCTAssertEqual(result["hwdecCurrent"], "videotoolbox")
        XCTAssertEqual(result["srcFps"], "60.00")
        XCTAssertEqual(result["drawableW"], "1320")
        properties["paused-for-cache"] = "yes"
        XCTAssertEqual(try window(12)["pausedForCache"], "true")
    }

    func testHardwareAndHeaderLogOnlySafeFields() {
        split(.load(rate: 1), at: 10)
        XCTAssertEqual(tracker.hardwareChange(nil), "event=mpvDiagV2Hwdec seg=1 hwdecCurrent=none")
        XCTAssertTrue(tracker.hardwareChange("no").hasSuffix("hwdecCurrent=no"))
        let header = tracker.header(drawable: drawable) { key in
            key == "options/af" ? "scaletempo2=max-speed=4.0" : "https://invalid.example/\n"
        }
        XCTAssertTrue(header.contains("af=scaletempo2=max-speed=4.0 drawable=1320x990"))
        XCTAssertFalse(header.contains("https"))
        XCTAssertFalse(header.contains("\n"))
    }

    func testDisabledTrackerDoesNoWork() {
        var disabled = MPVPacingDiagnostics(enabled: false)
        XCTAssertNil(disabled)
        XCTAssertNil(disabled?.transition(.load(rate: 1), at: 10, drawable: drawable) { _ in XCTFail(); return nil })
        disabled?.record(presentedTime: 10.1, segment: 1)
        XCTAssertNil(disabled?.sample(at: 11, drawable: drawable) { _ in XCTFail(); return nil })
    }
}
