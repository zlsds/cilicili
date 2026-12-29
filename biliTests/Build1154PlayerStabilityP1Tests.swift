import AVFoundation
import Foundation
import UIKit
import XCTest
import os

@testable import bili

final class Build1154PlayerStabilityP1Tests: XCTestCase {

    // MARK: - P1-1: HLS Live Server Unique Consumer & Pending Task-ID Fence

    private final class MockHLSBridge: HLSBridgeCacheValue, @unchecked Sendable {
        let id: UUID
        private let lock = NSLock()
        private var alive: Bool
        private var _stopCount = 0
        private var _metricsID: String?
        private var _headers: [String: String] = [:]
        private var _remoteFailureHandler: (@Sendable (String) -> Void)?

        init(id: UUID = UUID(), alive: Bool = true) {
            self.id = id
            self.alive = alive
        }

        nonisolated var isServerAlive: Bool {
            lock.withLock { alive }
        }

        nonisolated var stopCount: Int {
            lock.withLock { _stopCount }
        }

        nonisolated var metricsID: String? {
            lock.withLock { _metricsID }
        }

        nonisolated var headers: [String: String] {
            lock.withLock { _headers }
        }

        nonisolated func updateMetricsID(_ metricsID: String?) {
            lock.withLock { _metricsID = metricsID }
        }

        nonisolated func updateHeaders(_ headers: [String: String]) {
            lock.withLock { _headers = headers }
        }

        nonisolated func updateRemoteFailureHandler(_ handler: (@Sendable (String) -> Void)?) {
            lock.withLock { _remoteFailureHandler = handler }
        }

        nonisolated func triggerRemoteFailure(_ reason: String) {
            let handler = lock.withLock { _remoteFailureHandler }
            handler?(reason)
        }

        nonisolated func stop() {
            lock.withLock {
                alive = false
                _stopCount += 1
            }
        }
    }

    private final class AsyncGate: @unchecked Sendable {
        private let lock = NSLock()
        private var opened = false
        private var continuations: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            await withCheckedContinuation { continuation in
                lock.lock()
                if opened {
                    lock.unlock()
                    continuation.resume()
                } else {
                    continuations.append(continuation)
                    lock.unlock()
                }
            }
        }

        func open() {
            lock.lock()
            opened = true
            let pending = continuations
            continuations.removeAll()
            lock.unlock()
            pending.forEach { $0.resume() }
        }
    }

    private final class AtomicCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func increment() -> Int {
            lock.withLock {
                value += 1
                return value
            }
        }
        var current: Int { lock.withLock { value } }
    }

    private final class AtomicRecorder<Element: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [Element] = []
        func append(_ item: Element) {
            lock.withLock { items.append(item) }
        }
        var snapshot: [Element] { lock.withLock { items } }
    }

    func testHLSBridgeInstanceCacheConcurrentForegroundCallersGetDistinctBridges() async throws {
        let cache = HLSBridgeInstanceCache<MockHLSBridge>()
        let firstStarted = AsyncGate()
        let releaseBuilds = AsyncGate()
        let buildCounter = AtomicCounter()

        let taskA = Task {
            try await cache.cachedOrBuild(for: "video-key", storesForReuse: false) {
                let index = buildCounter.increment()
                if index == 1 { firstStarted.open() }
                await releaseBuilds.wait()
                return MockHLSBridge()
            }
        }
        await firstStarted.wait()

        let taskB = Task {
            try await cache.cachedOrBuild(for: "video-key", storesForReuse: false) {
                _ = buildCounter.increment()
                return MockHLSBridge()
            }
        }

        // Foreground caller B must NOT block on or share caller A's live server.
        let resultB = try await taskB.value
        XCTAssertEqual(resultB.state, .miss)

        releaseBuilds.open()
        let resultA = try await taskA.value
        XCTAssertEqual(resultA.state, .miss)

        XCTAssertNotEqual(resultA.bridge.id, resultB.bridge.id)
        XCTAssertEqual(buildCounter.current, 2)

        // Stopping stale foreground bridge A must leave live foreground bridge B untouched.
        resultA.bridge.stop()
        XCTAssertFalse(resultA.bridge.isServerAlive)
        XCTAssertTrue(resultB.bridge.isServerAlive)
    }

    func testHLSBridgeInstanceCacheInFlightPrebuildClaimedByAtMostOneForegroundCaller() async throws {
        let cache = HLSBridgeInstanceCache<MockHLSBridge>()
        let prebuildStarted = AsyncGate()
        let releasePrebuild = AsyncGate()
        let prebuiltBridge = MockHLSBridge()
        let buildCounter = AtomicCounter()

        let prebuildTask = Task {
            try await cache.cachedOrBuild(for: "prebuild-key", storesForReuse: true) {
                _ = buildCounter.increment()
                prebuildStarted.open()
                await releasePrebuild.wait()
                return prebuiltBridge
            }
        }
        await prebuildStarted.wait()

        // First foreground caller atomically claims the in-flight prebuild.
        let foreground1 = Task {
            try await cache.cachedOrBuild(for: "prebuild-key", storesForReuse: false) {
                _ = buildCounter.increment()
                return MockHLSBridge()
            }
        }

        // Wait until the pending entry has been atomically claimed out of `pendingBuilds`.
        var claimed = false
        for _ in 0..<50 {
            if await !cache.debugHasPendingBuild(for: "prebuild-key") {
                claimed = true
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(claimed, "First foreground caller must atomically claim the in-flight prebuild")

        // Second foreground caller must build its own independent bridge immediately.
        let result2 = try await cache.cachedOrBuild(for: "prebuild-key", storesForReuse: false) {
            _ = buildCounter.increment()
            return MockHLSBridge()
        }
        XCTAssertEqual(result2.state, .miss)
        XCTAssertNotEqual(result2.bridge.id, prebuiltBridge.id)

        releasePrebuild.open()
        let result1 = try await foreground1.value
        _ = try await prebuildTask.value

        XCTAssertEqual(result1.state, .pending)
        XCTAssertEqual(result1.bridge.id, prebuiltBridge.id)
        XCTAssertNotEqual(result1.bridge.id, result2.bridge.id)
        XCTAssertEqual(buildCounter.current, 2)

        // Claimed bridge must NOT be re-inserted into memory cache after prebuild completes.
        let hasCached = await cache.debugHasCachedBridge(for: "prebuild-key")
        XCTAssertFalse(hasCached)
    }

    func testHLSBridgeInstanceCacheLatePrebuildResumeNeverOverwritesForegroundOwnerHandler() async throws {
        let cache = HLSBridgeInstanceCache<MockHLSBridge>()
        let prebuildStarted = AsyncGate()
        let releasePrebuild = AsyncGate()
        let foregroundInstalledOwner = AsyncGate()
        let prebuiltBridge = MockHLSBridge()

        let receivedFailures = AtomicRecorder<String>()

        let prebuildTask = Task { () -> (bridge: MockHLSBridge, state: HLSBridgeInstanceCache<MockHLSBridge>.State, ownsLiveBridge: Bool) in
            let result = try await cache.cachedOrBuild(for: "handoff-key", storesForReuse: true) {
                prebuildStarted.open()
                await releasePrebuild.wait()
                return prebuiltBridge
            }
            // Force deterministic ordering: prebuild resumes its post-cache hook ONLY AFTER
            // foreground consumer F has already claimed the bridge and installed F's handler.
            await foregroundInstalledOwner.wait()
            HLSBridgeInstanceCache<MockHLSBridge>.configureOwnerIfNeeded(
                ownsLiveBridge: result.ownsLiveBridge,
                storesForReuse: true
            ) {
                result.bridge.updateMetricsID("prebuild-stale")
                result.bridge.updateHeaders(["X-Owner": "prebuild"])
                result.bridge.updateRemoteFailureHandler(nil)
            }
            return result
        }
        await prebuildStarted.wait()

        let foregroundTask = Task { () -> (bridge: MockHLSBridge, state: HLSBridgeInstanceCache<MockHLSBridge>.State, ownsLiveBridge: Bool) in
            let result = try await cache.cachedOrBuild(for: "handoff-key", storesForReuse: false) {
                XCTFail("Foreground caller F must claim the in-flight prebuild instead of rebuilding")
                return MockHLSBridge()
            }
            HLSBridgeInstanceCache<MockHLSBridge>.configureOwnerIfNeeded(
                ownsLiveBridge: result.ownsLiveBridge,
                storesForReuse: false
            ) {
                result.bridge.updateMetricsID("foreground-F")
                result.bridge.updateHeaders(["X-Owner": "foreground-F"])
                result.bridge.updateRemoteFailureHandler { reason in
                    receivedFailures.append(reason)
                }
            }
            foregroundInstalledOwner.open()
            return result
        }

        // Wait until foreground F atomically claimed the in-flight prebuild.
        var claimed = false
        for _ in 0..<50 {
            if await !cache.debugHasPendingBuild(for: "handoff-key") {
                claimed = true
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(claimed, "Foreground caller F must atomically claim the in-flight prebuild")

        releasePrebuild.open()
        let foregroundResult = try await foregroundTask.value
        let prebuildResult = try await prebuildTask.value

        XCTAssertEqual(foregroundResult.state, .pending)
        XCTAssertTrue(foregroundResult.ownsLiveBridge)
        XCTAssertFalse(prebuildResult.ownsLiveBridge)
        XCTAssertEqual(foregroundResult.bridge.id, prebuiltBridge.id)
        XCTAssertEqual(prebuiltBridge.metricsID, "foreground-F")
        XCTAssertEqual(prebuiltBridge.headers, ["X-Owner": "foreground-F"])

        prebuiltBridge.triggerRemoteFailure("remote-timeout")
        XCTAssertEqual(receivedFailures.snapshot, ["remote-timeout"])
    }

    func testHLSBridgeInstanceCacheDeadPrebuiltAndClaimedBridgesAreStoppedAndRebuilt() async throws {
        let cache = HLSBridgeInstanceCache<MockHLSBridge>()

        // 1. Prebuilt cached bridge dies before foreground claim -> stop() + rebuild.
        let deadCached = MockHLSBridge(alive: true)
        _ = try await cache.cachedOrBuild(for: "dead-cached", storesForReuse: true) { deadCached }
        deadCached.stop()
        let liveReplacement = MockHLSBridge(alive: true)
        let res1 = try await cache.cachedOrBuild(for: "dead-cached", storesForReuse: false) { liveReplacement }
        XCTAssertEqual(res1.state, .miss)
        XCTAssertEqual(res1.bridge.id, liveReplacement.id)
        XCTAssertGreaterThanOrEqual(deadCached.stopCount, 2)

        // 2. In-flight prebuild finishes already dead while foreground waits -> stop() + rebuild.
        let started = AsyncGate()
        let release = AsyncGate()
        let deadInFlight = MockHLSBridge(alive: false)
        let prebuildTask = Task {
            try await cache.cachedOrBuild(for: "dead-inflight", storesForReuse: true) {
                started.open()
                await release.wait()
                return deadInFlight
            }
        }
        await started.wait()
        let freshAfterDead = MockHLSBridge(alive: true)
        let foregroundTask = Task {
            try await cache.cachedOrBuild(for: "dead-inflight", storesForReuse: false) {
                freshAfterDead
            }
        }
        for _ in 0..<50 {
            if await !cache.debugHasPendingBuild(for: "dead-inflight") { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        release.open()
        let res2 = try await foregroundTask.value
        _ = try await prebuildTask.value
        XCTAssertEqual(res2.state, .miss)
        XCTAssertEqual(res2.bridge.id, freshAfterDead.id)
        XCTAssertGreaterThanOrEqual(deadInFlight.stopCount, 1)
    }

    #if DEBUG
    func testCurrentRoutePlanWaiterRetriesExactRetiredScopedProducerOnce() async throws {
        let cache=HLSRoutePlanCacheStore<String>(pendingJoinTimeoutNanoseconds:2_000_000_000)
        let live=OSAllocatedUnfairLock(initialState:true),started=AsyncGate(),release=AsyncGate(),joined=AsyncGate()
        await cache.debugSetScopedPendingJoin{joined.open()}
        let old=Task{
            try await ReferenceStandbyNetworkAuthorization.$current.withValue({live.withLockUnchecked{$0}}){
                try await cache.cachedOrBuild(for:"scope-plan"){
                    started.open();await release.wait();try ReferenceStandbyNetworkAuthorization.check();return "old"
                }
            }
        }
        await started.wait()
        let builds=OSAllocatedUnfairLock(initialState:0)
        let current=Task{try await cache.cachedOrBuild(for:"scope-plan"){
            builds.withLockUnchecked{$0+=1};return "current"
        }}
        await joined.wait();live.withLockUnchecked{$0=false};release.open()
        do{_ = try await old.value;XCTFail("retired scoped producer returned plan")}catch{}
        let result=try await current.value
        XCTAssertEqual(result.plan,"current");XCTAssertEqual(builds.withLockUnchecked{$0},1)
    }
    func testCurrentRangeWaiterRetriesExactRetiredScopedProducerOnce() async throws {
        let cache=VideoRangeCache(rootURL:FileManager.default.temporaryDirectory.appendingPathComponent("standby-range-"+UUID().uuidString))
        let url=try XCTUnwrap(URL(string:"https://fixture.invalid/scope-range")),range=HTTPByteRange(start:0,endInclusive:1)
        let live=OSAllocatedUnfairLock(initialState:true),started=AsyncGate(),release=AsyncGate(),joined=AsyncGate()
        await cache.debugSetScopedPendingJoin{joined.open()}
        await cache._setBeforeFinishBufferedFetchHookForTesting{
            started.open();await release.wait()
        }
        let old=Task{
            try await ReferenceStandbyNetworkAuthorization.$current.withValue({live.withLockUnchecked{$0}}){
                try await cache.cachedOrFetchWithSource(url:url,range:range){
                    // Actual loader already succeeded; retirement arrives
                    // while shared publication callback is held.
                    Data([1,1])
                }
            }
        }
        await started.wait()
        let builds=OSAllocatedUnfairLock(initialState:0)
        let current=Task{try await cache.cachedOrFetchWithSource(url:url,range:range){
            builds.withLockUnchecked{$0+=1};return Data([2,2])
        }}
        await joined.wait();live.withLockUnchecked{$0=false};release.open()
        do{_ = try await old.value;XCTFail("retired scoped producer returned data")}catch{}
        let result=try await current.value
        XCTAssertEqual(result.data,Data([2,2]));XCTAssertEqual(builds.withLockUnchecked{$0},1)
        let cached=await cache.data(url:url,range:range)
        XCTAssertEqual(cached,Data([2,2]))
        await cache.clear()
    }
    func testScopedExternalFinishAfterRetirementCannotPublishOrWriteAndOrdinaryCanReadmit() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("standby-external-"+UUID().uuidString)
        let cache=VideoRangeCache(rootURL:root),live=OSAllocatedUnfairLock(initialState:true)
        let url=try XCTUnwrap(URL(string:"https://fixture.invalid/old-stream")),alias=try XCTUnwrap(URL(string:"https://fixture.invalid/alias-stream"))
        let range=HTTPByteRange(start:0,endInclusive:1),oldBytes=Data([1,1]),newBytes=Data([2,2])
        let admission=await ReferenceStandbyNetworkAuthorization.$current.withValue({live.withLockUnchecked{$0}}){
            await cache.captureAdmissionReceipt(for:[url,alias])
        }
        // The request scope comes from its actual captured receipt, even
        // when the external token is created/finished outside TaskLocal.
        let reservation=try await cache.reserveExternalFetch(url:url,range:range,maxCacheBytes:4,admission:admission)
        guard case .reserved(let token)=reservation else{return XCTFail("Expected scoped producer")}
        let ordinary=await cache.reserveExternalFetch(url:url,range:range,maxCacheBytes:4)
        guard case .pending(let waiter)=ordinary else{return XCTFail("Current ordinary consumer joins exact in-flight")}
        live.withLockUnchecked{$0=false}
        let accepted=await cache.finishExternalFetch(token,data:oldBytes,aliasURL:alias,aliasAdmission:admission)
        XCTAssertFalse(accepted)
        do{_ = try await waiter.value;XCTFail("Retired external data reached current waiter")}catch is CancellationError{}
        let stalePrimary=await cache.data(url:url,range:range),staleAlias=await cache.data(url:alias,range:range)
        XCTAssertNil(stalePrimary);XCTAssertNil(staleAlias)
        await cache.waitForPendingDiskWrites()
        let files=(try? FileManager.default.contentsOfDirectory(at:root,includingPropertiesForKeys:nil)) ?? []
        XCTAssertTrue(files.isEmpty)
        let retry=await cache.reserveExternalFetch(url:url,range:range,maxCacheBytes:4)
        guard case .reserved(let current)=retry else{return XCTFail("Retired token did not release exact slot")}
        let acceptedCurrent=await cache.finishExternalFetch(current,data:newBytes)
        XCTAssertTrue(acceptedCurrent)
        let result=await cache.data(url:url,range:range);XCTAssertEqual(result,newBytes)
        let aliasResult=await cache.data(url:alias,range:range);XCTAssertNil(aliasResult)
        await cache.clear()
    }
    func testScopedExternalLiveWaiterDeliversOnlyLiveBytesWithoutLegacyHotDiskAlias() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("standby-live-external-"+UUID().uuidString)
        let cache=VideoRangeCache(rootURL:root),live=OSAllocatedUnfairLock(initialState:true)
        let url=try XCTUnwrap(URL(string:"https://fixture.invalid/live")),alias=try XCTUnwrap(URL(string:"https://fixture.invalid/distinct"))
        let range=HTTPByteRange(start:0,endInclusive:1),bytes=Data([4,5])
        let admission=await ReferenceStandbyNetworkAuthorization.$current.withValue({live.withLockUnchecked{$0}}){
            await cache.captureAdmissionReceipt(for:[url,alias])
        }
        let reservation=try await cache.reserveExternalFetch(url:url,range:range,maxCacheBytes:4,admission:admission)
        guard case .reserved(let token)=reservation else{return XCTFail("Expected scoped producer")}
        let pending=try await cache.reserveExternalFetch(url:url,range:range,maxCacheBytes:4,admission:admission)
        guard case .pending(let waiter)=pending else{return XCTFail("Expected scoped waiter")}
        let accepted=await cache.finishExternalFetch(token,data:bytes,aliasURL:alias,aliasAdmission:admission)
        XCTAssertTrue(accepted,"Valid scoped completion may deliver to current waiters")
        let received=try await waiter.value;XCTAssertEqual(received,bytes)
        let primary=await cache.data(url:url,range:range),other=await cache.data(url:alias,range:range)
        XCTAssertNil(primary);XCTAssertNil(other)
        await cache.waitForPendingDiskWrites()
        let files=(try? FileManager.default.contentsOfDirectory(at:root,includingPropertiesForKeys:nil)) ?? []
        XCTAssertTrue(files.isEmpty,"Scoped producer never enters legacy hot/disk alias cache")
        live.withLockUnchecked{$0=false}
        do{_ = try await waiter.value;XCTFail("Already published bytes resurrected a retired scope")}catch is CancellationError{}
        await cache.clear()
    }
    func testOrdinaryBufferedJoinCannotAliasPersistLiveScopedExternalBytes() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("standby-transitive-"+UUID().uuidString)
        let cache=VideoRangeCache(rootURL:root),live=OSAllocatedUnfairLock(initialState:true)
        let url=try XCTUnwrap(URL(string:"https://fixture.invalid/transitive")),range=HTTPByteRange(start:0,endInclusive:1)
        let admission=await ReferenceStandbyNetworkAuthorization.$current.withValue({live.withLockUnchecked{$0}}){
            await cache.captureAdmissionReceipt(for:url)
        }
        let reservation=try await cache.reserveExternalFetch(url:url,range:range,maxCacheBytes:4,admission:admission)
        guard case .reserved(let token)=reservation else{return XCTFail("Expected scoped external producer")}
        let joined=AsyncGate(),loads=OSAllocatedUnfairLock(initialState:0)
        await cache.debugSetScopedPendingJoin{joined.open()}
        let ordinary=Task{
            try await cache.cachedOrFetchWithSource(url:url,range:range){
                loads.withLockUnchecked{$0+=1};return Data([9,9])
            }
        }
        await joined.wait()
        let accepted=await cache.finishExternalFetch(token,data:Data([7,8]))
        XCTAssertTrue(accepted)
        let result=try await ordinary.value
        XCTAssertEqual(result.source,.pending);XCTAssertEqual(result.data,Data([7,8]))
        XCTAssertFalse(result.allowsLegacyCachePublication,"Current ordinary waiter cannot turn scoped bytes into an alias write")
        live.withLockUnchecked{$0=false}
        let cached=await cache.data(url:url,range:range);XCTAssertNil(cached)
        XCTAssertEqual(loads.withLockUnchecked{$0},0)
        await cache.clear()
    }
    func testCapturedUnreservedScopedReceiptNeverPersistsEvenOutsideTaskLocal() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("standby-unreserved-"+UUID().uuidString)
        let cache=VideoRangeCache(rootURL:root),live=OSAllocatedUnfairLock(initialState:true)
        let url=try XCTUnwrap(URL(string:"https://fixture.invalid/unreserved")),range=HTTPByteRange(start:0,endInclusive:1)
        let admission=await ReferenceStandbyNetworkAuthorization.$current.withValue({live.withLockUnchecked{$0}}){
            await cache.captureAdmissionReceipt(for:url)
        }
        let valid=await cache.store(Data([1,1]),url:url,range:range,admission:admission)
        XCTAssertFalse(valid,"Scoped unreserved transfer is deliberately not a persistent store")
        live.withLockUnchecked{$0=false}
        let retired=await cache.store(Data([2,2]),url:url,range:range,admission:admission)
        XCTAssertFalse(retired)
        do {
            _ = try await cache.reserveExternalFetch(url:url,range:range,maxCacheBytes:0,admission:admission)
            XCTFail("Revoked scope cannot receive unreserved network permission")
        }catch is CancellationError{}
        let before=await cache.data(url:url,range:range);XCTAssertNil(before)
        await cache.waitForPendingDiskWrites()
        let files=(try? FileManager.default.contentsOfDirectory(at:root,includingPropertiesForKeys:nil)) ?? []
        XCTAssertTrue(files.isEmpty)
        let ordinary=await cache.captureAdmissionReceipt(for:url)
        let accepted=await cache.store(Data([3,3]),url:url,range:range,admission:ordinary)
        XCTAssertTrue(accepted)
        let after=await cache.data(url:url,range:range);XCTAssertEqual(after,Data([3,3]))
        await cache.clear()
    }
    #endif
    func testHLSRoutePlanCacheStaleBuildDoesNotClearNewerPendingBuild() async throws {
        let cache = HLSRoutePlanCacheStore<String>(pendingJoinTimeoutNanoseconds: 500_000_000)
        let staleStarted = AsyncGate()
        let releaseStale = AsyncGate()
        let newerStarted = AsyncGate()
        let releaseNewer = AsyncGate()

        let staleTask = Task {
            try await cache.cachedOrBuild(for: "plan-key") {
                staleStarted.open()
                await releaseStale.wait()
                return "stale-plan"
            }
        }
        await staleStarted.wait()

        // Invalidate the stale build and install a newer pending build for the same key.
        await cache.removeAll()

        let newerTask = Task {
            try await cache.cachedOrBuild(for: "plan-key") {
                newerStarted.open()
                await releaseNewer.wait()
                return "newer-plan"
            }
        }
        await newerStarted.wait()

        // Complete the stale build while the newer build is still in flight.
        releaseStale.open()
        _ = try await staleTask.value

        // The newer pending entry must remain intact until the newer build itself finishes.
        let newerStillPending = await cache.debugHasPendingBuild(for: "plan-key")
        XCTAssertTrue(newerStillPending, "Stale build completion must never clear a newer pendingBuilds entry")

        // A waiter joining now must join the newer build (not start a duplicate).
        let waiterTask = Task {
            try await cache.cachedOrBuild(for: "plan-key") {
                XCTFail("Waiter must join the active newer pending build")
                return "duplicate"
            }
        }
        try await Task.sleep(for: .milliseconds(20))
        releaseNewer.open()

        let newerResult = try await newerTask.value
        let waiterResult = try await waiterTask.value
        XCTAssertEqual(newerResult.plan, "newer-plan")
        XCTAssertEqual(waiterResult.plan, "newer-plan")
        XCTAssertEqual(waiterResult.state, .pending)
    }

    // MARK: - P1-2: MPV Local Audio Pending Seek Coalescing & Safe Retirement

    private func makeAudioStream(primary: String, backups: [String]) throws -> DASHStream {
        let backupJSON = backups.map { "\"\($0)\"" }.joined(separator: ",")
        let json = """
        {"id":30280,"baseUrl":"\(primary)","backupUrl":[\(backupJSON)],"bandwidth":128000,"codecs":"mp4a.40.2"}
        """
        return try JSONDecoder().decode(DASHStream.self, from: Data(json.utf8))
    }

    func testSharedAudioStartupClearAbortIntentRetiresToConstrainedRawFallback() throws {
        let primaryRaw = "https://upos-sz-mirrorcos.bilivideo.com/audio-primary.m4s"
        let backupRaw = "https://upos-sz-mirrorali.bilivideo.com/audio-backup.m4s"
        let primaryURL = try XCTUnwrap(URL(string: primaryRaw))
        let backupURL = try XCTUnwrap(URL(string: backupRaw))
        let stream = try makeAudioStream(primary: primaryRaw, backups: [backupRaw])
        let tokenURL = try XCTUnwrap(URL(string: "http://127.0.0.1:42001/mpv-audio/token-1"))

        let sourceScope = PlaybackSourceContextScope(accountScope: "acct-1", networkGeneration: 1)
        let relayScope = MPVStableVideoRangeRelayScope(
            sessionID: "BV1test-7",
            accountScope: "acct-1",
            representationID: "audio-30280",
            approvedURLs: [primaryURL],
            isAutomaticSelection: true)
        let owner = MPVAudioRelayBindingExperiment.Owner(
            attempt: .mobile(7),
            seekEpoch: 0,
            mediaBVID: "BV1test",
            cid: 1001,
            sourceScope: sourceScope,
            relayScope: relayScope,
            selectedAudio: stream,
            reusableUntil: Date().addingTimeInterval(600))
        let receipt = SharedAudioAttemptReceipt(admitted: [primaryURL, backupURL])

        var state = SharedAudioStartupState()
        let loadTime = DispatchTime(uptimeNanoseconds: 20_000_000_000)
        state.begin(
            mediaURL: "http://127.0.0.1:42001/video",
            primary: nil,
            deferred: primaryRaw,
            fallback: [backupRaw],
            outerBudget: 6.7,
            isPrimary: true,
            receipt: receipt)
        state.loadStart = loadTime

        XCTAssertEqual(state.reduce(.fileLoaded(selected: false, now: loadTime + 0.2)), .attachDeferred(primaryRaw))
        let submitEffect = state.beginExperimentalRelay(
            owner: owner,
            current: owner,
            token: tokenURL,
            now: loadTime + 0.2,
            enabled: true,
            authorizesAudioToken: { url, current in url == tokenURL && current == owner })
        guard case .submitLocal(let admittedToken, let cmdID) = submitEffect else {
            return XCTFail("Expected .submitLocal, got \(submitEffect)")
        }
        XCTAssertEqual(admittedToken, tokenURL)
        XCTAssertEqual(state.experimentalRelayCommandID, cmdID)
        XCTAssertTrue(state.hasInFlightExperimentalRelay)

        let ackWait = state.reduceExperimentalRelay(
            .submit(status: 0), id: cmdID, now: loadTime + 0.21, current: owner, mediaMatches: true)
        XCTAssertEqual(ackWait, .wait)

        // Seek event arrives while local audio is unaccepted -> clearAbortIntent MUST return `.rebuildInconclusive`.
        let retirement = state.clearAbortIntent()
        XCTAssertEqual(retirement, .rebuildInconclusive)

        // Compute raw fallback plan preserving original hard deadline.
        let originalDeadline = try XCTUnwrap(state.experimentalOriginalDeadline)
        let retireTime = loadTime + 1.0
        let fallbackPlan = try XCTUnwrap(state.experimentalRawFallbackPlan(now: retireTime))
        XCTAssertEqual(fallbackPlan.primaryRawURL, primaryRaw)
        XCTAssertEqual(fallbackPlan.fallbackRawURLs, [backupRaw])
        XCTAssertEqual(fallbackPlan.deadline, originalDeadline)
        XCTAssertEqual(fallbackPlan.remainingBudgetSeconds, 5.7, accuracy: 0.01)

        // Actual whole-handle retirement fence: calling without retiring prior handle MUST fail closed.
        XCTAssertFalse(
            state.beginConstrainedExperimentalRawFallback(
                mediaURL: "http://127.0.0.1:42001/video",
                plan: fallbackPlan,
                retiredPriorHandle: false,
                now: retireTime),
            "Constrained raw fallback must refuse to arm on an unretired native handle")
        XCTAssertTrue(state.hasInFlightExperimentalRelay, "Failed retirement transition must not clear latched local relay")

        // Transitioning after actual handle destruction preserves deadline and forbids a second local trial.
        XCTAssertTrue(
            state.beginConstrainedExperimentalRawFallback(
                mediaURL: "http://127.0.0.1:42001/video",
                plan: fallbackPlan,
                retiredPriorHandle: true,
                now: retireTime))
        XCTAssertTrue(state.active)
        XCTAssertNil(state.experimentalRelayCommandID)
        XCTAssertEqual(state.experimentalOriginalDeadline, originalDeadline)
        XCTAssertEqual(state.reduce(.fileLoaded(selected: false, now: retireTime + 0.1)), .attachDeferred(primaryRaw))
        let secondLocal = state.beginExperimentalRelay(
            owner: owner,
            current: owner,
            token: tokenURL,
            now: retireTime + 0.1,
            enabled: true,
            authorizesAudioToken: { _, _ in true })
        XCTAssertEqual(secondLocal, .ignore, "Constrained raw fallback must never start a second local trial")

        // Expired original ceiling must not produce a fallback plan.
        XCTAssertNil(state.experimentalRawFallbackPlan(now: originalDeadline))
    }

    func testMPVPlaylistLoadEpochRejectsStaleFileLoadedBeforeConsumingDeferredRawAttach() throws {
        let primaryRaw = "https://upos-sz-mirrorcos.bilivideo.com/audio-primary.m4s"
        let backupRaw = "https://upos-sz-mirrorali.bilivideo.com/audio-backup.m4s"
        let mediaURL = "https://upos-sz-mirrorcos.bilivideo.com/video-v2.m4s"
        let oldMediaURL = "https://upos-sz-mirrorcos.bilivideo.com/video-v1.m4s"

        // Entry 1 loads on generation 7.
        var epoch = MPVPlaylistLoadEpochState()
        epoch.beginLoad(generation: 7, expectedPath: oldMediaURL)
        XCTAssertTrue(epoch.confirmExpectedEntryID(playlistCount: 1, firstEntryID: 1))
        XCTAssertTrue(epoch.handleStartFile(playlistEntryID: 1))
        XCTAssertTrue(epoch.matchesCurrentEntry(
            generation: 7, observedPath: oldMediaURL, playlistCount: 1, playingEntryID: 1))
        XCTAssertTrue(epoch.handleFileLoaded(
            observedPath: oldMediaURL, playlistCount: 1, playingEntryID: 1))

        // Replacement load queues entry 2 and arms constrained raw deferred audio.
        epoch.beginLoad(generation: 7, expectedPath: mediaURL, priorEntryIDHint: 1)
        XCTAssertTrue(epoch.confirmExpectedEntryID(playlistCount: 1, firstEntryID: 2))

        var startup = SharedAudioStartupState()
        let t0 = DispatchTime(uptimeNanoseconds: 60_000_000_000)
        let plan = SharedAudioStartupState.ExperimentalRawFallbackPlan(
            primaryRawURL: primaryRaw,
            fallbackRawURLs: [backupRaw],
            deadline: t0 + 5.0,
            remainingBudgetSeconds: 5.0)
        XCTAssertTrue(startup.beginConstrainedExperimentalRawFallback(
            mediaURL: mediaURL, plan: plan, retiredPriorHandle: true, now: t0))

        // Stale FILE_LOADED from superseded entry 1 (before START_FILE for entry 2) MUST be rejected.
        XCTAssertFalse(epoch.matchesCurrentEntry(
            generation: 7, observedPath: oldMediaURL, playlistCount: 1, playingEntryID: 1))
        XCTAssertFalse(epoch.matchesCurrentEntry(
            generation: 7, observedPath: mediaURL, playlistCount: 1, playingEntryID: 1))
        XCTAssertFalse(epoch.matchesCurrentEntry(
            generation: 7, observedPath: mediaURL, playlistCount: 1, playingEntryID: 2),
            "FILE_LOADED before matching START_FILE must be rejected")

        // Stale START_FILE(1) must also be rejected without clearing awaitingStartFile.
        XCTAssertFalse(epoch.handleStartFile(playlistEntryID: 1))

        // Matching START_FILE(2) activates entry 2, while wrong generation/path/entryID still fail.
        XCTAssertTrue(epoch.handleStartFile(playlistEntryID: 2))
        XCTAssertFalse(epoch.matchesCurrentEntry(
            generation: 6, observedPath: mediaURL, playlistCount: 1, playingEntryID: 2))
        XCTAssertFalse(epoch.matchesCurrentEntry(
            generation: 7, observedPath: oldMediaURL, playlistCount: 1, playingEntryID: 2))
        XCTAssertFalse(epoch.matchesCurrentEntry(
            generation: 7, observedPath: mediaURL, playlistCount: 2, playingEntryID: 2))

        // Exact matching FILE_LOADED for entry 2 passes fence and consumes deferred raw attach exactly once.
        XCTAssertTrue(epoch.matchesCurrentEntry(
            generation: 7, observedPath: mediaURL, playlistCount: 1, playingEntryID: 2))
        XCTAssertTrue(epoch.handleFileLoaded(
            observedPath: mediaURL, playlistCount: 1, playingEntryID: 2))
        XCTAssertEqual(startup.reduce(.fileLoaded(selected: false, now: t0 + 0.1)), .attachDeferred(primaryRaw))
    }

    func testMPVPositionCacheStateAdoptPendingSeekForReloadAndSeekCoalescingFence() {
        let seek1 = SharedPendingLocalAudioSeek(generation: 3, seekEpoch: 1, target: 12.5, keyframesOnly: true)
        let seek2 = SharedPendingLocalAudioSeek(generation: 3, seekEpoch: 2, target: 45.0, keyframesOnly: false)
        XCTAssertNotEqual(seek1, seek2)

        var cache = MPVPositionCacheState(generation: 3)
        cache.markFileLoaded(generation: 3)
        let epoch1 = cache.requestSeek(45.0)
        XCTAssertEqual(epoch1, 1)
        XCTAssertEqual(cache.requestedSeekTarget, 45.0)
        XCTAssertFalse(cache.restart(), "Unobserved pending seek must not clear on stray restart")

        // Adopting the matching seek for raw fallback reload marks it submitted and lets playbackRestart clear it.
        let applied1 = cache.selectReloadSeekTarget(currentGeneration: 3, deferredSeek: nil)
        XCTAssertEqual(applied1, MPVPositionCacheState.ReloadSeekSelection(seekEpoch: epoch1, target: 45.0))
        XCTAssertTrue(cache.adoptPendingSeekForReload(appliedEpoch: applied1?.seekEpoch, appliedTarget: applied1?.target))
        XCTAssertTrue(cache.isSeekSubmitted(epoch1))
        XCTAssertTrue(cache.restart())
        XCTAssertNil(cache.requestedSeekTarget)

        // A newer seek after reload still requires its own submission & observation.
        let epoch2 = cache.requestSeek(90.0)
        XCTAssertEqual(epoch2, 2)
        XCTAssertFalse(cache.isSeekSubmitted(epoch2))
        XCTAssertFalse(cache.restart())
    }

    func testMPVReloadSeekSelectionPrefersNewerSyncSeekAndDoesNotSwallowConcurrentSeek() {
        var cache = MPVPositionCacheState(generation: 5)
        cache.markFileLoaded(generation: 5)

        // 1. Older deferred local-audio seek (epoch 1) vs newer synchronous seek in positionCacheLock (epoch 2).
        let epoch1 = cache.requestSeek(18.0)
        let olderDeferred = SharedPendingLocalAudioSeek(
            generation: 5, seekEpoch: epoch1, target: 18.0, keyframesOnly: true)
        let epoch2 = cache.requestSeek(72.5)
        XCTAssertGreaterThan(epoch2, epoch1)

        let selected = cache.selectReloadSeekTarget(currentGeneration: 5, deferredSeek: olderDeferred)
        XCTAssertEqual(
            selected,
            MPVPositionCacheState.ReloadSeekSelection(seekEpoch: epoch2, target: 72.5),
            "Newer synchronous seek target in positionCacheLock must beat older deferred seek of same generation")

        // Stale generation deferred seek is ignored even with higher epoch number.
        let staleGenDeferred = SharedPendingLocalAudioSeek(
            generation: 4, seekEpoch: 999, target: 3.0, keyframesOnly: false)
        XCTAssertEqual(
            cache.selectReloadSeekTarget(currentGeneration: 5, deferredSeek: staleGenDeferred),
            MPVPositionCacheState.ReloadSeekSelection(seekEpoch: epoch2, target: 72.5))

        // 2. Concurrent newer seek (epoch 3) arrives while loadfile reload for epoch 2 is in flight.
        let epoch3 = cache.requestSeek(140.0)
        XCTAssertFalse(
            cache.adoptPendingSeekForReload(appliedEpoch: selected?.seekEpoch, appliedTarget: selected?.target),
            "adoptPendingSeekForReload must NOT adopt or swallow a newer concurrent seek")
        XCTAssertEqual(cache.seekGeneration, epoch3)
        XCTAssertEqual(cache.requestedSeekTarget, 140.0)
        XCTAssertFalse(cache.isSeekSubmitted(epoch3))
        XCTAssertFalse(cache.restart(), "Reload playbackRestart must not clear an unadopted newer seek")

        // 3. Reload with no captured seek (nil) must also never swallow a concurrent newly arrived seek.
        XCTAssertFalse(cache.adoptPendingSeekForReload(appliedEpoch: nil, appliedTarget: nil))
        XCTAssertEqual(cache.requestedSeekTarget, 140.0)

        // 4. Once epoch 3 itself is captured and adopted, restart clears it and stale deferred seek is ignored.
        XCTAssertTrue(cache.adoptPendingSeekForReload(appliedEpoch: epoch3, appliedTarget: 140.0))
        XCTAssertTrue(cache.isSeekSubmitted(epoch3))
        XCTAssertTrue(cache.restart())
        XCTAssertNil(cache.requestedSeekTarget)
        XCTAssertNil(cache.selectReloadSeekTarget(currentGeneration: 5, deferredSeek: olderDeferred))
    }

    // MARK: - P1-4: iOS SIDX Parser Complete Validation

    private func appendBE16(_ value: UInt16, to data: inout Data) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private func appendBE32(_ value: UInt32, to data: inout Data) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private func appendBE64(_ value: UInt64, to data: inout Data) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private func makeSIDXBox(
        version: UInt8,
        timescale: UInt32,
        ept: UInt64,
        firstOffset: UInt64,
        entries: [(typeAndSize: UInt32, duration: UInt32)],
        useExtendedSize: Bool = false,
        overrideDeclaredBoxSize: UInt64? = nil,
        overrideReferenceCount: UInt16? = nil
    ) -> Data {
        var body = Data()
        body.append(contentsOf: [version, 0, 0, 0])
        appendBE32(1, to: &body)  // reference_ID
        appendBE32(timescale, to: &body)
        if version == 0 {
            appendBE32(UInt32(ept), to: &body)
            appendBE32(UInt32(firstOffset), to: &body)
        } else {
            appendBE64(ept, to: &body)
            appendBE64(firstOffset, to: &body)
        }
        appendBE16(0, to: &body)  // reserved
        appendBE16(overrideReferenceCount ?? UInt16(entries.count), to: &body)
        for entry in entries {
            appendBE32(entry.typeAndSize, to: &body)
            appendBE32(entry.duration, to: &body)
            appendBE32(0, to: &body)
        }
        var box = Data()
        let headerLen: UInt64 = useExtendedSize ? 16 : 8
        let totalSize = overrideDeclaredBoxSize ?? (headerLen + UInt64(body.count))
        if useExtendedSize {
            appendBE32(1, to: &box)
            box.append(contentsOf: "sidx".utf8)
            appendBE64(totalSize, to: &box)
        } else {
            appendBE32(UInt32(totalSize), to: &box)
            box.append(contentsOf: "sidx".utf8)
        }
        box.append(body)
        return box
    }

    func testSIDXParserAddsPrecedingBoxOffsetAndSupportsExtended64BitBoxSize() throws {
        // 16-byte leading "free" box + v0 sidx box (size = 44 bytes with 1 entry).
        var payload = Data()
        appendBE32(16, to: &payload)
        payload.append(contentsOf: "free".utf8)
        payload.append(Data(repeating: 0, count: 8))
        let sidx = makeSIDXBox(
            version: 0, timescale: 1000, ept: 2000, firstOffset: 100,
            entries: [(typeAndSize: 500, duration: 3000), (typeAndSize: 700, duration: 4000)])
        payload.append(sidx)

        // Expected mediaOffset = sidxStartOffset(1000) + offset(16) + boxSize(56) + firstOffset(100) = 1172.
        let refs = try SIDXParser.parseReferences(from: payload, sidxStartOffset: 1000)
        XCTAssertEqual(refs.count, 2)
        XCTAssertEqual(refs[0].range, HTTPByteRange(start: 1172, endInclusive: 1671))
        XCTAssertEqual(refs[0].startTime, 2.0, accuracy: 0.0001)
        XCTAssertEqual(refs[1].range, HTTPByteRange(start: 1672, endInclusive: 2371))
        XCTAssertEqual(refs[1].startTime, 5.0, accuracy: 0.0001)

        // Extended 64-bit box size (size == 1) for v1 sidx.
        let extV1 = makeSIDXBox(
            version: 1, timescale: 90_000, ept: 90_000, firstOffset: 20,
            entries: [(typeAndSize: 1024, duration: 180_000)], useExtendedSize: true)
        let extRefs = try SIDXParser.parseReferences(from: extV1, sidxStartOffset: 500)
        XCTAssertEqual(extRefs.count, 1)
        // boxSize = 16 (ext header) + 4 + 8 + 16 + 4 + 12 = 60; mediaOffset = 500 + 0 + 60 + 20 = 580.
        XCTAssertEqual(extRefs[0].range, HTTPByteRange(start: 580, endInclusive: 1603))
        XCTAssertEqual(extRefs[0].duration, 2.0, accuracy: 0.0001)
    }

    func testSIDXParserRejectsUnsupportedVersionTruncationSubsegmentAndOverflows() {
        // Unsupported version 2 must throw.
        let badVersion = makeSIDXBox(
            version: 2, timescale: 1000, ept: 0, firstOffset: 0,
            entries: [(typeAndSize: 100, duration: 1000)])
        XCTAssertThrowsError(try SIDXParser.parseReferences(from: badVersion, sidxStartOffset: 0))

        // Truncated reference table (claims 3 references, only 1 inside box, even with trailing bytes after sidxEnd!).
        var truncatedWithTrailing = makeSIDXBox(
            version: 0, timescale: 1000, ept: 0, firstOffset: 0,
            entries: [(typeAndSize: 100, duration: 1000)],
            overrideReferenceCount: 3)
        // Append extra dummy bytes outside the sidx box to prove bounds use sidxEnd, not data.count!
        truncatedWithTrailing.append(Data(repeating: 0xAA, count: 64))
        XCTAssertThrowsError(try SIDXParser.parseReferences(from: truncatedWithTrailing, sidxStartOffset: 0))

        // Subsegment (hierarchical SIDX top bit set) must throw rather than silently miscalculate offsets.
        let hierarchical = makeSIDXBox(
            version: 0, timescale: 1000, ept: 0, firstOffset: 0,
            entries: [
                (typeAndSize: 500, duration: 1000),
                (typeAndSize: 0x8000_0000 | 250, duration: 1000),
                (typeAndSize: 700, duration: 1000),
            ])
        XCTAssertThrowsError(try SIDXParser.parseReferences(from: hierarchical, sidxStartOffset: 0))

        // Negative sidxStartOffset must throw.
        let validBox = makeSIDXBox(
            version: 0, timescale: 1000, ept: 0, firstOffset: 0,
            entries: [(typeAndSize: 500, duration: 1000)])
        XCTAssertThrowsError(try SIDXParser.parseReferences(from: validBox, sidxStartOffset: -1))

        // v1 firstOffset > Int64.max must throw cleanly instead of trapping.
        let hugeFirstOffset = makeSIDXBox(
            version: 1, timescale: 1000, ept: 0, firstOffset: UInt64(Int64.max) + 1,
            entries: [(typeAndSize: 500, duration: 1000)])
        XCTAssertThrowsError(try SIDXParser.parseReferences(from: hugeFirstOffset, sidxStartOffset: 0))

        // mediaOffset overflow must throw cleanly.
        XCTAssertThrowsError(try SIDXParser.parseReferences(from: validBox, sidxStartOffset: Int64.max - 10))

        // earliestPresentationTime + elapsedTicks overflow must throw cleanly.
        let tickOverflow = makeSIDXBox(
            version: 1, timescale: 1000, ept: UInt64.max - 100, firstOffset: 0,
            entries: [(typeAndSize: 500, duration: 200), (typeAndSize: 500, duration: 200)])
        XCTAssertThrowsError(try SIDXParser.parseReferences(from: tickOverflow, sidxStartOffset: 0))

        // Final (single) segment absolute end-tick overflow (startTimeTicks valid, ept + durationTicks overflows UInt64) must throw cleanly.
        let finalSegmentEndTickOverflow = makeSIDXBox(
            version: 1, timescale: 1000, ept: UInt64.max - 10, firstOffset: 0,
            entries: [(typeAndSize: 500, duration: 20)])
        XCTAssertThrowsError(try SIDXParser.parseReferences(from: finalSegmentEndTickOverflow, sidxStartOffset: 0))

        // Exact UInt64.max end tick without overflow remains valid.
        let exactMaxEndTick = makeSIDXBox(
            version: 1, timescale: 1000, ept: UInt64.max - 20, firstOffset: 0,
            entries: [(typeAndSize: 500, duration: 20)])
        XCTAssertNoThrow(try SIDXParser.parseReferences(from: exactMaxEndTick, sidxStartOffset: 0))

        // Invalid boxSize < 12 must throw.
        var tinyBox = Data()
        appendBE32(8, to: &tinyBox)
        tinyBox.append(contentsOf: "sidx".utf8)
        tinyBox.append(Data(repeating: 0, count: 32))
        XCTAssertThrowsError(try SIDXParser.parseReferences(from: tinyBox, sidxStartOffset: 0))
    }

    // MARK: - P1-5: Silent Standby Audio Session Eligibility & Recoverable Failure

    func testPlaybackAudioSessionEligibilityPolicyMatrix() {
        let eligible = PlaybackAudioSessionEligibility(
            isStopped: false,
            isStandbyPrewarm: false,
            isTemporaryAudioSuppressed: false,
            isViewModelTerminated: false,
            isCoordinatorActive: true,
            hasPlaybackContext: true,
            wantsPlayback: true)
        XCTAssertTrue(eligible.canPrewarm)
        XCTAssertTrue(eligible.canActivateForPlayback)

        // Standby, suppressed, inactive coordinator, stopped, terminated, or missing context must all deny.
        let deniedCases: [PlaybackAudioSessionEligibility] = [
            .init(isStopped: true, isStandbyPrewarm: false, isTemporaryAudioSuppressed: false, isViewModelTerminated: false, isCoordinatorActive: true, hasPlaybackContext: true, wantsPlayback: true),
            .init(isStopped: false, isStandbyPrewarm: true, isTemporaryAudioSuppressed: false, isViewModelTerminated: false, isCoordinatorActive: true, hasPlaybackContext: true, wantsPlayback: true),
            .init(isStopped: false, isStandbyPrewarm: false, isTemporaryAudioSuppressed: true, isViewModelTerminated: false, isCoordinatorActive: true, hasPlaybackContext: true, wantsPlayback: true),
            .init(isStopped: false, isStandbyPrewarm: false, isTemporaryAudioSuppressed: false, isViewModelTerminated: true, isCoordinatorActive: true, hasPlaybackContext: true, wantsPlayback: true),
            .init(isStopped: false, isStandbyPrewarm: false, isTemporaryAudioSuppressed: false, isViewModelTerminated: false, isCoordinatorActive: false, hasPlaybackContext: true, wantsPlayback: true),
            .init(isStopped: false, isStandbyPrewarm: false, isTemporaryAudioSuppressed: false, isViewModelTerminated: false, isCoordinatorActive: true, hasPlaybackContext: false, wantsPlayback: true),
        ]
        for entry in deniedCases {
            XCTAssertFalse(entry.canPrewarm)
            XCTAssertFalse(entry.canActivateForPlayback)
        }
    }

    @MainActor func testAVPlayerStandbyPrewarmDoesNotActivateAudioSessionUntilPromoted() async throws {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        defer { coordinator.stopActivePlayback() }

        let activationCounter = AtomicCounter()
        let session = PlaybackAudioSession(
            usesBackgroundActivation: true,
            deactivate: { true },
            asyncActivate: {
                _ = activationCounter.increment()
                return true
            })

        let activeVM = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "Active", referer: "https://www.bilibili.com")
        coordinator.activate(activeVM)

        let standbyEngine = AVPlayerHLSBridgeEngine(audioSession: session)
        let standbyVM = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "Standby", referer: "https://www.bilibili.com", engine: standbyEngine)
        standbyEngine.setStandbyPrewarmMode(true)
        standbyEngine.setTemporaryAudioSuppressed(true)

        // Standby prewarm must NOT trigger audio session activation or steal focus from activeVM.
        standbyEngine.debugTriggerAudioSessionPrewarmForTest()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(activationCounter.current, 0)
        XCTAssertTrue(coordinator.isActive(activeVM))

        // Promoting standbyVM clears standby/suppression and activates coordinator ownership -> prewarm/activate succeeds.
        standbyEngine.setStandbyPrewarmMode(false)
        standbyEngine.setTemporaryAudioSuppressed(false)
        coordinator.activate(standbyVM)
        standbyEngine.debugConfigureAudioSessionForTest(wantsPlayback: true, isStopped: false)

        let deadline = Date().addingTimeInterval(2)
        while activationCounter.current == 0, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(activationCounter.current, 1)
    }

    @MainActor func testAVPlayerAudioSessionActivationFailureTransitionsCleanlyToPaused() {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        defer { coordinator.stopActivePlayback() }

        var shouldSucceed = false
        let session = PlaybackAudioSession(deactivate: { true }, activate: { shouldSucceed })
        let engine = AVPlayerHLSBridgeEngine(audioSession: session)
        let vm = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "AVFail", referer: "https://www.bilibili.com", engine: engine)
        coordinator.activate(vm)

        var observedStates: [PlayerEnginePlaybackState] = []
        var observedIntents: [Bool] = []
        engine.onPlaybackStateChange = { observedStates.append($0) }
        engine.onPlaybackIntentChange = { observedIntents.append($0) }

        engine.debugConfigureAudioSessionForTest(wantsPlayback: true, isStopped: false)
        XCTAssertFalse(engine.debugWantsPlaybackForTest)
        XCTAssertFalse(engine.debugIsAwaitingAudioSessionActivationForTest)
        XCTAssertEqual(observedStates.last, .paused)
        XCTAssertEqual(observedIntents.last, false, "Activation failure must route through updatePlaybackIntent(false)")
        XCTAssertFalse(engine.debugHasActiveWatchdogForTest, "Activation failure must cancel startup/stall watchdogs")

        // Recoverable: subsequent activation succeeds cleanly.
        shouldSucceed = true
        engine.debugConfigureAudioSessionForTest(wantsPlayback: true, isStopped: false)
        XCTAssertTrue(engine.debugWantsPlaybackForTest)
        XCTAssertTrue(session.isActiveForPlayback)
    }

    @MainActor func testAVPlayerAudioSessionFailureSyncsVMIntentCancelsWatchdogsAndProtectsPausedState() throws {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        defer { coordinator.stopActivePlayback() }

        var shouldSucceed = false
        let session = PlaybackAudioSession(deactivate: { true }, activate: { shouldSucceed })
        let engine = AVPlayerHLSBridgeEngine(audioSession: session)
        let vm = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "AVVMSync", referer: "https://www.bilibili.com", engine: engine)
        coordinator.activate(vm)
        // Put engine into active (non-stopped) state first so switchToExternalDirectStream executes,
        // then simulate synchronous audio session activation failure.
        shouldSucceed = true
        engine.debugConfigureAudioSessionForTest(wantsPlayback: true, isStopped: false)
        session.invalidateActiveState()
        shouldSucceed = false
        XCTAssertTrue(vm.wantsAutoplay, "Initial VM autoplay intent starts true")

        // Switch to external direct stream while audio session activation fails synchronously:
        // must sync VM wantsAutoplay -> false, cancel readiness/startup watchdogs, and stay .paused (never .buffering).
        let directURL = try XCTUnwrap(URL(string: "https://example.com/direct-stream.m3u8"))
        XCTAssertTrue(engine.switchToExternalDirectStream(url: directURL, headers: [:]))
        XCTAssertFalse(engine.debugWantsPlaybackForTest)
        XCTAssertFalse(vm.wantsAutoplay, "VM wantsAutoplay must reset to false via onPlaybackIntentChange")
        XCTAssertEqual(engine.debugLastPlaybackStateForTest, .paused, "Settled .paused must not be overwritten to .buffering")
        XCTAssertFalse(engine.debugHasActiveWatchdogForTest, "Readiness/startup watchdogs must not remain armed after activation failure")

        // Observer updates while paused and !wantsPlayback must NOT overwrite terminal .paused back to .buffering.
        engine.debugHandleTimeControlStatusForTest(.waitingToPlayAtSpecifiedRate)
        XCTAssertEqual(engine.debugLastPlaybackStateForTest, .paused)
        XCTAssertFalse(engine.debugHasActiveWatchdogForTest)

        // Remains recoverable when activation later succeeds.
        shouldSucceed = true
        engine.debugConfigureAudioSessionForTest(wantsPlayback: true, isStopped: false)
        XCTAssertTrue(engine.debugWantsPlaybackForTest)
        XCTAssertTrue(session.isActiveForPlayback)
        engine.stop()
    }

    @MainActor func testMPVAudioSessionFinalFailureRecoversOutOfBufferingToPausedAndRespectsStandby() {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        defer { coordinator.stopActivePlayback() }

        var shouldSucceed = false
        let session = PlaybackAudioSession(deactivate: { true }, activate: { shouldSucceed })
        let engine = MPVPlayerRenderingEngine(audioSession: session)
        let vm = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "MPVFail", referer: "https://www.bilibili.com", engine: engine)
        let surface = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 220))
        engine.attachSurface(surface)
        coordinator.activate(vm)

        engine.debugConfigurePresentationPlaybackState(isStopped: false, hasFileLoaded: true, wantsPlayback: true, isMPVPaused: true)
        XCTAssertTrue(engine.canActivatePlaybackAudio)

        // Standby mode blocks audio activation even if active coordinator.
        engine.setStandbyPrewarmMode(true)
        XCTAssertFalse(engine.canActivatePlaybackAudio)
        engine.setStandbyPrewarmMode(false)
        XCTAssertTrue(engine.canActivatePlaybackAudio)

        var observedStates: [PlayerEnginePlaybackState] = []
        var observedIntents: [Bool] = []
        engine.onPlaybackStateChange = { observedStates.append($0) }
        engine.onPlaybackIntentChange = { observedIntents.append($0) }

        // Final retry failure MUST transition cleanly to `.paused` (never stuck in `.buffering`).
        engine.debugConfigureAudioSessionForTest(mayRetry: false)
        XCTAssertEqual(observedStates.last, .paused)
        XCTAssertEqual(observedIntents.last, false)
        XCTAssertFalse(engine.debugWantsPlaybackForTest)
        XCTAssertFalse(engine.debugIsBlockedByAudioSessionActivationForTest)
        XCTAssertTrue(engine.hasMedia, "Media must remain loaded so playback stays recoverable")

        // Subsequent retry once system allows activation succeeds cleanly.
        shouldSucceed = true
        engine.play()
        XCTAssertTrue(engine.debugWantsPlaybackForTest)
        XCTAssertTrue(session.isActiveForPlayback)

        engine.stop()
    }

    // MARK: - R4 Stream A Regressions

    func testMPVHandleIncarnationPreventsSameAddressABA() {
        var state = MPVHandleIncarnationState()
        let reusedAddress: UInt = 0x0000_6000_0123_4000

        state.markCreated(address: reusedAddress)
        let firstIncarnation = state.incarnation
        XCTAssertGreaterThan(firstIncarnation, 0)
        XCTAssertTrue(state.matches(incarnation: firstIncarnation, address: reusedAddress))

        // Retire/destroy old handle -> immediately invalidates prior incarnation.
        state.markDestroyed()
        XCTAssertFalse(state.matches(incarnation: firstIncarnation, address: reusedAddress))
        XCTAssertGreaterThan(state.incarnation, firstIncarnation)

        // Recreate replacement handle at the EXACT SAME heap address -> ABA rejected!
        state.markCreated(address: reusedAddress)
        let secondIncarnation = state.incarnation
        XCTAssertGreaterThan(secondIncarnation, firstIncarnation)
        XCTAssertFalse(
            state.matches(incarnation: firstIncarnation, address: reusedAddress),
            "Same-address replacement handle must fail pre-retirement incarnation check")
        XCTAssertTrue(state.matches(incarnation: secondIncarnation, address: reusedAddress))
    }

    func testMPVPlaylistLoadEpochNormalLaunchPreservesFileLoadedWhileReplacedAttemptEnforcesStrictFence() {
        let videoA = "https://upos-sz-mirrorcos.bilivideo.com/v-normal.m4s"
        let videoB = "https://upos-sz-mirrorcos.bilivideo.com/v-replaced.m4s"

        // 1. Baseline normal launch (`requiresStrictEntryFence == false`):
        // Even if `confirmExpectedEntryID` fails (e.g. playlist-count != 1 or unreadable entry ID),
        // `shouldDeliverFileLoaded` MUST stay true so baseline 1153 FILE_LOADED is never silently dropped.
        var normalEpoch = MPVPlaylistLoadEpochState()
        normalEpoch.beginLoad(generation: 11, expectedPath: videoA)
        XCTAssertFalse(normalEpoch.requiresStrictEntryFence)
        XCTAssertFalse(normalEpoch.confirmExpectedEntryID(playlistCount: 0, firstEntryID: nil))
        XCTAssertTrue(
            normalEpoch.shouldDeliverFileLoaded(
                generation: 11,
                observedPath: videoA,
                playlistCount: 1,
                playingEntryID: 1),
            "Normal launch must deliver FILE_LOADED even when expectedEntryID confirmation failed")
        // Cache ownership still fails closed when unconfirmed.
        XCTAssertFalse(
            normalEpoch.handleFileLoaded(
                observedPath: videoA,
                playlistCount: 1,
                playingEntryID: 1))

        // 2. Physically replaced attempt (`requiresStrictEntryFence == true`):
        // Must enforce strict entry match and reject stale/unconfirmed FILE_LOADED before START_FILE.
        var replacedEpoch = MPVPlaylistLoadEpochState()
        replacedEpoch.beginLoad(generation: 11, expectedPath: videoB, priorEntryIDHint: 1, requiresStrictEntryFence: true)
        XCTAssertTrue(replacedEpoch.requiresStrictEntryFence)
        XCTAssertTrue(replacedEpoch.confirmExpectedEntryID(playlistCount: 1, firstEntryID: 2))
        XCTAssertFalse(
            replacedEpoch.shouldDeliverFileLoaded(
                generation: 11,
                observedPath: videoA,
                playlistCount: 1,
                playingEntryID: 1),
            "Replaced attempt must reject stale entry 1")
        XCTAssertFalse(
            replacedEpoch.shouldDeliverFileLoaded(
                generation: 11,
                observedPath: videoB,
                playlistCount: 1,
                playingEntryID: 2),
            "Replaced attempt must reject FILE_LOADED before matching START_FILE")
        XCTAssertTrue(replacedEpoch.handleStartFile(playlistEntryID: 2))
        XCTAssertTrue(
            replacedEpoch.shouldDeliverFileLoaded(
                generation: 11,
                observedPath: videoB,
                playlistCount: 1,
                playingEntryID: 2))
        XCTAssertTrue(
            replacedEpoch.handleFileLoaded(
                observedPath: videoB,
                playlistCount: 1,
                playingEntryID: 2))
    }

    func testHLSBridgeInstanceCacheDeadPrebuildRetryInvalidationStopsOrphanAndNeverResurrectsCache() async throws {
        // Case A: removeAll() during dead-prebuild retry stops orphan and never inserts into memory.
        let cacheA = HLSBridgeInstanceCache<MockHLSBridge>()
        let retryStartedA = AsyncGate()
        let releaseRetryA = AsyncGate()
        let deadFirstA = MockHLSBridge(alive: false)
        let orphanRetryA = MockHLSBridge(alive: true)
        let buildCountA = AtomicCounter()

        let prebuildTaskA = Task {
            try await cacheA.cachedOrBuild(for: "https://cdn.example/video-a.m4s|key", storesForReuse: true) {
                let n = buildCountA.increment()
                if n == 1 { return deadFirstA }
                retryStartedA.open()
                await releaseRetryA.wait()
                return orphanRetryA
            }
        }
        await retryStartedA.wait()
        let pendingDuringRetryA = await cacheA.debugHasPendingBuild(for: "https://cdn.example/video-a.m4s|key")
        XCTAssertTrue(pendingDuringRetryA, "Dead prebuild retry must be tracked in pendingBuilds")

        await cacheA.removeAll()
        releaseRetryA.open()
        _ = try await prebuildTaskA.value

        XCTAssertGreaterThanOrEqual(deadFirstA.stopCount, 1)
        XCTAssertFalse(orphanRetryA.isServerAlive, "Invalidated retry orphan bridge must be stopped immediately")
        XCTAssertGreaterThanOrEqual(orphanRetryA.stopCount, 1)
        let resurrectedA = await cacheA.debugHasCachedBridge(for: "https://cdn.example/video-a.m4s|key")
        XCTAssertFalse(resurrectedA, "Invalidated retry orphan bridge must never resurrect memory cache")

        // Case B: removeAll(containingAny:) during dead-prebuild retry stops orphan and never inserts into memory.
        let cacheB = HLSBridgeInstanceCache<MockHLSBridge>()
        let retryStartedB = AsyncGate()
        let releaseRetryB = AsyncGate()
        let deadFirstB = MockHLSBridge(alive: false)
        let orphanRetryB = MockHLSBridge(alive: true)
        let buildCountB = AtomicCounter()
        let targetURL = "https://cdn.example/video-b.m4s"

        let prebuildTaskB = Task {
            try await cacheB.cachedOrBuild(for: "\(targetURL)|key", storesForReuse: true) {
                let n = buildCountB.increment()
                if n == 1 { return deadFirstB }
                retryStartedB.open()
                await releaseRetryB.wait()
                return orphanRetryB
            }
        }
        await retryStartedB.wait()
        await cacheB.removeAll(containingAny: [targetURL])
        releaseRetryB.open()
        _ = try await prebuildTaskB.value

        XCTAssertFalse(orphanRetryB.isServerAlive, "URL-invalidated retry orphan must be stopped immediately")
        XCTAssertGreaterThanOrEqual(orphanRetryB.stopCount, 1)
        let resurrectedB = await cacheB.debugHasCachedBridge(for: "\(targetURL)|key")
        XCTAssertFalse(resurrectedB, "URL-invalidated retry orphan must never resurrect memory cache")
    }

    @MainActor func testMPVTerminalFailurePreservesStartupTapLaunchFailureSnapshotAndClearsActiveAttempt() throws {
        let ledger = StartupTapMeasurementLedger.shared
        let ownerID = UUID()
        let bvid = "BV1r4termfail"
        let cid = 40401
        let now = CACurrentMediaTime()

        let tap = try XCTUnwrap(ledger.begin(bvid: bvid, cid: cid, source: "unitTest", at: now, ownerID: ownerID))
        let claimed = try XCTUnwrap(ledger.claim(bvid: bvid, cid: cid, at: now + 0.01, ownerID: ownerID))
        XCTAssertTrue(ledger.bind(claimed, bvid: bvid, cid: cid))
        let attempt = try XCTUnwrap(ledger.beginAttempt(claimed, bvid: bvid))
        defer { ledger.clearSnapshot(ownerID: ownerID, matchingTapID: tap.id) }

        let source = PlayerStreamSource(
            metricsID: bvid,
            videoURL: URL(string: "https://upos-sz-mirrorcos.bilivideo.com/v.m4s"),
            audioURL: nil,
            videoStream: nil,
            audioStream: nil,
            alternateVideoRenditions: [],
            referer: "https://www.bilibili.com",
            httpHeaders: [:],
            title: "TerminalFailureTest",
            durationHint: 60,
            isLiveStream: false,
            isLiveHLS: false,
            liveHLSFormat: nil,
            resumeTime: 0,
            dynamicRange: .sdr,
            cdnPreference: .automatic,
            startupTapIntent: claimed)

        let engine = MPVPlayerRenderingEngine()
        ledger.stage(claimed, attempt: attempt, name: "nativeLoadfileCallMs", at: now + 0.12)
        engine.debugRecordTapAttemptFailureForTest(
            source: source,
            attempt: attempt,
            reason: "loadCommandFailed(-5)")

        // 1) Engine failure records non-terminal attempt failure, clears active engine attempt
        // and fences stale attempt1 callbacks, while keeping the same-tap record alive for recovery.
        XCTAssertFalse(engine.debugHasActiveTapAttemptForTest)
        XCTAssertFalse(ledger.active(claimed, attempt: attempt), "Failed attempt1 must be fenced immediately")
        ledger.stage(claimed, attempt: attempt, name: "fileLoadedMs", at: now + 0.18)

        let midSnapshot = try XCTUnwrap(ledger.snapshot(ownerID: ownerID, tapID: tap.id, bvid: bvid, cid: cid))
        XCTAssertNil(midSnapshot.attemptID, "Failed attemptID must be cleared")
        XCTAssertNil(midSnapshot.nativeLoadfileCallMs, "Failed attempt markers must be cleared")
        XCTAssertNil(midSnapshot.fileLoadedMs, "Stale attempt1 stage callback must be rejected")
        XCTAssertNil(midSnapshot.failureReason, "Engine failure must NOT finalize terminal failure before upper layer decides")
        XCTAssertEqual(midSnapshot.lastAttemptFailureReason, "loadCommandFailed(-5)")
        XCTAssertNil(midSnapshot.invalidationReason)

        let unconfirmedPres = ledger.presentation(ownerID: ownerID, tapID: tap.id, bvid: bvid, cid: cid, isPending: false)
        XCTAssertEqual(unconfirmedPres.totalText, "尝试失败（未确认终态）")
        let retryingPres = ledger.presentation(ownerID: ownerID, tapID: tap.id, bvid: bvid, cid: cid, isPending: true)
        XCTAssertEqual(retryingPres.totalText, "等待首帧（重试中）")

        // 2) Same-tap same-CID recovery: bind & beginAttempt succeed on the same tap,
        // and attempt2 completes to qualifiedDrawable cleanly.
        XCTAssertTrue(ledger.bind(claimed, bvid: bvid, cid: cid))
        let attempt2 = try XCTUnwrap(ledger.beginAttempt(claimed, bvid: bvid))
        XCTAssertNotEqual(attempt2, attempt)
        ledger.recordAPIReady(claimed, bvid: bvid, cid: cid, cacheDisposition: "miss", playURLSource: "network", at: now + 0.08)
        ledger.stage(claimed, attempt: attempt2, name: "nativeLoadfileCallMs", at: now + 0.30)
        ledger.stage(claimed, attempt: attempt2, name: "fileLoadedMs", at: now + 0.36)
        ledger.stage(claimed, attempt: attempt2, name: "audioReadyMs", at: now + 0.42)
        ledger.stage(claimed, attempt: attempt2, name: "videoAdvanceMs", at: now + 0.47)
        ledger.complete(claimed, attempt: attempt2, presentedAt: now + 0.54, armedAt: now + 0.48, observedAt: now + 0.54)

        let recoveredSnap = try XCTUnwrap(ledger.snapshot(ownerID: ownerID, tapID: tap.id, bvid: bvid, cid: cid, attemptID: attempt2))
        XCTAssertEqual(recoveredSnap.attemptIndex, 2)
        XCTAssertNil(recoveredSnap.failureReason)
        XCTAssertNil(recoveredSnap.lastAttemptFailureReason)
        XCTAssertEqual(recoveredSnap.qualifiedDrawableMs ?? -1, 540, accuracy: 2.0)
        let recoveredPres = ledger.presentation(ownerID: ownerID, tapID: tap.id, bvid: bvid, cid: cid, attemptID: attempt2)
        XCTAssertEqual(recoveredPres.totalEvidenceKind, .qualifiedDrawable)
        XCTAssertTrue(recoveredPres.exportLines.contains("重试次数：第 2 次尝试"))
    }

    @MainActor func testMPVAttemptFailureFinalizedByUpperLayerRetainsTerminalFailurePast31Seconds() throws {
        var clockNow: Double = 2000.0
        let ledger = StartupTapMeasurementLedger(clock: { clockNow }, eventSink: { _ in }, notificationCenter: nil)
        let ownerID = UUID()
        let bvid = "BV1r4truefinal"
        let cid = 40402

        let tap = try XCTUnwrap(ledger.begin(bvid: bvid, cid: cid, source: "unitTest", at: clockNow, ownerID: ownerID))
        let claimed = try XCTUnwrap(ledger.claim(bvid: bvid, cid: cid, at: clockNow + 0.01, ownerID: ownerID))
        XCTAssertTrue(ledger.bind(claimed, bvid: bvid, cid: cid))
        let attempt1 = try XCTUnwrap(ledger.beginAttempt(claimed, bvid: bvid))

        clockNow += 0.20
        ledger.stage(claimed, attempt: attempt1, name: "nativeLoadfileCallMs", at: clockNow)
        clockNow += 0.10
        ledger.recordAttemptFailure(claimed, bvid: bvid, cid: cid, attempt: attempt1, reason: "audioExhausted")

        // Before upper-layer confirmation: non-terminal attempt failure, old attempt1 fenced.
        XCTAssertFalse(ledger.active(claimed, attempt: attempt1))
        let preTerminal = try XCTUnwrap(ledger.snapshot(ownerID: ownerID, tapID: tap.id, bvid: bvid, cid: cid))
        XCTAssertNil(preTerminal.failureReason)
        XCTAssertEqual(preTerminal.lastAttemptFailureReason, "audioExhausted")

        // Upper layer determines no recovery is possible and finalizes terminal launch failure.
        clockNow += 0.02
        ledger.recordLaunchFailure(claimed, bvid: bvid, cid: cid, reason: "视频音频不可用")

        // Subsequent stale callbacks cannot overwrite terminal failure or resurrect a new attempt.
        XCTAssertNil(ledger.beginAttempt(claimed, bvid: bvid))
        ledger.recordLaunchFailure(claimed, bvid: bvid, cid: cid, reason: "lateOverwriteAttempt")

        // Terminal failure snapshot remains retained past >31s.
        clockNow += 32.0
        let retained = try XCTUnwrap(ledger.snapshot(ownerID: ownerID, tapID: tap.id, bvid: bvid, cid: cid))
        XCTAssertEqual(retained.totalEvidenceKind, .failed)
        XCTAssertEqual(retained.failureReason, "视频音频不可用")
        XCTAssertNil(retained.lastAttemptFailureReason)
    }
}
