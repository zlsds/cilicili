import XCTest
@testable import bili

@MainActor
final class RelayScope1083Tests: XCTestCase {
    let ct = "https://upos-sz-mirror08ct.bilivideo.com"
    let hw = "https://upos-sz-mirrorhw.bilivideo.com"
    private func source(_ primary: String, _ backups: [String], _ user: PlaybackCDNPreference) throws -> PlayerStreamSource {
        let json: [String: Any] = ["id": 116, "baseUrl": primary, "backupUrl": backups, "codecs": "hvc1"]
        let stream = try JSONDecoder().decode(DASHStream.self, from: JSONSerialization.data(withJSONObject: json))
        return PlayerStreamSource(metricsID: "fixture", videoURL: URL(string: primary), audioURL: nil,
            videoStream: stream, audioStream: nil, alternateVideoRenditions: [], referer: "", httpHeaders: [:],
            title: "fixture", durationHint: nil, isLiveStream: false, isLiveHLS: false, liveHLSFormat: nil,
            resumeTime: 0, dynamicRange: .sdr, cdnPreference: .hw08ct, requestedCDNPreference: user)
    }
    func testStartupRangeShapePrefixOverlapIsGeometryNotCacheEvidence() {
        let open = HTTPByteRange(start: 0, endInclusive: .max)
        let entire = HTTPByteRange(start: 0, endInclusive: 999_999)
        let shape = MPVRelayStartupRangeShape(range: entire, requested: open)
        XCTAssertEqual(shape.kind, "openEnded")
        XCTAssertEqual(shape.overlap(prefixBytes: 32 * 1024), 32 * 1024)
        XCTAssertEqual(shape.overlap(prefixBytes: 64 * 1024), 64 * 1024)
        let closed = HTTPByteRange(start: 32 * 1024, endInclusive: 40 * 1024 - 1)
        let inside = MPVRelayStartupRangeShape(range: closed, requested: closed)
        XCTAssertEqual(inside.kind, "closed")
        XCTAssertEqual(inside.overlap(prefixBytes: 32 * 1024), 0)
        XCTAssertEqual(inside.overlap(prefixBytes: 64 * 1024), 8 * 1024)
        let suffix = MPVRelayStartupRangeShape(range: HTTPByteRange(start: 900_000, endInclusive: 999_999),
            requested: HTTPByteRange(start: -100_000, endInclusive: -1))
        XCTAssertEqual(suffix.kind, "suffix")
        XCTAssertEqual(suffix.overlap(prefixBytes: 64 * 1024), 0)
        XCTAssertEqual(MPVRelayStartupRangeShape(range: entire, requested: nil).kind, "whole")
    }
    func testDeclaredPrimaryAndAlternateRemainExact() throws {
        let a = hw+"/video?opaque=1", b = ct+"/video?opaque=2"
        let stream = try source(a, [b], .automatic)
        for url in [a,b] {
            let scope = try MPVStableVideoRangeRelayScope.resolve(source: stream, selectedVideoURL: URL(string: url)!, sessionID: "current").get()
            XCTAssertEqual(scope.approvedURLs.first!.absoluteString, url)
            XCTAssertTrue(scope.isAutomaticSelection)
        }
        XCTAssertTrue(stream.withResumeTime(2).usesAutomaticCDNSelection)
    }
    func testManualCandidateRecoveredWithoutNewOriginsOrForgedQuery() throws {
        let a = hw+"/video?opaque=one", b = ct+"/video?opaque=two", rewritten = ct+"/video?opaque=one"
        let scope = try MPVStableVideoRangeRelayScope.resolve(source: source(a,[b],.hw08ct), selectedVideoURL: URL(string: rewritten)!, sessionID: "s").get()
        XCTAssertEqual(scope.approvedURLs.map(\.absoluteString), [b])
        XCTAssertFalse(scope.isAutomaticSelection)
    }
    func testMissingOriginPathPortOrSchemeNeverRestored() throws {
        let selected = URL(string: ct+"/video?opaque=one")!
        for candidate in [hw+"/video", ct+"/other?opaque=2", ct+":8443/video?opaque=2",
                          ct+"/%76ideo?opaque=2", "http://upos-sz-mirror08ct.bilivideo.com/video"] {
            for mode: PlaybackCDNPreference in [.automatic, .hw08ct] {
                let result = MPVStableVideoRangeRelayScope.resolve(source: try source(hw+"/video", [candidate], mode),
                    selectedVideoURL: selected, sessionID: "s")
                guard case .failure(.selectedNotAdvertised) = result else { XCTFail("unexpected eligibility"); continue }
            }
        }
    }
}
