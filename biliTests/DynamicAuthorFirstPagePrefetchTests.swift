import Foundation
import XCTest

@testable import bili

final class DynamicAuthorFirstPagePrefetchTests: XCTestCase {
    private func makeEntry(mid: Int, name: String) -> DynamicFollowingEntry {
        DynamicFollowingEntry(mid: mid, name: name, face: nil, hasUnreadUpdate: false)
    }

    private nonisolated static func makeFeedData(idStr: String, authorMID: Int) throws -> DynamicFeedData {
        let json = """
        {
          "items": [
            {
              "id_str": "\(idStr)",
              "type": "DYNAMIC_TYPE_WORD",
              "modules": {
                "module_author": { "mid": \(authorMID), "name": "UP\(authorMID)", "pub_ts": 1700000100 },
                "module_dynamic": { "desc": { "text": "UP\(authorMID)首屏动态\(idStr)" } }
              }
            }
          ],
          "offset": "cursor-\(authorMID)",
          "has_more": true
        }
        """
        return try JSONDecoder().decode(DynamicFeedData.self, from: Data(json.utf8))
    }

    func testPolicySelectsAtMostTwoImmediateNeighborsNonWrappingAndRequiresLoadedUPOnIPhone() {
        let entries = [10, 20, 30, 40].map { makeEntry(mid: $0, name: "UP\($0)") }

        // First real UP (index 0): only right neighbor [20], no wrap-around.
        XCTAssertEqual(
            DynamicAuthorFirstPagePrefetchPolicy.adjacentMIDs(for: 10, entries: entries, preferredDirection: .forward),
            [20])
        // Middle UP (index 1): at most two neighbors, prioritizing movement direction.
        XCTAssertEqual(
            DynamicAuthorFirstPagePrefetchPolicy.adjacentMIDs(for: 20, entries: entries, preferredDirection: .forward),
            [30, 10])
        XCTAssertEqual(
            DynamicAuthorFirstPagePrefetchPolicy.adjacentMIDs(for: 20, entries: entries, preferredDirection: .backward),
            [10, 30])
        // Last loaded UP (index 3): only left neighbor [30], no wrap-around or full scan.
        XCTAssertEqual(
            DynamicAuthorFirstPagePrefetchPolicy.adjacentMIDs(for: 40, entries: entries, preferredDirection: .forward),
            [30])
        // Unknown / unloaded UP returns empty.
        XCTAssertEqual(
            DynamicAuthorFirstPagePrefetchPolicy.adjacentMIDs(for: 999, entries: entries), [])
        // Already loaded MIDs are excluded.
        XCTAssertEqual(
            DynamicAuthorFirstPagePrefetchPolicy.adjacentMIDs(
                for: 20, entries: entries, preferredDirection: .forward, excludingMIDs: [30]),
            [10])

        // Direction inference from visible order.
        XCTAssertEqual(
            DynamicAuthorFirstPagePrefetchPolicy.inferredDirection(previousMID: 10, nextMID: 20, entries: entries),
            .forward)
        XCTAssertEqual(
            DynamicAuthorFirstPagePrefetchPolicy.inferredDirection(previousMID: 30, nextMID: 20, entries: entries),
            .backward)

        // Eligibility: iPhone + logged in + real UP + current first page loaded + not refreshing.
        XCTAssertTrue(
            DynamicAuthorFirstPagePrefetchPolicy.isEligible(
                isPhoneIdiom: true, isLoggedIn: true, feedKind: .up, hostMID: 20,
                isCurrentFirstPageLoaded: true, isRefreshing: false))
        XCTAssertTrue(
            DynamicAuthorFirstPagePrefetchPolicy.isEligible(
                isPhoneIdiom: false, isLoggedIn: true, feedKind: .up, hostMID: 20,
                isCurrentFirstPageLoaded: true, isRefreshing: false))
        XCTAssertFalse(
            DynamicAuthorFirstPagePrefetchPolicy.isEligible(
                isPhoneIdiom: true, isLoggedIn: true, feedKind: .all, hostMID: nil,
                isCurrentFirstPageLoaded: true, isRefreshing: false))
        XCTAssertFalse(
            DynamicAuthorFirstPagePrefetchPolicy.isEligible(
                isPhoneIdiom: true, isLoggedIn: true, feedKind: .up, hostMID: 20,
                isCurrentFirstPageLoaded: false, isRefreshing: false))
        XCTAssertFalse(
            DynamicAuthorFirstPagePrefetchPolicy.isEligible(
                isPhoneIdiom: true, isLoggedIn: true, feedKind: .up, hostMID: 20,
                isCurrentFirstPageLoaded: true, isRefreshing: true))
    }

    func testCacheDeduplicatesInFlightPrefetchReusesResultIsolatesAccountsAndFailsQuietly() async throws {
        let cache = DynamicAuthorFirstPagePrefetchCache(freshnessInterval: 60, maximumEntryCount: 4)
        let page20 = try Self.makeFeedData(idStr: "2001", authorMID: 20)
        let page20AcctB = try Self.makeFeedData(idStr: "2002", authorMID: 20)

        actor Counter {
            var calls = 0
            func inc() -> Int {
                calls += 1
                return calls
            }
        }
        let counter = Counter()
        let gate = AsyncStream<Void>.makeStream()

        // Start background prefetch for UP 20 under acct-a; pause until foreground joins.
        let prefetchTask = Task {
            await cache.prefetch(identityKey: "acct-a", hostMID: 20) {
                _ = await counter.inc()
                for await _ in gate.stream { break }
                return page20
            }
        }
        while await cache.inFlightCount() == 0 {
            await Task.yield()
        }

        // Foreground tap/swipe to UP 20 joins the EXACT same in-flight task (no second fetch)
        // and is protected when unrelated prefetches are cancelled.
        let foregroundTask = Task {
            try await cache.page(identityKey: "acct-a", hostMID: 20) {
                _ = await counter.inc()
                return page20
            }
        }
        await Task.yield()
        await cache.cancelPrefetches(keepingHostMID: 20)
        gate.continuation.yield(())
        gate.continuation.finish()

        let resolved = try await foregroundTask.value
        await prefetchTask.value
        XCTAssertEqual(resolved.items?.first?.idStr, "2001")
        let callsAfterJoin = await counter.calls
        XCTAssertEqual(callsAfterJoin, 1, "Foreground open must reuse in-flight prefetch task without duplicate fetch")

        // Second open hits fresh cache directly (still 1 fetch).
        let cached = try await cache.page(identityKey: "acct-a", hostMID: 20) {
            _ = await counter.inc()
            return page20
        }
        XCTAssertEqual(cached.items?.first?.idStr, "2001")
        let callsAfterHit = await counter.calls
        XCTAssertEqual(callsAfterHit, 1)

        // Account isolation: acct-b does not see acct-a cache.
        let acctB = try await cache.page(identityKey: "acct-b", hostMID: 20) {
            _ = await counter.inc()
            return page20AcctB
        }
        XCTAssertEqual(acctB.items?.first?.idStr, "2002")
        let callsAfterAcctB = await counter.calls
        XCTAssertEqual(callsAfterAcctB, 2)

        // Quiet failure on prefetch leaves cache clean without throwing.
        enum DummyError: Error { case boom }
        await cache.prefetch(identityKey: "acct-a", hostMID: 30) {
            throw DummyError.boom
        }
        let cached30 = await cache.cachedPage(identityKey: "acct-a", hostMID: 30)
        XCTAssertNil(cached30)

        // Clear account A removes only account A.
        await cache.clear(forAccountIdentityKey: "acct-a")
        let clearedA = await cache.cachedPage(identityKey: "acct-a", hostMID: 20)
        let keptB = await cache.cachedPage(identityKey: "acct-b", hostMID: 20)
        XCTAssertNil(clearedA)
        XCTAssertNotNil(keptB)
    }

    func testAccountSwitchLogoutReloginNeverPoisonsCacheAndForcedRefreshBeatsInFlightPrefetch() async throws {
        let cache = DynamicAuthorFirstPagePrefetchCache(freshnessInterval: 60, maximumEntryCount: 6)
        let stalePrefetchPage = try Self.makeFeedData(idStr: "1001", authorMID: 20)
        let forcedRefreshPage = try Self.makeFeedData(idStr: "2002", authorMID: 20)
        let acctBPage = try Self.makeFeedData(idStr: "9999", authorMID: 20)

        // 1. Account switch / logout / re-login: stale identity validation blocks BOTH prefetch and foreground commit.
        final class LiveIdentityBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = "dynamicFeed|mid-1001|credential-1|enabled-true"
            func get() -> String { lock.withLock { value } }
            func set(_ next: String) { lock.withLock { value = next } }
        }
        let liveIdentity = LiveIdentityBox()
        let acctAKey = "dynamicFeed|mid-1001|credential-1|enabled-true"
        let gate = AsyncStream<Void>.makeStream()

        let prefetchMidSwitch = Task {
            await cache.prefetch(
                identityKey: acctAKey,
                hostMID: 20,
                isIdentityValid: { liveIdentity.get() == acctAKey }
            ) {
                for await _ in gate.stream { break }
                return acctBPage
            }
        }
        while await cache.inFlightCount() == 0 {
            await Task.yield()
        }
        // Switch account to B while prefetch for A is in flight; foreground joining A must cancel & not cache B under A.
        liveIdentity.set("dynamicFeed|mid-2002|credential-2|enabled-true")
        let fgAfterSwitch = Task {
            try await cache.page(
                identityKey: acctAKey,
                hostMID: 20,
                isIdentityValid: { liveIdentity.get() == acctAKey }
            ) {
                return acctBPage
            }
        }
        gate.continuation.yield(())
        gate.continuation.finish()
        await prefetchMidSwitch.value
        do {
            _ = try await fgAfterSwitch.value
            XCTFail("Foreground read under stale account A must throw CancellationError after switching to B")
        } catch is CancellationError {
            // expected
        }
        let poisonedA = await cache.cachedPage(identityKey: acctAKey, hostMID: 20)
        XCTAssertNil(poisonedA, "Account B payload must never be cached under Account A")

        // Logout & re-login as same MID gets new credential version (credential-3 != credential-1).
        liveIdentity.set("dynamicFeed|mid-0|credential-2|enabled-false")
        let loggedOutHit = await cache.cachedPage(identityKey: acctAKey, hostMID: 20)
        XCTAssertNil(loggedOutHit)
        let reloginKey = "dynamicFeed|mid-1001|credential-3|enabled-true"
        liveIdentity.set(reloginKey)
        let reloginCacheMiss = await cache.cachedPage(identityKey: reloginKey, hostMID: 20)
        XCTAssertNil(reloginCacheMiss)

        // 2. Forced refresh invalidates prior in-flight prefetch so older prefetch can never overwrite fresh data.
        let slowGate = AsyncStream<Void>.makeStream()
        let slowPrefetch = Task {
            await cache.prefetch(
                identityKey: reloginKey,
                hostMID: 20,
                isIdentityValid: { liveIdentity.get() == reloginKey }
            ) {
                for await _ in slowGate.stream { break }
                return stalePrefetchPage
            }
        }
        while await cache.inFlightCount() == 0 {
            await Task.yield()
        }
        let refreshGen = await cache.beginForcedRefresh(identityKey: reloginKey, hostMID: 20)
        let storedFresh = await cache.completeForcedRefresh(
            forcedRefreshPage, identityKey: reloginKey, hostMID: 20, generation: refreshGen,
            isIdentityValid: { liveIdentity.get() == reloginKey })
        XCTAssertTrue(storedFresh)

        // Now let old slow prefetch finish late -> must NOT overwrite forced refresh page!
        slowGate.continuation.yield(())
        slowGate.continuation.finish()
        await slowPrefetch.value

        let finalCached = await cache.cachedPage(identityKey: reloginKey, hostMID: 20)
        XCTAssertEqual(finalCached?.items?.first?.idStr, "2002", "Older in-flight prefetch must never overwrite forced refresh")

        // 3. Explicit low network priority constant for prefetch (without changing default callers).
        XCTAssertEqual(DynamicAuthorFirstPagePrefetchPolicy.prefetchNetworkPriority, URLSessionTask.lowPriority)
        XCTAssertLessThan(DynamicAuthorFirstPagePrefetchPolicy.prefetchNetworkPriority, URLSessionTask.defaultPriority)
    }

    @MainActor
    func testControllerPrefetchesAtMostTwoNeighborsAfterStabilityAndCancelsOnSwitchOrLeave() async throws {
        let cache = DynamicAuthorFirstPagePrefetchCache(freshnessInterval: 60, maximumEntryCount: 6)
        let controller = DynamicAuthorFirstPagePrefetchController(cache: cache, stabilityDelayNanoseconds: 40_000_000)
        let entries = [10, 20, 30, 40].map { makeEntry(mid: $0, name: "UP\($0)") }

        actor Recorder {
            var mids: [Int] = []
            func record(_ mid: Int) { mids.append(mid) }
        }
        let recorder = Recorder()

        // Selecting UP 20 after moving forward from UP 10 -> schedules [30, 10] after stability delay.
        controller.noteSelection(kind: .up, hostMID: 10, entries: entries)
        controller.noteSelection(kind: .up, hostMID: 20, entries: entries)
        controller.scheduleIfEligible(
            isPhoneIdiom: true,
            isLoggedIn: true,
            accountIdentityKey: "acct-a",
            feedKind: .up,
            hostMID: 20,
            isCurrentFirstPageLoaded: true,
            isRefreshing: false,
            entries: entries) { mid in
                await recorder.record(mid)
                return try Self.makeFeedData(idStr: "\(mid)01", authorMID: mid)
            }

        try await Task.sleep(nanoseconds: 140_000_000)
        let fetched = await recorder.mids
        XCTAssertEqual(fetched.count, 2, "Must prefetch only immediate 2 neighbors")
        XCTAssertEqual(Set(fetched), Set([30, 10]), "Must prefetch immediate forward and backward neighbors")

        // Rapid filter switch / leave before debounce fires must cancel without any network call.
        let beforeCancelCount = fetched.count
        controller.noteSelection(kind: .up, hostMID: 30, entries: entries)
        controller.scheduleIfEligible(
            isPhoneIdiom: true,
            isLoggedIn: true,
            accountIdentityKey: "acct-a",
            feedKind: .up,
            hostMID: 30,
            isCurrentFirstPageLoaded: true,
            isRefreshing: false,
            entries: entries) { mid in
                await recorder.record(mid)
                return try Self.makeFeedData(idStr: "\(mid)01", authorMID: mid)
            }
        controller.cancel()
        try await Task.sleep(nanoseconds: 100_000_000)
        let afterCancel = await recorder.mids
        XCTAssertEqual(afterCancel.count, beforeCancelCount, "Leaving/cancelling must suppress pending prefetch")
    }
}
