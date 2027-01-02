import Foundation
import XCTest

@testable import CiliciliMac

@MainActor
final class Build1196MacRegressionTests: XCTestCase {

    private func makeAudioStream(
        id: Int,
        base: String,
        backups: [String] = [],
        bandwidth: Int = 132_000,
        codecs: String = "mp4a.40.2"
    ) throws -> DASHStream {
        let payload: [String: Any] = [
            "id": id,
            "baseUrl": base,
            "backupUrl": backups,
            "bandwidth": bandwidth,
            "codecs": codecs,
            "mimeType": "audio/mp4",
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        return try JSONDecoder().decode(DASHStream.self, from: data)
    }

    func testEqualBitrateAudioCDNTieBreakPreservesDolbyHiResAndHigherAACOnMac() throws {
        let scope = PlaybackCDNRouteHealthScope(networkClass: "wifi", protocolFamily: "automatic", networkGeneration: 196)
        let now = Date()
        let estgURL = "https://upos-sz-estgoss.bilivideo.com/upgcxcode/1/2/a-30280.m4s?os=upos&og=ali"
        let cosURL = "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/1/2/a-30232.m4s?os=upos"

        let streamEstg = try makeAudioStream(id: 30280, base: estgURL, bandwidth: 132_000)
        let streamCos = try makeAudioStream(id: 30232, base: cosURL, bandwidth: 131_000)
        let model = PlaybackCDNRouteHealthModel()
        let health: (String, PlaybackCDNRouteHealthScope) -> PlaybackCDNRouteHealthSummary = { h, s in
            model.summary(host: h, scope: s, now: now)
        }

        let tieBroken = MPVDeclaredAutoVariantBuilder.rankEqualBitrateAudioStreamsByDeclaredCDN(
            [streamEstg, streamCos], scope: scope, healthSummary: health, excludeBiliMCDN: true, now: now
        )
        XCTAssertEqual(tieBroken.first?.id, 30232)

        let higherAAC = try makeAudioStream(id: 30280, base: estgURL, bandwidth: 192_000)
        let noDowngradeAAC = MPVDeclaredAutoVariantBuilder.rankEqualBitrateAudioStreamsByDeclaredCDN(
            [higherAAC, streamCos], scope: scope, healthSummary: health, excludeBiliMCDN: true, now: now
        )
        XCTAssertEqual(noDowngradeAAC.first?.bandwidth, 192_000)

        let dolby = try makeAudioStream(id: 30250, base: estgURL, bandwidth: 132_000, codecs: "ec-3")
        let noDowngradeDolby = MPVDeclaredAutoVariantBuilder.rankEqualBitrateAudioStreamsByDeclaredCDN(
            [dolby, streamCos], scope: scope, healthSummary: health, excludeBiliMCDN: true, now: now
        )
        XCTAssertEqual(noDowngradeDolby.first?.id, 30250)
    }

    func testSameOriginEstgMirrorAccelerationDefaultOffAndOptInGatesOnMac() {
        let estgAli = URL(string: "https://upos-sz-estgoss.bilivideo.com/upgcxcode/12/34/56-1-30080.m4s?os=upos&og=ali&sign=mac")!
        let estgV1 = URL(string: "https://upos-sz-estgoss.bilivideo.com/v1/resource/56-1-30080.m4s?os=upos&og=ali&sign=mac")!
        let cleanBD = URL(string: "https://upos-sz-mirrorbd.bilivideo.com/upgcxcode/12/34/56-1-30080.m4s?os=upos&og=ali&sign=mac")!

        XCTAssertFalse(SharedDeclaredPlaybackNetworkSelection.automatic.allowSameOriginEstgMirrorAcceleration)
        XCTAssertTrue(SameOriginEstgMirrorAcceleration.derivedMirrorURLs(from: [estgAli], excludeBiliMCDN: true, enabled: false).isEmpty)

        let mirrors = SameOriginEstgMirrorAcceleration.derivedMirrorURLs(from: [estgAli], excludeBiliMCDN: true, enabled: true)
        XCTAssertEqual(mirrors.map(\.host), ["upos-sz-mirroralib.bilivideo.com", "upos-sz-mirrorali.bilivideo.com"])
        XCTAssertTrue(SameOriginEstgMirrorAcceleration.derivedMirrorURLs(from: [estgV1], excludeBiliMCDN: true, enabled: true).isEmpty)
        XCTAssertTrue(SameOriginEstgMirrorAcceleration.derivedMirrorURLs(from: [estgAli, cleanBD], excludeBiliMCDN: true, enabled: true).isEmpty)
    }

    func testMacExplicitResumeTimeParsingAndRelayStartDiagFields() throws {
        let urlWithT = try XCTUnwrap(URL(string: "https://www.bilibili.com/video/BV17x411w7KC?t=42.5"))
        XCTAssertEqual(WindowState.explicitResumeSeconds(from: urlWithT), 42.5)

        let urlTinyT = try XCTUnwrap(URL(string: "https://www.bilibili.com/video/BV17x411w7KC?t=0.2"))
        XCTAssertNil(WindowState.explicitResumeSeconds(from: urlTinyT))

        let urlNoT = try XCTUnwrap(URL(string: "https://www.bilibili.com/video/BV17x411w7KC"))
        XCTAssertNil(WindowState.explicitResumeSeconds(from: urlNoT))

        let classified = BiliSearchSubmission.classifyInput("https://www.bilibili.com/video/BV17x411w7KC?p=2&t=75")
        XCTAssertEqual(WindowState.explicitResumeSeconds(from: classified.sourceURL), 75)

        var snap = MPVStableVideoRangeRelay.TelemetrySnapshot()
        snap.startOutcome = "started"
        snap.fallbackReason = "none"
        snap.startElapsedMs = 112
        snap.primaryCDN = "upos-sz-mirrorcos.bilivideo.com"
        snap.selectedCDN = "upos-sz-mirrorcos.bilivideo.com"
        snap.backupState = "unused"
        snap.candidateCount = 3
        snap.modeLabel = "auto"
        snap.validatorRejects = 0
        snap.hedgeTelemetry.winnerRole = "primary"
        snap.hedgeTelemetry.hedgeLoserRecorded = false

        let fields = snap.startDiagFields(isAutomatic: true)
        XCTAssertEqual(fields["event"] as? String, "relayStart")
        XCTAssertEqual(fields["state"] as? String, "started")
        XCTAssertEqual(fields["reason"] as? String, "none")
        XCTAssertEqual(fields["ms"] as? Int, 112)
        XCTAssertEqual(fields["primary"] as? String, "upos-sz-mirrorcos.bilivideo.com")
        XCTAssertEqual(fields["selected"] as? String, "upos-sz-mirrorcos.bilivideo.com")
        XCTAssertEqual(fields["origin"] as? String, "upos-sz-mirrorcos.bilivideo.com")
        XCTAssertEqual(fields["auto"] as? Int, 1)
        XCTAssertEqual(fields["validatorReject"] as? Int, 0)
        XCTAssertEqual(fields["hedgeLoserRecorded"] as? Int, 0)
    }
}
