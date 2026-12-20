import CoreGraphics
import Foundation
import XCTest

@testable import bili

@MainActor
final class RetainedPagerDeckTests: XCTestCase {
    func testPagerIndicatorMotionIgnoresNonFiniteAndDuplicatesAndFlipsNearestAtHalf() {
        let motion = PagerIndicatorMotion()
        XCTAssertEqual(motion.progress, 0)
        XCTAssertEqual(motion.nearestIndex, 0)

        motion.update(.nan)
        XCTAssertEqual(motion.progress, 0)
        XCTAssertEqual(motion.nearestIndex, 0)

        motion.update(.infinity)
        XCTAssertEqual(motion.progress, 0)
        XCTAssertEqual(motion.nearestIndex, 0)

        motion.update(-.infinity)
        XCTAssertEqual(motion.progress, 0)
        XCTAssertEqual(motion.nearestIndex, 0)

        motion.update(0.49)
        XCTAssertEqual(motion.progress, 0.49, accuracy: 0.0001)
        XCTAssertEqual(motion.nearestIndex, 0)

        motion.update(0.50)
        XCTAssertEqual(motion.progress, 0.50, accuracy: 0.0001)
        XCTAssertEqual(motion.nearestIndex, 1)

        // Duplicate update is a no-op
        motion.update(0.50)
        XCTAssertEqual(motion.progress, 0.50, accuracy: 0.0001)
        XCTAssertEqual(motion.nearestIndex, 1)

        motion.update(1.49)
        XCTAssertEqual(motion.nearestIndex, 1)

        motion.update(1.51)
        XCTAssertEqual(motion.nearestIndex, 2)

        motion.reset(to: 0)
        XCTAssertEqual(motion.progress, 0)
        XCTAssertEqual(motion.nearestIndex, 0)
    }

    func testNeighborAdjacencyAndMountRules() {
        let choices = ["all", "video", "pgc", "article", "up"]

        // Single-item list has no neighbors
        XCTAssertFalse(RetainedPagerDeckPolicy.isAdjacent("only", to: "only", in: ["only"]))

        // Nil center has no neighbors
        XCTAssertFalse(RetainedPagerDeckPolicy.isAdjacent("video", to: nil, in: choices))

        // Leading boundary
        XCTAssertFalse(RetainedPagerDeckPolicy.isAdjacent("all", to: "all", in: choices))
        XCTAssertTrue(RetainedPagerDeckPolicy.isAdjacent("video", to: "all", in: choices))
        XCTAssertFalse(RetainedPagerDeckPolicy.isAdjacent("pgc", to: "all", in: choices))

        // Interior center
        XCTAssertFalse(RetainedPagerDeckPolicy.isAdjacent("all", to: "pgc", in: choices))
        XCTAssertTrue(RetainedPagerDeckPolicy.isAdjacent("video", to: "pgc", in: choices))
        XCTAssertFalse(RetainedPagerDeckPolicy.isAdjacent("pgc", to: "pgc", in: choices))
        XCTAssertTrue(RetainedPagerDeckPolicy.isAdjacent("article", to: "pgc", in: choices))
        XCTAssertFalse(RetainedPagerDeckPolicy.isAdjacent("up", to: "pgc", in: choices))

        // Trailing boundary
        XCTAssertTrue(RetainedPagerDeckPolicy.isAdjacent("article", to: "up", in: choices))
        XCTAssertFalse(RetainedPagerDeckPolicy.isAdjacent("pgc", to: "up", in: choices))

        // shouldMount honors selection, visited, and adjacent-to-center
        let visited: Set<String> = ["all"]
        XCTAssertTrue(
            RetainedPagerDeckPolicy.shouldMount("pgc", selection: "pgc", visited: visited, center: "pgc", in: choices))
        XCTAssertTrue(
            RetainedPagerDeckPolicy.shouldMount("all", selection: "pgc", visited: visited, center: "pgc", in: choices))
        XCTAssertTrue(
            RetainedPagerDeckPolicy.shouldMount(
                "video", selection: "pgc", visited: visited, center: "pgc", in: choices))
        XCTAssertTrue(
            RetainedPagerDeckPolicy.shouldMount(
                "article", selection: "pgc", visited: visited, center: "pgc", in: choices))
        XCTAssertFalse(
            RetainedPagerDeckPolicy.shouldMount("up", selection: "pgc", visited: visited, center: "pgc", in: choices))
    }

    func testCommitAtIdleAndWidthChangeRealignmentThreshold() {
        // Commit occurs ONLY when idle and scrolled differs from selection
        XCTAssertNil(RetainedPagerDeckPolicy.idleCommitSelection(isIdle: false, scrolled: "popular", selection: "recommend"))
        XCTAssertNil(RetainedPagerDeckPolicy.idleCommitSelection(isIdle: true, scrolled: nil, selection: "recommend"))
        XCTAssertNil(
            RetainedPagerDeckPolicy.idleCommitSelection(isIdle: true, scrolled: "recommend", selection: "recommend"))
        XCTAssertEqual(
            RetainedPagerDeckPolicy.idleCommitSelection(isIdle: true, scrolled: "popular", selection: "recommend"),
            "popular")

        // Progress clamping
        XCTAssertEqual(RetainedPagerDeckPolicy.clampedProgress(contentOffsetX: -40, containerWidth: 393, pageCount: 3), 0)
        XCTAssertEqual(
            RetainedPagerDeckPolicy.clampedProgress(contentOffsetX: 393, containerWidth: 393, pageCount: 3), 1,
            accuracy: 0.0001)
        XCTAssertEqual(
            RetainedPagerDeckPolicy.clampedProgress(contentOffsetX: 1200, containerWidth: 393, pageCount: 3), 2,
            accuracy: 0.0001)
        XCTAssertEqual(RetainedPagerDeckPolicy.clampedProgress(contentOffsetX: 200, containerWidth: 0, pageCount: 3), 0)
        XCTAssertEqual(RetainedPagerDeckPolicy.clampedProgress(contentOffsetX: .nan, containerWidth: 393, pageCount: 3), 0)
        XCTAssertEqual(RetainedPagerDeckPolicy.clampedProgress(contentOffsetX: 200, containerWidth: 393, pageCount: 1), 0)

        // Width-change threshold (> 0.5pt, ignores 0 -> W)
        XCTAssertFalse(RetainedPagerDeckPolicy.shouldRealignForWidthChange(previousWidth: 0, newWidth: 393))
        XCTAssertFalse(RetainedPagerDeckPolicy.shouldRealignForWidthChange(previousWidth: 393, newWidth: 0))
        XCTAssertFalse(RetainedPagerDeckPolicy.shouldRealignForWidthChange(previousWidth: 393, newWidth: 393.5))
        XCTAssertTrue(RetainedPagerDeckPolicy.shouldRealignForWidthChange(previousWidth: 393, newWidth: 393.6))
        XCTAssertTrue(RetainedPagerDeckPolicy.shouldRealignForWidthChange(previousWidth: 393, newWidth: 852))
        XCTAssertFalse(RetainedPagerDeckPolicy.shouldRealignForWidthChange(previousWidth: .nan, newWidth: 393))
        XCTAssertFalse(RetainedPagerDeckPolicy.shouldRealignForWidthChange(previousWidth: 393, newWidth: .infinity))
    }

    func testTabBarContentScrollViewBinderEligibilityPolicy() {
        // Accepts vertical feed >= 50% width with content width within bounds + 2pt tolerance
        XCTAssertTrue(
            TabBarContentScrollViewPolicy.isEligibleVerticalFeedScrollView(
                contentWidth: 393, boundsWidth: 393, hostBoundsWidth: 393))
        XCTAssertTrue(
            TabBarContentScrollViewPolicy.isEligibleVerticalFeedScrollView(
                contentWidth: 395, boundsWidth: 393, hostBoundsWidth: 393))
        XCTAssertTrue(
            TabBarContentScrollViewPolicy.isEligibleVerticalFeedScrollView(
                contentWidth: 500, boundsWidth: 500, hostBoundsWidth: 1000))

        // Rejects horizontal pager (contentWidth > boundsWidth + 2)
        XCTAssertFalse(
            TabBarContentScrollViewPolicy.isEligibleVerticalFeedScrollView(
                contentWidth: 786, boundsWidth: 393, hostBoundsWidth: 393))
        XCTAssertFalse(
            TabBarContentScrollViewPolicy.isEligibleVerticalFeedScrollView(
                contentWidth: 395.5, boundsWidth: 393, hostBoundsWidth: 393))

        // Rejects narrow iPad sidebar / avatar rail (< 50% host width)
        XCTAssertFalse(
            TabBarContentScrollViewPolicy.isEligibleVerticalFeedScrollView(
                contentWidth: 216, boundsWidth: 216, hostBoundsWidth: 1024))
        XCTAssertFalse(
            TabBarContentScrollViewPolicy.isEligibleVerticalFeedScrollView(
                contentWidth: 499, boundsWidth: 499, hostBoundsWidth: 1000))

        // Rejects zero and non-finite dimensions
        XCTAssertFalse(
            TabBarContentScrollViewPolicy.isEligibleVerticalFeedScrollView(
                contentWidth: 393, boundsWidth: 0, hostBoundsWidth: 393))
        XCTAssertFalse(
            TabBarContentScrollViewPolicy.isEligibleVerticalFeedScrollView(
                contentWidth: 393, boundsWidth: 393, hostBoundsWidth: 0))
        XCTAssertFalse(
            TabBarContentScrollViewPolicy.isEligibleVerticalFeedScrollView(
                contentWidth: .nan, boundsWidth: 393, hostBoundsWidth: 393))
    }

    func testIndicatorInterpolationAndHomePagerFeedModes() {
        let frames: [Int: CGRect] = [
            0: CGRect(x: 16, y: 0, width: 54, height: 44),   // midX = 43
            1: CGRect(x: 74, y: 0, width: 54, height: 44),   // midX = 101
            2: CGRect(x: 132, y: 0, width: 54, height: 44),  // midX = 159
        ]
        XCTAssertEqual(PagerIndicatorLayoutPolicy.interpolatedCenterX(progress: 0, frames: frames) ?? -1, 43, accuracy: 0.001)
        XCTAssertEqual(PagerIndicatorLayoutPolicy.interpolatedCenterX(progress: 0.5, frames: frames) ?? -1, 72, accuracy: 0.001)
        XCTAssertEqual(PagerIndicatorLayoutPolicy.interpolatedCenterX(progress: 2.5, frames: frames) ?? -1, 159, accuracy: 0.001)
        XCTAssertEqual(PagerIndicatorLayoutPolicy.interpolatedCenterX(progress: -1, frames: frames) ?? -1, 43, accuracy: 0.001)
        XCTAssertNil(PagerIndicatorLayoutPolicy.interpolatedCenterX(progress: .nan, frames: frames))
        XCTAssertNil(PagerIndicatorLayoutPolicy.interpolatedCenterX(progress: 0, frames: [:]))

        XCTAssertEqual(PagerIndicatorLayoutPolicy.capsuleWidth(for: 0, progress: 0), 14, accuracy: 0.001)
        XCTAssertEqual(PagerIndicatorLayoutPolicy.capsuleWidth(for: 0, progress: 0.5), 9.5, accuracy: 0.001)
        XCTAssertEqual(PagerIndicatorLayoutPolicy.capsuleWidth(for: 1, progress: 0), 5, accuracy: 0.001)

        XCTAssertEqual(
            HomePageOption.pagerFeedModes(from: [.recommend, .popular, .live, .portraitStream]),
            [.recommend, .popular])
        XCTAssertEqual(
            HomePageOption.pagerFeedModes(from: [.popular, .recommend]),
            [.popular, .recommend])
        XCTAssertEqual(
            HomePageOption.pagerFeedModes(from: [.recommend, .live]),
            [.recommend])
        XCTAssertEqual(HomePageOption.pagerFeedModes(from: [.live]), [])
    }

    func testDynamicPagerFeedKindsExcludesUPAndFallsBackToAll() {
        XCTAssertEqual(
            DynamicFeedKind.pagerFeedKinds(from: [.all, .video, .pgc, .article, .up]),
            [.all, .video, .pgc, .article])
        XCTAssertEqual(
            DynamicFeedKind.pagerFeedKinds(from: [.video, .up, .article]),
            [.video, .article])
        XCTAssertEqual(DynamicFeedKind.pagerFeedKinds(from: [.up]), [.all])
        XCTAssertEqual(DynamicFeedKind.pagerFeedKinds(from: []), [.all])
    }

    func testDynamicFeedQueryPreservesHostMIDAcrossKindsAndNormalizesInvalidMID() {
        XCTAssertEqual(DynamicFeedQuery(kind: .all, hostMID: 12345).hostMID, 12345)
        XCTAssertEqual(DynamicFeedQuery(kind: .video, hostMID: 12345).hostMID, 12345)
        XCTAssertEqual(DynamicFeedQuery(kind: .pgc, hostMID: 12345).hostMID, 12345)
        XCTAssertEqual(DynamicFeedQuery(kind: .article, hostMID: 12345).hostMID, 12345)
        XCTAssertEqual(DynamicFeedQuery(kind: .up, hostMID: 12345).hostMID, 12345)

        XCTAssertNotEqual(
            DynamicFeedQuery(kind: .video, hostMID: 12345),
            DynamicFeedQuery(kind: .video, hostMID: nil))
        XCTAssertNotEqual(
            DynamicFeedQuery(kind: .all, hostMID: 12345),
            DynamicFeedQuery(kind: .video, hostMID: 12345))

        XCTAssertNil(DynamicFeedQuery(kind: .video, hostMID: 0).hostMID)
        XCTAssertNil(DynamicFeedQuery(kind: .all, hostMID: -10).hostMID)
        XCTAssertNil(DynamicFeedQuery(kind: .up, hostMID: nil).hostMID)
    }

    func testDynamicViewModelHolderEvictsOldHostMIDAcrossKinds() throws {
        let suite = "RetainedPagerDeckTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = LibraryStore(userDefaults: defaults)
        let session = SessionStore(keychain: KeychainStore.inMemory(service: suite))
        let api = BiliAPIClient(sessionStore: session, libraryStore: store, homeRecommendDiagnosticsStore: .shared)
        let holder = DynamicViewModelHolder(api: api, libraryStore: store, sessionStore: session)

        holder.selectFeed(.video, hostMID: 101, api: api, libraryStore: store, sessionStore: session)
        let up101Video = try XCTUnwrap(holder.viewModel)
        up101Video.savedScrollOffset = 220
        holder.selectFeed(.all, hostMID: 101, api: api, libraryStore: store, sessionStore: session)
        let up101All = try XCTUnwrap(holder.viewModel)
        up101All.savedScrollOffset = 140

        for mid in [102, 103, 104] {
            holder.selectFeed(.video, hostMID: mid, api: api, libraryStore: store, sessionStore: session)
        }
        XCTAssertEqual(up101Video.savedScrollOffset, 0)
        XCTAssertEqual(up101All.savedScrollOffset, 0)
    }

    func testFetchDynamicFeedCombinesHostMIDAndTypeAndIsolatesDiskSnapshot() async throws {
        await BiliAPIResponseMemoryCache.shared.clear()
        let userMID = 990042
        let snapshotIdentity = try XCTUnwrap(DynamicFeedDiskSnapshotStore.accountIdentity(for: userMID))
        await DynamicFeedDiskSnapshotStore.shared.removeData(for: snapshotIdentity)
        defer {
            Task { await DynamicFeedDiskSnapshotStore.shared.removeData(for: snapshotIdentity) }
            DynamicFeedContractURLProtocol.reset()
        }

        let sentinelBody = Data(#"{"code":0,"data":{"items":[{"id_str":"global-sentinel"}],"has_more":false}}"#.utf8)
        await DynamicFeedDiskSnapshotStore.shared.store(sentinelBody, for: snapshotIdentity)

        let recorder = DynamicQueryRecorder()
        DynamicFeedContractURLProtocol.install { request in
            let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            var dict: [String: String] = [:]
            for item in items { dict[item.name] = item.value ?? "" }
            recorder.record(dict)
            let body = Data(#"{"code":0,"data":{"items":[{"id_str":"up-item"}],"has_more":false}}"#.utf8)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, body)
        }

        let suite = "RetainedPagerDeckTests.api.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let keychain = KeychainStore.inMemory(service: suite)
        let cookieHeader = "SESSDATA=test-session; DedeUserID=\(userMID)"
        try keychain.save(cookieHeader, for: "LOGIN_COOKIE_HEADER")
        try keychain.save("test-session", for: "SESSDATA")
        try keychain.save(LoginCredentialKind.web.rawValue, for: "LOGIN_CREDENTIAL_KIND")
        let sessionStore = SessionStore(keychain: keychain)
        try sessionStore.saveLoginCookies(
            ["SESSDATA": "test-session", "DedeUserID": "\(userMID)"], credentialKind: .web)
        let libraryStore = LibraryStore(userDefaults: UserDefaults(suiteName: suite)!)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DynamicFeedContractURLProtocol.self]
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        let api = BiliAPIClient(
            session: URLSession(configuration: config),
            sessionStore: sessionStore,
            libraryStore: libraryStore,
            homeRecommendDiagnosticsStore: .shared)

        let upAllPage = try await api.fetchDynamicFeed(kind: .all, hostMID: 12345)
        XCTAssertEqual(upAllPage.items?.map(\.id), ["up-item"], "Specific UP .all must never read global disk snapshot")
        XCTAssertEqual(recorder.last?["host_mid"], "12345")
        XCTAssertEqual(recorder.last?["type"], "all")

        let upVideoPage = try await api.fetchDynamicFeed(kind: .video, hostMID: 12345)
        XCTAssertEqual(upVideoPage.items?.map(\.id), ["up-item"])
        XCTAssertEqual(recorder.last?["host_mid"], "12345")
        XCTAssertEqual(recorder.last?["type"], "video")

        let upPlaceholderPage = try await api.fetchDynamicFeed(kind: .up, hostMID: 12345, bypassCache: true)
        XCTAssertEqual(upPlaceholderPage.items?.map(\.id), ["up-item"])
        XCTAssertEqual(recorder.last?["host_mid"], "12345")
        XCTAssertEqual(recorder.last?["type"], "all")

        let globalAfterUP = await DynamicFeedDiskSnapshotStore.shared.freshData(for: snapshotIdentity)
        XCTAssertEqual(globalAfterUP, sentinelBody, "Specific UP requests must not overwrite global disk snapshot")
    }
}

private final class DynamicQueryRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var queries: [[String: String]] = []

    var last: [String: String]? {
        lock.lock()
        defer { lock.unlock() }
        return queries.last
    }

    func record(_ query: [String: String]) {
        lock.lock()
        queries.append(query)
        lock.unlock()
    }
}

private final class DynamicFeedContractURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    private static let state = HandlerState()

    static func install(_ handler: @escaping Handler) { state.install(handler) }
    static func reset() { state.reset() }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "api.bilibili.com"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            let (response, data) = try Self.state.currentHandler()(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    private final class HandlerState: @unchecked Sendable {
        private let lock = NSLock()
        private var handler: Handler?

        func install(_ handler: @escaping Handler) {
            lock.lock()
            self.handler = handler
            lock.unlock()
        }

        func reset() {
            lock.lock()
            handler = nil
            lock.unlock()
        }

        func currentHandler() throws -> Handler {
            lock.lock()
            let activeHandler = handler
            lock.unlock()
            guard let activeHandler else { throw URLError(.badServerResponse) }
            return activeHandler
        }
    }
}
