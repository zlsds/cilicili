import XCTest
#if canImport(bili)
@testable import bili
#elseif canImport(CiliciliMac)
@testable import CiliciliMac
#endif

final class SharedPlaybackLinkAdmissionTests: XCTestCase {
    typealias Plan = BiliPlaybackLinkAdmission
    private let bvid="BV1xx411c7mD"
    private var pages: [VideoPage] {
        [1,2].map { VideoPage(cid:$0*10,page:$0,part:nil,duration:nil,dimension:nil) }
    }
    func testOrdinaryBVDefersWithoutInventingCID() throws {
        let plan=Plan(bvid:bvid,aid:nil,page:nil,cid:nil)
        guard case .deferred(let value)=plan.lookup else { return XCTFail("ordinary link must avoid a second detail lookup") }
        XCTAssertEqual(value,bvid)
        XCTAssertNil(plan.overlapCandidate)
        XCTAssertNil(try plan.verifiedPart(actualBVID:bvid,actualAID:123,defaultCID:10,pages:pages))
    }
    func testConfirmedCIDCanOverlapButMustMatchAuthoritativePart() throws {
        let plan=Plan(bvid:bvid,aid:nil,page:2,cid:20)
        guard case .bvid(let value)=plan.lookup else { return XCTFail("explicit part requires /view") }
        XCTAssertEqual(value,bvid)
        XCTAssertEqual(plan.overlapCandidate, .init(bvid:bvid,cid:20))
        XCTAssertEqual(try plan.verifiedPart(actualBVID:bvid,actualAID:123,defaultCID:10,pages:pages),plan.overlapCandidate)
        XCTAssertThrowsError(try plan.verifiedPart(actualBVID:"other",actualAID:123,defaultCID:10,pages:pages))
        XCTAssertThrowsError(try plan.verifiedPart(actualBVID:bvid,actualAID:123,defaultCID:10,pages:[]))
        let wrongPage=Plan(bvid:bvid,aid:nil,page:1,cid:20)
        XCTAssertThrowsError(try wrongPage.verifiedPart(actualBVID:bvid,actualAID:123,defaultCID:10,pages:pages))
    }
    func testAidAndPageOnlyWaitForAuthority() throws {
        let aid=Plan(bvid:nil,aid:123,page:2,cid:20)
        guard case .aid(123)=aid.lookup else { return XCTFail("AV link must resolve through aid") }
        XCTAssertNil(aid.overlapCandidate)
        XCTAssertEqual(try aid.verifiedPart(actualBVID:bvid,actualAID:123,defaultCID:10,pages:pages)?.cid,20)
        XCTAssertThrowsError(try aid.verifiedPart(actualBVID:bvid,actualAID:234,defaultCID:10,pages:pages))
        let p1=Plan(bvid:bvid,aid:nil,page:1,cid:nil)
        XCTAssertNil(p1.overlapCandidate)
        XCTAssertEqual(try p1.verifiedPart(actualBVID:bvid,actualAID:nil,defaultCID:10,pages:nil)?.cid,10)
        let p2=Plan(bvid:bvid,aid:nil,page:2,cid:nil)
        XCTAssertNil(p2.overlapCandidate)
        XCTAssertThrowsError(try p2.verifiedPart(actualBVID:bvid,actualAID:nil,defaultCID:10,pages:nil))
    }
    func testInvalidCIDAndMissingIdentityCannotNominate() throws {
        let missing=Plan(bvid:nil,aid:nil,page:nil,cid:10)
        guard case .invalid=missing.lookup else { return XCTFail("missing identity must not query") }
        XCTAssertNil(missing.overlapCandidate)
        let invalid=Plan(bvid:bvid,aid:nil,page:nil,cid:0)
        XCTAssertNil(invalid.overlapCandidate)
        XCTAssertThrowsError(try invalid.verifiedPart(actualBVID:bvid,actualAID:nil,defaultCID:10,pages:pages))
    }

    private final class Recorder: @unchecked Sendable {
        private let lock=NSLock()
        private var log=[String]()
        func record(_ value:String) { lock.withLock { log.append(value) } }
        var events:[String] { lock.withLock { log } }
    }

    func testScopedRequestMovesFromBeginToViewToProofWithoutCancellingWinner() async throws {
        let plan=Plan(bvid:bvid,aid:nil,page:nil,cid:10), calls=Recorder()
        let result=try await plan.resolve(begin:{ candidate in
            calls.record("begin")
            return .init(handle:candidate,cancel:{calls.record("cancel")})
        },fetch:{ calls.record("view"); return 10 },verify:{ number in
            calls.record("verify")
            return try plan.verifiedPart(actualBVID:self.bvid,actualAID:nil,defaultCID:number,pages:nil)
        })
        XCTAssertEqual(result.pending?.handle,result.part)
        XCTAssertNotNil(result.pending)
        XCTAssertEqual(calls.events,["begin","view","verify"])
    }

    func testUnverifiedOrFailingLookupDisposesProvisionalWork() async {
        enum Fault:Error { case failed }
        let plan=Plan(bvid:bvid,aid:nil,page:nil,cid:10)
        for failDuringFetch in [true,false] {
            let calls=Recorder()
            do {
                _=try await plan.resolve(begin:{ candidate in
                    .init(handle:candidate,cancel:{calls.record("cancel")})
                },fetch:{ () async throws -> Int in
                    if failDuringFetch { throw Fault.failed }; return 999
                },verify:{ number in
                    try plan.verifiedPart(actualBVID:self.bvid,actualAID:nil,defaultCID:number,pages:nil)
                })
                XCTFail("unverified operation must not escape")
            } catch { XCTAssertEqual(calls.events,["cancel"]) }
        }
    }

    func testExplicitRouteWithoutTransportDoesNotWaitForAnotherRequest() async throws {
        let plan=Plan(bvid:bvid,aid:nil,page:nil,cid:10), calls=Recorder()
        let result=try await plan.resolve(begin:{ _ -> Plan.Pending<Never>? in
            nil
        },fetch:{ calls.record("view"); return 10 },verify:{ number in
            try plan.verifiedPart(actualBVID:self.bvid,actualAID:nil,defaultCID:number,pages:nil)
        })
        XCTAssertEqual(result.part?.cid,10)
        XCTAssertNil(result.pending)
        XCTAssertEqual(calls.events,["view"])
    }

    func testCancellationWhileReadingViewCancelsTransportWithoutTransferring() async {
        let calls=Recorder(), started=expectation(description:"fetch entered")
        let plan=Plan(bvid:bvid,aid:nil,page:nil,cid:10)
        let task=Task {
            try await plan.resolve(begin:{ candidate in
                .init(handle:candidate,cancel:{ calls.record("cancel") })
            },fetch:{ () async throws -> Int in
                started.fulfill()
                try await Task.sleep(nanoseconds:10_000_000_000)
                return 10
            },verify:{ _ in calls.record("verify"); return plan.overlapCandidate })
        }
        await fulfillment(of:[started],timeout:2)
        task.cancel()
        do { _=try await task.value; XCTFail("cancelled fetch unexpectedly resolved") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertTrue(calls.events.contains("cancel"))
        XCTAssertFalse(calls.events.contains("verify"))
    }
}
