import XCTest
@testable import CiliciliMac

final class SharedPlaybackCoreTests: XCTestCase {

    func testNativeLaunchOwnershipFencesPrepareSubmitAndCapture() {
        var state=MacNativeLaunchOwnership<Int>()
        let a=UUID(), b=UUID()
        XCTAssertTrue(state.begin(a))
        XCTAssertFalse(state.begin(b))
        XCTAssertFalse(state.prepare(1,for:b))
        XCTAssertTrue(state.prepare(2,for:a))
        XCTAssertFalse(state.prepare(3,for:a))
        XCTAssertNil(state.take(for:a,surfaceReady:false))
        XCTAssertNil(state.take(for:b,surfaceReady:true))
        XCTAssertEqual(state.take(for:a,surfaceReady:true),2)
        XCTAssertNil(state.take(for:a,surfaceReady:true))
        XCTAssertEqual(state.submittedAttempt,a)
        XCTAssertEqual(state.beginCapture(),a)
        XCTAssertNil(state.attempt)
        XCTAssertFalse(state.canStart)
        XCTAssertTrue(state.ownsCapture(a))
        XCTAssertFalse(state.ownsCapture(b))
        XCTAssertNil(state.beginCapture())
        XCTAssertFalse(state.begin(b))
        state.reset(to:.idle)
        XCTAssertFalse(state.ownsCapture(a))
        XCTAssertTrue(state.begin(b))
        XCTAssertFalse(state.prepare(4,for:a))
    }

    func testNativeLaunchOwnershipWaitForSurfaceAndTerminalReattachment() {
        var state=MacNativeLaunchOwnership<Int>()
        let a=UUID(),b=UUID()
        XCTAssertTrue(state.begin(a))
        XCTAssertTrue(state.prepare(1,for:a))
        state.reset(to:.waitingForSurface)
        XCTAssertTrue(state.waitingForSurface)
        XCTAssertNil(state.attempt)
        XCTAssertTrue(state.canStart)
        XCTAssertTrue(state.begin(b))
        XCTAssertFalse(state.waitingForSurface)
        XCTAssertFalse(state.prepare(2,for:a))
        state.reset(to:.terminal)
        XCTAssertFalse(state.canStart)
        XCTAssertFalse(state.begin(a))
        state.reset(to:.idle)
        XCTAssertTrue(state.begin(a))
    }
    private typealias Refresh = SharedPlaybackRefreshPolicy
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testStartupSeedRequiresExactBVAndAuthoritativeCID() {
        let bv = "BV17x411w7KC"
        XCTAssertEqual(SharedStartupSeedCID.requestHint(bvid: bv, seedCID: 42, selectedCID: nil), 42)
        XCTAssertEqual(SharedStartupSeedCID.requestHint(bvid: bv, seedCID: 42, selectedCID: 42), 42)
        XCTAssertNil(SharedStartupSeedCID.requestHint(bvid: bv, seedCID: 42, selectedCID: 43))
        XCTAssertNil(SharedStartupSeedCID.requestHint(bvid: bv, seedCID: 0, selectedCID: nil))
        XCTAssertNil(SharedStartupSeedCID.requestHint(bvid: "https://www.bilibili.com/video/" + bv, seedCID: 42, selectedCID: nil))
        XCTAssertTrue(SharedStartupSeedCID.canConsume(hint: 42, bvid: bv, authoritativeBVID: bv, authoritativeCID: 42))
        XCTAssertFalse(SharedStartupSeedCID.canConsume(hint: 42, bvid: bv, authoritativeBVID: bv, authoritativeCID: 43))
        XCTAssertFalse(SharedStartupSeedCID.canConsume(hint: 42, bvid: bv, authoritativeBVID: nil, authoritativeCID: 42))
        XCTAssertFalse(SharedStartupSeedCID.canConsume(hint: 42, bvid: bv, authoritativeBVID: "BV1J7UXzHEmh", authoritativeCID: 42))
        XCTAssertEqual(SharedStartupSeedCID.maximumSpeculativeJoinNanoseconds, 350_000_000)
    }

    func testLatestRootDemandRejectsReorderedAdmissionsAndTabCancellation() {
        let fence = RootPlaybackDemandFence()
        func identity(_ bv: String, scope: String = "acct") -> RootPlaybackDemandFence.Identity {
            .init(bvid: bv, cid: 42, accountScope: scope, quality: 112, cdnKey: "automatic")
        }
        let a = identity("BV17x411w7KC"), b = identity("BV1J7UXzHEmh")
        let tapA = fence.begin(a, now: now)
        let tapB = fence.begin(b, now: now.addingTimeInterval(0.1))
        var enqueued = [String]()
        XCTAssertTrue(tapA.isNew)
        XCTAssertTrue(tapB.isNew)
        XCTAssertTrue(tapB.lease.performIfCurrent { enqueued.append("B") })
        XCTAssertFalse(tapA.lease.performIfCurrent { enqueued.append("stale A") })
        let duplicateB = fence.begin(b, now: now.addingTimeInterval(0.2))
        XCTAssertFalse(duplicateB.isNew)
        XCTAssertTrue(tapB.lease.performIfCurrent { enqueued.append("B detail continuation") })
        let returnA = fence.begin(a, now: now.addingTimeInterval(0.3))
        XCTAssertTrue(returnA.isNew)
        XCTAssertFalse(tapB.lease.performIfCurrent { enqueued.append("stale B") })
        XCTAssertTrue(returnA.lease.performIfCurrent { enqueued.append("A new") })
        let switchAccount = fence.begin(identity(a.bvid, scope: "other"), now: now.addingTimeInterval(0.4))
        XCTAssertTrue(switchAccount.isNew)
        XCTAssertFalse(returnA.lease.performIfCurrent { enqueued.append("old account") })
        fence.invalidate()
        XCTAssertFalse(switchAccount.lease.performIfCurrent { enqueued.append("stale after tab switch") })
        XCTAssertEqual(enqueued, ["B", "B detail continuation", "A new"])
    }

    func testStartupMovieProjectionKeepsCIDAndOldSnapshotsDecode() throws {
        let data = Data(#"{"bvid":"BV17x411w7KC","title":"sample","cid":42}"#.utf8)
        let video = try JSONDecoder.bili.decode(VideoItem.self, from: data)
        XCTAssertEqual(Movie(video).startupCID, 42)
        let old = try JSONDecoder.bili.decode(Movie.self, from: Data(#"{"bvid":"BV17x411w7KC","title":"sample"}"#.utf8))
        XCTAssertNil(old.startupCID)
    }

    @MainActor func testSharedStartupBrokerOwnershipEvictionClaimAndAliases() {
        typealias Key = PlaybackRequestIdentity<String>
        typealias Broker = SharedStartupRequestBroker<Key, Int, Int, Never, String>
        func key(_ bvid: String, _ cid: Int?, _ q: Int?, scope: String = "acct|g1|wifi|auto") -> Key {
            Key(bvid: bvid, cid: cid, page: nil, preferredQuality: q, codecPolicy: "hevc", scope: scope)
        }
        let a = key("A", 1, 112), b = key("B", 2, 112), c = key("C", 3, 112)
        var broker = Broker()
        let ownerA = UUID(), ownerB = UUID(), ownerC = UUID(), old = UUID()
        let taskA = Task { 1 }, taskB = Task { 2 }, taskC = Task { 3 }
        broker.start(key: a, owner: ownerA, task: taskA, demand: false, beganAt: now)
        XCTAssertTrue(broker.promote(a))
        XCTAssertFalse(broker.promote(a))
        broker.setContext("warm media", for: a)
        XCTAssertNil(broker.takeContext(for: a, owner: old))
        XCTAssertEqual(broker.takeContext(for: a, owner: ownerA), "warm media")
        XCTAssertNil(broker.takeContext(for: a, owner: ownerA))
        broker.start(key: b, owner: ownerB, task: taskB, demand: false, beganAt: now)
        XCTAssertTrue(broker.trimPendingForAdmission(capacity: 2))
        XCTAssertNotNil(broker.pending(for: a)) // Accepted demand survives speculative admission.
        XCTAssertNil(broker.pending(for: b))
        broker.finish(a, owner: ownerA)
        broker.start(key: b, owner: ownerB, task: Task { 2 }, demand: false, beganAt: now)
        broker.start(key: c, owner: ownerC, task: taskC, demand: false, beganAt: now)
        let ready = Broker.Ready(ownerID: ownerB, value: 2, date: now, expiresAt: now.addingTimeInterval(90))
        XCTAssertFalse(broker.publish(ready, for: b, owner: old, now: now))
        XCTAssertTrue(broker.publish(ready, for: b, owner: ownerB, now: now))
        XCTAssertNil(broker.pending(for: b))
        let alias = key("B", 2, nil)
        broker.store(ready, for: alias)
        XCTAssertEqual(broker.ready(for: b)?.ownerID, broker.ready(for: alias)?.ownerID)
        XCTAssertNil(broker.ready(for: key("B", 2, 112, scope: "other")))
        XCTAssertNil(broker.ready(for: key("B", 99, 112)))
        let receipt = ready.receipt(key: b)
        XCTAssertTrue(receipt.canReopen(current: broker.ready(for: b)?.receipt(key: b), expected: b, now: now))
        XCTAssertFalse(receipt.canReopen(current: broker.ready(for: alias)?.receipt(key: alias), expected: alias, now: now))
        broker.trimReady(now: now.addingTimeInterval(75), ttl: 720)
        XCTAssertNil(broker.ready(for: b)) // Signed URL's 15-second margin wins over TTL.
        XCTAssertNil(broker.ready(for: alias))
        switch broker.claim(c, now: now.addingTimeInterval(1), maximumPendingAge: 2) {
        case .pending(let pending): XCTAssertEqual(pending.ownerID, ownerC)
        default: XCTFail("Expected detached pending claim")
        }
        broker.cancelAllPending()
        XCTAssertFalse(broker.publish(ready, for: c, owner: ownerC, now: now))
        XCTAssertNil(broker.ready(for: c)) // Claimed task must never repopulate speculative storage.
    }

    func testDemandBudgetAndExpiredReadyDoesNotMaskPending() {
        typealias Broker = SharedStartupRequestBroker<String, Int, Int, Never, Void>
        var broker = Broker()
        let first = UUID(), second = UUID(), refresh = UUID()
        broker.start(key: "A", owner: first, task: Task { 1 }, demand: true, beganAt: now)
        broker.start(key: "B", owner: second, task: Task { 2 }, demand: true, beganAt: now)
        XCTAssertFalse(broker.trimPendingForAdmission(capacity: 2))
        XCTAssertEqual(broker.pending(for: "A")?.ownerID, first)
        XCTAssertEqual(broker.pending(for: "B")?.ownerID, second)
        broker.finish("A", owner: first)
        let old = Broker.Ready(ownerID: first, value: 1, date: now, expiresAt: now.addingTimeInterval(14))
        broker.store(old, for: "A")
        broker.start(key: "A", owner: refresh, task: Task { 3 }, demand: false, beganAt: now)
        switch broker.claim("A", now: now.addingTimeInterval(1), maximumPendingAge: 2) {
        case .pending(let pending): XCTAssertEqual(pending.ownerID, refresh)
        default: XCTFail("Stale ready must not mask a valid pending refresh")
        }
        XCTAssertNil(broker.ready(for: "A"))
        XCTAssertEqual(broker.pending(for: "B")?.ownerID, second)
    }

    func testStartupWarmupNeverJoinsAnotherPartCodecRouteOrScope() {
        struct Scope: Hashable, Sendable {
            let credential: Int
            let protocolFamily: String
            let hardDecode, cellular: Bool
        }
        typealias Key = PlaybackWarmupIdentity<Scope>
        typealias Broker = SharedStartupRequestBroker<Key, Void, Void, Never, Void>
        func key(cid: Int? = 42, page: Int = 1, q: Int = 112, codec: String = "hevc",
            target: Int = 112, cdn: String = "automatic", routeOnly: Bool = false, source: String = "exact-v-a-signature",
            credential: Int = 1, protocolFamily: String = "auto", hardDecode: Bool = true, cellular: Bool = false) -> Key {
            Key(request: .init(bvid: "BV17x411w7KC", cid: cid, page: page, preferredQuality: q, codecPolicy: codec,
                scope: .init(credential: credential, protocolFamily: protocolFamily, hardDecode: hardDecode, cellular: cellular)),
                kind: .startup(targetQuality: target, cdnKey: cdn, routePlanOnly: routeOnly, source: source))
        }
        let exact = key(), owner = UUID()
        var broker = Broker()
        broker.start(key: exact, owner: owner, task: Task {}, demand: false)
        let otherKeys = [key(cid: 43, page: 2), key(page: 2), key(cid: nil), key(q: 80),
            key(codec: "av1"), key(target: 120), key(cdn: "manual"), key(routeOnly: true),
            key(source: "other-representation-or-new-signature"), key(credential: 2), key(protocolFamily: "ipv6"),
            key(hardDecode: false), key(cellular: true)]
        for other in otherKeys {
            XCTAssertNotEqual(other, exact)
            XCTAssertNil(broker.pending(for: other))
        }
        XCTAssertEqual(broker.pending(for: exact)?.ownerID, owner)
        let ready = Broker.Ready(ownerID: owner, value: (), date: now, expiresAt: now.addingTimeInterval(90))
        XCTAssertTrue(broker.publish(ready, for: exact, owner: owner, now: now))
        for other in otherKeys { XCTAssertNil(broker.ready(for: other)) }
        XCTAssertNotNil(broker.ready(for: exact))
    }

    func testCancelledWarmupCannotEraseReplacementAndBothChildrenStop() async {
        actor Witness {
            var started = 0, cancelled = 0
            func child() async -> Bool {
                started += 1
                do { try await Task.sleep(nanoseconds: 5_000_000_000); return true }
                catch { cancelled += 1; return false }
            }
            func counts() -> (Int, Int) { (started, cancelled) }
        }
        let witness = Witness()
        typealias Broker = SharedStartupRequestBroker<String, Void, Void, Never, Void>
        var broker = Broker()
        let old = UUID(), new = UUID()
        let oldTask = Task {
            async let prebuild = witness.child()
            async let packets = witness.child()
            _ = await (prebuild, packets)
        }
        broker.start(key: "same warmup", owner: old, task: oldTask, demand: false)
        for _ in 0..<100 {
            if await witness.counts().0 == 2 { break }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        let started = await witness.counts().0
        XCTAssertEqual(started, 2)
        broker.cancel("same warmup")
        let replacement = Task {}
        broker.start(key: "same warmup", owner: new, task: replacement, demand: true)
        await oldTask.value
        let stopped = await witness.counts().1
        XCTAssertEqual(stopped, 2)
        broker.finish("same warmup", owner: old)
        XCTAssertEqual(broker.pending(for: "same warmup")?.ownerID, new)
        XCTAssertFalse(broker.owns("same warmup", owner: old))
    }

    // Every dimension formerly tested against a test-only mirror is now exercised
    // against the same production identity and actual broker used by both clients.
    private struct TestScope: Hashable, Sendable {
        let contentMID, contentVersion, playbackMID, playbackVersion: Int
        let accountGeneration, networkGeneration: UInt64
        let networkClass, networkProtocol, streamSource, cdn: String
        let backupAudio, hardware, cellularCompatibility: Bool
    }
    private typealias Key = PlaybackRequestIdentity<TestScope>
    private typealias Broker = SharedStartupRequestBroker<Key, Int, Int, Never, Void>
    private func key(
        contentMID: Int = 1, contentVersion: Int = 3, playbackMID: Int = 2, playbackVersion: Int = 4,
        accountGeneration: UInt64 = 1, networkGeneration: UInt64 = 7, bvid: String = "BV1",
        cid: Int = 15, page: Int? = 2, quality: Int = 112, codec: String = "hevc",
        backupAudio: Bool = true, networkProtocol: String = "ipv4", streamSource: String = "web",
        cdn: String = "automatic", hardware: Bool = true, cellularCompatibility: Bool = false
    ) -> Key {
        Key(bvid: bvid, cid: cid, page: page, preferredQuality: quality, codecPolicy: codec,
            scope: .init(contentMID: contentMID, contentVersion: contentVersion, playbackMID: playbackMID,
                playbackVersion: playbackVersion, accountGeneration: accountGeneration, networkGeneration: networkGeneration,
                networkClass: "wifi", networkProtocol: networkProtocol, streamSource: streamSource, cdn: cdn,
                backupAudio: backupAudio, hardware: hardware, cellularCompatibility: cellularCompatibility))
    }
    private func pendingOwner(_ broker: Broker, _ key: Key, at time: Date) -> UUID? {
        if case .pending(let pending) = broker.eligible(key, now: time, maximumPendingAge: 2) { return pending.ownerID }
        return nil
    }
    func testStartupColdMissAndReadyHitUseExactUnexpiredReceipt() throws {
        let expected = key()
        let owner = UUID()
        var broker = Broker()
        XCTAssertFalse(key(cid: 0).isAdmissible)
        XCTAssertNil(pendingOwner(broker, expected, at: now))
        let expiry = now.addingTimeInterval(90)
        let entry = Broker.Ready(ownerID: owner, value: 1, date: now, expiresAt: expiry)
        XCTAssertFalse(broker.publish(entry, for: expected, owner: owner, now: now))
        broker.start(key: expected, owner: owner, task: Task { 1 }, demand: false, beganAt: now)
        XCTAssertTrue(broker.publish(entry, for: expected, owner: owner, now: now))
        let ready = try XCTUnwrap(broker.ready(for: expected)?.receipt(key: expected))
        XCTAssertFalse(ready.canReopen(current: nil, expected: expected, now: now))
        XCTAssertTrue(ready.canReopen(current: ready, expected: expected, now: now.addingTimeInterval(74)))
        XCTAssertFalse(ready.canReopen(current: ready, expected: expected, now: now.addingTimeInterval(75)))
        XCTAssertFalse(ready.canReopen(current: ready, expected: expected, now: expiry))
        broker.start(key: expected, owner: owner, task: Task { 1 }, demand: false, beganAt: now)
        XCTAssertFalse(broker.publish(entry, for: expected, owner: owner, now: expiry))
    }
    func testPendingClaimRevalidatesOwnerAfterAwaitAndCannotExtendExpiry() throws {
        let expected = key()
        let owner = UUID(), replacement = UUID()
        let expiry = now.addingTimeInterval(90)
        let result = Broker.Ready(ownerID: owner, value: 1, date: now, expiresAt: expiry)
        let replaced = Broker.Ready(ownerID: replacement, value: 2, date: now, expiresAt: expiry)
        var broker = Broker()
        broker.start(key: expected, owner: owner, task: Task { 1 }, demand: false, beganAt: now)
        XCTAssertEqual(pendingOwner(broker, expected, at: now.addingTimeInterval(2)), owner)
        XCTAssertNil(pendingOwner(broker, expected, at: now.addingTimeInterval(2.01)))
        XCTAssertNil(pendingOwner(broker, expected, at: now.addingTimeInterval(-1)))
        broker.start(key: expected, owner: replacement, task: Task { 2 }, demand: false, beganAt: now)
        XCTAssertEqual(pendingOwner(broker, expected, at: now), replacement)
        XCTAssertFalse(broker.publish(result, for: expected, owner: owner, now: now))
        XCTAssertFalse(broker.publish(result, for: expected, owner: replacement, now: now))
        XCTAssertEqual(pendingOwner(broker, expected, at: now), replacement)
        broker.start(key: expected, owner: owner, task: Task { 1 }, demand: false, beganAt: now)
        let completedAt = now.addingTimeInterval(3)
        XCTAssertTrue(broker.publish(result, for: expected, owner: owner, now: completedAt))
        let receipt = result.receipt(key: expected)
        XCTAssertTrue(receipt.canReopen(current: broker.ready(for: expected)?.receipt(key: expected), expected: expected, now: completedAt))
        broker.start(key: expected, owner: replacement, task: Task { 2 }, demand: false, beganAt: completedAt)
        XCTAssertTrue(broker.publish(replaced, for: expected, owner: replacement, now: completedAt))
        XCTAssertFalse(receipt.canReopen(current: broker.ready(for: expected)?.receipt(key: expected), expected: expected, now: completedAt))
        let extended = Broker.Ready(ownerID: owner, value: 1, date: now, expiresAt: expiry.addingTimeInterval(60))
        broker.store(extended, for: expected)
        XCTAssertFalse(receipt.canReopen(current: broker.ready(for: expected)?.receipt(key: expected), expected: expected, now: completedAt))
        XCTAssertFalse(receipt.canReopen(current: receipt, expected: expected, now: expiry))
    }
    func testOwnershipRejectsEveryChangedRequestDimension() {
        let expected = key(), owner = UUID()
        var broker = Broker()
        broker.start(key: expected, owner: owner, task: Task { 1 }, demand: false, beganAt: now)
        let completed = Broker.Ready(ownerID: owner, value: 1, date: now, expiresAt: now.addingTimeInterval(90))
        let mismatches = [
            key(contentMID: 9), key(contentVersion: 8), key(playbackMID: 9), key(playbackVersion: 8),
            key(accountGeneration: 2), key(networkGeneration: 8), key(bvid: "BV2"), key(cid: 16), key(page: 3),
            key(quality: 64), key(codec: "av1"), key(backupAudio: false), key(networkProtocol: "ipv6"),
            key(streamSource: "app"), key(cdn: "manual"), key(hardware: false), key(cellularCompatibility: true)
        ]
        for mismatch in mismatches {
            XCTAssertNil(pendingOwner(broker, mismatch, at: now))
            XCTAssertFalse(broker.publish(completed, for: mismatch, owner: owner, now: now))
            XCTAssertNil(broker.ready(for: mismatch))
            let receipt = completed.receipt(key: expected)
            XCTAssertFalse(receipt.canReopen(current: receipt, expected: mismatch, now: now))
        }
    }

    func testIOSPageLookupMatchesFormerGuards() {
        let identities = [
            StartupPlayURLLookupIdentity(bvid: "BV1", cid: 15, page: nil),
            .init(bvid: "BV1", cid: 15, page: 1),
            .init(bvid: "BV1", cid: 15, page: 2),
            .init(bvid: "BV1", cid: 15, page: 3),
            .init(bvid: "BV1", cid: 16, page: 2),
            .init(bvid: "BV2", cid: 15, page: 2)
        ]
        for entry in identities {
            for lookup in identities {
                for fallback in [nil] + identities.map(Optional.some) {
                    for hasCIDProof in [false, true] {
                        for isExact in [false, true] {
                            let matchesCID = entry.bvid == lookup.bvid && entry.cid == lookup.cid
                            let matchesProof = fallback.map { $0 == entry } ?? true
                            let matchesPage = entry == lookup || (entry.page == nil && lookup.page != nil
                                && !isExact && fallback == nil && hasCIDProof)
                            XCTAssertEqual(entry.allowsLookup(lookup, verifiedFallback: fallback,
                                hasCIDBoundProof: hasCIDProof, exactVerifiedFallback: isExact),
                                matchesCID && matchesProof && matchesPage)
                        }
                    }
                }
            }
        }
    }

    func testTypedLoadsAdvanceMediaGenerationAndFencePriorCallbacks() throws {
        var state = SharedPlaybackGenerations(ownerID: UUID())
        var other = SharedPlaybackGenerations(ownerID: UUID())
        var prior: SharedPlaybackGenerations.OperationToken?
        let operations: [SharedPlaybackGenerations.Operation] = [
            .coldStart, .resume(at: 22), .routeRevalidation(resumeAt: 34), .reload(resumeAt: 45)
        ]
        XCTAssertNil(state.begin(.seek(.absolute(10))))
        XCTAssertNil(state.begin(.resume(at: .infinity)))
        let foreign = try XCTUnwrap(other.begin(.coldStart))
        for (index, operation) in operations.enumerated() {
            let token = try XCTUnwrap(state.begin(operation))
            XCTAssertEqual(token.operation, operation)
            XCTAssertEqual(token.mediaGeneration, UInt64(index + 1))
            XCTAssertEqual(token.operationGeneration, UInt64(index + 1))
            XCTAssertFalse(state.mediaLoaded(foreign))
            XCTAssertNil(state.cacheToken)
            if let prior { XCTAssertFalse(state.mediaLoaded(prior)) }
            XCTAssertTrue(state.mediaLoaded(token))
            XCTAssertFalse(state.mediaLoaded(token))
            prior = token
        }
        let sample = try XCTUnwrap(state.cacheToken)
        state.invalidate()
        XCTAssertFalse(state.acceptsCache(sample))
        let next = try XCTUnwrap(state.begin(.coldStart))
        XCTAssertGreaterThan(next.mediaGeneration, sample.operation.mediaGeneration)
    }

    func testSeekRejectsStaleCallbacksAndCacheWrites() throws {
        var state = SharedPlaybackGenerations(ownerID: UUID())
        let load = try XCTUnwrap(state.begin(.coldStart))
        XCTAssertTrue(state.mediaLoaded(load))
        let beforeSeek = try XCTUnwrap(state.cacheToken)
        XCTAssertNil(state.begin(.seek(.relative(.nan))))
        XCTAssertNil(state.begin(.seek(.absolute(-1))))
        XCTAssertTrue(state.acceptsCache(beforeSeek))

        let first = try XCTUnwrap(state.begin(.seek(.absolute(30))))
        XCTAssertTrue(state.seekSubmitted(first, succeeded: true))
        XCTAssertTrue(state.seekStarted(first))
        let second = try XCTUnwrap(state.begin(.seek(.relative(-10))))
        XCTAssertEqual(first.mediaGeneration, second.mediaGeneration)
        XCTAssertLessThan(first.operationGeneration, second.operationGeneration)
        XCTAssertFalse(state.seekRestarted(first))
        XCTAssertFalse(state.seekSubmitted(first, succeeded: false))
        XCTAssertFalse(state.invalidateCache(for: first))
        XCTAssertNil(state.cacheToken)
        XCTAssertFalse(state.acceptsCache(beforeSeek))

        XCTAssertTrue(state.seekSubmitted(second, succeeded: true))
        XCTAssertFalse(state.seekStarted(first))
        XCTAssertFalse(state.seekRestarted(second))
        XCTAssertTrue(state.seekStarted(second))
        XCTAssertTrue(state.seekRestarted(second))
        let fresh = try XCTUnwrap(state.cacheToken)
        XCTAssertGreaterThan(fresh.revision, beforeSeek.revision)
        XCTAssertTrue(state.acceptsCache(fresh))
        XCTAssertTrue(state.invalidateCache(for: second))
        XCTAssertFalse(state.acceptsCache(fresh))
        let rejectedSeek = try XCTUnwrap(state.begin(.seek(.absolute(75))))
        XCTAssertTrue(state.seekSubmitted(rejectedSeek, succeeded: false))
        XCTAssertNotNil(state.cacheToken)
        XCTAssertFalse(state.acceptsCache(fresh))
    }

    func testRefreshBudgetBackoffAndSameRepresentationEligibility() {
        for count in 0...3 {
            for limit in 0...3 {
                for isLoading in [false, true] {
                    XCTAssertEqual(Refresh.hasPlayURLBudget(attemptCount: count, limit: limit, isLoading: isLoading),
                        count < limit && !isLoading)
                }
            }
        }
        let retryAt = now.addingTimeInterval(12)
        for (attempt, loading, current, unavailable, time, allowed) in [
            (0, false, true, false, retryAt, true),
            (1, false, true, false, retryAt, true),
            (2, false, true, false, retryAt, false),
            (0, true, true, false, retryAt, false),
            (0, false, false, false, retryAt, false),
            (0, false, true, true, retryAt, false),
            (0, false, true, false, now, false)
        ] {
            XCTAssertEqual(Refresh.canStartPlayURLRefresh(attemptCount: attempt, isLoading: loading,
                isCurrent: current, isNetworkUnavailable: unavailable, retryNotBefore: retryAt, now: time), allowed)
        }
        let reason = HLSBridgeFailureReason(layer: .stream, category: .openFailureUnknownTrack,
            statusCode: nil, urlHost: nil, rangeDescription: nil, underlyingDescription: nil)
        func permitsRoute(spent: Bool = false, automatic: Bool = true, presented: Bool = false,
                          reason: HLSBridgeFailureReason? = reason) -> Bool {
            VideoDetailPlaybackRecoveryCoordinator.allowsSameRepresentationRouteRetry(
                reason: reason, hasAttemptedBefore: spent, usesAutomaticCDNSelection: automatic,
                isVideoMode: true, isOffline: false, isLiveStream: false, isMPVEngine: true,
                hasPresentedPlayback: presented)
        }
        XCTAssertTrue(permitsRoute())
        XCTAssertFalse(permitsRoute(spent: true))
        XCTAssertFalse(permitsRoute(automatic: false))
        XCTAssertFalse(permitsRoute(presented: true))
        XCTAssertFalse(permitsRoute(reason: nil))
        XCTAssertFalse(VideoDetailPlaybackRecoveryCoordinator.shouldRefreshCDN(for: reason))
    }

    func testProactiveCDNProbeCooldownAndLeaseEligibilityMatchesIOS() {
        let last = now.addingTimeInterval(-600)
        XCTAssertTrue(Refresh.canStartCDNPressureProbe(usesAutomaticCDN: true, isNetworkUnavailable: false,
            last: last, now: now))
        XCTAssertFalse(Refresh.canStartCDNPressureProbe(usesAutomaticCDN: true, isNetworkUnavailable: false,
            last: last, now: now.addingTimeInterval(-1)))
        XCTAssertFalse(Refresh.canStartCDNPressureProbe(usesAutomaticCDN: false, isNetworkUnavailable: false,
            last: nil, now: now))
        XCTAssertFalse(Refresh.canStartCDNPressureProbe(usesAutomaticCDN: true, isNetworkUnavailable: true,
            last: nil, now: now))
        for running in [false, true] {
            for realProbe in [false, true] {
                for lease in [false, true] {
                    XCTAssertEqual(Refresh.canStartCDNProbe(isRunning: running, runningUsesPlaybackURLs: realProbe,
                        hasPlaybackURLs: lease), !running || (!realProbe && lease))
                    for verified in [false, true] {
                        for degraded in [false, true] {
                            for due in [false, true] {
                                XCTAssertEqual(Refresh.canProbeAfterFirstFrame(usesAutomaticCDN: true,
                                    hasPlaybackURLs: lease, hasVerifiedHint: verified, isHintDegraded: degraded,
                                    isRefreshDue: due), lease && (!verified || degraded || due))
                            }
                        }
                    }
                }
            }
        }
    }

    func testWBIRefreshMatchesIOSEpochAndCooldown() {
        XCTAssertTrue(SharedWBIRefreshPolicy.isRiskControlError(BiliAPIError.api(code: -352, message: nil)))
        XCTAssertFalse(SharedWBIRefreshPolicy.isRiskControlError(BiliAPIError.api(code: -351, message: nil)))
        XCTAssertFalse(SharedWBIRefreshPolicy.isRiskControlError(CancellationError()))
        for epoch: UInt64 in 1...3 {
            for lastRefresh in [nil, now, now.addingTimeInterval(-4), now.addingTimeInterval(-5)] {
                let coolingDown = epoch == 2 && (lastRefresh.map { now.timeIntervalSince($0) < 5 } ?? false)
                XCTAssertEqual(SharedWBIRefreshPolicy.isCoolingDown(
                    epoch: epoch, lastEpoch: 2, lastRefresh: lastRefresh, now: now), coolingDown)
                XCTAssertEqual(SharedWBIRefreshPolicy.canRefresh(
                    epoch: epoch, lastEpoch: 2, lastRefresh: lastRefresh, now: now), epoch >= 2 && !coolingDown)
            }
        }
    }
}
