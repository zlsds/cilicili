import Foundation
import XCTest
#if os(macOS)
@testable import CiliciliMac
#else
@testable import bili
#endif

@MainActor final class SharedReferenceHistoryFinalizationTests:XCTestCase {
    private actor Calls {
        var sent=0
        func mark(){sent+=1}
        func count()->Int{sent}
    }
    func testExactClosingLeaseRetainsLaneDedupesAndRevokesOnSuccessor() async throws {
        let closing=UUID(),successor=UUID(),lease=SharedReferenceHistoryFinalizationLease()
        let lane=SharedPlaybackHistoryProgressLane(),calls=Calls()
        let credential=BiliAccountCredentialSnapshot(accountMID:7101,cookieHeader:"fixture",anonymousCookieHeader:"",
            accessKey:nil,credentialKind:.web,isLoggedIn:true,csrfToken:"fixture",version:1,isPurposeEnabled:true)
        let owner=try XCTUnwrap(SharedPlaybackHistoryWriteOwner(scope:.init(purpose:.historyWrite,credential:credential,
            multiAccountEnabled:true,guestModeEnabled:false),privacyGeneration:0,incognito:false))
        let report=SharedPlaybackHistoryReport(aid:10,cid:20,progress:90,duration:180,bvid:"BV17x411w7KC",
            pgcSeasonID:nil,pgcEpisodeID:nil)
        lease.begin(closing,lane:lane)
        XCTAssertTrue(lease.owns(closing))
        XCTAssertTrue(lane.submit(report,owner:owner,threshold:5,force:true){_,_ in
            do{try await Task.sleep(for:.milliseconds(200))}catch{return}
            guard !Task.isCancelled else{return};await calls.mark()
        })
        lease.begin(closing,lane:lane)
        XCTAssertTrue(lease.owns(closing))
        XCTAssertFalse(lane.submit(report,owner:owner,threshold:5,force:true){_,_ in await calls.mark()})
        lease.begin(successor,lane:lane)
        XCTAssertFalse(lease.owns(closing))
        XCTAssertTrue(lease.owns(successor))
        XCTAssertFalse(lane.submit(report,owner:owner,threshold:5,force:true){_,_ in await calls.mark()},
                       "same media sample stays deduped across closing lane retirement")
        try await Task.sleep(for:.milliseconds(250))
        let count=await calls.count()
        XCTAssertEqual(count,0,"successor canceled the pending closing lane")
        lease.retire();XCTAssertFalse(lease.owns(successor))
    }
}
