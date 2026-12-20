import CoreGraphics
import Foundation
import XCTest

@testable import bili

final class MemoryStorageLifecycleOptimizationTests: XCTestCase {
    // MARK: - 1. MPVDemuxerBufferPolicy

    func testMPVDemuxerBufferPolicyNormalAndConstrainedValues() {
        let normal = MPVDemuxerBufferPolicy.configuration(prefersConservativePlayback: false)
        XCTAssertEqual(normal.maxBytes, 67_108_864)
        XCTAssertEqual(normal.maxBackBytes, 16_777_216)
        XCTAssertEqual(normal.cacheSecs, 20)

        let constrained = MPVDemuxerBufferPolicy.configuration(prefersConservativePlayback: true)
        XCTAssertEqual(constrained.maxBytes, 29_360_128)
        XCTAssertEqual(constrained.maxBackBytes, 8_388_608)
        XCTAssertEqual(constrained.cacheSecs, 12)
    }

    // MARK: - 2. LivePlaybackStallWatchdogDecision

    func testLivePlaybackStallWatchdogDecisionStopsWhenInvalidAndSwitchesOnStall() {
        XCTAssertFalse(
            LivePlaybackStallWatchdogDecision.shouldStart(
                hasOwner: false, hasViewModel: true, isCurrentGeneration: true,
                matchesActivePlayer: true, hasPresentedPlayback: true, isActive: true))
        XCTAssertFalse(
            LivePlaybackStallWatchdogDecision.shouldStart(
                hasOwner: true, hasViewModel: false, isCurrentGeneration: true,
                matchesActivePlayer: true, hasPresentedPlayback: true, isActive: true))
        XCTAssertFalse(
            LivePlaybackStallWatchdogDecision.shouldStart(
                hasOwner: true, hasViewModel: true, isCurrentGeneration: false,
                matchesActivePlayer: true, hasPresentedPlayback: true, isActive: true))
        XCTAssertFalse(
            LivePlaybackStallWatchdogDecision.shouldStart(
                hasOwner: true, hasViewModel: true, isCurrentGeneration: true,
                matchesActivePlayer: false, hasPresentedPlayback: true, isActive: true))
        XCTAssertFalse(
            LivePlaybackStallWatchdogDecision.shouldStart(
                hasOwner: true, hasViewModel: true, isCurrentGeneration: true,
                matchesActivePlayer: true, hasPresentedPlayback: true, isActive: false))
        XCTAssertTrue(
            LivePlaybackStallWatchdogDecision.shouldStart(
                hasOwner: true, hasViewModel: true, isCurrentGeneration: true,
                matchesActivePlayer: true, hasPresentedPlayback: true, isActive: true))

        XCTAssertEqual(
            LivePlaybackStallWatchdogDecision.evaluate(
                hasOwner: false, hasViewModel: true, isCurrentGeneration: true,
                matchesActivePlayer: true, isActive: true, hasError: false, wantsAutoplay: true,
                isBuffering: true, currentTime: 10, lastTime: 10, previousStalledChecks: 1,
                hasFallbackCandidate: true
            ).decision,
            .stop)
        XCTAssertEqual(
            LivePlaybackStallWatchdogDecision.evaluate(
                hasOwner: true, hasViewModel: true, isCurrentGeneration: false,
                matchesActivePlayer: true, isActive: true, hasError: false, wantsAutoplay: true,
                isBuffering: true, currentTime: 10, lastTime: 10, previousStalledChecks: 1,
                hasFallbackCandidate: true
            ).decision,
            .stop)
        // Backgrounding while room stays open resets stalledChecks and waits (does not permanently kill watchdog).
        let backgrounded = LivePlaybackStallWatchdogDecision.evaluate(
            hasOwner: true, hasViewModel: true, isCurrentGeneration: true,
            matchesActivePlayer: true, isActive: false, hasError: false, wantsAutoplay: true,
            isBuffering: true, currentTime: 10, lastTime: 10, previousStalledChecks: 1,
            hasFallbackCandidate: true)
        XCTAssertEqual(backgrounded.decision, .wait)
        XCTAssertEqual(backgrounded.stalledChecks, 0)

        let firstStall = LivePlaybackStallWatchdogDecision.evaluate(
            hasOwner: true, hasViewModel: true, isCurrentGeneration: true,
            matchesActivePlayer: true, isActive: true, hasError: false, wantsAutoplay: true,
            isBuffering: true, currentTime: 10, lastTime: 10, previousStalledChecks: 0,
            hasFallbackCandidate: true)
        XCTAssertEqual(firstStall.decision, .wait)
        XCTAssertEqual(firstStall.stalledChecks, 1)

        let secondStall = LivePlaybackStallWatchdogDecision.evaluate(
            hasOwner: true, hasViewModel: true, isCurrentGeneration: true,
            matchesActivePlayer: true, isActive: true, hasError: false, wantsAutoplay: true,
            isBuffering: false, currentTime: 10.05, lastTime: firstStall.lastTime,
            previousStalledChecks: firstStall.stalledChecks, hasFallbackCandidate: true)
        XCTAssertEqual(secondStall.decision, .switchRoute)
        XCTAssertEqual(secondStall.stalledChecks, 2)
    }

    // MARK: - 3. MemoryPressureEvictionCoordinator & HLSRenditionCache memory-only clear

    func testMemoryPressureEvictionCoordinatorClearsExpectedCaches() async throws {
        let decodedKey = "https://api.bilibili.com/x/test/memory-eviction"
        let commentOID = "999999123"
        let commentPage = try JSONDecoder.bili.decode(
            CommentPage.self,
            from: Data(#"{"replies":[{"rpid":1,"like":1,"content":{"message":"evict"}}]}"#.utf8))
        let imageURL = try XCTUnwrap(URL(string: "https://i0.hdslb.com/bfs/archive/eviction-test.jpg"))
        let imageRequest = URLRequest(url: imageURL)
        let imageResponse = try XCTUnwrap(
            HTTPURLResponse(
                url: imageURL, statusCode: 200, httpVersion: nil,
                headerFields: ["Cache-Control": "max-age=3600", "Content-Type": "image/jpeg"]))
        let cachedImageResponse = CachedURLResponse(response: imageResponse, data: Data(repeating: 0xAA, count: 64))

        BiliAPIDecodedObjectCache.shared.store(
            "payload", for: decodedKey, policy: BiliAPIResponseCachePolicy(freshTTL: 60, staleTTL: 120))
        BiliCommentFirstPageCache.shared.store(commentPage, oid: commentOID, type: 1, sort: .hot)
        BiliURLSessionFactory.imageURLCache.storeCachedResponse(cachedImageResponse, for: imageRequest)
        defer {
            BiliURLSessionFactory.imageURLCache.removeCachedResponse(for: imageRequest)
            BiliAPIDecodedObjectCache.shared.invalidate(baseKey: decodedKey)
            BiliCommentFirstPageCache.shared.invalidate(oid: commentOID, type: 1)
        }

        await MemoryPressureEvictionCoordinator.evictNow(level: .warning, cleansTemporaryFiles: false)
        XCTAssertNil(BiliAPIDecodedObjectCache.shared.freshValue(for: decodedKey, as: String.self))
        XCTAssertNil(BiliCommentFirstPageCache.shared.page(oid: commentOID, type: 1, sort: .hot))
        XCTAssertNotNil(BiliURLSessionFactory.imageURLCache.cachedResponse(for: imageRequest))

        await MemoryPressureEvictionCoordinator.evictNow(level: .critical, cleansTemporaryFiles: false)
        XCTAssertNil(BiliURLSessionFactory.imageURLCache.cachedResponse(for: imageRequest))
    }

    func testHLSRenditionCacheClearMemoryPreservesDiskEntry() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("HLSRenditionMemClear.\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let cache = HLSRenditionCache(rootURL: tempRoot)
        let sourceURL = try XCTUnwrap(URL(string: "https://upos-sz-mirrorcos.bilivideo.com/test/video.m4s"))
        let ref = SIDXParser.Reference(
            range: HTTPByteRange(start: 2048, endInclusive: 8191),
            duration: 4.0, startTime: 0, startTimeTicks: 0, timescale: 90_000)
        let sample = HLSRendition(
            sourceURL: sourceURL, fallbackSourceURLs: [], mediaType: .video, quality: 80,
            initialization: HTTPByteRange(start: 0, endInclusive: 1023), initializationData: Data([0, 0, 0, 1]),
            references: [ref], targetDuration: 4.0, bandwidth: 2_000_000, codec: "hvc1.1.6.L120.B0",
            mediaTimeOffset: 0, baseMediaDecodeTimeOffsetTicks: 0, dynamicRange: .sdr,
            dolbyVisionConfiguration: nil, videoColorInformation: nil, hlsBaseLayerCodec: nil,
            dimensions: CGSize(width: 1920, height: 1080), frameRate: 60)

        let key = "hls-mem-clear-test-key"
        let first = try await cache.cachedOrBuild(for: key) { sample }
        XCTAssertEqual(first.state, .miss)
        await cache.waitForPendingDiskWrites()

        let hitBeforeClear = try await cache.cachedOrBuild(for: key) { sample }
        XCTAssertEqual(hitBeforeClear.state, .hit)

        await cache.clearMemoryCache()
        let hitAfterClear = try await cache.cachedOrBuild(for: key) { sample }
        XCTAssertEqual(hitAfterClear.state, .disk)
    }

    // MARK: - 4. HomeGuestRecommendState caching & single-write pruning

    func testHomeGuestRecommendStateCachesInMemoryAndAvoidsDoubleWriteOnPruneAndRecord() throws {
        let originalData = UserDefaults.standard.data(forKey: HomeGuestRecommendState.exposureKey)
        defer {
            if let originalData {
                UserDefaults.standard.set(originalData, forKey: HomeGuestRecommendState.exposureKey)
            } else {
                UserDefaults.standard.removeObject(forKey: HomeGuestRecommendState.exposureKey)
            }
            HomeGuestRecommendState.resetCacheForTesting()
        }

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let expired = HomeGuestRecommendState.ExposureEntry(
            id: "BV_EXPIRED", exposedAt: now.addingTimeInterval(-HomeGuestRecommendState.maxExposureAge - 60))
        let fresh = HomeGuestRecommendState.ExposureEntry(
            id: "BV_FRESH", exposedAt: now.addingTimeInterval(-60))
        let seeded = try JSONEncoder.bili.encode(HomeGuestRecommendState.ExposureSnapshot(entries: [expired, fresh]))
        UserDefaults.standard.set(seeded, forKey: HomeGuestRecommendState.exposureKey)
        HomeGuestRecommendState.resetCacheForTesting()

        let newVideo = try HomeFeedbackTestData.video(id: 777)
        HomeGuestRecommendState.recordExposure([newVideo], now: now)
        HomeGuestRecommendState.flushPendingPersistence()

        let metrics = HomeGuestRecommendState.persistenceMetricsForTesting()
        XCTAssertEqual(metrics.encodeCount, 1)
        XCTAssertEqual(metrics.writeCount, 1)

        let recentIDs = HomeGuestRecommendState.recentExposureIDs(now: now)
        XCTAssertFalse(recentIDs.contains("BV_EXPIRED"))
        XCTAssertTrue(recentIDs.contains("BV_FRESH"))
        XCTAssertTrue(recentIDs.contains(newVideo.id))
    }

    // MARK: - 5. LibraryStore.recordPlaybackProgress coalescing

    @MainActor func testRecordPlaybackProgressSkipsRedundantWriteForSubSecondDelta() async throws {
        let suite = "MemoryStorageLifecycleOptimizationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let library = LibraryStore(userDefaults: defaults)
        let video = try HomeFeedbackTestData.video(id: 42)
        library.recordPlaybackProgress(video: video, cid: 123, progress: 45.0, duration: 300)
        await library.playbackProgressStorage.waitForPendingOperations()
        XCTAssertEqual(library.localPlaybackResumeTime(for: video, cid: 123, duration: 300), 45.0)

        // Sub-second progress delta with matching cid and duration should be skipped.
        library.recordPlaybackProgress(video: video, cid: 123, progress: 45.6, duration: 300)
        await library.playbackProgressStorage.waitForPendingOperations()
        XCTAssertEqual(library.localPlaybackResumeTime(for: video, cid: 123, duration: 300), 45.0)

        // Delta >= 1.0s must persist immediately.
        library.recordPlaybackProgress(video: video, cid: 123, progress: 46.2, duration: 300)
        await library.playbackProgressStorage.waitForPendingOperations()
        XCTAssertEqual(library.localPlaybackResumeTime(for: video, cid: 123, duration: 300), 46.2)

        // CID change must persist even when progress delta is < 1.0s.
        library.recordPlaybackProgress(video: video, cid: 456, progress: 46.2, duration: 300)
        await library.playbackProgressStorage.waitForPendingOperations()
        XCTAssertEqual(library.localPlaybackResumeTime(for: video, cid: 456, duration: 300), 46.2)
    }
}
