import Foundation
import UIKit
import XCTest

@testable import bili

private final class OptimizationTestURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?

    static func install(_ newHandler: @escaping @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)) {
        lock.lock()
        handler = newHandler
        lock.unlock()
    }

    static func reset() {
        lock.lock()
        handler = nil
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let current = Self.handler
        Self.lock.unlock()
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

final class VideoDetailLoadingOptimizationTests: XCTestCase {
    private func makeTestImage() -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 9))
        return renderer.image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 16, height: 9))
        }
    }

    @MainActor
    private func makeMockEnvironment() -> (
        api: BiliAPIClient, sessionStore: SessionStore, libraryStore: LibraryStore
    ) {
        let suiteName = "cc.bili.tests.detail-optimization.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        let keychain = KeychainStore.inMemory(service: suiteName)
        let sessionStore = SessionStore(keychain: keychain)
        let libraryStore = LibraryStore(userDefaults: defaults)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OptimizationTestURLProtocol.self]
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        let session = URLSession(configuration: config)
        let api = BiliAPIClient(
            session: session, sessionStore: sessionStore, libraryStore: libraryStore,
            homeRecommendDiagnosticsStore: .shared)
        return (api, sessionStore, libraryStore)
    }

    private func makeVideo(
        bvid: String = "BV1opt000001", aid: Int = 1001, cid: Int = 2001,
        pic: String? = "https://i0.hdslb.com/bfs/archive/sample.jpg",
        owner: VideoOwner? = VideoOwner(mid: 501, name: "TestUP", face: nil),
        stat: VideoStat? = VideoStat(view: 1200, danmaku: 34, reply: 5, like: 60, coin: 12, favorite: 8),
        pubdate: Int? = 1_700_000_000
    ) -> VideoItem {
        VideoItem(
            bvid: bvid, aid: aid, title: "Optimization Test Video", pic: pic, desc: nil, duration: 180,
            pubdate: pubdate, owner: owner, stat: stat, cid: cid, pages: nil, dimension: nil, ugcSeason: nil)
    }

    @MainActor func testRelatedArtworkPrefetchPolicyUsesExpandedLimitsZeroSleepAndMatchingInset() {
        XCTAssertEqual(VideoDetailViewModel.relatedArtworkPrefetchLimit(prefersConservativePlayback: false), 6)
        XCTAssertEqual(VideoDetailViewModel.relatedArtworkPrefetchLimit(prefersConservativePlayback: true), 4)
        XCTAssertEqual(VideoDetailViewModel.relatedArtworkPrefetchDelayNanoseconds, 0)

        let layoutWidth: CGFloat = 430
        let customInset: CGFloat = 20
        let specWithCustomInset = VideoDetailViewModel.relatedArtworkPrefetchSpec(
            layoutWidth: layoutWidth, displayScale: 3, prefersConservativePlayback: false,
            horizontalPadding: customInset)
        let expectedLayout = VideoDetailRelatedListLayout(
            layoutWidth: layoutWidth, horizontalPadding: customInset)
        XCTAssertEqual(specWithCustomInset.coverSize, expectedLayout.coverSize)
        XCTAssertEqual(
            specWithCustomInset.targetPixelSize,
            String.biliThumbnailMaxPixelSide(
                fitting: expectedLayout.coverSize, scale: 3,
                maximumPixelLength: VideoDetailRelatedStyle.standardCoverMaximumPixelLength))

        let defaultInsetSpec = VideoDetailViewModel.relatedArtworkPrefetchSpec(
            layoutWidth: layoutWidth, displayScale: 3, prefersConservativePlayback: false)
        let defaultInsetLayout = VideoDetailRelatedListLayout(layoutWidth: layoutWidth)
        XCTAssertEqual(defaultInsetSpec.coverSize, defaultInsetLayout.coverSize)

        // DSF P1: transition cover candidates include bordered single-column 432x240 (#crop-180) and 4:3 (#crop-133)
        let candidates = VideoDetailTransitionCoverResolver.candidateCoverURLs(
            for: "https://i0.hdslb.com/bfs/archive/aspect-test.jpg",
            prefersConservativePlayback: false, displayScale: 3
        ).map(\.absoluteString)
        XCTAssertTrue(candidates.contains { $0.contains("432w_240h") })
        XCTAssertTrue(candidates.contains { $0.contains("480w_360h") })
    }

    func testFirstFrameGatingPolicyRunsConcurrentlyOnNormalNetworkAndProtectsConservativeNetwork() {
        XCTAssertFalse(
            VideoDetailViewModel.shouldWaitForFirstFrameForDetailMetadata(
                autoplayEnabled: true, shouldPreferConservativePlayback: false))
        XCTAssertTrue(
            VideoDetailViewModel.shouldWaitForFirstFrameForDetailMetadata(
                autoplayEnabled: true, shouldPreferConservativePlayback: true))
        XCTAssertFalse(
            VideoDetailViewModel.shouldWaitForFirstFrameForDetailMetadata(
                autoplayEnabled: false, shouldPreferConservativePlayback: true))

        XCTAssertFalse(
            VideoDetailViewModel.shouldWaitForFirstFrameForUploaderAndInteraction(
                autoplayEnabled: true, shouldPreferConservativePlayback: false))
        XCTAssertTrue(
            VideoDetailViewModel.shouldWaitForFirstFrameForUploaderAndInteraction(
                autoplayEnabled: true, shouldPreferConservativePlayback: true))

        XCTAssertFalse(
            VideoDetailViewModel.shouldWaitForFirstFrameForRelated(
                autoplayEnabled: true, shouldPreferConservativePlayback: false))
        XCTAssertTrue(
            VideoDetailViewModel.shouldWaitForFirstFrameForRelated(
                autoplayEnabled: true, shouldPreferConservativePlayback: true))

        XCTAssertEqual(
            VideoDetailViewModel.postFirstFrameRelatedDelayNanoseconds(shouldPreferConservativePlayback: false), 0)
        XCTAssertEqual(
            VideoDetailViewModel.postFirstFrameRelatedDelayNanoseconds(shouldPreferConservativePlayback: true),
            150_000_000)
    }

    @MainActor
    func testBeginInitialLoadIfNeededAndLoadAreIdempotent() async {
        OptimizationTestURLProtocol.install { request in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"])!
            return (response, Data(#"{"code":0,"data":{}}"#.utf8))
        }
        defer { OptimizationTestURLProtocol.reset() }

        let (api, sessionStore, libraryStore) = makeMockEnvironment()
        let vm = VideoDetailViewModel(
            seedVideo: makeVideo(bvid: "BV1idempotent\(UUID().uuidString.prefix(6))"),
            api: api, libraryStore: libraryStore, sessionStore: sessionStore,
            sponsorBlockService: SponsorBlockService())

        XCTAssertFalse(vm.hasStartedInitialLoad)
        XCTAssertEqual(vm.initialLoadExecutionCount, 0)

        vm.beginInitialLoadIfNeeded()
        vm.beginInitialLoadIfNeeded()
        XCTAssertTrue(vm.hasStartedInitialLoad)

        await vm.load()
        await Task.yield()

        XCTAssertLessThanOrEqual(vm.initialLoadExecutionCount, 1)
    }

    func testTransitionCoverResolverHitsFitAndCrop178MemoryCacheBuckets() {
        let rawPic = "https://i0.hdslb.com/bfs/archive/transition_cover_test.jpg"
        let fitURL = URL(string: rawPic.biliImageThumbnailURL(maxSide: 720))!
        let cropURL = URL(string: rawPic.biliCoverThumbnailURL(width: 480, height: 270))!
        let testImage = makeTestImage()

        // Single-column #fit bucket hit
        let fitStore = RemoteImageDecodedMemoryStore()
        let fitKey = RemoteImageDecodedMemoryStore.cacheKeyString(
            for: fitURL, scale: 3, targetPixelSize: 720, decodePolicy: .standard)
        fitStore.store(
            testImage, forCacheKey: fitKey,
            identity: fitURL.absoluteString.biliImageCacheIdentityURLString(), sourcePixelSize: nil)

        let fitHit = VideoDetailTransitionCoverResolver.cachedTransitionCover(
            for: rawPic, memoryStore: fitStore, prefersConservativePlayback: false, displayScale: 3)
        XCTAssertNotNil(fitHit)
        XCTAssertEqual(fitHit?.url, fitURL)
        XCTAssertEqual(
            VideoDetailTransitionCoverResolver.resolvedTransitionCoverURL(
                for: rawPic, memoryStore: fitStore, prefersConservativePlayback: false, displayScale: 3),
            fitURL)

        // Double-column #crop-178 bucket hit
        let cropStore = RemoteImageDecodedMemoryStore()
        let cropKey = RemoteImageDecodedMemoryStore.cacheKeyString(
            for: cropURL, scale: 3, targetPixelSize: 480, decodePolicy: .standard)
        cropStore.store(
            testImage, forCacheKey: cropKey,
            identity: cropURL.absoluteString.biliImageCacheIdentityURLString(), sourcePixelSize: nil)

        let cropHit = VideoDetailTransitionCoverResolver.cachedTransitionCover(
            for: rawPic, memoryStore: cropStore, prefersConservativePlayback: false, displayScale: 3)
        XCTAssertNotNil(cropHit)
        XCTAssertEqual(cropHit?.url, cropURL)
        XCTAssertEqual(
            VideoDetailTransitionCoverResolver.resolvedTransitionCoverURL(
                for: rawPic, memoryStore: cropStore, prefersConservativePlayback: false, displayScale: 3),
            cropURL)

        // Empty cache falls back to standard thumbnail URL
        let emptyStore = RemoteImageDecodedMemoryStore()
        let fallback = VideoDetailTransitionCoverResolver.resolvedTransitionCoverURL(
            for: rawPic, memoryStore: emptyStore, prefersConservativePlayback: false, displayScale: 3)
        XCTAssertEqual(fallback, URL(string: rawPic.biliCoverThumbnailURL(width: 720, height: 405)))
    }

    @MainActor
    func testSeededMetadataVisibilityBeforeFullDetailResolves() {
        let store = VideoDetailDescriptionRenderStore()
        XCTAssertFalse(store.hasResolvedDetailMetadata)
        XCTAssertFalse(store.hasSeededMetadata)

        var seededSnapshot = VideoDetailDescriptionRenderSnapshot()
        seededSnapshot.titleText = "Seeded Title"
        seededSnapshot.owner = VideoOwner(mid: 77, name: "SeedUP", face: nil)
        seededSnapshot.viewCountText = "1.2万"
        seededSnapshot.danmakuCountText = "88"
        seededSnapshot.publishDateText = "2024-01-01"
        seededSnapshot.hasResolvedDetailMetadata = false
        store.update(seededSnapshot)

        XCTAssertFalse(store.hasResolvedDetailMetadata)
        XCTAssertTrue(store.hasSeededMetadata)

        let presentation = VideoDetailInfoPresentation(store: store, isExpanded: false)
        XCTAssertEqual(presentation.ownerName, "SeedUP")
        XCTAssertTrue(presentation.metadataText.contains("SeedUP"))
        XCTAssertTrue(presentation.metadataText.contains("1.2万观看"))

        XCTAssertNil(
            VideoDetailInfoPresentation.seededMetadataText(
                ownerName: "   ", viewCount: nil, danmakuCount: 0, pubdate: nil))
        let formatted = VideoDetailInfoPresentation.seededMetadataText(
            ownerName: "UP", viewCount: 2500, danmakuCount: 12, pubdate: nil)
        XCTAssertEqual(formatted?.ownerName, "UP")
        XCTAssertEqual(formatted?.detailMetadataText, "2500观看 · 12弹幕")
    }
}
