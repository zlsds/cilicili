import Foundation
import XCTest

@testable import bili

final class CommentReliabilityFixesTests: XCTestCase {
    private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            guard let handler = Self.handler else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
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

    private final class RequestRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var requests: [URLRequest] = []
        func record(_ request: URLRequest) {
            lock.lock()
            requests.append(request)
            lock.unlock()
        }
    }

    @MainActor private func makeAPI(cookieHeader: String, accessKey: String? = nil) throws -> BiliAPIClient {
        let suiteName = "cc.bili.tests.commentReliability.\(UUID().uuidString)"
        let keychain = KeychainStore.inMemory(service: suiteName)
        let cookieValues = cookieHeader.split(separator: ";").reduce(into: [String: String]()) { values, item in
            let parts = item.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { return }
            values[String(parts[0]).trimmingCharacters(in: .whitespaces)] = String(parts[1]).trimmingCharacters(
                in: .whitespaces)
        }
        try keychain.save(cookieHeader, for: "LOGIN_COOKIE_HEADER")
        try keychain.save(cookieValues["SESSDATA"] ?? "", for: "SESSDATA")
        if let accessKey, !accessKey.isEmpty {
            try keychain.save(accessKey, for: "ACCESS_KEY")
        }
        try keychain.save(LoginCredentialKind.web.rawValue, for: "LOGIN_CREDENTIAL_KIND")
        let sessionStore = SessionStore(keychain: keychain)
        if cookieValues["DedeUserID"] != nil {
            try sessionStore.saveLoginCookies(cookieValues, credentialKind: .web)
        }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let libraryStore = LibraryStore(userDefaults: defaults)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        let session = URLSession(configuration: config)
        return BiliAPIClient(
            session: session, sessionStore: sessionStore, libraryStore: libraryStore,
            homeRecommendDiagnosticsStore: .shared, playURLCache: .shared)
    }

    func testMainListGrpcCursorSetsIsEndWhenNextOffsetEmptyOrLoopsWithoutLeakingLegacyNext() throws {
        var emptyOffsetMain = BiliProtoWriter()
        emptyOffsetMain.appendMessage(field: 1) { cursor in
            cursor.appendVarint(field: 1, value: 987654)
            cursor.appendVarint(field: 4, value: 0)
        }
        emptyOffsetMain.appendMessage(field: 20) { pagination in
            pagination.appendString(field: 1, value: "")
        }
        let emptyOffsetPage = try BiliReplyMainListCodec.decodePage(emptyOffsetMain.data, requestOffset: "prev-1")
        XCTAssertNil(emptyOffsetPage.cursor?.nextOffset)
        XCTAssertEqual(emptyOffsetPage.cursor?.next, "987654")
        XCTAssertEqual(emptyOffsetPage.cursor?.isEnd, true)

        var loopingMain = BiliProtoWriter()
        loopingMain.appendMessage(field: 1) { cursor in
            cursor.appendVarint(field: 4, value: 0)
        }
        loopingMain.appendMessage(field: 20) { pagination in
            pagination.appendString(field: 1, value: "same-offset")
        }
        let loopingPage = try BiliReplyMainListCodec.decodePage(loopingMain.data, requestOffset: "same-offset")
        XCTAssertEqual(loopingPage.cursor?.nextOffset, "same-offset")
        XCTAssertEqual(loopingPage.cursor?.isEnd, true)
    }

    func testFoldListGrpcCursorSetsIsEndWhenNextOffsetLoops() throws {
        var fold = BiliProtoWriter()
        fold.appendMessage(field: 2) { pagination in
            pagination.appendString(field: 1, value: "fold-offset-same")
        }
        let page = try BiliReplyFoldListCodec.decodePage(fold.data, requestOffset: "fold-offset-same")
        XCTAssertEqual(page.cursor?.isEnd, true)
    }

    func testGrpcHeadersDoNotAdvertiseGzipEncodingOnUncompressedFrames() {
        let headers = BiliListenerPlaylistCodec.grpcHeaders(
            accessKey: "", buvid: "", networkClass: .wifi, traceID: "trace-1")
        XCTAssertNil(headers["grpc-encoding"])
        XCTAssertEqual(headers["grpc-accept-encoding"], "gzip,identity")
        XCTAssertNil(headers["buvid"])
    }

    func testDecodeSubjectControlMapsReadOnlyFieldThreeToInputDisable() throws {
        var main = BiliProtoWriter()
        main.appendMessage(field: 3) { subject in
            subject.appendVarint(field: 1, value: 42)
            subject.appendVarint(field: 3, value: 1)
            subject.appendVarint(field: 13, value: 0)
        }
        let page = try BiliReplyMainListCodec.decodePage(main.data)
        XCTAssertEqual(page.subjectControl?.inputDisable, true)
    }

    func testCleanRootCommentIsNotMarkedAsGoodsPromotionWhenSubReplyHasGoodsLink() throws {
        let json = """
            {
              "rpid": 1,
              "content": { "message": "正常讨论" },
              "replies": [
                {
                  "rpid": 2,
                  "content": {
                    "message": "买这个",
                    "jump_url": { "x": { "url": "https://mall.bilibili.com/item/1" } }
                  }
                }
              ]
            }
            """
        let cleanRoot = try JSONDecoder.bili.decode(Comment.self, from: Data(json.utf8))
        let goodsSub = try XCTUnwrap(cleanRoot.replies?.first)
        XCTAssertFalse(cleanRoot.containsGoodsPromotion)
        XCTAssertTrue(goodsSub.containsGoodsPromotion)

        let policy = BiliCommentFilterPolicy(
            blocksGoodsComments: true,
            blocksPinnedLotteryComments: false,
            blocksAtOnlyComments: false,
            blockedAtMentionLimit: 0,
            blockedKeywords: [],
            blockedAuthorMIDs: [])
        let filtered = policy.filter([cleanRoot])
        XCTAssertEqual(filtered.map(\.rpid), [1])
        XCTAssertEqual(filtered.first?.replies?.count, 0)
    }

    @MainActor func testFetchCommentsTreatsBiliStatusCode12002AsTerminalClosedWithoutRetrying() async throws {
        await BiliAPIResponseMemoryCache.shared.clear()
        let recorder = RequestRecorder()
        StubURLProtocol.handler = { request in
            recorder.record(request)
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["grpc-status": "0", "bili-status-code": "12002"])!
            return (response, Data())
        }
        defer { StubURLProtocol.handler = nil }

        let api = try makeAPI(cookieHeader: "", accessKey: "app-access-key")
        let page = try await api.fetchComments(oid: "123456", type: 1, cursor: "", sort: .hot)
        XCTAssertEqual(recorder.requests.count, 1)
        XCTAssertEqual(recorder.requests.first?.url?.path, BiliReplyMainListCodec.endpointPath)
        XCTAssertEqual(page.subjectControl?.inputDisable, true)
        XCTAssertEqual(page.cursor?.isEnd, true)
    }

    @MainActor func testBeginInitialCommentsLoadDoesNotClobberActiveDirectLoad() async throws {
        let recorder = RequestRecorder()
        let gate = AsyncStream<Void>.makeStream()
        let started = expectation(description: "direct load started")
        StubURLProtocol.handler = { request in
            recorder.record(request)
            started.fulfill()
            let sem = DispatchSemaphore(value: 0)
            let task = Task {
                for await _ in gate.stream { break }
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 2)
            task.cancel()
            let body = #"{"code":0,"data":{"replies":[{"rpid":11}],"top_replies":[],"cursor":{"next":"","is_end":true}}}"#
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"])!
            return (response, Data(body.utf8))
        }
        defer {
            gate.continuation.finish()
            StubURLProtocol.handler = nil
        }

        let api = try makeAPI(cookieHeader: "SESSDATA=session-value; DedeUserID=1001")
        let video = try JSONDecoder.bili.decode(
            VideoItem.self, from: Data(#"{"aid":555,"bvid":"BVDirectLoad","title":"t","cid":1}"#.utf8))
        let vm = VideoDetailViewModel(
            seedVideo: video, api: api, libraryStore: api.libraryStore, sessionStore: api.sessionStore,
            sponsorBlockService: SponsorBlockService())

        let directTask = Task { await vm.retryComments() }
        await fulfillment(of: [started], timeout: 2)
        XCTAssertNotNil(vm.commentsLoadingTask)

        // Calling beginInitialCommentsLoadIfNeeded while retryComments is active must be a no-op.
        let originalToken = vm.commentsLoadingToken
        vm.beginInitialCommentsLoadIfNeeded(waitForPlaybackStart: false)
        XCTAssertEqual(vm.commentsLoadingToken, originalToken)
        XCTAssertTrue(vm.commentState.isLoading)

        gate.continuation.yield(())
        gate.continuation.finish()
        await directTask.value
        XCTAssertEqual(recorder.requests.count, 1)
        XCTAssertEqual(vm.comments.map(\.id), [11])
    }

    @MainActor func testLoadMoreCommentsReturnsFalseWhenDebounced() async throws {
        let api = try makeAPI(cookieHeader: "SESSDATA=session-value; DedeUserID=1001")
        let video = try JSONDecoder.bili.decode(
            VideoItem.self, from: Data(#"{"aid":777,"bvid":"BVDebounce","title":"t","cid":1}"#.utf8))
        let vm = VideoDetailViewModel(
            seedVideo: video, api: api, libraryStore: api.libraryStore, sessionStore: api.sessionStore,
            sponsorBlockService: SponsorBlockService())

        StubURLProtocol.handler = { request in
            let body = #"{"code":0,"data":{"replies":[{"rpid":1}],"top_replies":[],"cursor":{"next":"c2","is_end":false}}}"#
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"])!
            return (response, Data(body.utf8))
        }
        defer { StubURLProtocol.handler = nil }

        let firstStarted = await vm.loadMoreComments()
        XCTAssertTrue(firstStarted)
        let secondStarted = await vm.loadMoreComments()
        XCTAssertFalse(secondStarted)
    }
}
