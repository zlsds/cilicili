import Foundation
import XCTest

@testable import bili

private final class SpeedTestLockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ initial: Value) { storage = initial }

    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&storage)
    }
}

private final class SpeedTestURLProtocol: URLProtocol, @unchecked Sendable {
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

// Hold the first response without blocking URLSession's protocol queue. This
// exercises the app's actual BiliAPIClient.get/readData/retry stack through
// URLProtocol, not a broker-only fake fetch.
private final class RelatedEpochURLProtocol: URLProtocol, @unchecked Sendable {
    private struct State {
        var starts = 0
        var pending: [Int: RelatedEpochURLProtocol] = [:]
    }
    private static let state = SpeedTestLockedBox(State())
    static var starts: Int { state.withLock { $0.starts } }
    static func reset() { state.withLock { $0 = State() } }
    static func release(_ id: Int, bvid: String) {
        let held = state.withLock { $0.pending.removeValue(forKey: id) }
        guard let held else { return }
        let payload = #"{"code":0,"data":[{"bvid":"\#(bvid)","aid":42,"cid":42,"title":"Fixture","duration":120}]}"#
        held.respond(payload)
    }
    private func respond(_ payload: String) {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(payload.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard request.url?.path == "/x/web-interface/archive/related" else {
            respond(#"{"code":0,"data":{}}"#)
            return
        }
        Self.state.withLock {
            $0.starts += 1
            $0.pending[$0.starts] = self
        }
    }
    override func stopLoading() {
        Self.state.withLock {
            if let id = $0.pending.first(where: { $0.value === self })?.key { $0.pending[id] = nil }
        }
    }
}

final class VideoDetailLoadingSpeedTests: XCTestCase {
    @MainActor
    private func makeMockAPI(cookieHeader: String? = "SESSDATA=s1; DedeUserID=1001; bili_jct=csrf1",
        protocolClass: URLProtocol.Type = SpeedTestURLProtocol.self) throws -> (
        api: BiliAPIClient, sessionStore: SessionStore, libraryStore: LibraryStore
    ) {
        let suiteName = "cc.bili.tests.detail-speed.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        let keychain = KeychainStore.inMemory(service: suiteName)
        if let cookieHeader {
            var cookies: [String: String] = [:]
            for part in cookieHeader.split(separator: ";") {
                let pair = part.split(separator: "=", maxSplits: 1)
                if pair.count == 2 {
                    cookies[pair[0].trimmingCharacters(in: .whitespaces)] = pair[1].trimmingCharacters(in: .whitespaces)
                }
            }
            try keychain.save(cookieHeader, for: "LOGIN_COOKIE_HEADER")
            try keychain.save(cookies["SESSDATA"] ?? "", for: "SESSDATA")
            try keychain.save(LoginCredentialKind.web.rawValue, for: "LOGIN_CREDENTIAL_KIND")
            let sessionStore = SessionStore(keychain: keychain)
            if cookies["DedeUserID"] != nil { try sessionStore.saveLoginCookies(cookies, credentialKind: .web) }
            let libraryStore = LibraryStore(userDefaults: defaults)
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [protocolClass]
            config.urlCache = nil
            config.httpCookieStorage = nil
            config.httpShouldSetCookies = false
            let session = URLSession(configuration: config)
            let api = BiliAPIClient(
                session: session, sessionStore: sessionStore, libraryStore: libraryStore,
                homeRecommendDiagnosticsStore: .shared)
            return (api, sessionStore, libraryStore)
        }

        let sessionStore = SessionStore(keychain: keychain)
        let libraryStore = LibraryStore(userDefaults: defaults)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [protocolClass]
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        let session = URLSession(configuration: config)
        let api = BiliAPIClient(
            session: session, sessionStore: sessionStore, libraryStore: libraryStore,
            homeRecommendDiagnosticsStore: .shared)
        return (api, sessionStore, libraryStore)
    }

    private nonisolated static func jsonResponse(
        for request: URLRequest, status: Int = 200, body: String
    ) -> (HTTPURLResponse, Data) {
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"])!
        return (response, Data(body.utf8))
    }

    private func makeVideo(bvid: String, aid: Int, cid: Int, mid: Int) -> VideoItem {
        VideoItem(
            bvid: bvid, aid: aid, title: "Title \(bvid)", pic: nil, desc: nil, duration: 120,
            pubdate: nil, owner: VideoOwner(mid: mid, name: "UP\(mid)", face: nil),
            stat: VideoStat(view: 100, danmaku: 1, reply: 2, like: 6, coin: 4, favorite: 3),
            cid: cid, pages: nil, dimension: nil, ugcSeason: nil)
    }

    @MainActor
    func testShortRelatedCacheForcesRealNetworkRefreshForSameBVID() async throws {
        await BiliAPIResponseMemoryCache.shared.clear()
        let bvid = "BV1shortcache\(UUID().uuidString.prefix(8))"
        let (api, sessionStore, libraryStore) = try makeMockAPI()

        // Seed only 3 cached related items (< minimumExpandedRelatedCount == 6) into preload cache.
        let shortItems = (1...3).map { makeVideo(bvid: "BV1s\($0)", aid: $0, cid: $0, mid: 700 + $0) }
        await VideoPreloadCenter.shared.storeRelatedVideos(shortItems, for: bvid, api: api)

        let requestCountBox = SpeedTestLockedBox(0)
        SpeedTestURLProtocol.install { request in
            if request.url?.path == "/x/web-interface/archive/related" {
                let callNumber = requestCountBox.withLock { count -> Int in
                    count += 1
                    return count
                }
                if callNumber == 1 {
                    let shortPayload = (1...3).map { index in
                        #"{"bvid":"BV1s\#(index)","aid":\#(index),"cid":\#(index),"title":"Short \#(index)","duration":120,"owner":{"mid":800,"name":"UP"},"stat":{"view":10}}"#
                    }.joined(separator: ",")
                    return Self.jsonResponse(for: request, body: #"{"code":0,"data":[\#(shortPayload)]}"#)
                }
                let freshPayload = (1...8).map { index in
                    #"{"bvid":"BV1fresh\#(index)","aid":\#(100 + index),"cid":\#(100 + index),"title":"Fresh \#(index)","duration":120,"owner":{"mid":800,"name":"UP"},"stat":{"view":10}}"#
                }.joined(separator: ",")
                return Self.jsonResponse(for: request, body: #"{"code":0,"data":[\#(freshPayload)]}"#)
            }
            return Self.jsonResponse(for: request, body: #"{"code":0,"data":{}}"#)
        }
        defer { SpeedTestURLProtocol.reset() }

        // Prime .short HTTP cache with a short 3-item response first to prove forceRefresh bypasses HTTP cache too.
        let primed = try await api.fetchVideoRelated(bvid: bvid, forceRefresh: false)
        XCTAssertEqual(primed.count, 3)
        XCTAssertEqual(requestCountBox.withLock { $0 }, 1)

        let vm = VideoDetailViewModel(
            seedVideo: makeVideo(bvid: bvid, aid: 9100, cid: 8100, mid: 555),
            api: api, libraryStore: libraryStore, sessionStore: sessionStore,
            sponsorBlockService: SponsorBlockService())
        await vm.loadRelated(forceRefresh: false)

        XCTAssertEqual(
            requestCountBox.withLock { $0 }, 2,
            "Short cache (<6) must bypass .short HTTP cache and force one real refresh")
        XCTAssertEqual(vm.related.count, VideoDetailViewModel.relatedRecommendationsLimit)
        XCTAssertEqual(
            vm.related.map(\.bvid),
            ["BV1s1", "BV1s2", "BV1s3", "BV1fresh1", "BV1fresh2", "BV1fresh3"])
    }

    @MainActor
    func testRelatedForceRefreshStartsSecondTransportWhileOldRequestIsPending() async throws {
        RelatedEpochURLProtocol.reset()
        defer { RelatedEpochURLProtocol.reset() }
        let (api, _, _) = try makeMockAPI(protocolClass: RelatedEpochURLProtocol.self)
        let bvid = "BV1refreshfixture\(UUID().uuidString.prefix(8))"
        let center = VideoPreloadCenter.shared
        let ordinary = Task { try await center.relatedVideos(for: bvid, api: api) }
        defer { ordinary.cancel() }
        func waitForStarts(_ expected: Int) async -> Bool {
            for _ in 0..<100 {
                if RelatedEpochURLProtocol.starts >= expected { return true }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return false
        }
        let didStartOrdinary = await waitForStarts(1)
        guard didStartOrdinary else { XCTFail("ordinary request never reached URLProtocol"); return }
        let fresh = Task { try await center.refreshRelatedVideos(for: bvid, api: api, forceRefresh: true) }
        defer { fresh.cancel() }
        let didStartFresh = await waitForStarts(2)
        guard didStartFresh else {
            RelatedEpochURLProtocol.release(1, bvid: "BV1obsolete")
            XCTFail("force refresh joined the still-held ordinary transport")
            return
        }
        RelatedEpochURLProtocol.release(2, bvid: "BV1fresh")
        let freshResult = try await fresh.value
        XCTAssertEqual(freshResult.map(\.bvid), ["BV1fresh"])
        RelatedEpochURLProtocol.release(1, bvid: "BV1obsolete")
        let oldResult = try await ordinary.value
        XCTAssertEqual(oldResult.map(\.bvid), ["BV1obsolete"])
        let cache = await center.cachedRelatedVideos(for: bvid, api: api)
        XCTAssertEqual(cache?.map(\.bvid), ["BV1fresh"])
        XCTAssertEqual(RelatedEpochURLProtocol.starts, 2)
    }

    func testFavoriteFoldersReloadObserverSkipsEagerStartupAndPreservesDeferredMutations() {
        // Initial mount (even with aid == 0 or valid aid): records baseline and does NOT reload eagerly.
        let mountNoAID = VideoDetailFavoriteFoldersReloadPolicy.evaluate(
            previousRevisionKey: nil, currentRevisionKey: "0-0-0", currentAID: 0,
            isDeferredForPortraitFeed: false)
        XCTAssertEqual(mountNoAID, .init(shouldReload: false, nextObservedRevisionKey: "0-0-0"))

        let mountWithAID = VideoDetailFavoriteFoldersReloadPolicy.evaluate(
            previousRevisionKey: nil, currentRevisionKey: "0-0-0", currentAID: 12345,
            isDeferredForPortraitFeed: false)
        XCTAssertEqual(mountWithAID, .init(shouldReload: false, nextObservedRevisionKey: "0-0-0"))

        // Same revision key after mount: no reload.
        let sameRevision = VideoDetailFavoriteFoldersReloadPolicy.evaluate(
            previousRevisionKey: "0-0-0", currentRevisionKey: "0-0-0", currentAID: 12345,
            isDeferredForPortraitFeed: false)
        XCTAssertEqual(sameRevision, .init(shouldReload: false, nextObservedRevisionKey: "0-0-0"))

        // Post-mount mutation with valid aid & not deferred: reloads and advances key.
        let activeMutation = VideoDetailFavoriteFoldersReloadPolicy.evaluate(
            previousRevisionKey: "0-0-0", currentRevisionKey: "1-0-0", currentAID: 12345,
            isDeferredForPortraitFeed: false)
        XCTAssertEqual(activeMutation, .init(shouldReload: true, nextObservedRevisionKey: "1-0-0"))

        // Mutation while aid == 0 or deferred for portrait feed: does NOT overwrite baseline key,
        // so it still fires once aid resolves or portrait feed un-defers.
        let mutationWhileNoAID = VideoDetailFavoriteFoldersReloadPolicy.evaluate(
            previousRevisionKey: "0-0-0", currentRevisionKey: "1-0-0", currentAID: 0,
            isDeferredForPortraitFeed: false)
        XCTAssertEqual(mutationWhileNoAID, .init(shouldReload: false, nextObservedRevisionKey: "0-0-0"))

        let mutationWhileDeferred = VideoDetailFavoriteFoldersReloadPolicy.evaluate(
            previousRevisionKey: "0-0-0", currentRevisionKey: "1-0-0", currentAID: 12345,
            isDeferredForPortraitFeed: true)
        XCTAssertEqual(mutationWhileDeferred, .init(shouldReload: false, nextObservedRevisionKey: "0-0-0"))

        let resumedAfterDefer = VideoDetailFavoriteFoldersReloadPolicy.evaluate(
            previousRevisionKey: mutationWhileDeferred.nextObservedRevisionKey,
            currentRevisionKey: "1-0-0", currentAID: 12345,
            isDeferredForPortraitFeed: false)
        XCTAssertEqual(resumedAfterDefer, .init(shouldReload: true, nextObservedRevisionKey: "1-0-0"))
    }

    @MainActor
    func testParallelRefreshDetailMetadataPreservesConfirmedFollowWhenUploaderArrivesLateStale() async throws {
        await BiliAPIResponseMemoryCache.shared.clear()
        let (api, sessionStore, libraryStore) = try makeMockAPI()
        let interactionReturned = DispatchGroup()
        interactionReturned.enter()
        let interactionLeftBox = SpeedTestLockedBox(false)
        let requestedPathsBox = SpeedTestLockedBox([String]())

        SpeedTestURLProtocol.install { request in
            let path = request.url?.path ?? ""
            requestedPathsBox.withLock { $0.append(path) }

            switch path {
            case "/x/web-interface/view":
                return Self.jsonResponse(
                    for: request,
                    body: #"{"code":0,"data":{"bvid":"BV1race","aid":9001,"cid":8001,"title":"Race","owner":{"mid":555,"name":"UP555"},"stat":{"view":100,"like":6,"coin":4,"favorite":3}}}"#)
            case "/x/web-interface/archive/relation":
                defer {
                    let shouldLeave = interactionLeftBox.withLock { left -> Bool in
                        guard !left else { return false }
                        left = true
                        return true
                    }
                    if shouldLeave { interactionReturned.leave() }
                }
                return Self.jsonResponse(
                    for: request,
                    body: #"{"code":0,"data":{"attention":false,"favorite":false,"season_fav":false,"like":true,"dislike":false,"coin":1}}"#)
            case "/x/web-interface/card":
                // Force uploader summary to finish AFTER loadInteractionState (unblocks both /card and /relation immediately).
                _ = interactionReturned.wait(timeout: .now() + 2)
                return Self.jsonResponse(
                    for: request,
                    body: #"{"code":0,"data":{"card":{"mid":555,"name":"UP555","fans":77777},"follower":77777,"following":false}}"#)
            case "/x/relation":
                _ = interactionReturned.wait(timeout: .now() + 2)
                // Stale server relation still says attribute=0 (not following) right after follow mutation!
                return Self.jsonResponse(for: request, body: #"{"code":0,"data":{"mid":555,"attribute":0}}"#)
            default:
                return Self.jsonResponse(for: request, body: #"{"code":0,"data":{}}"#)
            }
        }
        defer { SpeedTestURLProtocol.reset() }

        let vm = VideoDetailViewModel(
            seedVideo: makeVideo(bvid: "BV1race", aid: 9001, cid: 8001, mid: 555),
            api: api, libraryStore: libraryStore, sessionStore: sessionStore,
            sponsorBlockService: SponsorBlockService())
        vm.interactionState.isFollowing = true
        vm.interactionMutationRevision = 1
        let confirmation = VideoDetailInteractionMutationConfirmation(
            kind: .follow, state: vm.interactionState)

        await vm.refreshDetailMetadata(preserving: confirmation)

        // Confirmed follow MUST survive late stale uploader response, while follower count still updates!
        XCTAssertTrue(vm.interactionState.isFollowing)
        XCTAssertEqual(vm.uploaderProfile?.visibleFollowerCount, 77777)
        XCTAssertEqual(vm.uploaderProfile?.following, true)
        XCTAssertTrue(vm.interactionState.isLiked)
        XCTAssertEqual(vm.interactionState.coinCount, 1)

        // Verify lightweight summary hit ONLY /card + /relation (never the 6-endpoint space storm).
        let paths = requestedPathsBox.withLock { $0 }
        XCTAssertFalse(paths.contains("/x/space/wbi/acc/info"))
        XCTAssertFalse(paths.contains("/x/v2/space"))
        XCTAssertFalse(paths.contains("/x/space/upstat"))
    }

    @MainActor
    func testLoadUploaderProfileNeverClobbersFollowOnNilRelationOrErrorOrStaleRevisionOrSessionSwitch() async throws {
        await BiliAPIResponseMemoryCache.shared.clear()
        let (api, sessionStore, libraryStore) = try makeMockAPI()

        // 1. Card succeeds with follower=12345, but /x/relation fails (unknown follow == nil) -> fan count updates, follow stays true.
        SpeedTestURLProtocol.install { request in
            switch request.url?.path ?? "" {
            case "/x/web-interface/card":
                return Self.jsonResponse(
                    for: request,
                    body: #"{"code":0,"data":{"card":{"mid":556,"name":"UP556","fans":12345},"follower":12345}}"#)
            case "/x/relation":
                return Self.jsonResponse(for: request, status: 500, body: #"{"code":-500,"message":"err"}"#)
            default:
                return Self.jsonResponse(for: request, body: #"{"code":0,"data":{}}"#)
            }
        }
        defer { SpeedTestURLProtocol.reset() }

        let vm = VideoDetailViewModel(
            seedVideo: makeVideo(bvid: "BV1nilfollow", aid: 9002, cid: 8002, mid: 556),
            api: api, libraryStore: libraryStore, sessionStore: sessionStore,
            sponsorBlockService: SponsorBlockService())
        vm.interactionState.isFollowing = true
        await vm.loadUploaderProfile(mid: 556, bvid: "BV1nilfollow", aid: 9002)
        XCTAssertEqual(vm.uploaderProfile?.visibleFollowerCount, 12345)
        XCTAssertTrue(vm.interactionState.isFollowing, "Unknown/nil follow while logged in must never reset to false")

        // 2. Full failure must also preserve follow status and existing follower count.
        SpeedTestURLProtocol.install { request in
            Self.jsonResponse(for: request, status: 500, body: #"{"code":-500,"message":"down"}"#)
        }
        await BiliAPIResponseMemoryCache.shared.clear()
        await vm.loadUploaderProfile(mid: 556, bvid: "BV1nilfollow", aid: 9002)
        XCTAssertTrue(vm.interactionState.isFollowing)
        XCTAssertEqual(vm.uploaderProfile?.visibleFollowerCount, 12345)

        // 3. Stale loadUploaderProfile started before a newer mutation (revision bump) cannot overwrite newer follow.
        await BiliAPIResponseMemoryCache.shared.clear()
        let entered = expectation(description: "old uploader request started")
        let release = DispatchSemaphore(value: 0)
        SpeedTestURLProtocol.install { request in
            if request.url?.path == "/x/relation" {
                entered.fulfill()
                _ = release.wait(timeout: .now() + 2)
                return Self.jsonResponse(for: request, body: #"{"code":0,"data":{"mid":556,"attribute":0}}"#)
            }
            return Self.jsonResponse(
                for: request,
                body: #"{"code":0,"data":{"card":{"mid":556,"name":"UP556","fans":22222},"follower":22222}}"#)
        }
        let staleLoad = Task { await vm.loadUploaderProfile(mid: 556, bvid: "BV1nilfollow", aid: 9002) }
        await fulfillment(of: [entered], timeout: 2)
        vm.interactionMutationRevision += 1
        vm.interactionState.isFollowing = true
        release.signal()
        await staleLoad.value
        XCTAssertTrue(vm.interactionState.isFollowing, "Older uploader snapshot must not overwrite newer follow mutation")
        XCTAssertEqual(vm.uploaderProfile?.visibleFollowerCount, 22222)

        // 4. Account switch mid-flight discards stale uploader response completely.
        await BiliAPIResponseMemoryCache.shared.clear()
        let enteredSwitch = expectation(description: "account-switch uploader request started")
        let releaseSwitch = DispatchSemaphore(value: 0)
        SpeedTestURLProtocol.install { request in
            if request.url?.path == "/x/relation" {
                enteredSwitch.fulfill()
                _ = releaseSwitch.wait(timeout: .now() + 2)
                return Self.jsonResponse(for: request, body: #"{"code":0,"data":{"mid":556,"attribute":2}}"#)
            }
            return Self.jsonResponse(
                for: request,
                body: #"{"code":0,"data":{"card":{"mid":556,"name":"UP556","fans":99999},"follower":99999}}"#)
        }
        vm.interactionState.isFollowing = false
        let switchLoad = Task { await vm.loadUploaderProfile(mid: 556, bvid: "BV1nilfollow", aid: 9002) }
        await fulfillment(of: [enteredSwitch], timeout: 2)
        try sessionStore.saveLoginCookies(
            ["SESSDATA": "s2", "DedeUserID": "2002", "bili_jct": "csrf2"], credentialKind: .web)
        releaseSwitch.signal()
        await switchLoad.value
        XCTAssertFalse(vm.interactionState.isFollowing, "Response from previous account must be discarded")
        XCTAssertEqual(vm.uploaderProfile?.visibleFollowerCount, 22222)
    }

    @MainActor func testRelatedFreshCacheThresholdReportsFreshWithinTTL() async throws {
        let (api, _, _) = try makeMockAPI()
        let bvid = "BV1freshcachetest\(UUID().uuidString.prefix(8))"
        let item = VideoItem(
            bvid: "BV1rel1", aid: nil, title: "Rel 1", pic: nil, desc: nil, duration: 60,
            pubdate: nil, owner: nil, stat: nil, cid: nil, pages: nil, dimension: nil, ugcSeason: nil)
        await VideoPreloadCenter.shared.storeRelatedVideos([item], for: bvid, api: api)
        let isFresh = await VideoPreloadCenter.shared.hasFreshCachedRelatedVideos(for: bvid, api: api, maxAge: 90)
        XCTAssertTrue(isFresh)
        let isStaleUnderZeroWindow = await VideoPreloadCenter.shared.hasFreshCachedRelatedVideos(
            for: bvid, api: api, maxAge: -1)
        XCTAssertFalse(isStaleUnderZeroWindow)
    }
}
