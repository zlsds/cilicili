import Foundation
import os
import XCTest

@testable import bili

private final class Build1061MockURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    private static let lock = OSAllocatedUnfairLock<Handler?>(initialState: nil)
    private static let recordedHostsLock = OSAllocatedUnfairLock<[String]>(initialState: [])

    static func install(_ handler: @escaping Handler) {
        recordedHostsLock.withLock { $0.removeAll() }
        lock.withLock { $0 = handler }
    }

    static func reset() {
        lock.withLock { $0 = nil }
        recordedHostsLock.withLock { $0.removeAll() }
    }

    static var recordedHosts: [String] {
        recordedHostsLock.withLock { $0 }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        if let host = request.url?.host {
            Self.recordedHostsLock.withLock { $0.append(host) }
        }
        guard let handler = Self.lock.withLock({ $0 }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class Build1061NetworkAndPatchP1Tests: XCTestCase {
    func testCommentFirstPageCacheIsolatesAccounts() throws {
        let cache = BiliCommentFirstPageCache(ttl: 90, maxEntries: 8)
        let pageA = try JSONDecoder.bili.decode(
            CommentPage.self,
            from: Data(#"{"replies":[{"rpid":1001,"like":1,"content":{"message":"account A"}}]}"#.utf8))
        let pageB = try JSONDecoder.bili.decode(
            CommentPage.self,
            from: Data(#"{"replies":[{"rpid":2002,"like":2,"content":{"message":"account B"}}]}"#.utf8))

        let now: TimeInterval = 1_000
        cache.store(pageA, oid: "555", type: 1, sort: .hot, accountIdentity: "111|m1|v1", now: now)
        cache.store(pageB, oid: "555", type: 1, sort: .hot, accountIdentity: "222|m1|v2", now: now)

        XCTAssertEqual(
            cache.page(oid: "555", type: 1, sort: .hot, accountIdentity: "111|m1|v1", now: now + 5)?.replies?.first?.rpid,
            1001)
        XCTAssertEqual(
            cache.page(oid: "555", type: 1, sort: .hot, accountIdentity: "222|m1|v2", now: now + 5)?.replies?.first?.rpid,
            2002)
        XCTAssertNil(
            cache.page(oid: "555", type: 1, sort: .hot, accountIdentity: "guest|m0|v0", now: now + 5))

        cache.invalidate(oid: "555", type: 1)
        XCTAssertNil(cache.page(oid: "555", type: 1, sort: .hot, accountIdentity: "111|m1|v1", now: now + 5))
        XCTAssertNil(cache.page(oid: "555", type: 1, sort: .hot, accountIdentity: "222|m1|v2", now: now + 5))
    }

    func testProportionalThumbnailPixelSizeHandlesNonFiniteAndNonPositiveInputs() {
        let cases: [(CGSize, CGFloat)] = [
            (CGSize(width: CGFloat.nan, height: 100), 2),
            (CGSize(width: 100, height: CGFloat.infinity), 2),
            (CGSize(width: -CGFloat.infinity, height: -50), 3),
            (CGSize(width: 0, height: 0), 0),
            (CGSize(width: -120, height: -80), -2),
            (CGSize(width: 120, height: 80), CGFloat.nan),
            (CGSize(width: 120, height: 80), CGFloat.infinity),
            (CGSize(width: CGFloat.greatestFiniteMagnitude, height: 100), 3),
        ]
        for (size, scale) in cases {
            let result = String.biliProportionalThumbnailPixelSize(
                fitting: size, scale: scale, minimum: 96, maximum: 640)
            XCTAssertGreaterThanOrEqual(result.width, 96)
            XCTAssertLessThanOrEqual(result.width, 640)
            XCTAssertGreaterThanOrEqual(result.height, 96)
            XCTAssertLessThanOrEqual(result.height, 640)
        }
    }

    func testCommentContentFastPathDetectsEmoteURLsAndMultipleJumpURLKeys() throws {
        let emoteGoodsURLJSON = """
            {"message":"hi","emote":{"[x]":{"text":"[x]","url":"https://mall.bilibili.com/goods/123"}}}
            """
        let emoteGoodsURL = try JSONDecoder.bili.decode(CommentContent.self, from: Data(emoteGoodsURLJSON.utf8))
        XCTAssertTrue(emoteGoodsURL.containsGoodsPromotion)

        let emoteLotteryWebpJSON = """
            {"message":"hi","emote":{"[l]":{"text":"[l]","webp_url":"https://i0.hdslb.com/lottery/prize.webp"}}}
            """
        let emoteLotteryWebp = try JSONDecoder.bili.decode(CommentContent.self, from: Data(emoteLotteryWebpJSON.utf8))
        XCTAssertTrue(emoteLotteryWebp.containsLotteryMetadata)

        let emoteKeyGoodsJSON = """
            {"message":"hi","emote":{"[会员购专属]":{"text":"normal"}}}
            """
        let emoteKeyGoods = try JSONDecoder.bili.decode(CommentContent.self, from: Data(emoteKeyGoodsJSON.utf8))
        XCTAssertTrue(emoteKeyGoods.containsGoodsPromotion)

        let multiJumpURLJSON = """
            {"message":"check","jump_url":{},"jump_urls":{"x":{"title":"活动","pc_url":"https://www.bilibili.com/lottery/abc"}}}
            """
        let multiJumpURL = try JSONDecoder.bili.decode(CommentContent.self, from: Data(multiJumpURLJSON.utf8))
        XCTAssertTrue(multiJumpURL.containsLotteryMetadata)

        let malformedJumpURLJSON = """
            {"message":"check","jump_url":"https://mall.bilibili.com/goods/999"}
            """
        let malformedJumpURL = try JSONDecoder.bili.decode(CommentContent.self, from: Data(malformedJumpURLJSON.utf8))
        XCTAssertTrue(malformedJumpURL.containsGoodsPromotion)
    }

    func testPreconnectTargetURLsMatchActiveFeedSource() {
        XCTAssertEqual(
            BiliAPIClient.preconnectTargetURLs(feedSource: .app, force: false),
            [BiliURLSessionFactory.preconnectAppAPIURL, BiliURLSessionFactory.preconnectAPIURL])
        XCTAssertEqual(
            BiliAPIClient.preconnectTargetURLs(feedSource: .web, force: false),
            [BiliURLSessionFactory.preconnectAPIURL])
        XCTAssertEqual(
            BiliAPIClient.preconnectTargetURLs(feedSource: .web, force: true),
            [BiliURLSessionFactory.preconnectAPIURL, BiliURLSessionFactory.preconnectAppAPIURL])
    }

    func testCanonicalCacheURLStripsAntiBotParamsAndCoalescingIgnoresEphemeralHeaders() throws {
        let u1 = try XCTUnwrap(
            URL(string: "https://api.bilibili.com/x/space/wbi/arc/search?mid=1&dm_img_str=AAA&dm_cover_img_str=BBB&wts=1&w_rid=x"))
        let u2 = try XCTUnwrap(
            URL(string: "https://api.bilibili.com/x/space/wbi/arc/search?dm_cover_img_str=ZZZ&dm_img_str=YYY&mid=1&wts=9&w_rid=y"))
        XCTAssertEqual(BiliAPIClient.canonicalCacheURLString(for: u1), "https://api.bilibili.com/x/space/wbi/arc/search?mid=1")
        XCTAssertEqual(BiliAPIClient.canonicalCacheURLString(for: u1), BiliAPIClient.canonicalCacheURLString(for: u2))

        let encoded1 = try XCTUnwrap(
            URL(string: "https://api.bilibili.com/x/space/wbi/arc/search?keyword=a%20b&dm_img_str=AAA&dm_cover_img_str=BBB"))
        XCTAssertEqual(
            BiliAPIClient.canonicalCacheURLString(for: encoded1),
            "https://api.bilibili.com/x/space/wbi/arc/search?keyword=a%20b")

        var reqA = URLRequest(url: u1)
        reqA.setValue("trace-1", forHTTPHeaderField: "x-bili-trace-id")
        reqA.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        reqA.setValue("no-cache", forHTTPHeaderField: "Pragma")
        reqA.setValue("Agent/1", forHTTPHeaderField: "User-Agent")

        var reqB = URLRequest(url: u2)
        reqB.setValue("trace-2", forHTTPHeaderField: "X-Bili-Trace-Id")
        reqB.setValue("Agent/1", forHTTPHeaderField: "User-Agent")

        XCTAssertEqual(
            BiliAPIClient.readRequestCoalescingKey(for: reqA),
            BiliAPIClient.readRequestCoalescingKey(for: reqB))
    }

    func testAPIResponseDiskCacheLoadAsyncMatchesSync() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Build1061DiskCache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let cache = BiliAPIResponseDiskCache(directoryURL: dir, capacityBytes: 4 * 1024 * 1024)
        let payload = Data(#"{"code":0,"data":{"ok":true}}"#.utf8)
        let policy = BiliAPIResponseCachePolicy(freshTTL: 120, staleTTL: 600)
        let now = Date()

        cache.store(payload, for: "k1", policy: policy, now: now)
        await cache.waitForPendingWrites()

        let syncFresh = cache.load(for: "k1", allowingStale: false, now: now.addingTimeInterval(10))
        let asyncFresh = await cache.loadAsync(for: "k1", allowingStale: false, now: now.addingTimeInterval(10))
        XCTAssertEqual(syncFresh?.data, payload)
        XCTAssertEqual(asyncFresh?.data, payload)
        XCTAssertEqual(syncFresh?.isFresh, true)
        XCTAssertEqual(asyncFresh?.isFresh, true)

        let asyncStaleDisallowed = await cache.loadAsync(
            for: "k1", allowingStale: false, now: now.addingTimeInterval(200))
        XCTAssertNil(asyncStaleDisallowed)

        let asyncStaleAllowed = await cache.loadAsync(
            for: "k1", allowingStale: true, now: now.addingTimeInterval(200))
        XCTAssertEqual(asyncStaleAllowed?.data, payload)
        XCTAssertEqual(asyncStaleAllowed?.isFresh, false)
    }

    func testSponsorBlockFastFailoverOnTimeoutAndDNSAndCommentsGrpcRetryPolicy() async throws {
        let primary = URL(string: "https://sb-p.example/api")!
        let backup = URL(string: "https://sb-b.example/api")!
        Build1061MockURLProtocol.install { request in
            let url = try XCTUnwrap(request.url)
            if url.host == "sb-p.example" {
                throw URLError(.timedOut)
            }
            let response = HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (response, Data(#"[{"UUID":"b1","category":"sponsor","actionType":"skip","segment":[10,20]}]"#.utf8))
        }
        defer { Build1061MockURLProtocol.reset() }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Build1061MockURLProtocol.self]
        let service = SponsorBlockService(
            baseURL: primary, backupBaseURLs: [backup], session: URLSession(configuration: config),
            retryDelay: .zero, cache: SponsorBlockSegmentCache())

        let segments = try await service.fetchSkipSegments(
            bvid: "BV1FastFailover", cid: 1, categories: ["sponsor"])
        XCTAssertEqual(segments.map(\.uuid), ["b1"])
        XCTAssertEqual(Build1061MockURLProtocol.recordedHosts, ["sb-p.example", "sb-b.example"])

        // Deterministic gRPC errors must fail fast; transient errors retry.
        XCTAssertFalse(BiliAPIClient.shouldRetryCommentsGrpcError(CancellationError()))
        XCTAssertFalse(BiliAPIClient.shouldRetryCommentsGrpcError(BiliReplyMainListCodec.CodecError.missingAccessKey))
        XCTAssertFalse(BiliAPIClient.shouldRetryCommentsGrpcError(BiliReplyMainListCodec.CodecError.invalidResponse))
        XCTAssertFalse(
            BiliAPIClient.shouldRetryCommentsGrpcError(
                BiliReplyMainListCodec.CodecError.grpcStatus(header: "grpc-status", code: 13)))
        XCTAssertFalse(BiliAPIClient.shouldRetryCommentsGrpcError(BiliReplyMainListCodec.CodecError.httpStatus(400)))
        XCTAssertTrue(BiliAPIClient.shouldRetryCommentsGrpcError(BiliReplyMainListCodec.CodecError.httpStatus(503)))
        XCTAssertTrue(BiliAPIClient.shouldRetryCommentsGrpcError(URLError(.timedOut)))
    }
}
