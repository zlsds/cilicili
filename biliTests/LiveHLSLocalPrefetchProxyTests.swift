import Foundation
import XCTest
import os

@testable import bili

final class LiveHLSLocalPrefetchProxyTests: XCTestCase {
    private let wifiEnv = PlaybackEnvironment(
        networkClass: .wifi, isLowPowerModeEnabled: false, isThermallyConstrained: false, thermalPressure: .nominal)
    private let cellularEnv = PlaybackEnvironment(
        networkClass: .cellular, isLowPowerModeEnabled: false, isThermallyConstrained: false, thermalPressure: .nominal)
    private let constrainedEnv = PlaybackEnvironment(
        networkClass: .constrained, isLowPowerModeEnabled: false, isThermallyConstrained: false,
        thermalPressure: .nominal)
    private let lowPowerEnv = PlaybackEnvironment(
        networkClass: .wifi, isLowPowerModeEnabled: true, isThermallyConstrained: false, thermalPressure: .nominal)

    func testLiveHLSLocalPrefetchPolicyOnlyActivatesForRemoteFMP4LiveStreams() {
        let remoteURL = URL(string: "https://d1--cn-gotcha01.bilivideo.com/live-bvc/1234/live.m3u8?expires=999")!
        let loopbackURL = URL(string: "http://127.0.0.1:8080/live.m3u8")!

        XCTAssertTrue(
            LiveHLSLocalPrefetchPolicy.shouldUsePrefetchProxy(
                url: remoteURL, isLiveStream: true, isLiveHLS: true, formatName: "fmp4", environment: wifiEnv))
        XCTAssertTrue(
            LiveHLSLocalPrefetchPolicy.shouldUsePrefetchProxy(
                url: remoteURL, isLiveStream: true, isLiveHLS: true, formatName: "FMP4", environment: cellularEnv))

        // Rejects legacy ts, non-live VOD, loopback fixtures, low power, and constrained networks.
        XCTAssertFalse(
            LiveHLSLocalPrefetchPolicy.shouldUsePrefetchProxy(
                url: remoteURL, isLiveStream: true, isLiveHLS: true, formatName: "ts", environment: wifiEnv))
        XCTAssertFalse(
            LiveHLSLocalPrefetchPolicy.shouldUsePrefetchProxy(
                url: remoteURL, isLiveStream: false, isLiveHLS: true, formatName: "fmp4", environment: wifiEnv))
        XCTAssertFalse(
            LiveHLSLocalPrefetchPolicy.shouldUsePrefetchProxy(
                url: loopbackURL, isLiveStream: true, isLiveHLS: true, formatName: "fmp4", environment: wifiEnv))
        XCTAssertFalse(
            LiveHLSLocalPrefetchPolicy.shouldUsePrefetchProxy(
                url: remoteURL, isLiveStream: true, isLiveHLS: true, formatName: "fmp4", environment: lowPowerEnv))
        XCTAssertFalse(
            LiveHLSLocalPrefetchPolicy.shouldUsePrefetchProxy(
                url: remoteURL, isLiveStream: true, isLiveHLS: true, formatName: "fmp4", environment: constrainedEnv))
    }

    func testLiveHLSManifestRewriterRewritesInitAndPrefetchesOnlyLatestLiveEdgeSegments() {
        let playlist = """
            #EXTM3U
            #EXT-X-VERSION:7
            #EXT-X-TARGETDURATION:2
            #EXT-X-MEDIA-SEQUENCE:401
            #EXT-X-MAP:URI="h401.m4s?token=init"
            #EXTINF:1.000,
            401.m4s?sign=a
            #EXTINF:1.000,
            402.m4s?sign=b
            #EXTINF:1.000,
            403.m4s?sign=c
            #EXTINF:1.000,
            404.m4s?sign=d
            """
        let baseURL = URL(string: "https://cn-gd-edge.bilivideo.com/live-bvc/room/index.m3u8?expires=1")!
        var resourceIndex = 0
        var mappedResources: [String: URL] = [:]

        let result = LiveHLSManifestRewriter.rewrite(
            playlistText: playlist,
            resolvedPlaylistURL: baseURL,
            maxPrefetchMediaSegments: 2,
            registerPlaylist: { "/playlist/\($0.lastPathComponent)" },
            registerResource: { url, isInit in
                resourceIndex += 1
                let path = isInit ? "/init/\(resourceIndex).m4s" : "/seg/\(resourceIndex).m4s"
                mappedResources[path] = url
                return path
            })

        XCTAssertFalse(result.isMasterPlaylist)
        XCTAssertTrue(result.isFMP4MediaPlaylist)
        XCTAssertEqual(result.initMapURL?.absoluteString, "https://cn-gd-edge.bilivideo.com/live-bvc/room/h401.m4s?token=init")
        XCTAssertEqual(result.mediaSegmentURLs.count, 4)
        XCTAssertTrue(result.rewrittenPlaylist.contains("#EXT-X-MAP:URI=\"/init/1.m4s\""))
        XCTAssertTrue(result.rewrittenPlaylist.contains("#EXT-X-MEDIA-SEQUENCE:401"))
        XCTAssertTrue(result.rewrittenPlaylist.contains("/seg/5.m4s"))

        // Only init + latest 2 live-edge segments (403, 404) are prefetched — never old segments 401/402.
        XCTAssertEqual(result.prefetchTargets.count, 3)
        XCTAssertEqual(result.prefetchTargets[0].isInit, true)
        XCTAssertEqual(result.prefetchTargets[1].url.lastPathComponent, "403.m4s")
        XCTAssertEqual(result.prefetchTargets[2].url.lastPathComponent, "404.m4s")

        // Master playlist variant URIs are rewritten to local playlist routes.
        let master = """
            #EXTM3U
            #EXT-X-STREAM-INF:BANDWIDTH=4500000
            sub/live_4k.m3u8?k=1
            """
        let masterResult = LiveHLSManifestRewriter.rewrite(
            playlistText: master,
            resolvedPlaylistURL: baseURL,
            registerPlaylist: { _ in "/playlist/1.m3u8" },
            registerResource: { _, _ in "/seg/unused.m4s" })
        XCTAssertTrue(masterResult.isMasterPlaylist)
        XCTAssertFalse(masterResult.isFMP4MediaPlaylist)
        XCTAssertTrue(masterResult.rewrittenPlaylist.contains("/playlist/1.m3u8"))
        XCTAssertTrue(masterResult.prefetchTargets.isEmpty)
    }

    func testLiveHLSNodeHealthTrackerRanksFastestCoolsDownAndBansAfterTwoConsecutiveFailures() {
        let nodeA = URL(string: "https://cdn-a.bilivideo.com/live.m3u8")!
        let nodeB = URL(string: "https://cdn-b.bilivideo.com/live.m3u8")!
        let nodeC = URL(string: "https://cdn-c.bilivideo.com/live.m3u8")!
        let tracker = LiveHLSNodeHealthTracker(candidates: [nodeA, nodeB, nodeC])

        tracker.recordSuccess(url: nodeA, elapsedMilliseconds: 240)
        tracker.recordSuccess(url: nodeB, elapsedMilliseconds: 65)
        XCTAssertEqual(tracker.orderedCandidates(now: 100), [nodeB, nodeA, nodeC])

        // Single failure puts nodeB in 30s cooldown, demoting it behind healthy nodes.
        tracker.recordFailure(url: nodeB, now: 100)
        XCTAssertFalse(tracker.health(for: nodeB).isBanned)
        XCTAssertEqual(tracker.orderedCandidates(now: 105).first, nodeA)

        // Second consecutive failure bans nodeB for the session even after 30s passes.
        tracker.recordFailure(url: nodeB, now: 135)
        XCTAssertTrue(tracker.health(for: nodeB).isBanned)
        XCTAssertEqual(tracker.orderedCandidates(now: 500).last, nodeB)

        // If every host ends up banned, tracker reopens gracefully instead of returning empty.
        tracker.recordFailure(url: nodeA, now: 500)
        tracker.recordFailure(url: nodeA, now: 501)
        tracker.recordFailure(url: nodeC, now: 500)
        tracker.recordFailure(url: nodeC, now: 501)
        XCTAssertEqual(tracker.orderedCandidates(now: 505).count, 3)
    }

    func testLiveHLSLocalPrefetchProxyFailsOverRewritesPrefetchesAndCoalescesEndToEnd() async throws {
        let primaryPlaylist = URL(string: "https://cdn-bad.bilivideo.com/live/room.m3u8")!
        let backupPlaylist = URL(string: "https://cdn-good.bilivideo.com/live/room.m3u8")!
        let initURL = URL(string: "https://cdn-good.bilivideo.com/live/init.mp4")!
        let seg1URL = URL(string: "https://cdn-good.bilivideo.com/live/seg1.m4s")!
        let seg2URL = URL(string: "https://cdn-good.bilivideo.com/live/seg2.m4s")!
        let seg3URL = URL(string: "https://cdn-good.bilivideo.com/live/seg3.m4s")!

        let initData = Data(repeating: 0x11, count: 4096)
        let seg1Data = Data(repeating: 0x22, count: 8192)
        let seg2Data = Data(repeating: 0x33, count: 16_384)
        let seg3Data = Data(repeating: 0x44, count: 24_576)
        let m3u8 = """
            #EXTM3U
            #EXT-X-VERSION:7
            #EXT-X-TARGETDURATION:2
            #EXT-X-MEDIA-SEQUENCE:1
            #EXT-X-MAP:URI="init.mp4"
            #EXTINF:1.0,
            seg1.m4s
            #EXTINF:1.0,
            seg2.m4s
            #EXTINF:1.0,
            seg3.m4s
            """

        let fetcher = MockLiveHLSFetcher(
            responses: [
                backupPlaylist: LiveHLSUpstreamResponse(
                    data: Data(m3u8.utf8), finalURL: backupPlaylist, statusCode: 200,
                    contentType: "application/vnd.apple.mpegurl"),
                initURL: LiveHLSUpstreamResponse(
                    data: initData, finalURL: initURL, statusCode: 200, contentType: "video/mp4"),
                seg1URL: LiveHLSUpstreamResponse(
                    data: seg1Data, finalURL: seg1URL, statusCode: 200, contentType: "video/mp4"),
                seg2URL: LiveHLSUpstreamResponse(
                    data: seg2Data, finalURL: seg2URL, statusCode: 200, contentType: "video/mp4"),
                seg3URL: LiveHLSUpstreamResponse(
                    data: seg3Data, finalURL: seg3URL, statusCode: 200, contentType: "video/mp4"),
            ],
            failingURLs: [primaryPlaylist])

        let proxy = try LiveHLSLocalPrefetchProxy(
            primaryURL: primaryPlaylist,
            fallbackURLs: [backupPlaylist],
            headers: ["Referer": "https://live.bilibili.com/1"],
            metricsID: "live-test-room",
            fetcher: fetcher)
        let localPlaylistURL = try await proxy.start()
        defer { proxy.stop() }

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        // 1. Playlist GET fails over from cdn-bad -> cdn-good and kicks off prefetch for init + seg2 + seg3.
        let (playlistData, playlistResp) = try await session.data(from: localPlaylistURL)
        let httpPlaylist = try XCTUnwrap(playlistResp as? HTTPURLResponse)
        XCTAssertEqual(httpPlaylist.statusCode, 200)
        XCTAssertEqual(httpPlaylist.value(forHTTPHeaderField: "Cache-Control"), "no-store")
        let rewrittenText = try XCTUnwrap(String(data: playlistData, encoding: .utf8))
        let lines = rewrittenText.split(separator: "\n").map(String.init)
        let initLine = try XCTUnwrap(lines.first { $0.hasPrefix("#EXT-X-MAP:URI=\"") })
        let initPath = initLine.replacingOccurrences(of: "#EXT-X-MAP:URI=\"", with: "")
            .replacingOccurrences(of: "\"", with: "")
        let segmentPaths = lines.filter { $0.hasPrefix("/seg/") }
        XCTAssertEqual(segmentPaths.count, 3)

        // Allow background prefetches to finish.
        try await Task.sleep(for: .milliseconds(120))

        // 2. Request init & latest segments (seg2, seg3) -> served directly from prefetch cache with ZERO duplicate upstream GETs!
        let baseURL = localPlaylistURL.deletingLastPathComponent()
        let (gotInit, _) = try await session.data(from: baseURL.appendingPathComponent(String(initPath.dropFirst())))
        let (gotSeg2, _) = try await session.data(
            from: baseURL.appendingPathComponent(String(segmentPaths[1].dropFirst())))
        let (gotSeg3, _) = try await session.data(
            from: baseURL.appendingPathComponent(String(segmentPaths[2].dropFirst())))
        XCTAssertEqual(gotInit, initData)
        XCTAssertEqual(gotSeg2, seg2Data)
        XCTAssertEqual(gotSeg3, seg3Data)

        // 3. Verify HTTP Range support on cached init.mp4 (returns 206 with exact subrange).
        var rangeReq = URLRequest(url: baseURL.appendingPathComponent(String(initPath.dropFirst())))
        rangeReq.setValue("bytes=100-199", forHTTPHeaderField: "Range")
        let (rangeData, rangeResp) = try await session.data(for: rangeReq)
        let httpRange = try XCTUnwrap(rangeResp as? HTTPURLResponse)
        XCTAssertEqual(httpRange.statusCode, 206)
        XCTAssertEqual(rangeData, Data(initData[100..<200]))

        let metrics = await proxy.metricsSnapshot()
        XCTAssertEqual(metrics.playlistCount, 1)
        XCTAssertEqual(metrics.failovers, 1)
        XCTAssertGreaterThanOrEqual(metrics.cacheHits + metrics.coalescedHits, 3)
        XCTAssertEqual(fetcher.fetchCount(for: initURL), 1, "init.mp4 should be fetched upstream exactly once")
        XCTAssertEqual(fetcher.fetchCount(for: seg2URL), 1, "seg2.m4s should be fetched upstream exactly once")
        XCTAssertEqual(fetcher.fetchCount(for: seg3URL), 1, "seg3.m4s should be fetched upstream exactly once")
    }

    func testLiveHLSLocalPrefetchProxyReusesWarmStartupPlaylistAndPrewarmedSegmentsWithoutDuplicatePlaylistFetch() async throws {
        let playlistURL = URL(string: "https://warm-cdn.example.com/live/master.m3u8?token=abc")!
        let initURL = URL(string: "https://warm-cdn.example.com/live/init.mp4")!
        let seg1URL = URL(string: "https://warm-cdn.example.com/live/seg1.m4s")!
        let seg2URL = URL(string: "https://warm-cdn.example.com/live/seg2.m4s")!
        let seg3URL = URL(string: "https://warm-cdn.example.com/live/seg3.m4s")!
        let seg4URL = URL(string: "https://warm-cdn.example.com/live/seg4.m4s")!
        let playlistText = """
            #EXTM3U
            #EXT-X-VERSION:7
            #EXT-X-TARGETDURATION:2
            #EXT-X-MAP:URI="init.mp4"
            #EXTINF:2.0,
            seg1.m4s
            #EXTINF:2.0,
            seg2.m4s
            #EXTINF:2.0,
            seg3.m4s
            #EXTINF:2.0,
            seg4.m4s
            """
        let initData = Data("warm-init".utf8)
        let seg2Data = Data("warm-seg2".utf8)
        let seg3Data = Data("warm-seg3".utf8)
        let seg4Data = Data("warm-seg4".utf8)

        let fetcher = MockLiveHLSFetcher(responses: [
            playlistURL: LiveHLSUpstreamResponse(
                data: Data(playlistText.utf8), finalURL: playlistURL, statusCode: 200,
                contentType: "application/vnd.apple.mpegurl"),
            initURL: LiveHLSUpstreamResponse(data: initData, finalURL: initURL, statusCode: 200, contentType: "video/mp4"),
            seg1URL: LiveHLSUpstreamResponse(data: Data("warm-seg1".utf8), finalURL: seg1URL, statusCode: 200, contentType: "video/mp4"),
            seg2URL: LiveHLSUpstreamResponse(data: seg2Data, finalURL: seg2URL, statusCode: 200, contentType: "video/mp4"),
            seg3URL: LiveHLSUpstreamResponse(data: seg3Data, finalURL: seg3URL, statusCode: 200, contentType: "video/mp4"),
            seg4URL: LiveHLSUpstreamResponse(data: seg4Data, finalURL: seg4URL, statusCode: 200, contentType: "video/mp4"),
        ])

        let prefetchStore = LiveHLSSegmentPrefetchStore()
        for (url, isInit, data) in [(initURL, true, initData), (seg2URL, false, seg2Data), (seg3URL, false, seg3Data), (seg4URL, false, seg4Data)] {
            await prefetchStore.schedulePrefetch(url: url, isInit: isInit) { (data, "video/mp4") }
        }
        try await Task.sleep(for: .milliseconds(30))

        let warmStartup = LiveHLSWarmStartupPayload(
            playlist: LiveHLSWarmPlaylist(
                requestedURL: playlistURL, finalURL: playlistURL, playlistText: playlistText,
                fetchedAt: CACurrentMediaTime()),
            prefetchStore: prefetchStore)

        let proxy = try LiveHLSLocalPrefetchProxy(
            primaryURL: playlistURL, fallbackURLs: [], headers: ["Referer": "https://live.bilibili.com/1"],
            metricsID: "live-warm-test", warmStartup: warmStartup, fetcher: fetcher)
        let localPlaylistURL = try await proxy.start()
        defer { proxy.stop() }

        let session = URLSession(configuration: .ephemeral)
        let (firstPlaylistData, _) = try await session.data(from: localPlaylistURL)
        let firstPlaylist = try XCTUnwrap(String(data: firstPlaylistData, encoding: .utf8))
        XCTAssertEqual(fetcher.fetchCount(for: playlistURL), 0, "First playlist GET should reuse probed M3U8")

        let lines = firstPlaylist.components(separatedBy: .newlines)
        let initPath = try XCTUnwrap(lines.first { $0.hasPrefix("#EXT-X-MAP:URI=") })
            .replacingOccurrences(of: "#EXT-X-MAP:URI=\"", with: "").replacingOccurrences(of: "\"", with: "")
        let segmentPaths = lines.filter { $0.hasPrefix("/seg/") }
        XCTAssertEqual(segmentPaths.count, 4)

        let baseURL = localPlaylistURL.deletingLastPathComponent()
        let (gotInit, _) = try await session.data(from: baseURL.appendingPathComponent(String(initPath.dropFirst())))
        let (gotSeg2, _) = try await session.data(from: baseURL.appendingPathComponent(String(segmentPaths[1].dropFirst())))
        XCTAssertEqual(gotInit, initData)
        XCTAssertEqual(gotSeg2, seg2Data)

        let metrics = await proxy.metricsSnapshot()
        XCTAssertEqual(metrics.onDemandMisses, 0)
        XCTAssertGreaterThanOrEqual(metrics.cacheHits + metrics.coalescedHits, 2)

        _ = try await session.data(from: localPlaylistURL)
        XCTAssertEqual(fetcher.fetchCount(for: playlistURL), 1, "Second playlist GET should fetch live refresh from upstream")
    }
    func testInvalidatedPrefetchCompletionCannotPublishOrDebitReplacementBudget() async throws {
        let store = LiveHLSSegmentPrefetchStore(maxPrefetchConcurrency: 1)
        let url = URL(string: "https://fixture.invalid/live/same.m4s")!
        let other = URL(string: "https://fixture.invalid/live/other.m4s")!
        let oldGate = LiveSegmentCompletionGate()
        let newGate = LiveSegmentCompletionGate()
        defer { oldGate.release(); newGate.release() }

        let oldObserver = await store.schedulePrefetch(url: url, isInit: false) {
            await oldGate.wait()
            return (Data("old".utf8), "video/mp4")
        }
        let old = try XCTUnwrap(oldObserver)
        try await oldGate.waitUntilEntered()
        let oldJoin = Task {
            try await store.fetchOrJoin(url: url, isInit: false) { throw URLError(.badURL) }
        }
        try await waitForLiveSegmentJoins(store, count: 1)
        await store.invalidateAll()
        let newObserver = await store.schedulePrefetch(url: url, isInit: false) {
            await newGate.wait()
            return (Data("new".utf8), "video/mp4")
        }
        let current = try XCTUnwrap(newObserver)
        try await newGate.waitUntilEntered()

        // Explicitly complete the canceled, non-cooperative fetch and await
        // its actual completion observer, not a timing-dependent sleep.
        oldGate.release()
        await old.value
        await assertLiveSegmentScopeCancellation(oldJoin)
        let stale = await store.metrics(playlistCount: 0, failovers: 0)
        XCTAssertEqual(stale.prefetchCompleted, 0)
        XCTAssertEqual(stale.cachedEntryCount, 0)
        XCTAssertEqual(stale.cachedBytes, 0)
        let overBudget = await store.schedulePrefetch(url: other, isInit: false) {
            (Data("unexpected".utf8), "video/mp4")
        }
        XCTAssertNil(overBudget, "Old completion must not release the replacement's concurrency slot")
        // Clean up if a broken implementation admits the unexpected task.
        await overBudget?.value

        newGate.release()
        await current.value
        let ready = await store.metrics(playlistCount: 0, failovers: 0)
        XCTAssertEqual(ready.prefetchCompleted, 1)
        XCTAssertEqual(ready.cachedEntryCount, 1)
        let hit = try await store.fetchOrJoin(url: url, isInit: false) { throw URLError(.badURL) }
        XCTAssertEqual(hit.data, Data("new".utf8))
    }

    func testInvalidatedOnDemandAndJoinedWaitersCannotRestoreOldBytes() async throws {
        let store = LiveHLSSegmentPrefetchStore()
        let url = URL(string: "https://fixture.invalid/live/same.m4s")!
        let oldGate = LiveSegmentCompletionGate()
        let newGate = LiveSegmentCompletionGate()
        defer { oldGate.release(); newGate.release() }
        let old = Task {
            try await store.fetchOrJoin(url: url, isInit: false) {
                await oldGate.wait()
                return (Data("old".utf8), "video/mp4")
            }
        }
        try await oldGate.waitUntilEntered()
        let oldJoin = Task {
            try await store.fetchOrJoin(url: url, isInit: false) { throw URLError(.badURL) }
        }
        try await waitForLiveSegmentJoins(store, count: 1)

        await store.invalidateAll()
        let current = Task {
            try await store.fetchOrJoin(url: url, isInit: false) {
                await newGate.wait()
                return (Data("new".utf8), "video/mp4")
            }
        }
        try await newGate.waitUntilEntered()
        oldGate.release()
        await assertLiveSegmentScopeCancellation(old)
        await assertLiveSegmentScopeCancellation(oldJoin)
        let stale = await store.metrics(playlistCount: 0, failovers: 0)
        XCTAssertEqual(stale.cachedEntryCount, 0)
        XCTAssertEqual(stale.cachedBytes, 0)

        let currentJoin = Task {
            try await store.fetchOrJoin(url: url, isInit: false) { throw URLError(.badURL) }
        }
        try await waitForLiveSegmentJoins(store, count: 2)
        newGate.release()
        let currentValue = try await current.value
        let joinedValue = try await currentJoin.value
        XCTAssertEqual(currentValue.data, Data("new".utf8))
        XCTAssertEqual(joinedValue.data, currentValue.data)
        let hit = try await store.fetchOrJoin(url: url, isInit: false) { throw URLError(.badURL) }
        XCTAssertEqual(hit.data, currentValue.data)
        let metrics = await store.metrics(playlistCount: 0, failovers: 0)
        XCTAssertEqual(metrics.onDemandMisses, 2)
        XCTAssertEqual(metrics.coalescedHits, 2)
        XCTAssertEqual(metrics.cachedEntryCount, 1)
    }

    func testClosedProxyLifetimeRejectsLateAndNewSegmentAdmissions() async throws {
        let store = LiveHLSSegmentPrefetchStore()
        let lifetime = LiveHLSProxyLifetime()
        let url = URL(string: "https://fixture.invalid/live/held.m4s")!
        let gate = LiveSegmentCompletionGate()
        defer { gate.release() }
        let old = Task {
            try await store.fetchOrJoin(url: url, isInit: false, lifetime: lifetime) {
                await gate.wait()
                return (Data("late".utf8), "video/mp4")
            }
        }
        try await gate.waitUntilEntered()
        XCTAssertTrue(lifetime.close())
        // No asynchronous invalidateAll has run yet: the lifetime itself fences
        // late result delivery and rejects fresh admissions/retries.
        gate.release()
        await assertLiveSegmentScopeCancellation(old)
        let queued = await store.schedulePrefetch(url: url, isInit: false, lifetime: lifetime) {
            (Data("unexpected".utf8), "video/mp4")
        }
        XCTAssertNil(queued)
        let retry = Task {
            try await store.fetchOrJoin(url: url, isInit: false, lifetime: lifetime) {
                (Data("unexpected".utf8), "video/mp4")
            }
        }
        await assertLiveSegmentScopeCancellation(retry)
        let metrics = await store.metrics(playlistCount: 0, failovers: 0)
        XCTAssertEqual(metrics.onDemandMisses, 1)
        XCTAssertEqual(metrics.cachedEntryCount, 0)
    }

    func testProxyStopRejectsActualLateUpstreamPlaylistResponse() async throws {
        let url = URL(string: "https://fixture.invalid/live/index.m3u8")!
        let gate = LiveSegmentCompletionGate()
        defer { gate.release() }
        let fetcher = GatedLivePlaylistFetcher(gate: gate)
        let proxy = try LiveHLSLocalPrefetchProxy(primaryURL: url, headers: [:],
            metricsID: "live-lifetime-test", fetcher: fetcher)
        defer { proxy.stop() }
        let old = Task { try await proxy.fetchPlaylistCandidate(url) }
        try await gate.waitUntilEntered()
        proxy.stop()
        gate.release()
        do {
            _ = try await old.value
            XCTFail("Closed proxy exposed a late playlist to rewrite/prefetch")
        } catch is CancellationError {} catch { XCTFail("Expected lifetime cancellation, got \(error)") }
        do {
            _ = try await proxy.fetchPlaylistCandidate(url)
            XCTFail("Closed proxy started a new upstream request")
        } catch is CancellationError {} catch { XCTFail("Expected lifetime cancellation, got \(error)") }
        XCTAssertEqual(fetcher.fetchCount, 1)
        let metrics = await proxy.metricsSnapshot()
        XCTAssertEqual(metrics.onDemandMisses, 0)
        XCTAssertEqual(metrics.prefetchCompleted, 0)
    }

    func testLiveTelemetryNeverEmitsRawHostOrUnderlyingErrorText() {
        XCTAssertEqual(LiveHLSPlaybackTelemetry.hostClass(URL(string:"http://127.0.0.1:123/live.m3u8")!), "loopback")
        XCTAssertEqual(LiveHLSPlaybackTelemetry.hostClass(URL(string:"https://cn-bj-example.bilivideo.com/secret?token=hidden")!), "biliRegional")
        XCTAssertEqual(LiveHLSPlaybackTelemetry.hostClass(URL(string:"https://not-bilivideo.com/secret")!), "other")
        XCTAssertEqual(LiveHLSPlaybackTelemetry.failureClass(URLError(.timedOut)), "urlError:-1001")
        XCTAssertEqual(LiveHLSPlaybackTelemetry.failureClass(NSError(domain:"https://private.invalid/token",code:99)), "unknown")
    }
    func testLiveTelemetryObservesOneRealWrapperCallWithoutChangingResponse() async throws {
        let gate = LiveSegmentCompletionGate()
        gate.release()
        let fetcher = GatedLivePlaylistFetcher(gate: gate)
        let lifetime = LiveHLSProxyLifetime()
        let telemetry = LiveHLSPlaybackTelemetry(metricsID: "live-123")
        let url = URL(string:"https://fixture.invalid/index.m3u8?secret=fixture")!
        let response = try await telemetry.fetch(fetcher, url:url, headers:["Cookie":"fixture-secret"],
            timeout:4, kind:.playlist, origin:.playlist, lifetime:lifetime)
        XCTAssertEqual(fetcher.fetchCount, 1)
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(response.finalURL, url)
        XCTAssertTrue(String(data:response.data,encoding:.utf8)?.contains("#EXTM3U") == true)
    }
    func testLiveWindowDeltasRejectResetSeekAndInvalidEdge() {
        XCTAssertEqual(LivePlaybackWindowDiagnosticPolicy.counterDelta(8,previous:3,sameEvent:true),5)
        XCTAssertNil(LivePlaybackWindowDiagnosticPolicy.counterDelta(2,previous:8,sameEvent:true))
        XCTAssertNil(LivePlaybackWindowDiagnosticPolicy.counterDelta(8,previous:3,sameEvent:false))
        XCTAssertEqual(LivePlaybackWindowDiagnosticPolicy.mediaAdvance(current:12,previous:10,sameSeek:true,active:true,elapsedSeconds:2),2)
        XCTAssertNil(LivePlaybackWindowDiagnosticPolicy.mediaAdvance(current:12,previous:10,sameSeek:false,active:true,elapsedSeconds:2))
        XCTAssertNil(LivePlaybackWindowDiagnosticPolicy.mediaAdvance(current:12,previous:10,sameSeek:true,active:true,elapsedSeconds:70))
        XCTAssertNil(LivePlaybackWindowDiagnosticPolicy.mediaAdvance(current:1200,previous:10,sameSeek:true,active:true,elapsedSeconds:2))
        XCTAssertEqual(LivePlaybackWindowDiagnosticPolicy.edgeDistance(current:10,latestSeekableEnd:14),4)
        XCTAssertNil(LivePlaybackWindowDiagnosticPolicy.edgeDistance(current:20,latestSeekableEnd:14))
        XCTAssertEqual(LivePlaybackWindowDiagnosticPolicy.declaredProtocol("https://private.invalid"),"unknown")
    }

    private func waitForLiveSegmentJoins(_ store: LiveHLSSegmentPrefetchStore, count: Int) async throws {
        for _ in 0..<400 {
            if await store.metrics(playlistCount: 0, failovers: 0).coalescedHits == count { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Expected join was not admitted")
        throw URLError(.timedOut)
    }

    private func assertLiveSegmentScopeCancellation(
        _ task: Task<LiveHLSSegmentPrefetchStore.CachedSegment, Error>
    ) async {
        do {
            _ = try await task.value
            XCTFail("Invalidated scope returned stale segment bytes")
        } catch is CancellationError {
            // Expected owner retirement, not an arbitrary transport error.
        } catch {
            XCTFail("Expected scope cancellation, received \(error)")
        }
    }
}

/// Deliberately cancellation-noncooperative upstream fixture. The test
/// controls both admission and completion; release is idempotent.
private final class LiveSegmentCompletionGate: @unchecked Sendable {
    private struct State {
        var entered = false
        var released = false
        var continuation: CheckedContinuation<Void, Never>?
    }
    private let lock = NSLock()
    private var state = State()

    func wait() async {
        await withCheckedContinuation { continuation in
            let resumeNow = lock.withLock {
                state.entered = true
                if state.released { return true }
                state.continuation = continuation
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func waitUntilEntered() async throws {
        for _ in 0..<400 {
            if lock.withLock({ state.entered }) { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Expected fetch was not admitted")
        throw URLError(.timedOut)
    }

    func release() {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            state.released = true
            let continuation = state.continuation
            state.continuation = nil
            return continuation
        }
        continuation?.resume()
    }
}

private final class GatedLivePlaylistFetcher: LiveHLSUpstreamFetcher, @unchecked Sendable {
    let gate: LiveSegmentCompletionGate
    private let count = OSAllocatedUnfairLock(initialState: 0)
    var fetchCount: Int { count.withLock { $0 } }
    init(gate: LiveSegmentCompletionGate) { self.gate = gate }
    func fetch(url: URL, headers: [String: String], timeout: TimeInterval) async throws -> LiveHLSUpstreamResponse {
        count.withLock { $0 += 1 }
        await gate.wait()
        return LiveHLSUpstreamResponse(data: Data("#EXTM3U\n#EXT-X-MAP:URI=\"init.mp4\"\n#EXTINF:2.0,\nsegment.m4s\n".utf8),
            finalURL: url, statusCode: 200, contentType: "application/vnd.apple.mpegurl")
    }
}

private final class MockLiveHLSFetcher: LiveHLSUpstreamFetcher, @unchecked Sendable {
    private let responses: [URL: LiveHLSUpstreamResponse]
    private let failingURLs: Set<URL>
    private let countsLock = OSAllocatedUnfairLock(initialState: [URL: Int]())

    init(responses: [URL: LiveHLSUpstreamResponse], failingURLs: Set<URL> = []) {
        self.responses = responses
        self.failingURLs = failingURLs
    }

    func fetch(url: URL, headers: [String: String], timeout: TimeInterval) async throws -> LiveHLSUpstreamResponse {
        countsLock.withLock { $0[url, default: 0] += 1 }
        try? await Task.sleep(for: .milliseconds(10))
        if failingURLs.contains(url) {
            throw URLError(.timedOut)
        }
        guard let response = responses[url] else {
            return LiveHLSUpstreamResponse(data: Data(), finalURL: url, statusCode: 404, contentType: "text/plain")
        }
        return response
    }

    func fetchCount(for url: URL) -> Int {
        countsLock.withLock { $0[url, default: 0] }
    }
}
