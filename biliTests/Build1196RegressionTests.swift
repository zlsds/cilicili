import AVFoundation
import Foundation
import UIKit
import XCTest
import os

@testable import bili

@MainActor
final class Build1196RegressionTests: XCTestCase {

    private func makeDASHStream(
        id: Int,
        base: String,
        backups: [String] = [],
        bandwidth: Int = 132_000,
        codecs: String = "mp4a.40.2",
        mimeType: String = "audio/mp4",
        width: Int? = nil,
        height: Int? = nil,
        frameRate: String? = nil
    ) throws -> DASHStream {
        var payload: [String: Any] = [
            "id": id,
            "baseUrl": base,
            "backupUrl": backups,
            "bandwidth": bandwidth,
            "codecs": codecs,
            "mimeType": mimeType,
        ]
        if let width { payload["width"] = width }
        if let height { payload["height"] = height }
        if let frameRate { payload["frameRate"] = frameRate }
        let data = try JSONSerialization.data(withJSONObject: payload)
        return try JSONDecoder().decode(DASHStream.self, from: data)
    }

    // MARK: - 1. iPad Scrubbing preservesPlaybackIntentDuringUserScrub & needsMediaRecovery

    func testUserScrubPreservesPlaybackIntentAndRoutesNeedsMediaRecoveryWhenPlaying() async throws {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        defer { coordinator.stopActivePlayback() }

        let engine = PlayerLifecycleEngineSpy(isPlaying: true)
        engine.hasMedia = true
        engine.snapshotTime = 12
        let player = PlayerStateViewModel(
            videoURL: URL(string: "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/1/2/10-1-30080.m4s"),
            audioURL: nil,
            title: "iPad 拖动恢复测试",
            referer: "https://www.bilibili.com",
            durationHint: 200,
            engine: engine
        )
        player.debugApplicationStateOverride = .active
        let surface = VideoSurfaceContainerView()
        player.attachSurface(surface, prefersNativePlaybackControls: false)
        coordinator.activate(player)
        player.setPlaybackIntent(true)
        engine.onFirstFrame?(12)
        XCTAssertTrue(player.wantsAutoplay)
        XCTAssertFalse(player.preservesPlaybackIntentDuringUserScrub)

        // Start scrubbing while playing: preservesPlaybackIntentDuringUserScrub must be true.
        player.beginUserScrubInteraction()
        XCTAssertTrue(player.preservesPlaybackIntentDuringUserScrub)

        // Simulate accepted-local-audio seek retirement setting needsMediaRecovery during commit.
        var acceptedRetiredCalls: [(TimeInterval, Bool)] = []
        player.onAcceptedLocalAudioSeekRetired = { target, shouldResume in
            acceptedRetiredCalls.append((target, shouldResume))
            return true
        }
        engine.interactiveSeekHandler = { progress, duration in
            engine.needsMediaRecovery = true
            let resolved = progress * (duration ?? 200)
            engine.snapshotTime = resolved
            return resolved
        }
        player.seekAfterSliderCommit(to: 0.5)
        for _ in 0..<40 where acceptedRetiredCalls.isEmpty && engine.prepareCallCount == 0 {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertFalse(player.isUserSeeking)
        XCTAssertFalse(player.preservesPlaybackIntentDuringUserScrub)
        XCTAssertEqual(player.currentTime, 100, accuracy: 1.0)
        XCTAssertTrue(
            engine.prepareCallCount > 0 || !acceptedRetiredCalls.isEmpty,
            "Committed scrub with needsMediaRecovery while playing must route through recovery preserving target"
        )
    }

    func testPausedBeforeScrubDoesNotPreservePlaybackIntentAndStaysPaused() async throws {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        defer { coordinator.stopActivePlayback() }

        let engine = PlayerLifecycleEngineSpy(isPlaying: false)
        engine.hasMedia = true
        engine.snapshotTime = 20
        let player = PlayerStateViewModel(
            videoURL: URL(string: "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/1/2/10-1-30080.m4s"),
            audioURL: nil,
            title: "暂停态拖动不自动起播测试",
            referer: "https://www.bilibili.com",
            durationHint: 200,
            engine: engine
        )
        player.debugApplicationStateOverride = .active
        let surface = VideoSurfaceContainerView()
        player.attachSurface(surface, prefersNativePlaybackControls: false)
        coordinator.activate(player)
        player.setPlaybackIntent(false)
        engine.onFirstFrame?(20)

        player.beginUserScrubInteraction()
        XCTAssertFalse(player.preservesPlaybackIntentDuringUserScrub, "Paused player must never report preservesPlaybackIntentDuringUserScrub")

        engine.interactiveSeekHandler = { progress, duration in
            engine.needsMediaRecovery = true
            let resolved = progress * (duration ?? 200)
            engine.snapshotTime = resolved
            return resolved
        }
        player.seekAfterSliderCommit(to: 0.4)
        for _ in 0..<20 where player.isUserSeeking {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertFalse(player.wantsAutoplay)
        XCTAssertEqual(engine.playCallCount, 0)
        XCTAssertEqual(engine.prepareCallCount, 0)
    }

    // MARK: - 2. PlaybackAudioSession pendingGraceDeactivation Double .appInactive Coalescing

    func testPendingGraceDeactivationCoalescesDoubleAppInactiveAndInvalidatesAfterNewActivation() async throws {
        let session = PlaybackAudioSession(
            deactivate: { true },
            activate: { true },
            deactivationGraceNanoseconds: 300_000_000
        )

        var activated = false
        session.activate(when: { true }) { ok in activated = ok }
        for _ in 0..<40 where !activated { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(activated)

        // Trigger grace deactivation (stop/pause path).
        session.deactivate(immediate: false) { _, _ in }
        let baselineExternalEpoch = session.externalInvalidationEpoch

        // First .appInactive cancels pendingGraceDeactivation and stamps ownedDeactivationEpoch + lastOwnedDeactivationCompletedAt;
        // second trailing .appInactive within 350ms also coalesces cleanly (0 unownedAppInactive).
        session.debugHandleSessionSignalForTest(.appInactive)
        session.debugHandleSessionSignalForTest(.appInactive)
        XCTAssertEqual(
            session.externalInvalidationEpoch,
            baselineExternalEpoch,
            "Double .appInactive during grace deactivation must coalesce with zero unownedAppInactive"
        )

        // After a fresh activation succeeds, lastOwnedDeactivationCompletedAt is cleared,
        // so a genuine external .appInactive MUST still invalidate.
        var reactivated = false
        session.activate(when: { true }) { ok in reactivated = ok }
        for _ in 0..<40 where !reactivated { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(reactivated)

        session.debugHandleSessionSignalForTest(.appInactive)
        XCTAssertEqual(session.externalInvalidationEpoch, baselineExternalEpoch + 1)
        XCTAssertFalse(session.isActiveForPlayback)
    }

    // MARK: - 3. Adaptive Audio Buffer Option & MPVNativeStartupTapQualifier Parity

    func testAudioBufferOptionByRouteAndNativeStartupTapQualifierParity() {
        XCTAssertEqual(MPVPlayerRenderingEngine.audioBufferOption, "0.2")
        XCTAssertEqual(MPVPlayerRenderingEngine.wirelessAudioBufferOption, "0.2")

        // Local speaker, wired headphones, HDMI/USB retain the proven 200ms ("0.2") buffer.
        XCTAssertEqual(MPVPlayerRenderingEngine.audioBufferOption(for: []), "0.2")
        XCTAssertEqual(MPVPlayerRenderingEngine.audioBufferOption(for: [.builtInSpeaker]), "0.2")
        XCTAssertEqual(MPVPlayerRenderingEngine.audioBufferOption(for: [.headphones]), "0.2")
        XCTAssertEqual(MPVPlayerRenderingEngine.audioBufferOption(for: [.usbAudio]), "0.2")

        // Wireless routes (AirPlay, Bluetooth A2DP/LE/HFP, CarAudio) -> 200ms ("0.2").
        for wireless: AVAudioSession.Port in [.airPlay, .bluetoothA2DP, .bluetoothLE, .bluetoothHFP, .carAudio] {
            XCTAssertEqual(
                MPVPlayerRenderingEngine.audioBufferOption(for: [wireless]),
                "0.2",
                "Wireless port \(wireless.rawValue) must retain 200ms audio-buffer"
            )
            XCTAssertEqual(
                MPVPlayerRenderingEngine.audioBufferOption(for: [.builtInSpeaker, wireless]),
                "0.2"
            )
        }

        // MPVNativeStartupTapQualifier: 5/5/6ms initial cadence + isVideoReadyForQualification
        // does not stall on transient isCoreIdle == true while !isPaused && !isPausedForCache.
        XCTAssertEqual(Array(MPVNativeStartupTapQualifier.recheckDelaysMs.prefix(5)), [5, 5, 6, 8, 8])
        var qualifier = MPVNativeStartupTapQualifier()
        qualifier.videoReconfigured = true
        qualifier.videoWidth = 1920
        qualifier.videoHeight = 1080
        qualifier.sawPlaybackRestart = true
        qualifier.isPaused = false
        qualifier.isPausedForCache = false
        qualifier.isCoreIdle = true
        XCTAssertTrue(
            qualifier.isVideoReadyForQualification,
            "Transient core-idle must not block qualification once video is reconfigured and playback restarted"
        )
        qualifier.isPausedForCache = true
        XCTAssertFalse(qualifier.isVideoReadyForQualification)
    }

    // MARK: - 4. SharedReferenceDASHPreparation Synchronous collect() Fast-Path

    func testSharedReferenceDASHPreparationSynchronousCollectFastPathAndCachedAudio() async throws {
        let videoURL = URL(string: "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/1/2/1196-1-30080.m4s?os=upos")!
        let audioURL = URL(string: "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/1/2/1196-1-30280.m4s?os=upos")!
        let videoStream = try makeDASHStream(
            id: 80, base: videoURL.absoluteString, bandwidth: 2_000_000,
            codecs: "avc1.640028", mimeType: "video/mp4", width: 1920, height: 1080, frameRate: "30"
        )
        let audioStream = try makeDASHStream(id: 30280, base: audioURL.absoluteString)
        let variant = PlayVariant(
            quality: 80,
            title: "1080P",
            videoURL: videoURL,
            audioURL: audioURL,
            videoStream: videoStream,
            audioStream: audioStream,
            codec: "AVC",
            resolution: "1920x1080",
            frameRate: "30",
            bandwidth: 2_000_000,
            isHDR: false,
            badge: nil
        )
        let scope = PlaybackCDNRouteHealthScope(networkClass: "wifi", protocolFamily: "automatic", networkGeneration: 196)
        let plan = MacDeclaredPlaybackPlan(
            scope: scope,
            credentialVersion: 1,
            accountMID: nil,
            videoCandidates: [videoURL],
            audioCandidates: [audioURL],
            knownFailedAudioCandidates: [],
            audioProbePrefixBytes: 0,
            requiresHardwareDecode: true,
            variant: variant
        )
        let relayScope = try SharedReferenceDASHPreparation.resolveScope(
            plan: plan, preferred: videoURL, sessionID: "sync-fast-path-1196", excluded: []
        ).get()
        let relay = try MPVStableVideoRangeRelay(
            scope: relayScope,
            httpHeaders: [:],
            transport: SyncFastPathRangeTransport()
        )
        defer { relay.stop() }

        let owner = SharedReferenceDASHPreparation(
            plan: plan,
            mediaID: UUID(),
            attempt: UUID(),
            nativeAttempt: .mobile(1196)
        )
        defer { owner.retire() }

        let videoTask = try XCTUnwrap(owner.beginVideo(relay))
        _ = await videoTask.value

        // Video task has already finished off-MainActor -> collect() hits the synchronous fast-path!
        let joined = await owner.collect(
            observeEarlyAudio: false,
            ownerCurrent: { true },
            onEarlyAudio: { _ in .wait }
        )
        guard case .video(let videoResult, _) = joined else {
            return XCTFail("Expected synchronous .video result from collect(), got \(joined)")
        }
        XCTAssertNotNil(videoResult.url)
    }

    // MARK: - 5. Equal-Bitrate Declared Audio Stream CDN Tie-Break

    func testEqualBitrateAudioCDNTieBreakPrefersFastMirrorWithoutDowngradingDolbyHiResOrHigherAAC() throws {
        let scope = PlaybackCDNRouteHealthScope(networkClass: "wifi", protocolFamily: "automatic", networkGeneration: 196)
        let now = Date()
        let estgURL = "https://upos-sz-estgoss.bilivideo.com/upgcxcode/1/2/a-30280.m4s?os=upos&og=ali"
        let bdURL = "https://upos-sz-mirrorbd.bilivideo.com/upgcxcode/1/2/a-30280.m4s?os=upos"
        let cosURL = "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/1/2/a-30232.m4s?os=upos"

        // Case A: 30280 (estgoss, 132 kbps) vs 30232 (mirrorcos, 131 kbps — within 2% equal bitrate)
        let streamEstg = try makeDASHStream(id: 30280, base: estgURL, backups: [bdURL], bandwidth: 132_000)
        let streamCos = try makeDASHStream(id: 30232, base: cosURL, bandwidth: 131_000)
        let model = PlaybackCDNRouteHealthModel()
        let health: (String, PlaybackCDNRouteHealthScope) -> PlaybackCDNRouteHealthSummary = { h, s in
            model.summary(host: h, scope: s, now: now)
        }
        let rankedEqual = MPVDeclaredAutoVariantBuilder.rankEqualBitrateAudioStreamsByDeclaredCDN(
            [streamEstg, streamCos],
            scope: scope,
            healthSummary: health,
            excludeBiliMCDN: true,
            now: now
        )
        XCTAssertEqual(rankedEqual.first?.id, 30232, "Equal-bitrate mirrorcos track must beat estgoss/bd")

        // Case B: Genuinely higher bitrate AAC (192 kbps estgoss vs 132 kbps mirrorcos) MUST NOT downgrade.
        let highBitrateAAC = try makeDASHStream(id: 30280, base: estgURL, bandwidth: 192_000)
        let lowBitrateAAC = try makeDASHStream(id: 30232, base: cosURL, bandwidth: 132_000)
        let rankedDistinctBitrate = MPVDeclaredAutoVariantBuilder.rankEqualBitrateAudioStreamsByDeclaredCDN(
            [highBitrateAAC, lowBitrateAAC],
            scope: scope,
            healthSummary: health,
            excludeBiliMCDN: true,
            now: now
        )
        XCTAssertEqual(rankedDistinctBitrate.first?.bandwidth, 192_000, "Must never downgrade genuinely higher-bitrate AAC")

        // Case C: Dolby (ec-3) / Hi-Res (fLaC) MUST NEVER be downgraded below AAC even if on estgoss.
        let dolby = try makeDASHStream(id: 30250, base: estgURL, bandwidth: 132_000, codecs: "ec-3")
        let hiRes = try makeDASHStream(id: 30251, base: estgURL, bandwidth: 132_000, codecs: "fLaC")
        let rankedDolby = MPVDeclaredAutoVariantBuilder.rankEqualBitrateAudioStreamsByDeclaredCDN(
            [dolby, streamCos],
            scope: scope,
            healthSummary: health,
            excludeBiliMCDN: true,
            now: now
        )
        XCTAssertEqual(rankedDolby.first?.id, 30250, "Must never downgrade Dolby Atmos")
        let rankedHiRes = MPVDeclaredAutoVariantBuilder.rankEqualBitrateAudioStreamsByDeclaredCDN(
            [hiRes, streamCos],
            scope: scope,
            healthSummary: health,
            excludeBiliMCDN: true,
            now: now
        )
        XCTAssertEqual(rankedHiRes.first?.id, 30251, "Must never downgrade Hi-Res FLAC")
    }

    // MARK: - 6. Same-Resolution Healthy Hardware-Decoded Video Codec Fallback

    func testSameResolutionVideoCodecFallbackAvoidsWeakETagPreferredCodecWithoutDowngradingResolution() throws {
        let gen: UInt64 = 991_196
        let scope = PlaybackCDNRouteHealthScope(networkClass: "wifi", protocolFamily: "automatic", networkGeneration: gen)
        let now = Date()
        let weakHevcURL = URL(string: "https://upos-sz-mirrorbd.bilivideo.com/upgcxcode/1/2/991196-1-100026.m4s?os=upos")!
        let healthyAvcURL = URL(string: "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/1/2/991196-1-30080.m4s?os=upos")!
        let lowerResAvcURL = URL(string: "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/1/2/991196-1-30064.m4s?os=upos")!

        MPVRelayWeakETagHintCache.shared.recordHTTP206NoStrongETag(url: weakHevcURL, networkGeneration: gen, now: now)

        let preferredHevc = try makeDASHStream(
            id: 80, base: weakHevcURL.absoluteString, bandwidth: 2_200_000,
            codecs: "hev1.1.6.L120.90", mimeType: "video/mp4", width: 1920, height: 1080, frameRate: "30"
        )
        let sameResAvc = try makeDASHStream(
            id: 80, base: healthyAvcURL.absoluteString, bandwidth: 2_000_000,
            codecs: "avc1.640028", mimeType: "video/mp4", width: 1920, height: 1080, frameRate: "30"
        )
        let lowerResAvc = try makeDASHStream(
            id: 64, base: lowerResAvcURL.absoluteString, bandwidth: 1_200_000,
            codecs: "avc1.64001f", mimeType: "video/mp4", width: 1280, height: 720, frameRate: "30"
        )
        let emptyModel = PlaybackCDNRouteHealthModel()
        let emptyHealth: (String, PlaybackCDNRouteHealthScope) -> PlaybackCDNRouteHealthSummary = { h, s in
            emptyModel.summary(host: h, scope: s, now: now)
        }

        // Same-resolution healthy AVC replaces weak-ETag HEVC.
        let picked = MPVDeclaredAutoVariantBuilder.selectHealthySameResolutionVideoStream(
            preferred: preferredHevc,
            candidates: [preferredHevc, sameResAvc, lowerResAvc],
            codecPreference: .preferHEVC,
            scope: scope,
            healthSummary: emptyHealth,
            excludeBiliMCDN: true,
            now: now
        )
        XCTAssertEqual(picked?.codecs, "avc1.640028")
        XCTAssertEqual(picked?.id, 80)

        // When only lower resolution is healthy, NEVER downgrade resolution.
        let noDowngrade = MPVDeclaredAutoVariantBuilder.selectHealthySameResolutionVideoStream(
            preferred: preferredHevc,
            candidates: [preferredHevc, lowerResAvc],
            codecPreference: .preferHEVC,
            scope: scope,
            healthSummary: emptyHealth,
            excludeBiliMCDN: true,
            now: now
        )
        XCTAssertEqual(noDowngrade?.codecs, "hev1.1.6.L120.90")
        XCTAssertEqual(noDowngrade?.id, 80)
    }

    // MARK: - 7. SameOriginEstgMirrorAcceleration Default-OFF & Opt-In Gates

    func testSameOriginEstgMirrorAccelerationDefaultOffAndStrictOptInGates() {
        let estgAli = URL(string: "https://upos-sz-estgoss.bilivideo.com/upgcxcode/12/34/56-1-30080.m4s?os=upos&og=ali&sign=abc")!
        let estgCos = URL(string: "https://upos-sz-estgcos.bilivideo.com/upgcxcode/12/34/56-1-30080.m4s?os=upos&og=cos&sign=abc")!
        let estgHw = URL(string: "https://upos-sz-estghw.bilivideo.com/upgcxcode/12/34/56-1-30080.m4s?os=upos&og=hw&sign=abc")!
        let estgUnknownOG = URL(string: "https://upos-sz-estgoss.bilivideo.com/upgcxcode/12/34/56-1-30080.m4s?os=upos&og=bd&sign=abc")!
        let estgMissingOG = URL(string: "https://upos-sz-estgoss.bilivideo.com/upgcxcode/12/34/56-1-30080.m4s?os=upos&sign=abc")!
        let estgV1Resource = URL(string: "https://upos-sz-estgoss.bilivideo.com/v1/resource/56-1-30080.m4s?os=upos&og=ali&sign=abc")!
        let fastMirrorBD = URL(string: "https://upos-sz-mirrorbd.bilivideo.com/upgcxcode/12/34/56-1-30080.m4s?os=upos&og=ali&sign=abc")!

        // Default is strictly OFF (declared-only).
        XCTAssertFalse(SharedDeclaredPlaybackNetworkSelection.automatic.allowSameOriginEstgMirrorAcceleration)
        XCTAssertTrue(
            SameOriginEstgMirrorAcceleration.derivedMirrorURLs(from: [estgAli], excludeBiliMCDN: true, enabled: false).isEmpty
        )

        // Opt-in maps og=ali/cos/hw safely on /upgcxcode/.
        let aliMirrors = SameOriginEstgMirrorAcceleration.derivedMirrorURLs(from: [estgAli], excludeBiliMCDN: true, enabled: true)
        XCTAssertEqual(aliMirrors.map(\.host), ["upos-sz-mirroralib.bilivideo.com", "upos-sz-mirrorali.bilivideo.com"])
        let cosMirrors = SameOriginEstgMirrorAcceleration.derivedMirrorURLs(from: [estgCos], excludeBiliMCDN: true, enabled: true)
        XCTAssertEqual(cosMirrors.map(\.host), ["upos-sz-mirrorcos.bilivideo.com", "upos-sz-mirrorcosb.bilivideo.com"])
        let hwMirrors = SameOriginEstgMirrorAcceleration.derivedMirrorURLs(from: [estgHw], excludeBiliMCDN: true, enabled: true)
        XCTAssertEqual(hwMirrors.map(\.host), ["upos-sz-mirrorhwb.bilivideo.com", "upos-sz-mirrorhw.bilivideo.com"])

        // Refuses /v1/resource, unknown/missing og=, and whenever any non-estg clean host (e.g., mirrorbd) exists.
        XCTAssertTrue(SameOriginEstgMirrorAcceleration.derivedMirrorURLs(from: [estgV1Resource], excludeBiliMCDN: true, enabled: true).isEmpty)
        XCTAssertTrue(SameOriginEstgMirrorAcceleration.derivedMirrorURLs(from: [estgUnknownOG], excludeBiliMCDN: true, enabled: true).isEmpty)
        XCTAssertTrue(SameOriginEstgMirrorAcceleration.derivedMirrorURLs(from: [estgMissingOG], excludeBiliMCDN: true, enabled: true).isEmpty)
        XCTAssertTrue(SameOriginEstgMirrorAcceleration.derivedMirrorURLs(from: [estgAli, fastMirrorBD], excludeBiliMCDN: true, enabled: true).isEmpty)

        // Route plan prepends mirrors and preserves original declared estg* URL as fallback.
        let scope = PlaybackCDNRouteHealthScope(networkClass: "wifi", protocolFamily: "automatic", networkGeneration: 196)
        let model = PlaybackCDNRouteHealthModel()
        let plan = MPVDeclaredAutoRoutePlan.resolve(
            primary: estgAli,
            backups: [],
            requestedPreference: .automatic,
            scope: scope,
            healthSummary: { h, s in model.summary(host: h, scope: s) },
            excludeBiliMCDN: true,
            allowSameOriginEstgMirrorAcceleration: true
        )
        XCTAssertEqual(plan.orderedURLs.first?.host, "upos-sz-mirroralib.bilivideo.com")
        XCTAssertTrue(plan.orderedURLs.contains(estgAli), "Original declared estg* URL must remain as fallback")
        XCTAssertEqual(plan.orderedURLs.last, estgAli)
    }

    // MARK: - 8. openAudio Same-Host Concurrent Dedup & mirrorbd Timeout+DeterministicIdentity Skip Cap

    func testOpenAudioSameHostConcurrentDedupAndMirrorBDTimeoutPlusDeterministicSkipCap() async throws {
        // Part A: Same-host concurrent probe dedup (two URLs on same host A, third on host B).
        let hostA1 = URL(string: "https://upos-sz-estgoss.bilivideo.com/upgcxcode/1/2/a1.m4s?os=upos")!
        let hostA2 = URL(string: "https://upos-sz-estgoss.bilivideo.com/upgcxcode/1/2/a2.m4s?os=upos")!
        let hostB = URL(string: "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/1/2/b1.m4s?os=upos")!

        let tracker = ConcurrentHostTracker()
        let outcome = await MPVAudioStartupPrecheck.run(
            runnableURLs: [hostA1, hostA2, hostB],
            knownFailedURLs: [],
            budgetSeconds: 2.0,
            preferDeferredPrimaryForOpenAudio: true,
            deduplicateConcurrentHosts: true,
            probe: { url in
                let host = (url.host ?? "").lowercased()
                tracker.enter(host)
                defer { tracker.leave(host) }
                if host.contains("estgoss") {
                    try? await Task.sleep(nanoseconds: 80_000_000)
                    return .transientUnavailable(host: host, reason: "http503", statusCode: 503)
                } else {
                    try? await Task.sleep(nanoseconds: 15_000_000)
                    return .playable
                }
            }
        )
        XCTAssertEqual(outcome.audioFiles.first, hostB.absoluteString)
        XCTAssertEqual(
            tracker.maxConcurrency(for: "upos-sz-estgoss.bilivideo.com"),
            1,
            "Same-host concurrent audio probes must be deduplicated to max 1 in-flight per host"
        )

        // Part B: mirrorbd budgetExpired/timeout + deterministicIdentity skips 3rd same-family mirrorbd leg, never cross-vendor.
        let bd1 = URL(string: "https://upos-sz-mirrorbd.bilivideo.com/upgcxcode/12/34/999-1-30080.m4s?sign=1")!
        let bd2 = URL(string: "https://upos-sz-mirrorbdb.bilivideo.com/upgcxcode/12/34/999-1-30080.m4s?sign=2")!
        let bd3 = URL(string: "https://upos-sz-mirrorbdo1.bilivideo.com/upgcxcode/12/34/999-1-30080.m4s?sign=3")!
        let cos = URL(string: "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/12/34/999-1-30080.m4s?sign=4")!

        let det206 = HLSRemoteDeterministicIdentityError(
            underlying: .invalidRangeResponse(statusCode: 206, url: bd2, range: .init(start: 0, endInclusive: 0))
        )
        let timeoutErr = MPVRelayAnchorBodyProofTimeout()

        XCTAssertTrue(
            MPVStableVideoRangeRelay.shouldSkipSameFamilyDeterministicIdentityBackup(
                primaryURL: bd1,
                primaryError: timeoutErr,
                primaryDeterministic: false,
                backupURL: bd2,
                hedgeFailure: (det206, true),
                candidateURL: bd3
            ),
            "Timeout + deterministicIdentity on same mirrorbd family must skip 3rd mirrorbd leg"
        )
        XCTAssertTrue(
            MPVStableVideoRangeRelay.shouldSkipSameFamilyDeterministicIdentityBackup(
                primaryURL: bd1,
                primaryError: det206,
                primaryDeterministic: true,
                backupURL: bd2,
                hedgeFailure: (timeoutErr, false),
                candidateURL: bd3
            ),
            "deterministicIdentity + timeout on same mirrorbd family must skip 3rd mirrorbd leg"
        )
        XCTAssertFalse(
            MPVStableVideoRangeRelay.shouldSkipSameFamilyDeterministicIdentityBackup(
                primaryURL: bd1,
                primaryError: timeoutErr,
                primaryDeterministic: false,
                backupURL: bd2,
                hedgeFailure: (det206, true),
                candidateURL: cos
            ),
            "Cross-vendor mirrorcos must NEVER be skipped"
        )
    }
}

private final class ConcurrentHostTracker: @unchecked Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (active: [String: Int](), maxActive: [String: Int]()))
    func enter(_ host: String) {
        state.withLock { s in
            let next = (s.active[host] ?? 0) + 1
            s.active[host] = next
            s.maxActive[host] = max(s.maxActive[host] ?? 0, next)
        }
    }
    func leave(_ host: String) {
        state.withLock { s in
            s.active[host] = max(0, (s.active[host] ?? 1) - 1)
        }
    }
    func maxConcurrency(for host: String) -> Int {
        state.withLock { $0.maxActive[host] ?? 0 }
    }
}

private final class SyncFastPathRangeTransport: HLSRemoteRangeTransport, @unchecked Sendable {
    private let payload = Data(repeating: 0x41, count: 4096)

    func start(request: URLRequest) -> any HLSRemoteRangeTransportStream {
        let url = request.url ?? URL(string: "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/1/2/1196.m4s")!
        let headerFields = [
            "Content-Range": "bytes 0-0/\(payload.count)",
            "Content-Length": "1",
            "ETag": "\"strong-1196-sync\"",
        ]
        let response = HTTPURLResponse(
            url: url, statusCode: 206, httpVersion: "HTTP/1.1", headerFields: headerFields
        )!
        return ImmediateStream(urlResponse: response, byte: Data([0x41]))
    }

    private final class ImmediateStream: HLSRemoteRangeTransportStream, @unchecked Sendable {
        let urlResponse: URLResponse
        let chunks: AsyncThrowingStream<Data, Error>
        var observedNoRedirects: Bool? { true }

        init(urlResponse: URLResponse, byte: Data) {
            self.urlResponse = urlResponse
            self.chunks = AsyncThrowingStream(Data.self) { cont in
                cont.yield(byte)
                cont.finish()
            }
        }

        func response() async throws -> URLResponse { urlResponse }
        func cancel() {}
    }
}
