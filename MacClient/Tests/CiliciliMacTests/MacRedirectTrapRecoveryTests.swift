import XCTest
@testable import CiliciliMac

final class MacRedirectTrapRecoveryTests: XCTestCase {
    @MainActor func testRealDeclaredPlanPreservesOriginalAudioAndOnlyOneShortcut() throws {
        let bytes = Data(#"""
        {"quality":116,"dash":{"video":[
          {"id":116,"baseUrl":"https://upos-sz-mirrorhw.bilivideo.com/upgcxcode/a.m4s","backupUrl":["https://xy116x196x134x48xy.mcdn.bilivideo.cn/upgcxcode/a.m4s"],"bandwidth":2000000,"codecs":"hev1.1.6.L120.90","codecid":12,"width":1920,"height":1080,"frameRate":"60","mimeType":"video/mp4"},
          {"id":116,"baseUrl":"https://upos-sz-mirrorcoso1.bilivideo.com/upgcxcode/b.m4s","bandwidth":1800000,"codecs":"av01.0.08M.08","codecid":13,"width":1920,"height":1080,"frameRate":"60","mimeType":"video/mp4"}
        ],"audio":[{"id":30280,"baseUrl":"https://upos-sz-mirrorzos.bilivideo.com/upgcxcode/c.m4s","codecs":"mp4a.40.2","bandwidth":128000,"mimeType":"audio/mp4"}]}}
        """#.utf8)
        guard PlaybackCodecPolicy.canDecodeAV1 else { throw XCTSkip("Host has no AV1 hardware decoder.") }
        let data = try JSONDecoder.bili.decode(PlayURLData.self, from: bytes)
        let scope = PlaybackCDNRouteHealthScope(networkClass: "wifi", networkGeneration: 7)
        let codec = VideoCodecPreference(codecOrder: [.hevc, .av1])
        let manifest = MacRenditionManifest(bvid: "BV1test12345", cid: 42, data: data,
            expiresAt: .distantFuture, backup: false, cellular: false)
        let plan = try XCTUnwrap(MacDeclaredPlaybackPlan.resolve(data: data, scope: scope, credentialVersion: 7,
            accountMID: 1, codec: codec, preferredQuality: 116, health: { host,_ in .empty(host: host) }))
            .retaining(manifest)
        let clean = try XCTUnwrap(plan.sameQualityCleanRedirectAlternative(
            health: { host,_ in .empty(host: host) }, currentScope: scope, currentCodec: codec, isAutomaticSelection: true))
        XCTAssertEqual(plan.variant.quality, clean.variant.quality)
        XCTAssertEqual(plan.variant.audioURL, clean.variant.audioURL)
        XCTAssertEqual(plan.audioCandidates, clean.audioCandidates)
        XCTAssertEqual(plan.knownFailedAudioCandidates, clean.knownFailedAudioCandidates)
        XCTAssertEqual(clean.variant.videoStream?.videoCodecFamily, .av1)
        XCTAssertEqual(clean.videoCandidates.first?.host, "upos-sz-mirrorcoso1.bilivideo.com")
        XCTAssertNil(clean.redirectTrapContext)
        XCTAssertEqual(clean.manualManifest?.bvid, "BV1test12345")
        XCTAssertEqual(clean.manualManifest?.cid, 42)
        XCTAssertEqual(clean.manualManifest?.data.dash?.video?.count, manifest.data.dash?.video?.count)
        let exactKey = try XCTUnwrap(MacRenditionKey(clean.variant))
        let exactPlan = try XCTUnwrap(MacDeclaredPlaybackPlan.resolve(data: try XCTUnwrap(manifest.exactData(for: exactKey)),
            scope: scope, credentialVersion: 7, accountMID: 1, codec: .init(codecOrder: [exactKey.codec]),
            preferredQuality: exactKey.quality, exactRendition: exactKey, health: { host,_ in .empty(host: host) }))
        XCTAssertNil(exactPlan.redirectTrapContext)
        XCTAssertNil(clean.sameQualityCleanRedirectAlternative(currentScope: scope, currentCodec: codec, isAutomaticSelection: true))
        XCTAssertNil(plan.sameQualityCleanRedirectAlternative(currentScope: scope, currentCodec: codec, isAutomaticSelection: false))
        XCTAssertNil(plan.sameQualityCleanRedirectAlternative(currentScope: .init(networkClass: "wifi", networkGeneration: 8),
            currentCodec: codec, isAutomaticSelection: true))
        XCTAssertNil(plan.sameQualityCleanRedirectAlternative(now: Date().addingTimeInterval(40),
            currentScope: scope, currentCodec: codec, isAutomaticSelection: true))
    }
}
