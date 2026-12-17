import Foundation
import XCTest

@testable import bili

private final class MoreMenuStartupLockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value
    init(_ initial: Value) { storage = initial }
    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&storage)
    }
}

private final class MoreMenuStartupURLProtocol: URLProtocol, @unchecked Sendable {
    private static let handlerBox = MoreMenuStartupLockedBox<(@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?>(nil)
    static func install(_ handler: @escaping @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)) { handlerBox.withLock { $0 = handler } }
    static func reset() { handlerBox.withLock { $0 = nil } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let handler = Self.handlerBox.withLock({ $0 }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

@MainActor private final class MoreMenuAutoLoadDriver {
    let api: BiliAPIClient
    let sessionStore: SessionStore
    let aid = 9001
    var identity = "9001-1-1-1", revision = 0, isBusy = false, isLoading = false
    var context: LibraryManagementContext?, isAdded: Bool?, loadedIdentity: String?, loadedRevision: Int?

    init(api: BiliAPIClient, sessionStore: SessionStore) {
        self.api = api
        self.sessionStore = sessionStore
    }

    func runAutoLoad(waitForInitialLoad: (@MainActor () async -> Bool)?) async {
        let taskIdentity = identity, taskRevision = revision
        if loadedIdentity != taskIdentity { context = nil; isAdded = nil; loadedIdentity = nil; loadedRevision = nil }
        await VideoDetailMoreMenuAutoLoadGate.run(
            taskIdentity: taskIdentity, taskRevision: taskRevision, isLoggedIn: sessionStore.isLoggedIn, aid: aid,
            loadedIdentity: { [self] in loadedIdentity }, loadedRevision: { [self] in loadedRevision },
            hasLoadedValue: { [self] in isAdded != nil && context != nil },
            currentIdentity: { [self] in identity }, currentRevision: { [self] in revision },
            waitForInitialLoad: waitForInitialLoad,
            waitWhileBusyOrLoading: { [self] in
                while isBusy || isLoading { do { try await Task.sleep(for: .milliseconds(20)) } catch { return false } }
                return true
            },
            performLoad: { [self] in await load() })
    }

    func load() async {
        let readIdentity = identity, readRevision = revision
        if loadedIdentity != readIdentity { context = nil; isAdded = nil; loadedIdentity = nil; loadedRevision = nil }
        guard sessionStore.isLoggedIn, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        if let ctx = try? await api.libraryManagementContext(purpose: .historyRead),
            let entries = try? await api.fetchAccountWatchLater(),
            !Task.isCancelled, readIdentity == identity, await api.isCurrentLibraryContext(ctx)
        {
            context = ctx
            isAdded = entries.contains { $0.aid == aid }
            loadedIdentity = readIdentity
            loadedRevision = readRevision
        }
    }
}

final class VideoDetailMoreMenuStartupTests: XCTestCase {
    @MainActor
    private func makeFixture(autoplayEnabled: Bool = true) throws -> (
        driver: MoreMenuAutoLoadDriver, vm: VideoDetailViewModel, toviewCount: MoreMenuStartupLockedBox<Int>
    ) {
        let suiteName = "cc.bili.tests.more-menu-startup.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        let keychain = KeychainStore.inMemory(service: suiteName)
        try keychain.save("SESSDATA=s1; DedeUserID=1001; bili_jct=csrf1", for: "LOGIN_COOKIE_HEADER")
        try keychain.save("s1", for: "SESSDATA")
        try keychain.save(LoginCredentialKind.web.rawValue, for: "LOGIN_CREDENTIAL_KIND")
        let sessionStore = SessionStore(keychain: keychain)
        try sessionStore.saveLoginCookies(["SESSDATA": "s1", "DedeUserID": "1001", "bili_jct": "csrf1"], credentialKind: .web)
        let libraryStore = LibraryStore(userDefaults: defaults)
        libraryStore.setVideoDetailAutoplayEnabled(autoplayEnabled)

        let toviewCount = MoreMenuStartupLockedBox(0)
        MoreMenuStartupURLProtocol.install { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            guard request.url?.path == "/x/v2/history/toview" else { return (response, Data(#"{"code":0,"data":{}}"#.utf8)) }
            toviewCount.withLock { $0 += 1 }
            return (response, Data(#"{"code":0,"data":{"count":1,"list":[{"aid":9001,"bvid":"BV1menu","title":"watch later"}]}}"#.utf8))
        }
        addTeardownBlock { MoreMenuStartupURLProtocol.reset() }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MoreMenuStartupURLProtocol.self]
        config.urlCache = nil; config.httpCookieStorage = nil; config.httpShouldSetCookies = false
        let api = BiliAPIClient(session: URLSession(configuration: config), sessionStore: sessionStore, libraryStore: libraryStore, homeRecommendDiagnosticsStore: .shared)
        let video = VideoItem(bvid: "BV1menu", aid: 9001, title: "Menu Video", pic: nil, desc: nil, duration: 120, pubdate: nil, owner: VideoOwner(mid: 555, name: "UP", face: nil), stat: VideoStat(view: 10, danmaku: 1, reply: 1, like: 1, coin: 1, favorite: 1), cid: 8001, pages: nil, dimension: nil, ugcSeason: nil)
        let vm = VideoDetailViewModel(seedVideo: video, api: api, libraryStore: libraryStore, sessionStore: sessionStore, sponsorBlockService: SponsorBlockService())
        return (MoreMenuAutoLoadDriver(api: api, sessionStore: sessionStore), vm, toviewCount)
    }

    @MainActor private func waitForWaiter(_ vm: VideoDetailViewModel) async {
        for _ in 0..<200 where vm.playbackStartupWaiters.isEmpty { await Task.yield() }
    }

    @MainActor func testColdOpenAutoplayDefersUntilFirstFrameThenFetchesOnce() async throws {
        let f = try makeFixture(autoplayEnabled: true)
        let task = Task { @MainActor in await f.driver.runAutoLoad { await f.vm.waitForWatchLaterLoadRelease() } }
        await waitForWaiter(f.vm)
        XCTAssertEqual(f.toviewCount.withLock { $0 }, 0)
        f.vm.finishPlaybackStartupWaiters(with: .firstFrame)
        await task.value
        XCTAssertEqual(f.toviewCount.withLock { $0 }, 1)
        XCTAssertEqual(f.driver.isAdded, true)
    }

    @MainActor func testEarlyManualTapRunsImmediatelyAndSkipsDuplicateAfterFirstFrame() async throws {
        let f = try makeFixture(autoplayEnabled: true)
        let task = Task { @MainActor in await f.driver.runAutoLoad { await f.vm.waitForWatchLaterLoadRelease() } }
        await waitForWaiter(f.vm)
        XCTAssertEqual(f.toviewCount.withLock { $0 }, 0)
        await f.driver.load()
        XCTAssertEqual(f.toviewCount.withLock { $0 }, 1)
        f.vm.finishPlaybackStartupWaiters(with: .firstFrame)
        await task.value
        XCTAssertEqual(f.toviewCount.withLock { $0 }, 1)
    }

    @MainActor func testRevisionRefreshOnSameIdentityIsNotSwallowed() async throws {
        let f = try makeFixture(autoplayEnabled: true)
        await f.driver.load()
        XCTAssertEqual(f.toviewCount.withLock { $0 }, 1)
        f.driver.revision = 1
        await f.driver.runAutoLoad { await f.vm.waitForWatchLaterLoadRelease() }
        XCTAssertEqual(f.toviewCount.withLock { $0 }, 2)
        XCTAssertEqual(f.driver.loadedRevision, 1)
    }

    @MainActor func testAutoplayOffLoadsImmediatelyWithoutDeferral() async throws {
        let f = try makeFixture(autoplayEnabled: false)
        await f.driver.runAutoLoad { await f.vm.waitForWatchLaterLoadRelease() }
        XCTAssertEqual(f.toviewCount.withLock { $0 }, 1)
        XCTAssertEqual(f.driver.isAdded, true)
    }

    @MainActor func testPlayURLFailureUnblocksGateAndFetchesAuthoritativeState() async throws {
        let f = try makeFixture(autoplayEnabled: true)
        let task = Task { @MainActor in await f.driver.runAutoLoad { await f.vm.waitForWatchLaterLoadRelease() } }
        await waitForWaiter(f.vm)
        XCTAssertEqual(f.toviewCount.withLock { $0 }, 0)
        f.vm.finishPlaybackStartupWaiters(with: .failed)
        await task.value
        XCTAssertEqual(f.toviewCount.withLock { $0 }, 1)
    }

    @MainActor func testNavigationInvalidationAndTaskCancelBeforeFirstFrameIssueZeroRequests() async throws {
        let nav = try makeFixture(autoplayEnabled: true)
        let navTask = Task { @MainActor in await nav.driver.runAutoLoad { await nav.vm.waitForWatchLaterLoadRelease() } }
        await waitForWaiter(nav.vm)
        nav.vm.isPlaybackInvalidatedForNavigation = true
        nav.vm.finishPlaybackStartupWaiters(with: nil)
        await navTask.value
        XCTAssertEqual(nav.toviewCount.withLock { $0 }, 0)

        let cancel = try makeFixture(autoplayEnabled: true)
        let cancelTask = Task { @MainActor in await cancel.driver.runAutoLoad { await cancel.vm.waitForWatchLaterLoadRelease() } }
        await waitForWaiter(cancel.vm)
        cancelTask.cancel()
        await cancelTask.value
        XCTAssertEqual(cancel.toviewCount.withLock { $0 }, 0)
    }

    @MainActor func testStandaloneMenuWithoutStartupGateLoadsImmediately() async throws {
        let f = try makeFixture(autoplayEnabled: true)
        await f.driver.runAutoLoad(waitForInitialLoad: nil)
        XCTAssertEqual(f.toviewCount.withLock { $0 }, 1)
        XCTAssertEqual(f.driver.isAdded, true)
    }
}
