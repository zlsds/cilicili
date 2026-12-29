import Foundation
import XCTest
@testable import bili

final class DASHAudioRecoveryTests: XCTestCase {
    private func stream(_ id: Int, _ rate: Int, _ base: String, _ backups: [String] = [], _ codec: String = "mp4a.40.2") throws -> DASHStream {
        let json: [String: Any] = ["id": id, "bandwidth": rate, "baseUrl": base, "backupUrl": backups, "codecs": codec]
        return try JSONDecoder().decode(DASHStream.self, from: JSONSerialization.data(withJSONObject: json))
    }

    func testAudioRedirectVerdictsPreserveExistingAuthorizationAndRedactTarget() throws {
        let original = try XCTUnwrap(URL(string:"https://upos-test.bilivideo.com/x?sig=secret_fixture"))
        let peer = try XCTUnwrap(URL(string:"https://private-label.edge.mountaintoys.cn:4483/x?sig=secret_fixture"))
        let defaultMirror = try XCTUnwrap(URL(string:"https://other.bilivideo.cn/x?sig=secret_fixture"))
        let nonDefaultMirror = try XCTUnwrap(URL(string:"https://other.bilivideo.cn:4483/x?sig=secret_fixture"))
        let sameNonDefault = try XCTUnwrap(URL(string:"https://other.bilivideo.cn:4483/y?sig=second_fixture"))
        XCTAssertEqual(SharedMediaProbeRedirectFence.redirectVerdict(original:original,target:peer),.outsideMediaAllowlist)
        XCTAssertFalse(SharedMediaProbeRedirectFence.permitsRedirect(original:original,target:peer))
        XCTAssertTrue(SharedMediaProbeRedirectFence.permitsRedirect(original:original,target:defaultMirror))
        XCTAssertEqual(SharedMediaProbeRedirectFence.redirectVerdict(original:original,target:nonDefaultMirror),.nonDefaultCrossOrigin)
        XCTAssertTrue(SharedMediaProbeRedirectFence.permitsRedirect(original:nonDefaultMirror,target:sameNonDefault))
        XCTAssertEqual(SharedMediaProbeRedirectFence.redirectVerdict(original:original,target:URL(string:"https://upos-test.bilivideo.com:4483/x")),.portMismatch)
        XCTAssertFalse(SharedMediaProbeRedirectFence.permitsRedirect(original:original,target:URL(string:"http://other.bilivideo.cn/x")))
        XCTAssertFalse(SharedMediaProbeRedirectFence.permitsRedirect(original:original,target:URL(string:"https://user:password@other.bilivideo.cn/x")))
        let response = try XCTUnwrap(HTTPURLResponse(url:original,statusCode:302,httpVersion:"HTTP/1.1",headerFields:["Location":peer.absoluteString]))
        let row = SharedAudioProbeTransportTrace.redirectFields(original:original,declared:[original,peer],response:response,newURL:peer,allowed:false,denial:"policy")
        XCTAssertEqual(row["targetHostKind"],"knownPeerEdge")
        XCTAssertEqual(row["targetPortBucket"],"4483")
        XCTAssertEqual(row["exactDeclaredTarget"],"true")
        XCTAssertEqual(row["samePathBytes"],"true")
        XCTAssertEqual(row["sameQueryBytes"],"true")
        XCTAssertEqual(row["allowedByFence"],"false", "Exact declared URL and matching signature bytes are not redirect permission")
        XCTAssertEqual(row["fenceReason"],"outsideMediaAllowlist")
        let rendered = row.values.joined(separator:" ")
        for privateValue in ["secret_fixture","private-label","mountaintoys.cn","https://"] { XCTAssertFalse(rendered.contains(privateValue)) }
    }
    func testAudioTransportURLParserEvidenceDoesNotExposeSignedURLOrPeerAddress() throws {
        let raw="https://xy11x22x33x44xy.mcdn.bilivideo.cn:4483/v1/resource/x.m4s?sig=secret_fixture"
        let requested = try XCTUnwrap(URL(string:raw))
        let row = SharedAudioProbeTransportTrace.requestURLFields(requested:requested,rawDeclared:[raw])
        XCTAssertEqual(row["hostKind"],"biliMCDN")
        XCTAssertEqual(row["portClass"],"nonDefaultValid")
        XCTAssertEqual(row["portBucket"],"4483")
        XCTAssertEqual(row["strictRawRoundTrip"],"true")
        XCTAssertEqual(row["legacyURLParsed"],"true")
        XCTAssertEqual(row["legacyHostMatchesRequest"],"true")
        XCTAssertEqual(row["legacyPortMatchesRequest"],"true")
        XCTAssertEqual(SharedAudioProbeTransportTrace.hostKind("192.0.2.1"),"ipv4Literal")
        XCTAssertEqual(SharedAudioProbeTransportTrace.hostKind("[2001:db8::1]"),"ipv6Literal")
        let rendered = row.values.joined(separator:" ")
        XCTAssertFalse(rendered.contains("xy11x22x33x44xy"))
        XCTAssertFalse(rendered.contains("secret_fixture"))
        XCTAssertFalse(rendered.contains("https://"))
    }
    func testAudioRedirectHeaderEvidenceSeparatesMissingLocationFromDelegateTarget() throws {
        let original = try XCTUnwrap(URL(string:"https://upos-test.bilivideo.com/x?sig=fixture"))
        let peer = try XCTUnwrap(URL(string:"https://192.0.2.1:4483/x?sig=fixture"))
        let response = try XCTUnwrap(HTTPURLResponse(url:original,statusCode:302,httpVersion:"HTTP/1.1",headerFields:[:]))
        let row = SharedAudioProbeTransportTrace.redirectFields(original:original,declared:[original],response:response,newURL:peer,allowed:false,denial:"policy")
        XCTAssertEqual(row["locationParse"],"missing")
        XCTAssertEqual(row["targetHostKind"],"ipv4Literal")
        XCTAssertEqual(row["exactDeclaredTarget"],"false")
        XCTAssertFalse(row.values.joined().contains("192.0.2.1"))
    }
    func testDirectVideoOnlyOpenReceiptRequiresCurrentPreLoadNativeEntry() throws {
        let candidate = try XCTUnwrap(URL(string:"https://video.bilivideo.com/v?sig=fixture"))
        func proof(_ code:Int32 = MPVEndFileErrorCode.loadingFailed, submitted:URL? = nil,
            expected:Int64? = 27,active:Int64? = 27,ending:Int64 = 27,
            loaded:Bool = false,attached:Bool = false) -> MPVDirectVideoOpenReceipt? {
            MPVDirectVideoOpenReceipt.make(candidate:submitted ?? candidate,attempt:.mobile(5),
                expectedEntryID:expected,activeEntryID:active,endingEntryID:ending,errorCode:code,
                fileLoaded:loaded,externalAttachPending:attached)
        }
        let receipt = try XCTUnwrap(proof())
        XCTAssertEqual(receipt.exactURL,candidate)
        XCTAssertEqual(receipt.attempt,.mobile(5))
        XCTAssertEqual(receipt.playlistEntryID,27)
        XCTAssertFalse(String(reflecting:receipt).contains("sig=fixture"))
        XCTAssertNil(proof(expected:nil))
        XCTAssertNil(proof(active:nil))
        XCTAssertNil(proof(ending:26))
        XCTAssertNil(proof(loaded:true))
        XCTAssertNil(proof(attached:true))
        XCTAssertNil(proof(MPVEndFileErrorCode.voInitFailed))
        XCTAssertNil(proof(submitted:URL(string:"http://127.0.0.1/relay")))
        XCTAssertNil(MPVDirectVideoOpenReceipt.make(candidate:nil,attempt:.mobile(5),
            expectedEntryID:27,activeEntryID:27,endingEntryID:27,errorCode:MPVEndFileErrorCode.loadingFailed,
            fileLoaded:false,externalAttachPending:false))
    }
    func testProvenDirectBackupFailureUsesOtherExactDeclaredVideoWithoutChangingAudio() throws {
        let primary=try XCTUnwrap(URL(string:"https://primary.bilivideo.com/v?sig=1"))
        let attempted=try XCTUnwrap(URL(string:"https://backup.bilivideo.com/v?sig=2"))
        let audio=try XCTUnwrap(URL(string:"https://audio.bilivideo.com/a?sig=3"))
        let video=try stream(80,1_000_000,primary.absoluteString,[attempted.absoluteString],"hev1.1.6")
        let audioStream=try stream(30280,192_000,audio.absoluteString)
        let variant=PlayVariant(quality:80,title:"1080P",videoURL:primary,audioURL:audio,
            videoStream:video,audioStream:audioStream,codec:"HEVC",resolution:"1920x1080",
            frameRate:"60",bandwidth:1_000_000,isHDR:true,badge:nil)
        // The signed video actually attempted was the backup, not the originally
        // selected primary. Keep the primary available and preserve the audio.
        let alternate=try XCTUnwrap(SameRepresentationRouteCandidateSelector.selectAlternateVariant(
            for:variant,confirmedFailedDirectURL:attempted,usesAutomaticCDNSelection:true,excludedURLs:[attempted]))
        XCTAssertEqual(alternate.videoURL,primary)
        XCTAssertEqual(alternate.audioURL,audio)
        XCTAssertEqual(alternate.audioStream,audioStream)
        XCTAssertEqual(alternate.videoStream,video)
        XCTAssertEqual(alternate.quality,variant.quality)
        XCTAssertEqual(alternate.dynamicRange,variant.dynamicRange)
        XCTAssertEqual(alternate.codec,variant.codec)
        XCTAssertNil(SameRepresentationRouteCandidateSelector.selectAlternateVariant(
            for:variant,confirmedFailedDirectURL:URL(string:"https://unlisted.bilivideo.com/v"),
            usesAutomaticCDNSelection:true))
        XCTAssertNil(SameRepresentationRouteCandidateSelector.selectAlternateVariant(
            for:variant,confirmedFailedDirectURL:attempted,usesAutomaticCDNSelection:false))
        // Preserve legacy alternate selection if the native failure is unattributed.
        XCTAssertEqual(SameRepresentationRouteCandidateSelector.selectAlternateVariant(
            for:variant,usesAutomaticCDNSelection:true)?.videoURL,attempted)
    }
    func testAdditionalPublicSuffixAndExactMCDNPortEvidenceAreBounded() throws {
        let signed="https://xy11x22x33x44xy.mcdn.bilivideo.cn:9443/v?sig=fixture"
        let requested=try XCTUnwrap(URL(string:signed))
        let row=SharedAudioProbeTransportTrace.requestURLFields(requested:requested,rawDeclared:[signed])
        XCTAssertEqual(row["declaredBiliMCDNPort"],"9443")
        XCTAssertNil(SharedAudioProbeTransportTrace.requestURLFields(requested:requested,rawDeclared:[])["declaredBiliMCDNPort"])
        XCTAssertEqual(SharedAudioProbeTransportTrace.hostKind("test.bilivideo.net"),"bilivideoNet")
        XCTAssertEqual(SharedAudioProbeTransportTrace.hostKind("test.biliapi.net"),"biliAPI")
        XCTAssertEqual(SharedAudioProbeTransportTrace.hostKind("test.hdslb.com"),"biliStatic")
        XCTAssertEqual(SharedAudioProbeTransportTrace.hostKind("other.akamaized.net"),"akamaiOther")
        XCTAssertEqual(SharedAudioProbeTransportTrace.hostKind("other.mountaintoys.cn"),"knownPeerDomain")
        XCTAssertEqual(SharedAudioProbeTransportTrace.hostKind("unknown.example"),"otherDNS")
        XCTAssertFalse(row.values.joined().contains("xy11x22x33x44xy"))
        XCTAssertFalse(row.values.joined().contains("sig=fixture"))
    }
    func testAffectedAudioRoutes() throws {
        for video in ["BV1azC2z5Emg", "BV1EcUgzAETs"] {
            let root = "https://edge.mcdn.bilivideo.cn:8082/\(video)/hi?sig=a%2Fb"
            let mirror = "https://mirrorhw.bilivideo.com/\(video)/hi?sig=b%2Fa"
            let low = "https://mirrorcos.bilivideo.com/\(video)/lo?sig=own"
            let hi = try stream(30280, 192000, root, [mirror, mirror])
            let mid = try stream(30232, 128000, low)
            let unsupported = try stream(30000, 64000, low, [], "ec-3")
            let groups = DASHAudioRecovery.tracks(selected: hi, selectedURL: URL(string: root), advertised: [mid, hi, unsupported],excludeBiliMCDN:false)
            XCTAssertEqual(groups.map(\.stream.id), [30280, 30232])
            XCTAssertEqual(groups.flatMap(\.urls).map(\.absoluteString), [root, mirror, low])
            var attempted: [URL] = []
            let winner = groups.flatMap(\.urls).first { attempted.append($0); return $0.absoluteString == low }
            XCTAssertEqual(winner?.absoluteString, low)
            XCTAssertEqual(attempted.count, 3)
        }
    }

    func testMCDNIsExcludedFromSameSpecFallbackOnlyWhenConfigured() throws {
        let good="https://mirrorhw.bilivideo.com/audio?sig=a",blocked="https://edge.mcdn.bilivideo.cn/audio?sig=b"
        let hi=try stream(30280,192000,good,[blocked])
        XCTAssertEqual(DASHAudioRecovery.tracks(selected:hi,selectedURL:URL(string:good),advertised:[hi],excludeBiliMCDN:true).flatMap(\.urls).map(\.absoluteString),[good])
        XCTAssertEqual(DASHAudioRecovery.tracks(selected:hi,selectedURL:URL(string:good),advertised:[hi],excludeBiliMCDN:false).flatMap(\.urls).map(\.absoluteString),[good,blocked])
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
