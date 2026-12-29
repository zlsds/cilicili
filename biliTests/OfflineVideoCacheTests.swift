import Foundation
import XCTest

@testable import bili

final class OfflineVideoCacheTests: XCTestCase {
    private var tempRoot: URL!

    override func setUp() {
        super.setUp()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("OfflineVideoCacheTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        tempRoot = nil
        super.tearDown()
    }

    private func makeMP4Bytes(totalLength: Int = 256) -> Data {
        var bytes = [UInt8](repeating: 0xAA, count: max(16, totalLength))
        // 4-byte box size + "ftyp" + "isom"
        bytes[0] = 0x00; bytes[1] = 0x00; bytes[2] = 0x00; bytes[3] = 0x18
        bytes[4] = 0x66; bytes[5] = 0x74; bytes[6] = 0x79; bytes[7] = 0x70
        bytes[8] = 0x69; bytes[9] = 0x73; bytes[10] = 0x6F; bytes[11] = 0x6D
        return Data(bytes)
    }

    private func makeSampleEntry(
        bvid: String = "BV1xx411c7mD",
        cid: Int = 1001,
        status: OfflineCacheStatus = .completed,
        videoFileName: String = "video.mp4",
        audioFileName: String? = "audio.m4a",
        initRange: String? = "0-700",
        indexRange: String? = "701-1200"
    ) -> OfflineVideoEntry {
        let videoTrack = OfflineTrackMetadata(
            relativeFileName: videoFileName,
            expectedBytes: 256,
            downloadedBytes: 256,
            codec: "avc1.640028",
            codecid: 7,
            bandwidth: 2_500_000,
            width: 1920,
            height: 1080,
            frameRate: "30",
            mimeType: "video/mp4",
            initializationRange: initRange,
            indexRange: indexRange,
            etag: "\"v-etag\"",
            identityHash: "vid-hash-\(cid)")
        let audioTrack = audioFileName.map {
            OfflineTrackMetadata(
                relativeFileName: $0,
                expectedBytes: 128,
                downloadedBytes: 128,
                codec: "mp4a.40.2",
                codecid: nil,
                bandwidth: 128_000,
                width: nil,
                height: nil,
                frameRate: nil,
                mimeType: "audio/mp4",
                initializationRange: "0-500",
                indexRange: "501-900",
                etag: "\"a-etag\"",
                identityHash: "aud-hash-\(cid)")
        }
        return OfflineVideoEntry(
            bvid: bvid,
            aid: 42,
            cid: cid,
            title: "测试离线视频",
            partTitle: "第一部分",
            pageIndex: 1,
            pageCount: 2,
            uploaderName: "测试 UP",
            uploaderMID: 888,
            durationSeconds: 180,
            quality: 80,
            qualityLabel: "1080P 高清",
            audioQuality: 30280,
            dynamicRangeRawValue: BiliVideoDynamicRange.sdr.rawValue,
            coverRelativePath: nil,
            hasDanmaku: false,
            danmakuSegmentCount: 0,
            status: status,
            videoTrack: videoTrack,
            audioTrack: audioTrack,
            totalBytes: audioTrack == nil ? 256 : 384,
            lastPlaybackPosition: 42.5)
    }

    @MainActor
    private func writeMediaFiles(for entry: OfflineVideoEntry, in store: OfflineVideoCacheStore) throws {
        let dir = store.ensureEntryDirectory(for: entry)
        if let videoName = entry.videoTrack?.relativeFileName {
            try makeMP4Bytes(totalLength: 256).write(to: dir.appendingPathComponent(videoName))
        }
        if let audioName = entry.audioTrack?.relativeFileName {
            try makeMP4Bytes(totalLength: 128).write(to: dir.appendingPathComponent(audioName))
        }
    }

    // MARK: - 1. Backup exclusion

    @MainActor
    func testRootDirectoryIsExcludedFromBackup() throws {
        let store = OfflineVideoCacheStore(rootDirectory: tempRoot)
        let values = try store.rootDirectory.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
    }

    // MARK: - 2. Atomic manifest save & reload

    @MainActor
    func testManifestAtomicSaveAndReload() async throws {
        let store = OfflineVideoCacheStore(rootDirectory: tempRoot)
        let entry = makeSampleEntry()
        try writeMediaFiles(for: entry, in: store)
        store.upsertEntry(entry)
        await store.flushPendingSaves()

        let reloaded = OfflineVideoCacheStore(rootDirectory: tempRoot)
        let loaded = reloaded.entry(bvid: entry.bvid, cid: entry.cid)
        XCTAssertNotNil(loaded)
        XCTAssertEqual(loaded?.status, .completed)
        XCTAssertEqual(loaded?.title, "测试离线视频")
        XCTAssertEqual(loaded?.lastPlaybackPosition, 42.5)
        XCTAssertEqual(loaded?.videoTrack?.initializationRange, "0-700")
        XCTAssertEqual(loaded?.videoTrack?.indexRange, "701-1200")
    }

    // MARK: - 3. Corrupt manifest fallback to backup

    @MainActor
    func testCorruptManifestFallsBackToBackup() async throws {
        let store = OfflineVideoCacheStore(rootDirectory: tempRoot)
        let entry = makeSampleEntry(bvid: "BV1backup0001", cid: 2002)
        try writeMediaFiles(for: entry, in: store)
        store.upsertEntry(entry)
        await store.flushPendingSaves()

        let manifestURL = tempRoot.appendingPathComponent(OfflineVideoCacheStore.manifestFileName)
        try Data("{corrupt json!!!".utf8).write(to: manifestURL, options: .atomic)

        let recovered = OfflineVideoCacheStore(rootDirectory: tempRoot)
        XCTAssertEqual(recovered.entries.count, 1)
        XCTAssertEqual(recovered.completedEntry(bvid: "BV1backup0001", cid: 2002)?.id, entry.id)
    }

    // MARK: - 4. Missing-file reconciliation

    @MainActor
    func testMissingMediaFileMarksCompletedEntryFailed() async throws {
        let store = OfflineVideoCacheStore(rootDirectory: tempRoot)
        let entry = makeSampleEntry(bvid: "BV1missing001", cid: 3003, status: .completed)
        // Intentionally do NOT write media files to disk
        store.upsertEntry(entry)
        await store.flushPendingSaves()

        let reloaded = OfflineVideoCacheStore(rootDirectory: tempRoot)
        let reconciled = reloaded.entry(bvid: "BV1missing001", cid: 3003)
        XCTAssertEqual(reconciled?.status, .failed)
        XCTAssertNil(reconciled.flatMap { reloaded.completedEntry(bvid: $0.bvid, cid: $0.cid) })
    }

    // MARK: - 5. Validation policies

    func testMediaMagicHeaderValidation() {
        XCTAssertTrue(OfflineDownloadValidationPolicy.hasValidMediaMagicHeader(makeMP4Bytes(totalLength: 32)))
        XCTAssertTrue(OfflineDownloadValidationPolicy.hasValidMediaMagicHeader(Data([0x46, 0x4C, 0x56, 0x01, 0x05])))
        XCTAssertFalse(OfflineDownloadValidationPolicy.hasValidMediaMagicHeader(Data("<html>403 Forbidden</html>".utf8)))
        XCTAssertFalse(OfflineDownloadValidationPolicy.hasValidMediaMagicHeader(Data([0x00, 0x01])))
    }

    func testContentRangeParsing() {
        let ok = OfflineDownloadValidationPolicy.matchesContentRange("bytes 0-1023/4096", expectedOffset: 0)
        XCTAssertEqual(ok?.start, 0)
        XCTAssertEqual(ok?.total, 4096)

        let wildcard = OfflineDownloadValidationPolicy.matchesContentRange("bytes 1024-2047/*", expectedOffset: 1024)
        XCTAssertEqual(wildcard?.start, 1024)
        XCTAssertNil(wildcard?.total)

        XCTAssertNil(OfflineDownloadValidationPolicy.matchesContentRange("bytes 100-200/4096", expectedOffset: 0))
        XCTAssertNil(OfflineDownloadValidationPolicy.matchesContentRange("items 0-10/20", expectedOffset: 0))
        XCTAssertNil(OfflineDownloadValidationPolicy.matchesContentRange(nil, expectedOffset: 0))
    }

    func testIdentityHashStripsSignedQueryParameters() {
        let hashA = OfflineDownloadValidationPolicy.computeTrackIdentityHash(
            urlPath: "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/12/34/56-1-30080.m4s?e=111&token=abc&deadline=999",
            id: 80,
            codecs: "avc1.640028",
            bandwidth: 2_500_000,
            initRange: "0-700",
            indexRange: "701-1200")
        let hashB = OfflineDownloadValidationPolicy.computeTrackIdentityHash(
            urlPath: "https://upos-sz-mirrorhw.bilivideo.com/upgcxcode/12/34/56-1-30080.m4s?e=222&token=xyz#frag",
            id: 80,
            codecs: "avc1.640028",
            bandwidth: 2_500_000,
            initRange: "0-700",
            indexRange: "701-1200")
        let hashC = OfflineDownloadValidationPolicy.computeTrackIdentityHash(
            urlPath: "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/12/34/56-1-30064.m4s?e=111",
            id: 64,
            codecs: "avc1.640028",
            bandwidth: 1_500_000,
            initRange: "0-700",
            indexRange: "701-1200")
        XCTAssertEqual(hashA.count, 64)
        XCTAssertEqual(hashA, hashB)
        XCTAssertNotEqual(hashA, hashC)
    }

    // MARK: - 6. readLocalByteRange

    func testReadLocalByteRangeExtractsExactSlice() throws {
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        let fileURL = tempRoot.appendingPathComponent("sample.bin")
        let source = Data((0..<128).map { UInt8($0) })
        try source.write(to: fileURL)

        let head = try LocalHLSBridge.readLocalByteRange(HTTPByteRange(start: 0, endInclusive: 15), from: fileURL)
        XCTAssertEqual(head, source.subdata(in: 0..<16))

        let mid = try LocalHLSBridge.readLocalByteRange(HTTPByteRange(start: 20, endInclusive: 39), from: fileURL)
        XCTAssertEqual(mid, source.subdata(in: 20..<40))

        let tail = try LocalHLSBridge.readLocalByteRange(HTTPByteRange(start: 100, endInclusive: .max), from: fileURL)
        XCTAssertEqual(tail, source.subdata(in: 100..<128))
    }

    // MARK: - 7. resolveOfflinePlayVariant

    @MainActor
    func testResolveOfflinePlayVariantReturnsFileURLsAndSegmentBase() throws {
        let store = OfflineVideoCacheStore(rootDirectory: tempRoot)
        let entry = makeSampleEntry(bvid: "BV1dash00001", cid: 4004)
        try writeMediaFiles(for: entry, in: store)
        store.upsertEntry(entry)

        let variant = store.resolveOfflinePlayVariant(for: entry)
        XCTAssertNotNil(variant)
        XCTAssertEqual(variant?.videoURL?.isFileURL, true)
        XCTAssertEqual(variant?.audioURL?.isFileURL, true)
        XCTAssertEqual(variant?.videoStream?.segmentBase?.initialization, "0-700")
        XCTAssertEqual(variant?.videoStream?.segmentBase?.indexRange, "701-1200")
        XCTAssertEqual(variant?.audioStream?.segmentBase?.initialization, "0-500")
        XCTAssertEqual(variant?.audioStream?.segmentBase?.indexRange, "501-900")
        XCTAssertEqual(variant?.badge, "离线")
    }

    @MainActor
    func testExplicitLocalPlaybackRequiresBothFilesAndExactProgressOwner() throws {
        let store=OfflineVideoCacheStore(rootDirectory:tempRoot)
        let entry=makeSampleEntry(bvid:"BV1offline001",cid:4123)
        let second=makeSampleEntry(bvid:entry.bvid,cid:4124)
        let dir=store.ensureEntryDirectory(for:entry)
        let videoURL=dir.appendingPathComponent(try XCTUnwrap(entry.videoTrack?.relativeFileName))
        try makeMP4Bytes(totalLength:256).write(to:videoURL)
        store.upsertEntry(entry,persist:false)
        XCTAssertNil(store.verifiedExplicitLocalPlayback(bvid:entry.bvid,cid:entry.cid),
                     "a completed DASH manifest without its audio file cannot enter local playback")
        let audioURL=dir.appendingPathComponent(try XCTUnwrap(entry.audioTrack?.relativeFileName))
        try makeMP4Bytes(totalLength:128).write(to:audioURL)
        try writeMediaFiles(for:second,in:store)
        store.upsertEntry(second,persist:false)
        let (_,variant)=try XCTUnwrap(store.verifiedExplicitLocalPlayback(bvid:entry.bvid,cid:entry.cid))
        let (_,secondVariant)=try XCTUnwrap(store.verifiedExplicitLocalPlayback(bvid:second.bvid,cid:second.cid))
        XCTAssertEqual(variant.videoURL,videoURL)
        XCTAssertEqual(variant.audioURL,audioURL)
        XCTAssertNil(store.verifiedExplicitLocalPlayback(bvid:"other",cid:entry.cid))
        XCTAssertFalse(store.saveExplicitLocalProgress(entryID:entry.id,bvid:"other",videoURL:videoURL,audioURL:audioURL,time:90))
        XCTAssertFalse(store.saveExplicitLocalProgress(entryID:entry.id,bvid:entry.bvid,videoURL:secondVariant.videoURL,audioURL:secondVariant.audioURL,time:90))
        XCTAssertFalse(store.saveExplicitLocalProgress(entryID:entry.id,bvid:entry.bvid,videoURL:videoURL,audioURL:nil,time:90))
        XCTAssertEqual(store.entry(id:entry.id)?.lastPlaybackPosition,42.5)
        XCTAssertTrue(store.saveExplicitLocalProgress(entryID:entry.id,bvid:entry.bvid,videoURL:videoURL,audioURL:audioURL,time:90))
        XCTAssertEqual(store.entry(id:entry.id)?.lastPlaybackPosition,90)
        XCTAssertEqual(store.entry(id:second.id)?.lastPlaybackPosition,42.5)
    }

    @MainActor
    func testExplicitOfflineMiniClaimsOnlyExactCurrentLocalPlayerAndNeverGenericOpening() throws {
        let store=OfflineVideoCacheStore(rootDirectory:tempRoot)
        let entry=makeSampleEntry(bvid:"BV1offlineMini",cid:8111)
        let sibling=makeSampleEntry(bvid:entry.bvid,cid:8112)
        try writeMediaFiles(for:entry,in:store);try writeMediaFiles(for:sibling,in:store)
        store.upsertEntry(entry,persist:false);store.upsertEntry(sibling,persist:false)
        let (_,variant)=try XCTUnwrap(store.verifiedExplicitLocalPlayback(bvid:entry.bvid,cid:entry.cid))
        let (_,otherVariant)=try XCTUnwrap(store.verifiedExplicitLocalPlayback(bvid:sibling.bvid,cid:sibling.cid))
        let video=entry.toVideoItem()
        let suite="cc.bili.tests.offlineMini.\(UUID().uuidString)"
        let defaults=try XCTUnwrap(UserDefaults(suiteName:suite))
        let library=LibraryStore(userDefaults:defaults)
        let account=SessionStore(keychain:.inMemory(service:suite))
        let api=BiliAPIClient(session:URLSession(configuration:.ephemeral),sessionStore:account,
            libraryStore:library,homeRecommendDiagnosticsStore:.shared)
        let coordinator=InAppMiniPlayerCoordinator(userDefaults:defaults)
        let player=PlayerStateViewModel(videoURL:variant.videoURL,audioURL:variant.audioURL,
            videoStream:variant.videoStream,audioStream:variant.audioStream,title:video.title,
            referer:"https://www.bilibili.com/",metricsID:video.bvid,engine:PlayerLifecycleEngineSpy(isPlaying:false))
        let impostor=PlayerStateViewModel(videoURL:otherVariant.videoURL,audioURL:otherVariant.audioURL,
            videoStream:otherVariant.videoStream,audioStream:otherVariant.audioStream,title:video.title,
            referer:"https://www.bilibili.com/",metricsID:video.bvid,engine:PlayerLifecycleEngineSpy(isPlaying:false))
        defer { coordinator.close(flushHistory:false);player.stop(reason:.navigation);impostor.stop(reason:.navigation)
            defaults.removePersistentDomain(forName:suite) }
        player.explicitOfflineProgressEntryID=entry.id
        impostor.explicitOfflineProgressEntryID=entry.id // marker alone cannot prove the actual local file
        func session(_ player:PlayerStateViewModel)->SystemMiniPlayerCoordinator.RetainedSession {
            .init(video:video,selectedCID:entry.cid,playVariants:[variant],selectedPlayVariant:variant,
                currentPlayURLData:nil,isDanmakuEnabled:true,hasResolvedDetailMetadata:true,
                stablePlayerIdentity:video.bvid,playerViewModel:player,recordsPlaybackHistory:false,
                api:api,libraryStore:library)
        }
        let retained=session(player)
        let route=try XCTUnwrap(retained.verifiedExplicitOfflineRoute(in:store))
        XCTAssertTrue(SystemMiniPlayerCoordinator.matchesExplicitOffline(session:retained,route:route,store:store))
        XCTAssertFalse(SystemMiniPlayerCoordinator.matches(session:retained,targetVideo:video,explicitCID:entry.cid))
        XCTAssertNil(session(impostor).verifiedExplicitOfflineRoute(in:store))
        XCTAssertTrue(coordinator.begin(with:retained))
        let wrongOwner=ExplicitOfflineRetainedRoute(video:video,cid:entry.cid,entryID:entry.id,playerOwnerID:UUID())
        let wrongCID=ExplicitOfflineRetainedRoute(video:video,cid:sibling.cid,entryID:entry.id,playerOwnerID:route.playerOwnerID)
        let wrongEntry=ExplicitOfflineRetainedRoute(video:video,cid:entry.cid,entryID:sibling.id,playerOwnerID:route.playerOwnerID)
        for stale in [wrongOwner,wrongCID,wrongEntry] {
            XCTAssertNil(coordinator.claimExplicitOfflineSession(stale,store:store))
            XCTAssertTrue(coordinator.activeSession?.playerViewModel===player)
        }
        let audio=try XCTUnwrap(variant.audioURL),moved=tempRoot.appendingPathComponent("moved.m4a")
        try FileManager.default.moveItem(at:audio,to:moved)
        XCTAssertNil(coordinator.claimExplicitOfflineSession(route,store:store))
        XCTAssertTrue(coordinator.activeSession?.playerViewModel===player)
        try FileManager.default.moveItem(at:moved,to:audio)
        let claimed=try XCTUnwrap(coordinator.claimExplicitOfflineSession(route,store:store))
        XCTAssertTrue(claimed.playerViewModel===player)
        XCTAssertNil(coordinator.activeSession)
        XCTAssertNil(coordinator.claimExplicitOfflineSession(route,store:store))
    }

    // MARK: - 8. Concurrency queue cap (maxConcurrentDownloads = 2)

    @MainActor
    func testDownloadManagerRespectsMaxConcurrentDownloadsCap() async throws {
        let store = OfflineVideoCacheStore(rootDirectory: tempRoot)
        let tracker = ConcurrencyTracker()
        let manager = OfflineVideoDownloadManager(
            store: store,
            maxConcurrentDownloads: 2,
            customExecutor: { entry, _, entryDir, _ in
                await tracker.enter(id: entry.id)
                try await Task.sleep(nanoseconds: 120_000_000)
                let finalURL = entryDir.appendingPathComponent("video.mp4")
                try Data(repeating: 0x01, count: 64).write(to: finalURL)
                await tracker.leave(id: entry.id)
                return (
                    videoResult: OfflineDownloadResult(
                        finalURL: finalURL, downloadedBytes: 64, expectedBytes: 64, etag: nil),
                    audioResult: nil
                )
            })

        for index in 1...4 {
            let entry = makeSampleEntry(
                bvid: "BV1queue000\(index)",
                cid: 5000 + index,
                status: .queued,
                audioFileName: nil)
            let spec = OfflineVideoDownloadManager.DownloadSpec(
                bvid: entry.bvid,
                cid: entry.cid,
                pageNumber: nil,
                preferredQuality: 80,
                videoCandidates: [URL(string: "https://example.com/v\(index).m4s")!],
                audioCandidates: [],
                coverURL: nil,
                includeExtras: false,
                referer: "https://www.bilibili.com/video/\(entry.bvid)/",
                api: nil)
            manager.enqueue(entry: entry, spec: spec)
        }

        // Wait until all 4 finish
        for _ in 0..<50 {
            if store.entries.filter(\.isCompleted).count == 4 { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        let maxObserved = await tracker.maxConcurrent
        XCTAssertEqual(store.entries.filter(\.isCompleted).count, 4)
        XCTAssertLessThanOrEqual(maxObserved, 2)
        XCTAssertGreaterThanOrEqual(maxObserved, 1)
    }

    // MARK: - 9. OfflineChunkWriter atomic append & finalize

    func testChunkWriterAppendsAndFinalizesAtomically() async throws {
        let dir = tempRoot.appendingPathComponent("chunk-test", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let full = makeMP4Bytes(totalLength: 200)
        let slice0 = full.subdata(in: 0..<100)
        let slice1 = full.subdata(in: 100..<200)

        let writer = OfflineChunkWriter(directory: dir, finalFileName: "video.mp4", identityHash: "abc123")
        _ = try await writer.appendChunk(
            data: slice0,
            statusCode: 206,
            contentRangeHeader: "bytes 0-99/200",
            etagHeader: "\"etag-1\"",
            requestedOffset: 0,
            contentLengthHeader: 100)
        let partialPath = await writer.partialURL.path
        let resumePath = await writer.resumeURL.path
        XCTAssertTrue(FileManager.default.fileExists(atPath: partialPath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: resumePath))

        _ = try await writer.appendChunk(
            data: slice1,
            statusCode: 206,
            contentRangeHeader: "bytes 100-199/200",
            etagHeader: "\"etag-1\"",
            requestedOffset: 100,
            contentLengthHeader: 100)

        let result = try await writer.finalize()
        XCTAssertEqual(result.downloadedBytes, 200)
        XCTAssertEqual(result.expectedBytes, 200)
        XCTAssertFalse(FileManager.default.fileExists(atPath: partialPath))
        XCTAssertFalse(FileManager.default.fileExists(atPath: resumePath))
        XCTAssertEqual(try Data(contentsOf: result.finalURL), full)
    }

    // MARK: - 10. Danmaku persistence round-trip

    @MainActor
    func testDanmakuSegmentSaveAndLoad() async throws {
        let store = OfflineVideoCacheStore(rootDirectory: tempRoot)
        let entry = makeSampleEntry(bvid: "BV1dm000001", cid: 6006)
        try writeMediaFiles(for: entry, in: store)
        store.upsertEntry(entry)

        let items = [
            DanmakuItem(id: "dm-1", time: 12.5, mode: 1, fontSize: 25, color: 0xFF_FF_FF, text: "前方高能"),
            DanmakuItem(id: "dm-2", time: 30.0, mode: 5, fontSize: 25, color: 0xFE_03_02, text: "awsl"),
        ]
        try await store.saveDanmakuSegment(items, for: entry, segmentIndex: 1)

        let loaded = store.loadDanmakuSegment(cid: 6006, segmentIndex: 1)
        XCTAssertEqual(loaded?.count, 2)
        XCTAssertEqual(loaded?.first?.text, "前方高能")
        XCTAssertEqual(loaded?.last?.text, "awsl")
    }

    // MARK: - 11. Delete & clearAll cleanup

    @MainActor
    func testDeleteAndClearAllCleanUpDisk() throws {
        let store = OfflineVideoCacheStore(rootDirectory: tempRoot)
        let e1 = makeSampleEntry(bvid: "BV1del00001", cid: 7001)
        let e2 = makeSampleEntry(bvid: "BV1del00002", cid: 7002)
        try writeMediaFiles(for: e1, in: store)
        try writeMediaFiles(for: e2, in: store)
        store.upsertEntry(e1)
        store.upsertEntry(e2)

        XCTAssertGreaterThan(store.totalStorageBytes(), 0)
        store.remove(ids: [e1.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.entryDirectory(for: e1).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.entryDirectory(for: e2).path))
        XCTAssertEqual(store.entries.count, 1)

        store.clearAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.entryDirectory(for: e2).path))
        XCTAssertTrue(store.entries.isEmpty)
    }

    // MARK: - 12. Streaming HTTP 200 writer & stream identity metadata

    func testChunkWriterStreamsHTTP200IncrementallyWithoutFullBuffer() async throws {
        let dir = tempRoot.appendingPathComponent("stream200-test", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let full = makeMP4Bytes(totalLength: 300)
        let chunk0 = full.subdata(in: 0..<120)
        let chunk1 = full.subdata(in: 120..<240)
        let chunk2 = full.subdata(in: 240..<300)

        let writer = OfflineChunkWriter(directory: dir, finalFileName: "video.mp4", identityHash: "stream200")
        let p0 = try await writer.appendStreaming200Chunk(
            data: chunk0, isFirstChunk: true, etagHeader: "\"e200\"", contentLengthHeader: 300)
        XCTAssertEqual(p0.committed, 120)
        XCTAssertEqual(p0.total, 300)

        let p1 = try await writer.appendStreaming200Chunk(
            data: chunk1, isFirstChunk: false, etagHeader: "\"e200\"", contentLengthHeader: 300)
        XCTAssertEqual(p1.committed, 240)

        let p2 = try await writer.appendStreaming200Chunk(
            data: chunk2, isFirstChunk: false, etagHeader: "\"e200\"", contentLengthHeader: 300)
        XCTAssertEqual(p2.committed, 300)

        let result = try await writer.finalize()
        XCTAssertEqual(result.downloadedBytes, 300)
        XCTAssertEqual(result.expectedBytes, 300)
        XCTAssertEqual(try Data(contentsOf: result.finalURL), full)
    }

    func testMakeTrackMetadataChangesIdentityHashWhenStreamChanges() throws {
        let v1080 = PlayVariant(
            quality: 80, title: "1080P", videoURL: URL(string: "https://cdn.example.com/a/1080.m4s"),
            audioURL: URL(string: "https://cdn.example.com/a/audio.m4s"),
            videoStream: nil, audioStream: nil, codec: "hev1", resolution: "1920x1080",
            frameRate: "60", bandwidth: 4_000_000, isHDR: false, badge: nil)
        let v720 = PlayVariant(
            quality: 64, title: "720P", videoURL: URL(string: "https://cdn.example.com/a/720.m4s"),
            audioURL: URL(string: "https://cdn.example.com/a/audio.m4s"),
            videoStream: nil, audioStream: nil, codec: "avc1", resolution: "1280x720",
            frameRate: "30", bandwidth: 2_000_000, isHDR: false, badge: nil)

        let m1 = OfflineVideoDownloadManager.makeTrackMetadata(
            from: v1080,
            videoCandidates: [try XCTUnwrap(v1080.videoURL)],
            audioCandidates: [try XCTUnwrap(v1080.audioURL)])
        let m2 = OfflineVideoDownloadManager.makeTrackMetadata(
            from: v720,
            videoCandidates: [try XCTUnwrap(v720.videoURL)],
            audioCandidates: [try XCTUnwrap(v720.audioURL)])

        XCTAssertNotEqual(m1.videoTrack.identityHash, m2.videoTrack.identityHash)
        XCTAssertEqual(m1.audioTrack?.identityHash, m2.audioTrack?.identityHash)
    }

    func testLocalHLSBridgeReadsLocalFileRangesAcrossLargeSegments() async throws {
        let dir = tempRoot.appendingPathComponent("local-range-test", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileURL = dir.appendingPathComponent("video.m4s")
        var payload = Data(repeating: 0x42, count: 600 * 1024)
        payload.replaceSubrange(0..<8, with: Data([0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70]))
        payload.replaceSubrange((550 * 1024)..<(550 * 1024 + 4), with: Data([0xDE, 0xAD, 0xBE, 0xEF]))
        try payload.write(to: fileURL)

        let range = HTTPByteRange(start: 550 * 1024, endInclusive: 550 * 1024 + 1023)
        let slice = try LocalHLSBridge.readLocalByteRange(range, from: fileURL)
        XCTAssertEqual(slice.count, 1024)
        XCTAssertEqual(slice.prefix(4), Data([0xDE, 0xAD, 0xBE, 0xEF]))
    }
}

private actor ConcurrencyTracker {
    private var active = Set<String>()
    private(set) var maxConcurrent = 0

    func enter(id: String) {
        active.insert(id)
        if active.count > maxConcurrent {
            maxConcurrent = active.count
        }
    }

    func leave(id: String) {
        active.remove(id)
    }
}
