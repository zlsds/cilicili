import AVFoundation
import Foundation
import UIKit
import XCTest
import os

@testable import bili

@MainActor
final class Build1197RegressionTests: XCTestCase {

    // MARK: - 1. ScenePhase.active before didBecomeActive foreground surface restore & watchdog

    func testScenePhaseActiveBeforeDidBecomeActiveRestoresSuspendedSurfaceAndArmsWatchdog() {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        defer { coordinator.stopActivePlayback() }

        let engine = PlayerLifecycleEngineSpy(isPlaying: true)
        engine.hasMedia = true
        engine.snapshotTime = 42
        engine.videoOutputRefreshResult = false
        engine.pausedPlaybackWarmResult = false
        engine.playerItemRecoveryResult = 42

        let player = PlayerStateViewModel(
            videoURL: URL(string: "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/1/2/1197-1-30080.m4s"),
            audioURL: nil,
            title: "切应用回前台黑屏修复测试",
            referer: "https://www.bilibili.com",
            durationHint: 200,
            engine: engine
        )
        player.debugApplicationStateOverride = .active
        let surface = VideoSurfaceContainerView(frame: CGRect(x: 0, y: 0, width: 390, height: 220))
        player.attachSurface(surface, prefersNativePlaybackControls: false)
        coordinator.activate(player)
        player.setBackgroundPlaybackEnabled(false)
        player.setPlaybackIntent(true)
        engine.onFirstFrame?(42)
        defer { player.stop() }

        // Background pause with backgroundPlaybackEnabled == false suspends video surface (vid="no").
        player.debugApplicationStateOverride = .background
        XCTAssertTrue(player.pauseForAppBackground())
        engine.isVideoSurfaceSuspendedForBackgroundPlayback = true

        // ScenePhase.active arrives BEFORE UIApplication.didBecomeActiveNotification.
        player.debugApplicationStateOverride = .active
        let restoreBefore = engine.restoreVideoSurfaceCallCount
        player.restoreVideoSurfaceForAppForegroundIfNeeded()
        XCTAssertEqual(
            engine.restoreVideoSurfaceCallCount,
            restoreBefore + 1,
            "restoreVideoSurfaceForAppForegroundIfNeeded must restore suspended video surface even when !continuesPlaybackInBackground"
        )
        XCTAssertFalse(engine.isVideoSurfaceSuspendedForBackgroundPlayback)

        // Simulate suspended surface still pending when entering prepareStoppedPlaybackAfterAppBackgroundIfNeeded
        // with MPV-like warmPausedPlaybackForRecovery() == false and refreshVideoOutput == false.
        engine.isVideoSurfaceSuspendedForBackgroundPlayback = true
        let restoreBeforePrepare = engine.restoreVideoSurfaceCallCount
        XCTAssertTrue(player.prepareStoppedPlaybackAfterAppBackgroundIfNeeded())
        XCTAssertEqual(
            engine.restoreVideoSurfaceCallCount,
            restoreBeforePrepare + 1,
            "prepareStoppedPlaybackAfterAppBackgroundIfNeeded must restore any still-suspended surface before recovery"
        )
        XCTAssertTrue(
            player.debugHasPausedAppBackgroundSurfaceRecoveryWatchdog,
            "Fallback path in prepareStoppedPlaybackAfterAppBackgroundIfNeeded must still arm the paused-surface recovery watchdog"
        )

        // Paused-frame redraw seek guard must NEVER run while an accepted or pending local audio route exists.
        XCTAssertTrue(MPVPlayerRenderingEngine.canRunPausedFrameRedrawSeek(
            isMPVPaused: true, hasAcceptedLocalAudio: false, hasPendingExperimentalAudioAttach: false))
        XCTAssertFalse(MPVPlayerRenderingEngine.canRunPausedFrameRedrawSeek(
            isMPVPaused: false, hasAcceptedLocalAudio: false, hasPendingExperimentalAudioAttach: false))
        XCTAssertFalse(MPVPlayerRenderingEngine.canRunPausedFrameRedrawSeek(
            isMPVPaused: true, hasAcceptedLocalAudio: true, hasPendingExperimentalAudioAttach: false))
        XCTAssertFalse(MPVPlayerRenderingEngine.canRunPausedFrameRedrawSeek(
            isMPVPaused: true, hasAcceptedLocalAudio: false, hasPendingExperimentalAudioAttach: true))
    }

    // MARK: - 2. videoRangeRelay.isClosed + lastFailureReason == nil + referencePlaybackContext does NOT silently return

    func testClosedVideoRangeRelayWithReferenceContextAndNilFailureReasonDoesNotSilentlyReturn() async throws {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        defer { coordinator.stopActivePlayback() }

        let namespace = "cc.bili.tests.build1197.relay.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: namespace))
        defer { defaults.removePersistentDomain(forName: namespace) }
        defaults.set(true, forKey: CiliPrivacyStorage.incognito)
        defaults.set(VideoCodecPreference.forceH264.rawValue, forKey: VideoCodecPreference.storageKey)
        let library = LibraryStore(userDefaults: defaults)
        library.setVideoCodecPreference(.forceH264)
        library.setPreferredVideoQuality(80)
        library.setPlaybackEnginePreference(.mpv)
        let account = SessionStore(keychain: .inMemory(service: namespace))
        try account.saveLoginCookies(["DedeUserID": "310011", "SESSDATA": "fixture", "bili_jct": "fixture-csrf"])

        let previousFlag = UserDefaults.standard.object(forKey: MacReferencePlaybackMode.enabledKey)
        UserDefaults.standard.set(true, forKey: MacReferencePlaybackMode.enabledKey)
        defer {
            if let previousFlag {
                UserDefaults.standard.set(previousFlag, forKey: MacReferencePlaybackMode.enabledKey)
            } else {
                UserDefaults.standard.removeObject(forKey: MacReferencePlaybackMode.enabledKey)
            }
        }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [Build1197ReferenceURLProtocol.self]
        let api = BiliAPIClient(
            session: URLSession(configuration: sessionConfig),
            sessionStore: account,
            libraryStore: library,
            homeRecommendDiagnosticsStore: .shared
        )
        let refCoordinator = MobileMacReferenceCoordinator(api: api, transportConfiguration: sessionConfig)
        api.macReferenceCoordinator = refCoordinator
        let seed = VideoItem(
            bvid: "BV17x411w7KC", aid: 170001, title: "1197 relay fixture",
            pic: nil, desc: nil, duration: 120, pubdate: nil, owner: nil, stat: nil,
            cid: 111, pages: nil, dimension: nil
        )
        let pending = try refCoordinator.beginCard(video: seed)
        let receipt = try await pending.resolve()
        let plan = try XCTUnwrap(receipt.take(bvid: "BV17x411w7KC", cid: 111))
        let authority = receipt.referenceOwnerAuthority
        let context = try XCTUnwrap(ReferencePlaybackContext(
            receipt: receipt,
            plan: plan,
            securityOwner: { authority.isLive }
        ))

        let session = PlaybackAudioSession(deactivate: { true }, activate: { true })
        let mpvEngine = MPVPlayerRenderingEngine(audioSession: session)
        let variant = plan.variant
        let player = PlayerStateViewModel(
            videoURL: variant.videoURL,
            audioURL: variant.audioURL,
            videoStream: variant.videoStream,
            audioStream: variant.audioStream,
            title: "1197 videoRangeRelay 静默死锁回归",
            referer: "https://www.bilibili.com/",
            durationHint: 120,
            metricsID: "BV17x411w7KC",
            engine: mpvEngine
        )
        player.debugApplicationStateOverride = .active
        let surface = VideoSurfaceContainerView(frame: CGRect(x: 0, y: 0, width: 390, height: 220))
        player.attachSurface(surface, prefersNativePlaybackControls: false)
        coordinator.activate(player)
        XCTAssertTrue(context.bind(ownerID: player.referencePlaybackOwnerID))
        player.referencePlaybackContext = context
        defer { player.stop() }

        // Simulate active MPV media whose local videoRangeRelay closed without a classified failure reason.
        mpvEngine.debugConfigurePresentationPlaybackState(
            isStopped: false,
            hasFileLoaded: true,
            wantsPlayback: true,
            isMPVPaused: false,
            isPausedForCache: false,
            isCoreIdle: false,
            isEOFReached: false,
            didReportFirstFrame: true
        )
        mpvEngine.debugSimulatedClosedVideoRangeRelay = true
        XCTAssertTrue(mpvEngine.needsMediaRecovery)
        XCTAssertTrue(mpvEngine.hasClosedLocalVideoRangeRelayWithoutFailure)
        XCTAssertNil(mpvEngine.lastFailureReason)

        // Calling rebuildMediaAfterPlaybackInterruption must NOT silently return:
        // it must enter recovering / buffering and schedule real media recovery.
        player.debugTriggerRebuildMediaAfterPlaybackInterruption()
        XCTAssertTrue(
            player.isBuffering || player.playbackPhase == .recovering || player.errorMessage != nil,
            "Closed videoRangeRelay with referencePlaybackContext and nil lastFailureReason must initiate recovery, not silently return"
        )
    }

    // MARK: - 3. Unexpected MPV_EVENT_END_FILE does not leave isPlaying == true

    func testUnexpectedMPVEndFileDoesNotLeaveIsPlayingTrue() {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        defer { coordinator.stopActivePlayback() }

        let session = PlaybackAudioSession(deactivate: { true }, activate: { true })
        let engine = MPVPlayerRenderingEngine(audioSession: session)
        let player = PlayerStateViewModel(
            videoURL: URL(string: "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/1/2/1197-end.m4s"),
            audioURL: nil,
            title: "1197 异常 END_FILE 测试",
            referer: "https://www.bilibili.com/",
            durationHint: 120,
            metricsID: "BV1197ENDFILE",
            engine: engine
        )
        player.debugApplicationStateOverride = .active
        let surface = VideoSurfaceContainerView(frame: CGRect(x: 0, y: 0, width: 390, height: 220))
        player.attachSurface(surface, prefersNativePlaybackControls: false)
        coordinator.activate(player)
        defer { player.stop() }

        engine.debugConfigurePresentationPlaybackState(
            isStopped: false,
            hasFileLoaded: true,
            wantsPlayback: true,
            isMPVPaused: false,
            isPausedForCache: false,
            isCoreIdle: false,
            isEOFReached: false,
            didReportFirstFrame: true
        )
        player.setPlaybackIntent(true)
        engine.onFirstFrame?(10)
        player.debugRefreshPlaybackState()
        XCTAssertTrue(player.isPlaying)

        // Fire unexpected MPV_EVENT_END_FILE (reasonCode=2 -> MPV_END_FILE_REASON_STOP) on active generation.
        engine.debugTriggerRuntimeEvents([.endFileUnexpected(reasonCode: 2, errorCode: 0)])

        XCTAssertTrue(engine.needsMediaRecovery)
        XCTAssertNotNil(engine.lastFailureReason)
        XCTAssertNotNil(engine.playbackErrorMessage)
        XCTAssertFalse(engine.snapshot(durationHint: 120).isPlaying)
        player.debugRefreshPlaybackState()
        XCTAssertFalse(player.isPlaying, "Unexpected MPV_EVENT_END_FILE must clear isPlaying so danmaku stops scrolling")
        XCTAssertEqual(MPVPlayerRenderingEngine.endFileReasonLabel(2), "stop")
        XCTAssertEqual(MPVPlayerRenderingEngine.endFileReasonLabel(3), "quit")
        XCTAssertEqual(MPVPlayerRenderingEngine.endFileReasonLabel(5), "redirect")
    }

    // MARK: - 4. Dead/stalled presented playback flips isPlaying = false after grace

    func testDeadStalledPresentedPlaybackFlipsIsPlayingFalseAfterGraceToPauseDanmaku() {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        defer { coordinator.stopActivePlayback() }

        let engine = PlayerLifecycleEngineSpy(isPlaying: false)
        engine.hasMedia = true
        engine.snapshotTime = 25
        let player = PlayerStateViewModel(
            videoURL: URL(string: "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/1/2/1197-stall.m4s"),
            audioURL: nil,
            title: "1197 死播放器停弹幕测试",
            referer: "https://www.bilibili.com/",
            durationHint: 120,
            engine: engine
        )
        player.debugApplicationStateOverride = .active
        let surface = VideoSurfaceContainerView(frame: CGRect(x: 0, y: 0, width: 390, height: 220))
        player.attachSurface(surface, prefersNativePlaybackControls: false)
        coordinator.activate(player)
        defer { player.stop() }

        var fakeClock: CFTimeInterval = 100.0
        player.debugPresentedPlaybackStallClockOverride = { fakeClock }

        // Before hasPresentedPlayback: startup transition must remain unaffected even past 0.8s.
        player.setPlaybackIntent(true)
        engine.pause()
        player.setPlaybackIntent(true)
        // Prevent refreshPlaybackState's auto-play call from flipping engine.isPlaying to true by simulating dead engine.
        player.debugApplicationStateOverride = .inactive
        player.debugRefreshPlaybackState()
        XCTAssertTrue(player.isPlaying)
        fakeClock = 102.0
        player.debugRefreshPlaybackState()
        XCTAssertTrue(player.isPlaying, "Pre-first-frame startup must not be affected by post-presentation stall grace")

        // Present first frame, then simulate engine stalling/dying (!snapshot.isPlaying while wantsAutoplay == true).
        engine.onFirstFrame?(25)
        fakeClock = 200.0
        player.debugRefreshPlaybackState()
        XCTAssertTrue(player.isPlaying, "Brief stall start (0s) must keep isPlaying true during grace")

        fakeClock = 200.4
        player.debugRefreshPlaybackState()
        XCTAssertTrue(player.isPlaying, "Sub-grace stall (0.4s < 0.8s) must not flicker isPlaying")

        fakeClock = 200.85
        player.debugRefreshPlaybackState()
        XCTAssertFalse(player.isPlaying, "Sustained dead/stalled playback (>= 0.8s) must flip isPlaying=false so danmaku pauses")
        XCTAssertTrue(player.isBuffering, "Sustained dead/stalled playback must mark isBuffering=true")

        // Once engine resumes playing, isPlaying immediately recovers.
        engine.play()
        fakeClock = 201.0
        player.debugRefreshPlaybackState()
        XCTAssertTrue(player.isPlaying)
    }

    // MARK: - 5. refreshLiveCDNProbeAfterPresentation / SharedProbeURLSessionLease cancellation safety

    func testSharedProbeURLSessionLeaseAndRecommendedSnapshotCancellationSafety() async throws {
        // Invalidating lease before read must throw CancellationError cleanly and never invoke URLSession.bytes(for:).
        let session = SharedPlaybackTransport.makePlaybackCDNProbeSession(speedTest: true)
        let lease = SharedProbeURLSessionLease(session: session)
        lease.invalidate()

        let request = URLRequest(url: URL(string: "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/1/2/1197.m4s")!)
        do {
            _ = try await lease.read(request, limit: 1)
            XCTFail("Expected CancellationError when reading from an invalidated SharedProbeURLSessionLease")
        } catch is CancellationError {
            // Expected — no NSInvalidArgumentException crash!
        } catch {
            XCTFail("Unexpected error type from invalidated lease: \(error)")
        }

        // Rapid concurrent start + cancel storm through PlaybackCDNProbeService.recommendedSnapshot
        // with a slow prefixReader bound to an ephemeral SharedProbeURLSessionLease must never crash.
        let probeURL = URL(string: "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/1/2/1197-cancel.m4s?os=upos")!
        for _ in 0..<12 {
            let probeTask = Task(priority: .utility) {
                let iterLease = SharedProbeURLSessionLease(
                    session: SharedPlaybackTransport.makePlaybackCDNProbeSession(speedTest: true))
                defer { iterLease.invalidate() }
                _ = await PlaybackCDNProbeService.$prefixReader.withValue({ req, count, bare in
                    try await Task.sleep(nanoseconds: 50_000_000)
                    try Task.checkCancellation()
                    return try await iterLease.read(req, limit: count, smallBareHostLimit: bare)
                }) {
                    await PlaybackCDNProbeService.recommendedSnapshot(
                        addressFamilyPreference: .automatic,
                        playbackURLs: [probeURL],
                        scope: .all,
                        depth: .latencyOnly,
                        networkServiceType: .background
                    )
                }
            }
            try await Task.sleep(nanoseconds: 5_000_000)
            probeTask.cancel()
            await probeTask.value
        }
    }

    // MARK: - 6. AVAudioSession.mediaServicesWereReset active video recovery & audioBufferOption = "0.2"

    func testActiveVideoMediaServicesResetTriggersRecoveryAndAudioBufferRestoredTo02() async throws {
        XCTAssertEqual(MPVPlayerRenderingEngine.audioBufferOption, "0.2")
        XCTAssertEqual(MPVPlayerRenderingEngine.audioBufferOption(for: [.builtInSpeaker]), "0.2")
        XCTAssertEqual(MPVPlayerRenderingEngine.audioBufferOption(for: [.bluetoothA2DP]), "0.2")

        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        defer { coordinator.stopActivePlayback() }

        let engine = PlayerLifecycleEngineSpy(isPlaying: true)
        engine.hasMedia = true
        engine.snapshotTime = 30
        let player = PlayerStateViewModel(
            videoURL: URL(string: "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/1/2/1197-reset.m4s"),
            audioURL: nil,
            title: "1197 mediaServicesWereReset 恢复测试",
            referer: "https://www.bilibili.com/",
            durationHint: 120,
            engine: engine
        )
        player.debugApplicationStateOverride = .active
        let surface = VideoSurfaceContainerView(frame: CGRect(x: 0, y: 0, width: 390, height: 220))
        player.attachSurface(surface, prefersNativePlaybackControls: false)
        coordinator.activate(player)
        player.setPlaybackIntent(true)
        engine.onFirstFrame?(30)
        defer { player.stop() }

        let prepareBefore = engine.prepareCallCount
        player.debugHandleAudioMediaServicesResetForTests()
        for _ in 0..<40 where engine.prepareCallCount == prepareBefore {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertGreaterThan(
            engine.prepareCallCount,
            prepareBefore,
            "Active playing video player must rebuild media on AVAudioSession.mediaServicesWereReset instead of staying silent"
        )
    }
}

private final class Build1197ReferenceURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url?.path ?? ""
        let body: String
        if path == "/x/web-interface/view" {
            body = #"{"code":0,"data":{"bvid":"BV17x411w7KC","aid":170001,"title":"1197 relay fixture","cid":111,"pages":[{"cid":111,"page":1,"part":"P1","duration":120}]}}"#
        } else if path == "/x/web-interface/nav" {
            body = #"{"code":0,"data":{"wbi_img":{"img_url":"https://i0.hdslb.com/bfs/wbi/7cd084941338484aae1ad9425b84077c.png","sub_url":"https://i0.hdslb.com/bfs/wbi/4932caff0ff746eab6f01bf08b70ac45.png"}}}"#
        } else if path.contains("/wbi/playurl") {
            body = #"{"code":0,"data":{"quality":80,"accept_quality":[80],"dash":{"video":[{"id":80,"baseUrl":"https://upos-sz-mirrorcos.bilivideo.com/v.m4s?deadline=1999999999","bandwidth":2200000,"codecs":"avc1.640028","codecid":7,"width":1920,"height":1080,"frameRate":"30"}],"audio":[{"id":30280,"baseUrl":"https://upos-sz-mirrorcos.bilivideo.com/a.m4s?deadline=1999999999","bandwidth":128000,"codecs":"mp4a.40.2"}]}}}"#
        } else {
            body = #"{"code":-404,"message":"not found"}"#
        }
        guard let url = request.url,
              let response = HTTPURLResponse(
                  url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                  headerFields: ["Content-Type": "application/json"]
              )
        else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
