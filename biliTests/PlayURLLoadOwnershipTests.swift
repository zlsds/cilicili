import Foundation
import XCTest

@testable import bili

// No real API or sleep-based ordering: a request enters the gate, the test
// changes ownership, and only then can the old response complete.
private actor PlayURLFetchGate<Value: Sendable> {
    private var waiters: [CheckedContinuation<Value, Never>] = []
    private var releasedValue: Value?
    private(set) var requestCount = 0

    func fetch(started: XCTestExpectation) async -> Value {
        requestCount += 1
        return await withCheckedContinuation { waiter in
            if let releasedValue {
                waiter.resume(returning: releasedValue)
            } else {
                waiters.append(waiter)
            }
            started.fulfill()
        }
    }

    func release(_ value: Value) {
        releasedValue = value
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume(returning: value)
        }
    }
}

@MainActor final class PlayURLLoadOwnershipTests: XCTestCase {
    private func context(
        account: String = "fixture-A", epoch: UInt64 = 7, start: TimeInterval = 1,
        quality: Int = 80, cdn: String = "automatic", codec: String = "auto",
        protocolKey: String = "auto", backupAudio: Bool = false
    ) -> VideoDetailCacheApplyContext {
        .init(playbackScope: .init(accountScope: account, networkGeneration: epoch),
            preferredQuality: quality, targetQuality: quality, manuallySelected: false,
            manuallySelectedQuality: nil, effectiveCDNKey: cdn, codecKey: codec,
            networkProtocolKey: protocolKey, prefersBackupAudioURL: backupAudio,
            loadStartedAt: start)
    }

    // The actual iOS memo uses the complete StartupPlayURLCacheReceipt; the
    // broker stamp below exercises its exact key/owner/expiry hash boundary.
    private func cachedQualityFixture(video: String = #"[{"id":80,"baseUrl":"https://upos-sz-estgoss.bilivideo.com/v.m4s","codecs":"avc1.640028"}]"#,
        durl: String = "[]") throws -> PlayURLData {
        let json = """
        {"quality":80,"accept_quality":[80,112],"durl":\(durl),"dash":{"video":\(video),
        "audio":[{"id":30280,"baseUrl":"https://upos-sz-estgoss.bilivideo.com/a.m4s","codecs":"mp4a.40.2"}]}}
        """
        return try JSONDecoder().decode(PlayURLData.self, from: Data(json.utf8))
    }

    func testExactStructuralQualityMissMemoDoesNotCrossOwnerExpiryQualityOrApply() throws {
        let data = try cachedQualityFixture()
        let owner = UUID(), expiry = Date(timeIntervalSince1970: 100)
        let receipt = SharedPlaybackCacheReceipt(key: "bv-cid-account", ownerID: owner, expiresAt: expiry)
        var memo = StartupCacheQualityMissMemo<SharedPlaybackCacheReceipt<String>>()
        memo.record(receipt, target: 112, data: data, reusable: true, allowsDeferredFallback: true, retainedQuality: 80)
        XCTAssertTrue(memo.contains(receipt, target: 112, reusable: true))
        XCTAssertFalse(memo.contains(receipt, target: 116, reusable: true))
        XCTAssertFalse(memo.contains(receipt, target: nil, reusable: true))
        XCTAssertFalse(memo.contains(receipt, target: 112, reusable: false))
        XCTAssertFalse(memo.contains(.init(key: "other-cid-account", ownerID: owner, expiresAt: expiry), target: 112, reusable: true))
        XCTAssertFalse(memo.contains(.init(key: receipt.key, ownerID: UUID(), expiresAt: expiry), target: 112, reusable: true))
        XCTAssertFalse(memo.contains(.init(key: receipt.key, ownerID: owner, expiresAt: expiry.addingTimeInterval(1)), target: 112, reusable: true))
        memo.clearBeforeSuspension()
        XCTAssertFalse(memo.contains(receipt, target: 112, reusable: true))
    }

    func testCacheMissMemoDoesNotSkipRouteDependentTargetOrDURLOrProof() throws {
        var memo = StartupCacheQualityMissMemo<String>()
        let target = try cachedQualityFixture(video: #"[{"id":112,"baseUrl":"https://upos-sz-estgoss.bilivideo.com/target.m4s","codecs":"avc1.640028"}]"#)
        let progressive = try cachedQualityFixture(durl: #"[{"url":"https://upos-sz-estgoss.bilivideo.com/v.mp4"}]"#)
        let unknown = try cachedQualityFixture(video: #"[{"baseUrl":"https://upos-sz-estgoss.bilivideo.com/unclassified.m4s"}]"#)
        var proven = try cachedQualityFixture()
        proven.verifiedStartupFallback = .init(bvid: "BVfixture", cid: 42, page: nil, requestedQuality: 112,
            selectedQuality: 80, networkGeneration: 1, cachePlatform: "fixture", requiresHardwareDecode: true,
            prefersBackupAudioURL: false, verifiedVideoStream: try XCTUnwrap(proven.dash?.video?.first),
            verifiedAudioStream: try XCTUnwrap(proven.dash?.audio?.first), isCIDBound: true, excludeBiliMCDN: true)
        for (index, data) in [target, progressive, unknown, proven].enumerated() {
            let receipt = "receipt-\(index)"
            memo.record(receipt, target: 112, data: data, reusable: true, allowsDeferredFallback: false, retainedQuality: nil)
            XCTAssertFalse(memo.contains(receipt, target: 112, reusable: true))
        }
    }

    func testCacheMissMemoRequiresFallbackUpperBoundOrDisabledFallback() throws {
        let data = try cachedQualityFixture(video: #"[{"id":80,"baseUrl":"https://upos-sz-estgoss.bilivideo.com/lo.m4s"},{"id":116,"baseUrl":"https://upos-sz-estgoss.bilivideo.com/hi.m4s"}]"#)
        var memo = StartupCacheQualityMissMemo<String>()
        memo.record("unretained", target: 112, data: data, reusable: true, allowsDeferredFallback: true, retainedQuality: nil)
        XCTAssertFalse(memo.contains("unretained", target: 112, reusable: true))
        memo.record("roomToImprove", target: 112, data: data, reusable: true, allowsDeferredFallback: true, retainedQuality: 80)
        XCTAssertFalse(memo.contains("roomToImprove", target: 112, reusable: true))
        memo.record("fullBound", target: 112, data: data, reusable: true, allowsDeferredFallback: true, retainedQuality: 116)
        XCTAssertTrue(memo.contains("fullBound", target: 112, reusable: true))
        memo.record("blockedFallback", target: 112, data: data, reusable: true, allowsDeferredFallback: false, retainedQuality: nil)
        XCTAssertTrue(memo.contains("blockedFallback", target: 112, reusable: true))
        memo.record("expired", target: 112, data: data, reusable: false, allowsDeferredFallback: false, retainedQuality: nil)
        XCTAssertFalse(memo.contains("expired", target: 112, reusable: true))
    }

    func testVisiblePreloadRollingBudgetRetriesWithoutUnboundedAdmission() {
        var budget = StableVisiblePreloadBudget()
        XCTAssertTrue(budget.record("a", now: 0))
        budget.recordCompletion(for:"a",completed:false,now:0.5)
        XCTAssertFalse(budget.canRecord("a",now:2))
        XCTAssertTrue(budget.record("a",now:2.5))
        XCTAssertFalse(budget.canRecord("a",now:33))
        for key in ["b","c","d"] { XCTAssertTrue(budget.record(key,now:3)) }
        XCTAssertFalse(budget.canRecord("e",now:4))
        budget.invalidate(resetsBudget:false)
        XCTAssertFalse(budget.canRecord("e",now:4))
        XCTAssertTrue(budget.record("e",now:30))
        XCTAssertTrue(budget.canRecord("a",now:90))
    }

    func testVisiblePreloadDeclineAdvancesAndReadyRechecksAfterExpiryWindow() {
        var budget = StableVisiblePreloadBudget()
        budget.recordAdmission(.declined,for:"a",now:0)
        let ranked = StableVisiblePreloadWindow.topTwo(["a","b","c"])
        XCTAssertEqual(ranked.first(where:{budget.canRecord($0,now:0.5)}),"b")
        budget.recordAdmission(.joined,for:"b",now:0.5)
        budget.recordCompletion(for:"b",completed:true,now:5)
        XCTAssertFalse(budget.canRecord("b",now:9.99))
        XCTAssertTrue(budget.canRecord("b",now:10))
        XCTAssertEqual(ranked,["a","b"])
    }

    func testVisibleCancellationRefreshesCooldownAndLateAdmissionStillCounts() {
        var budget = StableVisiblePreloadBudget()
        XCTAssertTrue(budget.record("a",now:0))
        // Cancellation after the original cooldown must start a new cooldown,
        // but not refund the already admitted request.
        budget.recordCompletion(for:"a",completed:false,now:4)
        XCTAssertFalse(budget.canRecord("a",now:5.99))
        XCTAssertTrue(budget.canRecord("a",now:6))
        // A network admission that crossed cancellation is actual work even
        // though the UI ticket no longer receives a completion.
        budget.recordAdmission(.admitted,for:"a",now:6)
        XCTAssertFalse(budget.canRecord("a",now:30))
        XCTAssertTrue(budget.canRecord("a",now:90))
        budget.recordAdmission(.ready,for:"b",now:100)
        budget.recordAdmission(.admitted,for:"b",now:101)
        XCTAssertFalse(budget.canRecord("b",now:104.99)) // preserve newer ready cooldown
    }

    func testRetiredVisiblePreloadTicketCannotFinishReplacement() throws {
        var selection = StableVisiblePreloadSelection<String>()
        let old = try XCTUnwrap(selection.select("a"))
        XCTAssertTrue(selection.markAwaitingCompletion(old))
        selection.clear()
        let next = try XCTUnwrap(selection.select("a"))
        XCTAssertNotEqual(old,next)
        XCTAssertFalse(selection.finish(old))
        XCTAssertTrue(selection.owns(next))
        XCTAssertTrue(selection.markAwaitingCompletion(next))
        XCTAssertTrue(selection.finish(next))
    }

    func testScopeChangeDuringFetchAllowsOneOwnedRetryAndNoThirdRequest() async throws {
        var coordinator = PlayURLLoadCoordinator()
        let aID = try XCTUnwrap(coordinator.begin())
        XCTAssertTrue(coordinator.owns(aID))
        XCTAssertFalse(coordinator.owns(0))
        let gateA = PlayURLFetchGate<String>()
        let gateB = PlayURLFetchGate<String>()
        let startedA = expectation(description: "A request admitted")
        let taskA = Task { await gateA.fetch(started: startedA) }
        await fulfillment(of: [startedA], timeout: 2)

        // Switch to B while A has not responded. A may request one owned
        // continuation, but its old account payload cannot be attached.
        let liveAccount = "fixture-B"
        await gateA.release("fixture-A")
        let aResponse = await taskA.value
        XCTAssertNotEqual(aResponse, liveAccount)
        XCTAssertTrue(coordinator.consumeRestart(.scopeChange, for: aID))
        let bID = try XCTUnwrap(coordinator.begin(continuing: aID))
        XCTAssertNotEqual(aID, bID)
        XCTAssertFalse(coordinator.owns(aID))
        XCTAssertNil(coordinator.begin(continuing: aID))
        XCTAssertFalse(coordinator.consumeRestart(.pageHydration, for: aID))
        XCTAssertTrue(coordinator.owns(bID))

        let startedB = expectation(description: "single B retry admitted")
        let taskB = Task { await gateB.fetch(started: startedB) }
        await fulfillment(of: [startedB], timeout: 2)
        // A late third account switch can only discard B; it cannot loop.
        let finalAccount = "fixture-C"
        await gateB.release("fixture-B")
        let bResponse = await taskB.value
        XCTAssertNotEqual(bResponse, finalAccount)
        XCTAssertFalse(coordinator.consumeRestart(.scopeChange, for: bID))
        let countA = await gateA.requestCount
        let countB = await gateB.requestCount
        XCTAssertEqual(countA + countB, 2)
        // A genuinely new user action gets a new budget.
        let cID = try XCTUnwrap(coordinator.begin())
        XCTAssertFalse(coordinator.owns(bID))
        XCTAssertTrue(coordinator.consumeRestart(.scopeChange, for: cID))
    }

    func testHydrationAndScopeBudgetsSurviveOnlyOwnedContinuations() throws {
        var coordinator = PlayURLLoadCoordinator()
        let first = try XCTUnwrap(coordinator.begin())
        XCTAssertTrue(coordinator.consumeRestart(.pageHydration, for: first))
        XCTAssertFalse(coordinator.consumeRestart(.pageHydration, for: first))
        let hydrated = try XCTUnwrap(coordinator.begin(continuing: first))
        XCTAssertFalse(coordinator.consumeRestart(.pageHydration, for: hydrated))
        XCTAssertTrue(coordinator.consumeRestart(.scopeChange, for: hydrated))
        let changed = try XCTUnwrap(coordinator.begin(continuing: hydrated))
        XCTAssertFalse(coordinator.consumeRestart(.scopeChange, for: changed))
        XCTAssertFalse(coordinator.consumeRestart(.pageHydration, for: changed))
        XCTAssertNil(coordinator.begin(continuing: first))
        XCTAssertFalse(coordinator.owns(first))
        XCTAssertTrue(coordinator.owns(changed))
        let fresh = try XCTUnwrap(coordinator.begin())
        XCTAssertTrue(coordinator.consumeRestart(.pageHydration, for: fresh))
        XCTAssertTrue(coordinator.consumeRestart(.scopeChange, for: fresh))
    }

    func testEntryIntentSeparatesDemandPriorityFromLogicalPagePolicy() {
        let priorities: [(PlaybackEntryIntent, Bool, Bool, TaskPriority, Bool)] = [
            (.visibleCandidate, true, false, .utility, false),
            (.pressedCandidate, true, true, .utility, false),
            (.confirmedDemand, false, false, .userInitiated, true)
        ]
        for (intent, speculative, pressed, priority, warmsMedia) in priorities {
            XCTAssertEqual(intent.isSpeculative, speculative)
            XCTAssertEqual(intent.isPressed, pressed)
            XCTAssertEqual(intent.priority, priority)
            XCTAssertEqual(intent.warmsMedia, warmsMedia)
        }

        let policies: [(PlaybackLoadEntryIntent, Bool, Bool, Bool)] = [
            (.newOpen, true, true, true),
            (.manualPage, false, true, true),
            (.evictedReturn, false, true, false),
            (.historyContinuation, false, true, false),
            (.recovery, false, false, true)
        ]
        for (intent, redirects, allowsCache, resetsTiming) in policies {
            XCTAssertEqual(intent.allowsHistoryCIDRedirect, redirects)
            XCTAssertEqual(intent.allowsStartupCache, allowsCache)
            XCTAssertEqual(intent.allowsNetworkFailureCacheFallback, allowsCache)
            XCTAssertEqual(intent.resetsStartupTiming, resetsTiming)
            let owner = PlayURLLoadOwner(bvid: "BVFixture", cid: 99, page: 2,
                context: context(), generation: 1, loadID: 2, entryIntent: intent)
            let child = owner.replacingGeneration(2)
            XCTAssertEqual(child.entryIntent, intent, "A retry of this owner must preserve its logical entry")
            XCTAssertEqual(child.loadID, owner.loadID)
        }
    }

    func testOwnerRequiresExactIdentityConfigurationAndGeneration() {
        let a = context()
        let owner = PlayURLLoadOwner(bvid: "BVFixture", cid: 99, page: 2, context: a, generation: 11)
        func matches(_ candidate: VideoDetailCacheApplyContext? = nil, generation: Int = 11,
                     bvid: String = "BVFixture", cid: Int? = 99, page: Int? = 2) -> Bool {
            owner.matches(bvid: bvid, cid: cid, page: page, context: candidate ?? a, generation: generation)
        }
        XCTAssertTrue(matches())
        XCTAssertFalse(matches(bvid: "BVOther"))
        XCTAssertFalse(matches(cid: 88))
        XCTAssertFalse(matches(cid: nil))
        XCTAssertFalse(matches(page: 1))
        XCTAssertFalse(matches(page: nil))
        XCTAssertFalse(matches(context(account: "fixture-B")))
        XCTAssertFalse(matches(context(epoch: 8)))
        XCTAssertFalse(matches(context(start: 2))) // same BVID/CID, newly initiated load
        XCTAssertFalse(matches(context(quality: 116)))
        XCTAssertFalse(matches(context(cdn: "other")))
        XCTAssertFalse(matches(context(codec: "hevc")))
        XCTAssertFalse(matches(context(protocolKey: "h3")))
        XCTAssertFalse(matches(context(backupAudio: true)))
        XCTAssertFalse(matches(generation: 12))
        let ownChild = owner.replacingGeneration(12)
        XCTAssertTrue(ownChild.matches(bvid: "BVFixture", cid: 99, page: 2, context: a, generation: 12))
        XCTAssertFalse(ownChild.matches(bvid: "BVFixture", cid: 99, page: 2, context: context(start: 2), generation: 12))
        let unknownPage = PlayURLLoadOwner(bvid: "BVFixture", cid: 99, page: nil, context: a, generation: 11)
        XCTAssertTrue(unknownPage.matches(bvid: "BVFixture", cid: 99, page: nil, context: a, generation: 11))
        XCTAssertFalse(unknownPage.matches(bvid: "BVFixture", cid: 99, page: 2, context: a, generation: 11))
    }

    func testSameBVIDCIDLateResponseCannotBecomeCurrentRecoveryOwner() async {
        let gate = PlayURLFetchGate<PlayURLLoadOwner>()
        let started = expectation(description: "old recovery is awaiting a response")
        let a = context()
        let old = PlayURLLoadOwner(bvid: "BVFixture", cid: 99, page: 2, context: a, generation: 10)
        let request = Task { await gate.fetch(started: started) }
        await fulfillment(of: [started], timeout: 2)

        // Same media identity, but a new user load and its own child generation.
        let new = PlayURLLoadOwner(bvid: "BVFixture", cid: 99, page: 2,
            context: context(start: 2), generation: 11)
        await gate.release(old)
        let completed = await request.value
        XCTAssertFalse(completed.matches(bvid: new.bvid, cid: new.cid, page: new.page,
            context: new.context, generation: new.generation))
        // Merely changing the old response's child generation must not certify a new load.
        XCTAssertFalse(completed.replacingGeneration(11).matches(bvid: new.bvid, cid: new.cid,
            page: new.page, context: new.context, generation: new.generation))
    }

    func testLateActorCompletionCannotRebindCurrentAccountOrOverwriteB() async throws {
        let center = VideoPreloadCenter(networkEpochProvider: { 7 })
        let bvid = "BVFixture123"
        let a = await center.currentScopeToken(accountScope: "fixture-A")
        let gate = PlayURLFetchGate<ScopedPlayURLPayload>()
        let started = expectation(description: "account A fetch is suspended")
        let oldResponse = media("account-a")
        let newResponse = media("account-b")
        let request = Task {
            let result = await gate.fetch(started: started)
            await center.store(result.data, bvid: bvid, cid: 99, page: 2, warmsMedia: false, scopeToken: result.scopeToken)
        }
        await fulfillment(of: [started], timeout: 2)
        let b = await center.bindAuthoritativeAccountScope("fixture-B")
        XCTAssertNotEqual(a, b)
        await center.store(newResponse, bvid: bvid, cid: 99, page: 2, warmsMedia: false, scopeToken: b)
        let originalContext = context(account: a.accountScope, epoch: a.networkEpoch,
            cdn: a.cdnKey, codec: a.codecKey, protocolKey: a.networkProtocolKey,
            backupAudio: a.prefersBackupAudioURL)
        let originalOwner = PlayURLLoadOwner(bvid: bvid, cid: 99, page: 2, context: originalContext,
            generation: 1, loadID: 1)
        let oldPayload = ScopedPlayURLPayload(data: oldResponse, owner: originalOwner, scopeToken: a)
        XCTAssertTrue(oldPayload.owner.context.matches(oldPayload.scopeToken))
        XCTAssertFalse(oldPayload.owner.context.matches(b))
        await gate.release(oldPayload)
        await request.value

        let live = await center.currentScopeToken()
        let cached = await center.cachedPlayURL(for: bvid, cid: 99, page: 2, scopeToken: b)
        let stale = await center.cachedPlayURL(for: bvid, cid: 99, page: 2, scopeToken: a)
        XCTAssertEqual(live, b, "Stale completion must compare, never bind the actor back to A")
        XCTAssertEqual(try XCTUnwrap(cached).durl?.first?.url, newResponse.durl?.first?.url)
        XCTAssertNil(stale)
    }

    func testLateCacheAndNetworkApplyDiscardWithoutMutatingSamePageNewLoad() async throws {
        let (vm, _, namespace) = try makeVM()
        defer { UserDefaults(suiteName: namespace)?.removePersistentDomain(forName: namespace) }
        vm.selectedCID = 99
        vm.playURLLoadStartTime = 1
        vm.startupPlayURLGeneration = 11
        let oldID = try XCTUnwrap(vm.playURLLoadCoordinator.begin())
        let old = captureOwner(vm, loadID: oldID)
        let gate = PlayURLFetchGate<PlayURLData>()
        let started = expectation(description: "old response is suspended before apply")
        let request = Task { await gate.fetch(started: started) }
        await fulfillment(of: [started], timeout: 2)
        vm.playURLLoadStartTime = 2
        vm.startupPlayURLGeneration = 12
        let newerID = try XCTUnwrap(vm.playURLLoadCoordinator.begin())
        XCTAssertNotEqual(oldID, newerID)
        vm.playURLState = .loading
        // Deliberately unplayable data avoids creating a player even if the
        // guard regresses; any attempted apply would still mutate load state.
        await gate.release(PlayURLData(code: 0, message: nil, durl: [], dash: nil,
            quality: 80, acceptQuality: [80], acceptDescription: nil, supportFormats: [],
            lastPlayTime: 300, lastPlayCID: 88))
        let stale = await request.value
        for source in ["cache", "startupRecovery", "networkRecovery"] {
            let result = await vm.applyPlayURLDataResult(stale, cid: 99, page: 2, source: source,
                skipsHistoryResumeCheck: true, loadOwner: old)
            XCTAssertEqual(result, .discarded, source)
            XCTAssertTrue(vm.playURLState.isLoading, source)
            XCTAssertEqual(vm.startupPlayURLGeneration, 12)
            XCTAssertTrue(vm.playURLLoadCoordinator.owns(newerID))
            XCTAssertEqual(vm.playURLLoadStartTime, 2)
            XCTAssertEqual(vm.selectedCID, 99)
            XCTAssertNil(vm.currentPlayURLData)
            XCTAssertNil(vm.selectedPlayVariant)
            XCTAssertNil(vm.stablePlayerViewModel)
        }
    }

    private func captureOwner(_ vm: VideoDetailViewModel, loadID: UInt64) -> PlayURLLoadOwner {
        let context = VideoDetailCacheApplyContext(playbackScope: vm.currentPlaybackSourceContextScope(),
            preferredQuality: vm.adaptiveStartupPreferredQuality, targetQuality: vm.targetPlaybackPreferredQuality,
            manuallySelected: vm.didSelectPlayVariantManually,
            manuallySelectedQuality: vm.manuallySelectedPlayVariantQuality,
            effectiveCDNKey: vm.libraryStore.effectivePlaybackCDNPreference.cacheKey,
            codecKey: vm.libraryStore.videoCodecPreference.rawValue,
            networkProtocolKey: PlaybackCDNRouteHealthScope.current().protocolFamily,
            prefersBackupAudioURL: vm.libraryStore.prefersBackupAudioURL, loadStartedAt: vm.playURLLoadStartTime)
        return .init(bvid: vm.detail.bvid, cid: vm.selectedCID!, page: vm.selectedPageNumber,
            context: context, generation: vm.startupPlayURLGeneration, loadID: loadID)
    }

    func testEvictedPageIdentityIsStructuralButResumeIsAccountScoped() throws {
        let (vm, session, namespace) = try makeVM()
        defer { UserDefaults(suiteName: namespace)?.removePersistentDomain(forName: namespace) }
        vm.selectedCID = 99
        vm.markRelatedVideoNavigation()
        vm.pendingNavigationResumeTime = 18
        vm.evictSuspendedPlayerForDeepNavigationStack()
        XCTAssertTrue(vm.hasEvictedNavigationPage)
        XCTAssertNotNil(vm.currentEvictedNavigationIntent)

        try session.saveLoginCookies(cookies(mid: 222))
        XCTAssertTrue(vm.hasEvictedNavigationPage, "Account mismatch cannot re-enable history redirect from structural P2")
        XCTAssertNil(vm.currentEvictedNavigationIntent, "A's resume/rendition must not carry to B")
        let state = vm.consumePendingNavigationReturnState()
        XCTAssertNil(state.resumeTime)
        XCTAssertNil(state.playbackRate)

        vm.markRelatedVideoNavigation()
        vm.evictSuspendedPlayerForDeepNavigationStack()
        vm.selectedCID = 88
        XCTAssertFalse(vm.hasEvictedNavigationPage, "Another CID is not the evicted P2")
    }

    func testLatePlayableApplyWithHistoryCheckEnabledDiscardsWithoutMutatingNewLoad() async throws {
        let (vm, _, namespace) = try makeVM()
        defer { UserDefaults(suiteName: namespace)?.removePersistentDomain(forName: namespace) }
        vm.selectedCID = 99
        vm.playURLLoadStartTime = 1
        vm.startupPlayURLGeneration = 11
        let oldID = try XCTUnwrap(vm.playURLLoadCoordinator.begin())
        let old = captureOwner(vm, loadID: oldID)
        vm.playURLLoadStartTime = 2
        vm.startupPlayURLGeneration = 12
        let newerID = try XCTUnwrap(vm.playURLLoadCoordinator.begin())
        vm.playURLState = .loading

        let playableURL = try XCTUnwrap(media("stale-playable").durl?.first?.url)
        let playableWithRedirect = PlayURLData(code: 0, message: nil,
            durl: [.init(url: playableURL, backupURL: nil)],
            dash: nil, quality: 80, acceptQuality: [80], acceptDescription: nil, supportFormats: [],
            lastPlayTime: 300, lastPlayCID: 88)
        XCTAssertTrue(playableWithRedirect.hasPlayableStreamPayload)

        let result = await vm.applyPlayURLDataResult(playableWithRedirect, cid: 99, page: 2,
            source: "cache", skipsHistoryResumeCheck: false, allowsHistoryCIDRedirect: true, loadOwner: old)
        XCTAssertEqual(result, .discarded)
        XCTAssertTrue(vm.playURLState.isLoading)
        XCTAssertEqual(vm.selectedCID, 99, "Stale owner must be rejected before history redirect can mutate CID")
        XCTAssertEqual(vm.playURLLoadStartTime, 2)
        XCTAssertEqual(vm.startupPlayURLGeneration, 12)
        XCTAssertTrue(vm.playURLLoadCoordinator.owns(newerID))
        XCTAssertNil(vm.pendingPlaybackHistoryResumeTime)
        XCTAssertNil(vm.pendingPlaybackHistoryResumeCID)
        XCTAssertNil(vm.currentPlayURLData)
        XCTAssertNil(vm.selectedPlayVariant)
        XCTAssertNil(vm.stablePlayerViewModel)
    }

    func testResumeLoadedDetailOnDifferentCIDDoesNotResetStateFromOldEviction() async throws {
        let (vm, _, namespace) = try makeVM()
        defer { UserDefaults(suiteName: namespace)?.removePersistentDomain(forName: namespace) }
        vm.state = .loaded
        vm.selectedCID = 99
        vm.markRelatedVideoNavigation()
        vm.pendingNavigationResumeTime = 18
        vm.evictSuspendedPlayerForDeepNavigationStack()
        XCTAssertTrue(vm.hasEvictedNavigationPage)
        XCTAssertNotNil(vm.currentEvictedNavigationIntent)
        vm.isAwaitingRelatedVideoReturnPlayback = false
        vm.selectedCID = 88
        XCTAssertFalse(vm.hasEvictedNavigationPage)
        XCTAssertNil(vm.currentEvictedNavigationIntent)

        let activeID = try XCTUnwrap(vm.playURLLoadCoordinator.begin())
        vm.playURLState = .loading
        await vm.load()
        XCTAssertEqual(vm.state, .loaded)
        XCTAssertEqual(vm.selectedCID, 88)
        XCTAssertEqual(vm.pendingNavigationResumeTime, 18)
        XCTAssertTrue(vm.playURLState.isLoading, "Evicted intent for P2 must not reset P1 loading state")
        XCTAssertTrue(vm.playURLLoadCoordinator.owns(activeID),
            "Evicted intent for P2 must not launch an .evictedReturn load on P1")
    }

    func testSameMediaAudioCompatibilityRecoveryPreservesControlsOnNewPlayerOnly() throws {
        ActivePlaybackCoordinator.shared.stopActivePlayback()
        let (vm, _, _) = try makeVM()
        defer { vm.stopPlaybackForNavigation(); ActivePlaybackCoordinator.shared.stopActivePlayback() }
        vm.libraryStore.setPlaybackEnginePreference(.mpv)
        vm.selectedCID = 88
        let videoURL = try XCTUnwrap(URL(string: "https://upos-sz-mirrorcos.bilivideo.com/video.m4s"))
        let audioA = try XCTUnwrap(URL(string: "https://upos-sz-mirrorcos.bilivideo.com/audio-a.m4s"))
        let audioB = try XCTUnwrap(URL(string: "https://upos-sz-mirrorcos.bilivideo.com/audio-b.m4s"))
        func variant(_ audio: URL) -> PlayVariant {
            .init(quality: 80, title: "1080P", videoURL: videoURL, audioURL: audio,
                videoStream: nil, audioStream: nil, codec: "H.264", resolution: nil, frameRate: nil,
                bandwidth: nil, isHDR: false, badge: nil)
        }
        let original = variant(audioA), compatible = variant(audioB)
        XCTAssertEqual(original.id, compatible.id, "Audio compatibility intentionally preserves video identity")
        vm.selectedPlayVariant = original
        vm.updateStablePlayerViewModelIfNeeded(shouldResumePlayback: false)
        let old = try XCTUnwrap(vm.stablePlayerViewModel)
        old.setVolume(0.37)
        old.setMuted(true)
        let saved = try XCTUnwrap(PlaybackRecoveryLoad.AudioControls(old))
        vm.stopAndClearStablePlayer()
        XCTAssertTrue(old.isTerminated)
        vm.selectedPlayVariant = compatible

        // An obsolete recovery may not recreate this media or apply its audio
        // controls to another part/route.
        let generation = vm.playbackRecoveryReloadGeneration
        let stale = PlaybackRecoveryLoad.Request(account: vm.playbackAccountScope,
            bvid: vm.detail.bvid, cid: 99, generation: generation, autoplay: false,
            resumeTime: 0, rate: 1, audioControls: saved)
        PlaybackRecoveryLoad.$request.withValue(stale) {
            vm.applyPlayerForLoadedPlayURL(resumeTime: nil)
        }
        XCTAssertNil(vm.stablePlayerViewModel)

        // Owned fresh compatibility restores gain then explicit mute before
        // installation/autoplay. The existing slider still updates the new VM.
        let current = PlaybackRecoveryLoad.Request(account: vm.playbackAccountScope,
            bvid: vm.detail.bvid, cid: 88, generation: generation, autoplay: false,
            resumeTime: 0, rate: 1, audioControls: saved)
        PlaybackRecoveryLoad.$request.withValue(current) {
            vm.applyPlayerForLoadedPlayURL(resumeTime: nil)
        }
        let new = try XCTUnwrap(vm.stablePlayerViewModel)
        XCTAssertFalse(new === old)
        XCTAssertEqual(new.volume, 0.37, accuracy: 0.001)
        XCTAssertTrue(new.isMuted)
        new.setVolume(0.65)
        XCTAssertEqual(new.volume, 0.65, accuracy: 0.001)
        XCTAssertFalse(new.isMuted)
        XCTAssertEqual(old.volume, 0.37, accuracy: 0.001)
        XCTAssertTrue(old.isMuted)

        // Immediate second-compatible rebuild uses the same optional override.
        let fresh = try XCTUnwrap(PlaybackRecoveryLoad.AudioControls(new))
        vm.stopAndClearStablePlayer()
        vm.selectedPlayVariant = original
        vm.updateStablePlayerViewModelIfNeeded(shouldResumePlayback: false, audioControlsOverride: fresh)
        let latest = try XCTUnwrap(vm.stablePlayerViewModel)
        XCTAssertEqual(latest.volume, 0.65, accuracy: 0.001)
        XCTAssertFalse(latest.isMuted)
    }

    private func makeVM() throws -> (VideoDetailViewModel, SessionStore, String) {
        let namespace = "cc.bili.tests.playurl-ownership.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: namespace))
        let library = LibraryStore(userDefaults: defaults)
        let session = SessionStore(keychain: .inMemory(service: namespace))
        try session.saveLoginCookies(cookies(mid: 111))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PlayURLOwnershipBlockedURLProtocol.self]
        let api = BiliAPIClient(session: URLSession(configuration: configuration),
            sessionStore: session, libraryStore: library, homeRecommendDiagnosticsStore: .shared)
        let json = """
            {"bvid":"BVFixturePage","title":"Fixture","cid":88,"aid":506,"pages":[{"cid":88,"page":1,"part":"One","duration":700},{"cid":99,"page":2,"part":"Two","duration":700}]}
            """
        let video = try JSONDecoder.bili.decode(VideoItem.self, from: Data(json.utf8))
        let vm = VideoDetailViewModel(seedVideo: video, api: api, libraryStore: library,
            sessionStore: session, sponsorBlockService: .shared)
        return (vm, session, namespace)
    }

    private func media(_ marker: String) -> PlayURLData {
        PlayURLData(code: 0, message: nil,
            durl: [.init(url: "https://upos-sz-mirrorcos.bilivideo.com/\(marker).mp4", backupURL: nil)],
            dash: nil, quality: 80, acceptQuality: [80], acceptDescription: nil,
            supportFormats: [], lastPlayTime: nil, lastPlayCID: nil)
    }
    private func cookies(mid: Int) -> [String: String] {
        ["DedeUserID": String(mid), "SESSDATA": "fixture-\(mid)",
            "bili_jct": "fixture-csrf-\(mid)", "buvid3": "fixture-buvid"]
    }
}

private final class PlayURLOwnershipBlockedURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
    override func stopLoading() {}
}
