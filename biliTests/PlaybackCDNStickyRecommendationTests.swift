import XCTest

@testable import bili

final class PlaybackCDNStickyRecommendationTests: XCTestCase {
    @MainActor func testWeakProbeDoesNotReplaceVerifiedRecommendation() {
        let previous = snapshot(recommended: .ali, results: [result(.ali, elapsed: 180)])
        let weakProbe = snapshot(
            recommended: nil, results: [result(.cos, elapsed: 90, mode: .bareHostFallback, isWeak: true)])
        let stabilized = weakProbe.stabilizedRecommendation(previous: previous)
        XCTAssertEqual(stabilized.recommendedPreference, .ali)
        XCTAssertEqual(stabilized.probedAt, weakProbe.probedAt)
        XCTAssertTrue(stabilized.result(for: .ali)?.isActionableForPlaybackRecommendation == true)
    }
    @MainActor func testSmallLatencyAdvantageKeepsCurrentRecommendation() {
        let previous = snapshot(recommended: .ali, results: [result(.ali, elapsed: 220)])
        let refreshed = snapshot(recommended: .cos, results: [result(.cos, elapsed: 170), result(.ali, elapsed: 220)])
        XCTAssertEqual(refreshed.stabilizedRecommendation(previous: previous).recommendedPreference, .ali)
    }
    @MainActor func testMaterialLatencyAdvantageSwitchesRecommendation() {
        let previous = snapshot(recommended: .ali, results: [result(.ali, elapsed: 400)])
        let refreshed = snapshot(recommended: .cos, results: [result(.cos, elapsed: 220), result(.ali, elapsed: 400)])
        XCTAssertEqual(refreshed.stabilizedRecommendation(previous: previous).recommendedPreference, .cos)
    }
    @MainActor func testCurrentFailureSwitchesRecommendation() {
        let previous = snapshot(recommended: .ali, results: [result(.ali, elapsed: 180)])
        let refreshed = snapshot(
            recommended: .cos, results: [result(.cos, elapsed: 210), result(.ali, elapsed: 180, succeeded: false)])
        XCTAssertEqual(refreshed.stabilizedRecommendation(previous: previous).recommendedPreference, .cos)
    }
    @MainActor func testPlaybackDegradationDisablesHysteresis() {
        let previous = snapshot(recommended: .ali, results: [result(.ali, elapsed: 220)])
        let refreshed = snapshot(recommended: .cos, results: [result(.cos, elapsed: 190), result(.ali, elapsed: 220)])
        XCTAssertEqual(
            refreshed.stabilizedRecommendation(previous: previous, keepsCurrentRecommendation: false)
                .recommendedPreference, .cos)
    }
    @MainActor func testUnsafeRewriteDoesNotReplaceVerifiedRecommendation() {
        let previous = snapshot(recommended: .ali, results: [result(.ali, elapsed: 220)])
        let refreshed = snapshot(
            recommended: .cos,
            results: [
                result(.cos, elapsed: 160),
                PlaybackCDNProbeResult(
                    preference: .ali, elapsedMilliseconds: nil, didSucceed: false, errorDescription: "unsafe",
                    probeMode: .realPlaybackURL, isCandidateCompatible: false),
            ])
        let stabilized = refreshed.stabilizedRecommendation(previous: previous)
        XCTAssertEqual(stabilized.recommendedPreference, .ali)
        XCTAssertEqual(stabilized.probedAt, refreshed.probedAt)
        XCTAssertTrue(stabilized.result(for: .ali)?.isActionableForPlaybackRecommendation == true)
    }
    @MainActor func testThrottledCurrentNodeSwitchesEvenWithSmallLatencyGap() {
        let previous = snapshot(recommended: .ali, results: [result(.ali, elapsed: 40)])
        let refreshed = snapshot(
            recommended: .hw,
            results: [
                PlaybackCDNProbeResult(
                    preference: .hw, elapsedMilliseconds: 55, didSucceed: true, errorDescription: nil,
                    probeMode: .realPlaybackURL, measuredBytes: 262_144, downloadKilobytesPerSecond: 9_600),
                PlaybackCDNProbeResult(
                    preference: .ali, elapsedMilliseconds: 40, didSucceed: true, errorDescription: nil,
                    probeMode: .realPlaybackURL, measuredBytes: 262_144, downloadKilobytesPerSecond: 280),
            ])
        XCTAssertEqual(refreshed.stabilizedRecommendation(previous: previous).recommendedPreference, .hw)
    }
    func testRedirectedRemoteRangeHTTPErrorDoesNotPenalizeOriginalHost() throws {
        let requestedURL = try XCTUnwrap(URL(string: "https://upos-sz-mirrorali.bilivideo.com/test"))
        let responseURL = try XCTUnwrap(URL(string: "https://upos-sz-mirror08h.bilivideo.com/test"))
        let response = try XCTUnwrap(HTTPURLResponse(
            url: responseURL, statusCode: 503, httpVersion: "HTTP/1.1", headerFields: nil))
        XCTAssertThrowsError(try HLSRemoteRangeResponseValidator.validate(
            response, requestedRange: HTTPByteRange(start: 0, endInclusive: 127), url: requestedURL)) { error in
            let failure = HLSBridgeRemoteFailure.reason(for: error)
            XCTAssertEqual(failure.urlHost, PlaybackCDNPreference.hw08h.host)
            XCTAssertFalse(HLSBridgeRemoteFailure.shouldRecordSourceFailure(failure, forRequestedURL: requestedURL))
            XCTAssertTrue(HLSBridgeRemoteFailure.shouldRecordSourceFailure(failure, forRequestedURL: responseURL))
            XCTAssertTrue(failure.allowsSameSourceRecovery)
        }
    }

    func testRedirectedInvalidRemoteRangeResponsesDoNotPenalizeOriginalHost() throws {
        let requestedURL = try XCTUnwrap(URL(string: "https://upos-sz-mirrorali.bilivideo.com/test"))
        let responseURL = try XCTUnwrap(URL(string: "https://upos-sz-mirror08h.bilivideo.com/test"))
        let range = HTTPByteRange(start: 128, endInclusive: 255)
        for (status, contentRange) in [(200, nil), (206, "bytes 0-127/1024")] as [(Int, String?)] {
            let response = try XCTUnwrap(HTTPURLResponse(
                url: responseURL, statusCode: status, httpVersion: "HTTP/1.1",
                headerFields: contentRange.map { ["Content-Range": $0] }))
            XCTAssertThrowsError(try HLSRemoteRangeResponseValidator.validate(
                response, requestedRange: range, url: requestedURL)) { error in
                let failure = HLSBridgeRemoteFailure.reason(for: error)
                XCTAssertEqual(failure.urlHost, responseURL.host)
                XCTAssertFalse(HLSBridgeRemoteFailure.shouldRecordSourceFailure(failure, forRequestedURL: requestedURL))
                XCTAssertTrue(HLSBridgeRemoteFailure.shouldRecordSourceFailure(failure, forRequestedURL: responseURL))
            }
        }
        let valid = try XCTUnwrap(HTTPURLResponse(
            url: responseURL, statusCode: 206, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Range": "bytes 128-255/1024"]))
        XCTAssertNoThrow(try HLSRemoteRangeResponseValidator.validate(valid, requestedRange: range, url: requestedURL))
    }

    func testHTTPFailureWithoutResponderAndLocalFailureDoNotChangeHLSHostHealth() throws {
        let url = try XCTUnwrap(URL(string: "https://upos-sz-mirrorali.bilivideo.com/test"))
        let noResponder = try XCTUnwrap(HLSBridgeRemoteFailure.reason(forHTTPStatus: 503))
        XCTAssertFalse(HLSBridgeRemoteFailure.shouldRecordSourceFailure(noResponder, forRequestedURL: url))
        let transport = HLSBridgeRemoteFailure.urlSession(URLError(.timedOut), url: url, range: nil).reason
        XCTAssertTrue(HLSBridgeRemoteFailure.shouldRecordSourceFailure(transport, forRequestedURL: url))
        let cancelled = HLSBridgeRemoteFailure.reason(for: CancellationError())
        XCTAssertFalse(HLSBridgeRemoteFailure.shouldRecordSourceFailure(cancelled, forRequestedURL: url))
    }

    @MainActor private func snapshot(recommended: PlaybackCDNPreference?, results: [PlaybackCDNProbeResult])
        -> PlaybackCDNProbeSnapshot
    {
        PlaybackCDNProbeSnapshot(
            probedAt: Date(timeIntervalSince1970: 1_000), recommendedPreference: recommended, results: results)
    }
    @MainActor private func result(
        _ preference: PlaybackCDNPreference, elapsed: Int, succeeded: Bool = true,
        mode: PlaybackCDNProbeMode = .realPlaybackURL, isWeak: Bool = false
    ) -> PlaybackCDNProbeResult {
        PlaybackCDNProbeResult(
            preference: preference, elapsedMilliseconds: elapsed, didSucceed: succeeded,
            errorDescription: succeeded ? nil : "failed", probeMode: mode, isWeakReference: isWeak)
    }
}
