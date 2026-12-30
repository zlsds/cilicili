import Foundation
import XCTest
#if os(macOS)
@testable import CiliciliMac
#else
@testable import bili
#endif

/// The exact same physical production coordinator, Catalog history HTTP,
/// scoped local store and choice sequence execute on both test targets.
/// Only the native queue callback itself requires device/native integration.
@MainActor final class SharedReferenceHistoryCoordinatorTests: XCTestCase {
    private let movie = Movie(bvid: "BV17x411w7KC", title: "fixture", pic: nil, owner: nil, duration: 180, aid: 170001)
    private let cid = 111
    private var details: DesktopCatalog.Details {
        .init(cid: cid, desc: nil,
              pages: [.init(cid: cid, page: 1, part: "P1", duration: 180, dimension: nil),
                      .init(cid: 222, page: 2, part: "P2", duration: 180, dimension: nil)],
              dimension: nil, aid: movie.aid, bvid: movie.bvid)
    }

    private func catalog(_ defaults: UserDefaults, namespace: String) throws -> DesktopCatalog {
        #if os(macOS)
        let account = SessionStore(keychain: .inMemoryOnly(service: namespace))
        try account.saveLoginCookies(["DedeUserID": "310011", "SESSDATA": "fixture", "bili_jct": "fixture-csrf"], credentialKind: .web)
        #else
        let account = SessionStore(keychain: .inMemory(service: namespace))
        try account.saveLoginCookies(["DedeUserID": "310011", "SESSDATA": "fixture", "bili_jct": "fixture-csrf"])
        #endif
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ReferenceHistoryHTTPFixture.self]
        let authority = SharedReferenceCatalogAuthority(defaults: defaults, accountPolicy: {
            .init(multiAccountEnabled: true, guestModeEnabled: false, privacyGeneration: 0)
        })
        return DesktopCatalog(account: account, configuration: configuration,
                              recommendationDefaults: defaults, historyDefaults: defaults, referenceAuthority: authority)
    }

    private func plan(_ catalog: DesktopCatalog, rawTime: Double?, rawCID: Int = 111) throws -> MacDeclaredPlaybackPlan {
        let extra = rawTime.map { ",\"last_play_time\":\($0),\"last_play_cid\":\(rawCID)" } ?? ""
        let payload = """
          {"quality":80,"accept_quality":[80],"dash":{"video":[{"id":80,"baseUrl":"https://upos-sz-mirrorcos.bilivideo.com/f.mp4?deadline=1999999999","bandwidth":2200000,"codecs":"avc1.640028","codecid":7,"width":1920,"height":1080,"frameRate":"30"}],"audio":[{"id":30280,"baseUrl":"https://upos-sz-mirrorcos.bilivideo.com/a.m4s?deadline=1999999999","bandwidth":128000,"codecs":"mp4a.40.2"}]}\(extra)}
          """
        let data = try JSONDecoder.bili.decode(PlayURLData.self, from: Data(payload.utf8))
        let auth = catalog.snapshot(.playback)
        let variant = try XCTUnwrap(data.playVariants.first(where: \.isPlayable))
        return .init(scope: .current(), credentialVersion: auth.version, accountMID: auth.accountMID,
                     videoCandidates: [try XCTUnwrap(variant.videoURL)], audioCandidates: [try XCTUnwrap(variant.audioURL)],
                     knownFailedAudioCandidates: [], audioProbePrefixBytes: 1, requiresHardwareDecode: true,
                     variant: variant, manualManifest: .init(bvid: movie.bvid, cid: cid, data: data,
                        expiresAt: Date().addingTimeInterval(180), backup: false, cellular: false))
    }

    private func waitUntil(_ condition: @escaping @MainActor () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    }

    func testSharedLocalRawAndExplicitHistoryPrecedenceWithOwnedNativeAuthorization() async throws {
        let ns = "reference.history.priority.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: ns))
        defer { defaults.removePersistentDomain(forName: ns); ReferenceHistoryHTTPFixture.release() }
        defaults.set(false, forKey: CiliPrivacyStorage.incognito)
        ReferenceHistoryHTTPFixture.reset(held: true)
        let catalog = try catalog(defaults, namespace: ns)
        let local = MacLocalHistory(catalog: catalog, defaults: defaults)
        let scope = try XCTUnwrap(local.writeScope)
        let playbackID = UUID()
        XCTAssertTrue(local.record(movie: movie, cid: cid, playbackID: playbackID, scope: scope))
        XCTAssertTrue(local.saveProgress(bvid: movie.bvid, cid: cid, playbackID: playbackID,
                                         elapsed: 24, duration: 180, scope: scope))
        let owner = SharedReferenceHistoryCoordinator()
        owner.begin(movie: movie, entryIntent: .newOpen, selectedCID: nil, catalog: catalog)
        var target: Double?
        owner.prepare(movie: movie, cid: cid, details: details, plan: try plan(catalog, rawTime: 36),
                      catalog: catalog, mediaID: UUID(), localElapsed: {
                          local.entries.first { $0.id == self.movie.bvid && $0.cid == self.cid }?.elapsed
                      }, ownerCurrent: { true }, nativeSubmitted: { false }, applyInitial: { target = $0 })
        XCTAssertEqual(target, 24, "real local same-MID/same-CID row precedes raw server progress without cloud wait")
        guard case .authorized(let initiallyAuthorized) = owner.takeInitialAdmission(catalog: catalog) else {
            return XCTFail("local target did not produce actual read-owner native authorization")
        }
        XCTAssertTrue(initiallyAuthorized())
        owner.invalidate()
        XCTAssertFalse(initiallyAuthorized(), "retiring the same owner invalidates already consumed native capability")
        owner.begin(movie: movie, entryIntent: .newOpen, selectedCID: nil, catalog: catalog)
        target = nil
        owner.prepare(movie: movie, cid: cid, details: details, plan: try plan(catalog, rawTime: 36),
                      catalog: catalog, mediaID: UUID(), localElapsed: { nil }, ownerCurrent: { true },
                      nativeSubmitted: { false }, applyInitial: { target = $0 })
        XCTAssertEqual(target, 36)
        guard case .authorized(let rawAuthorization) = owner.takeInitialAdmission(catalog: catalog) else {
            return XCTFail("same-MID raw progress did not claim exact initial authority")
        }
        catalog.setHistoryIncognito(true)
        catalog.setHistoryIncognito(false)
        XCTAssertFalse(rawAuthorization(), "privacy ABA must retire exact native auth")
        let explicit = SharedReferenceHistoryCoordinator.explicitResumeTime(entryIntent: .historyContinuation,
            readsHistory: true, preferredCID: cid, actualCID: cid, accountResume: 48,
            savedCID: cid, savedElapsed: 25, recoverySeconds: nil)
        XCTAssertEqual(explicit, 48)
        XCTAssertNil(SharedReferenceHistoryCoordinator.explicitResumeTime(entryIntent: .historyContinuation,
            readsHistory: true, preferredCID: 222, actualCID: cid, accountResume: 48,
            savedCID: 222, savedElapsed: 25, recoverySeconds: nil))
    }

    func testSharedRealCloudCacheAndZeroGraceLateSeekAreSingleOwner() async throws {
        let ns = "reference.history.late.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: ns))
        defer { defaults.removePersistentDomain(forName: ns); ReferenceHistoryHTTPFixture.release() }
        defaults.set(false, forKey: CiliPrivacyStorage.incognito)
        ReferenceHistoryHTTPFixture.reset(held: true)
        let catalog = try catalog(defaults, namespace: ns)
        let owner = SharedReferenceHistoryCoordinator(), mediaID = UUID()
        owner.begin(movie: movie, entryIntent: .newOpen, selectedCID: nil, catalog: catalog)
        var initial: Double?
        owner.prepare(movie: movie, cid: cid, details: details, plan: try plan(catalog, rawTime: nil),
                      catalog: catalog, mediaID: mediaID, localElapsed: { nil }, ownerCurrent: { true },
                      nativeSubmitted: { true }, applyInitial: { initial = $0 })
        XCTAssertNil(initial)
        XCTAssertTrue(owner.hasPending, "held HTTP is pending, not awaited by media path")
        await waitUntil { ReferenceHistoryHTTPFixture.count == 1 }
        XCTAssertEqual(ReferenceHistoryHTTPFixture.count, 1)
        ReferenceHistoryHTTPFixture.release()
        await waitUntil { owner.hasLate || !owner.hasPending }
        XCTAssertTrue(owner.hasLate)
        let seek = try XCTUnwrap(owner.takeLate(catalog: catalog, mediaID: mediaID, currentCID: cid, ready: true,
            editingSeek: false, manualSwitchPending: false, playbackPaused: false, position: 2, duration: 180))
        XCTAssertEqual(seek.target, 60)
        XCTAssertTrue(seek.authorization())
        XCTAssertNil(seek.receipt.issuedTime(), "the decision itself is not native seek execution")
        XCTAssertNil(owner.takeLate(catalog: catalog, mediaID: mediaID, currentCID: cid, ready: true,
            editingSeek: false, manualSwitchPending: false, playbackPaused: false, position: 2, duration: 180))
        owner.invalidate()
        XCTAssertFalse(seek.authorization(), "queued seek capability must not survive owner retirement")
        // The Catalog broker owns the single actual completed HTTP response.
        // The next ordinary demand consumes cached same-CID proof immediately.
        owner.begin(movie: movie, entryIntent: .newOpen, selectedCID: nil, catalog: catalog)
        owner.prepare(movie: movie, cid: cid, details: details, plan: try plan(catalog, rawTime: nil),
                      catalog: catalog, mediaID: UUID(), localElapsed: { nil }, ownerCurrent: { true },
                      nativeSubmitted: { false }, applyInitial: { initial = $0 })
        XCTAssertEqual(initial, 60)
        XCTAssertFalse(owner.hasPending)
        XCTAssertEqual(ReferenceHistoryHTTPFixture.count, 1, "ready cache cannot create duplicate history HTTP")
        owner.invalidate()
    }

    func testSharedExplicitPartDoesNotAdmitAutomaticHistoryHTTP() async throws {
        let ns = "reference.history.explicit.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: ns))
        defer { defaults.removePersistentDomain(forName: ns); ReferenceHistoryHTTPFixture.release() }
        ReferenceHistoryHTTPFixture.reset(held: false)
        let catalog = try catalog(defaults, namespace: ns), owner = SharedReferenceHistoryCoordinator()
        owner.begin(movie: movie, entryIntent: .manualPage, selectedCID: cid, catalog: catalog)
        var applied: Double?
        owner.prepare(movie: movie, cid: cid, details: details, plan: try plan(catalog, rawTime: 36),
                      catalog: catalog, mediaID: UUID(), localElapsed: { 24 }, ownerCurrent: { true },
                      nativeSubmitted: { false }, applyInitial: { applied = $0 })
        XCTAssertNil(applied)
        XCTAssertFalse(owner.hasPending)
        XCTAssertEqual(ReferenceHistoryHTTPFixture.count, 0)
    }

    func testDelayedCommitInitialResumeTargetAdoptsPreLoadMediaHistoryAndPreservesLateSeek() async throws {
        let ns = "reference.history.delayed-commit.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: ns))
        defer { defaults.removePersistentDomain(forName: ns); ReferenceHistoryHTTPFixture.release() }
        defaults.set(false, forKey: CiliPrivacyStorage.incognito)
        ReferenceHistoryHTTPFixture.reset(held: true)
        let catalog1 = try self.catalog(defaults, namespace: ns)

        // 1) Delayed commit (`nativeSubmitted == false` while prepareInit + relayPreflight run):
        //    /x/v2/history arriving BEFORE loadMedia is adopted natively as `initial` (zero late seek!).
        var loadMediaSubmitted = false
        var adoptedInitialTarget: Double?
        let owner1 = SharedReferenceHistoryCoordinator(), mediaID1 = UUID()
        owner1.begin(movie: movie, entryIntent: .newOpen, selectedCID: nil, catalog: catalog1)
        owner1.prepare(movie: movie, cid: cid, details: details, plan: try plan(catalog1, rawTime: nil),
                       catalog: catalog1, mediaID: mediaID1, localElapsed: { nil }, ownerCurrent: { true },
                       nativeSubmitted: { loadMediaSubmitted }, applyInitial: { adoptedInitialTarget = $0 })
        XCTAssertNil(adoptedInitialTarget)
        XCTAssertTrue(owner1.hasPending)
        await waitUntil { ReferenceHistoryHTTPFixture.count == 1 }
        // Release /x/v2/history BEFORE loadMedia freezes `initialHistorySourceCommitted`.
        ReferenceHistoryHTTPFixture.release()
        await waitUntil { adoptedInitialTarget != nil || !owner1.hasPending }
        XCTAssertEqual(adoptedInitialTarget, 60, "History arriving during prepareInit/relayPreflight must adopt natively as initial start=")
        XCTAssertTrue(owner1.hasInitial)
        XCTAssertFalse(owner1.hasLate)
        loadMediaSubmitted = true
        guard case .authorized(let auth) = owner1.takeInitialAdmission(catalog: catalog1) else {
            return XCTFail("Delayed pre-loadMedia history must authorize initial native start=")
        }
        XCTAssertTrue(auth())
        owner1.invalidate()

        // 2) Post-loadMedia arrival (`nativeSubmitted == true` when /x/v2/history arrives) still routes
        //    to `late` and respects user-seek (`editingSeek == true`) safety.
        let ns2 = "reference.history.delayed-late.\(UUID())"
        let defaults2 = try XCTUnwrap(UserDefaults(suiteName: ns2))
        defer { defaults2.removePersistentDomain(forName: ns2); ReferenceHistoryHTTPFixture.release() }
        defaults2.set(false, forKey: CiliPrivacyStorage.incognito)
        ReferenceHistoryHTTPFixture.reset(held: true)
        let catalog2 = try self.catalog(defaults2, namespace: ns2)
        var loadMediaSubmitted2 = false
        var adoptedInitialTarget2: Double?
        let owner2 = SharedReferenceHistoryCoordinator(), mediaID2 = UUID()
        owner2.begin(movie: movie, entryIntent: .newOpen, selectedCID: nil, catalog: catalog2)
        owner2.prepare(movie: movie, cid: cid, details: details, plan: try plan(catalog2, rawTime: nil),
                       catalog: catalog2, mediaID: mediaID2, localElapsed: { nil }, ownerCurrent: { true },
                       nativeSubmitted: { loadMediaSubmitted2 }, applyInitial: { adoptedInitialTarget2 = $0 })
        await waitUntil { ReferenceHistoryHTTPFixture.count == 1 }
        // Freeze at loadMedia BEFORE /x/v2/history returns.
        loadMediaSubmitted2 = true
        ReferenceHistoryHTTPFixture.release()
        await waitUntil { owner2.hasLate || !owner2.hasPending }
        XCTAssertNil(adoptedInitialTarget2)
        XCTAssertTrue(owner2.hasLate)
        // User-seek guard: editingSeek == true must suppress late seek.
        XCTAssertNil(owner2.takeLate(catalog: catalog2, mediaID: mediaID2, currentCID: cid, ready: true,
            editingSeek: true, manualSwitchPending: false, playbackPaused: false, position: 1, duration: 180))
        // Once not editingSeek, late seek delivers exact target.
        let lateSeek = try XCTUnwrap(owner2.takeLate(catalog: catalog2, mediaID: mediaID2, currentCID: cid, ready: true,
            editingSeek: false, manualSwitchPending: false, playbackPaused: false, position: 1, duration: 180))
        XCTAssertEqual(lateSeek.target, 60)
        XCTAssertTrue(lateSeek.authorization())
        owner2.invalidate()
    }
}

private final class ReferenceHistoryHTTPFixture: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var started = 0
    nonisolated(unsafe) private static var semaphore: DispatchSemaphore?
    static var count: Int { lock.withLock { started } }
    static func reset(held: Bool) {
        lock.withLock { started = 0; semaphore = held ? DispatchSemaphore(value: 0) : nil }
    }
    static func release() { lock.withLock { semaphore?.signal(); semaphore = nil } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard request.url?.path == "/x/v2/history" else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL)); return
        }
        let held = Self.lock.withLock { Self.started += 1; return Self.semaphore }
        DispatchQueue.global().async { [self] in
            if let held { _ = held.wait(timeout: .now() + 3) }
            guard let url = request.url,
                  let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                      headerFields: ["Content-Type": "application/json"]) else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(#"{"code":0,"data":{"progress":60,"last_play_cid":111}}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}
