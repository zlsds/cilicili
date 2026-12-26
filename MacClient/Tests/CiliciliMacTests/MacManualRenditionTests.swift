import XCTest
@testable import CiliciliMac

/// No account, network, media files, or player instance. These are menu/policy fixtures,
/// not measurements of a successful switch or of its video/audio output.
final class MacManualRenditionTests: XCTestCase {
    private let scope=PlaybackCDNRouteHealthScope(networkClass:"wifi",networkGeneration:7)
    private func fixture() throws -> PlayURLData {
        let versions:[(q:Int,w:Int,h:Int,fps:String)]=[(120,3840,2160,"30"),(120,3840,2160,"60"),(116,1920,1080,"40.289")]
        let object:[String:Any]=[
            "quality":120,"accept_quality":[126,120,116],"dash":[
                "duration":180, "video":versions.map { v -> [String:Any] in
                    ["id":v.q,"width":v.w,"height":v.h,"codecid":12,"codecs":"hev1.1.6.L153.B0",
                     "mime_type":"video/mp4","frame_rate":v.fps,
                     "base_url":"https://upos-sz-mirrorcos.bilivideo.com/video-"+v.fps+".m4s","bandwidth":1_500_000]
                },
                "audio":[["id":30280,"codecs":"mp4a.40.2","mime_type":"audio/mp4","bandwidth":128_000,
                          "base_url":"https://upos-sz-mirrorcos.bilivideo.com/audio.m4s"]]
            ]]
        return try JSONDecoder().decode(PlayURLData.self,from:JSONSerialization.data(withJSONObject:object))
    }
    func testSameQualityTwoRatesAndLockedOrAbsentChoices() throws {
        let data=try fixture()
        let source=MacRenditionManifest(bvid:"test",cid:7,data:data,expiresAt:.distantFuture,backup:false,cellular:false)
        let plan=try XCTUnwrap(MacDeclaredPlaybackPlan.resolve(data:data,scope:scope,credentialVersion:1,accountMID:nil,
            codec:.forceHEVC,preferredQuality:120,requiresHardwareDecode:true,isCellularNetwork:false))
        let options=source.options(plan:plan)
        XCTAssertEqual(Set(options.filter{ $0.quality==120 && $0.width==3840 && $0.height==2160 }.compactMap(\.fps)),["30","60"])
        XCTAssertEqual(options.first{ $0.quality==116 }?.fps,"40.289")
        XCTAssertEqual(Set(options.map(\.quality)),[116,120])
        XCTAssertEqual(Set(options.map(\.codec)),[.hevc])
        XCTAssertEqual(Set(options.map(\.testIdentifier)).count,3)
        for choice in options {
            let narrowed=try XCTUnwrap(source.exactData(for:choice))
            XCTAssertEqual(narrowed.dash?.audio?.map(\.baseURL),data.dash?.audio?.map(\.baseURL))
            let next=try XCTUnwrap(MacDeclaredPlaybackPlan.resolve(data:narrowed,scope:scope,credentialVersion:1,accountMID:nil,
                codec:.forceHEVC,preferredQuality:choice.quality,requiresHardwareDecode:true,isCellularNetwork:false,exactRendition:choice))
            XCTAssertEqual(MacRenditionKey(next.variant),choice)
            let other=try XCTUnwrap(options.first(where:{ $0 != choice }))
            XCTAssertNil(MacDeclaredPlaybackPlan.resolve(data:narrowed,scope:scope,credentialVersion:1,accountMID:nil,
                codec:.forceHEVC,preferredQuality:other.quality,requiresHardwareDecode:true,isCellularNetwork:false,exactRendition:other))
        }
    }
}
