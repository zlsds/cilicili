import Foundation
import UIKit
import XCTest

@testable import bili

@MainActor
final class Build1195RegressionTests: XCTestCase {

    private func makeAudioStream(base: String, backups: [String]) throws -> DASHStream {
        let payload: [String: Any] = [
            "id": 30280,
            "baseUrl": base,
            "backupUrl": backups,
            "bandwidth": 132000,
            "codecs": "mp4a.40.2",
            "mimeType": "audio/mp4",
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        return try JSONDecoder().decode(DASHStream.self, from: data)
    }

    // MARK: - 1. Audio CDN Planning Parity & Live Probe Audio Coverage

    func testAudioCDNPlannerAvoidsSlowHostsAppliesHintUsesEffectiveStartupAndHistoricalPrior() throws {
        let scope = PlaybackCDNRouteHealthScope(networkClass: "wifi", protocolFamily: "automatic", networkGeneration: 195)
        let now = Date()
        let slowAvoidedURL = URL(string: "https://upos-sz-estgoss.bilivideo.com/audio/a.m4s?os=upos")!
        let mirrorBDURL = URL(string: "https://upos-sz-mirrorbd.bilivideo.com/audio/a.m4s?os=upos")!
        let hintCosURL = URL(string: "https://upos-sz-mirrorcos.bilivideo.com/audio/a.m4s?os=upos")!
        let fastPriorHWURL = URL(string: "https://upos-sz-mirrorhw.bilivideo.com/audio/a.m4s?os=upos")!
        let slowPriorAliURL = URL(string: "https://upos-sz-mirrorali.bilivideo.com/audio/a.m4s?os=upos")!

        let stream = try makeAudioStream(
            base: slowAvoidedURL.absoluteString,
            backups: [
                mirrorBDURL.absoluteString,
                slowPriorAliURL.absoluteString,
                fastPriorHWURL.absoluteString,
                hintCosURL.absoluteString,
            ]
        )

        var model = PlaybackCDNRouteHealthModel()
        // mirrorbd has an older fast sample (100ms) followed by recent right-censored slow samples
        // so effectiveStartupMilliseconds >= 250ms while simple average could be lower.
        model.record(
            PlaybackCDNRouteHealthSample(
                host: mirrorBDURL.host!, networkClass: "wifi", recordedAt: now.addingTimeInterval(-30),
                succeeded: true, isStartup: true, slowStartup: false, buffered: false, startupMilliseconds: 100),
            scope: scope, now: now)
        model.record(
            PlaybackCDNRouteHealthSample(
                host: mirrorBDURL.host!, networkClass: "wifi", recordedAt: now.addingTimeInterval(-10),
                succeeded: true, isStartup: true, slowStartup: true, buffered: false, startupMilliseconds: 360),
            scope: scope, now: now)
        model.record(
            PlaybackCDNRouteHealthSample(
                host: mirrorBDURL.host!, networkClass: "wifi", recordedAt: now.addingTimeInterval(-5),
                succeeded: true, isStartup: true, slowStartup: true, buffered: false, startupMilliseconds: 380),
            scope: scope, now: now)

        // Historical 24h same-network prior from a previous session:
        // mirrorhw was fast (~110ms), mirrorali was persistently slow (~340ms x3).
        let healthSummary: (String, PlaybackCDNRouteHealthScope) -> PlaybackCDNRouteHealthSummary = { host, s in
            let lowered = host.lowercased()
            if lowered == fastPriorHWURL.host!.lowercased() {
                return .empty(host: lowered, historicalPriorStartupMilliseconds: 110, historicalPriorSamples: 2)
            }
            if lowered == slowPriorAliURL.host!.lowercased() {
                return .empty(host: lowered, historicalPriorStartupMilliseconds: 340, historicalPriorSamples: 3)
            }
            return model.summary(host: host, scope: s, now: now)
        }

        let hint = MPVDeclaredAutoHostHint(preference: .cos, isFresh: true, ageSeconds: 10, isVerifiedRealURL: true)
        let plan = MPVDeclaredAudioCandidatePlanner.plan(
            selectedStream: stream,
            selectedURL: slowAvoidedURL,
            advertised: [stream],
            isAutomaticSelection: true,
            scope: scope,
            knownFailedHosts: [],
            preferredHealthyVideoHost: nil,
            prefersBackupAudioURL: false,
            hint: hint,
            slowStartupDemotedHosts: [slowAvoidedURL.host!],
            healthSummary: healthSummary,
            isCellularNetwork: false,
            excludeBiliMCDN: true,
            now: now
        )

        // Expected order:
        // 1. hint-matched healthy clean host (mirrorcos)
        // 2. historical fast prior unproven host (mirrorhw)
        // 3. historical persistently slow prior unproven host (mirrorali)
        // 4. demoted hosts (estgoss via slowStartupDemotedHosts, mirrorbd via effectiveStartupMilliseconds >= 250ms)
        XCTAssertEqual(plan.runnableURLs.first, hintCosURL)
        let hwIndex = try XCTUnwrap(plan.runnableURLs.firstIndex(of: fastPriorHWURL))
        let aliIndex = try XCTUnwrap(plan.runnableURLs.firstIndex(of: slowPriorAliURL))
        let estgossIndex = try XCTUnwrap(plan.runnableURLs.firstIndex(of: slowAvoidedURL))
        let bdIndex = try XCTUnwrap(plan.runnableURLs.firstIndex(of: mirrorBDURL))
        XCTAssertLessThan(hwIndex, aliIndex, "Fast historical prior must rank ahead of persistently slow historical prior")
        XCTAssertLessThan(aliIndex, estgossIndex, "Slow-avoided host must be demoted behind unproven clean hosts")
        XCTAssertLessThan(aliIndex, bdIndex, "Effective-startup slow host must be demoted behind unproven clean hosts")
    }

    func testLiveCDNProbeUnobservedSelectionIncludesAudioOnlyHostsWithinBoundedCap() {
        let scope = PlaybackCDNRouteHealthScope(networkClass: "wifi", protocolFamily: "automatic", networkGeneration: 195)
        let now = Date()
        let videoURLs = [
            URL(string: "https://upos-sz-mirrorcos.bilivideo.com/v1.m4s?os=upos")!,
            URL(string: "https://upos-sz-mirrorhw.bilivideo.com/v2.m4s?os=upos")!,
            URL(string: "https://upos-sz-mirrorali.bilivideo.com/v3.m4s?os=upos")!,
            URL(string: "https://upos-sz-mirror08c.bilivideo.com/v4.m4s?os=upos")!,
            URL(string: "https://upos-sz-mirror08h.bilivideo.com/v5.m4s?os=upos")!,
        ]
        let audioOnlyURLs = [
            URL(string: "https://upos-sz-estgoss.bilivideo.com/a1.m4s?os=upos")!,
            URL(string: "https://upos-sz-mirrorbdb.bilivideo.com/a2.m4s?os=upos")!,
        ]
        let emptyModel = PlaybackCDNRouteHealthModel()
        let emptyHealth: (String, PlaybackCDNRouteHealthScope) -> PlaybackCDNRouteHealthSummary = { host, s in
            emptyModel.summary(host: host, scope: s, now: now)
        }
        let selected = DesktopCatalog.unobservedUniqueHostDeclaredURLs(
            from: videoURLs,
            audioURLs: audioOnlyURLs,
            scope: scope,
            now: now,
            limit: 6,
            healthSummary: emptyHealth
        )
        XCTAssertEqual(selected.count, 6)
        XCTAssertTrue(selected.contains(audioOnlyURLs[0]), "Audio-only estgoss host must be included in unobserved probe selection")
        XCTAssertTrue(selected.contains(audioOnlyURLs[1]), "Audio-only mirrorbdb host must be included in unobserved probe selection")
    }

    // MARK: - 2. ActivePlaybackCoordinator Stop Order & Repeated Trailing AppInactive Coalescing

    func testStopActivePlaybackStopsActivePlayerBeforeClearingActiveOwnership() {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        defer { coordinator.stopActivePlayback() }

        let engine = PlayerLifecycleEngineSpy(isPlaying: true)
        let player = PlayerStateViewModel(
            videoURL: URL(string: "https://upos-sz-mirrorcos.bilivideo.com/v.m4s"),
            audioURL: nil,
            title: "stopActivePlayback 所有权时序测试",
            referer: "https://www.bilibili.com",
            engine: engine
        )
        coordinator.activate(player)
        XCTAssertTrue(coordinator.isActive(player))

        var wasActiveDuringEngineStop = false
        engine.onStop = {
            wasActiveDuringEngineStop = coordinator.isActive(player)
        }

        coordinator.stopActivePlayback()
        XCTAssertEqual(engine.stopCallCount, 1)
        XCTAssertTrue(
            wasActiveDuringEngineStop,
            "Active player must still own ActivePlaybackCoordinator during engine.stop() so PlaybackAudioSession.deactivate() runs"
        )
        XCTAssertNil(coordinator.currentActivePlayer(), "Active player must be cleared after stopActivePlayback completes")
    }

    func testAudioSessionCoalescesRepeatedTrailingAppInactiveWithin350msWindow() async throws {
        let session = PlaybackAudioSession(deactivate: { true }, activate: { true })

        var activated = false
        session.activate(when: { true }) { ok in activated = ok }
        for _ in 0..<40 where !activated { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(activated)

        var deactivated = false
        session.deactivate { _, ok in deactivated = ok }
        for _ in 0..<40 where !deactivated { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(deactivated)

        let baselineEpoch = session.externalInvalidationEpoch
        session.debugHandleSessionSignalForTest(.appInactive)
        session.debugHandleSessionSignalForTest(.appInactive)
        session.debugHandleSessionSignalForTest(.appInactive)
        XCTAssertEqual(
            session.externalInvalidationEpoch,
            baselineEpoch,
            "Repeated trailing .appInactive notifications within 350ms while inactive must coalesce cleanly"
        )
    }

    // MARK: - 3. autoBenchConfig.startSeconds Initial Resume Seek Guard

    func testInitialResumeSeekEventHonorsAutoBenchStartSecondsWithoutSwallowingUserSeeks() {
        let benchEffective = MPVPlayerRenderingEngine.effectiveInitialStartTime(
            resumeTime: 0,
            benchStartSeconds: 30.0
        )
        XCTAssertEqual(benchEffective, 30.0)
        XCTAssertTrue(
            MPVPlayerRenderingEngine.shouldIgnoreInitialResumeSeekEvent(
                resumeTime: benchEffective,
                seekGeneration: 0,
                requestedSeekTarget: nil
            ),
            "Initial start=+30.000 seek from autoBenchConfig must be ignored cleanly without rebuilding mpv"
        )
        XCTAssertFalse(
            MPVPlayerRenderingEngine.shouldIgnoreInitialResumeSeekEvent(
                resumeTime: benchEffective,
                seekGeneration: 1,
                requestedSeekTarget: nil
            ),
            "Real user seeks (seekGeneration > 0) must never be swallowed"
        )
        XCTAssertFalse(
            MPVPlayerRenderingEngine.shouldIgnoreInitialResumeSeekEvent(
                resumeTime: benchEffective,
                seekGeneration: 0,
                requestedSeekTarget: 65.0
            ),
            "Explicit requestedSeekTarget must never be swallowed"
        )
        XCTAssertEqual(
            MPVPlayerRenderingEngine.effectiveInitialStartTime(resumeTime: 0, benchStartSeconds: nil),
            0
        )
        XCTAssertFalse(
            MPVPlayerRenderingEngine.shouldIgnoreInitialResumeSeekEvent(
                resumeTime: 0,
                seekGeneration: 0,
                requestedSeekTarget: nil
            )
        )
    }

    // MARK: - 4. Cold-Launch Inactive-to-Active Deferred Play Activation (S7 H-01)

    func testDeferredInactiveColdLaunchPlayResumesOnAppDidBecomeActive() async throws {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        defer { coordinator.stopActivePlayback() }

        let engine = PlayerLifecycleEngineSpy(isPlaying: false)
        engine.hasMedia = false
        let player = PlayerStateViewModel(
            videoURL: URL(string: "https://upos-sz-mirrorcos.bilivideo.com/v.m4s"),
            audioURL: nil,
            title: "冷启动 inactive 延迟起播测试",
            referer: "https://www.bilibili.com",
            engine: engine
        )
        let surface = VideoSurfaceContainerView()
        player.attachSurface(surface, prefersNativePlaybackControls: false)

        // Simulate cold launch where play() arrives while UIApplication is still .inactive.
        player.debugApplicationStateOverride = .inactive
        player.play()
        XCTAssertEqual(engine.prepareCallCount, 0, "Must not start prepare while applicationState is .inactive")
        XCTAssertFalse(coordinator.isActive(player))
        XCTAssertTrue(player.wantsAutoplay)

        // Once iOS transitions to .active and posts didBecomeActive, deferred play must execute.
        player.debugApplicationStateOverride = .active
        player.handleAppDidBecomeActive()
        for _ in 0..<40 where engine.prepareCallCount == 0 {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(coordinator.isActive(player))
        XCTAssertEqual(engine.prepareCallCount, 1, "Deferred cold-launch play must trigger prepare() on didBecomeActive")
    }

    func testDeferredInactivePlayCancelledByExplicitPauseDoesNotAutoplayOnDidBecomeActive() {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        defer { coordinator.stopActivePlayback() }

        let engine = PlayerLifecycleEngineSpy(isPlaying: false)
        engine.hasMedia = false
        let player = PlayerStateViewModel(
            videoURL: URL(string: "https://upos-sz-mirrorcos.bilivideo.com/v.m4s"),
            audioURL: nil,
            title: "冷启动 inactive 取消测试",
            referer: "https://www.bilibili.com",
            engine: engine
        )
        let surface = VideoSurfaceContainerView()
        player.attachSurface(surface, prefersNativePlaybackControls: false)

        player.debugApplicationStateOverride = .inactive
        player.play()
        player.pause(source: "unitTest")

        player.debugApplicationStateOverride = .active
        player.handleAppDidBecomeActive()
        XCTAssertEqual(engine.prepareCallCount, 0)
        XCTAssertFalse(player.wantsAutoplay)
    }

    func testDeferredInactivePlayClearedWhenAppEntersBackgroundBeforeBecomingActive() {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        defer { coordinator.stopActivePlayback() }

        let engine = PlayerLifecycleEngineSpy(isPlaying: false)
        engine.hasMedia = false
        let player = PlayerStateViewModel(
            videoURL: URL(string: "https://upos-sz-mirrorcos.bilivideo.com/v.m4s"),
            audioURL: nil,
            title: "冷启动 inactive 退后台清理测试",
            referer: "https://www.bilibili.com",
            engine: engine
        )
        let surface = VideoSurfaceContainerView()
        player.attachSurface(surface, prefersNativePlaybackControls: false)

        player.debugApplicationStateOverride = .inactive
        player.play()
        player.setAppInBackgroundForNowPlaying(true)

        player.debugApplicationStateOverride = .active
        player.handleAppDidBecomeActive()
        XCTAssertEqual(engine.prepareCallCount, 0, "Entering background before becoming active must clear deferred inactive play")
        XCTAssertFalse(coordinator.isActive(player))
    }

    // MARK: - 5 & 6. mirrorbd HTTP 206 Short-Circuit, Weak-ETag TTL Cache & hedgeLoserRecorded

    func testMirrorBDHTTP206DeterministicIdentityShortCircuitWeakETagCacheAndHedgeTelemetry() {
        let bd1 = URL(string: "https://upos-sz-mirrorbd.bilivideo.com/upgcxcode/12/34/999-1-30080.m4s?sign=aaa")!
        let bd2 = URL(string: "https://upos-sz-mirrorbdb.bilivideo.com/upgcxcode/12/34/999-1-30080.m4s?sign=bbb")!
        let bd3 = URL(string: "https://upos-sz-mirrorbdo1.bilivideo.com/upgcxcode/12/34/999-1-30080.m4s?sign=ccc")!
        let cos = URL(string: "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/12/34/999-1-30080.m4s?sign=ddd")!

        let det206 = HLSRemoteDeterministicIdentityError(
            underlying: .invalidRangeResponse(statusCode: 206, url: bd1, range: .init(start: 0, endInclusive: 0))
        )
        XCTAssertTrue(
            MPVStableVideoRangeRelay.shouldSkipSameFamilyDeterministicIdentityBackup(
                primaryURL: bd1,
                primaryError: det206,
                primaryDeterministic: true,
                backupURL: bd2,
                hedgeFailure: (det206, true),
                candidateURL: bd3
            ),
            "3rd same-family mirrorbd leg must be skipped after 2 HTTP 206 deterministicIdentity failures"
        )
        XCTAssertFalse(
            MPVStableVideoRangeRelay.shouldSkipSameFamilyDeterministicIdentityBackup(
                primaryURL: bd1,
                primaryError: det206,
                primaryDeterministic: true,
                backupURL: bd2,
                hedgeFailure: (det206, true),
                candidateURL: cos
            ),
            "Cross-vendor candidate (mirrorcos) must NOT be skipped"
        )

        // Bounded TTL weak-ETag cache
        let cache = MPVRelayWeakETagHintCache()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        cache.recordHTTP206NoStrongETag(url: bd1, networkGeneration: 7, now: t0)
        cache.recordHTTP206NoStrongETag(url: bd2, networkGeneration: 7, now: t0)

        let bd1Resigned = URL(string: "https://upos-sz-mirrorbd.bilivideo.com/upgcxcode/12/34/999-1-30080.m4s?sign=fresh")!
        XCTAssertTrue(cache.hasFreshNoStrongETag(url: bd1Resigned, networkGeneration: 7, now: t0.addingTimeInterval(300)))
        XCTAssertFalse(cache.hasFreshNoStrongETag(url: bd1Resigned, networkGeneration: 8, now: t0.addingTimeInterval(10)))
        XCTAssertTrue(cache.allApprovedHaveFreshNoStrongETag(urls: [bd1Resigned, bd2], networkGeneration: 7, now: t0.addingTimeInterval(60)))
        XCTAssertFalse(cache.allApprovedHaveFreshNoStrongETag(urls: [bd1Resigned, cos], networkGeneration: 7, now: t0.addingTimeInterval(60)))
        XCTAssertFalse(cache.hasFreshNoStrongETag(url: bd1Resigned, networkGeneration: 7, now: t0.addingTimeInterval(601)))

        // Telemetry parity: hedgeLoserRecorded=<0|1> on relayStart
        var snap = MPVStableVideoRangeRelay.TelemetrySnapshot()
        snap.hedgeTelemetry.winnerRole = "hedgedBackup"
        snap.hedgeTelemetry.hedgeLoserRecorded = false
        XCTAssertTrue(snap.startLogMessage(isAutomatic: true).contains("hedgeLoserRecorded=0"))
        snap.hedgeTelemetry.hedgeLoserRecorded = true
        XCTAssertTrue(snap.startLogMessage(isAutomatic: true).contains("hedgeLoserRecorded=1"))
    }
}
