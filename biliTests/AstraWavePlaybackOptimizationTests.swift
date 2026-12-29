import XCTest

@testable import bili

@MainActor final class AstraWavePlaybackOptimizationTests: XCTestCase {
    // MARK: - Wave 1 #1 & #2: MPV vs AVPlayer Local HLS Warmup Gating

    func testManualQualitySwitchWarmupGatingPolicy() {
        XCTAssertFalse(
            VideoDetailViewModel.shouldWarmVariantBeforeManualSwitch(
                isAudioOnly: false, prefersLocalHLSWarmup: false))
        XCTAssertFalse(
            VideoDetailViewModel.shouldWarmVariantBeforeManualSwitch(
                isAudioOnly: true, prefersLocalHLSWarmup: true))
        XCTAssertFalse(
            VideoDetailViewModel.shouldWarmVariantBeforeManualSwitch(
                isAudioOnly: true, prefersLocalHLSWarmup: false))
        XCTAssertTrue(
            VideoDetailViewModel.shouldWarmVariantBeforeManualSwitch(
                isAudioOnly: false, prefersLocalHLSWarmup: true))
    }

    func testVideoDetailCurrentPrefersLocalHLSWarmupFollowsEnginePreference() {
        let suiteName = "AstraWaveWarmupGate.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let sessionStore = SessionStore(
            keychain: KeychainStore.inMemory(service: suiteName))
        let libraryStore = LibraryStore(userDefaults: defaults)
        let api = BiliAPIClient(
            session: URLSession(configuration: .ephemeral), sessionStore: sessionStore, libraryStore: libraryStore,
            homeRecommendDiagnosticsStore: .shared)
        let seed = VideoItem(
            bvid: "BV1AstraWarmupGate", aid: 100_001, title: "Warmup Gate", pic: nil, desc: nil, duration: 120,
            pubdate: nil, owner: nil, stat: nil, cid: 200_001, pages: nil, dimension: nil)
        let detailVM = VideoDetailViewModel(
            seedVideo: seed, api: api, libraryStore: libraryStore, sessionStore: sessionStore,
            sponsorBlockService: SponsorBlockService(session: URLSession(configuration: .ephemeral)))

        libraryStore.setPlaybackEnginePreference(.avPlayer)
        XCTAssertTrue(detailVM.currentPrefersLocalHLSWarmup)

        libraryStore.setPlaybackEnginePreference(.mpv)
        XCTAssertFalse(detailVM.currentPrefersLocalHLSWarmup)
    }

    // MARK: - Wave 1 #4: HLS Startup Chunk Size Floor & Header Coalescing

    func testHLSStartupChunkSizePreservesFastStartSizes() {
        XCTAssertEqual(HLSRemoteRangeStreamer.minimumStartupChunkSize, 8 * 1024)
        XCTAssertEqual(HLSRemoteRangeStreamer.maximumStartupChunkSize, 96 * 1024)
        XCTAssertEqual(HLSRemoteRangeStreamer.clampedStartupChunkSize(4 * 1024), 8 * 1024)
        XCTAssertEqual(HLSRemoteRangeStreamer.clampedStartupChunkSize(8 * 1024), 8 * 1024)
        XCTAssertEqual(HLSRemoteRangeStreamer.clampedStartupChunkSize(12 * 1024), 12 * 1024)
        XCTAssertEqual(HLSRemoteRangeStreamer.clampedStartupChunkSize(16 * 1024), 16 * 1024)
        XCTAssertEqual(HLSRemoteRangeStreamer.clampedStartupChunkSize(32 * 1024), 32 * 1024)
        XCTAssertEqual(HLSRemoteRangeStreamer.clampedStartupChunkSize(96 * 1024), 96 * 1024)
        XCTAssertEqual(HLSRemoteRangeStreamer.clampedStartupChunkSize(256 * 1024), 96 * 1024)
    }

    func testHLSCoalescedFirstPacketPreservesExactHeaderAndBodyBytes() {
        let body = Data(repeating: 0xAB, count: 8 * 1024)
        let header = Data(
            "HTTP/1.1 200 OK\r\nContent-Length: \(body.count)\r\nContent-Type: video/mp4\r\n\r\n".utf8)
        let combined = HLSRemoteRangeStreamer.coalescedFirstPacket(responseHeader: header, firstChunk: body)
        XCTAssertEqual(combined.count, header.count + body.count)
        XCTAssertEqual(combined.prefix(header.count), header)
        XCTAssertEqual(combined.suffix(body.count), body)

        XCTAssertEqual(HLSRemoteRangeStreamer.coalescedFirstPacket(responseHeader: Data(), firstChunk: body), body)
        XCTAssertEqual(HLSRemoteRangeStreamer.coalescedFirstPacket(responseHeader: header, firstChunk: Data()), header)
        XCTAssertTrue(HLSRemoteRangeStreamer.coalescedFirstPacket(responseHeader: Data(), firstChunk: Data()).isEmpty)
    }

    // MARK: - Wave 2 #5: Live Prefix Probe, Non-Blocking Cancel & Lock-Backed Health Memory

    func testLivePrefixProbeRequestSetsRangeBytes0To255() {
        let url = URL(string: "https://fast.example.com/live-bvc/123/live.m3u8")!
        let request = LiveStreamCandidateFastProber.makePrefixProbeRequest(
            url: url, headers: ["Referer": "https://live.bilibili.com/1"], requestTimeout: 1.2)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=0-255")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Referer"), "https://live.bilibili.com/1")
    }

    func testLiveFastProberHandles200IgnoringRangeAndReturnsWithoutWaitingForSlowLoser() async {
        let fast = Self.makeLiveCandidate(host: "fast-prefix.example.com")
        let slow = Self.makeLiveCandidate(host: "slow-uncoop.example.com")
        final class ObservedRangesBox: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [String: String] = [:]
            func set(_ value: String, for host: String) { lock.withLock { values[host] = value } }
            func value(for host: String) -> String? { lock.withLock { values[host] } }
        }
        let observedRanges = ObservedRangesBox()
        AstraWaveURLProtocol.handler = { request in
            let url = request.url!
            let host = url.host ?? ""
            if let range = request.value(forHTTPHeaderField: "Range") {
                observedRanges.set(range, for: host)
            }
            if host == "fast-prefix.example.com" {
                let largePlaylist = "#EXTM3U\n#EXT-X-VERSION:7\n" + String(repeating: "#EXTINF:1.0,\nseg.m4s\n", count: 2_000)
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, Data(largePlaylist.utf8), 10, false)
            }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data("#EXTM3U\n#EXT-X-VERSION:7\n".utf8), 600, true)
        }
        defer { AstraWaveURLProtocol.handler = nil }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AstraWaveURLProtocol.self]
        let session = URLSession(configuration: config)

        let start = CFAbsoluteTimeGetCurrent()
        let outcome = await LiveStreamCandidateFastProber.selectFastestCandidates(
            [slow, fast], headers: [:], session: session, budgetNanoseconds: 900_000_000, requestTimeout: 1.5)
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1_000

        XCTAssertEqual(outcome.winnerHost, "fast-prefix.example.com")
        XCTAssertEqual(outcome.candidates.first?.url.host, "fast-prefix.example.com")
        XCTAssertTrue(outcome.failedCandidates.isEmpty, "Cancelled slow loser must not be marked failed")
        XCTAssertTrue(
            outcome.winnerPlaylist?.playlistText.hasPrefix("#EXTM3U") == true,
            "Full M3U8 probe should capture reusable playlist for 3-segment prewarm")
        XCTAssertLessThan(elapsedMs, 250, "Winner must return without blocking on 600ms loser (actual: \(Int(elapsedMs))ms)")
    }

    func testLiveStartupHealthMemoryFastPathAndLockBackedConcurrency() async {
        let memory = LiveStreamStartupHealthMemory()
        let candidateA = Self.makeLiveCandidate(host: "healthy.example.com")
        let candidateB = Self.makeLiveCandidate(host: "backup.example.com")

        XCTAssertFalse(memory.isRecentlyHealthy(for: candidateA))
        XCTAssertFalse(LiveRoomPreloadCenter.canBypassBlockingProbe(for: [candidateA, candidateB], healthMemory: memory))

        memory.recordProbeSuccess(for: candidateA)
        XCTAssertTrue(memory.isRecentlyHealthy(for: candidateA))
        XCTAssertTrue(LiveRoomPreloadCenter.canBypassBlockingProbe(for: [candidateA, candidateB], healthMemory: memory))

        memory.recordStartupFailure(for: candidateA)
        XCTAssertFalse(memory.isRecentlyHealthy(for: candidateA))
        XCTAssertTrue(memory.hasRecentFailure(for: candidateA))
        XCTAssertFalse(LiveRoomPreloadCenter.canBypassBlockingProbe(for: [candidateA, candidateB], healthMemory: memory))

        memory.recordStartupResult(for: candidateA, firstFrameMilliseconds: 450)
        XCTAssertTrue(memory.isRecentlyHealthy(for: candidateA))
        XCTAssertFalse(memory.hasRecentFailure(for: candidateA))

        memory.recordStartupResult(for: candidateA, firstFrameMilliseconds: 5_000)
        XCTAssertFalse(memory.isRecentlyHealthy(for: candidateA))

        // Hammer lock-backed health memory concurrently off the main actor.
        await withTaskGroup(of: Void.self) { group in
            for idx in 0..<24 {
                group.addTask {
                    let host = Self.makeLiveCandidate(host: "node-\(idx % 4).example.com")
                    memory.recordProbeSuccess(for: host)
                    _ = memory.orderedStartupCandidates([host, candidateB])
                    _ = memory.isRecentlyHealthy(for: host)
                }
            }
        }
    }

    // MARK: - Wave 2 #6: Non-Blocking Startup PlayURL Race Winner Return

    func testNonBlockingAsyncRaceQueueReturnsWinnerWithoutWaitingForSlowLoser() async {
        let raceQueue = NonBlockingAsyncRaceQueue<String>()
        let start = CFAbsoluteTimeGetCurrent()
        raceQueue.spawn(priority: .userInitiated) {
            try? await Task.sleep(nanoseconds: 10_000_000)
            return "winner"
        }
        raceQueue.spawn(priority: .userInitiated) {
            Thread.sleep(forTimeInterval: 0.6)
            return "lateLoser"
        }
        let winner = await raceQueue.next()
        raceQueue.finishAndCancelRemaining()
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1_000

        XCTAssertEqual(winner, "winner")
        XCTAssertLessThan(elapsedMs, 150, "Winner must return within <150ms (actual: \(Int(elapsedMs))ms)")
        let afterClose = await raceQueue.next()
        XCTAssertNil(afterClose)
    }

    func testFetchRacedStartupPlayURLReturnsQuicklyWhenLoserIgnoresCancellation() async throws {
        await BiliAPIResponseMemoryCache.shared.clear()
        let wbiJSON =
            #"{"code":0,"data":{"quality":80,"accept_quality":[80],"dash":{"video":[{"id":80,"base_url":"https://video.example.com/video.m4s","codecs":"avc1.640028","codecid":7,"mime_type":"video/mp4"}],"audio":[{"id":30280,"base_url":"https://audio.example.com/audio.m4s","codecs":"mp4a.40.2","mime_type":"audio/mp4"}]}}}"#
        AstraWaveURLProtocol.handler = { request in
            let url = request.url!
            if url.path == "/x/web-interface/nav" {
                let nav = #"{"code":0,"data":{"wbi_img":{"img_url":"https://i.example.com/abc.png","sub_url":"https://i.example.com/def.png"}}}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(nav.utf8), 0, false)
            }
            if url.path == "/x/player/wbi/playurl" {
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(wbiJSON.utf8), 10, false)
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data(), 0, false)
        }
        defer { AstraWaveURLProtocol.handler = nil }

        let suiteName = "AstraWaveRaceTest.\(UUID().uuidString)"
        let keychain = KeychainStore.inMemory(service: suiteName)
        try keychain.save("SESSDATA=session-value; DedeUserID=1001", for: "LOGIN_COOKIE_HEADER")
        try keychain.save("session-value", for: "SESSDATA")
        try keychain.save(LoginCredentialKind.web.rawValue, for: "LOGIN_CREDENTIAL_KIND")
        let sessionStore = SessionStore(keychain: keychain)
        try sessionStore.saveLoginCookies(["SESSDATA": "session-value", "DedeUserID": "1001"], credentialKind: .web)
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let libraryStore = LibraryStore(userDefaults: defaults)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AstraWaveURLProtocol.self]
        let session = URLSession(configuration: config)
        let api = BiliAPIClient(
            session: session, sessionStore: sessionStore, libraryStore: libraryStore,
            homeRecommendDiagnosticsStore: .shared, playURLCache: PlayURLCache(),
            webPagePlayInfoStreamFetch: { _, _ in
                try await withCheckedThrowingContinuation { continuation in
                    DispatchQueue.global().async {
                        Thread.sleep(forTimeInterval: 0.6)
                        continuation.resume(
                            returning: BiliWebPagePlayInfoStreamResult(
                                json: wbiJSON, fullPageData: nil, receivedByteCount: 128, expectedByteCount: 128,
                                elapsedMilliseconds: 600))
                    }
                }
            })

        let start = CFAbsoluteTimeGetCurrent()
        let result = try await api.fetchRacedStartupPlayURL(
            bvid: "BV1AstraFastWinner", cid: 99_101, page: nil, requestedQuality: 80, requestLease: nil,
            requestSource: .preload)
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1_000

        XCTAssertEqual(result?.data.quality, 80)
        XCTAssertLessThan(elapsedMs, 150, "fetchRacedStartupPlayURL must not block on 600ms loser (actual: \(Int(elapsedMs))ms)")
    }

    // MARK: - Wave 3 #13: HLSRenditionCache Indexed Invalidation

    func testHLSRenditionCacheIndexedInvalidationCanonicalBackupAnd100FileTiming() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("HLSRenditionCacheIndexTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let cache = HLSRenditionCache(rootURL: tempRoot)

        var targetCanonicalURL: URL!
        var targetBackupURL: URL!
        for index in 0..<100 {
            let primary = URL(string: "https://cdn-a.bilivideo.com/upgcxcode/10/\(index)/video-\(index).m4s?token=old\(index)")!
            let backup = URL(string: "https://cdn-b.bilivideo.com/upgcxcode/10/\(index)/video-bk-\(index).m4s?token=bk\(index)")!
            if index == 17 { targetCanonicalURL = URL(string: "https://cdn-mirror.bilivideo.com/upgcxcode/10/\(index)/video-\(index).m4s?token=new")! }
            if index == 73 { targetBackupURL = backup }
            let key = "cache-entry-\(index)"
            let rendition = Self.makeSampleRendition(sourceURL: primary, fallbackURLs: [backup])
            _ = try await cache.cachedOrBuild(for: key) { rendition }
        }

        let indexedCount = await cache.indexedEntryCount()
        XCTAssertEqual(indexedCount, 100)

        let invalidateStart = CFAbsoluteTimeGetCurrent()
        await cache.removeAll(containingAny: [targetCanonicalURL.absoluteString, targetBackupURL.absoluteString])
        let invalidateMs = (CFAbsoluteTimeGetCurrent() - invalidateStart) * 1_000

        let decodeCount = await cache.diskScanDecodeCount
        let remainingIndexedCount = await cache.indexedEntryCount()
        XCTAssertEqual(decodeCount, 0, "Indexed invalidation must not JSON-decode cached files on disk")
        XCTAssertEqual(remainingIndexedCount, 98)
        XCTAssertLessThan(invalidateMs, 50, "100-entry indexed invalidation should be near-instant (actual: \(invalidateMs)ms)")

        // Evicted entries must miss and rebuild; surviving entry must stay a memory hit.
        let canonicalCopy = targetCanonicalURL!
        let backupCopy = targetBackupURL!
        let (_, state17) = try await cache.cachedOrBuild(for: "cache-entry-17") {
            Self.makeSampleRendition(sourceURL: canonicalCopy, fallbackURLs: [])
        }
        let (_, state73) = try await cache.cachedOrBuild(for: "cache-entry-73") {
            Self.makeSampleRendition(sourceURL: backupCopy, fallbackURLs: [])
        }
        let (_, state42) = try await cache.cachedOrBuild(for: "cache-entry-42") {
            XCTFail("Unrelated cached entry must not be evicted")
            throw CancellationError()
        }
        XCTAssertEqual(state17, .miss)
        XCTAssertEqual(state73, .miss)
        XCTAssertEqual(state42, .hit)
    }

    func testHLSRenditionCacheLegacyDirectoryIndexesOnceAndSkipsRescan() async throws {
        let legacyRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("HLSRenditionCacheLegacyTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: legacyRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: legacyRoot) }

        struct LegacyPersistedEntry: Codable {
            let date: Date
            let rendition: HLSRendition
        }
        let sourceA = URL(string: "https://cdn-a.bilivideo.com/upgcxcode/99/1/legacy-a.m4s?sig=1")!
        let sourceB = URL(string: "https://cdn-a.bilivideo.com/upgcxcode/99/2/legacy-b.m4s?sig=2")!
        try JSONEncoder.bili.encode(
            LegacyPersistedEntry(date: Date(), rendition: Self.makeSampleRendition(sourceURL: sourceA, fallbackURLs: []))
        ).write(to: legacyRoot.appendingPathComponent("legacy-a.json"))
        try JSONEncoder.bili.encode(
            LegacyPersistedEntry(date: Date(), rendition: Self.makeSampleRendition(sourceURL: sourceB, fallbackURLs: []))
        ).write(to: legacyRoot.appendingPathComponent("legacy-b.json"))

        let cache = HLSRenditionCache(rootURL: legacyRoot)
        await cache.removeAll(containingAny: [sourceA.absoluteString])
        let firstDecodeCount = await cache.diskScanDecodeCount
        XCTAssertEqual(firstDecodeCount, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyRoot.appendingPathComponent("legacy-a.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacyRoot.appendingPathComponent("legacy-b.json").path))

        await cache.removeAll(containingAny: [sourceB.absoluteString])
        let secondDecodeCount = await cache.diskScanDecodeCount
        XCTAssertEqual(secondDecodeCount, 2, "Second invalidation must reuse in-memory index with zero extra decodes")
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyRoot.appendingPathComponent("legacy-b.json").path))
    }

    func testHLSRenditionCacheRemoveAllAndSelectiveInvalidationNeverResurrectDiskEntry() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("HLSRenditionCacheTombstoneTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let cache = HLSRenditionCache(rootURL: tempRoot)

        let urlA = URL(string: "https://cdn-a.bilivideo.com/upgcxcode/88/1/tombstone-a.m4s?sig=1")!
        let urlB = URL(string: "https://cdn-a.bilivideo.com/upgcxcode/88/2/tombstone-b.m4s?sig=2")!
        _ = try await cache.cachedOrBuild(for: "tombstone-a") { Self.makeSampleRendition(sourceURL: urlA, fallbackURLs: []) }
        await cache.removeAll()
        await cache.waitForPendingDiskWrites()

        // Fresh cache instance pointing at same directory must NOT find resurrected file.
        let readerAfterRemoveAll = HLSRenditionCache(rootURL: tempRoot)
        let (_, stateAfterRemoveAll) = try await readerAfterRemoveAll.cachedOrBuild(for: "tombstone-a") {
            Self.makeSampleRendition(sourceURL: urlA, fallbackURLs: [])
        }
        XCTAssertEqual(stateAfterRemoveAll, .miss)

        _ = try await cache.cachedOrBuild(for: "tombstone-b") { Self.makeSampleRendition(sourceURL: urlB, fallbackURLs: []) }
        await cache.removeAll(containingAny: [urlB.absoluteString])
        await cache.waitForPendingDiskWrites()

        let readerAfterSelective = HLSRenditionCache(rootURL: tempRoot)
        let (_, stateAfterSelective) = try await readerAfterSelective.cachedOrBuild(for: "tombstone-b") {
            Self.makeSampleRendition(sourceURL: urlB, fallbackURLs: [])
        }
        XCTAssertEqual(stateAfterSelective, .miss)
    }

    #if DEBUG
    private final class RenditionScopeGate:@unchecked Sendable {
        private let lock=NSLock()
        private var opened=false
        private var waiters:[CheckedContinuation<Void,Never>]=[]
        func wait() async {
            await withCheckedContinuation{continuation in
                let immediate=lock.withLock{
                    if opened{return true}
                    waiters.append(continuation);return false
                }
                if immediate{continuation.resume()}
            }
        }
        func open(){
            let pending=lock.withLock{()->[CheckedContinuation<Void,Never>] in
                opened=true;let values=waiters;waiters=[];return values
            }
            pending.forEach{$0.resume()}
        }
    }
    func testScopedRenditionBuildKeepsNativeResultButCannotPopulateGlobalPathCache() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("scoped-rendition-"+UUID().uuidString)
        let cache=HLSRenditionCache(rootURL:root)
        let authority=SharedReferenceOwnerAuthority(id:UUID())
        let oldURL=try XCTUnwrap(URL(string:"https://fixture.invalid/old.mp4"))
        let freshURL=try XCTUnwrap(URL(string:"https://fixture.invalid/current.mp4"))
        let scoped=try await ReferenceStandbyNetworkAuthorization.$current.withValue({authority.isLive}){
            try await cache.cachedOrBuild(for:"canonical-fixture"){
                Self.makeSampleRendition(sourceURL:oldURL,fallbackURLs:[])
            }
        }
        XCTAssertEqual(scoped.state,.miss);XCTAssertEqual(scoped.rendition.sourceURL,oldURL)
        await cache.waitForPendingDiskWrites()
        let indexed=await cache.indexedEntryCount()
        let files=(try? FileManager.default.contentsOfDirectory(at:root,includingPropertiesForKeys:nil)) ?? []
        XCTAssertEqual(indexed,0);XCTAssertTrue(files.isEmpty)
        authority.retire()
        let current=try await cache.cachedOrBuild(for:"canonical-fixture"){
            Self.makeSampleRendition(sourceURL:freshURL,fallbackURLs:[])
        }
        XCTAssertEqual(current.state,.miss);XCTAssertEqual(current.rendition.sourceURL,freshURL)
        let hit=try await cache.cachedOrBuild(for:"canonical-fixture"){
            XCTFail("Ordinary valid cache must still hit");throw CancellationError()
        }
        XCTAssertEqual(hit.state,.hit)
        do{
            _ = try await ReferenceStandbyNetworkAuthorization.$current.withValue({authority.isLive}){
                try await cache.cachedOrBuild(for:"canonical-fixture"){
                    XCTFail("Retired scoped owner cannot fetch");throw CancellationError()
                }
            }
            XCTFail("Retired scoped owner cannot consume even a valid ordinary cache hit")
        }catch is CancellationError{}
        await cache.removeAll()
    }
    func testCurrentRenditionWaiterRetriesExactRetiredScopedProducerWithoutStalePublish() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("scoped-rendition-join-"+UUID().uuidString)
        let cache=HLSRenditionCache(rootURL:root)
        let authority=SharedReferenceOwnerAuthority(id:UUID())
        let started=RenditionScopeGate(),release=RenditionScopeGate(),joined=RenditionScopeGate()
        await cache.debugSetScopedPendingJoin{joined.open()}
        let oldURL=try XCTUnwrap(URL(string:"https://fixture.invalid/old-init.mp4"))
        let freshURL=try XCTUnwrap(URL(string:"https://fixture.invalid/current-init.mp4"))
        let old=Task{
            try await ReferenceStandbyNetworkAuthorization.$current.withValue({authority.isLive}){
                try await cache.cachedOrBuild(for:"same-rendition"){
                    started.open();await release.wait()
                    return Self.makeSampleRendition(sourceURL:oldURL,fallbackURLs:[])
                }
            }
        }
        await started.wait()
        let current=Task{
            try await cache.cachedOrBuild(for:"same-rendition"){
                Self.makeSampleRendition(sourceURL:freshURL,fallbackURLs:[])
            }
        }
        await joined.wait();authority.retire();release.open()
        do{_ = try await old.value;XCTFail("Retired scoped build returned raw init")}catch is CancellationError{}
        let result=try await current.value
        XCTAssertEqual(result.state,.miss);XCTAssertEqual(result.rendition.sourceURL,freshURL)
        await cache.waitForPendingDiskWrites()
        let disk=HLSRenditionCache(rootURL:root)
        let restored=try await disk.cachedOrBuild(for:"same-rendition"){
            XCTFail("Ordinary current retry must persist the actual current result");throw CancellationError()
        }
        XCTAssertEqual(restored.state,.disk);XCTAssertEqual(restored.rendition.sourceURL,freshURL)
        await cache.removeAll()
    }
    #endif

    // MARK: - Helpers

    private nonisolated static func makeLiveCandidate(
        host: String, quality: Int = 10000, format: String = "fmp4"
    ) -> LiveStreamURLCandidate {
        LiveStreamURLCandidate(
            url: URL(string: "https://\(host)/live-bvc/123/live.m3u8")!, protocolName: "http_hls", formatName: format,
            codecName: "avc", currentQN: quality, qualityTitle: "原画", source: "v2")
    }

    private nonisolated static func makeSampleRendition(sourceURL: URL, fallbackURLs: [URL]) -> HLSRendition {
        let ref = SIDXParser.Reference(
            range: HTTPByteRange(start: 2048, endInclusive: 8191),
            duration: 4.0, startTime: 0, startTimeTicks: 0, timescale: 90_000)
        return HLSRendition(
            sourceURL: sourceURL, fallbackSourceURLs: fallbackURLs, mediaType: .video, quality: 80,
            initialization: HTTPByteRange(start: 0, endInclusive: 1023), initializationData: Data([0, 0, 0, 1]),
            references: [ref], targetDuration: 4.0, bandwidth: 2_000_000, codec: "hvc1.1.6.L120.B0",
            mediaTimeOffset: 0, baseMediaDecodeTimeOffsetTicks: 0, dynamicRange: .sdr,
            dolbyVisionConfiguration: nil, videoColorInformation: nil, hlsBaseLayerCodec: nil,
            dimensions: CGSize(width: 1920, height: 1080), frameRate: 60)
    }
}

private final class AstraWaveURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data, UInt64, Bool))?
    private let stateLock = NSLock()
    private var isStopped = false
    private var delayedTask: Task<Void, Never>?
    override class func canInit(with _: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data, delayMs, ignoreCancel) = try handler(request)
            if delayMs == 0 {
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
                return
            }
            if ignoreCancel {
                DispatchQueue.global().async { [weak self] in
                    Thread.sleep(forTimeInterval: Double(delayMs) / 1_000.0)
                    guard let self, self.stateLock.withLock({ !self.isStopped }) else { return }
                    self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                    self.client?.urlProtocol(self, didLoad: data)
                    self.client?.urlProtocolDidFinishLoading(self)
                }
                return
            }
            delayedTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(Int(delayMs)))
                guard let self, !Task.isCancelled, self.stateLock.withLock({ !self.isStopped }) else { return }
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: data)
                self.client?.urlProtocolDidFinishLoading(self)
            }
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
    override func stopLoading() {
        stateLock.withLock { isStopped = true }
        delayedTask?.cancel()
        delayedTask = nil
    }
}
