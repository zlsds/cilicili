import CoreGraphics
import Foundation
import SwiftUI
import XCTest

@testable import bili

final class HomeColdStartLoadingOptimizationTests: XCTestCase {
    private let sampleCover = "https://i0.hdslb.com/bfs/archive/cold-start-sample.jpg"

    @MainActor func testProportionalCoverThumbnailMatchesPrefetchAndRenderedCardsAcrossRatios() throws {
        let layouts: [HomeFeedLayout] = [
            .doubleColumn, .borderedDoubleColumn, .borderedSingleColumn, .singleColumn,
        ]
        let widths: [CGFloat] = [440, 390]
        let ratios: [(aspect: VideoCoverAspectRatio, doubleSuffix: String)] = [
            (.sixteenByNine, "@480w_270h"),
            (.sixteenByTen, "@480w_300h"),
            (.fourByThree, "@480w_360h"),
        ]
        let video = try JSONDecoder.bili.decode(
            VideoItem.self,
            from: Data(#"{"id":1,"bvid":"BV1Cover","title":"封面测试","pic":"\#(sampleCover)"}"#.utf8))
        let display = VideoCardDisplayModel(video: video)

        for layout in layouts {
            let maxLen = layout == .singleColumn ? 720 : 480
            for width in widths {
                for entry in ratios {
                    let metrics = HomeFeedLayoutMetrics(
                        mode: layout, containerWidth: width, viewportHeight: 956,
                        horizontalSizeClass: .compact, coverAspectRatio: entry.aspect)
                    let renderedSize: CGSize
                    switch layout {
                    case .singleColumn:
                        renderedSize = try XCTUnwrap(metrics.singleColumnFixedCoverSize)
                    case .borderedSingleColumn:
                        renderedSize = try XCTUnwrap(metrics.borderedSingleColumnCoverSize)
                    case .doubleColumn, .borderedDoubleColumn:
                        renderedSize = try XCTUnwrap(metrics.doubleColumnFixedCoverSize)
                    }
                    let renderedURL = try XCTUnwrap(
                        display.coverThumbnailURL(fitting: renderedSize, scale: 3, maximumPixelLength: maxLen))
                    let metricsProfile = HomeFeedCoverPrefetchProfile.make(
                        layout: layout, metrics: metrics, displayScale: 3)
                    let fallbackProfile = HomeFeedCoverPrefetchProfile.fallback(
                        for: layout, coverAspectRatio: entry.aspect)
                    let metricsPrefetchURL = try XCTUnwrap(metricsProfile.source(for: sampleCover)).url
                    let fallbackPrefetchURL = try XCTUnwrap(fallbackProfile.source(for: sampleCover)).url

                    XCTAssertEqual(
                        renderedURL.absoluteString.biliImageCacheIdentityURLString(),
                        metricsPrefetchURL.absoluteString.biliImageCacheIdentityURLString(),
                        "layout=\(layout) width=\(width) ratio=\(entry.aspect.rawValue)")
                    XCTAssertEqual(
                        renderedURL.absoluteString.biliImageCacheIdentityURLString(),
                        fallbackPrefetchURL.absoluteString.biliImageCacheIdentityURLString(),
                        "fallback layout=\(layout) width=\(width) ratio=\(entry.aspect.rawValue)")
                    if layout == .doubleColumn || layout == .borderedDoubleColumn {
                        XCTAssertTrue(
                            renderedURL.absoluteString.contains(entry.doubleSuffix),
                            "Expected \(entry.doubleSuffix) in \(renderedURL.absoluteString)")
                    }
                }
            }
        }
    }

    @MainActor func testLibraryStoreColdLaunchMigrationSkipsRetiredKeyScansOnceMigrated() {
        let suiteName = "ColdStartMigrationSkipTest.\(UUID().uuidString)"
        let tracking = RetiredKeyTrackingUserDefaults(suiteName: suiteName)!
        defer { tracking.removePersistentDomain(forName: suiteName) }

        let first = LibraryStore(userDefaults: tracking)
        XCTAssertFalse(first.didSkipColdLaunchMigrationOnInit)
        XCTAssertGreaterThan(tracking.nonVersionObjectLookups, 0)

        tracking.resetCounters()
        let second = LibraryStore(userDefaults: tracking)
        XCTAssertTrue(second.didSkipColdLaunchMigrationOnInit)
        XCTAssertEqual(tracking.nonVersionObjectLookups, 0)
    }

    func testHomeFeedPreloadHonorsRequestedInitialDelayWithoutClampingTo160ms() {
        XCTAssertEqual(HomeFeedMediaPreloadCoordinator.normalizedPlaybackPreloadInitialDelay(0.75), 0.75, accuracy: 0.0001)
        XCTAssertEqual(HomeFeedMediaPreloadCoordinator.normalizedPlaybackPreloadInitialDelay(1.2), 1.2, accuracy: 0.0001)
        XCTAssertEqual(HomeFeedMediaPreloadCoordinator.normalizedPlaybackPreloadInitialDelay(0.0), 0.04, accuracy: 0.0001)
        XCTAssertEqual(HomeFeedMediaPreloadCoordinator.normalizedPlaybackPreloadInitialDelay(-0.5), 0.04, accuracy: 0.0001)

        // DSF P1: nil-size HomeFeedCoverPrefetchProfile.make preserves coverAspectRatio (not 16:9 default)
        let zeroMetrics = HomeFeedLayoutMetrics(
            mode: .doubleColumn, containerWidth: 0, viewportHeight: 0,
            horizontalSizeClass: .compact, coverAspectRatio: .fourByThree)
        let profile = HomeFeedCoverPrefetchProfile.make(layout: .doubleColumn, metrics: zeroMetrics, displayScale: 3)
        XCTAssertEqual(
            profile.source(for: sampleCover)?.url.absoluteString.biliImageCacheIdentityURLString(),
            HomeFeedCoverPrefetchProfile.fallback(for: .doubleColumn, coverAspectRatio: .fourByThree)
                .source(for: sampleCover)?.url.absoluteString.biliImageCacheIdentityURLString())
    }

    func testCommentContentFastPathScansEmoteAndVoteGoodsLotteryMetadata() throws {
        let emoteGoodsJSON = #"""
            {
              "message": "普通评论 [商品表情]",
              "emote": {
                "[商品表情]": {
                  "text": "[商品表情]",
                  "url": "https://i0.hdslb.com/bfs/emote/shop.png",
                  "jump_title": "会员购好物",
                  "jump_url": "https://mall.bilibili.com/detail.html?itemsId=123"
                }
              }
            }
            """#
        let emoteGoods = try JSONDecoder.bili.decode(CommentContent.self, from: Data(emoteGoodsJSON.utf8))
        XCTAssertTrue(emoteGoods.containsGoodsPromotion)

        let voteLotteryJSON = #"""
            {
              "message": "支持一下",
              "vote": { "id": 42, "title": "互动抽奖赢周边", "count": 99 }
            }
            """#
        let voteLottery = try JSONDecoder.bili.decode(CommentContent.self, from: Data(voteLotteryJSON.utf8))
        XCTAssertTrue(voteLottery.containsLotteryMetadata)
    }

    @MainActor func testHomeViewModelColdStartRestoresSnapshotStagesBannerAndCachesNextLaunchStandby() async throws {
        let cached = try JSONDecoder.bili.decode(
            VideoItem.self, from: Data(#"{"id":1,"bvid":"BV1Cached","title":"缓存推荐"}"#.utf8))
        let fresh = try JSONDecoder.bili.decode(
            VideoItem.self, from: Data(#"{"id":2,"bvid":"BV1Fresh","title":"新鲜推荐"}"#.utf8))

        let storage = TestColdStartSnapshotStorage(
            initial: HomeFeedSnapshotRestore(videos: [cached], lastSeenMarkerIndex: nil))
        let gate = ColdStartNetworkGate()
        ColdStartMockURLProtocol.install { request in
            gate.markEnteredAndWait()
            return try gate.nextResponse(for: request)
        }
        defer { ColdStartMockURLProtocol.reset() }

        let (api, model) = try makeColdStartModel(storage: storage)

        // 1. Cold start displays snapshot immediately and stages fresh network batch in capsule + next-launch standby
        //    WITHOUT abruptly replacing the visible feed (zero cold-start flash).
        gate.setNextBody(
            #"{"code":0,"data":{"item":[{"id":2,"bvid":"BV1Fresh","title":"新鲜推荐","goto":"av","idx":20}]}}"#)
        let firstLoad = Task { await model.loadInitial() }
        await gate.waitUntilEntered()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(model.videos.map(\.bvid), ["BV1Cached"])
        XCTAssertEqual(model.state, .loaded)
        XCTAssertTrue(model.isDisplayingColdStartSnapshot)
        XCTAssertTrue(model.isBackgroundColdStartRefreshing)
        gate.release()
        await firstLoad.value
        XCTAssertEqual(model.videos.map(\.bvid), ["BV1Cached"])
        XCTAssertEqual(model.pendingColdStartFreshVideos.map(\.bvid), [fresh.bvid])
        XCTAssertEqual(model.state, .loaded)
        XCTAssertFalse(model.isBackgroundColdStartRefreshing)
        let savedStandby = await storage.currentStandby()
        XCTAssertEqual(savedStandby?.videos.map(\.bvid), [fresh.bvid])

        // 2. Next launch when user ignored the capsule directly consumes next-launch standby (brand new, zero flash!),
        //    promotes it to regular snapshot, and stages the following batch for the launch after that.
        let nextGate = ColdStartNetworkGate()
        ColdStartMockURLProtocol.install { request in
            nextGate.markEnteredAndWait()
            return try nextGate.nextResponse(for: request)
        }
        nextGate.setNextBody(
            #"{"code":0,"data":{"item":[{"id":3,"bvid":"BV1NextBatch","title":"下下批推荐","goto":"av","idx":30}]}}"#)
        let (_, secondModel) = try makeColdStartModel(storage: storage, libraryDefaults: api.libraryStore)
        let secondLoad = Task { await secondModel.loadInitial() }
        await nextGate.waitUntilEntered()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(secondModel.videos.map(\.bvid), [fresh.bvid])
        let standbyAfterConsume = await storage.currentStandby()
        XCTAssertNil(standbyAfterConsume)
        let promotedRegular = await storage.currentRegular()
        XCTAssertEqual(promotedRegular?.videos.map(\.bvid), [fresh.bvid])
        nextGate.release()
        await secondLoad.value
        XCTAssertEqual(secondModel.videos.map(\.bvid), [fresh.bvid])
        XCTAssertEqual(secondModel.pendingColdStartFreshVideos.map(\.bvid), ["BV1NextBatch"])
        let nextStandby = await storage.currentStandby()
        XCTAssertEqual(nextStandby?.videos.map(\.bvid), ["BV1NextBatch"])

        // 3. Tapping the capsule applies the pending batch immediately (preserving previous items below the divider)
        //    and clears next-launch standby so next launch won't repeat the already-consumed batch.
        let bannerRevision = secondModel.requestRevision
        secondModel.applyPendingColdStartFreshVideos()
        XCTAssertEqual(secondModel.requestRevision, bannerRevision + 1)
        XCTAssertEqual(secondModel.videos.map(\.bvid), ["BV1NextBatch", "BV1Fresh"])
        XCTAssertEqual(secondModel.lastSeenMarkerIndex, 1)
        XCTAssertTrue(secondModel.pendingColdStartFreshVideos.isEmpty)
        let standbyAfterTap = await storage.currentStandby()
        XCTAssertNil(standbyAfterTap)

        // 4. Offline cold start retains restored snapshot instead of replacing it with an error state.
        let offlineStorage = TestColdStartSnapshotStorage(
            initial: HomeFeedSnapshotRestore(videos: [cached], lastSeenMarkerIndex: nil))
        let offlineGate = ColdStartNetworkGate(blocksOnlyFirstRequest: true)
        offlineGate.failNext(URLError(.notConnectedToInternet))
        ColdStartMockURLProtocol.install { request in
            offlineGate.markEnteredAndWait()
            return try offlineGate.nextResponse(for: request)
        }
        let (_, offlineModel) = try makeColdStartModel(storage: offlineStorage)
        let offlineLoad = Task { await offlineModel.loadInitial() }
        await offlineGate.waitUntilEntered()
        offlineGate.release()
        await offlineLoad.value
        XCTAssertEqual(offlineModel.videos.map(\.bvid), ["BV1Cached"])
        XCTAssertEqual(offlineModel.state, .loaded)
        XCTAssertFalse(offlineModel.isDisplayingColdStartSnapshot)
    }

    @MainActor func testHomeRuntimeSettingsStoreReadsSavedLayoutBeforeBind() {
        let suiteName = "HomeRuntimeSettingsFallbackTest.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let library = LibraryStore(userDefaults: defaults)
        library.setHomeFeedLayout(.singleColumn)

        let store = HomeRuntimeSettingsStore()
        XCTAssertEqual(store.currentSnapshot(fallback: library).homeFeedLayout, .singleColumn)
        store.bind(library)
        XCTAssertEqual(store.currentSnapshot(fallback: library).homeFeedLayout, .singleColumn)
    }

    func testCommentContentFastPathPreservesDecodingParity() throws {
        let plainJSON = #"{"message":"普通评论","members":[],"jump_url":{},"at_name_to_mid":{},"max_line":6}"#
        let plain = try JSONDecoder.bili.decode(CommentContent.self, from: Data(plainJSON.utf8))
        XCTAssertEqual(plain.message, "普通评论")
        XCTAssertTrue(plain.mentions.isEmpty)
        XCTAssertFalse(plain.containsGoodsPromotion)
        XCTAssertFalse(plain.containsLotteryMetadata)

        let lotteryMessageJSON = #"{"message":"转发抽奖送礼","members":[],"jump_url":{},"max_line":6}"#
        let lotteryMessage = try JSONDecoder.bili.decode(CommentContent.self, from: Data(lotteryMessageJSON.utf8))
        XCTAssertTrue(lotteryMessage.containsLotteryMetadata)

        let mentionJSON =
            #"{"message":"@小明 你好","members":[{"mid":12345,"uname":"小明"}],"at_name_to_mid":{"小明":12345},"jump_url":{}}"#
        let mentioned = try JSONDecoder.bili.decode(CommentContent.self, from: Data(mentionJSON.utf8))
        XCTAssertEqual(mentioned.mentions.first?.mid, 12345)
        XCTAssertEqual(mentioned.mentions.first?.name, "小明")

        let goodsJSON =
            #"{"message":"看看这个","members":[],"jump_url":{},"goods_item_id":9988}"#
        let goods = try JSONDecoder.bili.decode(CommentContent.self, from: Data(goodsJSON.utf8))
        XCTAssertTrue(goods.containsGoodsPromotion)

        let emoteJSON =
            #"{"message":"不错[doge]","emote":{"[doge]":{"text":"[doge]","url":"https://i0.hdslb.com/bfs/emote/doge.png"}},"pictures":[{"img_src":"https://i0.hdslb.com/bfs/reply/pic.jpg","img_width":800,"img_height":600}],"members":[],"at_name_to_mid":{}}"#
        let rich = try JSONDecoder.bili.decode(CommentContent.self, from: Data(emoteJSON.utf8))
        XCTAssertEqual(rich.emote(for: "[doge]")?.url, "https://i0.hdslb.com/bfs/emote/doge.png")
        XCTAssertEqual(rich.pictures.count, 1)
        XCTAssertFalse(rich.containsGoodsPromotion)
        XCTAssertFalse(rich.containsLotteryMetadata)
    }

    @MainActor private func makeColdStartModel(
        storage: any HomeFeedSnapshotStoring, libraryDefaults: LibraryStore? = nil
    ) throws -> (BiliAPIClient, HomeViewModel) {
        let suiteName = "ColdStartHomeModelTests.\(UUID().uuidString)"
        let keychain = KeychainStore.inMemory(service: suiteName)
        try keychain.save("SESSDATA=session; DedeUserID=1001", for: "LOGIN_COOKIE_HEADER")
        try keychain.save("session", for: "SESSDATA")
        try keychain.save("access-key", for: "ACCESS_KEY")
        try keychain.save(LoginCredentialKind.web.rawValue, for: "LOGIN_CREDENTIAL_KIND")
        let sessionStore = SessionStore(keychain: keychain)
        try sessionStore.saveLoginCookies(["SESSDATA": "session", "DedeUserID": "1001"], credentialKind: .web)
        let library: LibraryStore
        if let libraryDefaults {
            library = libraryDefaults
        } else {
            let defaults = UserDefaults(suiteName: suiteName)!
            library = LibraryStore(userDefaults: defaults)
            library.setHomeRecommendFeedSourcePreference(.app)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ColdStartMockURLProtocol.self]
        let session = URLSession(configuration: configuration)
        let api = BiliAPIClient(
            session: session, sessionStore: sessionStore, libraryStore: library,
            homeRecommendDiagnosticsStore: .shared)
        let model = HomeViewModel(
            api: api, libraryStore: library, sessionStore: sessionStore, snapshotStorage: storage)
        return (api, model)
    }
}

private final class RetiredKeyTrackingUserDefaults: UserDefaults {
    private static let sampledRetiredKeys: Set<String> = [
        "cc.bili.experimental.dynamicFeedCategories.v1",
        "cc.bili.dynamic.videoFilterExperimentEnabled.v1",
        "cc.bili.videoDetail.nativeToolbarPickerExperimentEnabled.v1",
        "cc.bili.appearance.bottomScrollEdgeBlurExperimentEnabled.v1",
    ]
    private let lock = NSLock()
    private var trackedCount = 0
    var nonVersionObjectLookups: Int { lock.withLock { trackedCount } }
    func resetCounters() { lock.withLock { trackedCount = 0 } }
    override func object(forKey defaultName: String) -> Any? {
        if Self.sampledRetiredKeys.contains(defaultName) {
            lock.withLock { trackedCount += 1 }
        }
        return super.object(forKey: defaultName)
    }
}

private final class TestColdStartSnapshotStorage: HomeFeedSnapshotStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: HomeFeedSnapshotRestore?
    private var standby: HomeFeedSnapshotRestore?
    init(initial: HomeFeedSnapshotRestore?, standby: HomeFeedSnapshotRestore? = nil) {
        self.stored = initial
        self.standby = standby
    }
    func currentRegular() async -> HomeFeedSnapshotRestore? { lock.withLock { stored } }
    func currentStandby() async -> HomeFeedSnapshotRestore? { lock.withLock { standby } }
    func save(videos: [VideoItem], context _: HomeFeedSnapshotContext, lastSeenMarkerIndex: Int?) {
        lock.withLock {
            stored = HomeFeedSnapshotRestore(videos: videos, lastSeenMarkerIndex: lastSeenMarkerIndex)
        }
    }
    func load(context _: HomeFeedSnapshotContext) async -> HomeFeedSnapshotRestore? {
        lock.withLock { stored }
    }
    func loadForColdStart(context _: HomeFeedSnapshotContext) async -> HomeFeedColdStartRestore? {
        lock.withLock {
            if let standby, !standby.videos.isEmpty {
                return HomeFeedColdStartRestore(restore: standby, isFromNextLaunchStandby: true)
            }
            guard let stored, !stored.videos.isEmpty else { return nil }
            return HomeFeedColdStartRestore(restore: stored, isFromNextLaunchStandby: false)
        }
    }
    func saveNextLaunchStandby(videos: [VideoItem], context _: HomeFeedSnapshotContext) {
        lock.withLock {
            standby = videos.isEmpty ? nil : HomeFeedSnapshotRestore(videos: videos, lastSeenMarkerIndex: nil)
        }
    }
    func clearNextLaunchStandby(context _: HomeFeedSnapshotContext) {
        lock.withLock { standby = nil }
    }
}

private final class ColdStartNetworkGate: @unchecked Sendable {
    private let lock = NSLock()
    private let releaseSemaphore = DispatchSemaphore(value: 0)
    private let blocksOnlyFirstRequest: Bool
    private var entered = false
    private var waiters = [CheckedContinuation<Void, Never>]()
    private var nextBody = #"{"code":0,"data":{"item":[]}}"#
    private var nextError: Error?

    init(blocksOnlyFirstRequest: Bool = false) {
        self.blocksOnlyFirstRequest = blocksOnlyFirstRequest
    }
    func setNextBody(_ body: String) {
        lock.withLock {
            nextBody = body
            nextError = nil
        }
    }
    func failNext(_ error: Error) { lock.withLock { nextError = error } }
    func markEnteredAndWait() {
        let (shouldBlock, pending) = lock.withLock { () -> (Bool, [CheckedContinuation<Void, Never>]) in
            let wasEntered = entered
            entered = true
            let list = waiters
            waiters.removeAll()
            return (!blocksOnlyFirstRequest || !wasEntered, list)
        }
        pending.forEach { $0.resume() }
        if shouldBlock { _ = releaseSemaphore.wait(timeout: .now() + 5) }
    }
    func waitUntilEntered() async {
        let alreadyEntered = lock.withLock { entered }
        if alreadyEntered { return }
        await withCheckedContinuation { continuation in
            lock.withLock {
                if entered {
                    continuation.resume()
                } else {
                    waiters.append(continuation)
                }
            }
        }
    }
    func release() { releaseSemaphore.signal() }
    func nextResponse(for request: URLRequest) throws -> (HTTPURLResponse, Data) {
        let (body, error) = lock.withLock { (nextBody, nextError) }
        if let error { throw error }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"])!
        return (response, Data(body.utf8))
    }
}

private final class ColdStartMockURLProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    static func install(_ handler: @escaping (URLRequest) throws -> (HTTPURLResponse, Data)) {
        lock.withLock { self.handler = handler }
    }
    static func reset() { lock.withLock { handler = nil } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let current = Self.lock.withLock { Self.handler }
        guard let current else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try current(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
    override func stopLoading() {}
}
