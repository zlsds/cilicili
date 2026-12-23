import Foundation
import XCTest

@testable import bili

final class PlanBHardeningAndRiskControlTests: XCTestCase {
    func testMPVWeakNetworkSocketTimeoutPreservesDynamicDemuxerPolicy() {
        XCTAssertEqual(MPVPlayerRenderingEngine.networkTimeoutOption, "15")
        let vodOptions = Dictionary(
            uniqueKeysWithValues: MPVPlayerRenderingEngine.weakNetworkStreamLavfOptionPairs())
        XCTAssertEqual(vodOptions["reconnect"], "1")
        XCTAssertEqual(vodOptions["reconnect_streamed"], "1")
        XCTAssertEqual(vodOptions["reconnect_on_network_error"], "1")
        XCTAssertEqual(vodOptions["reconnect_on_http_error"], "408,5xx")
        XCTAssertEqual(vodOptions["reconnect_delay_max"], "5")
        XCTAssertEqual(vodOptions["rw_timeout"], "6000000")
        XCTAssertEqual(vodOptions["tcp_nodelay"], "1")
        XCTAssertEqual(vodOptions["http_persistent"], "1")
        XCTAssertFalse(vodOptions["reconnect_on_http_error"]?.contains("403") == true)
        XCTAssertFalse(vodOptions["reconnect_on_http_error"]?.contains("429") == true)

        let normal = MPVDemuxerBufferPolicy.configuration(prefersConservativePlayback: false)
        let conservative = MPVDemuxerBufferPolicy.configuration(prefersConservativePlayback: true)
        XCTAssertEqual(normal.cacheSecs, 20)
        XCTAssertEqual(normal.hysteresisSecs, 13)
        XCTAssertEqual(conservative.cacheSecs, 12)
        XCTAssertEqual(conservative.hysteresisSecs, 8)
        XCTAssertEqual(MPVDemuxerBufferPolicy.hysteresisSecs(cacheSecs: 60), 40)
    }

    func testNetworkRetryPolicySkipsHTTP429And412WhileKeeping503() {
        XCTAssertFalse(BiliNetworkRetryPolicy.api.shouldRetry(statusCode: 429))
        XCTAssertFalse(BiliNetworkRetryPolicy.api.shouldRetry(statusCode: 412))
        XCTAssertTrue(BiliNetworkRetryPolicy.api.shouldRetry(statusCode: 503))
    }

    func testPlayURLMediaExpirationParsesShortEAndAkamaiHDNTSVariants() throws {
        let storedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let cases: [(String, TimeInterval)] = [
            ("https://upos-sz-mirrorhw.bilivideo.com/upgcxcode/a.m4s?e=1700000400", 1_700_000_400),
            ("https://upos-bstar1-mirrorakam.akamaized.net/a.m4s?hdnts=st=1699990000~exp=1700000450~hmac=abc", 1_700_000_450),
            ("https://upos-bstar1-mirrorakam.akamaized.net/a.m4s?hdnts=st%3D1699990000~exp%3D1700000460~hmac%3Dabc", 1_700_000_460),
            ("https://upos-sz-mirrorcos.bilivideo.com/a.m4s?e=1700000420000", 1_700_000_420),
        ]
        for (urlString, expectedExpiry) in cases {
            let payloadJSON = """
                {
                  "quality": 80,
                  "timelength": 10000,
                  "durl": [{"url": "\(urlString)", "length": 10000, "size": 1024}]
                }
                """
            let data = try JSONDecoder.bili.decode(PlayURLData.self, from: Data(payloadJSON.utf8))
            XCTAssertTrue(PlayURLMediaExpiration.usesMediaURLExpiration(for: data), "Failed to detect expiry in \(urlString)")
            let expiresAt = PlayURLMediaExpiration.expirationDate(for: data, storedAt: storedAt, fallbackTTL: 600)
            XCTAssertEqual(
                expiresAt.timeIntervalSince1970,
                expectedExpiry - PlayURLMediaExpiration.safetyMargin,
                accuracy: 0.5,
                "Unexpected expiry for \(urlString)")
        }
    }

    func testOfflineIfRangeStrongETagValidationRejectsWeakAndCRLF() {
        XCTAssertEqual(OfflineVideoDownloadManager.normalizedStrongIfRangeETag("  \"abc123\"  "), "\"abc123\"")
        XCTAssertNil(OfflineVideoDownloadManager.normalizedStrongIfRangeETag("W/\"weak-etag\""))
        XCTAssertNil(OfflineVideoDownloadManager.normalizedStrongIfRangeETag("w/\"weak-lower\""))
        XCTAssertNil(OfflineVideoDownloadManager.normalizedStrongIfRangeETag("   "))
        XCTAssertNil(OfflineVideoDownloadManager.normalizedStrongIfRangeETag("\"bad\r\nheader\""))
        XCTAssertNil(OfflineVideoDownloadManager.normalizedStrongIfRangeETag(nil))
    }

    func testRiskControlHonorsShortRetryAfterClampsMaxIsolatesScopesAndExemptsNav() async {
        let control = BiliAPIRiskControl()
        let feedURL = URL(string: "https://api.bilibili.com/x/web-interface/wbi/index/top/feed/rcmd/?ps=12")!
        let navURL = URL(string: "https://api.bilibili.com/x/web-interface/nav")!
        let loginURL = URL(string: "https://passport.bilibili.com/x/passport-login/web/qrcode/poll")!
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        // Exempt bootstrap/login endpoints must never enter cooldown.
        let nav429 = HTTPURLResponse(url: navURL, statusCode: 429, httpVersion: "HTTP/1.1", headerFields: ["Retry-After": "60"])!
        await control.recordHTTPResponse(nav429, for: navURL, accountScope: "mid:1001", now: now)
        let navDecision = await control.checkCooldown(for: navURL, accountScope: "mid:1001", now: now)
        XCTAssertFalse(navDecision.isCoolingDown)

        let login412 = HTTPURLResponse(url: loginURL, statusCode: 412, httpVersion: "HTTP/1.1", headerFields: nil)!
        await control.recordHTTPResponse(login412, for: loginURL, accountScope: "anon", now: now)
        let loginDecision = await control.checkCooldown(for: loginURL, accountScope: "anon", now: now)
        XCTAssertFalse(loginDecision.isCoolingDown)

        // Short positive Retry-After (2s) is honored verbatim rather than inflated.
        let short429 = HTTPURLResponse(url: feedURL, statusCode: 429, httpVersion: "HTTP/1.1", headerFields: ["Retry-After": "2"])!
        await control.recordHTTPResponse(short429, for: feedURL, accountScope: "mid:1001", now: now)
        let shortDecision = await control.checkCooldown(for: feedURL, accountScope: "mid:1001", now: now)
        XCTAssertTrue(shortDecision.isCoolingDown)
        XCTAssertEqual(shortDecision.retryAfterSeconds, 2, accuracy: 0.01)

        // Account scope isolation: mid:2002 and anon are unaffected by mid:1001's cooldown.
        let otherAccount = await control.checkCooldown(for: feedURL, accountScope: "mid:2002", now: now)
        let anonDecision = await control.checkCooldown(for: feedURL, accountScope: "anon", now: now)
        XCTAssertFalse(otherAccount.isCoolingDown)
        XCTAssertFalse(anonDecision.isCoolingDown)

        // Huge Retry-After clamps to 300s; missing/0 falls back to default (15s).
        let zero429 = HTTPURLResponse(url: feedURL, statusCode: 429, httpVersion: "HTTP/1.1", headerFields: ["Retry-After": "0"])!
        await control.recordHTTPResponse(zero429, for: feedURL, accountScope: "mid:2002", now: now)
        let zeroDecision = await control.checkCooldown(for: feedURL, accountScope: "mid:2002", now: now)
        XCTAssertEqual(zeroDecision.retryAfterSeconds, 15, accuracy: 0.01)

        let huge412 = HTTPURLResponse(url: feedURL, statusCode: 412, httpVersion: "HTTP/1.1", headerFields: ["Retry-After": "86400"])!
        await control.recordHTTPResponse(huge412, for: feedURL, accountScope: "mid:1001", now: now)
        let hugeDecision = await control.checkCooldown(for: feedURL, accountScope: "mid:1001", now: now)
        XCTAssertEqual(hugeDecision.retryAfterSeconds, 300, accuracy: 0.01)

        // Epoch advance clears cooldown and rejects stale in-flight response.
        let oldEpoch = await control.currentEpoch
        await control.advanceSessionEpoch()
        await control.recordHTTPResponse(huge412, for: feedURL, accountScope: "mid:1001", expectedEpoch: oldEpoch, now: now)
        let afterSwitch = await control.checkCooldown(for: feedURL, accountScope: "mid:1001", now: now)
        XCTAssertFalse(afterSwitch.isCoolingDown)
    }

    @MainActor func testBiliAPIClientReadDataPathEnforcesAndResetsRiskControlCooldown() async throws {
        final class RiskControlURLProtocol: URLProtocol {
            nonisolated(unsafe) static var callCount = 0
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                Self.callCount += 1
                let url = request.url ?? URL(string: "https://api.bilibili.com/x/test/risk")!
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 412,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Retry-After": "12"])!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(#"{"code":-412,"message":"风控"}"#.utf8))
                client?.urlProtocolDidFinishLoading(self)
            }
            override func stopLoading() {}
        }

        RiskControlURLProtocol.callCount = 0
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RiskControlURLProtocol.self]
        let session = URLSession(configuration: config)
        let suite = "PlanBHardeningAndRiskControlTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let libraryStore = LibraryStore(userDefaults: defaults)
        let sessionStore = SessionStore(
            keychain: KeychainStore.inMemory(service: "cc.bili.tests.\(UUID().uuidString)"))
        let api = BiliAPIClient(
            session: session,
            sessionStore: sessionStore,
            libraryStore: libraryStore,
            homeRecommendDiagnosticsStore: .shared)

        var request = URLRequest(url: URL(string: "https://api.bilibili.com/x/web-interface/test/risk-read?a=1")!)
        request.httpMethod = "GET"

        // First readData hits network and records 412 cooldown.
        _ = try await api.readData(for: request, priority: URLSessionTask.defaultPriority)
        XCTAssertEqual(RiskControlURLProtocol.callCount, 1)

        // Second readData on same endpoint must short-circuit locally without touching the network.
        do {
            _ = try await api.readData(for: request, priority: URLSessionTask.defaultPriority)
            XCTFail("Expected risk-control cooldown error on second readData call")
        } catch let error as BiliAPIError {
            guard case .api(let code, _) = error else {
                return XCTFail("Unexpected BiliAPIError: \(error)")
            }
            XCTAssertEqual(code, -412)
        }
        XCTAssertEqual(RiskControlURLProtocol.callCount, 1)

        // Advancing risk-control epoch (account switch / guest toggle) clears cooldown immediately.
        await api.resetRiskControlState()
        _ = try await api.readData(for: request, priority: URLSessionTask.defaultPriority)
        XCTAssertEqual(RiskControlURLProtocol.callCount, 2)
    }
}
