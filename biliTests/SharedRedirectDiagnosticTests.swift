import Foundation
import XCTest
#if os(macOS)
@testable import CiliciliMac
#else
@testable import bili
#endif

final class SharedRedirectDiagnosticTests: XCTestCase {
    func testPublicFamilyIsFixedDiagnosticVocabularyNotAuthorization() throws {
        let cases:[(String,String)] = [
            ("cn-bj-ctcc-01.bilivideo.com","biliCNPattern"),
            ("ec-bj-cu-01.bilivideo.cn","biliECPattern"),
            ("upos-sz-mirrorhw.bilivideo.com","biliUPOSPattern"),
            ("proxy-tf-hw.bilivideo.com","biliUPOSPattern"),
            ("peer-secret.mcdn.bilivideo.cn","biliMCDN"),
            ("edge-302ppio.bilivideo.com","bili302PPIOPattern"),
            ("edge-302kodo.bilivideo.com","bili302KodoPattern"),
            ("edge-302.bilivideo.com","bili302OtherPattern"),
            ("peer-secret.edge.mountaintoys.cn","peerMountaintoysEdgePattern"),
            ("peer-secret.nexusedgeio.com","peerNexusEdgePattern"),
            ("peer-secret.ahdohpiechei.com","peerAhdohpiecheiPattern"),
            ("peer-secret.szbdyd.com","peerSZBDYDPattern"),
            ("upos-hz-mirrorakam.akamaized.net","biliKnownAkamaiHost"),
            ("peer-secret.akamaized.net","akamaiOther"),
            ("apd-0a1b2c3d.v.smtcdns.com","tencentVideoAPDHexPattern"),
            ("APD-0123456789ABCDEF.v.smtcdns.com.","tencentVideoAPDHexPattern"),
            ("apd-.v.smtcdns.com","tencentVideoAPDOtherPattern"),
            ("apd-xyz.v.smtcdns.com","tencentVideoAPDOtherPattern"),
            ("apd-a.extra.v.smtcdns.com","smtcdnsOtherPattern"),
            ("apd-a.v.smtcdns.com.evil.example","otherDNS"),
            ("unknown.smtcdns.com","smtcdnsOtherPattern"),
            ("peer-secret.nexitech.cn","nexitechExternalFamily"),
            ("peer-secret.yirujs.com","yirujsExternalFamily"),
            ("peer-secret.yirujs.com.evil.example","otherDNS"),
            ("peer-secret.cdn.dnsv1.com","tencentPublicCNAMEFamily"),
            ("peer-secret.bdydns.com","baiduPublicCNAMEFamily"),
            ("cn-bj-ctcc-01.bilivideo.com.evil.example","otherDNS"),
            ("peer-secret.szbdyd.com.evil.example","otherDNS"),
            ("peer-secret.bdydns.com.evil.example","otherDNS"),
            ("192.0.2.1","ipv4Literal"),
            ("[2001:db8::1]","ipv6Literal"),
            ("unknown-peer.example","otherDNS"),
        ]
        for (host,expected) in cases {XCTAssertEqual(SharedAudioProbeTransportTrace.redirectPublicFamily(host),expected)}
        let original=try XCTUnwrap(URL(string:"https://upos-test.bilivideo.com/media?sig=fixture"))
        for host in ["apd-0a1b2c3d.v.smtcdns.com","edge.smtcdns.net","peer-secret.nexitech.cn","peer-secret.yirujs.com"] {
            let target=try XCTUnwrap(URL(string:"https://\(host)/media?sig=fixture"))
            XCTAssertEqual(SharedMediaProbeRedirectFence.redirectVerdict(original:original,target:target,excludeBiliMCDN:true),.allowedBiliPartnerDefaultPort)
            XCTAssertTrue(SharedMediaProbeRedirectFence.permitsRedirect(original:original,target:target,excludeBiliMCDN:true))
            XCTAssertFalse(BiliDeclaredMediaPolicy.acceptsRelay(target))
            let redirectResponse=try XCTUnwrap(HTTPURLResponse(url:original,statusCode:302,httpVersion:"HTTP/1.1",headerFields:["Location":target.absoluteString]))
            XCTAssertFalse(MPVStableVideoRangeRelay.isDisallowedRedirectResponse(redirectResponse,requestURL:original))
        }
        for host in ["peer-secret.cdn.dnsv1.com","peer-secret.bdydns.com","upos-hz-mirrorakam.akamaized.net",
                     "peer-secret.yirujs.com.evil.example","unknown-peer.example"] {
            let target=try XCTUnwrap(URL(string:"https://\(host)/media?sig=fixture"))
            XCTAssertEqual(SharedMediaProbeRedirectFence.redirectVerdict(original:original,target:target,excludeBiliMCDN:true),.outsideMediaAllowlist)
            XCTAssertFalse(BiliDeclaredMediaPolicy.acceptsRelay(target))
        }
        let nonDefaultPartner=try XCTUnwrap(URL(string:"https://peer-secret.yirujs.com:8443/media?sig=fixture"))
        XCTAssertEqual(SharedMediaProbeRedirectFence.redirectVerdict(original:original,target:nonDefaultPartner,excludeBiliMCDN:true),.outsideMediaAllowlist)
        let httpPartner=try XCTUnwrap(URL(string:"http://peer-secret.yirujs.com/media?sig=fixture"))
        XCTAssertEqual(SharedMediaProbeRedirectFence.redirectVerdict(original:original,target:httpPartner,excludeBiliMCDN:true),.nonHTTPS)
        let userinfoPartner=try XCTUnwrap(URL(string:"https://u:p@peer-secret.yirujs.com/media?sig=fixture"))
        XCTAssertEqual(SharedMediaProbeRedirectFence.redirectVerdict(original:original,target:userinfoPartner,excludeBiliMCDN:true),.userinfo)
        let regional=try XCTUnwrap(URL(string:"https://cn-bj-ctcc-01.bilivideo.com/media?os=mcdn"))
        XCTAssertEqual(SharedMediaProbeRedirectFence.redirectVerdict(original:original,target:regional,excludeBiliMCDN:true),.allowedBiliDefaultPort)
        XCTAssertTrue(SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL(regional,excludeBiliMCDN:true))
        XCTAssertEqual(SharedAudioProbeTransportTrace.osMCDNQueryDiagnostic(regional),"true")
    }

    func testAudioAndStrictRelayRedirectDiagnosticsRemainRedactedAndDistinguishProvenance() throws {
        let original=try XCTUnwrap(URL(string:"https://upos-test.bilivideo.com/private-media?sig=private-fixture&os=mcdn"))
        let target=try XCTUnwrap(URL(string:"https://arbitrary-peer-label.example/private-media?sig=private-fixture&os=mcdn"))
        let response=try XCTUnwrap(HTTPURLResponse(url:original,statusCode:302,httpVersion:"HTTP/1.1",headerFields:["Location":target.absoluteString]))
        let audio=SharedAudioProbeTransportTrace.redirectFields(original:original,declared:[original],response:response,newURL:target,allowed:false,denial:"policy",verdict:.outsideMediaAllowlist)
        XCTAssertEqual(audio["targetHostKind"],"otherDNS")
        XCTAssertEqual(audio["sourcePublicFamily"],"biliUPOSPattern")
        XCTAssertEqual(audio["targetPublicFamily"],"otherDNS")
        XCTAssertEqual(audio["targetOSMCDNQuery"],"true")
        XCTAssertEqual(audio["exactDeclaredTarget"],"false")
        XCTAssertEqual(audio["samePathBytes"],"true")
        XCTAssertEqual(audio["sameQueryBytes"],"true")
        XCTAssertTrue(MPVStableVideoRangeRelay.isDisallowedRedirectResponse(response,requestURL:original))
        let relay=SharedAudioProbeTransportTrace.strictRelayRedirectFields(original:original,approved:[original],response:response)
        XCTAssertEqual(relay["targetPublicFamily"],"otherDNS")
        XCTAssertEqual(relay["strictLocationPolicyReason"],"outsideMediaAllowlist")
        XCTAssertEqual(relay["redirectEvidenceSource"],"responseLocation")
        XCTAssertEqual(relay["exactApprovedTarget"],"false")
        XCTAssertNil(relay["fenceReason"]);XCTAssertNil(relay["parsedMatchesFoundation"]);XCTAssertNil(relay["exactDeclaredTarget"])
        XCTAssertEqual(SharedAudioProbeTransportTrace.strictRelayRedirectFields(original:original,approved:nil,response:response)["exactApprovedTarget"],"unknown")
        XCTAssertEqual(SharedAudioProbeTransportTrace.strictRelayRedirectFields(original:original,approved:[target],response:response)["exactApprovedTarget"],"true")
        let missing=try XCTUnwrap(HTTPURLResponse(url:original,statusCode:302,httpVersion:"HTTP/1.1",headerFields:[:]))
        XCTAssertEqual(SharedAudioProbeTransportTrace.strictRelayRedirectFields(original:original,approved:[original],response:missing)["exactApprovedTarget"],"unknown")
        XCTAssertEqual(SharedAudioProbeTransportTrace.strictRelayRedirectFields(original:original,approved:[original],response:missing)["targetOSMCDNQuery"],"unknown")
        for fields in [audio,relay] {
            let output=fields.values.joined(separator:" ")
            for secret in ["arbitrary-peer-label","private-media","private-fixture","https://","upos-test"] {
                XCTAssertFalse(output.contains(secret))
            }
        }
    }
}
