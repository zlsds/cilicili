import Combine
import Foundation
import XCTest

@testable import CiliciliMac

@MainActor
final class Build1183MacCommentRegressionTests: XCTestCase {
    func testReplyPreviewHydratorDefaultQueueCapacityExecutesTwentyDistinctRoots() async throws {
        let hydrator = CommentReplyPreviewHydrator(minRequestInterval: .zero)
        XCTAssertEqual(hydrator.maxQueuedCount, 32)

        var executed: [Int] = []
        for id in 1...20 {
            hydrator.enqueue(rootID: id) {
                executed.append(id)
            }
        }
        let deadline = Date().addingTimeInterval(3)
        while executed.count < 20, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(Set(executed), Set(1...20))
        XCTAssertEqual(executed.count, 20)
    }

    func testEffectiveReplyCountUsesMaxOfReportedAndEmbedded() {
        XCTAssertEqual(
            CommentInlineReplyExpandPolicy.effectiveReplyCount(reportedReplyCount: nil, embeddedReplyCount: 2), 2)
        XCTAssertEqual(
            CommentInlineReplyExpandPolicy.effectiveReplyCount(reportedReplyCount: 0, embeddedReplyCount: 1), 1)
        XCTAssertEqual(
            CommentInlineReplyExpandPolicy.effectiveReplyCount(reportedReplyCount: 5, embeddedReplyCount: 2), 5)
    }

    func testCommentLikeStateStoreRemoveOverrideBroadcastsFallbackAndAllowsFreshServerCount() {
        let store = CommentLikeStateStore()
        let key = CommentLikeEntryKey(accountScope: "31001", oid: "170001", type: 1, rpid: 7001)
        var received: [(CommentLikeEntryKey, CommentLikeDisplayState)] = []
        let cancellable = store.didChange.sink { received.append(($0.key, $0.state)) }
        defer { cancellable.cancel() }

        store.setOverride(.init(isLiked: true, likeCount: 11), for: key)
        store.removeOverride(for: key, fallbackState: .init(isLiked: false, likeCount: 10))
        XCTAssertEqual(received.last?.0, key)
        XCTAssertEqual(received.last?.1, .init(isLiked: false, likeCount: 10))

        let resolved = store.resolvedState(isLiked: false, likeCount: 15, key: key)
        XCTAssertEqual(resolved, .init(isLiked: false, likeCount: 15))
    }

    func testMacDynamicCommentFeedNonAppendReloadIncrementsCommentsRefreshRevision() async throws {
        MacDynamicCommentStubProtocol.install(#"""
        {
          "code": 0,
          "data": {
            "cursor": { "is_end": true, "all_count": 1, "mode": 3 },
            "replies": [
              {
                "rpid": 8001, "oid": 99001, "type": 17, "mid": 1, "like": 2, "rcount": 0, "ctime": 1735689600,
                "member": { "mid": "1", "uname": "动态评论者", "avatar": "" },
                "content": { "message": "动态刷新测试" }
              }
            ]
          }
        }
        """#)
        defer { MacDynamicCommentStubProtocol.reset() }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MacDynamicCommentStubProtocol.self]
        let account = SessionStore(keychain: .inMemoryOnly(service: "Build1183MacComment.\(UUID())"))
        try account.saveLoginCookies(
            ["SESSDATA": "fixture-s", "DedeUserID": "31001", "bili_jct": "fixture-csrf"],
            credentialKind: .web)
        let catalog = DesktopCatalog(account: account, configuration: config)
        let dynamicJSON = #"""
        {
          "id_str": "99001",
          "type": "DYNAMIC_TYPE_WORD",
          "basic": { "comment_id_str": "99001", "comment_type": 17 },
          "modules": {
            "module_author": { "mid": 1, "name": "UP主" },
            "module_stat": { "comment": { "count": 1 } }
          }
        }
        """#
        let item = try JSONDecoder().decode(DynamicFeedItem.self, from: Data(dynamicJSON.utf8))
        let target = try XCTUnwrap(MacCommentTarget.dynamic(item))
        let subject = try XCTUnwrap(
            MacDynamicCommentSubject(item: item, target: target, auth: catalog.snapshot(.interaction)))
        let feed = MacDynamicCommentFeed(subject: subject, catalog: catalog)
        XCTAssertEqual(feed.commentsRefreshRevision, 0)

        feed.loadComments(force: true)
        let deadline = Date().addingTimeInterval(3)
        while feed.commentsRefreshRevision < 1, Date() < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(feed.commentsRefreshRevision, 1)

        feed.loadComments(force: true)
        let deadline2 = Date().addingTimeInterval(3)
        while feed.commentsRefreshRevision < 2, Date() < deadline2 {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(feed.commentsRefreshRevision, 2)
    }
}

private final class MacDynamicCommentStubProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var responseBody: String = #"{"code":0,"data":{}}"#

    static func install(_ body: String) { lock.withLock { responseBody = body } }
    static func reset() { lock.withLock { responseBody = #"{"code":0,"data":{}}"# } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let body = Self.lock.withLock { Self.responseBody }
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "https://api.bilibili.com")!,
            statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
