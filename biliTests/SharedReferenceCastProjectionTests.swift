import Foundation
import XCTest
#if os(macOS)
@testable import CiliciliMac
#else
@testable import bili
#endif

@MainActor final class SharedReferenceCastProjectionTests:XCTestCase {
    private func decode(_ json:String)throws->PlayURLData {
        try JSONDecoder.bili.decode(PlayURLData.self,from:Data(json.utf8))
    }
    private func originalPlan()throws->MacDeclaredPlaybackPlan {
        let data=try decode(#"{"quality":80,"accept_quality":[80],"dash":{"video":[{"id":80,"baseUrl":"https://upos-sz-mirrorcos.bilivideo.com/f.mp4?deadline=1999999999","bandwidth":2200000,"codecs":"avc1.640028","codecid":7,"width":1920,"height":1080,"frameRate":"30"}],"audio":[{"id":30280,"baseUrl":"https://upos-sz-mirrorcos.bilivideo.com/a.m4s?deadline=1999999999","bandwidth":128000,"codecs":"mp4a.40.2"}]}}"#)
        let expiry=Date().addingTimeInterval(120)
        return try XCTUnwrap(MacDeclaredPlaybackPlan.resolve(data:data,scope:.current(),credentialVersion:1,
            accountMID:41,codec:.automatic,preferredQuality:80,networkSelection:.automatic))
            .retaining(.init(bvid:"BV17x411w7KC",cid:111,data:data,expiresAt:expiry,backup:false,cellular:false))
    }
    func testCastProjectionOnlyUsesExactCompleteDeclaredDURLAndRetainsOriginalDASH() throws {
        let original=try originalPlan(),expiry=Date().addingTimeInterval(120)
        let primary="https://upos-sz-mirrorcos.bilivideo.com/muxed.mp4?deadline=1999999999"
        let backup="https://upos-sz-mirrorbd.bilivideo.com/muxed.mp4?deadline=1999999999"
        let excluded="https://mcdn.bilivideo.cn/muxed.mp4?deadline=1999999999"
        let integrated=try decode("{\"quality\":80,\"accept_quality\":[80],\"durl\":[{\"url\":\"\(primary)\",\"backup_url\":[\"\(backup)\",\"\(excluded)\"]}]}")
        let cast=try XCTUnwrap(DesktopCatalog.declaredCastProjection(data:integrated,expiresAt:expiry,
            requestedQuality:80,original:original,requiresHeaderProxy:false))
        XCTAssertEqual(cast.quality,80)
        XCTAssertTrue([primary,backup].contains(cast.url.absoluteString))
        XCTAssertFalse(([cast.url]+cast.backups).contains{ $0.absoluteString==excluded })
        XCTAssertNil(cast.data.dash)
        XCTAssertNotNil(original.variant.audioStream)
        XCTAssertNotNil(original.manualManifest?.data.dash)
        XCTAssertNil(original.manualManifest?.data.durl)
        XCTAssertNil(DesktopCatalog.declaredCastProjection(data:integrated,expiresAt:.distantPast,
            requestedQuality:80,original:original,requiresHeaderProxy:false))
        XCTAssertNil(DesktopCatalog.declaredCastProjection(data:integrated,expiresAt:expiry,
            requestedQuality:32,original:original,requiresHeaderProxy:false))
        XCTAssertNil(DesktopCatalog.declaredCastProjection(data:try XCTUnwrap(original.manualManifest).data,
            expiresAt:expiry,requestedQuality:80,original:original,requiresHeaderProxy:false))
        let multipart=try decode("{\"quality\":80,\"durl\":[{\"url\":\"\(primary)\"},{\"url\":\"\(backup)\"}]}")
        XCTAssertNil(DesktopCatalog.declaredCastProjection(data:multipart,expiresAt:expiry,
            requestedQuality:80,original:original,requiresHeaderProxy:false))
        let blocked=try decode("{\"quality\":80,\"durl\":[{\"url\":\"\(excluded)\"}]}")
        XCTAssertNil(DesktopCatalog.declaredCastProjection(data:blocked,expiresAt:expiry,
            requestedQuality:80,original:original,requiresHeaderProxy:false))
    }
    #if os(iOS)
    private final class OwnerState { var current=true }
    func testExternalCastGrantExpiresAndRetiresWithActualOwner() {
        let owner=OwnerState()
        let permit=ReferenceCastPermit(expiresAt:Date().addingTimeInterval(120),ownerIsCurrent:{owner.current})
        XCTAssertTrue(permit.isCurrent())
        owner.current=false
        XCTAssertFalse(permit.isCurrent())
        let expired=ReferenceCastPermit(expiresAt:.distantPast,ownerIsCurrent:{true})
        XCTAssertFalse(expired.isCurrent())
    }
    #endif
}
