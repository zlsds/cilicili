import Foundation
import os
import UIKit
import XCTest

@testable import bili

final class AstraWaveFeedCacheOptimizationTests: XCTestCase {
    // MARK: - Helpers

    @MainActor
    private func makeTestAPI(
        cookieHeader: String,
        protocolClass: AnyClass = AstraWaveStubURLProtocol.self
    ) throws -> BiliAPIClient {
        let suite = "AstraWaveFeedCacheOptimizationTests.\(UUID().uuidString)"
        let keychain = KeychainStore.inMemory(service: suite)
        let cookieValues = cookieHeader.split(separator: ";").reduce(into: [String: String]()) { values, item in
            let parts = item.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { return }
            values[String(parts[0]).trimmingCharacters(in: .whitespaces)] = String(parts[1]).trimmingCharacters(
                in: .whitespaces)
        }
        try keychain.save(cookieHeader, for: "LOGIN_COOKIE_HEADER")
        try keychain.save(cookieValues["SESSDATA"] ?? "", for: "SESSDATA")
        try keychain.save(LoginCredentialKind.web.rawValue, for: "LOGIN_CREDENTIAL_KIND")
        let sessionStore = SessionStore(keychain: keychain)
        if cookieValues["DedeUserID"] != nil {
            try sessionStore.saveLoginCookies(cookieValues, credentialKind: .web)
        }
        let defaults = UserDefaults(suiteName: suite)!
        let libraryStore = LibraryStore(userDefaults: defaults)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [protocolClass]
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        return BiliAPIClient(
            session: URLSession(configuration: configuration),
            sessionStore: sessionStore,
            libraryStore: libraryStore,
            homeRecommendDiagnosticsStore: .shared
        )
    }

    private static func jsonResponse(for request: URLRequest, body: String, statusCode: Int = 200) -> (
        HTTPURLResponse, Data
    ) {
        let response = HTTPURLResponse(
            url: request.url!, statusCode: statusCode, httpVersion: nil,
            headerFields: ["Content-Type": "application/json"])!
        return (response, Data(body.utf8))
    }

    private static func samplePNGData(color: UIColor = .systemBlue) throws -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        return try XCTUnwrap(
            UIGraphicsImageRenderer(size: CGSize(width: 12, height: 12), format: format).pngData { ctx in
                color.setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: 12, height: 12))
            })
    }

    // MARK: - 1. Wave 1 #3: Dynamic Feed post-unwrap callback skips non-zero / nil payload

    @MainActor
    func testGetPayloadUnwrappedCallbackFiresOnlyOnCodeZeroWithValidPayload() async throws {
        await BiliAPIResponseMemoryCache.shared.clear()
        let callbackCount = OSAllocatedUnfairLock(initialState: 0)
        let capturedPayloads = OSAllocatedUnfairLock<[Data]>(initialState: [])

        let validJSON = #"{"code":0,"message":"0","data":{"items":[{"id_str":"1001","type":"DYNAMIC_TYPE_WORD"}],"has_more":false,"offset":""}}"#
        AstraWaveStubURLProtocol.reset { request in
            Self.jsonResponse(for: request, body: validJSON)
        }
        defer { AstraWaveStubURLProtocol.reset(nil) }

        let api = try makeTestAPI(cookieHeader: "SESSDATA=test; DedeUserID=9001")
        let validResult: DynamicFeedData = try await api.getPayload(
            path: "/x/polymer/web-dynamic/v1/feed/all",
            query: ["type": "all"],
            cachePolicy: .reloadIgnoringLocalCacheData,
            onUnwrappedData: { data in
                callbackCount.withLock { $0 += 1 }
                capturedPayloads.withLock { $0.append(data) }
            }
        )
        XCTAssertEqual(validResult.items?.first?.id, "1001")
        XCTAssertEqual(callbackCount.withLock { $0 }, 1)
        XCTAssertEqual(capturedPayloads.withLock { $0.first }, Data(validJSON.utf8))

        // Non-zero code must NEVER invoke onUnwrappedData
        AstraWaveStubURLProtocol.reset { request in
            Self.jsonResponse(for: request, body: #"{"code":-101,"message":"账号未登录","data":{"items":[]}}"#)
        }
        do {
            let _: DynamicFeedData = try await api.getPayload(
                path: "/x/polymer/web-dynamic/v1/feed/all",
                query: ["type": "all"],
                cachePolicy: .reloadIgnoringLocalCacheData,
                onUnwrappedData: { _ in callbackCount.withLock { $0 += 1 } }
            )
            XCTFail("Expected API error for code -101")
        } catch BiliAPIError.api(let code, _) {
            XCTAssertEqual(code, -101)
        }
        XCTAssertEqual(callbackCount.withLock { $0 }, 1)

        // code == 0 with null data must NEVER invoke onUnwrappedData
        AstraWaveStubURLProtocol.reset { request in
            Self.jsonResponse(for: request, body: #"{"code":0,"message":"0","data":null}"#)
        }
        do {
            let _: DynamicFeedData = try await api.getPayload(
                path: "/x/polymer/web-dynamic/v1/feed/all",
                query: ["type": "all"],
                cachePolicy: .reloadIgnoringLocalCacheData,
                onUnwrappedData: { _ in callbackCount.withLock { $0 += 1 } }
            )
            XCTFail("Expected missingPayload for null data")
        } catch BiliAPIError.missingPayload {}
        XCTAssertEqual(callbackCount.withLock { $0 }, 1)
    }

    @MainActor
    func testGetPayloadUnwrappedCallbackFiresOnFreshMemoryAndDecodedCacheHits() async throws {
        await BiliAPIResponseMemoryCache.shared.clear()
        BiliAPIDecodedObjectCache.shared.clear()
        let callbackCount = OSAllocatedUnfairLock(initialState: 0)
        let networkCount = OSAllocatedUnfairLock(initialState: 0)

        let validJSON = #"{"code":0,"message":"0","data":{"items":[{"id_str":"2002","type":"DYNAMIC_TYPE_WORD"}],"has_more":false,"offset":""}}"#
        AstraWaveStubURLProtocol.reset { request in
            networkCount.withLock { $0 += 1 }
            return Self.jsonResponse(for: request, body: validJSON)
        }
        defer { AstraWaveStubURLProtocol.reset(nil) }

        let api = try makeTestAPI(cookieHeader: "SESSDATA=test; DedeUserID=9002")
        let policy = BiliAPIResponseCachePolicy(freshTTL: 60, staleTTL: 60)

        // 1. Network fill
        let _: DynamicFeedData = try await api.getPayload(
            path: "/x/polymer/web-dynamic/v1/feed/all",
            query: ["type": "all", "page_cache_probe": "1"],
            responseCachePolicy: policy,
            onUnwrappedData: { _ in callbackCount.withLock { $0 += 1 } }
        )
        XCTAssertEqual(networkCount.withLock { $0 }, 1)
        XCTAssertEqual(callbackCount.withLock { $0 }, 1)

        // 2. Fresh decoded-object cache hit must still invoke onUnwrappedData
        let _: DynamicFeedData = try await api.getPayload(
            path: "/x/polymer/web-dynamic/v1/feed/all",
            query: ["type": "all", "page_cache_probe": "1"],
            responseCachePolicy: policy,
            onUnwrappedData: { _ in callbackCount.withLock { $0 += 1 } }
        )
        XCTAssertEqual(networkCount.withLock { $0 }, 1)
        XCTAssertEqual(callbackCount.withLock { $0 }, 2)

        // 3. Clear decoded cache so fresh raw memory cache handles the hit; must still invoke onUnwrappedData
        BiliAPIDecodedObjectCache.shared.clear()
        let _: DynamicFeedData = try await api.getPayload(
            path: "/x/polymer/web-dynamic/v1/feed/all",
            query: ["type": "all", "page_cache_probe": "1"],
            responseCachePolicy: policy,
            onUnwrappedData: { _ in callbackCount.withLock { $0 += 1 } }
        )
        XCTAssertEqual(networkCount.withLock { $0 }, 1)
        XCTAssertEqual(callbackCount.withLock { $0 }, 3)
    }

    // MARK: - 2. Wave 2 #7: Single persistent image disk cache

    func testImageURLCacheIsMemoryOnlyAndFastDiskHandlesPersistenceAndStats() async throws {
        XCTAssertEqual(BiliURLSessionFactory.imageURLCache.diskCapacity, 0)
        XCTAssertGreaterThan(BiliURLSessionFactory.imageURLCache.memoryCapacity, 0)

        let pngData = try Self.samplePNGData(color: .systemIndigo)
        AstraWaveStubImageProtocol.reset { _ in (200, pngData) }
        defer { AstraWaveStubImageProtocol.reset(nil) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("astra-fast-disk-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fastDisk = RemoteImageFastDiskCache(directoryURL: tempDir, capacityBytes: 64 * 1024 * 1024)
        let memoryStore = RemoteImageDecodedMemoryStore()
        let cache = RemoteImageCache(
            sessionFactory: { AstraWaveStubImageProtocol.makeSession() },
            decodedMemoryStore: memoryStore,
            fastDiskCache: fastDisk
        )

        let url = try XCTUnwrap(URL(string: "https://i0.hdslb.com/bfs/archive/single-disk.jpg@480w_270h.avif"))
        let loaded = await cache.load(url: url, scale: 2, targetPixelSize: 480, cachePolicy: .standard, priority: .visible)
        XCTAssertNotNil(loaded)
        await fastDisk.waitForPendingWrites()

        let statsBeforeClear = await cache.statistics()
        XCTAssertGreaterThan(statsBeforeClear.diskUsage, 0)
        XCTAssertEqual(statsBeforeClear.diskCapacity, fastDisk.currentCapacityBytes)
        XCTAssertEqual(BiliURLSessionFactory.imageURLCache.diskCapacity, 0)

        await cache.clearMemoryCache(cancelInFlight: true)
        let reloaded = await cache.load(
            url: url, scale: 2, targetPixelSize: 480, cachePolicy: .standard, priority: .visible)
        XCTAssertNotNil(reloaded)
        XCTAssertEqual(AstraWaveStubImageProtocol.recordedCount(), 1)

        await cache.clearDiskCache()
        let statsAfterClear = await cache.statistics()
        XCTAssertEqual(statsAfterClear.diskUsage, 0)
    }

    // MARK: - 3. Wave 2 #9: DynamicJSONValue, DynamicMajor & dynamicMajorFallbackLive parity + timing

    func testDynamicMajorArchiveOpusDrawLivePaidAndFallbackParity() throws {
        let archiveJSON = #"""
            {
              "type": "MAJOR_TYPE_ARCHIVE",
              "archive": {
                "aid": 123456,
                "bvid": "BV1xx411c7mD",
                "title": "视频标题",
                "cover": "https://i0.hdslb.com/bfs/archive/cover.jpg",
                "desc": "视频简介",
                "duration_text": "03:45",
                "is_upower_exclusive": true,
                "stat": { "play": "12.5万", "danmaku": "320", "reply": 10, "like": 200, "coin": 30, "favorite": 40 }
              },
              "extra_unknown_key": true
            }
            """#
        let archiveMajor = try JSONDecoder.bili.decode(DynamicMajor.self, from: Data(archiveJSON.utf8))
        XCTAssertEqual(archiveMajor.archive?.aid, 123456)
        XCTAssertEqual(archiveMajor.archive?.bvid, "BV1xx411c7mD")
        XCTAssertEqual(archiveMajor.archive?.duration, 225)
        XCTAssertEqual(archiveMajor.archive?.isChargingExclusive, true)
        XCTAssertEqual(archiveMajor.archive?.stat?.play, 125_000)
        XCTAssertEqual(archiveMajor.archive?.stat?.danmaku, 320)
        XCTAssertTrue(archiveMajor.diagnosticKeys.contains("extra_unknown_key"))

        let opusJSON = #"""
            {
              "type": "MAJOR_TYPE_OPUS",
              "opus": {
                "opus_id": "889900",
                "jump_url": "https://www.bilibili.com/opus/889900",
                "title": "专栏标题",
                "summary": { "text": "图文摘要内容" },
                "pics": [{ "url": "https://i0.hdslb.com/bfs/new_dyn/a.jpg", "width": 1080, "height": 1440, "is_live_photo": true }]
              }
            }
            """#
        let opusMajor = try JSONDecoder.bili.decode(DynamicMajor.self, from: Data(opusJSON.utf8))
        XCTAssertEqual(opusMajor.opus?.opusID, "889900")
        XCTAssertEqual(opusMajor.opus?.title, "专栏标题")
        XCTAssertEqual(opusMajor.opus?.summary?.displayText, "图文摘要内容")
        XCTAssertEqual(opusMajor.opus?.pics?.count, 1)
        XCTAssertEqual(opusMajor.opus?.pics?.first?.isLiveImage, true)

        let drawJSON = #"""
            {
              "type": "MAJOR_TYPE_DRAW",
              "draw": {
                "title": "图集标题",
                "desc": { "text": "图集描述" },
                "items": [{ "src": "https://i0.hdslb.com/bfs/new_dyn/b.gif", "width": 640, "height": 480, "is_gif": 1 }]
              }
            }
            """#
        let drawMajor = try JSONDecoder.bili.decode(DynamicMajor.self, from: Data(drawJSON.utf8))
        XCTAssertEqual(drawMajor.draw?.title, "图集标题")
        XCTAssertEqual(drawMajor.draw?.displayText, "图集描述")
        XCTAssertEqual(drawMajor.draw?.items?.count, 1)
        XCTAssertEqual(drawMajor.draw?.items?.first?.isAnimatedGIF, true)

        let liveRcmdJSON = #"""
            {
              "type": "MAJOR_TYPE_LIVE_RCMD",
              "live_rcmd": {
                "content": "{\"live_play_info\":{\"room_id\":22637261,\"uid\":672328094,\"title\":\"直播间测试\",\"live_status\":1,\"area_name\":\"虚拟主播\",\"cover\":\"https://i0.hdslb.com/bfs/live/cover.jpg\"}}"
              }
            }
            """#
        let liveMajor = try JSONDecoder.bili.decode(DynamicMajor.self, from: Data(liveRcmdJSON.utf8))
        XCTAssertEqual(liveMajor.live?.roomID, 22637261)
        XCTAssertEqual(liveMajor.live?.uid, 672328094)
        XCTAssertEqual(liveMajor.live?.title, "直播间测试")
        XCTAssertEqual(liveMajor.live?.areaName, "虚拟主播")

        // Fallback live inside `additional` must resolve without JSONEncoder/Decoder round-trip
        let fallbackLiveJSON = #"""
            {
              "type": "MAJOR_TYPE_NONE",
              "additional": {
                "room_id": 778899,
                "title": "回退直播",
                "live_status": 1,
                "link": "https://live.bilibili.com/778899"
              }
            }
            """#
        let fallbackLiveMajor = try JSONDecoder.bili.decode(DynamicMajor.self, from: Data(fallbackLiveJSON.utf8))
        XCTAssertEqual(fallbackLiveMajor.live?.roomID, 778899)
        XCTAssertEqual(fallbackLiveMajor.live?.title, "回退直播")

        // Timing benchmark over 500 mixed DynamicMajor decodes
        let fixtures = [archiveJSON, opusJSON, drawJSON, liveRcmdJSON, fallbackLiveJSON].map { Data($0.utf8) }
        let start = CACurrentMediaTime()
        for i in 0..<500 {
            _ = try JSONDecoder.bili.decode(DynamicMajor.self, from: fixtures[i % fixtures.count])
        }
        let elapsedMs = (CACurrentMediaTime() - start) * 1_000
        XCTAssertLessThan(elapsedMs, 5_000, "500 DynamicMajor decodes took \(elapsedMs)ms")
    }

    func testDynamicJSONValueContainerOrderingAndTypes() throws {
        let json = #"{"str":"hello","flagTrue":true,"flagFalse":false,"intVal":42,"doubleVal":3.14,"nullVal":null,"arr":[1,false,"x"],"obj":{"nested":true}}"#
        let value = try JSONDecoder.bili.decode(DynamicJSONValue.self, from: Data(json.utf8))
        guard case .object(let dict) = value else {
            return XCTFail("Expected object")
        }
        XCTAssertEqual(dict["str"], .string("hello"))
        XCTAssertEqual(dict["flagTrue"], .bool(true))
        XCTAssertEqual(dict["flagFalse"], .bool(false))
        XCTAssertEqual(dict["intVal"], .number("42"))
        XCTAssertEqual(dict["doubleVal"], .number("3.140"))
        XCTAssertEqual(dict["nullVal"], .null)
        XCTAssertEqual(dict["arr"], .array([.number("1"), .bool(false), .string("x")]))
        XCTAssertEqual(dict["obj"], .object(["nested": .bool(true)]))
    }

    // MARK: - 4. Wave 3 #14: KeyedDecodingContainer.anyTruthy short-circuit parity

    func testAnyTruthyShortCircuitParity() throws {
        struct FlagProbe: Decodable {
            let result: Bool
            enum CodingKeys: String, CodingKey { case a, b, c }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                result = c.anyTruthy(.a, .b, .c)
            }
        }
        let cases: [(String, Bool)] = [
            (#"{"a":true,"b":false}"#, true),
            (#"{"a":false,"b":true}"#, true),
            (#"{"a":false,"b":false,"c":false}"#, false),
            (#"{"a":false,"b":0,"c":"0"}"#, false),
            (#"{"a":false,"b":1}"#, true),
            (#"{"a":0,"b":"true"}"#, true),
            (#"{"a":"false","b":"1"}"#, true),
            (#"{"a":"no","b":"YES"}"#, true),
            (#"{"a":null,"b":false}"#, false),
            (#"{}"#, false),
        ]
        for (json, expected) in cases {
            let decoded = try JSONDecoder.bili.decode(FlagProbe.self, from: Data(json.utf8))
            XCTAssertEqual(decoded.result, expected, "Mismatch for \(json)")
        }
    }

    // MARK: - 5. Wave 2 #10: Concurrent Uploader & Mine requests

    @MainActor
    func testUploaderSpaceFavoritePreviewsRespectMaxConcurrencyAndMergeByFolderID() async throws {
        let activeCount = OSAllocatedUnfairLock(initialState: 0)
        let peakCount = OSAllocatedUnfairLock(initialState: 0)
        AstraWaveStubURLProtocol.reset { request in
            let current = activeCount.withLock { count -> Int in
                count += 1
                return count
            }
            peakCount.withLock { peak in
                if current > peak { peak = current }
            }
            Thread.sleep(forTimeInterval: 0.08)
            activeCount.withLock { $0 -= 1 }
            let mediaID = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "media_id" }?.value ?? "0"
            return Self.jsonResponse(
                for: request,
                body: #"{"code":0,"data":{"medias":[{"id":\#(mediaID),"bvid":"BV\#(mediaID)","title":"F\#(mediaID)"}]}}"#)
        }
        defer { AstraWaveStubURLProtocol.reset(nil) }

        let api = try makeTestAPI(cookieHeader: "SESSDATA=test; DedeUserID=1001")
        let model = UploaderViewModel(seedOwner: VideoOwner(mid: 123, name: "UP", face: nil), api: api)
        let started = CACurrentMediaTime()
        await model.loadFavoriteFolderPreviews(folderIDs: [1, 2, 3, 4, 5, 6])
        let elapsed = CACurrentMediaTime() - started

        for id in 1...6 {
            XCTAssertEqual(model.favoriteFolderPreviews[id]?.first?.bvid, "BV\(id)")
            XCTAssertEqual(model.favoriteFolderPreviewStates[id], .loaded)
        }
        XCTAssertLessThanOrEqual(peakCount.withLock { $0 }, 3)
        XCTAssertGreaterThanOrEqual(peakCount.withLock { $0 }, 2)
        // 6 × 80ms sequential = 480ms; max-3 concurrent should finish in ~160ms + overhead
        XCTAssertLessThan(elapsed, 0.42)
    }

    @MainActor
    func testMineRefreshFavoriteFolderFetchesPagesAndFoldersConcurrentlyInOrder() async throws {
        let activeCount = OSAllocatedUnfairLock(initialState: 0)
        let peakCount = OSAllocatedUnfairLock(initialState: 0)
        AstraWaveStubURLProtocol.reset { request in
            let current = activeCount.withLock { count -> Int in
                count += 1
                return count
            }
            peakCount.withLock { peak in
                if current > peak { peak = current }
            }
            defer { activeCount.withLock { $0 -= 1 } }
            if request.url?.path == "/x/v3/fav/folder/created/list-all" {
                Thread.sleep(forTimeInterval: 0.08)
                return Self.jsonResponse(
                    for: request,
                    body: #"{"code":0,"data":{"list":[{"id":9,"mid":1001,"attr":2,"media_count":40}]}}"#)
            }
            let pn = Int(
                URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                    .queryItems?.first { $0.name == "pn" }?.value ?? "1") ?? 1
            // Make page 1 slower than page 2 to verify deterministic ascending merge order!
            Thread.sleep(forTimeInterval: pn == 1 ? 0.12 : 0.04)
            let medias = ((pn - 1) * 20 + 1...pn * 20).map { ["aid": $0, "bvid": "BV\($0)", "title": "v\($0)"] }
            let data = try! JSONSerialization.data(withJSONObject: [
                "code": 0, "data": ["medias": medias, "has_more": pn == 1],
            ])
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"])!
            return (response, data)
        }
        defer { AstraWaveStubURLProtocol.reset(nil) }

        let api = try makeTestAPI(cookieHeader: "SESSDATA=test; DedeUserID=1001; bili_jct=csrf")
        let model = MineViewModel(api: api, sessionStore: api.sessionStore)
        let folder = try JSONDecoder.bili.decode(
            FavoriteFolder.self, from: Data(#"{"id":9,"mid":1001,"attr":2}"#.utf8))
        await model.refreshFavoriteFolder(folder)
        await model.loadMoreFavoriteFolder(folder)
        XCTAssertEqual(model.favoriteFolderEntries[9]?.count, 40)

        peakCount.withLock { $0 = 0 }
        let started = CACurrentMediaTime()
        await model.refreshFavoriteFolder(folder)
        let elapsed = CACurrentMediaTime() - started

        let bvids = model.favoriteFolderEntries[9]?.map(\.bvid) ?? []
        XCTAssertEqual(bvids, (1...40).map { "BV\($0)" })
        XCTAssertEqual(model.favoriteFolders.first?.mediaCount, 40)
        XCTAssertGreaterThanOrEqual(peakCount.withLock { $0 }, 2)
        // Sequential = 120 + 40 + 80 = 240ms; concurrent should be ~120ms + overhead
        XCTAssertLessThan(elapsed, 0.22)
    }

    // MARK: - 6. Wave 3 #11: AppTypography.Role.uiFont cache parity + benchmark

    func testAppTypographyUIFontCacheParityAndBenchmark() {
        let categories: [UIContentSizeCategory] = [.small, .large, .extraLarge, .accessibilityMedium]
        let roles: [AppTypography.Role] = [
            .pageTitle, .navigationTitle, .feedVideoTitle, .homeCardTitle, .commentBody, .diagnostic, .badge,
        ]
        for role in roles {
            for category in categories {
                let first = role.uiFont(contentSizeCategory: category)
                let second = role.uiFont(contentSizeCategory: category)
                XCTAssertEqual(first.fontDescriptor, second.fontDescriptor)
                XCTAssertEqual(first.pointSize, second.pointSize, accuracy: 0.0001)
                XCTAssertEqual(first.lineHeight, second.lineHeight, accuracy: 0.0001)
            }
        }
        let start = CACurrentMediaTime()
        for i in 0..<10_000 {
            let role = roles[i % roles.count]
            let cat = categories[i % categories.count]
            _ = role.uiFont(contentSizeCategory: cat)
        }
        let elapsedMs = (CACurrentMediaTime() - start) * 1_000
        XCTAssertLessThan(elapsedMs, 500, "10,000 cached uiFont lookups took \(elapsedMs)ms")
    }

    // MARK: - 7. Wave 3 #12: DanmakuEmoteAttributedTextRenderer placeholder cache & token lookup

    func testDanmakuEmoteRendererOverlappingTieBreakPlaceholderCacheAndBenchmark() {
        let font = UIFont.systemFont(ofSize: 16)
        let color = UIColor.white
        let shadow = NSShadow()
        let emotes: [String: BiliInlineEmote] = [
            "[doge]": BiliInlineEmote(token: "[doge]", url: "https://i0.hdslb.com/bfs/emote/doge.png", width: 32, height: 32),
            "[doge_金]": BiliInlineEmote(token: "[doge_金]", url: "https://i0.hdslb.com/bfs/emote/doge_gold.png", width: 32, height: 32),
            "abc": BiliInlineEmote(token: "abc", url: "https://i0.hdslb.com/bfs/emote/abc.png", width: 24, height: 24),
            "abcdef": BiliInlineEmote(token: "abcdef", url: "https://i0.hdslb.com/bfs/emote/abcdef.png", width: 48, height: 24),
        ]

        // Longest match wins on equal start index
        let rendered = DanmakuEmoteAttributedTextRenderer.render(
            "prefix abcdef [doge] [doge_金] suffix",
            emotes: emotes, font: font, color: color, shadow: shadow,
            cachedImageForURL: { _ in nil }
        )
        XCTAssertEqual(
            Set(rendered.missingImageURLs.map(\.lastPathComponent)),
            ["abcdef.png", "doge.png", "doge_gold.png"]
        )

        // Placeholder cache returns identical instance for rounded size bucket
        let p1 = DanmakuEmoteAttributedTextRenderer.placeholderImage(size: 16.1)
        let p2 = DanmakuEmoteAttributedTextRenderer.placeholderImage(size: 16.4)
        XCTAssertTrue(p1 === p2)

        // 2,000-message render benchmark (mix of plain and emote-bearing danmaku)
        let messages = [
            "普通弹幕没有任何表情符号",
            "哈哈哈 [doge] 太真实了",
            "前方高能 [doge_金] abcdef",
            "无匹配中括号 [not_an_emote] 测试",
        ]
        let start = CACurrentMediaTime()
        for i in 0..<2_000 {
            _ = DanmakuEmoteAttributedTextRenderer.render(
                messages[i % messages.count],
                emotes: emotes, font: font, color: color, shadow: shadow,
                cachedImageForURL: { _ in nil }
            )
        }
        let elapsedMs = (CACurrentMediaTime() - start) * 1_000
        XCTAssertLessThan(elapsedMs, 2_000, "2,000 danmaku emote renders took \(elapsedMs)ms")
    }
}

private final class AstraWaveStubURLProtocol: URLProtocol, @unchecked Sendable {
    private static let handler = OSAllocatedUnfairLock<(@Sendable (URLRequest) -> (HTTPURLResponse, Data))?>(
        initialState: nil)
    private let stopped = OSAllocatedUnfairLock(initialState: false)

    static func reset(_ newHandler: (@Sendable (URLRequest) -> (HTTPURLResponse, Data))?) {
        handler.withLock { $0 = newHandler }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let fn = Self.handler.withLock({ $0 }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotLoadFromNetwork))
            return
        }
        let req = request
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self, !self.stopped.withLock({ $0 }) else { return }
            let (response, data) = fn(req)
            guard !self.stopped.withLock({ $0 }) else { return }
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: data)
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {
        stopped.withLock { $0 = true }
    }
}

private final class AstraWaveStubImageProtocol: URLProtocol, @unchecked Sendable {
    private struct State {
        var handler: (@Sendable (URL) -> (status: Int, data: Data))?
        var count = 0
    }
    private static let state = OSAllocatedUnfairLock(initialState: State())

    static func reset(_ handler: (@Sendable (URL) -> (status: Int, data: Data))?) {
        state.withLock {
            $0.handler = handler
            $0.count = 0
        }
    }

    static func recordedCount() -> Int {
        state.withLock(\.count)
    }

    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AstraWaveStubImageProtocol.self]
        config.urlCache = nil
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let fn = Self.state.withLock({ s -> (@Sendable (URL) -> (Int, Data))? in
            s.count += 1
            return s.handler
        }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotLoadFromNetwork))
            return
        }
        let (status, data) = fn(url)
        let response = HTTPURLResponse(
            url: url, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "image/png"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
