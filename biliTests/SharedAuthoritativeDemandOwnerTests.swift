import XCTest
#if canImport(bili)
@testable import bili
#elseif canImport(CiliciliMac)
@testable import CiliciliMac
#endif

final class SharedAuthoritativeDemandOwnerTests:XCTestCase {
    private let bvid="BV1xx411c7mD"
    private func owner(now:Double=10) throws -> SharedAuthoritativeDemandOwner<Int> {
        try XCTUnwrap(SharedAuthoritativeDemandOwner(bvid:bvid,authoritativeBVID:bvid,
            defaultCID:22,selectedCID:22,pages:[.init(cid:22,page:1,part:nil,duration:nil,dimension:nil)],scope:7,now:now))
    }
    func testConfirmedAuthorityFirstOnlyCanonicalUnseededUGC() {
        XCTAssertTrue(SharedColdForegroundDemandAdmission.allows(bvid:bvid,seedCID:nil,selectedCID:nil,isPGC:false))
        XCTAssertFalse(SharedColdForegroundDemandAdmission.allows(bvid:bvid,seedCID:22,selectedCID:nil,isPGC:false))
        XCTAssertFalse(SharedColdForegroundDemandAdmission.allows(bvid:bvid,seedCID:nil,selectedCID:22,isPGC:false))
        XCTAssertFalse(SharedColdForegroundDemandAdmission.allows(bvid:bvid,seedCID:nil,selectedCID:nil,isPGC:true))
        XCTAssertFalse(SharedColdForegroundDemandAdmission.allows(bvid:"av123",seedCID:nil,selectedCID:nil,isPGC:false))
        XCTAssertFalse(SharedColdForegroundDemandAdmission.allows(bvid:"BV1",seedCID:nil,selectedCID:nil,isPGC:false))
    }
    func testOnlyExactCanonicalDefaultCreatesOwner() {
        XCTAssertNil(SharedAuthoritativeDemandOwner(bvid:bvid,authoritativeBVID:"wrong",defaultCID:22,selectedCID:22,pages:nil,scope:1))
        XCTAssertNil(SharedAuthoritativeDemandOwner(bvid:bvid,authoritativeBVID:bvid,defaultCID:22,selectedCID:33,pages:nil,scope:1))
        XCTAssertNil(SharedAuthoritativeDemandOwner(bvid:bvid,authoritativeBVID:bvid,defaultCID:nil,selectedCID:22,pages:nil,scope:1))
    }
    @MainActor func testSameOwnerExecutesActualCallbackExactlyOnce() async throws {
        let owner=try owner()
        var calls=0
        XCTAssertTrue(owner.isEligible(identity:owner.identity,scope:7,now:10))
        let value=try await owner.request(current:{(owner.identity,7)},now:10,operation:{calls+=1;return 42})
        XCTAssertEqual(value,42)
        XCTAssertFalse(owner.isEligible(identity:owner.identity,scope:7,now:11))
        do {
            _=try await owner.request(current:{(owner.identity,7)},now:11,operation:{calls+=1;return 0})
            XCTFail("one owner may not open twice")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(calls,1)
    }
    @MainActor func testExpiredOrMismatchedOwnerDoesNotEnterTransport() async throws {
        for (changedScope,now) in [(8,10.0),(7,31.0)] {
            let owner=try owner()
            var calls=0
            XCTAssertFalse(owner.isEligible(identity:owner.identity,scope:changedScope,now:now))
            do {
                _=try await owner.request(current:{(owner.identity,changedScope)},now:now,operation:{calls+=1;return 1})
                XCTFail("no authority for network admission")
            } catch { XCTAssertTrue(error is CancellationError) }
            XCTAssertEqual(calls,0)
        }
    }
    @MainActor func testSupersededNetworkResultCannotEscape() async throws {
        let owner=try owner()
        var currentScope:Int?=7
        var calls=0
        do {
            _=try await owner.request(current:{(owner.identity,currentScope)},now:10,operation:{
                calls += 1
                currentScope=8
                return 42
            })
            XCTFail("stale result escaped")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(calls,1)
    }
    @MainActor func testExplicitResultScopeCannotFallBackToAuthorityScope() async throws {
        let owner=try owner()
        do {
            _=try await owner.request(current:{(owner.identity,7)},resultScope:{nil},now:10,operation:{42})
            XCTFail("nil playback scope must reject")
        } catch {XCTAssertTrue(error is CancellationError)}
    }
}
