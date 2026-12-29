import Foundation
import XCTest

@testable import bili

nonisolated private final class Build1154AsyncSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var signaled = false
    private var remainingSignals: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(requiredSignals: Int = 1) {
        self.remainingSignals = max(1, requiredSignals)
    }

    func signal() {
        let toResume: [CheckedContinuation<Void, Never>] = lock.withLock {
            guard !signaled else { return [] }
            remainingSignals -= 1
            guard remainingSignals <= 0 else { return [] }
            signaled = true
            let list = waiters
            waiters.removeAll()
            return list
        }
        for continuation in toResume {
            continuation.resume()
        }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let alreadySignaled: Bool = lock.withLock {
                if signaled { return true }
                waiters.append(continuation)
                return false
            }
            if alreadySignaled {
                continuation.resume()
            }
        }
    }
}

final class Build1154CacheAndCIDRecoveryP1Tests: XCTestCase {
    private func makeCache(label: String = #function) -> (VideoRangeCache, URL) {
        let sanitized = label.replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "_", options: .regularExpression)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "Build1154RangeCache-\(sanitized)-\(UUID().uuidString)", isDirectory: true)
        return (VideoRangeCache(rootURL: dir), dir)
    }

    func testClearCancelsPendingFetchesAndRejectsLateCompletionAndDiskResurrection() async throws {
        let (cache, dir) = makeCache()
        defer { Task { await cache.clear() } }

        let range = HTTPByteRange(start: 0, endInclusive: 2047)
        let staleData = Data(repeating: 0xAA, count: 2048)
        let bufferedURL = try XCTUnwrap(
            URL(string: "https://upos-sz-mirrorali.bilivideo.com/upgcxcode/10/20/111222333/111222333-1-30080.m4s?sign=a")
        )
        let externalURL = try XCTUnwrap(
            URL(string: "https://upos-sz-mirrorali.bilivideo.com/upgcxcode/10/20/999888777/999888777-1-30080.m4s?sign=ext")
        )
        let diskURL = try XCTUnwrap(
            URL(string: "https://upos-sz-mirrorali.bilivideo.com/upgcxcode/10/20/555444333/555444333-1-30080.m4s?sign=disk")
        )

        let startedSignal = Build1154AsyncSignal()
        let releaseSignal = Build1154AsyncSignal()
        let bufferedTask = Task { () -> Bool in
            do {
                _ = try await cache.cachedOrFetchWithSource(url: bufferedURL, range: range) {
                    startedSignal.signal()
                    await releaseSignal.wait()
                    try Task.checkCancellation()
                    return staleData
                }
                return false
            } catch is CancellationError {
                return true
            } catch {
                return false
            }
        }
        await startedSignal.wait()

        let reservation = await cache.reserveExternalFetch(url: externalURL, range: range, maxCacheBytes: 4096)
        guard case .reserved(let extToken) = reservation else {
            return XCTFail("Expected external reservation")
        }
        let joined = await cache.reserveExternalFetch(url: externalURL, range: range, maxCacheBytes: 4096)
        guard case .pending(let joinedLease) = joined else {
            return XCTFail("Expected pending external join")
        }
        let joinedTask = Task { () -> Bool in
            do {
                _ = try await joinedLease.value
                return false
            } catch is CancellationError {
                return true
            } catch {
                return false
            }
        }

        await cache.store(staleData, url: diskURL, range: range)

        // clear() must cancel every pending fetch and bump epoch before draining disk removal.
        await cache.clear()
        releaseSignal.signal()

        let bufferedCancelled = await bufferedTask.value
        let joinedCancelled = await joinedTask.value
        XCTAssertTrue(bufferedCancelled, "clear() must cancel in-flight buffered fetch")
        XCTAssertTrue(joinedCancelled, "clear() must cancel joined external waiter")

        // Late external completion after clear() must be rejected.
        await cache.finishExternalFetch(extToken, data: staleData)
        await cache.waitForPendingDiskWrites()

        let afterClearBuffered = await cache.data(url: bufferedURL, range: range)
        let afterClearExternal = await cache.data(url: externalURL, range: range)
        let afterClearDisk = await cache.data(url: diskURL, range: range)
        XCTAssertNil(afterClearBuffered)
        XCTAssertNil(afterClearExternal)
        XCTAssertNil(afterClearDisk)
        let remainingFiles = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        XCTAssertTrue(remainingFiles.isEmpty)
    }

    func testInvalidateImmediatelyBlocksDiskReadBackBeforeAsyncUnlinkAndPreservesPostInvalidationStore() async throws {
        let (cache, dir) = makeCache()
        defer { Task { await cache.clear() } }

        let aliURL = try XCTUnwrap(
            URL(string: "https://upos-sz-mirrorali.bilivideo.com/upgcxcode/22/33/445566778/445566778-1-30080.m4s?sign=old")
        )
        let cosURL = try XCTUnwrap(
            URL(string: "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/22/33/445566778/445566778-1-30080.m4s?sign=new")
        )
        let range = HTTPByteRange(start: 0, endInclusive: 2047)
        let subrange = HTTPByteRange(start: 512, endInclusive: 1023)
        let otherRange = HTTPByteRange(start: 2048, endInclusive: 4095)
        let v1 = Data(repeating: 0x11, count: 2048)
        let v2 = Data(repeating: 0x22, count: 2048)

        await cache.store(v1, url: aliURL, range: range)
        await cache.waitForPendingDiskWrites()
        let diskFilesBefore = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        XCTAssertEqual(diskFilesBefore.count, 1)
        let diskFile = diskFilesBefore[0]

        await cache.clearHotMemoryCache()

        // Hold diskIOQueue so invalidate()'s async filesystem unlink cannot run yet.
        let diskBlocked = Build1154AsyncSignal()
        let diskRelease = DispatchSemaphore(value: 0)
        await cache._enqueueDiskIOForTesting {
            diskBlocked.signal()
            _ = diskRelease.wait(timeout: .now() + .seconds(5))
        }
        await diskBlocked.wait()

        // Reserve a pre-invalidation external fetch on another range of the same media.
        let preInvRes = await cache.reserveExternalFetch(url: aliURL, range: otherRange, maxCacheBytes: 4096)
        guard case .reserved(let preInvToken) = preInvRes else {
            diskRelease.signal()
            return XCTFail("Expected pre-invalidation external reservation")
        }

        // Invalidate via sibling CDN mirror while diskIOQueue is blocked.
        await cache.invalidate(urls: [cosURL.absoluteString])

        // Old file is still physically on disk, yet data() MUST immediately miss (exact + subrange).
        XCTAssertTrue(FileManager.default.fileExists(atPath: diskFile.path))
        let immediateRead = await cache.data(url: aliURL, range: range)
        let immediateSubread = await cache.data(url: cosURL, range: subrange)
        XCTAssertNil(immediateRead)
        XCTAssertNil(immediateSubread)
        let statsAfterInv = await cache.statistics()
        XCTAssertEqual(statsAfterInv.estimatedBytes, 0)

        // Pre-invalidation external fetch finishing late must be dropped.
        await cache.finishExternalFetch(preInvToken, data: v1)
        let preInvRead = await cache.data(url: aliURL, range: otherRange)
        XCTAssertNil(preInvRead)

        // Post-invalidation store(V2) while earlier async unlink is still queued ahead on diskIOQueue.
        await cache.store(v2, url: cosURL, range: range)
        let hotV2 = await cache.data(url: aliURL, range: range)
        XCTAssertEqual(hotV2, v2)

        // Clearing hot memory before V2 commits to disk must NOT read stale V1 via containingCachedData.
        await cache.clearHotMemoryCache()
        let beforeFlushSubread = await cache.data(url: aliURL, range: subrange)
        XCTAssertNil(beforeFlushSubread)

        // Unblock diskIOQueue so earlier unlink executes, followed by V2's disk write.
        diskRelease.signal()
        await cache.waitForPendingDiskWrites()

        // V2 must survive the earlier invalidate's async unlink and reload cleanly from disk.
        XCTAssertTrue(FileManager.default.fileExists(atPath: diskFile.path))
        await cache.clearHotMemoryCache()
        let diskV2 = await cache.data(url: aliURL, range: range)
        let diskV2Sub = await cache.data(url: cosURL, range: subrange)
        XCTAssertEqual(diskV2, v2)
        XCTAssertEqual(diskV2Sub, v2.subdata(in: 512..<1024))
    }

    func testQueuedStoreBeforeInvalidateDoesNotResurrectOnDisk() async throws {
        let (cache, dir) = makeCache()
        defer { Task { await cache.clear() } }

        let url = try XCTUnwrap(
            URL(string: "https://upos-sz-mirrorhw.bilivideo.com/upgcxcode/33/44/778899001/778899001-1-30080.m4s?sign=q")
        )
        let range = HTTPByteRange(start: 0, endInclusive: 2047)
        let v1 = Data(repeating: 0x33, count: 2048)

        let diskBlocked = Build1154AsyncSignal()
        let diskRelease = DispatchSemaphore(value: 0)
        await cache._enqueueDiskIOForTesting {
            diskBlocked.signal()
            _ = diskRelease.wait(timeout: .now() + .seconds(5))
        }
        await diskBlocked.wait()

        await cache.store(v1, url: url, range: range)
        await cache.invalidate(urls: [url.absoluteString])

        diskRelease.signal()
        await cache.waitForPendingDiskWrites()

        let readAfter = await cache.data(url: url, range: range)
        XCTAssertNil(readAfter)
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        XCTAssertTrue(files.isEmpty)
    }

    func testColdStartInvalidateBlocksUnindexedDiskReadBack() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "Build1154ColdStart-\(UUID().uuidString)", isDirectory: true)
        let url = try XCTUnwrap(
            URL(string: "https://upos-sz-mirrorali.bilivideo.com/upgcxcode/99/88/123123123/123123123-1-30080.m4s?sign=cold")
        )
        let range = HTTPByteRange(start: 0, endInclusive: 2047)
        let v1 = Data(repeating: 0x55, count: 2048)

        let cache1 = VideoRangeCache(rootURL: dir)
        await cache1.store(v1, url: url, range: range)
        await cache1.waitForPendingDiskWrites()

        let cache2 = VideoRangeCache(rootURL: dir)
        defer { Task { await cache2.clear() } }
        await cache2.invalidate(urls: [url.absoluteString])
        let immediate = await cache2.data(url: url, range: range)
        XCTAssertNil(immediate)
        await cache2.waitForPendingDiskWrites()
        let afterDrain = await cache2.data(url: url, range: range)
        XCTAssertNil(afterDrain)
    }

    func testCrossCDNBilibiliMirrorSharingPreservedAndCrossMirrorInvalidationWorks() async throws {
        let (cache, _) = makeCache()
        defer { Task { await cache.clear() } }

        let aliURL = try XCTUnwrap(
            URL(string: "https://upos-sz-mirrorali.bilivideo.com/upgcxcode/55/66/889900112/889900112-1-30080.m4s?e=100&sign=aaa")
        )
        let akamaiURL = try XCTUnwrap(
            URL(string: "https://upos-hz-mirrorakam.akamaized.net/upgcxcode/55/66/889900112/889900112-1-30080.m4s?e=999&sign=bbb")
        )
        let acgURL = try XCTUnwrap(
            URL(string: "https://cn-sh-fx-01-01.bilivideo.com/upgcxcode/55/66/889900112/889900112-1-30080.m4s?os=bcache")
        )
        let otherPathURL = try XCTUnwrap(
            URL(string: "https://upos-sz-mirrorali.bilivideo.com/upgcxcode/55/66/889900112/889900112-1-30280.m4s?e=100&sign=aaa")
        )
        let untrustedA = try XCTUnwrap(
            URL(string: "https://cdn-a.example.invalid/upgcxcode/55/66/889900112/889900112-1-30080.m4s?sig=1")
        )
        let untrustedB = try XCTUnwrap(
            URL(string: "https://cdn-b.example.invalid/upgcxcode/55/66/889900112/889900112-1-30080.m4s?sig=2")
        )

        XCTAssertEqual(
            VideoRangeCache.canonicalMediaIdentity(for: aliURL),
            VideoRangeCache.canonicalMediaIdentity(for: akamaiURL))
        XCTAssertEqual(
            VideoRangeCache.canonicalMediaIdentity(for: aliURL),
            VideoRangeCache.canonicalMediaIdentity(for: acgURL))
        XCTAssertNotEqual(
            VideoRangeCache.canonicalMediaIdentity(for: aliURL),
            VideoRangeCache.canonicalMediaIdentity(for: otherPathURL))
        XCTAssertNotEqual(
            VideoRangeCache.canonicalMediaIdentity(for: untrustedA),
            VideoRangeCache.canonicalMediaIdentity(for: untrustedB))
        XCTAssertNotEqual(
            VideoRangeCache.canonicalMediaIdentity(for: untrustedA),
            VideoRangeCache.canonicalMediaIdentity(for: aliURL))

        let range = HTTPByteRange(start: 0, endInclusive: 2047)
        let payload = Data(repeating: 0x7E, count: 2048)

        let first = try await cache.cachedOrFetchWithSource(url: aliURL, range: range) { payload }
        XCTAssertEqual(first.source, .remote)
        XCTAssertEqual(first.data, payload)

        let mirrorHit = try await cache.cachedOrFetchWithSource(url: akamaiURL, range: range) {
            XCTFail("Valid Bilibili CDN mirror must hit shared range cache")
            return Data()
        }
        XCTAssertEqual(mirrorHit.source, .cache)
        XCTAssertEqual(mirrorHit.data, payload)

        let untrustedMiss = await cache.data(url: untrustedA, range: range)
        XCTAssertNil(untrustedMiss)

        await cache.waitForPendingDiskWrites()
        await cache.invalidate(urls: [akamaiURL.absoluteString])
        let afterMirrorInvalidate = await cache.data(url: acgURL, range: range)
        XCTAssertNil(afterMirrorInvalidate)
    }

    func testFinishExternalFetchStaleTokenRejectsPrimaryAndAliasRefill() async throws {
        let (cache, dir) = makeCache()
        defer { Task { await cache.clear() } }

        let range = HTTPByteRange(start: 0, endInclusive: 2047)
        let staleData = Data(repeating: 0xCC, count: 2048)

        // Case 1: Invalidation of primary rejects both primary and same-canonical alias.
        let aliURL = try XCTUnwrap(
            URL(string: "https://upos-sz-mirrorali.bilivideo.com/upgcxcode/71/72/101010101/101010101-1-30080.m4s?sign=a")
        )
        let cosURL = try XCTUnwrap(
            URL(string: "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/71/72/101010101/101010101-1-30080.m4s?sign=b")
        )
        guard case .reserved(let sameCanonicalToken) =
            await cache.reserveExternalFetch(url: aliURL, range: range, maxCacheBytes: 4096)
        else { return XCTFail("Expected reservation") }
        await cache.invalidate(urls: [aliURL.absoluteString])
        let sameCanonicalAccepted = await cache.finishExternalFetch(
            sameCanonicalToken, data: staleData, aliasURL: cosURL)
        XCTAssertFalse(sameCanonicalAccepted)

        // Case 2: Invalidation of primary rejects distinct-canonical alias even with a fresh aliasAdmission.
        let primary2 = try XCTUnwrap(
            URL(string: "https://cdn-primary.example.invalid/stream/202020202.m4s?sig=1")
        )
        let distinctAlias2 = try XCTUnwrap(
            URL(string: "https://cdn-fallback.example.invalid/stream/202020202.m4s?sig=2")
        )
        guard case .reserved(let distinctToken) =
            await cache.reserveExternalFetch(url: primary2, range: range, maxCacheBytes: 4096)
        else { return XCTFail("Expected reservation") }
        await cache.invalidate(urls: [primary2.absoluteString])
        let freshAliasAdmission = await cache.captureAdmissionReceipt(for: distinctAlias2)
        let distinctAccepted = await cache.finishExternalFetch(
            distinctToken, data: staleData, aliasURL: distinctAlias2, aliasAdmission: freshAliasAdmission)
        XCTAssertFalse(distinctAccepted)

        // Case 3: clear() rejects primary and distinct alias.
        let primary3 = try XCTUnwrap(
            URL(string: "https://cdn-primary.example.invalid/stream/303030303.m4s?sig=1")
        )
        let distinctAlias3 = try XCTUnwrap(
            URL(string: "https://cdn-fallback.example.invalid/stream/303030303.m4s?sig=2")
        )
        guard case .reserved(let clearedToken) =
            await cache.reserveExternalFetch(url: primary3, range: range, maxCacheBytes: 4096)
        else { return XCTFail("Expected reservation") }
        await cache.clear()
        let clearedAccepted = await cache.finishExternalFetch(
            clearedToken, data: staleData, aliasURL: distinctAlias3)
        XCTAssertFalse(clearedAccepted)

        await cache.waitForPendingDiskWrites()
        for url in [aliURL, cosURL, primary2, distinctAlias2, primary3, distinctAlias3] {
            let cached = await cache.data(url: url, range: range)
            XCTAssertNil(cached, "Stale finishExternalFetch must not populate cache for \(url)")
        }
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        XCTAssertTrue(files.isEmpty)
    }

    func testFinishExternalFetchAliasDeduplicationAndDistinctAliasInvalidationFence() async throws {
        let (cache, dir) = makeCache()
        defer { Task { await cache.clear() } }

        let range = HTTPByteRange(start: 0, endInclusive: 2047)
        let payload = Data(repeating: 0x4A, count: 2048)

        // Same-canonical alias: succeeds without redundant write and serves both URLs.
        let aliURL = try XCTUnwrap(
            URL(string: "https://upos-sz-mirrorali.bilivideo.com/upgcxcode/81/82/404040404/404040404-1-30080.m4s?sign=a")
        )
        let cosURL = try XCTUnwrap(
            URL(string: "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/81/82/404040404/404040404-1-30080.m4s?sign=b")
        )
        guard case .reserved(let sameToken) =
            await cache.reserveExternalFetch(url: aliURL, range: range, maxCacheBytes: 4096)
        else { return XCTFail("Expected reservation") }
        let sameAccepted = await cache.finishExternalFetch(sameToken, data: payload, aliasURL: cosURL)
        XCTAssertTrue(sameAccepted)
        await cache.waitForPendingDiskWrites()
        let filesAfterSame = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        XCTAssertEqual(filesAfterSame.count, 1)
        await cache.clearHotMemoryCache()
        let sameAli = await cache.data(url: aliURL, range: range)
        let sameCos = await cache.data(url: cosURL, range: range)
        XCTAssertEqual(sameAli, payload)
        XCTAssertEqual(sameCos, payload)

        // Distinct-canonical actual responder invalidated mid-flight (with explicit aliasAdmission):
        // nominal primary AND responder must both be rejected and joined waiters must receive CancellationError.
        let primaryA = try XCTUnwrap(
            URL(string: "https://cdn-a.example.invalid/media/505050505.m4s?sig=1")
        )
        let aliasA = try XCTUnwrap(
            URL(string: "https://cdn-b.example.invalid/media/505050505.m4s?sig=2")
        )
        guard case .reserved(let tokenA) =
            await cache.reserveExternalFetch(url: primaryA, range: range, maxCacheBytes: 4096)
        else { return XCTFail("Expected reservation") }
        guard case .pending(let joinedLeaseA) =
            await cache.reserveExternalFetch(url: primaryA, range: range, maxCacheBytes: 4096)
        else { return XCTFail("Expected joined external lease for primaryA") }
        let waiterA = Task { () -> Bool in
            do {
                _ = try await joinedLeaseA.value
                return false
            } catch is CancellationError {
                return true
            } catch {
                return false
            }
        }
        let admissionA = await cache.captureAdmissionReceipt(for: [primaryA, aliasA])
        await cache.invalidate(urls: [aliasA.absoluteString])
        let acceptedA = await cache.finishExternalFetch(
            tokenA, data: payload, aliasURL: aliasA, aliasAdmission: admissionA)
        XCTAssertFalse(acceptedA)
        let waiterACancelled = await waiterA.value
        XCTAssertTrue(waiterACancelled)
        await cache.waitForPendingDiskWrites()
        let primaryAData = await cache.data(url: primaryA, range: range)
        let aliasAData = await cache.data(url: aliasA, range: range)
        XCTAssertNil(primaryAData)
        XCTAssertNil(aliasAData)

        // Distinct-canonical actual responder invalidated mid-flight (without explicit aliasAdmission):
        // token.capturedGeneration fences BOTH primary and invalidated responder before publish or store.
        let primaryB = try XCTUnwrap(
            URL(string: "https://cdn-a.example.invalid/media/606060606.m4s?sig=1")
        )
        let aliasB = try XCTUnwrap(
            URL(string: "https://cdn-b.example.invalid/media/606060606.m4s?sig=2")
        )
        guard case .reserved(let tokenB) =
            await cache.reserveExternalFetch(url: primaryB, range: range, maxCacheBytes: 4096)
        else { return XCTFail("Expected reservation") }
        guard case .pending(let joinedLeaseB) =
            await cache.reserveExternalFetch(url: primaryB, range: range, maxCacheBytes: 4096)
        else { return XCTFail("Expected joined external lease for primaryB") }
        let waiterB = Task { () -> Bool in
            do {
                _ = try await joinedLeaseB.value
                return false
            } catch is CancellationError {
                return true
            } catch {
                return false
            }
        }
        await cache.invalidate(urls: [aliasB.absoluteString])
        let acceptedB = await cache.finishExternalFetch(tokenB, data: payload, aliasURL: aliasB)
        XCTAssertFalse(acceptedB)
        let waiterBCancelled = await waiterB.value
        XCTAssertTrue(waiterBCancelled)
        await cache.waitForPendingDiskWrites()
        let primaryBData = await cache.data(url: primaryB, range: range)
        let aliasBData = await cache.data(url: aliasB, range: range)
        XCTAssertNil(primaryBData)
        XCTAssertNil(aliasBData)

        // Distinct-canonical alias invalidated BEFORE reservation, then fresh fetch succeeds cleanly for both.
        let primaryC = try XCTUnwrap(
            URL(string: "https://cdn-a.example.invalid/media/707070707.m4s?sig=1")
        )
        let aliasC = try XCTUnwrap(
            URL(string: "https://cdn-b.example.invalid/media/707070707.m4s?sig=2")
        )
        await cache.invalidate(urls: [aliasC.absoluteString])
        guard case .reserved(let tokenC) =
            await cache.reserveExternalFetch(url: primaryC, range: range, maxCacheBytes: 4096)
        else { return XCTFail("Expected reservation") }
        let acceptedC = await cache.finishExternalFetch(tokenC, data: payload, aliasURL: aliasC)
        XCTAssertTrue(acceptedC)
        await cache.waitForPendingDiskWrites()
        let primaryCData = await cache.data(url: primaryC, range: range)
        let aliasCData = await cache.data(url: aliasC, range: range)
        XCTAssertEqual(primaryCData, payload)
        XCTAssertEqual(aliasCData, payload)
    }

    func testAdmissionGuardedStoreRejectsStaleUnreservedAndCrossSourceTargetWrites() async throws {
        let (cache, dir) = makeCache()
        defer { Task { await cache.clear() } }

        let range = HTTPByteRange(start: 0, endInclusive: 2047)
        let staleData = Data(repeating: 0x99, count: 2048)
        let freshData = Data(repeating: 0x5A, count: 2048)

        let urlA = try XCTUnwrap(
            URL(string: "https://upos-sz-mirrorali.bilivideo.com/upgcxcode/91/92/808080808/808080808-1-30080.m4s?sign=a")
        )
        let unrelatedURL = try XCTUnwrap(
            URL(string: "https://upos-sz-mirrorali.bilivideo.com/upgcxcode/91/92/909090909/909090909-1-30080.m4s?sign=u")
        )

        // 1. Mid-flight invalidate(urls:) rejects unreserved late store.
        let invAdmission = await cache.captureAdmissionReceipt(for: urlA)
        await cache.invalidate(urls: [urlA.absoluteString])
        let storedAfterInv = await cache.store(staleData, url: urlA, range: range, admission: invAdmission)
        XCTAssertFalse(storedAfterInv)

        // 2. Mid-flight clear() rejects unreserved late store.
        let clearAdmission = await cache.captureAdmissionReceipt(for: urlA)
        await cache.clear()
        let storedAfterClear = await cache.store(staleData, url: urlA, range: range, admission: clearAdmission)
        XCTAssertFalse(storedAfterClear)

        // 3. Cross-source + target admission: invalidating mirror OR primary rejects late store to the other.
        let mirrorURL = try XCTUnwrap(
            URL(string: "https://mirror-1.example.invalid/video/1111.m4s?sig=m")
        )
        let primaryURL = try XCTUnwrap(
            URL(string: "https://primary-1.example.invalid/video/1111.m4s?sig=p")
        )
        let crossAdmission1 = await cache.captureAdmissionReceipt(for: [mirrorURL, primaryURL])
        await cache.invalidate(urls: [mirrorURL.absoluteString])
        let storedPrimaryAfterMirrorInv = await cache.store(
            staleData, url: primaryURL, range: range, admission: crossAdmission1)
        XCTAssertFalse(storedPrimaryAfterMirrorInv)

        let crossAdmission2 = await cache.captureAdmissionReceipt(for: [mirrorURL, primaryURL])
        await cache.invalidate(urls: [primaryURL.absoluteString])
        let storedMirrorAfterPrimaryInv = await cache.store(
            staleData, url: mirrorURL, range: range, admission: crossAdmission2)
        XCTAssertFalse(storedMirrorAfterPrimaryInv)

        // 4. Unrecorded redirect target invalidated after admission capture is also rejected.
        let redirectURL = try XCTUnwrap(
            URL(string: "https://redirect-1.example.invalid/video/2222.m4s?sig=r")
        )
        let redirectAdmission = await cache.captureAdmissionReceipt(for: [mirrorURL])
        await cache.invalidate(urls: [redirectURL.absoluteString])
        let storedRedirect = await cache.store(
            staleData, url: redirectURL, range: range, admission: redirectAdmission)
        XCTAssertFalse(storedRedirect)

        await cache.waitForPendingDiskWrites()
        for url in [urlA, mirrorURL, primaryURL, redirectURL] {
            let value = await cache.data(url: url, range: range)
            XCTAssertNil(value)
        }
        let filesBeforeValid = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        XCTAssertTrue(filesBeforeValid.isEmpty)

        // 5. Valid admission succeeds even when an unrelated URL is invalidated mid-flight.
        let validAdmission = await cache.captureAdmissionReceipt(for: urlA)
        await cache.invalidate(urls: [unrelatedURL.absoluteString])
        let storedValid = await cache.store(freshData, url: urlA, range: range, admission: validAdmission)
        XCTAssertTrue(storedValid)
        await cache.waitForPendingDiskWrites()
        await cache.clearHotMemoryCache()
        let persistedValid = await cache.data(url: urlA, range: range)
        XCTAssertEqual(persistedValid, freshData)
    }

    func testExactCIDClearCachedPlayURLFailuresPreservesSiblingCIDOnSameBVID() async {
        let state = BiliAPIClientState(persistedWBIKeysKey: "cc.bili.test.wbi.\(UUID().uuidString)")
        let bvid = "BV17x411w7KC"
        let targetCID = 100
        // Prefix-overlapping sibling CID (1001 starts with "100") verifies delimiter-safe matching.
        let siblingCID = 1001
        let scope = PlayURLCacheLoginScope(
            isLoggedIn: true, userMID: 42, guestModeEnabled: false, credentialVersion: 1, networkGeneration: 1)

        let targetRequestKey = PendingPlayURLRequestKey(
            cacheKey: PlayURLCacheKey(
                bvid: bvid, cid: targetCID, requestedQuality: 80, audioLanguage: "default",
                fnval: "4048", fnver: "0", platform: "html5"),
            scope: scope)
        let siblingRequestKey = PendingPlayURLRequestKey(
            cacheKey: PlayURLCacheKey(
                bvid: bvid, cid: siblingCID, requestedQuality: 80, audioLanguage: "default",
                fnval: "4048", fnver: "0", platform: "html5"),
            scope: scope)

        let targetTask = Task<PlayURLData, Error> {
            try await Task.sleep(nanoseconds: 5_000_000_000)
            throw CancellationError()
        }
        let siblingTask = Task<PlayURLData, Error> {
            try await Task.sleep(nanoseconds: 5_000_000_000)
            throw CancellationError()
        }
        let targetStageTask = Task<PlayURLData, Error> {
            try await Task.sleep(nanoseconds: 5_000_000_000)
            throw CancellationError()
        }
        let siblingStageTask = Task<PlayURLData, Error> {
            try await Task.sleep(nanoseconds: 5_000_000_000)
            throw CancellationError()
        }
        defer {
            targetTask.cancel()
            siblingTask.cancel()
            targetStageTask.cancel()
            siblingStageTask.cancel()
        }

        let targetFailureKey = BiliAPIClient.playURLFailureCacheKey(
            stage: "wbi", bvid: bvid, cid: targetCID, qn: 80, cookieMode: "auth", credentialVersion: 1)
        let siblingFailureKey = BiliAPIClient.playURLFailureCacheKey(
            stage: "wbi", bvid: bvid, cid: siblingCID, qn: 80, cookieMode: "auth", credentialVersion: 1)
        let targetStageKey = targetFailureKey + "|net=1"
        let siblingStageKey = siblingFailureKey + "|net=1"
        let targetHintKey = StartupWBIRouteHintKey(
            bvid: bvid, cid: targetCID, requestedQuality: 80, accountMID: 42, credentialVersion: 1)
        let siblingHintKey = StartupWBIRouteHintKey(
            bvid: bvid, cid: siblingCID, requestedQuality: 80, accountMID: 42, credentialVersion: 1)

        // Verify delimiter-safe CID key formatting so CID 100 never prefix-matches CID 1001.
        let targetCIDIdentity = "|\(bvid)|\(targetCID)|"
        XCTAssertTrue(targetFailureKey.contains(targetCIDIdentity))
        XCTAssertFalse(siblingFailureKey.contains(targetCIDIdentity))

        // Real playURLFailureCache: store cacheable -351 denials for both target & sibling CIDs.
        await state.storePlayURLFailure(BiliAPIError.api(code: -351, message: "target-risk"), for: targetFailureKey)
        await state.storePlayURLFailure(BiliAPIError.api(code: -351, message: "sibling-risk"), for: siblingFailureKey)
        let targetFailureBefore = await state.cachedPlayURLFailure(for: targetFailureKey)
        let siblingFailureBefore = await state.cachedPlayURLFailure(for: siblingFailureKey)
        if case .api(code: -351, _) = targetFailureBefore {} else {
            XCTFail("Expected cached -351 failure for target CID before clear")
        }
        if case .api(code: -351, _) = siblingFailureBefore {} else {
            XCTFail("Expected cached -351 failure for sibling CID before clear")
        }

        _ = await state.insertPendingPlayURLRequestIfAbsent(
            PendingPlayURLRequest(id: UUID(), task: targetTask), for: targetRequestKey)
        _ = await state.insertPendingPlayURLRequestIfAbsent(
            PendingPlayURLRequest(id: UUID(), task: siblingTask), for: siblingRequestKey)
        _ = await state.insertPlayURLStageTaskIfAbsent(
            PendingPlayURLStageRequest(id: UUID(), task: targetStageTask), for: targetStageKey)
        _ = await state.insertPlayURLStageTaskIfAbsent(
            PendingPlayURLStageRequest(id: UUID(), task: siblingStageTask), for: siblingStageKey)
        await state.storeStartupWBIRouteHint(.webpageOnly, for: targetHintKey)
        await state.storeStartupWBIRouteHint(.webpageOnly, for: siblingHintKey)

        // Exact-CID invalidation must cancel ONLY targetCID and preserve siblingCID on the same BVID.
        await state.clearPlayURLFailuresAndTasks(containing: bvid, cid: targetCID)

        let targetPendingAfter = await state.pendingPlayURLRequest(for: targetRequestKey)
        let siblingPendingAfter = await state.pendingPlayURLRequest(for: siblingRequestKey)
        let targetStageAfter = await state.playURLStageTask(for: targetStageKey)
        let siblingStageAfter = await state.playURLStageTask(for: siblingStageKey)
        let targetHintAfter = await state.startupWBIRouteHint(for: targetHintKey)
        let siblingHintAfter = await state.startupWBIRouteHint(for: siblingHintKey)
        let targetFailureAfter = await state.cachedPlayURLFailure(for: targetFailureKey)
        let siblingFailureAfter = await state.cachedPlayURLFailure(for: siblingFailureKey)

        XCTAssertNil(targetPendingAfter)
        XCTAssertTrue(targetTask.isCancelled)
        XCTAssertNil(targetStageAfter)
        XCTAssertTrue(targetStageTask.isCancelled)
        XCTAssertNil(targetHintAfter)

        XCTAssertNotNil(siblingPendingAfter)
        XCTAssertFalse(siblingTask.isCancelled)
        XCTAssertNotNil(siblingStageAfter)
        XCTAssertFalse(siblingStageTask.isCancelled)
        XCTAssertEqual(siblingHintAfter, .webpageOnly)
        // Unexpired -351 service denials survive per-CID retry clears; clearAll wipes them.
        if case .api(code: -351, _) = targetFailureAfter {} else {
            XCTFail("Expected unexpired -351 service denial to be preserved across local retry clear")
        }
        if case .api(code: -351, _) = siblingFailureAfter {} else {
            XCTFail("Expected sibling CID failure cache entry to remain intact")
        }
        await state.clearAllPlayURLFailuresAndTasks()
        let siblingFailureAfterAll = await state.cachedPlayURLFailure(for: siblingFailureKey)
        XCTAssertNil(siblingFailureAfterAll)
    }

    @MainActor
    func testCrossAwaitRecoveryOwnerFenceStopsStaleRecoveryAtEveryStep() async {
        // Case 1: Owner switches to a new part during PlayURLCache invalidation -> must stop before preload & API failure clear.
        do {
            var currentCID = 100
            var steps: [String] = []
            var staleCallbackCount = 0
            let outcome = await PlaybackRecoveryReloadExecutor.invalidateForReload(
                isStillCurrent: { currentCID == 100 },
                onStale: { staleCallbackCount += 1 },
                invalidatePlayURLCache: {
                    steps.append("playURLCache")
                    await Task.yield()
                    currentCID = 200
                },
                invalidatePreloadCache: { steps.append("preloadCache") },
                clearPlayURLFailures: { steps.append("clearFailures") }
            )
            XCTAssertEqual(outcome, .aborted)
            XCTAssertEqual(steps, ["playURLCache"])
            XCTAssertEqual(staleCallbackCount, 1)
        }

        // Case 2: Owner switches during preload cache invalidation -> must stop before clearing API failures / cancelling PlayURL tasks.
        do {
            var currentGeneration = 1
            var steps: [String] = []
            var staleCallbackCount = 0
            let outcome = await PlaybackRecoveryReloadExecutor.invalidateForReload(
                isStillCurrent: { currentGeneration == 1 },
                onStale: { staleCallbackCount += 1 },
                invalidatePlayURLCache: { steps.append("playURLCache") },
                invalidatePreloadCache: {
                    steps.append("preloadCache")
                    await Task.yield()
                    currentGeneration = 2
                },
                clearPlayURLFailures: { steps.append("clearFailures") }
            )
            XCTAssertEqual(outcome, .aborted)
            XCTAssertEqual(steps, ["playURLCache", "preloadCache"])
            XCTAssertEqual(staleCallbackCount, 1)
        }

        // Case 3: Owner switches during clearCachedPlayURLFailures -> must return .aborted so caller does not cancel new startup task.
        do {
            var currentAccount = "acct-1"
            var steps: [String] = []
            var staleCallbackCount = 0
            let outcome = await PlaybackRecoveryReloadExecutor.invalidateForReload(
                isStillCurrent: { currentAccount == "acct-1" },
                onStale: { staleCallbackCount += 1 },
                invalidatePlayURLCache: { steps.append("playURLCache") },
                invalidatePreloadCache: { steps.append("preloadCache") },
                clearPlayURLFailures: {
                    steps.append("clearFailures")
                    await Task.yield()
                    currentAccount = "acct-2"
                }
            )
            XCTAssertEqual(outcome, .aborted)
            XCTAssertEqual(steps, ["playURLCache", "preloadCache", "clearFailures"])
            XCTAssertEqual(staleCallbackCount, 1)
        }

        // Case 4: Owner stays current through all awaits -> proceeds cleanly.
        do {
            var steps: [String] = []
            var staleCallbackCount = 0
            let outcome = await PlaybackRecoveryReloadExecutor.invalidateForReload(
                isStillCurrent: { true },
                onStale: { staleCallbackCount += 1 },
                invalidatePlayURLCache: { steps.append("playURLCache") },
                invalidatePreloadCache: { steps.append("preloadCache") },
                clearPlayURLFailures: { steps.append("clearFailures") }
            )
            XCTAssertEqual(outcome, .proceed)
            XCTAssertEqual(steps, ["playURLCache", "preloadCache", "clearFailures"])
            XCTAssertEqual(staleCallbackCount, 0)
        }
    }

    @MainActor
    func testAlternateAudioLaneRecoveryDistinguishesSupersededFromScopeDrift() async {
        // Case 1: True successor / navigation invalidation -> MUST NOT write playURLState.
        do {
            var playURLState: LoadingState = .loading
            var ownsMedia = true
            var commitCount = 0
            var failureCount = 0
            let outcome = await AlternateAudioLaneRecoveryExecutor.run(
                ownsMedia: { ownsMedia && playURLState == .loading },
                ownerIsCurrent: { ownsMedia },
                fetch: {
                    await Task.yield()
                    // Successor took over (e.g. CID changed / navigated away).
                    ownsMedia = false
                    playURLState = .loaded
                    return "raw-payload"
                },
                prepare: { $0 },
                commit: { _ in commitCount += 1 },
                applyFailure: { msg, _ in
                    failureCount += 1
                    playURLState = .failed(msg)
                },
                defaultFailureMessage: DASHAudioRecovery.exhausted
            )
            XCTAssertEqual(outcome, .superseded)
            XCTAssertEqual(playURLState, .loaded)
            XCTAssertEqual(commitCount, 0)
            XCTAssertEqual(failureCount, 0)
        }

        // Case 2: Task cancelled -> MUST NOT write playURLState.
        do {
            var playURLState: LoadingState = .loading
            var failureCount = 0
            let outcome = await AlternateAudioLaneRecoveryExecutor.run(
                ownsMedia: { playURLState == .loading },
                ownerIsCurrent: { true },
                isTaskCancelled: { true },
                fetch: { "raw-payload" },
                prepare: { $0 },
                commit: { _ in playURLState = .loaded },
                applyFailure: { msg, _ in
                    failureCount += 1
                    playURLState = .failed(msg)
                },
                defaultFailureMessage: DASHAudioRecovery.exhausted
            )
            XCTAssertEqual(outcome, .superseded)
            XCTAssertEqual(playURLState, .loading)
            XCTAssertEqual(failureCount, 0)
        }

        // Case 3: Current media owner still active, but network/scope drifted mid-flight ->
        // MUST NOT remain stuck in .loading; must transition cleanly to retryable .failed(...).
        do {
            var playURLState: LoadingState = .loading
            var networkGeneration = 1
            var recordedReason: String?
            let outcome = await AlternateAudioLaneRecoveryExecutor.run(
                ownsMedia: { playURLState == .loading },
                ownerIsCurrent: { playURLState == .loading && networkGeneration == 1 },
                fetch: {
                    await Task.yield()
                    networkGeneration = 2
                    return "raw-payload"
                },
                prepare: { $0 },
                commit: { _ in playURLState = .loaded },
                applyFailure: { msg, reason in
                    recordedReason = reason
                    playURLState = .failed(msg)
                },
                defaultFailureMessage: DASHAudioRecovery.exhausted
            )
            XCTAssertEqual(
                outcome,
                .failed(
                    message: AlternateAudioLaneRecoveryExecutor.scopeDriftedRetryableMessage,
                    reason: "scopeDriftedRetryable"))
            XCTAssertEqual(playURLState, .failed(AlternateAudioLaneRecoveryExecutor.scopeDriftedRetryableMessage))
            XCTAssertEqual(recordedReason, "scopeDriftedRetryable")
        }

        // Case 4: Underlying fetch throws CancellationError because API-level networkGeneration check
        // drifted while outer task is NOT cancelled and still owns the active loading media ->
        // MUST NOT remain stuck in .loading; must transition to retryable .failed(...).
        do {
            var playURLState: LoadingState = .loading
            var networkGeneration = 1
            let outcome = await AlternateAudioLaneRecoveryExecutor.run(
                ownsMedia: { playURLState == .loading },
                ownerIsCurrent: { playURLState == .loading && networkGeneration == 1 },
                fetch: { () async throws -> String in
                    await Task.yield()
                    networkGeneration = 2
                    throw CancellationError()
                },
                prepare: { $0 },
                commit: { _ in playURLState = .loaded },
                applyFailure: { msg, _ in playURLState = .failed(msg) },
                defaultFailureMessage: DASHAudioRecovery.exhausted
            )
            XCTAssertEqual(
                outcome,
                .failed(
                    message: AlternateAudioLaneRecoveryExecutor.scopeDriftedRetryableMessage,
                    reason: "scopeDriftedRetryable"))
            XCTAssertEqual(playURLState, .failed(AlternateAudioLaneRecoveryExecutor.scopeDriftedRetryableMessage))
        }

        // Case 5: Happy path commits cleanly when owner remains current.
        do {
            var playURLState: LoadingState = .loading
            var committedValue: String?
            let outcome = await AlternateAudioLaneRecoveryExecutor.run(
                ownsMedia: { playURLState == .loading },
                ownerIsCurrent: { playURLState == .loading },
                fetch: { "raw-payload" },
                prepare: { $0 + "-prepared" },
                commit: { value in
                    committedValue = value
                    playURLState = .loaded
                },
                applyFailure: { msg, _ in playURLState = .failed(msg) },
                defaultFailureMessage: DASHAudioRecovery.exhausted
            )
            XCTAssertEqual(outcome, .committed)
            XCTAssertEqual(committedValue, "raw-payload-prepared")
            XCTAssertEqual(playURLState, .loaded)
        }
    }

    func testVideoRangeSharedFetchCancelDuringIsFinishingFencesStaleLeaseAndCacheRefill() async throws {
        let range = HTTPByteRange(start: 0, endInclusive: 2047)
        let staleData = Data(repeating: 0xEE, count: 2048)

        // Part A: Direct VideoRangeSharedFetch cancel() while isFinishing == true fences joined leases immediately.
        do {
            let fetch = VideoRangeSharedFetch()
            let lease1 = fetch.makeLease()
            let lease2 = try XCTUnwrap(fetch.joinLease())
            let enteredOnComplete = Build1154AsyncSignal()
            let releaseOnComplete = Build1154AsyncSignal()

            fetch.start(loader: { staleData }) { _ in
                enteredOnComplete.signal()
                await releaseOnComplete.wait()
            }

            let waiter1 = Task { () -> Bool in
                do {
                    _ = try await lease1.value
                    return false
                } catch is CancellationError {
                    return true
                } catch {
                    return false
                }
            }
            let waiter2 = Task { () -> Bool in
                do {
                    _ = try await lease2.value
                    return false
                } catch is CancellationError {
                    return true
                } catch {
                    return false
                }
            }

            // Deterministically pause inside onComplete (isFinishing == true, publishedResult == nil).
            await enteredOnComplete.wait()
            fetch.cancel()

            XCTAssertFalse(fetch.isJoinable)
            XCTAssertNil(fetch.joinLease())
            // Joined leases must resolve immediately with CancellationError BEFORE onComplete finishes.
            let cancelled1 = await waiter1.value
            let cancelled2 = await waiter2.value
            XCTAssertTrue(cancelled1)
            XCTAssertTrue(cancelled2)

            // Allow scheduleCompletionCallback to run publish(); stale .success must still be fenced.
            releaseOnComplete.signal()
            await Task.yield()
            let lateLease = fetch.makeLease()
            do {
                _ = try await lateLease.value
                XCTFail("Late lease must receive CancellationError, never stale .success")
            } catch is CancellationError {}
        }

        // Part B: End-to-end VideoRangeCache.clear() during isFinishing == true cancels joined callers and blocks refill.
        do {
            let (cache, dir) = makeCache(label: "finishRaceClear")
            defer { Task { await cache.clear() } }
            let url = try XCTUnwrap(
                URL(string: "https://upos-sz-mirrorali.bilivideo.com/upgcxcode/61/62/121212121/121212121-1-30080.m4s?sign=fin")
            )
            let loaderStarted = Build1154AsyncSignal()
            let releaseLoader = Build1154AsyncSignal()
            let enteredFinishing = Build1154AsyncSignal()
            let releaseFinishing = Build1154AsyncSignal()
            await cache._setBeforeFinishBufferedFetchHookForTesting {
                enteredFinishing.signal()
                await releaseFinishing.wait()
            }

            let primaryTask = Task { () -> Bool in
                do {
                    _ = try await cache.cachedOrFetchWithSource(url: url, range: range) {
                        loaderStarted.signal()
                        await releaseLoader.wait()
                        return staleData
                    }
                    return false
                } catch is CancellationError {
                    return true
                } catch {
                    return false
                }
            }
            await loaderStarted.wait()
            let joinedTask = Task { () -> Bool in
                do {
                    _ = try await cache.cachedOrFetchWithSource(url: url, range: range) {
                        XCTFail("Joined caller should attach to in-flight fetch")
                        return Data()
                    }
                    return false
                } catch is CancellationError {
                    return true
                } catch {
                    return false
                }
            }
            await Task.yield()
            releaseLoader.signal()
            await enteredFinishing.wait()

            // Now VideoRangeSharedFetch.isFinishing == true while pendingFetch is still registered!
            await cache.clear()
            let primaryCancelled = await primaryTask.value
            let joinedCancelled = await joinedTask.value
            XCTAssertTrue(primaryCancelled)
            XCTAssertTrue(joinedCancelled)

            releaseFinishing.signal()
            await cache._setBeforeFinishBufferedFetchHookForTesting(nil)
            await cache.waitForPendingDiskWrites()
            let cachedAfter = await cache.data(url: url, range: range)
            XCTAssertNil(cachedAfter)
            let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            XCTAssertTrue(files.isEmpty)
        }

        // Part C: End-to-end VideoRangeCache.invalidate(urls:) via mirror during isFinishing == true fences stale lease & store.
        do {
            let (cache, dir) = makeCache(label: "finishRaceInvalidate")
            defer { Task { await cache.clear() } }
            let aliURL = try XCTUnwrap(
                URL(string: "https://upos-sz-mirrorali.bilivideo.com/upgcxcode/63/64/343434343/343434343-1-30080.m4s?sign=a")
            )
            let cosURL = try XCTUnwrap(
                URL(string: "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/63/64/343434343/343434343-1-30080.m4s?sign=b")
            )
            let enteredFinishing = Build1154AsyncSignal()
            let releaseFinishing = Build1154AsyncSignal()
            await cache._setBeforeFinishBufferedFetchHookForTesting {
                enteredFinishing.signal()
                await releaseFinishing.wait()
            }

            let primaryTask = Task { () -> Bool in
                do {
                    _ = try await cache.cachedOrFetchWithSource(url: aliURL, range: range) { staleData }
                    return false
                } catch is CancellationError {
                    return true
                } catch {
                    return false
                }
            }
            await enteredFinishing.wait()

            await cache.invalidate(urls: [cosURL.absoluteString])
            let primaryCancelled = await primaryTask.value
            XCTAssertTrue(primaryCancelled)

            releaseFinishing.signal()
            await cache._setBeforeFinishBufferedFetchHookForTesting(nil)
            await cache.waitForPendingDiskWrites()
            let cachedAli = await cache.data(url: aliURL, range: range)
            let cachedCos = await cache.data(url: cosURL, range: range)
            XCTAssertNil(cachedAli)
            XCTAssertNil(cachedCos)
            let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            XCTAssertTrue(files.isEmpty)
        }

        // Part D: Admission-guarded cachedOrFetchWithSource & reserveExternalFetch reject post-invalidation fallback.
        do {
            let (cache, _) = makeCache(label: "admissionGuardFallback")
            defer { Task { await cache.clear() } }
            let urlA = try XCTUnwrap(
                URL(string: "https://cdn-a.example.invalid/stream/989898.m4s?sig=1")
            )
            let urlB = try XCTUnwrap(
                URL(string: "https://cdn-b.example.invalid/stream/989898.m4s?sig=2")
            )
            let admission = await cache.captureAdmissionReceipt(for: [urlA, urlB])
            await cache.invalidate(urls: [urlA.absoluteString])

            let admissionStillValid = await cache.isAdmissionCurrent(admission, for: urlB)
            XCTAssertFalse(admissionStillValid)
            do {
                _ = try await cache.cachedOrFetchWithSource(url: urlB, range: range, admission: admission) {
                    XCTFail("Stale admission must reject fallback fetch before running loader")
                    return staleData
                }
                XCTFail("Expected CancellationError for invalidated admission")
            } catch is CancellationError {}
            do {
                _ = try await cache.reserveExternalFetch(
                    url: urlB, range: range, maxCacheBytes: 4096, admission: admission)
                XCTFail("Expected CancellationError for invalidated admission on reserveExternalFetch")
            } catch is CancellationError {}
        }
    }

    func testFinishBufferedFetchPostEnterPrePublishInterleaveAndPostAwaitEpochRecheck() async throws {
        let range = HTTPByteRange(start: 0, endInclusive: 2047)
        let subrange = HTTPByteRange(start: 256, endInclusive: 1023)
        let staleData = Data(repeating: 0xD4, count: 2048)

        // Part A: clear() after finishBufferedFetch has entered and before waiter publication completes.
        do {
            let (cache, dir) = makeCache(label: "postEnterFinishClear")
            defer { Task { await cache.clear() } }
            let url = try XCTUnwrap(
                URL(string: "https://upos-sz-mirrorali.bilivideo.com/upgcxcode/75/76/135791357/135791357-1-30080.m4s?sign=a")
            )
            let loaderStarted = Build1154AsyncSignal()
            let releaseLoader = Build1154AsyncSignal()
            let enteredFinish = Build1154AsyncSignal()
            let releaseFinish = Build1154AsyncSignal()
            await cache._setAfterEnterFinishBufferedFetchHookForTesting {
                enteredFinish.signal()
                await releaseFinish.wait()
            }

            let primaryTask = Task { () -> Bool in
                do {
                    _ = try await cache.cachedOrFetchWithSource(url: url, range: range) {
                        loaderStarted.signal()
                        await releaseLoader.wait()
                        return staleData
                    }
                    return false
                } catch is CancellationError {
                    return true
                } catch {
                    return false
                }
            }
            await loaderStarted.wait()
            let joinedTask = Task { () -> Bool in
                do {
                    _ = try await cache.cachedOrFetchWithSource(url: url, range: range) {
                        XCTFail("Joined waiter must attach to pending fetch")
                        return Data()
                    }
                    return false
                } catch is CancellationError {
                    return true
                } catch {
                    return false
                }
            }
            try await Task.sleep(nanoseconds: 20_000_000)
            releaseLoader.signal()
            await enteredFinish.wait()

            await cache.clear()
            let primaryCancelled = await primaryTask.value
            let joinedCancelled = await joinedTask.value
            XCTAssertTrue(primaryCancelled)
            XCTAssertTrue(joinedCancelled)

            releaseFinish.signal()
            await cache._setAfterEnterFinishBufferedFetchHookForTesting(nil)
            await cache.waitForPendingDiskWrites()
            let cachedAfter = await cache.data(url: url, range: range)
            XCTAssertNil(cachedAfter)
            let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            XCTAssertTrue(files.isEmpty)
        }

        // Part B: invalidate(urls:) after finishBufferedFetch has entered and before waiter publication completes.
        do {
            let (cache, dir) = makeCache(label: "postEnterFinishInvalidate")
            defer { Task { await cache.clear() } }
            let aliURL = try XCTUnwrap(
                URL(string: "https://upos-sz-mirrorali.bilivideo.com/upgcxcode/75/76/246802468/246802468-1-30080.m4s?sign=a")
            )
            let cosURL = try XCTUnwrap(
                URL(string: "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/75/76/246802468/246802468-1-30080.m4s?sign=b")
            )
            let loaderStarted = Build1154AsyncSignal()
            let releaseLoader = Build1154AsyncSignal()
            let enteredFinish = Build1154AsyncSignal()
            let releaseFinish = Build1154AsyncSignal()
            await cache._setAfterEnterFinishBufferedFetchHookForTesting {
                enteredFinish.signal()
                await releaseFinish.wait()
            }

            let primaryTask = Task { () -> Bool in
                do {
                    _ = try await cache.cachedOrFetchWithSource(url: aliURL, range: range) {
                        loaderStarted.signal()
                        await releaseLoader.wait()
                        return staleData
                    }
                    return false
                } catch is CancellationError {
                    return true
                } catch {
                    return false
                }
            }
            await loaderStarted.wait()
            let containingWaiter = Task { () -> Bool in
                do {
                    _ = try await cache.cachedOrFetchWithSource(url: cosURL, range: subrange) {
                        XCTFail("Containing waiter must attach to pending fetch")
                        return Data()
                    }
                    return false
                } catch is CancellationError {
                    return true
                } catch {
                    return false
                }
            }
            try await Task.sleep(nanoseconds: 20_000_000)
            releaseLoader.signal()
            await enteredFinish.wait()

            await cache.invalidate(urls: [cosURL.absoluteString])
            let primaryCancelled = await primaryTask.value
            let containingCancelled = await containingWaiter.value
            XCTAssertTrue(primaryCancelled)
            XCTAssertTrue(containingCancelled)

            releaseFinish.signal()
            await cache._setAfterEnterFinishBufferedFetchHookForTesting(nil)
            await cache.waitForPendingDiskWrites()
            let cachedAli = await cache.data(url: aliURL, range: range)
            let cachedCos = await cache.data(url: cosURL, range: range)
            XCTAssertNil(cachedAli)
            XCTAssertNil(cachedCos)
            let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            XCTAssertTrue(files.isEmpty)
        }

        // Part C: Post-await lease.value epoch recheck throws CancellationError if invalidated before returning.
        do {
            let (cache, dir) = makeCache(label: "postAwaitLeaseRecheck")
            defer { Task { await cache.clear() } }
            let url = try XCTUnwrap(
                URL(string: "https://upos-sz-mirrorali.bilivideo.com/upgcxcode/77/78/975319753/975319753-1-30080.m4s?sign=a")
            )
            let loaderStarted = Build1154AsyncSignal()
            let releaseLoader = Build1154AsyncSignal()
            let afterAwaitReached = Build1154AsyncSignal(requiredSignals: 3)
            let releaseAfterAwait = Build1154AsyncSignal()
            await cache._setAfterAwaitBufferedLeaseHookForTesting {
                afterAwaitReached.signal()
                await releaseAfterAwait.wait()
            }

            let ownerTask = Task { () -> Bool in
                do {
                    _ = try await cache.cachedOrFetchWithSource(url: url, range: range) {
                        loaderStarted.signal()
                        await releaseLoader.wait()
                        return staleData
                    }
                    return false
                } catch is CancellationError {
                    return true
                } catch {
                    return false
                }
            }
            await loaderStarted.wait()
            let exactJoinTask = Task { () -> Bool in
                do {
                    _ = try await cache.cachedOrFetchWithSource(url: url, range: range) {
                        XCTFail("Exact join should not invoke loader")
                        return Data()
                    }
                    return false
                } catch is CancellationError {
                    return true
                } catch {
                    return false
                }
            }
            let containingJoinTask = Task { () -> Bool in
                do {
                    _ = try await cache.cachedOrFetchWithSource(url: url, range: subrange) {
                        XCTFail("Containing join should not invoke loader")
                        return Data()
                    }
                    return false
                } catch is CancellationError {
                    return true
                } catch {
                    return false
                }
            }
            try await Task.sleep(nanoseconds: 20_000_000)
            releaseLoader.signal()
            await afterAwaitReached.wait()

            await cache.invalidate(urls: [url.absoluteString])
            releaseAfterAwait.signal()

            let ownerCancelled = await ownerTask.value
            let exactCancelled = await exactJoinTask.value
            let containingCancelled = await containingJoinTask.value
            XCTAssertTrue(ownerCancelled)
            XCTAssertTrue(exactCancelled)
            XCTAssertTrue(containingCancelled)

            await cache._setAfterAwaitBufferedLeaseHookForTesting(nil)
            await cache.waitForPendingDiskWrites()
            let cachedAfter = await cache.data(url: url, range: range)
            XCTAssertNil(cachedAfter)
            let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            XCTAssertTrue(files.isEmpty)
        }
    }

    func testFinishExternalFetchInvalidatedCanonicalDistinctResponderRejectsWaitersAndCache() async throws {
        let (cache, dir) = makeCache()
        defer { Task { await cache.clear() } }

        let range = HTTPByteRange(start: 0, endInclusive: 2047)
        let payload = Data(repeating: 0xB7, count: 2048)
        let nominalURL = try XCTUnwrap(
            URL(string: "https://nominal-origin.example.invalid/stream/864208642.m4s?sig=1")
        )
        let resolvedURL = try XCTUnwrap(
            URL(string: "https://responder-redirect.example.invalid/stream/864208642.m4s?sig=2")
        )

        let admission = await cache.captureAdmissionReceipt(for: [nominalURL, resolvedURL])
        guard case .reserved(let token) = try await cache.reserveExternalFetch(
            url: nominalURL, range: range, maxCacheBytes: 4096, admission: admission)
        else { return XCTFail("Expected external reservation") }
        guard case .pending(let joinedLease) =
            await cache.reserveExternalFetch(url: nominalURL, range: range, maxCacheBytes: 4096)
        else { return XCTFail("Expected joined waiter lease") }

        let joinedWaiter = Task { () -> Bool in
            do {
                _ = try await joinedLease.value
                return false
            } catch is CancellationError {
                return true
            } catch {
                return false
            }
        }
        await Task.yield()

        // Invalidate ONLY canonical-distinct actual responder resolvedURL midstream (NOT nominalURL).
        await cache.invalidate(urls: [resolvedURL.absoluteString])

        let accepted = await cache.finishExternalFetch(
            token, data: payload, aliasURL: resolvedURL, aliasAdmission: admission)
        XCTAssertFalse(accepted)
        let waiterCancelled = await joinedWaiter.value
        XCTAssertTrue(waiterCancelled)

        await cache.waitForPendingDiskWrites()
        let nominalCached = await cache.data(url: nominalURL, range: range)
        let resolvedCached = await cache.data(url: resolvedURL, range: range)
        XCTAssertNil(nominalCached)
        XCTAssertNil(resolvedCached)
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        XCTAssertTrue(files.isEmpty)
    }
}
