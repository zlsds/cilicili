import Foundation
import OSLog
import XCTest
import os

@testable import bili

final class AstraTrackTwoOptimizationTests: XCTestCase {
    // MARK: - 1. BoundedLRUDictionary correctness & eviction benchmark

    func testBoundedLRUDictionaryMaintainsEvictionOrderAndCapacity() {
        var lru = BoundedLRUDictionary<String, Int>(maxCount: 3)
        XCTAssertTrue(lru.isEmpty)
        XCTAssertEqual(lru.count, 0)

        lru.setValue(1, forKey: "a")
        lru.setValue(2, forKey: "b")
        lru.setValue(3, forKey: "c")
        XCTAssertEqual(lru.count, 3)
        XCTAssertEqual(lru.oldestKey, "a")

        // Reading via value(forKey:) promotes "a" to MRU
        XCTAssertEqual(lru.value(forKey: "a"), 1)
        XCTAssertEqual(lru.oldestKey, "b")

        // peek must NOT alter recency order
        XCTAssertEqual(lru.peek("b"), 2)
        XCTAssertEqual(lru.oldestKey, "b")

        // Inserting "d" evicts "b" (oldest)
        let evicted = lru.setValue(4, forKey: "d")
        XCTAssertEqual(evicted.map(\.key), ["b"])
        XCTAssertEqual(lru.count, 3)
        XCTAssertNil(lru.peek("b"))
        XCTAssertEqual(lru.oldestKey, "c")

        // Updating existing key promotes it without evicting
        let updateEvicted = lru.setValue(30, forKey: "c")
        XCTAssertTrue(updateEvicted.isEmpty)
        XCTAssertEqual(lru.peek("c"), 30)
        XCTAssertEqual(lru.oldestKey, "a")

        // touch promotes "a"
        lru.touch("a")
        XCTAssertEqual(lru.oldestKey, "d")

        // Removing middle node preserves linkage
        XCTAssertEqual(lru.removeValue(forKey: "c"), 30)
        XCTAssertEqual(lru.count, 2)
        XCTAssertEqual(lru.oldestKey, "d")

        // Free-list reuse after removals
        lru.setValue(5, forKey: "e")
        lru.setValue(6, forKey: "f")
        XCTAssertEqual(lru.count, 3)
        XCTAssertNil(lru.peek("d"))
        XCTAssertEqual(lru.oldestKey, "a")

        // evictOldest hysteresis helper
        var hysteresis = BoundedLRUDictionary<Int, Int>()
        for i in 0..<2_401 {
            hysteresis.setValue(i, forKey: i)
        }
        let trimmed = hysteresis.evictOldest(untilCountAtMost: 1_800)
        XCTAssertEqual(trimmed.count, 601)
        XCTAssertEqual(trimmed.first?.key, 0)
        XCTAssertEqual(trimmed.last?.key, 600)
        XCTAssertEqual(hysteresis.count, 1_800)
        XCTAssertEqual(hysteresis.oldestKey, 601)
    }

    func testBoundedLRUDictionary3000EntryEvictionBenchmarkVsSort() {
        let totalInserts = 3_000
        let capacity = 2_048

        let lruStart = CFAbsoluteTimeGetCurrent()
        var lru = BoundedLRUDictionary<Int, Int>(maxCount: capacity)
        for i in 0..<totalInserts {
            lru.setValue(i, forKey: i)
            if i % 3 == 0 {
                _ = lru.value(forKey: max(0, i - 10))
            }
        }
        let lruMs = (CFAbsoluteTimeGetCurrent() - lruStart) * 1000

        let sortStart = CFAbsoluteTimeGetCurrent()
        var dict: [Int: (value: Int, access: Int)] = [:]
        dict.reserveCapacity(capacity)
        var clock = 0
        for i in 0..<totalInserts {
            clock += 1
            dict[i] = (i, clock)
            if i % 3 == 0 {
                let target = max(0, i - 10)
                if var existing = dict[target] {
                    clock += 1
                    existing.access = clock
                    dict[target] = existing
                }
            }
            if dict.count > capacity {
                for victim in dict.sorted(by: { $0.value.access < $1.value.access }).prefix(dict.count - capacity) {
                    dict.removeValue(forKey: victim.key)
                }
            }
        }
        let sortMs = (CFAbsoluteTimeGetCurrent() - sortStart) * 1000

        XCTAssertEqual(lru.count, capacity)
        XCTAssertEqual(dict.count, capacity)
        let speedup = sortMs / max(lruMs, 0.0001)
        print(
            String(
                format: "[AstraTrack2] BoundedLRUDictionary 3000-entry eviction: lru=%.2fms sort=%.2fms speedup=%.1fx",
                lruMs, sortMs, speedup))
    }

    // MARK: - 2. VideoRangeCache 128 overlapping ranges x 1,000 hits

    func testVideoRangeCache128OverlappingRangesShortestMatchCorrectnessAndTiming() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AstraTrack2VideoRangeCache.\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cache = VideoRangeCache(rootURL: tempDir)
        let mediaURL = URL(string: "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/12/34/astra_track2_test.m4s")!
        let masterSize = 4_096
        let masterBytes = Data((0..<masterSize).map { UInt8(($0 &* 31 &+ 17) & 0xFF) })

        // Store 128 nested overlapping ranges all covering [1000, 1127].
        // Index 0 is widest [0, 4095], index 127 is shortest [890, 1270] or similar.
        var storedRanges: [HTTPByteRange] = []
        for i in 0..<128 {
            let start = Int64(i * 7)
            let end = Int64(masterSize - 1 - i * 20)
            guard start < 1_000, end > 1_127 else { break }
            let range = HTTPByteRange(start: start, endInclusive: end)
            storedRanges.append(range)
            let slice = masterBytes.subdata(in: Int(start)..<(Int(end) + 1))
            await cache.store(slice, url: mediaURL, range: range)
        }
        await cache.waitForPendingDiskWrites()
        XCTAssertGreaterThanOrEqual(storedRanges.count, 128)

        // Force disk containingCachedData path (bypass hot memory)
        await cache.clearHotMemoryCache()

        let queryRange = HTTPByteRange(start: 1_000, endInclusive: 1_127)
        let expectedBytes = masterBytes.subdata(in: 1_000..<1_128)

        // Warm one call then measure 1,000 hits
        let firstHit = await cache.data(url: mediaURL, range: queryRange)
        XCTAssertEqual(firstHit, expectedBytes)
        await cache.clearHotMemoryCache()

        let iterations = 1_000
        let start = CFAbsoluteTimeGetCurrent()
        for _ in 0..<iterations {
            await cache.clearHotMemoryCache()
            let hit = await cache.data(url: mediaURL, range: queryRange)
            XCTAssertEqual(hit, expectedBytes)
        }
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
        print(
            String(
                format: "[AstraTrack2] VideoRangeCache 128 overlapping ranges x %d disk subrange hits: %.2fms (%.3fms/hit)",
                iterations, elapsedMs, elapsedMs / Double(iterations)))

        // Populate hot-memory with two overlapping ranges and verify shortest-match + hot-memory hit counter
        let wideRange = HTTPByteRange(start: 900, endInclusive: 1_400)
        let tightRange = HTTPByteRange(start: 1_000, endInclusive: 1_127)
        await cache.store(masterBytes.subdata(in: 900..<1_401), url: mediaURL, range: wideRange)
        await cache.store(masterBytes.subdata(in: 1_000..<1_128), url: mediaURL, range: tightRange)

        let smallRange = HTTPByteRange(start: 1_000, endInclusive: 1_063)
        let smallExpected = masterBytes.subdata(in: 1_000..<1_064)
        let smallHit = await cache.data(url: mediaURL, range: smallRange)
        XCTAssertEqual(smallHit, smallExpected)

        // Verify hot-memory cache serves exact bytes after being populated
        let hotStats = await cache.hotMemoryStatistics()
        XCTAssertGreaterThan(hotStats.hits, 0)
    }

    // MARK: - 3. PlayURL non-blocking timeout

    @MainActor func testFetchPlayURLWithTimeoutDetachesPromptlyAndCancelsSlowUncooperativeTask() async {
        let suiteName = "AstraTrack2PlayURLTimeout.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let sessionStore = SessionStore(
            keychain: KeychainStore.inMemory(service: "cc.bili.tests.astra2.\(UUID().uuidString)"))
        let libraryStore = LibraryStore(userDefaults: defaults)
        let api = BiliAPIClient(
            session: URLSession(configuration: .ephemeral), sessionStore: sessionStore, libraryStore: libraryStore,
            homeRecommendDiagnosticsStore: .shared)
        let seed = VideoItem(
            bvid: "BV157ydz5ELt", aid: 117_668_514_367_970, title: "PlayURL Timeout Test", pic: nil, desc: nil,
            duration: 120, pubdate: nil, owner: nil, stat: nil, cid: 43_549_525_172, pages: nil, dimension: nil)
        let detailVM = VideoDetailViewModel(
            seedVideo: seed, api: api, libraryStore: libraryStore, sessionStore: sessionStore,
            sponsorBlockService: SponsorBlockService(session: URLSession(configuration: .ephemeral)))

        let cancelledFlag = OSAllocatedUnfairLock(initialState: false)
        let start = CFAbsoluteTimeGetCurrent()
        do {
            _ = try await detailVM.fetchPlayURLWithTimeout(timeout: 40_000_000) {
                await withTaskCancellationHandler {
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3.0) {
                            continuation.resume()
                        }
                    }
                    return try! JSONDecoder().decode(PlayURLData.self, from: Data("{}".utf8))
                } onCancel: {
                    cancelledFlag.withLock { $0 = true }
                }
            }
            XCTFail("Expected VideoDetailLoadTimeoutError.playURL")
        } catch VideoDetailLoadTimeoutError.playURL {
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
            XCTAssertLessThan(
                elapsedMs, 400, "Timeout must detach promptly without waiting for 3s uncooperative task")
            XCTAssertTrue(cancelledFlag.withLock { $0 }, "Timed-out PlayURL operation task must be cancelled")
            print(String(format: "[AstraTrack2] PlayURL non-blocking timeout: elapsed=%.2fms (timeout=40ms, task=3000ms)", elapsedMs))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: - 4. LiveDanmakuService DANMU_MSG fast-path parity & throughput

    func testLiveDanmakuFastPathMatchesFallbackAcrossPayloadsAndEdgeCases() throws {
        let startDate = Date(timeIntervalSince1970: 1_700_000_000)
        let payloads: [String] = [
            // Standard DANMU_MSG with empty "{}" emote13 and extra without emots
            #"{"cmd":"DANMU_MSG","info":[[0,1,25,16777215,1700000000000,1700000000,0,"hash",0,0,0,"",0,"{}","{}",{"mode":0,"show_player_type":0,"extra":"{\"content\":\"普通弹幕\",\"color\":16777215}"}],"普通弹幕",[12345,"发送者A",0,0,0,10000,1,""],[10,"牌子"],[20,0,100,100]]}"#,
            // Command suffix DANMU_MSG:4:0:2:2:2:0 with inline emote in metadata[13] JSON string & color
            #"{"cmd":"DANMU_MSG:4:0:2:2:2:0","info":[[0,1,25,16711680,1700000000000,1700000000,0,"h",0,0,0,"",0,"{\"url\":\"//i0.hdslb.com/bfs/emote/test.png\",\"text\":\"[doge]\",\"width\":60,\"height\":\"20\"}","{}",{}],"[doge]",[67890,"发送者B",0]]}"#,
            // metadata[15].extra JSON string containing emots + metadata[13] dict
            #"{"cmd":"DANMU_MSG","info":[[0,1,25,65280,0,0,0,"h",0,0,0,"",0,{"gif_url":"https://i0.hdslb.com/bfs/emote/anim.gif","width":48,"height":48},"{}",{"extra":"{\"emots\":{\"[笑哭]\":{\"url_webp\":\"https://i0.hdslb.com/bfs/emote/laugh.webp\",\"width\":24,\"height\":24}}}"}],"  hello [笑哭]  ",[99,"发送者C"]]}"#,
            // metadata[15] extra is null -> falls back to descriptor.emots
            #"{"cmd":"DANMU_MSG","info":[[0,1,25,255,0,0,0,"h",0,0,0,"",0,null,null,{"extra":null,"emots":{"[赞]":{"url_png":"https://i0.hdslb.com/bfs/emote/like.png","width":22,"height":22}}}],"[赞] 真棒",[1,"发送者D"]]}"#,
            // metadata[15] extra is a valid JSON object without emots -> must NOT fall back to descriptor.emots
            #"{"cmd":"DANMU_MSG","info":[[0,1,25,16777215,0,0,0,"h",0,0,0,"",0,null,null,{"extra":"{\"content\":\"hi\"}","emots":{"[赞]":{"url_png":"https://i0.hdslb.com/bfs/emote/like.png"}}}],"无表情",[2,"发送者E"]]}"#,
            // color == 0 edge case
            #"{"cmd":"DANMU_MSG","info":[[0,1,25,0],"黑色测试",[3,"发送者F"]]}"#,
            // Negative color edge case -> defaults to 0xFFFFFF
            #"{"cmd":"DANMU_MSG","info":[[0,1,25,-5],"负色测试",[4,"发送者G"]]}"#,
            // Sender missing in info[2], falls back to top-level data.uname
            #"{"cmd":"DANMU_MSG","info":[[0,1,25,16777215],"兜底发送者",[]],"data":{"uname":"DataUser"}}"#,
            // Non-DANMU_MSG command whose text happens to mention DANMU_MSG
            #"{"cmd":"INTERACT_WORD","data":{"uname":"Visitor","msg":"DANMU_MSG test"}}"#,
        ]

        for (idx, json) in payloads.enumerated() {
            let body = Data(json.utf8)
            let frame = LiveDanmakuService.encodePacketForTesting(operation: 5, version: 1, body: body)
            let fastParsed = LiveDanmakuService.parseWebSocketFrame(frame, roomID: 42, startDate: startDate)
            let dict = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any], "case \(idx)")
            let fallbackItems = LiveDanmakuService.parsedItems(for: dict, roomID: 42, startDate: startDate)

            XCTAssertEqual(fastParsed.items.count, fallbackItems.count, "count mismatch for case \(idx)")
            XCTAssertEqual(fastParsed.danmakuParsedCount, fallbackItems.count, "parsedCount mismatch for case \(idx)")
            XCTAssertFalse(fastParsed.sawAuthReply, "sawAuthReply mismatch for case \(idx)")

            for (fastItem, fallbackItem) in zip(fastParsed.items, fallbackItems) {
                XCTAssertEqual(fastItem.text, fallbackItem.text, "text mismatch for case \(idx)")
                XCTAssertEqual(fastItem.color, fallbackItem.color, "color mismatch for case \(idx)")
                XCTAssertEqual(fastItem.senderName, fallbackItem.senderName, "sender mismatch for case \(idx)")
                XCTAssertEqual(fastItem.mode, fallbackItem.mode, "mode mismatch for case \(idx)")
                XCTAssertEqual(fastItem.fontSize, fallbackItem.fontSize, "fontSize mismatch for case \(idx)")
                XCTAssertEqual(fastItem.inlineEmotes, fallbackItem.inlineEmotes, "inlineEmotes mismatch for case \(idx)")
            }
        }
    }

    func testLiveDanmaku5000PacketThroughputBenchmark() throws {
        let startDate = Date(timeIntervalSince1970: 1_700_000_000)
        let sampleJSON =
            #"{"cmd":"DANMU_MSG:4:0:2:2:2:0","info":[[0,1,25,16777215,1700000000000,1700000000,0,"a1b2c3d4",0,0,0,"",0,"{}","{}",{"mode":0,"show_player_type":0,"extra":"{\"send_from_me\":false,\"mode\":0,\"color\":16777215,\"dm_type\":0,\"font_size\":25,\"player_mode\":1,\"show_player_type\":0,\"content\":\"666666 主播太强了\",\"user_hash\":\"2712830932\",\"emoticon_unique\":\"\",\"bulge_display\":0,\"recommend_score\":5,\"main_state_dm_color\":\"\",\"objective_state_dm_color\":\"\",\"direction\":0,\"pk_direction\":0,\"quartet_direction\":0,\"anniversary_crowd\":0,\"yeah_space_type\":\"\",\"yeah_space_url\":\"\",\"jump_to_url\":\"\",\"space_type\":\"\",\"space_url\":\"\",\"animation\":{},\"emots\":null,\"is_audited\":false,\"id_str\":\"1234567890\"}"}],"666666 主播太强了",[123456789,"热心观众",0,0,0,10000,1,""],[15,"粉丝牌","主播名",999,1234567,"",0,123,123,123,3,1,999],[35,0,5805790,">50000",0],["title-100-1","title-100-1"],0,0,null,{"ts":1700000000,"ct":"DEADBEEF"},0,0,null,null,0,111],"dm_v2":"AAAAAAAAAAAAAAAA"}"#
        let body = Data(sampleJSON.utf8)
        let frame = LiveDanmakuService.encodePacketForTesting(operation: 5, version: 1, body: body)
        let packets = 5_000

        // Warmup
        _ = LiveDanmakuService.parseWebSocketFrame(frame, roomID: 42, startDate: startDate)
        if let dict = try JSONSerialization.jsonObject(with: body) as? [String: Any] {
            _ = LiveDanmakuService.parsedItems(for: dict, roomID: 42, startDate: startDate)
        }

        let fastStart = CFAbsoluteTimeGetCurrent()
        var fastCount = 0
        for _ in 0..<packets {
            fastCount += LiveDanmakuService.parseWebSocketFrame(frame, roomID: 42, startDate: startDate).items.count
        }
        let fastMs = (CFAbsoluteTimeGetCurrent() - fastStart) * 1000

        let fallbackStart = CFAbsoluteTimeGetCurrent()
        var fallbackCount = 0
        for _ in 0..<packets {
            if let dict = try JSONSerialization.jsonObject(with: body) as? [String: Any] {
                fallbackCount += LiveDanmakuService.parsedItems(for: dict, roomID: 42, startDate: startDate).count
            }
        }
        let fallbackMs = (CFAbsoluteTimeGetCurrent() - fallbackStart) * 1000

        XCTAssertEqual(fastCount, packets)
        XCTAssertEqual(fallbackCount, packets)
        let speedup = fallbackMs / max(fastMs, 0.0001)
        print(
            String(
                format: "[AstraTrack2] LiveDanmaku %d packets: fast=%.2fms fallback=%.2fms speedup=%.2fx",
                packets, fastMs, fallbackMs, speedup))
    }
}
