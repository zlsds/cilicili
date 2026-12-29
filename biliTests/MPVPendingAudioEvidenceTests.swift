import Foundation
import XCTest
import os
@testable import bili

final class MPVPendingAudioEvidenceTests: XCTestCase {
    private typealias Timing = MPVAudioPendingEventTiming

    func testExactCommandEpochAndOrderedObservationsNeverPromoteStaleEvents() {
        let key = Timing.Key(attempt: .mobile(2), seekEpoch: 3, commandID: 1025)
        let oldCommand = Timing.Key(attempt: .mobile(2), seekEpoch: 3, commandID: 1024)
        let oldSeek = Timing.Key(attempt: .mobile(2), seekEpoch: 2, commandID: 1025)
        let oldAttempt = Timing.Key(attempt: .mobile(1), seekEpoch: 3, commandID: 1025)
        let start = DispatchTime(uptimeNanoseconds: 100_000_000)
        func at(_ ms: UInt64) -> DispatchTime { .init(uptimeNanoseconds: start.uptimeNanoseconds + ms * 1_000_000) }
        var timing = Timing(key: key, submittedAt: start)
        timing.observe(.filenameMatches(true), key: oldCommand, at: at(1))
        timing.observe(.filenameMatches(true), key: oldSeek, at: at(1))
        timing.observe(.filenameMatches(true), key: oldAttempt, at: at(1))
        timing.observe(.selected(true), key: key, at: at(2))
        timing.observe(.positiveSampleRate, key: key, at: at(3))
        timing.observe(.reconfigured, key: key, at: at(4))
        XCTAssertTrue(timing.fields(for: key).isEmpty)
        timing.observe(.filenameMatches(true), key: key, at: at(5))
        timing.observe(.positiveSampleRate, key: key, at: at(6))
        XCTAssertEqual(timing.fields(for: key), ["pendingExactFilenameObservedMs": 5])
        timing.observe(.selected(true), key: key, at: at(7))
        timing.observe(.filenameMatches(false), key: key, at: at(8))
        timing.observe(.reconfigured, key: key, at: at(9))
        timing.observe(.positiveSampleRate, key: key, at: at(10))
        XCTAssertNil(timing.fields(for: key)["pendingReconfigAfterSelectionObservedMs"])
        timing.observe(.filenameMatches(true), key: key, at: at(11))
        timing.observe(.selected(true), key: key, at: at(12))
        timing.observe(.reconfigured, key: key, at: at(13))
        timing.observe(.positiveSampleRate, key: key, at: at(14))
        timing.observe(.positiveSampleRate, key: key, at: at(15))
        XCTAssertEqual(timing.fields(for: key), [
            "pendingExactFilenameObservedMs": 5,
            "pendingSelectedAfterFilenameObservedMs": 7,
            "pendingReconfigAfterSelectionObservedMs": 13,
            "pendingPositiveSampleAfterSelectionObservedMs": 14])
        XCTAssertTrue(timing.fields(for: oldCommand).isEmpty)
        XCTAssertTrue(timing.fields(for: oldSeek).isEmpty)
        XCTAssertTrue(timing.fields(for: oldAttempt).isEmpty)
    }

    func testProbeTimesStayNumericAndMissingOrInvalidIntervalsAreUnknown() {
        let at = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertNil(SharedAudioProbeTransportTrace.finiteMilliseconds(from: nil, to: at))
        XCTAssertNil(SharedAudioProbeTransportTrace.finiteMilliseconds(from: at, to: at.addingTimeInterval(-1)))
        XCTAssertNil(SharedAudioProbeTransportTrace.finiteMilliseconds(from: at, to: at.addingTimeInterval(61)))
        XCTAssertEqual(SharedAudioProbeTransportTrace.finiteMilliseconds(from: at, to: at.addingTimeInterval(0.125)), 125)
        let rows = OSAllocatedUnfairLock(initialState: [[String:String]]())
        let url = URL(string:"https://upos-sz-mirrorali.bilivideo.com/fixture?token=PRIVATE")!
        let trace = SharedAudioProbeTransportTrace(requested:url,rawDeclared:[url.absoluteString]){ row in
            rows.withLock { $0.append(row) }
        }
        trace.result(status:206,bytes:0,error:nil)
        trace.markStrictPrefixFirstByte()
        trace.markStrictPrefixFirstByte()
        trace.result(status:206,bytes:1024,error:nil,strictExactPrefixComplete:true)
        let results=rows.withLock { $0.filter { $0["phase"]=="result" } }
        XCTAssertEqual(results.count,2)
        XCTAssertNil(results.first?["probeStrictHeaderFirstBodyObservedMs"])
        XCTAssertNil(results.first?["probeStrictExactPrefixCompleteMs"])
        XCTAssertNotNil(results.last?["probeStrictHeaderFirstBodyObservedMs"].flatMap(Double.init))
        XCTAssertNotNil(results.last?["probeStrictExactPrefixCompleteMs"].flatMap(Double.init))
        XCTAssertFalse(rows.withLock{$0.flatMap{$0.values}.contains{ $0.contains("PRIVATE") }})
    }
}
