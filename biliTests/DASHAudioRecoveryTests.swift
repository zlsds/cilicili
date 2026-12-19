import Foundation
import XCTest
@testable import bili

final class DASHAudioRecoveryTests: XCTestCase {
    private func stream(_ id: Int, _ rate: Int, _ base: String, _ backups: [String] = [], _ codec: String = "mp4a.40.2") throws -> DASHStream {
        let json: [String: Any] = ["id": id, "bandwidth": rate, "baseUrl": base, "backupUrl": backups, "codecs": codec]
        return try JSONDecoder().decode(DASHStream.self, from: JSONSerialization.data(withJSONObject: json))
    }

    func testAffectedAudioRoutes() throws {
        for video in ["BV1azC2z5Emg", "BV1EcUgzAETs"] {
            let root = "https://edge.mcdn.bilivideo.cn:8082/\(video)/hi?sig=a%2Fb"
            let mirror = "https://mirrorhw.bilivideo.com/\(video)/hi?sig=b%2Fa"
            let low = "https://mirrorcos.bilivideo.com/\(video)/lo?sig=own"
            let hi = try stream(30280, 192000, root, [mirror, mirror])
            let mid = try stream(30232, 128000, low)
            let unsupported = try stream(30000, 64000, low, [], "ec-3")
            let groups = DASHAudioRecovery.tracks(selected: hi, selectedURL: URL(string: root), advertised: [mid, hi, unsupported])
            XCTAssertEqual(groups.map(\.stream.id), [30280, 30232])
            XCTAssertEqual(groups.flatMap(\.urls).map(\.absoluteString), [root, mirror, low])
            var attempted: [URL] = []
            let winner = groups.flatMap(\.urls).first { attempted.append($0); return $0.absoluteString == low }
            XCTAssertEqual(winner?.absoluteString, low)
            XCTAssertEqual(attempted.count, 3)
        }
    }

    func testHealthyPrimaryAndResponseIsolation() throws {
        let good = "https://upos-estgcos.bilivideo.com/BV1CcU5zUEpL/hi?sig=orig"
        let hi = try stream(30280, 192000, good)
        let foreign = try stream(30216, 64000, "https://other.bilivideo.com/different-cid")
        let groups = DASHAudioRecovery.tracks(selected: hi, selectedURL: URL(string: good), advertised: [foreign])
        XCTAssertEqual(groups.flatMap(\.urls).map(\.absoluteString), [good])
        var attempts = 0
        _ = groups.flatMap(\.urls).first { _ in attempts += 1; return true }
        XCTAssertEqual(attempts, 1)
    }

    func testRejectsUnrelatedURLsAndStripsAccountHeaders() throws {
        let good = "https://v.bilivideo.com/x"
        let hi = try stream(30280, 192000, good, [
            "https://bilivideo.com.unrelated.invalid/x", "https://user@v.bilivideo.com/x",
            "http://v.bilivideo.com/x", "file:///secret"
        ])
        XCTAssertEqual(DASHAudioRecovery.tracks(selected: hi, selectedURL: URL(string: good), advertised: [hi])
            .flatMap(\.urls).map(\.absoluteString), [good])
        let h = DASHAudioRecovery.mediaHeaders(["Cookie": "secret", "Authorization": "secret",
            "X-Test-Auth": "secret", "Referer": "https://www.bilibili.com/video/secret", "User-Agent": "Client"])
        XCTAssertFalse(h.values.contains(where: { $0.contains("secret") }))
        XCTAssertEqual(h["User-Agent"], "Client")
    }
}
