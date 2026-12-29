import XCTest

@testable import bili

final class BiliAPIClientStateTests: XCTestCase {
    func testRecommendScopeChangeRetiresOldCursorAndPrewarm() async throws {
        let state=BiliAPIClientState()
        let first=await state.admitRecommendScope("guest-A",isCurrent:{true})
        let oldEpoch=try XCTUnwrap(first)
        await state.setAppRecommendFeedIndex(42,expectedEpoch:oldEpoch)
        let second=await state.admitRecommendScope("account-B",isCurrent:{true})
        let newEpoch=try XCTUnwrap(second)
        XCTAssertNotEqual(oldEpoch,newEpoch)
        await state.setAppRecommendFeedIndex(77,expectedEpoch:newEpoch)
        await state.setAppRecommendFeedIndex(99,expectedEpoch:oldEpoch)
        let cursor=await state.appRecommendFeedIndex(defaulting:0)
        XCTAssertEqual(cursor,77)
        let stale=await state.admitRecommendScope("guest-A",isCurrent:{false})
        XCTAssertNil(stale)
        let deniedFallback=await state.ownedNextAppFallbackWebFreshIndex(for:1,scope:.home,epoch:oldEpoch)
        XCTAssertNil(deniedFallback)
        await state.clearHomeRecommendState()
        let resetCursor=await state.appRecommendFeedIndex(defaulting:3)
        XCTAssertEqual(resetCursor,3)
    }

    func testPendingRequestClearOnlyRemovesMatchingID() async {
        let state = BiliAPIClientState()
        let key = makeRequestKey(bvid: "BVpending")
        let first = PendingPlayURLRequest(id: UUID(), task: pendingTask())
        let second = PendingPlayURLRequest(id: UUID(), task: pendingTask())
        defer {
            first.task.cancel()
            second.task.cancel()
        }
        let existing = await state.insertPendingPlayURLRequestIfAbsent(first, for: key)
        XCTAssertNil(existing)
        let retainedRequest = await state.insertPendingPlayURLRequestIfAbsent(second, for: key)
        XCTAssertEqual(retainedRequest?.id, first.id)
        await state.clearPendingPlayURLRequest(for: key, id: second.id)
        let requestAfterMismatchedClear = await state.pendingPlayURLRequest(for: key)
        XCTAssertEqual(requestAfterMismatchedClear?.id, first.id)
        await state.clearPendingPlayURLRequest(for: key, id: first.id)
        let requestAfterMatchingClear = await state.pendingPlayURLRequest(for: key)
        XCTAssertNil(requestAfterMatchingClear)
    }
    func testClearingOneVideoCancelsOnlyMatchingPlayURLTasks() async {
        let state = BiliAPIClientState()
        let matchingRequest = PendingPlayURLRequest(id: UUID(), task: pendingTask())
        let unrelatedRequest = PendingPlayURLRequest(id: UUID(), task: pendingTask())
        let matchingStage = PendingPlayURLStageRequest(id: UUID(), task: pendingTask())
        let unrelatedStage = PendingPlayURLStageRequest(id: UUID(), task: pendingTask())
        _ = await state.insertPendingPlayURLRequestIfAbsent(matchingRequest, for: makeRequestKey(bvid: "BVmatch"))
        _ = await state.insertPendingPlayURLRequestIfAbsent(unrelatedRequest, for: makeRequestKey(bvid: "BVother"))
        _ = await state.insertPlayURLStageTaskIfAbsent(matchingStage, for: "play|BVmatch|stage")
        _ = await state.insertPlayURLStageTaskIfAbsent(unrelatedStage, for: "play|BVother|stage")
        await state.clearPlayURLFailuresAndTasks(containing: "BVmatch")
        XCTAssertTrue(matchingRequest.task.isCancelled)
        XCTAssertTrue(matchingStage.task.isCancelled)
        XCTAssertFalse(unrelatedRequest.task.isCancelled)
        XCTAssertFalse(unrelatedStage.task.isCancelled)
        await state.clearAllPlayURLFailuresAndTasks()
        XCTAssertTrue(unrelatedRequest.task.isCancelled)
        XCTAssertTrue(unrelatedStage.task.isCancelled)
    }
    func testRetiredPlayURLFlightCannotOverwriteSuccessorCacheOrClearItsOwner() async throws {
        let state=BiliAPIClientState(),cache=PlayURLCache()
        let key=PlayURLCacheKey(bvid:"BV1cacheowner",cid:41,requestedQuality:80,audioLanguage:"default",fnval:"4048",fnver:"0",platform:"fixture")
        let scope=PlayURLCacheLoginScope(isLoggedIn:true,userMID:17,guestModeEnabled:false,credentialVersion:1,networkGeneration:2)
        let pendingKey=PendingPlayURLRequestKey(cacheKey:key,scope:scope)
        let old=PendingPlayURLRequest(task:pendingTask()),new=PendingPlayURLRequest(task:pendingTask())
        defer{old.retire();new.retire()}
        _=await state.insertPendingPlayURLRequestIfAbsent(old,for:pendingKey)
        await state.clearPlayURLFailuresAndTasks(containing:key.bvid,cid:key.cid)
        XCTAssertFalse(old.authority.permitsConsumption)
        _=await state.insertPendingPlayURLRequestIfAbsent(new,for:pendingKey)
        let fresh=try JSONDecoder().decode(PlayURLData.self,from:Data(#"{"quality":80,"accept_quality":[80],"durl":[{"url":"https://fresh.invalid/movie.mp4"}]}"#.utf8))
        let obsolete=try JSONDecoder().decode(PlayURLData.self,from:Data(#"{"quality":80,"accept_quality":[80],"durl":[{"url":"https://obsolete.invalid/movie.mp4"}]}"#.utf8))
        await cache.store(fresh,for:key,scope:scope,publicationAuthority:new.authority)
        // The old task might ignore cancellation and return data late. Both the
        // API cache commit and the state registry must reject that old owner.
        await cache.store(obsolete,for:key,scope:scope,publicationAuthority:old.authority)
        await state.clearPendingPlayURLRequest(for:pendingKey,id:old.id)
        let retained=await state.pendingPlayURLRequest(for:pendingKey)
        XCTAssertEqual(retained?.id,new.id)
        let data=await cache.value(for:key,scope:scope)
        XCTAssertEqual(data?.durl?.first?.url,"https://fresh.invalid/movie.mp4")
        await state.clearPendingPlayURLRequest(for:pendingKey,id:new.id)
        XCTAssertTrue(new.authority.permitsConsumption)
        await cache.store(obsolete,for:key,scope:scope,publicationAuthority:new.authority)
        let stillFresh=await cache.value(for:key,scope:scope)
        XCTAssertEqual(stillFresh?.durl?.first?.url,"https://fresh.invalid/movie.mp4")
    }
    private func makeRequestKey(bvid: String) -> PendingPlayURLRequestKey {
        PendingPlayURLRequestKey(
            cacheKey: PlayURLCacheKey(
                bvid: bvid, cid: 1, requestedQuality: 80, audioLanguage: "", fnval: "4048", fnver: "0", platform: "web"),
            scope: PlayURLCacheLoginScope(isLoggedIn: false, userMID: nil, guestModeEnabled: false))
    }
    private func pendingTask() -> Task<PlayURLData, Error> {
        Task {
            try await Task.sleep(for: .seconds(60))
            throw CancellationError()
        }
    }
}
