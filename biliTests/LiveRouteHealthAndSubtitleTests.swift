import Foundation
import os
import XCTest

@testable import bili

final class LiveRouteHealthAndSubtitleTests: XCTestCase {
    @MainActor func testReadTransportProofOnlyActualCoalescerOwner() async throws {
        defer { LiveAuditMockURLProtocol.reset() }
        let ownerStamp = OSAllocatedUnfairLock<UInt64?>(initialState:nil)
        let joinerStamp = OSAllocatedUnfairLock<UInt64?>(initialState:nil)
        let requests = OSAllocatedUnfairLock(initialState:0)
        let body = Data("fixture".utf8)
        LiveAuditMockURLProtocol.install { request in
            requests.withLock { $0 += 1 }
            let response = HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:"HTTP/1.1",
                headerFields:["Content-Type":"application/json"])!
            return (response,body,1.0)
        }
        let (api,cleanup) = makeAPIClient()
        defer { cleanup() }
        let request = URLRequest(url:URL(string:"https://api.bilibili.com/x/player/wbi/playurl?bvid=BV1xx411c7mD&cid=342&wts=1&w_rid=a")!,
            cachePolicy:.reloadIgnoringLocalCacheData)
        let old = Task {
            try await api.readData(for:request,priority:URLSessionTask.defaultPriority,
                onTransportOwnerSuccess:{ stamp in ownerStamp.withLock { $0=stamp } })
        }
        for _ in 0..<100 {
            if requests.withLock({ $0 })>0 { break }
            try await Task.sleep(for:.milliseconds(5))
        }
        XCTAssertEqual(requests.withLock { $0 },1)
        let joiner = Task {
            try await api.readData(for:request,priority:URLSessionTask.highPriority,
                onTransportOwnerSuccess:{ stamp in joinerStamp.withLock { $0=stamp } })
        }
        let oldData = try await old.value
        let joinerData = try await joiner.value
        XCTAssertEqual(oldData,body)
        XCTAssertEqual(joinerData,body)
        XCTAssertEqual(requests.withLock { $0 },1)
        XCTAssertNotNil(ownerStamp.withLock { $0 })
        XCTAssertNil(joinerStamp.withLock { $0 })
    }

    // MARK: - Audit #7: Network Epoch Isolation

    func testLiveRouteHealthInvalidatedOnNetworkGenerationChange() {
        let epochBox = OSAllocatedUnfairLock(
            initialState: LiveStreamNetworkEpoch(generation: 1, networkClass: "wifi", protocolFamily: "automatic"))
        let memory = LiveStreamStartupHealthMemory(
            healthLifetime: 600,
            networkEpochProvider: { epochBox.withLock { $0 } })

        let primary = makeLiveCandidate(host: "wifi-primary.example.com")
        let backup = makeLiveCandidate(host: "backup.example.com")

        memory.recordProbeSuccess(for: primary)
        memory.recordStartupFailure(for: backup)
        XCTAssertTrue(memory.isRecentlyHealthy(for: primary))
        XCTAssertTrue(memory.hasRecentFailure(for: backup))
        XCTAssertTrue(LiveRoomPreloadCenter.canBypassBlockingProbe(for: [primary, backup], healthMemory: memory))
        XCTAssertEqual(memory.orderedStartupCandidates([backup, primary]).map(\.url.host), [
            "wifi-primary.example.com", "backup.example.com",
        ])

        // Simulate Wi-Fi -> Cellular switch (generation increments).
        epochBox.withLock {
            $0 = LiveStreamNetworkEpoch(generation: 2, networkClass: "cellular", protocolFamily: "automatic")
        }
        XCTAssertFalse(memory.isRecentlyHealthy(for: primary))
        XCTAssertFalse(memory.hasRecentFailure(for: backup))
        XCTAssertNil(memory.snapshot(for: primary))
        XCTAssertNil(memory.snapshot(for: backup))
        XCTAssertFalse(LiveRoomPreloadCenter.canBypassBlockingProbe(for: [primary, backup], healthMemory: memory))
        XCTAssertEqual(memory.orderedStartupCandidates([backup, primary]).map(\.url.host), [
            "backup.example.com", "wifi-primary.example.com",
        ])

        // Returning to Wi-Fi increments generation again; old gen-1 health must stay invalid.
        epochBox.withLock {
            $0 = LiveStreamNetworkEpoch(generation: 3, networkClass: "wifi", protocolFamily: "automatic")
        }
        memory.recordProbeSuccess(for: backup)
        XCTAssertTrue(memory.isRecentlyHealthy(for: backup))
        XCTAssertFalse(memory.isRecentlyHealthy(for: primary))
    }

    func testLiveRouteHealthInvalidatedOnNetworkClassOrProtocolFamilyChange() {
        let epochBox = OSAllocatedUnfairLock(
            initialState: LiveStreamNetworkEpoch(generation: 10, networkClass: "wifi", protocolFamily: "ipv4"))
        let memory = LiveStreamStartupHealthMemory(
            healthLifetime: 600,
            networkEpochProvider: { epochBox.withLock { $0 } })
        let candidate = makeLiveCandidate(host: "edge.example.com")

        memory.recordProbeSuccess(for: candidate)
        XCTAssertTrue(memory.isRecentlyHealthy(for: candidate))

        // Protocol family switch (e.g., VPN / IPv4 <-> IPv6 preference change).
        epochBox.withLock {
            $0 = LiveStreamNetworkEpoch(generation: 10, networkClass: "wifi", protocolFamily: "ipv6")
        }
        XCTAssertFalse(memory.isRecentlyHealthy(for: candidate))

        // Re-record under IPv6, then change network class.
        memory.recordStartupFailure(for: candidate)
        XCTAssertTrue(memory.hasRecentFailure(for: candidate))

        epochBox.withLock {
            $0 = LiveStreamNetworkEpoch(generation: 10, networkClass: "constrained", protocolFamily: "ipv6")
        }
        XCTAssertFalse(memory.hasRecentFailure(for: candidate))
    }

    func testLiveRouteHealthExpiresAfterLifetime() {
        let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_000))
        let epoch = LiveStreamNetworkEpoch(generation: 1, networkClass: "wifi", protocolFamily: "automatic")
        let memory = LiveStreamStartupHealthMemory(
            healthLifetime: 600,
            networkEpochProvider: { epoch },
            nowProvider: { clock.withLock { $0 } })
        let candidate = makeLiveCandidate(host: "ttl.example.com")

        memory.recordProbeSuccess(for: candidate)
        clock.withLock { $0 = Date(timeIntervalSince1970: 1_599) }
        XCTAssertTrue(memory.isRecentlyHealthy(for: candidate))

        clock.withLock { $0 = Date(timeIntervalSince1970: 1_600) }
        XCTAssertFalse(memory.isRecentlyHealthy(for: candidate))
    }

    // MARK: - Audit #8: Cached Healthy Winner Verification & Fallback

    func testCachedWinnerVerificationFastPathSucceedsWithoutRacingAlternates() async {
        let epoch = LiveStreamNetworkEpoch(generation: 1, networkClass: "wifi", protocolFamily: "automatic")
        let memory = LiveStreamStartupHealthMemory(networkEpochProvider: { epoch })
        let cached = makeLiveCandidate(host: "cached.example.com")
        let backup = makeLiveCandidate(host: "backup.example.com")
        memory.recordProbeSuccess(for: cached)

        let verifyCalls = OSAllocatedUnfairLock(initialState: [String]())
        let raceCalls = OSAllocatedUnfairLock(initialState: 0)

        let resolution = await LiveStreamCandidateFastProber.resolveWithCachedWinnerVerification(
            [cached, backup],
            healthMemory: memory,
            verificationBudgetNanoseconds: 300_000_000,
            verifyCandidate: { candidate, budget in
                XCTAssertEqual(budget, 300_000_000)
                verifyCalls.withLock { $0.append(candidate.url.host ?? "") }
                return .healthy
            },
            raceCandidates: { pool in
                raceCalls.withLock { $0 += 1 }
                return LiveStreamFastProbeOutcome(
                    candidates: pool, winnerHost: nil, probedCount: 0, elapsedMilliseconds: 0, failedCandidates: [])
            })

        XCTAssertTrue(resolution.usedCachedWinnerFastPath)
        XCTAssertEqual(resolution.cachedWinnerVerificationStatus, .healthy)
        XCTAssertNil(resolution.demotedCachedWinner)
        XCTAssertEqual(resolution.probeOutcome.winnerHost, "cached.example.com")
        XCTAssertEqual(resolution.probeOutcome.probedCount, 1)
        XCTAssertEqual(verifyCalls.withLock { $0 }, ["cached.example.com"])
        XCTAssertEqual(raceCalls.withLock { $0 }, 0)
        XCTAssertTrue(memory.isRecentlyHealthy(for: cached))
    }

    func testCachedWinnerVerificationFailureDemotesAndFallsBackToHealthyAlternate() async {
        let epoch = LiveStreamNetworkEpoch(generation: 1, networkClass: "wifi", protocolFamily: "automatic")
        let memory = LiveStreamStartupHealthMemory(networkEpochProvider: { epoch })
        let cached = makeLiveCandidate(host: "degraded.example.com", quality: 10000, format: "fmp4")
        let slowAlt = makeLiveCandidate(host: "alt-slow.example.com", quality: 10000, format: "fmp4")
        let fastAlt = makeLiveCandidate(host: "alt-fast.example.com", quality: 10000, format: "fmp4")
        let otherProfile = makeLiveCandidate(host: "other-ts.example.com", quality: 400, format: "ts")
        memory.recordProbeSuccess(for: cached)

        let racedHosts = OSAllocatedUnfairLock(initialState: [String]())
        let resolution = await LiveStreamCandidateFastProber.resolveWithCachedWinnerVerification(
            [cached, slowAlt, fastAlt, otherProfile],
            healthMemory: memory,
            verifyCandidate: { _, _ in .failed },
            raceCandidates: { pool in
                racedHosts.withLock { $0 = pool.compactMap(\.url.host) }
                return LiveStreamFastProbeOutcome(
                    candidates: [fastAlt, slowAlt, otherProfile],
                    winnerHost: "alt-fast.example.com",
                    probedCount: 2,
                    elapsedMilliseconds: 35,
                    failedCandidates: [])
            })

        XCTAssertFalse(resolution.usedCachedWinnerFastPath)
        XCTAssertEqual(resolution.cachedWinnerVerificationStatus, .failed)
        XCTAssertEqual(resolution.demotedCachedWinner?.url.host, "degraded.example.com")
        XCTAssertEqual(racedHosts.withLock { $0 }, [
            "alt-slow.example.com", "alt-fast.example.com", "other-ts.example.com",
        ])
        XCTAssertEqual(resolution.probeOutcome.winnerHost, "alt-fast.example.com")
        XCTAssertEqual(resolution.probeOutcome.probedCount, 3)
        XCTAssertEqual(resolution.probeOutcome.candidates.map(\.url.host), [
            "alt-fast.example.com", "alt-slow.example.com", "degraded.example.com", "other-ts.example.com",
        ])
        XCTAssertTrue(memory.hasRecentFailure(for: cached))
        XCTAssertFalse(memory.isRecentlyHealthy(for: cached))
        XCTAssertTrue(memory.isRecentlyHealthy(for: fastAlt))
    }

    func testCachedWinnerVerificationTimeoutDemotesAndFallsBackToAlternate() async {
        let epoch = LiveStreamNetworkEpoch(generation: 1, networkClass: "wifi", protocolFamily: "automatic")
        let memory = LiveStreamStartupHealthMemory(networkEpochProvider: { epoch })
        let cached = makeLiveCandidate(host: "stalled.example.com")
        let healthy = makeLiveCandidate(host: "healthy-alt.example.com")
        memory.recordProbeSuccess(for: cached)

        let resolution = await LiveStreamCandidateFastProber.resolveWithCachedWinnerVerification(
            [cached, healthy],
            healthMemory: memory,
            verifyCandidate: { _, _ in .timedOut },
            raceCandidates: { pool in
                LiveStreamFastProbeOutcome(
                    candidates: pool,
                    winnerHost: "healthy-alt.example.com",
                    probedCount: 1,
                    elapsedMilliseconds: 22,
                    failedCandidates: [])
            })

        XCTAssertFalse(resolution.usedCachedWinnerFastPath)
        XCTAssertEqual(resolution.cachedWinnerVerificationStatus, .timedOut)
        XCTAssertEqual(resolution.demotedCachedWinner?.url.host, "stalled.example.com")
        XCTAssertEqual(resolution.probeOutcome.winnerHost, "healthy-alt.example.com")
        XCTAssertEqual(resolution.probeOutcome.candidates.map(\.url.host), [
            "healthy-alt.example.com", "stalled.example.com",
        ])
        XCTAssertTrue(memory.hasRecentFailure(for: cached))
        XCTAssertTrue(memory.isRecentlyHealthy(for: healthy))
    }

    func testCachedWinnerVerificationWithURLSessionFastPathAndStallFallback() async {
        defer { LiveAuditMockURLProtocol.reset() }
        let epoch = LiveStreamNetworkEpoch(generation: 5, networkClass: "wifi", protocolFamily: "automatic")
        let memory = LiveStreamStartupHealthMemory(networkEpochProvider: { epoch })
        let cached = makeLiveCandidate(host: "cached-cdn.example.com")
        let backup = makeLiveCandidate(host: "backup-cdn.example.com")
        let session = makeMockSession()

        // 1. Healthy cached winner responds quickly -> fast path wins without touching backup.
        memory.recordProbeSuccess(for: cached)
        LiveAuditMockURLProtocol.install { request in
            let url = request.url!
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data("#EXTM3U\n#EXT-X-VERSION:7\n".utf8), 0.005)
        }
        let fastResolution = await LiveStreamCandidateFastProber.selectCandidatesWithCachedWinnerVerification(
            [cached, backup],
            headers: [:],
            session: session,
            healthMemory: memory,
            verificationBudgetNanoseconds: 250_000_000,
            verificationRequestTimeout: 0.5)
        XCTAssertTrue(fastResolution.usedCachedWinnerFastPath)
        XCTAssertEqual(fastResolution.probeOutcome.winnerHost, "cached-cdn.example.com")
        XCTAssertEqual(LiveAuditMockURLProtocol.recordedHosts, ["cached-cdn.example.com"])

        // 2. Cached winner stalls past short verification budget -> demoted and falls back to single backup candidate.
        LiveAuditMockURLProtocol.reset()
        LiveAuditMockURLProtocol.install { request in
            let url = request.url!
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if url.host == "cached-cdn.example.com" {
                return (response, Data("#EXTM3U\n#EXT-X-VERSION:7\n".utf8), 0.6)
            }
            return (response, Data("#EXTM3U\n#EXT-X-VERSION:7\n".utf8), 0.005)
        }
        let fallbackResolution = await LiveStreamCandidateFastProber.selectCandidatesWithCachedWinnerVerification(
            [cached, backup],
            headers: [:],
            session: session,
            healthMemory: memory,
            verificationBudgetNanoseconds: 120_000_000,
            verificationRequestTimeout: 0.5,
            fallbackBudgetNanoseconds: 400_000_000,
            fallbackRequestTimeout: 0.5)
        XCTAssertFalse(fallbackResolution.usedCachedWinnerFastPath)
        XCTAssertEqual(fallbackResolution.cachedWinnerVerificationStatus, .timedOut)
        XCTAssertEqual(fallbackResolution.probeOutcome.winnerHost, "backup-cdn.example.com")
        XCTAssertEqual(fallbackResolution.probeOutcome.candidates.map(\.url.host), [
            "backup-cdn.example.com", "cached-cdn.example.com",
        ])
        XCTAssertTrue(memory.hasRecentFailure(for: cached))
        XCTAssertTrue(memory.isRecentlyHealthy(for: backup))
    }

    // MARK: - Audit #9: Subtitle Cache TTL, Bounded 503 Retry & Deduplication

    func testSubtitleCueCacheHitsWithinTTLAndExpiresAfterTTL() {
        let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 5_000))
        let cache = VideoSubtitleCueCache(ttl: 900, maxEntries: 2, nowProvider: { clock.withLock { $0 } })
        let cues = [VideoSubtitleCue(from: 0, to: 1.5, content: "hello")]

        cache.store(cues, for: "https://aisubtitle.hdslb.com/a.json")
        clock.withLock { $0 = Date(timeIntervalSince1970: 5_899) }
        XCTAssertEqual(cache.cues(for: "https://aisubtitle.hdslb.com/a.json"), cues)

        clock.withLock { $0 = Date(timeIntervalSince1970: 5_900) }
        XCTAssertNil(cache.cues(for: "https://aisubtitle.hdslb.com/a.json"))

        // Bounded eviction drops oldest entry when exceeding maxEntries.
        cache.store(cues, for: "https://aisubtitle.hdslb.com/1.json", now: Date(timeIntervalSince1970: 5_901))
        cache.store(cues, for: "https://aisubtitle.hdslb.com/2.json", now: Date(timeIntervalSince1970: 5_902))
        cache.store(cues, for: "https://aisubtitle.hdslb.com/3.json", now: Date(timeIntervalSince1970: 5_903))
        XCTAssertNil(cache.cues(for: "https://aisubtitle.hdslb.com/1.json", now: Date(timeIntervalSince1970: 5_904)))
        XCTAssertNotNil(cache.cues(for: "https://aisubtitle.hdslb.com/2.json", now: Date(timeIntervalSince1970: 5_904)))
        XCTAssertNotNil(cache.cues(for: "https://aisubtitle.hdslb.com/3.json", now: Date(timeIntervalSince1970: 5_904)))
    }

    func testFetchVideoSubtitleCuesHitsCacheWithinTTLAndRefetchesAfterExpiry() async throws {
        defer { LiveAuditMockURLProtocol.reset() }
        let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 10_000))
        let cache = VideoSubtitleCueCache(ttl: 900, maxEntries: 8, nowProvider: { clock.withLock { $0 } })
        let coalescer = BiliReadRequestCoalescer()
        let requestCount = OSAllocatedUnfairLock(initialState: 0)
        let observedPolicies = OSAllocatedUnfairLock(initialState: [URLRequest.CachePolicy]())

        LiveAuditMockURLProtocol.install { request in
            let count = requestCount.withLock {
                $0 += 1
                return $0
            }
            observedPolicies.withLock { $0.append(request.cachePolicy) }
            let text = count == 1 ? "first" : "updated"
            let body = #"{"body":[{"from":0,"to":2,"content":"\#(text)"}]}"#
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(body.utf8), 0)
        }

        let (api, cleanup) = await makeAPIClient()
        defer { cleanup() }
        let rawURL = "//aisubtitle.hdslb.com/bfs/subtitle/test-ttl.json"

        let first = try await fetchSubtitleCue(api:api,subtitleURL: rawURL, cache: cache, coalescer: coalescer)
        XCTAssertEqual(first.map(\.content), ["first"])
        XCTAssertEqual(requestCount.withLock { $0 }, 1)
        XCTAssertEqual(observedPolicies.withLock { $0 }, [.reloadIgnoringLocalCacheData])

        // Within TTL: served from cache with no network request.
        clock.withLock { $0 = Date(timeIntervalSince1970: 10_500) }
        let second = try await fetchSubtitleCue(api:api,subtitleURL: rawURL, cache: cache, coalescer: coalescer)
        XCTAssertEqual(second.map(\.content), ["first"])
        XCTAssertEqual(requestCount.withLock { $0 }, 1)

        // Past 15-minute TTL: re-fetches fresh subtitle content.
        clock.withLock { $0 = Date(timeIntervalSince1970: 10_900) }
        let third = try await fetchSubtitleCue(api:api,subtitleURL: rawURL, cache: cache, coalescer: coalescer)
        XCTAssertEqual(third.map(\.content), ["updated"])
        XCTAssertEqual(requestCount.withLock { $0 }, 2)
    }

    func testFetchVideoSubtitleCuesRetriesTransient503AndSucceeds() async throws {
        defer { LiveAuditMockURLProtocol.reset() }
        let cache = VideoSubtitleCueCache(ttl: 900, maxEntries: 8)
        let coalescer = BiliReadRequestCoalescer()
        let attempts = OSAllocatedUnfairLock(initialState: 0)

        LiveAuditMockURLProtocol.install { request in
            let attempt = attempts.withLock {
                $0 += 1
                return $0
            }
            if attempt == 1 {
                let response = HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!
                return (response, Data("service unavailable".utf8), 0)
            }
            let body = #"{"body":[{"from":1,"to":3,"content":"recovered"}]}"#
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(body.utf8), 0)
        }

        let (api, cleanup) = await makeAPIClient()
        defer { cleanup() }
        let policy = BiliNetworkRetryPolicy(
            label: "subtitle-test", attempts: 2, baseDelayNanoseconds: 10_000_000,
            maxDelayNanoseconds: 20_000_000, jitterNanoseconds: 0, retriesEmptyData: true)

        let cues = try await fetchSubtitleCue(api:api,
            subtitleURL: "https://aisubtitle.hdslb.com/bfs/subtitle/retry-503.json",
            cache: cache, coalescer: coalescer, retryPolicy: policy)
        XCTAssertEqual(cues.map(\.content), ["recovered"])
        XCTAssertEqual(attempts.withLock { $0 }, 2)
    }

    func testFetchVideoSubtitleCuesDeduplicatesConcurrentRequestsAndClearsInFlightOnFailure() async throws {
        defer { LiveAuditMockURLProtocol.reset() }
        let cache = VideoSubtitleCueCache(ttl: 900, maxEntries: 8)
        let coalescer = BiliReadRequestCoalescer()
        let requests = OSAllocatedUnfairLock(initialState: 0)
        let shouldFail = OSAllocatedUnfairLock(initialState: false)

        LiveAuditMockURLProtocol.install { request in
            requests.withLock { $0 += 1 }
            if shouldFail.withLock({ $0 }) {
                let response = HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!
                return (response, Data("still down".utf8), 0.01)
            }
            let body = #"{"body":[{"from":0,"to":1,"content":"coalesced"}]}"#
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(body.utf8), 0.04)
        }

        let (api, cleanup) = await makeAPIClient()
        defer { cleanup() }
        let noRetry = BiliNetworkRetryPolicy(
            label: "subtitle-no-retry", attempts: 1, baseDelayNanoseconds: 0,
            maxDelayNanoseconds: 0, jitterNanoseconds: 0)

        // Concurrent identical requests coalesce into a single network fetch.
        let url = "https://aisubtitle.hdslb.com/bfs/subtitle/dedup.json"
        async let first = fetchSubtitleCue(api:api,
            subtitleURL: url, cache: cache, coalescer: coalescer, retryPolicy: noRetry)
        async let second = fetchSubtitleCue(api:api,
            subtitleURL: url, cache: cache, coalescer: coalescer, retryPolicy: noRetry)
        let (r1, r2) = try await (first, second)
        XCTAssertEqual(r1.map(\.content), ["coalesced"])
        XCTAssertEqual(r2.map(\.content), ["coalesced"])
        XCTAssertEqual(requests.withLock { $0 }, 1)

        // Failed request clears in-flight state cleanly so a subsequent retry succeeds.
        let failURL = "https://aisubtitle.hdslb.com/bfs/subtitle/fail-then-recover.json"
        shouldFail.withLock { $0 = true }
        do {
            _ = try await fetchSubtitleCue(api:api,
                subtitleURL: failURL, cache: cache, coalescer: coalescer, retryPolicy: noRetry)
            XCTFail("Expected 503 error")
        } catch {
            // Expected failure
        }
        XCTAssertNil(cache.cues(for:subtitleFixtureScope(api).cacheKey(url:URL(string:failURL)!)))

        shouldFail.withLock { $0 = false }
        let recovered = try await fetchSubtitleCue(api:api,
            subtitleURL: failURL, cache: cache, coalescer: coalescer, retryPolicy: noRetry)
        XCTAssertEqual(recovered.map(\.content), ["coalesced"])
        XCTAssertEqual(requests.withLock { $0 }, 3)
    }

    private static let subtitleFixtureTransport=VideoSubtitleCueTransport(protocolClasses:[LiveAuditMockURLProtocol.self])
    private func subtitleFixtureScope(_ api:BiliAPIClient)->VideoSubtitleCacheScope {
        let auth=api.requestSnapshot(purpose:BiliRequestAccountUse.commentWeb.purpose)
        return VideoSubtitleCacheScope(accountMID:auth.currentUserMID,credentialVersion:auth.playbackCredentialVersion,
            guestMode:auth.guestModeEnabled,network:.current(),cid:1)
    }
    private func fetchSubtitleCue(api:BiliAPIClient,subtitleURL:String,cache:VideoSubtitleCueCache,
        coalescer:BiliReadRequestCoalescer,retryPolicy:BiliNetworkRetryPolicy=BiliAPIClient.subtitleFetchRetryPolicy) async throws->[VideoSubtitleCue]{
        let scope=subtitleFixtureScope(api)
        return try await api.fetchVideoSubtitleCues(subtitleURL:subtitleURL,
            declaredTrack:.init(lan:"zh",subtitleURL:subtitleURL),cid:scope.cid,expectedScope:scope,
            cache:cache,coalescer:coalescer,retryPolicy:retryPolicy,transport:Self.subtitleFixtureTransport)
    }

    // MARK: - Helpers

    private func makeLiveCandidate(
        host: String, quality: Int = 10000, format: String = "fmp4"
    ) -> LiveStreamURLCandidate {
        LiveStreamURLCandidate(
            url: URL(string: "https://\(host)/live-bvc/123/live.m3u8")!,
            protocolName: "http_hls",
            formatName: format,
            codecName: "avc",
            currentQN: quality,
            qualityTitle: "原画",
            source: "v2")
    }

    private func makeMockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LiveAuditMockURLProtocol.self]
        return URLSession(configuration: config)
    }

    @MainActor private func makeAPIClient() -> (BiliAPIClient, () -> Void) {
        let defaultsName = "LiveRouteHealthAndSubtitleTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsName)!
        let libraryStore = LibraryStore(userDefaults: defaults)
        let sessionStore = SessionStore(keychain: KeychainStore.inMemory(service: defaultsName))
        let api = BiliAPIClient(
            session: makeMockSession(),
            sessionStore: sessionStore,
            libraryStore: libraryStore,
            homeRecommendDiagnosticsStore: .shared)
        return (api, { defaults.removePersistentDomain(forName: defaultsName) })
    }
}

private final class LiveAuditMockURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data, TimeInterval)
    private static let handlerLock = OSAllocatedUnfairLock<Handler?>(initialState: nil)
    private static let hostsLock = OSAllocatedUnfairLock<[String]>(initialState: [])
    private var pendingWork: DispatchWorkItem?
    private let stateLock = NSLock()
    private var stopped = false

    static func install(_ handler: @escaping Handler) {
        hostsLock.withLock { $0.removeAll() }
        handlerLock.withLock { $0 = handler }
    }

    static func reset() {
        handlerLock.withLock { $0 = nil }
        hostsLock.withLock { $0.removeAll() }
    }

    static var recordedHosts: [String] {
        hostsLock.withLock { $0 }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        if let host = request.url?.host {
            Self.hostsLock.withLock { $0.append(host) }
        }
        guard let handler = Self.handlerLock.withLock({ $0 }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let (response, data, delay) = try handler(request)
            let deliver = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let isStopped = self.stateLock.withLock { self.stopped }
                guard !isStopped else { return }
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: data)
                self.client?.urlProtocolDidFinishLoading(self)
            }
            stateLock.withLock { pendingWork = deliver }
            if delay > 0 {
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay, execute: deliver)
            } else {
                deliver.perform()
            }
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {
        let work = stateLock.withLock { () -> DispatchWorkItem? in
            stopped = true
            let item = pendingWork
            pendingWork = nil
            return item
        }
        work?.cancel()
    }
}
