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
