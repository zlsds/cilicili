import Foundation
import XCTest

@testable import bili

/// 启动链路云端历史门控回归：无本地历史时，url 阶段不得被 /x/v2/history
/// 的完整耗时阻塞；预算内拿到按原语义恢复，晚到则走延迟校正。
@MainActor final class CloudHistoryStartupGateTests: XCTestCase {
    func testSlowCloudHistoryDoesNotBlockStartupGate() async throws {
        let aid = Int.random(in: 1_000_000...9_000_000)
        let cid = Int.random(in: 100_000...999_999)
        let api = try makeAPI()
        let identity = try XCTUnwrap(api.cloudHistoryReadRequest()?.identity)
        let vm = try makeDetailVM(api: api, aid: aid, cid: cid)
        let history = try makeHistory(progress: 500, cid: cid)
        await VideoPreloadCenter.shared.prefetchCloudHistoryProgress(aid: aid, identity: identity,
            isCurrent: { api.cloudHistoryReadRequest()?.identity == identity }) {
            try? await Task.sleep(nanoseconds: 800_000_000)
            return history
        }
        let data = emptyPlayURLData()
        let start = CACurrentMediaTime()
        let redirected = await vm.prepareHistoryResumeBeforeApplyingPlayURL(data, cid: cid)
        let elapsed = CACurrentMediaTime() - start
        XCTAssertFalse(redirected)
        XCTAssertLessThan(
            elapsed, 0.5, "Startup gate must time-box the cloud history wait instead of blocking on the full request.")
        XCTAssertNil(vm.pendingPlaybackHistoryResumeTime)
        // 晚到的历史仍要生效：播放器未创建时写入待恢复路径。
        let deadline = ContinuousClock.now + .seconds(2)
        while vm.pendingPlaybackHistoryResumeTime == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(vm.pendingPlaybackHistoryResumeTime, 500)
        XCTAssertEqual(vm.pendingPlaybackHistoryResumeCID, cid)
    }
    func testFastCloudHistoryResumesWithinGate() async throws {
        let aid = Int.random(in: 1_000_000...9_000_000)
        let cid = Int.random(in: 100_000...999_999)
        let api = try makeAPI()
        let identity = try XCTUnwrap(api.cloudHistoryReadRequest()?.identity)
        let vm = try makeDetailVM(api: api, aid: aid, cid: cid)
        let history = try makeHistory(progress: 300, cid: cid)
        await VideoPreloadCenter.shared.prefetchCloudHistoryProgress(aid: aid, identity: identity,
            isCurrent: { api.cloudHistoryReadRequest()?.identity == identity }) {
            try? await Task.sleep(nanoseconds: 10_000_000)
            return history
        }
        let start = CACurrentMediaTime()
        let redirected = await vm.prepareHistoryResumeBeforeApplyingPlayURL(emptyPlayURLData(), cid: cid)
        let elapsed = CACurrentMediaTime() - start
        XCTAssertFalse(redirected)
        XCTAssertLessThan(elapsed, 0.5, "A fast history response must never stretch the startup gate.")
        // 门控的核心性质是"不阻塞 + 恢复最终生效"。快历史通常在门内写入
        // pending，主线程拥塞时可能走晚到校正路径，两者都必须在短时间内生效。
        let deadline = ContinuousClock.now + .seconds(2)
        while vm.pendingPlaybackHistoryResumeTime == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(vm.pendingPlaybackHistoryResumeTime, 300)
        XCTAssertEqual(vm.pendingPlaybackHistoryResumeCID, cid)
    }
    func testSharedHistoryPrefetchDedupsAndCaches() async throws {
        let aid = Int.random(in: 1_000_000...9_000_000)
        let cid = Int.random(in: 100_000...999_999)
        let history = try makeHistory(progress: 120, cid: cid)
        let api = try makeAPI()
        let identity = try XCTUnwrap(api.cloudHistoryReadRequest()?.identity)
        let counter = FetchCounter()
        await VideoPreloadCenter.shared.prefetchCloudHistoryProgress(aid: aid, identity: identity,
            isCurrent: { api.cloudHistoryReadRequest()?.identity == identity }) {
            await counter.bump()
            try? await Task.sleep(nanoseconds: 50_000_000)
            return history
        }
        // 第二次预取必须加入同一任务，而不是再发一次请求。
        await VideoPreloadCenter.shared.prefetchCloudHistoryProgress(aid: aid, identity: identity,
            isCurrent: { api.cloudHistoryReadRequest()?.identity == identity }) {
            await counter.bump()
            return nil
        }
        let first = await VideoPreloadCenter.shared.cloudHistoryProgress(for: aid, identity: identity,
            isCurrent: { api.cloudHistoryReadRequest()?.identity == identity }) {
            await counter.bump()
            return nil
        }
        XCTAssertEqual(first?.progress, 120)
        // 命中短 TTL 缓存：即使注入失败闭包也不得再请求。
        let second = await VideoPreloadCenter.shared.cloudHistoryProgress(for: aid, identity: identity,
            isCurrent: { api.cloudHistoryReadRequest()?.identity == identity }) {
            await counter.bump()
            return nil
        }
        XCTAssertEqual(second?.progress, 120)
        let count = await counter.value
        XCTAssertEqual(count, 1)
    }
    func testSameVideoUsesEffectiveHistoryAccountAndGeneration() async throws {
        let api = try makeAPI()
        let center = VideoPreloadCenter()
        let aid = 503
        let historyA = try makeHistory(progress: 300, cid: 88)
        let historyB = try makeHistory(progress: 620, cid: 99)
        let identityA = try XCTUnwrap(api.cloudHistoryReadRequest()?.identity)
        _ = await center.cloudHistoryProgress(for: aid, identity: identityA,
            isCurrent: { api.cloudHistoryReadRequest()?.identity == identityA }, fetch: { historyA })

        try api.sessionStore.saveLoginCookies(loginCookies(mid: 222))
        let identityB = try XCTUnwrap(api.cloudHistoryReadRequest()?.identity)
        XCTAssertEqual(identityB.accountMID, 222)
        let foundB = await center.cloudHistoryProgress(for: aid, identity: identityB,
            isCurrent: { api.cloudHistoryReadRequest()?.identity == identityB }, fetch: { historyB })
        XCTAssertEqual(foundB?.progress, 620)
        XCTAssertEqual(foundB?.lastPlayCid, 99)

        try api.sessionStore.selectMainAccount(mid: identityA.accountMID)
        let againA = try XCTUnwrap(api.cloudHistoryReadRequest()?.identity)
        XCTAssertNotEqual(againA, identityA)
        let stale = await center.cloudHistoryProgress(for: aid, identity: againA,
            isCurrent: { api.cloudHistoryReadRequest()?.identity == againA }, fetch: { nil })
        XCTAssertNil(stale)
    }
    func testOldInflightCompletionCannotJoinOrClearOtherAccountsSameAID() async throws {
        let api = try makeAPI()
        let center = VideoPreloadCenter()
        let aid = 504
        let gateA = HistoryResponseGate()
        let gateB = HistoryResponseGate()
        let identityA = try XCTUnwrap(api.cloudHistoryReadRequest()?.identity)
        let taskA = await center.prefetchCloudHistoryProgress(aid: aid, identity: identityA,
            isCurrent: { api.cloudHistoryReadRequest()?.identity == identityA }, fetch: { await gateA.result() })
        let runningA = try XCTUnwrap(taskA)
        await gateA.waitUntilStarted()
        try api.sessionStore.saveLoginCookies(loginCookies(mid: 222))
        let identityB = try XCTUnwrap(api.cloudHistoryReadRequest()?.identity)
        let taskB = await center.prefetchCloudHistoryProgress(aid: aid, identity: identityB,
            isCurrent: { api.cloudHistoryReadRequest()?.identity == identityB }, fetch: { await gateB.result() })
        let runningB = try XCTUnwrap(taskB)
        await gateB.waitUntilStarted()

        await gateA.complete(try makeHistory(progress: 300, cid: 88))
        let old = await runningA.value
        XCTAssertNil(old)
        let unexpectedRequest = FetchCounter()
        let secondB = await center.prefetchCloudHistoryProgress(aid: aid, identity: identityB,
            isCurrent: { api.cloudHistoryReadRequest()?.identity == identityB }, fetch: {
                await unexpectedRequest.bump()
                return nil
            })
        let joinedB = try XCTUnwrap(secondB)
        await gateB.complete(try makeHistory(progress: 620, cid: 99))
        let resultB = await runningB.value
        let joined = await joinedB.value
        let count = await unexpectedRequest.value
        XCTAssertEqual(resultB?.progress, 620)
        XCTAssertEqual(joined?.lastPlayCid, 99)
        XCTAssertEqual(count, 0)
    }
    func testLogoutRejectsLateCallbackAndDoesNotWaitForHistory() async throws {
        let api = try makeAPI()
        let identity = try XCTUnwrap(api.cloudHistoryReadRequest()?.identity)
        let vm = try makeDetailVM(api: api, aid: 505, cid: 88)
        let old = try makeHistory(progress: 300, cid: 99)
        try api.sessionStore.logout()
        XCTAssertNil(api.cloudHistoryReadRequest())
        vm.beginCloudHistoryResumeFetchIfNeeded()
        XCTAssertNil(vm.cloudHistoryResumeFetch)
        vm.applyLateCloudHistory(old, identity: identity, currentCID: 88, bvid: vm.detail.bvid)
        let redirected = await vm.prepareHistoryResumeBeforeApplyingPlayURL(emptyPlayURLData(), cid: 88)
        XCTAssertFalse(redirected)
        XCTAssertNil(vm.pendingPlaybackHistoryResumeTime)
        XCTAssertEqual(vm.selectedCID, 88)
    }
    func testGuestRecommendationsAndNoHistoryWritesPreserveHistoryReadButIncognitoInvalidatesIt() throws {
        let api = try makeAPI()
        let identity = try XCTUnwrap(api.cloudHistoryReadRequest()?.identity)
        api.libraryStore.setGuestModeEnabled(true)
        XCTAssertEqual(api.cloudHistoryReadRequest()?.identity, identity)
        try api.sessionStore.setHistoryAccountPolicy(.disabled)
        let withoutWrites = try XCTUnwrap(api.cloudHistoryReadRequest()?.identity)
        XCTAssertEqual(withoutWrites.accountMID, identity.accountMID)
        api.libraryStore.setIncognitoModeEnabled(true)
        XCTAssertNil(api.cloudHistoryReadRequest())
        api.libraryStore.setIncognitoModeEnabled(false)
        XCTAssertNotEqual(api.cloudHistoryReadRequest()?.identity, withoutWrites)
    }
    func testMultipageCloudResumeAndManualPartStayIsolated() async throws {
        let api = try makeAPI()
        let aid = Int.random(in: 1_000_000...9_000_000)
        let oldIdentity = try XCTUnwrap(api.cloudHistoryReadRequest()?.identity)
        let resume = try makeHistory(progress: 300, cid: 99)
        let vm = try makeDetailVM(api: api, aid: aid, cid: 88, secondCID: 99)
        // Use a completed cached value so the test doesn't depend on the network or grace duration.
        _ = await VideoPreloadCenter.shared.cloudHistoryProgress(for: aid, identity: oldIdentity,
            isCurrent: { api.cloudHistoryReadRequest()?.identity == oldIdentity }, fetch: { resume })
        vm.beginCloudHistoryResumeFetchIfNeeded()
        let ready = await vm.cloudHistoryResumeFetch?.task.value
        XCTAssertEqual(ready?.lastPlayCid, 99)
        let redirected = await vm.prepareHistoryResumeBeforeApplyingPlayURL(emptyPlayURLData(), cid: 88)
        XCTAssertTrue(redirected)
        XCTAssertEqual(vm.selectedCID, 99)
        XCTAssertEqual(vm.pendingPlaybackHistoryResumeCID, 99)

        try api.sessionStore.saveLoginCookies(loginCookies(mid: 222))
        XCTAssertNil(vm.consumePendingPlaybackHistoryResumeTime(for: 99))

        let manual = try makeDetailVM(api: api, aid: aid, cid: 88, secondCID: 99)
        manual.manuallySelectedPageCID = 88
        let newIdentity = try XCTUnwrap(api.cloudHistoryReadRequest()?.identity)
        manual.applyLateCloudHistory(resume, identity: newIdentity, currentCID: 88, bvid: manual.detail.bvid)
        XCTAssertEqual(manual.selectedCID, 88)
        XCTAssertNil(manual.pendingPlaybackHistoryResumeTime)
    }
    func testEvictedP2KeepsItsPartForCachedFallbackAndLateP1History() async throws {
        let api = try makeAPI(blocksNetwork: true)
        let identity = try XCTUnwrap(api.cloudHistoryReadRequest()?.identity)
        let history = try makeHistory(progress: 300, cid: 88)

        for (index, source) in ["cache", "memoryPlayableCacheAfterNetworkFailure"].enumerated() {
            let aid = 910_000 + index
            let vm = try makeDetailVM(api: api, aid: aid, cid: 88, secondCID: 99)
            vm.selectedCID = 99
            vm.markRelatedVideoNavigation()
            vm.pendingNavigationResumeTime = 18
            vm.evictSuspendedPlayerForDeepNavigationStack()
            vm.isAwaitingRelatedVideoReturnPlayback = false
            let data = PlayURLData(code: 0, message: nil, durl: [], dash: nil, quality: 80, acceptQuality: [80],
                acceptDescription: nil, supportFormats: [], lastPlayTime: 300, lastPlayCID: 88)
            _ = await VideoPreloadCenter.shared.cloudHistoryProgress(for: aid, identity: identity,
                isCurrent: { api.cloudHistoryReadRequest()?.identity == identity }, fetch: { history })

            let applied = await vm.applyPlayURLDataResult(data, cid: 99, page: 2, source: source,
                allowsHistoryCIDRedirect: false)
            XCTAssertEqual(applied, .failed, source)
            XCTAssertEqual(vm.selectedCID, 99, source)
            XCTAssertNil(vm.pendingPlaybackHistoryResumeTime, source)
            XCTAssertNil(vm.pendingPlaybackHistoryResumeCID, source)
            XCTAssertEqual(vm.consumePendingNavigationReturnState().resumeTime, 18, source)

            // The delayed callback carries the return policy after the intent has been consumed.
            vm.applyLateCloudHistory(history, identity: identity, currentCID: 99, bvid: vm.detail.bvid,
                allowsCIDRedirect: false)
            XCTAssertEqual(vm.selectedCID, 99, source)
            XCTAssertNil(vm.pendingPlaybackHistoryResumeTime, source)
            XCTAssertNil(vm.pendingPlaybackHistoryResumeCID, source)
        }
    }

    func testCanUseHistoryProgressRejectsUnknownCIDAndAcceptsZeroCID() throws {
        let api = try makeAPI(blocksNetwork: true)
        let vm = try makeDetailVM(api: api, aid: 910_100, cid: 88, secondCID: 99)

        XCTAssertTrue(vm.canUseHistoryProgress(lastPlayCID: nil, currentCID: 88, allowsCIDRedirect: false))
        XCTAssertTrue(vm.canUseHistoryProgress(lastPlayCID: 0, currentCID: 88, allowsCIDRedirect: false))
        XCTAssertTrue(vm.canUseHistoryProgress(lastPlayCID: 88, currentCID: 88, allowsCIDRedirect: false))
        XCTAssertFalse(vm.canUseHistoryProgress(lastPlayCID: 99, currentCID: 88, allowsCIDRedirect: false))
        XCTAssertTrue(vm.canUseHistoryProgress(lastPlayCID: 99, currentCID: 88, allowsCIDRedirect: true))
        XCTAssertFalse(vm.canUseHistoryProgress(lastPlayCID: 777, currentCID: 88, allowsCIDRedirect: true))
        XCTAssertFalse(vm.canUseHistoryProgress(lastPlayCID: 777, currentCID: 88, allowsCIDRedirect: false))
    }

    func testExactNavigationResumeBlocksFastCloudHistoryOverride() async throws {
        let api = try makeAPI(blocksNetwork: true)
        let identity = try XCTUnwrap(api.cloudHistoryReadRequest()?.identity)
        let aid = 910_101
        let vm = try makeDetailVM(api: api, aid: aid, cid: 88, secondCID: 99)
        vm.selectedCID = 99
        vm.markRelatedVideoNavigation()
        vm.pendingNavigationResumeTime = 42
        vm.evictSuspendedPlayerForDeepNavigationStack()
        vm.isAwaitingRelatedVideoReturnPlayback = false
        let history = try makeHistory(progress: 300, cid: 99)
        _ = await VideoPreloadCenter.shared.cloudHistoryProgress(for: aid, identity: identity,
            isCurrent: { api.cloudHistoryReadRequest()?.identity == identity }, fetch: { history })

        let redirected = await vm.prepareHistoryResumeBeforeApplyingPlayURL(
            emptyPlayURLData(), cid: 99, allowsCIDRedirect: false)
        XCTAssertFalse(redirected)
        XCTAssertNil(vm.pendingPlaybackHistoryResumeTime)
        XCTAssertEqual(vm.pendingNavigationResumeTime, 42)
    }

    func testStaleEvictedIntentFromOldAccountKeepsPageButDropsOldResume() async throws {
        let api = try makeAPI(blocksNetwork: true)
        let aid = 910_102
        let vm = try makeDetailVM(api: api, aid: aid, cid: 88, secondCID: 99)
        vm.selectedCID = 99
        vm.markRelatedVideoNavigation()
        vm.pendingNavigationResumeTime = 18
        vm.evictSuspendedPlayerForDeepNavigationStack()
        vm.isAwaitingRelatedVideoReturnPlayback = false

        try api.sessionStore.saveLoginCookies(loginCookies(mid: 222))
        let newIdentity = try XCTUnwrap(api.cloudHistoryReadRequest()?.identity)
        let history = try makeHistory(progress: 300, cid: 88)
        _ = await VideoPreloadCenter.shared.cloudHistoryProgress(for: aid, identity: newIdentity,
            isCurrent: { api.cloudHistoryReadRequest()?.identity == newIdentity }, fetch: { history })

        let redirected = await vm.prepareHistoryResumeBeforeApplyingPlayURL(
            emptyPlayURLData(), cid: 99, allowsCIDRedirect: true)
        XCTAssertFalse(redirected)
        XCTAssertEqual(vm.selectedCID, 99)
        XCTAssertTrue(vm.hasEvictedNavigationPage)
        XCTAssertNil(vm.currentEvictedNavigationIntent)
        XCTAssertNil(vm.pendingPlaybackHistoryResumeCID)
        XCTAssertNil(vm.pendingPlaybackHistoryResumeTime)
    }

    func testStaleEvictedIntentAppliesNewAccountSlowCloudHistoryOnSamePart() async throws {
        let api = try makeAPI(blocksNetwork: true)
        let aid = Int.random(in: 1_000_000...9_000_000)
        let vm = try makeDetailVM(api: api, aid: aid, cid: 88, secondCID: 99)
        vm.selectedCID = 99
        vm.markRelatedVideoNavigation()
        vm.pendingNavigationResumeTime = 18
        vm.evictSuspendedPlayerForDeepNavigationStack()
        XCTAssertTrue(vm.hasEvictedNavigationPage)
        XCTAssertNotNil(vm.currentEvictedNavigationIntent)
        vm.isAwaitingRelatedVideoReturnPlayback = false

        try api.sessionStore.saveLoginCookies(loginCookies(mid: 222))
        let newIdentity = try XCTUnwrap(api.cloudHistoryReadRequest()?.identity)
        let historyOnSamePart = try makeHistory(progress: 420, cid: 99)
        let gate = HistoryResponseGate()
        _ = await VideoPreloadCenter.shared.prefetchCloudHistoryProgress(aid: aid, identity: newIdentity,
            isCurrent: { api.cloudHistoryReadRequest()?.identity == newIdentity }) {
            await gate.result()
        }
        await gate.waitUntilStarted()
        defer { Task { await gate.complete(historyOnSamePart) } }

        let redirected = await vm.prepareHistoryResumeBeforeApplyingPlayURL(
            emptyPlayURLData(), cid: 99, allowsCIDRedirect: true)
        XCTAssertFalse(redirected)
        XCTAssertEqual(vm.selectedCID, 99)
        XCTAssertTrue(vm.hasEvictedNavigationPage)
        XCTAssertNil(vm.currentEvictedNavigationIntent)
        XCTAssertNil(vm.pendingPlaybackHistoryResumeTime)
        XCTAssertNil(vm.pendingPlaybackHistoryResumeCID)

        await gate.complete(historyOnSamePart)
        let deadline = ContinuousClock.now + .seconds(2)
        while vm.pendingPlaybackHistoryResumeTime == nil || vm.pendingPlaybackHistoryResumeCID == nil,
            ContinuousClock.now < deadline
        {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(vm.pendingPlaybackHistoryResumeTime, 420)
        XCTAssertEqual(vm.pendingPlaybackHistoryResumeCID, 99)
    }

    func testSameAccountEvictedReturnWithoutExactResumeAppliesLateCloudHistoryAfterIntentConsumed() async throws {
        let api = try makeAPI(blocksNetwork: true)
        let aid = Int.random(in: 1_000_000...9_000_000)
        let identity = try XCTUnwrap(api.cloudHistoryReadRequest()?.identity)
        let vm = try makeDetailVM(api: api, aid: aid, cid: 88, secondCID: 99)
        vm.selectedCID = 99
        vm.markRelatedVideoNavigation()
        vm.pendingNavigationResumeTime = nil
        vm.evictSuspendedPlayerForDeepNavigationStack()
        XCTAssertTrue(vm.hasEvictedNavigationPage)
        XCTAssertNotNil(vm.currentEvictedNavigationIntent)
        vm.isAwaitingRelatedVideoReturnPlayback = false

        let historyOnSamePart = try makeHistory(progress: 420, cid: 99)
        let gate = HistoryResponseGate()
        _ = await VideoPreloadCenter.shared.prefetchCloudHistoryProgress(aid: aid, identity: identity,
            isCurrent: { api.cloudHistoryReadRequest()?.identity == identity }) {
            await gate.result()
        }
        await gate.waitUntilStarted()
        defer { Task { await gate.complete(historyOnSamePart) } }

        let redirected = await vm.prepareHistoryResumeBeforeApplyingPlayURL(
            emptyPlayURLData(), cid: 99, allowsCIDRedirect: false)
        XCTAssertFalse(redirected)
        XCTAssertNil(vm.pendingPlaybackHistoryResumeTime)
        XCTAssertNil(vm.pendingPlaybackHistoryResumeCID)

        // Simulate playback startup consuming the evicted intent before slow cloud history returns.
        let consumed = vm.consumePendingNavigationReturnState()
        XCTAssertNil(consumed.resumeTime)
        XCTAssertNil(vm.currentEvictedNavigationIntent)

        await gate.complete(historyOnSamePart)
        let deadline = ContinuousClock.now + .seconds(2)
        while vm.pendingPlaybackHistoryResumeTime == nil || vm.pendingPlaybackHistoryResumeCID == nil,
            ContinuousClock.now < deadline
        {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(vm.pendingPlaybackHistoryResumeTime, 420)
        XCTAssertEqual(vm.pendingPlaybackHistoryResumeCID, 99)
    }

    func testApplyPlayURLDataReturnsRedirectedResultOnHistoryCIDRedirect() async throws {
        let api = try makeAPI(blocksNetwork: true)
        let identity = try XCTUnwrap(api.cloudHistoryReadRequest()?.identity)
        let aid = 910_103
        let vm = try makeDetailVM(api: api, aid: aid, cid: 88, secondCID: 99)
        let history = try makeHistory(progress: 300, cid: 99)
        _ = await VideoPreloadCenter.shared.cloudHistoryProgress(for: aid, identity: identity,
            isCurrent: { api.cloudHistoryReadRequest()?.identity == identity }, fetch: { history })
        let data = PlayURLData(code: 0, message: nil, durl: [], dash: nil, quality: 80, acceptQuality: [80],
            acceptDescription: nil, supportFormats: [], lastPlayTime: 300, lastPlayCID: 99)

        let result = await vm.applyPlayURLDataResult(data, cid: 88, page: 1, source: "cache",
            allowsHistoryCIDRedirect: true)
        XCTAssertEqual(result, .redirected)
        XCTAssertEqual(vm.selectedCID, 99)
        XCTAssertNil(vm.currentPlayURLData)
    }

    func testOldAccountPlayURLCannotCommitOrEnterNewAccountCache() async throws {
        let api = try makeAPI(blocksNetwork: true)
        let vm = try makeDetailVM(api: api, aid: 506, cid: 88, secondCID: 99)
        vm.selectedCID = 99
        let bvid = vm.detail.bvid
        let oldScope = vm.currentPlaybackSourceContextScope()
        let center = VideoPreloadCenter()
        let oldToken = await center.currentScopeToken(accountScope: oldScope.accountScope)
        let data = PlayURLData(code: 0, message: nil,
            durl: [.init(url: "https://upos-sz-mirrorcos.bilivideo.com/old-account.mp4", backupURL: nil)],
            dash: nil, quality: 80, acceptQuality: [80], acceptDescription: nil, supportFormats: [],
            lastPlayTime: nil, lastPlayCID: nil)
        XCTAssertTrue(data.hasPlayableStreamPayload)

        try api.sessionStore.saveLoginCookies(loginCookies(mid: 222))
        let newScope = vm.currentPlaybackSourceContextScope()
        XCTAssertNotEqual(newScope.accountScope, oldScope.accountScope)
        let newToken = await center.currentScopeToken(accountScope: newScope.accountScope)
        let applied = await vm.applyPlayURLDataResult(data, cid: 99, page: 2, source: "network",
            skipsHistoryResumeCheck: true, capturedContextScope: oldScope)
        XCTAssertEqual(applied, .discarded)
        XCTAssertNil(vm.currentPlayURLData)
        XCTAssertNil(vm.selectedPlayVariant)
        XCTAssertNil(vm.stablePlayerViewModel)
        XCTAssertEqual(vm.selectedCID, 99)

        await center.store(data, bvid: bvid, cid: 99, page: 2, warmsMedia: false, scopeToken: oldToken)
        let leaked = await center.cachedPlayURL(for: bvid, cid: 99, page: 2, scopeToken: newToken)
        XCTAssertNil(leaked)
        // Retry fixture: hold A's response, switch to B on P2, then release A. Expect one B/P2
        // refetch. Switching again while B is held exhausts that retry and discards B's response.
    }

    private func loginCookies(mid: Int) -> [String: String] {
        ["DedeUserID": String(mid), "SESSDATA": "history-test-session-\(mid)",
            "bili_jct": "history-test-csrf-\(mid)", "buvid3": "history-test-buvid"]
    }
    private func makeAPI(blocksNetwork: Bool = false) throws -> BiliAPIClient {
        let name = "cc.bili.tests.cloud-history.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let library = LibraryStore(userDefaults: defaults)
        let session = SessionStore(keychain: .inMemory(service: name))
        try session.saveLoginCookies(loginCookies(mid: 111))
        let configuration = URLSessionConfiguration.ephemeral
        if blocksNetwork { configuration.protocolClasses = [CloudHistoryNoNetworkURLProtocol.self] }
        return BiliAPIClient(session: URLSession(configuration: configuration), sessionStore: session, libraryStore: library,
            homeRecommendDiagnosticsStore: .shared)
    }
    private func makeDetailVM(api: BiliAPIClient, aid: Int, cid: Int, secondCID: Int? = nil) throws -> VideoDetailViewModel {
        let pages = secondCID.map {
            #","pages":[{"cid":\#(cid),"page":1,"part":"One","duration":700},{"cid":\#($0),"page":2,"part":"Two","duration":700}]"#
        } ?? ""
        let json = """
            {"bvid":"BV1Gate\(aid)","title":"Cloud history gate probe","cid":\(cid),"aid":\(aid)\(pages)}
            """
        let video = try JSONDecoder.bili.decode(VideoItem.self, from: Data(json.utf8))
        return VideoDetailViewModel(seedVideo: video, api: api, libraryStore: api.libraryStore,
            sessionStore: api.sessionStore, sponsorBlockService: .shared)
    }
    private func makeHistory(progress: Double, cid: Int) throws -> VideoHistoryProgress {
        let json = #"{"progress":\#(progress),"last_play_cid":\#(cid)}"#
        return try JSONDecoder().decode(VideoHistoryProgress.self, from: Data(json.utf8))
    }
    private func emptyPlayURLData() -> PlayURLData {
        PlayURLData(
            code: 0, message: nil, durl: [], dash: nil, quality: 80, acceptQuality: [80, 32], acceptDescription: nil,
            supportFormats: [], lastPlayTime: nil, lastPlayCID: nil)
    }
}

private actor FetchCounter {
    private(set) var value = 0
    func bump() { value += 1 }
}

private actor HistoryResponseGate {
    private var response: CheckedContinuation<VideoHistoryProgress?, Never>?
    private var started: CheckedContinuation<Void, Never>?
    func result() async -> VideoHistoryProgress? {
        await withCheckedContinuation {
            response = $0
            started?.resume()
            started = nil
        }
    }
    func waitUntilStarted() async {
        if response != nil { return }
        await withCheckedContinuation { started = $0 }
    }
    func complete(_ value: VideoHistoryProgress) {
        response?.resume(returning: value)
        response = nil
    }
}

private final class CloudHistoryNoNetworkURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}
