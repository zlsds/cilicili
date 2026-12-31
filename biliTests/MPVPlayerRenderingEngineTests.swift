import AVFoundation
import os
import QuartzCore
import UIKit
import XCTest

@testable import bili

final class MPVPlayerRenderingEngineTests: XCTestCase {
    func testReferenceQueueRouteRetirementWinsBetweenFullValidationAndOneShotClaim() async throws {
        let authority=SharedReferenceOwnerAuthority(id:UUID())
        let validated=DispatchSemaphore(value:0),resume=DispatchSemaphore(value:0)
        let permit=SharedReferenceNativeQueuePermit(ownerID:UUID(),generation:1,routeAuthority:authority,validate:{
            // A full witness read observed the owner alive, but the user's
            // route is retired before native queue state transitions to issued.
            let old=authority.isLive;validated.signal();_ = resume.wait(timeout:.now()+3);return old
        })
        let claim=Task.detached{permit.claim(generation:1)}
        let observed=await Task.detached{validated.wait(timeout:.now()+3) == .success}.value
        XCTAssertTrue(observed)
        authority.retire();resume.signal()
        let issued=await claim.value
        XCTAssertFalse(issued);XCTAssertFalse(permit.wasIssued)
        let next=SharedReferenceOwnerAuthority(id:UUID())
        let valid=SharedReferenceNativeQueuePermit(ownerID:UUID(),generation:1,routeAuthority:next,validate:{next.isLive})
        XCTAssertTrue(valid.claim(generation:1));XCTAssertTrue(valid.wasIssued)
        next.retire();XCTAssertFalse(valid.claim(generation:1))
    }
    @MainActor func testAdmittedBackupAudioPreferenceSurvivesResumeAndMatchesSharedMacPlanner() throws {
        let primary = try XCTUnwrap(URL(string: "https://upos-sz-mirrorbd.bilivideo.com/upgcxcode/audio.m4s"))
        let backup = try XCTUnwrap(URL(string: "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/audio.m4s"))
        let video = try XCTUnwrap(URL(string: "https://upos-sz-mirrorbd.bilivideo.com/upgcxcode/video.m4s"))
        let audio = DASHStream(id: 30280, url: primary, backupURLs: [backup], bandwidth: 128000, codecs: "mp4a.40.2")
        let scope = PlaybackCDNRouteHealthScope(networkClass: "wifi", networkGeneration: 999)
        func makeSource(_ preference: Bool) -> PlayerStreamSource {
            PlayerStreamSource(metricsID: "audio-preference-test", videoURL: video, audioURL: primary,
                videoStream: nil, audioStream: audio, alternateVideoRenditions: [],
                referer: "", httpHeaders: [:], title: "Fixture", durationHint: 120,
                isLiveStream: false, isLiveHLS: false, liveHLSFormat: nil, resumeTime: 0,
                dynamicRange: .sdr, cdnPreference: .automatic, advertisedAudio: [audio],
                prefersBackupAudioURL: preference)
        }
        func plan(_ preference: Bool, failedHosts: Set<String> = []) -> MPVDeclaredAudioCandidatePlanner.Plan {
            MPVDeclaredAudioCandidatePlanner.plan(selectedStream: audio, selectedURL: primary,
                advertised: [audio], isAutomaticSelection: true, scope: scope,
                knownFailedHosts: failedHosts, preferredHealthyVideoHost: video.host,
                prefersBackupAudioURL: preference, healthSummary: { host, _ in .empty(host: host) },
                isCellularNetwork: false, excludeBiliMCDN: true, regionalPreference: .automatic)
        }
        var ownerSetting = true
        let admitted = makeSource(ownerSetting)
        ownerSetting = false
        let next = makeSource(ownerSetting)
        for (source, expected) in [(admitted, true), (next, false)] {
            let resumed = source.withResumeTime(30)
            XCTAssertEqual(source.prefersBackupAudioURL, expected)
            XCTAssertEqual(resumed.prefersBackupAudioURL, expected)
            XCTAssertEqual(resumed.resumeTime, 30)
            // Same captured flag used by native mobile and Mac: no special route search.
            XCTAssertEqual(plan(resumed.prefersBackupAudioURL), plan(expected))
            XCTAssertEqual(plan(resumed.prefersBackupAudioURL).runnableURLs,
                expected ? [backup, primary] : [primary, backup])
            XCTAssertEqual(plan(resumed.prefersBackupAudioURL, failedHosts: [backup.host!]).runnableURLs, [primary])
            XCTAssertEqual(plan(resumed.prefersBackupAudioURL, failedHosts: [backup.host!]).knownFailedURLs, [backup])
        }
        XCTAssertFalse(admitted.withDirectExternalStream(url: video, isLive: false).prefersBackupAudioURL)
    }

    #if DEBUG && canImport(Libmpv)
    @MainActor func testAcceptedLocalAudioSeekRetirementHandsOffIntentOrFailsWhenUnclaimed() {
        let cases: [(Bool?, Bool)] = [(true, false), (true, true), (false, false), (nil, false)]
        for (hostAccepts, refreshPausedFrame) in cases {
            let engine = MPVPlayerRenderingEngine(audioSession: PlaybackAudioSession(deactivate: { true }, activate: { true }))
            let player = PlayerStateViewModel(videoURL: nil, audioURL: nil, title: "Fixture",
                referer: "", engine: engine)
            ActivePlaybackCoordinator.shared.activate(player)
            defer { player.stop() }
            engine.debugPrepareExternalAudioWait(wantsPlayback: true)
            var received: (TimeInterval, Bool)?
            var failures: [String?] = []
            engine.onPlaybackStateChange = { state in
                if case let .failed(message) = state { failures.append(message) }
            }
            if let hostAccepts {
                player.onAcceptedLocalAudioSeekRetired = { target, shouldPlay in
                    received = (target, shouldPlay)
                    return hostAccepts
                }
            }
            engine.debugTriggerRuntimeEvents([.acceptedLocalAudioSeekRetired(
                target: 20.71, rawURL: "https://upos-sz-mirrorcos.bilivideo.com/audio.m4s",
                isRefreshPausedFrame: refreshPausedFrame)])
            if hostAccepts != nil {
                XCTAssertEqual(received?.0, 20.71)
                XCTAssertEqual(received?.1, !refreshPausedFrame)
            } else {
                XCTAssertNil(received)
            }
            if hostAccepts == true {
                XCTAssertTrue(failures.isEmpty)
                XCTAssertNil(engine.playbackErrorMessage)
            } else {
                XCTAssertEqual(failures, [DASHAudioRecovery.exhausted])
                XCTAssertEqual(engine.lastFailureReason?.category, .externalAudioExhausted)
            }
        }
    }

    @MainActor func testMPVBoundedActivationRetryCoalescesPlayAndRespectsOwnerPauseAndRouteLoss() async throws {
        enum Intervention: CaseIterable { case none, pause, routeLoss, interruption, ownerLost }
        for intervention in Intervention.allCases {
            var activationCount = 0
            let session = PlaybackAudioSession(deactivate: { true }, activate: {
                activationCount += 1
                return activationCount > 1
            })
            let engine = MPVPlayerRenderingEngine(audioSession: session)
            // No source/media URL, runtime load, or network. Existing debug
            // fixture admits the production engine's audio readiness path.
            let player = PlayerStateViewModel(videoURL:nil,audioURL:nil,title:"audio activation owner fixture",
                referer:"https://example.invalid",engine:engine)
            let surface = UIView(frame:CGRect(x:0,y:0,width:320,height:180))
            engine.attachSurface(surface)
            ActivePlaybackCoordinator.shared.activate(player)
            // Observe native control state without involving unrelated VM
            // watchdog/UI recovery loops in this engine-level fixture.
            engine.onPlaybackStateChange = { _ in }
            engine.onPlaybackIntentChange = { _ in }
            defer {
                ActivePlaybackCoordinator.shared.unregister(player)
                player.stop()
                engine.detachSurface(surface)
            }
            engine.debugPrepareExternalAudioWait(wantsPlayback:true)
            XCTAssertTrue(engine.canActivatePlaybackAudio)
            engine.debugConfigureAudioSessionForTest(mayRetry:true)
            XCTAssertEqual(activationCount,1)
            XCTAssertTrue(engine.debugIsBlockedByAudioSessionActivationForTest)
            // Repeated play requests during the 250 ms retry window must join
            // that one attempt instead of launching another system activation.
            engine.play();engine.play();engine.play()
            XCTAssertEqual(activationCount,1)
            switch intervention {
            case .none: break
            case .pause: engine.pause()
            case .routeLoss: session.debugHandleSessionSignalForTest(.outputLost)
            case .interruption: session.debugHandleSessionSignalForTest(.systemInterruption)
            case .ownerLost: ActivePlaybackCoordinator.shared.deactivate(player)
            }
            let deadline=Date().addingTimeInterval(2)
            while engine.debugIsBlockedByAudioSessionActivationForTest, Date()<deadline {
                try await Task.sleep(for:.milliseconds(5))
            }
            XCTAssertFalse(engine.debugIsBlockedByAudioSessionActivationForTest)
            if intervention == .none {
                XCTAssertEqual(activationCount,2)
                XCTAssertTrue(session.isActiveForPlayback)
                engine.play();engine.play()
                XCTAssertEqual(activationCount,2,"Already-active session needs no extra activation")
            } else {
                // Give the real scheduled retry its full grace even when
                // explicit pause synchronously cleared the blocked marker.
                try await Task.sleep(for:.milliseconds(400))
                XCTAssertEqual(activationCount,1,"Retired/interrupted owner must never retry")
                XCTAssertFalse(session.isActiveForPlayback)
                if intervention != .ownerLost { XCTAssertFalse(engine.debugWantsPlaybackForTest) }
            }
        }
    }
    #endif

    func testSurfaceResizeCropFallbackRemainsForUnpatchedOrIdleRenderer() {
        for native in [false, true] {
            for frames in [false, true] {
                XCTAssertEqual(
                    MPVPlayerRenderingEngine.surfaceResizeNeedsLegacyCrop(
                        nativeResizeEvents: native, canRenderOnPlaybackFrame: frames),
                    !(native && frames))
            }
        }
    }

    func testHTTPHeaderBuilderPreservesCookiesWithCommasAndDeduplicatesRefererAndUserAgent() {
        let headers = [
            "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X)",
            "Referer": "https://www.bilibili.com/video/BV1ignored",
            "Cookie": "SESSDATA=abc,123; buvid3=xyz,999; bili_jct=token",
            "Origin": "https://www.bilibili.com",
            "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
            "X-Empty": "   ",
            "X-LineBreak": "val\r\nue",
        ]

        let config = MPVPlayerRenderingEngine.buildHTTPHeaderConfiguration(
            referer: "https://www.bilibili.com/video/BV1test",
            httpHeaders: headers)

        XCTAssertEqual(config.referrer, "https://www.bilibili.com/video/BV1test")
        XCTAssertEqual(config.userAgent, "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X)")
        XCTAssertEqual(
            config.headerFields,
            [
                "Accept: text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
                "Cookie: SESSDATA=abc,123; buvid3=xyz,999; bili_jct=token",
                "Origin: https://www.bilibili.com",
                "X-LineBreak: value",
            ])
        XCTAssertFalse(config.headerFields.contains { $0.lowercased().hasPrefix("referer:") })
        XCTAssertFalse(config.headerFields.contains { $0.lowercased().hasPrefix("user-agent:") })
    }

    func testHTTPHeaderBuilderFallsBackToHeaderRefererWhenExplicitRefererIsEmpty() {
        let config = MPVPlayerRenderingEngine.buildHTTPHeaderConfiguration(
            referer: "   ",
            httpHeaders: [
                "referer": "https://www.bilibili.com/video/BV1fallback",
                "Cookie": "a=1,2",
            ])

        XCTAssertEqual(config.referrer, "https://www.bilibili.com/video/BV1fallback")
        XCTAssertNil(config.userAgent)
        XCTAssertEqual(config.headerFields, ["Cookie: a=1,2"])
    }

    func testVideoGravityMapsToKeepAspectAndPanscan() {
        XCTAssertEqual(
            MPVPlayerRenderingEngine.videoAspectConfiguration(for: .resizeAspect),
            MPVVideoAspectConfiguration(keepAspect: true, panscan: 0.0))
        XCTAssertEqual(
            MPVPlayerRenderingEngine.videoAspectConfiguration(for: .resizeAspectFill),
            MPVVideoAspectConfiguration(keepAspect: true, panscan: 1.0))
        XCTAssertEqual(
            MPVPlayerRenderingEngine.videoAspectConfiguration(for: .resize),
            MPVVideoAspectConfiguration(keepAspect: false, panscan: 0.0))
    }

    @MainActor func testDiagnosticsReportsMPVPipelineAndDecodePath() {
        let videoURL = URL(string: "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/video.m4s")!
        let audioURL = URL(string: "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/audio.m4s")!
        let videoStream = DASHStream(
            id: 120,
            url: videoURL,
            bandwidth: 8_000_000,
            codecs: "hvc1.2.4.L150.B0",
            codecid: 12,
            width: 3840,
            height: 2160,
            frameRate: "60")
        let audioStream = DASHStream(
            id: 30280,
            url: audioURL,
            bandwidth: 192_000,
            codecs: "mp4a.40.2",
            codecid: 0)
        let source = PlayerStreamSource(
            metricsID: "BV1mpvtest",
            videoURL: videoURL,
            audioURL: audioURL,
            videoStream: videoStream,
            audioStream: audioStream,
            alternateVideoRenditions: [],
            referer: "https://www.bilibili.com",
            httpHeaders: [:],
            title: "HDR Test",
            durationHint: 120,
            isLiveStream: false,
            isLiveHLS: false,
            liveHLSFormat: nil,
            resumeTime: 0,
            dynamicRange: .hdr10,
            cdnPreference: .automatic)

        let hardwareDiag = MPVPlayerRenderingEngine.makeDiagnostics(
            source: source,
            hwdecCurrent: "videotoolbox",
            forceHardwareDecode: true)
        XCTAssertEqual(hardwareDiag.engineName, "MPV")
        XCTAssertEqual(hardwareDiag.playbackPipeline, .mpvDirect)
        XCTAssertEqual(hardwareDiag.decodePath, .mpvVideoToolbox)
        XCTAssertEqual(hardwareDiag.codec, "HEVC")
        XCTAssertEqual(hardwareDiag.resolution, "3840x2160")
        XCTAssertEqual(hardwareDiag.dynamicRange, .hdr10)
        XCTAssertTrue(hardwareDiag.isDASH)
        XCTAssertFalse(hardwareDiag.usesLocalHLSBridge)
        XCTAssertEqual(hardwareDiag.sourceVideoHost, "upos-sz-mirrorcos.bilivideo.com")
        XCTAssertEqual(hardwareDiag.sourceAudioHost, "upos-sz-mirrorcos.bilivideo.com")
        XCTAssertTrue(hardwareDiag.hardwareDecodeRequested)

        let softwareDiag = MPVPlayerRenderingEngine.makeDiagnostics(
            source: source,
            hwdecCurrent: "no",
            forceHardwareDecode: false)
        XCTAssertEqual(softwareDiag.decodePath, .mpvSoftware)
        XCTAssertFalse(softwareDiag.hardwareDecodeRequested)

        let copyHardwareDiag = MPVPlayerRenderingEngine.makeDiagnostics(
            source: source,
            hwdecCurrent: "videotoolbox-copy",
            forceHardwareDecode: true)
        XCTAssertEqual(copyHardwareDiag.decodePath, .mpvVideoToolbox)

        var audioOnlySource = source
        audioOnlySource.playbackContentMode = .audioOnly
        let audioOnlyDiag = MPVPlayerRenderingEngine.makeDiagnostics(
            source: audioOnlySource,
            hwdecCurrent: nil,
            forceHardwareDecode: true)
        XCTAssertEqual(audioOnlyDiag.playbackContentMode, .audioOnly)
        XCTAssertEqual(audioOnlyDiag.decodePath, .mpvSoftware)
        XCTAssertEqual(audioOnlyDiag.dynamicRange, .sdr)
        XCTAssertNil(audioOnlyDiag.sourceVideoHost)
        XCTAssertFalse(audioOnlyDiag.hardwareDecodeRequested)
    }

    @MainActor func testEngineCapabilitiesSurfaceAttachmentAndAudioState() {
        let audioSession = PlaybackAudioSession(deactivate: { true }, activate: { true })
        let engine = MPVPlayerRenderingEngine(audioSession: audioSession)

        XCTAssertFalse(engine.usesNativePlaybackControls)
        XCTAssertFalse(engine.supportsPictureInPicture)
        XCTAssertFalse(engine.canHandOffToSystemPictureInPicture)
        XCTAssertFalse(engine.isPictureInPictureActive)
        XCTAssertFalse(engine.prefersLocalHLSWarmup)
        XCTAssertNil(engine.danmakuSyncPlayer)
        XCTAssertFalse(engine.isExternalPlaybackActive)
        XCTAssertNil(engine.pictureInPictureContentSource())
        XCTAssertNil(engine.currentSurfaceSnapshotImage())
        XCTAssertFalse(engine.switchToExternalDirectStream(url: URL(string: "https://example.com/a.mp4")!, headers: [:]))
        XCTAssertFalse(engine.hasMedia)
        XCTAssertEqual(engine.diagnostics.engineName, "MPV")
        XCTAssertEqual(engine.diagnostics.playbackPipeline, .mpvDirect)

        // Attaching a zero-sized surface must not clobber the 320x180 initial safeguard frame.
        let zeroSurface = UIView(frame: .zero)
        engine.attachSurface(zeroSurface)
        XCTAssertEqual(engine.hostView.frame.size, CGSize(width: 320, height: 180))
        XCTAssertNil(engine.currentSurfaceSnapshotImage())

        let surfaceA = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 220))
        let surfaceB = UIView(frame: CGRect(x: 0, y: 0, width: 844, height: 390))

        engine.attachSurface(surfaceA)
        XCTAssertEqual(surfaceA.subviews.count, 1)
        XCTAssertTrue(surfaceA.subviews.first is MPVMetalHostView)
        XCTAssertNil(engine.currentSurfaceSnapshotImage())

        // Detaching an unrelated surface must not remove the attached Metal host view.
        engine.detachSurface(surfaceB)
        XCTAssertEqual(surfaceA.subviews.count, 1)

        // Attaching a new surface moves the host view cleanly.
        engine.attachSurface(surfaceB)
        XCTAssertTrue(surfaceA.subviews.isEmpty)
        XCTAssertEqual(surfaceB.subviews.count, 1)
        XCTAssertEqual(surfaceB.subviews.first?.frame, surfaceB.bounds)

        engine.detachSurface(surfaceB)
        XCTAssertTrue(surfaceB.subviews.isEmpty)

        // Volume/mute state & temporary audio suppression preserve target settings.
        engine.setVolume(1.5)
        XCTAssertEqual(engine.volume, 1.0, accuracy: 0.001)
        engine.setVolume(-0.2)
        XCTAssertEqual(engine.volume, 0.0, accuracy: 0.001)
        engine.setVolume(0.65)
        engine.setMuted(false)
        engine.setTemporaryAudioSuppressed(true)
        XCTAssertEqual(engine.volume, 0.65, accuracy: 0.001)
        XCTAssertFalse(engine.isMuted)
        engine.setTemporaryAudioSuppressed(false)
        XCTAssertEqual(engine.volume, 0.65, accuracy: 0.001)
        XCTAssertFalse(engine.isMuted)

        // Background GPU suspension state toggles cleanly.
        XCTAssertFalse(engine.isVideoSurfaceSuspendedForBackgroundPlayback)
        engine.suspendVideoSurfaceForBackgroundPlayback()
        XCTAssertTrue(engine.isVideoSurfaceSuspendedForBackgroundPlayback)
        engine.restoreVideoSurfaceAfterBackgroundPlayback()
        XCTAssertFalse(engine.isVideoSurfaceSuspendedForBackgroundPlayback)

        engine.stop()
    }

    @MainActor func testFullscreenResizePreservesLastDrawableAspectInBothDirections() {
        let host = MPVMetalHostView(frame: CGRect(x: 0, y: 0, width: 700, height: 394))
        let layer: CAMetalLayer = host.metalLayer
        XCTAssertEqual(layer.contentsGravity, .resizeAspect)
        // Simulate swapchain recreation and quick reversal, not just initial configuration.
        for size in [CGSize(width: 1194, height: 834), CGSize(width: 700, height: 394)] {
            host.bounds.size = size
            host.syncMetalLayerGeometry()
            layer.contentsGravity = .resize
            XCTAssertEqual(layer.contentsGravity, .resizeAspect)
            XCTAssertGreaterThan(layer.drawableSize.width, 1)
        }
        layer.contentsGravity = .center
        XCTAssertEqual(layer.contentsGravity, .center)
    }

    func testMPVMetalLayerRejectsOneByOneAndInvalidDrawableSizes() {
        let metalLayer = MPVMetalLayer()
        let initialValidSize = CGSize(width: 1920, height: 1080)
        metalLayer.drawableSize = initialValidSize
        XCTAssertEqual(metalLayer.drawableSize, initialValidSize)

        let rejectedSizes: [CGSize] = [
            CGSize(width: 0, height: 0),
            CGSize(width: 1, height: 1),
            CGSize(width: 1, height: 1080),
            CGSize(width: 1920, height: 1),
            CGSize(width: -10, height: 720),
            CGSize(width: CGFloat.nan, height: 720),
            CGSize(width: 1280, height: CGFloat.infinity),
        ]
        for rejected in rejectedSizes {
            metalLayer.drawableSize = rejected
            XCTAssertEqual(
                metalLayer.drawableSize,
                initialValidSize,
                "Expected drawableSize \(rejected) to be rejected")
        }

        let updatedValidSize = CGSize(width: 1280, height: 720)
        metalLayer.drawableSize = updatedValidSize
        XCTAssertEqual(metalLayer.drawableSize, updatedValidSize)
    }

    @MainActor func testScaletempo2AndTargetColorspaceHintHDRHandling() {
        XCTAssertEqual(MPVPlayerRenderingEngine.audioFilterOption, "scaletempo2=max-speed=4.0")
        XCTAssertEqual(MPVPlayerRenderingEngine.initialTargetColorspaceHintOption, "yes")

        XCTAssertFalse(MPVPlayerRenderingEngine.shouldEnableExtendedDynamicRange(sigPeak: 1.0))
        XCTAssertFalse(MPVPlayerRenderingEngine.shouldEnableExtendedDynamicRange(sigPeak: 0.0))
        XCTAssertFalse(MPVPlayerRenderingEngine.shouldEnableExtendedDynamicRange(sigPeak: -1.0))
        XCTAssertFalse(MPVPlayerRenderingEngine.shouldEnableExtendedDynamicRange(sigPeak: .nan))
        XCTAssertFalse(MPVPlayerRenderingEngine.shouldEnableExtendedDynamicRange(sigPeak: .infinity))
        XCTAssertTrue(MPVPlayerRenderingEngine.shouldEnableExtendedDynamicRange(sigPeak: 4.926))
        XCTAssertTrue(MPVPlayerRenderingEngine.shouldEnableExtendedDynamicRange(sigPeak: 10.0))
        XCTAssertFalse(MPVPlayerRenderingEngine.shouldEnableExtendedDynamicRange(sigPeak: 10.0, isAudioOnly: true))

        let audioSession = PlaybackAudioSession(deactivate: { true }, activate: { true })
        let engine = MPVPlayerRenderingEngine(audioSession: audioSession)
        engine.applyObservedVideoSigPeak(10.0)
        XCTAssertTrue(engine.hostView.metalLayer.wantsExtendedDynamicRangeContent)
        engine.applyObservedVideoSigPeak(1.0)
        XCTAssertFalse(engine.hostView.metalLayer.wantsExtendedDynamicRangeContent)
        engine.stop()
    }

    @MainActor func testSyncMetalLayerGeometryUpdatesDrawableSizeAndAspectGravity() {
        let hostView = MPVMetalHostView(frame: CGRect(x: 0, y: 0, width: 390, height: 220))
        XCTAssertTrue(hostView.clipsToBounds)
        XCTAssertEqual(hostView.metalLayer.contentsGravity, .resizeAspect)
        XCTAssertEqual(hostView.contentScaleFactor, hostView.metalLayer.contentsScale)

        let scale = hostView.metalLayer.contentsScale
        XCTAssertGreaterThan(scale, 0)
        let initialExpectedSize = CGSize(width: trunc(390 * scale), height: trunc(220 * scale))
        XCTAssertEqual(hostView.metalLayer.drawableSize, initialExpectedSize)
        XCTAssertEqual(hostView.currentDrawablePixelSize, initialExpectedSize)

        var observedSizes: [CGSize] = []
        hostView.onDrawableSizeChanged = { observedSizes.append($0) }

        // Re-syncing with the same geometry must not emit a duplicate resize callback.
        hostView.syncMetalLayerGeometry()
        XCTAssertTrue(observedSizes.isEmpty)

        hostView.frame = CGRect(x: 0, y: 0, width: 844, height: 390)
        hostView.syncMetalLayerGeometry()
        let updatedScale = hostView.metalLayer.contentsScale
        let updatedExpectedSize = CGSize(width: trunc(844 * updatedScale), height: trunc(390 * updatedScale))
        XCTAssertEqual(hostView.contentScaleFactor, updatedScale)
        XCTAssertEqual(hostView.metalLayer.drawableSize, updatedExpectedSize)
        XCTAssertEqual(hostView.currentDrawablePixelSize, updatedExpectedSize)
        XCTAssertEqual(observedSizes, [updatedExpectedSize])

        // Calling sync again without another size change must remain deduplicated.
        hostView.syncMetalLayerGeometry()
        XCTAssertEqual(observedSizes, [updatedExpectedSize])
    }

    func testMPVMetalHostFrameMatchesVideoAspectForAspectFit() {
        let fullscreen = CGRect(x: 0, y: 0, width: 1210, height: 834)
        let fullHD = MPVPlayerRenderingEngine.hostFrame(
            fitting: fullscreen, videoWidth: 1280, videoHeight: 720, gravity: .resizeAspect)
        XCTAssertEqual(fullHD.minX, 0, accuracy: 0.01)
        XCTAssertEqual(fullHD.minY, (834 - 1210 * 9.0 / 16.0) / 2, accuracy: 0.01)
        XCTAssertEqual(fullHD.width, 1210, accuracy: 0.01)
        XCTAssertEqual(fullHD.height, 1210 * 9.0 / 16.0, accuracy: 0.01)
        let inline = CGRect(x: 0, y: 0, width: 799, height: 449)
        let inlineHD = MPVPlayerRenderingEngine.hostFrame(
            fitting: inline, videoWidth: 1280, videoHeight: 720, gravity: .resizeAspect)
        XCTAssertEqual(inlineHD.minX, (799 - 449 * 16.0 / 9.0) / 2, accuracy: 0.01)
        XCTAssertEqual(inlineHD.minY, 0, accuracy: 0.01)
        XCTAssertEqual(inlineHD.width, 449 * 16.0 / 9.0, accuracy: 0.01)
        XCTAssertEqual(inlineHD.height, 449, accuracy: 0.01)
        let fourThree = MPVPlayerRenderingEngine.hostFrame(
            fitting: fullscreen, videoWidth: 1024, videoHeight: 768, gravity: .resizeAspect)
        XCTAssertEqual(fourThree.minX, (1210 - 834 * 4.0 / 3.0) / 2, accuracy: 0.01)
        XCTAssertEqual(fourThree.minY, 0, accuracy: 0.01)
        XCTAssertEqual(fourThree.width, 834 * 4.0 / 3.0, accuracy: 0.01)
        XCTAssertEqual(fourThree.height, 834, accuracy: 0.01)
        XCTAssertEqual(
            MPVPlayerRenderingEngine.hostFrame(
                fitting: fullscreen, videoWidth: 1280, videoHeight: 720, gravity: .resizeAspectFill),
            fullscreen)
        XCTAssertEqual(
            MPVPlayerRenderingEngine.hostFrame(
                fitting: fullscreen, videoWidth: 0, videoHeight: 0, gravity: .resizeAspect),
            fullscreen)
    }

    @MainActor func testVideoSurfaceLayoutLeavesMPVMetalHostFrameToTheEngine() {
        let surface = VideoSurfaceContainerView(frame: CGRect(x: 0, y: 0, width: 1210, height: 834))
        surface.disablesImplicitLayoutAnimations = true
        let mpvHost = MPVMetalHostView(frame: CGRect(x: 0, y: 76.6875, width: 1210, height: 680.625))
        mpvHost.autoresizingMask = []
        let ordinarySubview = UIView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        surface.drawableView.addSubview(ordinarySubview)
        surface.drawableView.addSubview(mpvHost)
        surface.layoutIfNeeded()
        XCTAssertEqual(mpvHost.frame, CGRect(x: 0, y: 76.6875, width: 1210, height: 680.625))
        XCTAssertEqual(ordinarySubview.frame, surface.drawableView.bounds)

        surface.frame = CGRect(x: 0, y: 0, width: 799, height: 449)
        surface.layoutIfNeeded()
        XCTAssertEqual(mpvHost.frame, CGRect(x: 0, y: 76.6875, width: 1210, height: 680.625))
        XCTAssertEqual(ordinarySubview.frame, surface.drawableView.bounds)
    }

    func testSurfaceResizeCropOptionAlternatesOnePixelAndClearsCleanly() {
        XCTAssertEqual(
            MPVPlayerRenderingEngine.surfaceResizeCropOption(
                videoWidth: 1920,
                videoHeight: 1080,
                useAlternateCrop: true),
            "1919x1080+0+0")
        XCTAssertEqual(
            MPVPlayerRenderingEngine.surfaceResizeCropOption(
                videoWidth: 1920,
                videoHeight: 1080,
                useAlternateCrop: false),
            "")
        XCTAssertEqual(
            MPVPlayerRenderingEngine.surfaceResizeCropOption(
                videoWidth: 3840,
                videoHeight: 2160,
                useAlternateCrop: true),
            "3839x2160+0+0")
        XCTAssertEqual(
            MPVPlayerRenderingEngine.surfaceResizeCropOption(
                videoWidth: 2,
                videoHeight: 1080,
                useAlternateCrop: true),
            "")
        XCTAssertEqual(
            MPVPlayerRenderingEngine.surfaceResizeCropOption(
                videoWidth: 1920,
                videoHeight: 2,
                useAlternateCrop: true),
            "")
        XCTAssertEqual(
            MPVPlayerRenderingEngine.surfaceResizeCropOption(
                videoWidth: 0,
                videoHeight: 0,
                useAlternateCrop: true),
            "")
        XCTAssertEqual(
            MPVPlayerRenderingEngine.surfaceResizeCropOption(
                videoWidth: -10,
                videoHeight: 720,
                useAlternateCrop: true),
            "")
    }

    func testMediaHTTPHeaderConfigurationStripsCredentialsForPrimaryAndFallbackHosts() {
        let syntheticHeaders = [
            "User-Agent": "SyntheticAgent/1.0",
            "Accept": "*/*",
            "Accept-Language": "zh-CN,zh;q=0.9",
            "Cookie": "SESSDATA=synthetic_secret_token; bili_jct=synthetic_csrf",
            "Authorization": "Bearer synthetic-bearer-token",
            "X-Custom-Auth": "should-not-forward",
        ]
        let config = MPVPlayerRenderingEngine.mediaHTTPHeaderConfiguration(
            referer: "https://www.bilibili.com/video/BV1synthetic",
            httpHeaders: syntheticHeaders)
        XCTAssertEqual(config.referrer, "https://www.bilibili.com/video/BV1synthetic")
        XCTAssertEqual(config.userAgent, "SyntheticAgent/1.0")
        let lowered = config.headerFields.map { $0.lowercased() }
        XCTAssertFalse(lowered.contains { $0.hasPrefix("cookie:") })
        XCTAssertFalse(lowered.contains { $0.hasPrefix("authorization:") })
        XCTAssertFalse(lowered.contains { $0.hasPrefix("x-custom-auth:") })
        XCTAssertTrue(lowered.contains { $0.hasPrefix("accept:") })
        XCTAssertTrue(lowered.contains { $0.hasPrefix("accept-language:") })
        XCTAssertTrue(lowered.contains { $0.hasPrefix("origin:") })
    }

    #if DEBUG
    func testEarlyRegisteredStartupTapGateIgnoresPreArmAndAcceptsInFlightDrawableOnce() {
        let layer = MPVMetalLayer()
        let owner = ObjectIdentifier(self)
        let attempt = UUID()
        let gate = MPVStartupTapPresentationGate(attempt: attempt)
        let intent = StartupTapIntent(id: UUID(), bvid: "BV17x411w7KC", cid: 111, at: CACurrentMediaTime() - 1.0, source: "macLink")

        let lock = NSLock()
        var claims: [MPVStartupTapPresentationGate.Claim] = []
        layer.setPresentationHandler(slot: .startupTap, owner: owner) { presentedAt in
            let observedAt = CACurrentMediaTime()
            if let claim = gate.evaluatePresentation(presentedAt: presentedAt, observedAt: observedAt) {
                lock.withLock { claims.append(claim) }
            }
        }
        XCTAssertEqual(layer.activePresentationSlotCount, 1)

        // Pre-arm presentations must be ignored immediately without consuming `claimed` or clearing slot.
        let beforeArm = CACurrentMediaTime() - 0.05
        XCTAssertTrue(layer.debugInvokeStartupTapPresentationHandler(presentedTime: beforeArm))
        XCTAssertTrue(layer.debugInvokeStartupTapPresentationHandler(presentedTime: 0))
        XCTAssertFalse(gate.isArmed)
        XCTAssertFalse(gate.isClaimed)
        XCTAssertEqual(lock.withLock { claims.count }, 0)
        XCTAssertEqual(layer.activePresentationSlotCount, 1)

        // Arm the already-registered gate (simulating videoAdvanceMs after nextDrawable already captured the handler).
        let armedAt = CACurrentMediaTime() - 0.015
        XCTAssertTrue(gate.arm(
            intent: intent,
            armedAt: armedAt,
            generation: 1,
            seek: 0,
            runtimeSeekEpoch: 0,
            nativeAt: armedAt - 0.002,
            observationSource: "positionCacheSignal"))
        XCTAssertTrue(gate.isArmed)
        // Second arm attempt is rejected.
        XCTAssertFalse(gate.arm(
            intent: intent,
            armedAt: armedAt + 0.01,
            generation: 1,
            seek: 0,
            runtimeSeekEpoch: 0,
            nativeAt: armedAt,
            observationSource: "positionCacheSignal"))

        // Strict qualification criterion: presentedAt < armedAt MUST be rejected without claiming.
        XCTAssertTrue(layer.debugInvokeStartupTapPresentationHandler(presentedTime: armedAt - 0.002))
        XCTAssertFalse(gate.isClaimed)
        XCTAssertEqual(lock.withLock { claims.count }, 0)

        // In-flight drawable acquired before armedAt whose physical presentation satisfies presentedAt >= armedAt qualifies once.
        let validPresentedAt = armedAt + 0.010
        XCTAssertTrue(layer.debugInvokeStartupTapPresentationHandler(presentedTime: validPresentedAt))
        XCTAssertTrue(gate.isClaimed)
        XCTAssertEqual(lock.withLock { claims.count }, 1)
        XCTAssertEqual(lock.withLock { claims.first?.presentedAt }, validPresentedAt)
        XCTAssertEqual(lock.withLock { claims.first?.context.armedAt }, armedAt)
        XCTAssertEqual(lock.withLock { claims.first?.context.attempt }, attempt)

        // Subsequent presentations cannot claim a second time.
        XCTAssertTrue(layer.debugInvokeStartupTapPresentationHandler(presentedTime: validPresentedAt + 0.002))
        XCTAssertEqual(lock.withLock { claims.count }, 1)

        layer.setPresentationHandler(slot: .startupTap, owner: owner, handler: nil)
        XCTAssertEqual(layer.activePresentationSlotCount, 0)
    }

    func testEarlyRegisteredStartupTapGateInvalidationBlocksSubsequentCallbacks() {
        let layer = MPVMetalLayer()
        let owner = ObjectIdentifier(self)
        let attempt = UUID()
        let gate = MPVStartupTapPresentationGate(attempt: attempt)
        let intent = StartupTapIntent(id: UUID(), bvid: "BV17x411w7KC", cid: 111, at: CACurrentMediaTime() - 1.0, source: "macLink")

        let lock = NSLock()
        var claimCount = 0
        layer.setPresentationHandler(slot: .startupTap, owner: owner) { presentedAt in
            if gate.evaluatePresentation(presentedAt: presentedAt, observedAt: CACurrentMediaTime()) != nil {
                lock.withLock { claimCount += 1 }
            }
        }
        let armedAt = CACurrentMediaTime() - 0.01
        XCTAssertTrue(gate.arm(
            intent: intent,
            armedAt: armedAt,
            generation: 1,
            seek: 0,
            runtimeSeekEpoch: 0,
            nativeAt: armedAt - 0.001,
            observationSource: "positionCacheSignal"))

        // Invalidate gate (e.g. pause / background / stop / navigation) and clear slot.
        gate.invalidate()
        XCTAssertTrue(gate.isInvalidated)
        XCTAssertFalse(gate.isArmed)
        XCTAssertNil(gate.evaluatePresentation(presentedAt: armedAt + 0.005, observedAt: CACurrentMediaTime()))
        XCTAssertTrue(layer.debugInvokeStartupTapPresentationHandler(presentedTime: armedAt + 0.005))
        XCTAssertEqual(lock.withLock { claimCount }, 0)

        layer.setPresentationHandler(slot: .startupTap, owner: owner, handler: nil)
        XCTAssertEqual(layer.activePresentationSlotCount, 0)
        XCTAssertFalse(layer.debugInvokeStartupTapPresentationHandler(presentedTime: armedAt + 0.006))

        // Arming after invalidation is permanently rejected.
        let gate2 = MPVStartupTapPresentationGate(attempt: UUID())
        gate2.invalidate()
        XCTAssertFalse(gate2.arm(
            intent: intent,
            armedAt: armedAt,
            generation: 1,
            seek: 0,
            runtimeSeekEpoch: 0,
            nativeAt: armedAt,
            observationSource: "positionCacheSignal"))
    }

    func testStartupTapPositionSignalUnthrottledAndNativeQualifierDirectGateArm() {
        // Active startup tap window does not throttle back-to-back time-pos signals with 1/30s.
        XCTAssertEqual(MPVStartupTapPositionSignal.minimumSignalInterval, 0)
        let attempt = UUID()
        let t0: CFTimeInterval = 1_000.0
        var signal = MPVStartupTapPositionSignal(attempt: attempt, expiresAt: t0 + 30)
        signal.record(at: t0 + 0.004)
        XCTAssertEqual(signal.claim(now: t0 + 0.004), attempt)
        XCTAssertTrue(signal.acknowledge(attempt))
        signal.record(at: t0 + 0.009) // +5ms (< 33.3ms) must claim immediately during startup window.
        XCTAssertEqual(signal.claim(now: t0 + 0.009), attempt)

        // Native-queue recheck schedule covers the full 170ms iOS startup window (cancelled immediately on arm).
        XCTAssertEqual(
            MPVNativeStartupTapQualifier.recheckDelaysMs,
            [8, 8, 8, 10, 10, 10, 10, 10, 10, 10, 10, 10, 10, 10, 10, 12, 14])
        XCTAssertEqual(MPVNativeStartupTapQualifier.recheckDelaysMs.reduce(0, +), 170)

        // Native qualifier arms MPVStartupTapPresentationGate directly on the exact monotonic nativeAt.
        let intent = StartupTapIntent(id: UUID(), bvid: "BV17x411w7KC", cid: 111, at: t0, source: "macLink")
        let gate = MPVStartupTapPresentationGate(attempt: attempt)
        let context = MPVNativeStartupTapContext(
            intent: intent,
            attempt: attempt,
            generation: 7,
            seek: 0,
            expiresAt: t0 + 30,
            gate: gate)
        var qualifier = MPVNativeStartupTapQualifier()
        qualifier.begin(context)
        XCTAssertTrue(qualifier.isActive)

        // Must not arm while paused, unconfigured, or before playback restart / audio ready.
        XCTAssertNil(qualifier.observe(
            position: 0.0, generation: 7, fileLoaded: true, audioReady: true,
            seekPending: false, seekEpoch: 0, at: t0 + 0.10, source: "nativeTimePos"))
        qualifier.videoReconfigured = true
        qualifier.videoWidth = 1920
        qualifier.videoHeight = 1080
        qualifier.sawPlaybackRestart = true
        qualifier.isPaused = false
        qualifier.isCoreIdle = false
        qualifier.isPausedForCache = false

        // Audio not ready -> still blocked.
        XCTAssertNil(qualifier.observe(
            position: 0.0, generation: 7, fileLoaded: true, audioReady: false,
            seekPending: false, seekEpoch: 0, at: t0 + 0.11, source: "nativeTimePos"))

        // First ready observation seeds baseline without arming.
        XCTAssertNil(qualifier.observe(
            position: 0.0, generation: 7, fileLoaded: true, audioReady: true,
            seekPending: false, seekEpoch: 0, at: t0 + 0.12, source: "nativeRestart"))
        XCTAssertFalse(gate.isArmed)

        // Non-monotonic timestamp is rejected.
        XCTAssertNil(qualifier.observe(
            position: 0.016, generation: 7, fileLoaded: true, audioReady: true,
            seekPending: false, seekEpoch: 0, at: t0 + 0.12, source: "nativePoll"))
        XCTAssertFalse(gate.isArmed)

        // Subsequent strictly advancing position arms gate with exact monotonic nativeAt (never backdated).
        let advanceAt = t0 + 0.128
        let armed = qualifier.observe(
            position: 0.016, generation: 7, fileLoaded: true, audioReady: true,
            seekPending: false, seekEpoch: 0, at: advanceAt, source: "nativePoll")
        XCTAssertEqual(armed?.armedAt, advanceAt)
        XCTAssertEqual(armed?.nativeAt, advanceAt)
        XCTAssertEqual(armed?.observationSource, "nativePoll")
        XCTAssertTrue(gate.isArmed)
        XCTAssertFalse(qualifier.isActive)

        // StartupDrawableQualification.acceptsDrawable contract remains intact.
        XCTAssertNil(gate.evaluatePresentation(presentedAt: advanceAt - 0.001, observedAt: advanceAt + 0.005))
        let claim = gate.evaluatePresentation(presentedAt: advanceAt + 0.008, observedAt: advanceAt + 0.009)
        XCTAssertEqual(claim?.context.armedAt, advanceAt)
        XCTAssertTrue(gate.isClaimed)
    }

    func testNativeStartupTapQualifierRejectsPreRestartSeedAndNonZeroInitialPTSFrame0() {
        let attempt = UUID()
        let t0: CFTimeInterval = 2_000.0
        let intent = StartupTapIntent(id: UUID(), bvid: "BV1rR27zHEbV", cid: 222, at: t0, source: "macLink")
        let gate = MPVStartupTapPresentationGate(attempt: attempt)
        let context = MPVNativeStartupTapContext(
            intent: intent,
            attempt: attempt,
            generation: 3,
            seek: 0,
            expiresAt: t0 + 30,
            gate: gate)
        var qualifier = MPVNativeStartupTapQualifier()
        qualifier.begin(context)

        // Pre-restart / pre-reconfig FILE_LOADED MUST NOT seed baseline (P1-3 guardrail).
        XCTAssertFalse(qualifier.seedBaselineIfNeeded(
            position: 0.0, generation: 3, fileLoaded: true, seekPending: false, seekEpoch: 0))
        qualifier.videoReconfigured = true
        qualifier.videoWidth = 1920
        qualifier.videoHeight = 1080
        XCTAssertFalse(qualifier.seedBaselineIfNeeded(
            position: 0.0, generation: 3, fileLoaded: true, seekPending: false, seekEpoch: 0),
            "Must not seed baseline before sawPlaybackRestart")
        XCTAssertNil(qualifier.qualification.baseline)
        XCTAssertFalse(gate.isArmed)

        // Non-zero initial PTS (0.033s) on PLAYBACK_RESTART seeds baseline without falsely arming on frame 0.
        qualifier.sawPlaybackRestart = true
        qualifier.isPaused = false
        qualifier.isCoreIdle = false
        qualifier.isPausedForCache = false
        XCTAssertNil(qualifier.observe(
            position: 0.033, generation: 3, fileLoaded: true, audioReady: true,
            seekPending: false, seekEpoch: 0, at: t0 + 0.115, source: "nativeRestart"))
        XCTAssertEqual(qualifier.qualification.baseline, 0.033)
        XCTAssertFalse(gate.isArmed)

        // Only a subsequent genuinely advancing frame (> 0.033 + 0.001) arms the gate at real nativeAt.
        let advanceAt = t0 + 0.135
        let armed = qualifier.observe(
            position: 0.066, generation: 3, fileLoaded: true, audioReady: true,
            seekPending: false, seekEpoch: 0, at: advanceAt, source: "nativePoll")
        XCTAssertEqual(armed?.armedAt, advanceAt)
        XCTAssertEqual(armed?.nativeAt, advanceAt)
        XCTAssertEqual(armed?.observationSource, "nativePoll")
        XCTAssertTrue(gate.isArmed)
        XCTAssertFalse(qualifier.isActive)
        XCTAssertNil(gate.evaluatePresentation(presentedAt: advanceAt - 0.001, observedAt: advanceAt + 0.005))
        XCTAssertNotNil(gate.evaluatePresentation(presentedAt: advanceAt + 0.005, observedAt: advanceAt + 0.006))

        // Post-restart baseline seeding (when restart < audioReady) succeeds once videoReconfigured + sawPlaybackRestart.
        let attempt2 = UUID()
        let gate2 = MPVStartupTapPresentationGate(attempt: attempt2)
        var qualifier2 = MPVNativeStartupTapQualifier()
        qualifier2.begin(MPVNativeStartupTapContext(
            intent: intent, attempt: attempt2, generation: 4, seek: 0, expiresAt: t0 + 30, gate: gate2))
        qualifier2.videoReconfigured = true
        qualifier2.videoWidth = 1920
        qualifier2.videoHeight = 1080
        qualifier2.sawPlaybackRestart = true
        XCTAssertFalse(qualifier2.seedBaselineIfNeeded(
            position: 0.0, generation: 4, fileLoaded: true, seekPending: true, seekEpoch: 0))
        XCTAssertFalse(qualifier2.seedBaselineIfNeeded(
            position: 0.0, generation: 4, fileLoaded: true, seekPending: false, seekEpoch: 1))
        XCTAssertTrue(qualifier2.seedBaselineIfNeeded(
            position: 0.0, generation: 4, fileLoaded: true, seekPending: false, seekEpoch: 0))
        XCTAssertFalse(gate2.isArmed)
        qualifier2.isPaused = false
        qualifier2.isCoreIdle = false
        let advanceAt2 = t0 + 0.145
        let armed2 = qualifier2.observe(
            position: 0.033, generation: 4, fileLoaded: true, audioReady: true,
            seekPending: false, seekEpoch: 0, at: advanceAt2, source: "nativePoll")
        XCTAssertEqual(armed2?.armedAt, advanceAt2)
        XCTAssertTrue(gate2.isArmed)
    }

    func testStandbyHandlePolicyWarmthAdoptionStaleTTLAndFailureSafety() {
        // Only warm when active foreground MPV without an active player, active drain, pending standby shutdown, or unit-test host.
        XCTAssertTrue(MPVStandbyHandlePolicy.shouldWarm(
            isAppActive: true, enginePreference: .mpv, isRunningUnitTests: false,
            hasActivePlayer: false, activeDrainCount: 0, pendingStandbyShutdownCount: 0))
        XCTAssertFalse(MPVStandbyHandlePolicy.shouldWarm(
            isAppActive: false, enginePreference: .mpv, isRunningUnitTests: false, hasActivePlayer: false))
        XCTAssertFalse(MPVStandbyHandlePolicy.shouldWarm(
            isAppActive: true, enginePreference: .avPlayer, isRunningUnitTests: false, hasActivePlayer: false))
        XCTAssertFalse(MPVStandbyHandlePolicy.shouldWarm(
            isAppActive: true, enginePreference: .mpv, isRunningUnitTests: true, hasActivePlayer: false))
        XCTAssertFalse(MPVStandbyHandlePolicy.shouldWarm(
            isAppActive: true, enginePreference: .mpv, isRunningUnitTests: false, hasActivePlayer: true))
        XCTAssertFalse(MPVStandbyHandlePolicy.shouldWarm(
            isAppActive: true, enginePreference: .mpv, isRunningUnitTests: false,
            hasActivePlayer: false, activeDrainCount: 1, pendingStandbyShutdownCount: 0),
            "Must never warm concurrently with a draining active player")
        XCTAssertFalse(MPVStandbyHandlePolicy.shouldWarm(
            isAppActive: true, enginePreference: .mpv, isRunningUnitTests: false,
            hasActivePlayer: false, activeDrainCount: 0, pendingStandbyShutdownCount: 1),
            "Must never warm concurrently with a discarding standby handle")

        let cfg = MPVStandbyHandlePolicy.Config(
            forceHardwareDecode: true, displayFPSOverride: "120", prefersConservativePlayback: false)
        let mismatchHW = MPVStandbyHandlePolicy.Config(
            forceHardwareDecode: false, displayFPSOverride: "120", prefersConservativePlayback: false)
        let mismatchFPS = MPVStandbyHandlePolicy.Config(
            forceHardwareDecode: true, displayFPSOverride: "60", prefersConservativePlayback: false)
        let mismatchMem = MPVStandbyHandlePolicy.Config(
            forceHardwareDecode: true, displayFPSOverride: "120", prefersConservativePlayback: true)

        XCTAssertTrue(MPVStandbyHandlePolicy.canAdopt(
            entryConfig: cfg, requestedConfig: cfg, createdAt: 100.0, now: 105.0, didFailInit: false))
        XCTAssertTrue(MPVStandbyHandlePolicy.canAdopt(
            entryConfig: cfg, requestedConfig: cfg, createdAt: 100.0,
            now: 100.0 + MPVStandbyHandlePolicy.maxIdleLifetimeSeconds, didFailInit: false))
        XCTAssertFalse(MPVStandbyHandlePolicy.canAdopt(
            entryConfig: cfg, requestedConfig: cfg, createdAt: 100.0,
            now: 100.0 + MPVStandbyHandlePolicy.maxIdleLifetimeSeconds + 0.1, didFailInit: false))
        XCTAssertFalse(MPVStandbyHandlePolicy.canAdopt(
            entryConfig: cfg, requestedConfig: cfg, createdAt: 100.0, now: 101.0, didFailInit: true))
        XCTAssertFalse(MPVStandbyHandlePolicy.canAdopt(
            entryConfig: cfg, requestedConfig: mismatchHW, createdAt: 100.0, now: 101.0, didFailInit: false))
        XCTAssertFalse(MPVStandbyHandlePolicy.canAdopt(
            entryConfig: cfg, requestedConfig: mismatchFPS, createdAt: 100.0, now: 101.0, didFailInit: false))
        XCTAssertFalse(MPVStandbyHandlePolicy.canAdopt(
            entryConfig: cfg, requestedConfig: mismatchMem, createdAt: 100.0, now: 101.0, didFailInit: false))

        let mismatchAll = MPVStandbyHandlePolicy.Config(
            forceHardwareDecode: false, displayFPSOverride: "60", prefersConservativePlayback: true)
        XCTAssertEqual(
            MPVStandbyHandlePolicy.adoptionFailureReason(
                entryConfig: cfg, requestedConfig: mismatchAll, createdAt: 100.0, now: 101.0, didFailInit: false),
            "configMismatch:hwdec+fps+mem")
        XCTAssertEqual(
            MPVStandbyHandlePolicy.adoptionFailureReason(
                entryConfig: cfg, requestedConfig: cfg, createdAt: 100.0, now: 131.0, didFailInit: false),
            "expired")
        XCTAssertEqual(
            MPVStandbyHandlePolicy.adoptionFailureReason(
                entryConfig: cfg, requestedConfig: cfg, createdAt: 100.0, now: 101.0, didFailInit: true),
            "initFailed")
    }

    #if canImport(Libmpv)
    private final class FakeStandbyBridgeHandle: MPVStandbyBridgeHandle, @unchecked Sendable {
        private struct State {
            var initState: MPVStandbyHandlePolicy.StandbyBridgeInitState
            var shutdownCalls = 0
            var pendingCompletion: (@MainActor @Sendable () -> Void)?
        }
        private let lock: OSAllocatedUnfairLock<State>

        init(initState: MPVStandbyHandlePolicy.StandbyBridgeInitState = .ready) {
            self.lock = OSAllocatedUnfairLock(initialState: State(initState: initState))
        }

        var standbyInitState: MPVStandbyHandlePolicy.StandbyBridgeInitState {
            lock.withLock { $0.initState }
        }

        var didFailStandbyInit: Bool {
            standbyInitState == .failed
        }

        var shutdownCallCount: Int {
            lock.withLock { $0.shutdownCalls }
        }

        func setInitState(_ newState: MPVStandbyHandlePolicy.StandbyBridgeInitState) {
            lock.withLock { $0.initState = newState }
        }

        func shutdownAsync(onMainCleanup: (@MainActor @Sendable () -> Void)?) {
            lock.withLock { state in
                state.shutdownCalls += 1
                state.pendingCompletion = onMainCleanup
            }
        }

        @MainActor
        func completeShutdown() {
            let completion = lock.withLock { state -> (@MainActor @Sendable () -> Void)? in
                let cb = state.pendingCompletion
                state.pendingCompletion = nil
                return cb
            }
            completion?()
        }
    }

    @MainActor
    func testStandbyHandlePoolDeferredRefillAfterDrainAndStandbyShutdown() async throws {
        let coordinator = MPVRuntimeDrainCoordinator()
        var isAppActive = true
        var enginePreference: PlaybackEnginePreference = .mpv
        var hasActivePlayer = false
        let cfgA = MPVStandbyHandlePolicy.Config(
            forceHardwareDecode: true, displayFPSOverride: "120", prefersConservativePlayback: false)
        let cfgB = MPVStandbyHandlePolicy.Config(
            forceHardwareDecode: false, displayFPSOverride: "120", prefersConservativePlayback: false)
        var currentConfig = cfgA
        var currentTime: CFTimeInterval = 100.0
        var createdBridges: [FakeStandbyBridgeHandle] = []

        let pool = MPVStandbyHandlePool(environment: .init(
            drainCoordinator: coordinator,
            isRunningUnitTests: false,
            isAppActive: { isAppActive },
            enginePreference: { enginePreference },
            hasActivePlayer: { hasActivePlayer },
            currentConfig: { currentConfig },
            now: { currentTime },
            makeEntryHandle: { _ in
                let handle = FakeStandbyBridgeHandle(initState: .ready)
                createdBridges.append(handle)
                return (nil, handle)
            },
            registerSystemObservers: false))

        // 1) Drain active: warmIfNeeded defers refill rather than dropping it.
        let drainToken = coordinator.beginDrain()
        pool.warmIfNeeded(enginePreference: .mpv, hasActivePlayer: false)
        XCTAssertFalse(pool.hasStandbyEntry)
        XCTAssertEqual(createdBridges.count, 0)
        XCTAssertTrue(pool.pendingDeferredWarmRefill)
        XCTAssertEqual(pool.currentLastEmptyReason, "activeDrain")

        // Completing the last drain dispatches back to MainActor and warms cleanly.
        coordinator.endDrain(drainToken)
        try await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertTrue(pool.hasStandbyEntry)
        XCTAssertEqual(createdBridges.count, 1)
        XCTAssertFalse(pool.pendingDeferredWarmRefill)

        // 2) Config mismatch discard inside warmIfNeeded must serialize teardown on the
        //    drain barrier and refill only after standby shutdown completes (-> 0).
        currentConfig = cfgB
        pool.warmIfNeeded(enginePreference: .mpv, hasActivePlayer: false)
        XCTAssertFalse(pool.hasStandbyEntry)
        XCTAssertEqual(createdBridges.count, 1, "Must not warm a new handle while discarded standby is tearing down")
        XCTAssertEqual(createdBridges[0].shutdownCallCount, 1)
        XCTAssertEqual(pool.currentPendingStandbyShutdownCount, 1)
        XCTAssertEqual(coordinator.activeDrainCount, 1, "retireUnusedStandbyBridge must register on drain barrier")
        XCTAssertTrue(pool.pendingDeferredWarmRefill)

        createdBridges[0].completeShutdown()
        XCTAssertEqual(pool.currentPendingStandbyShutdownCount, 0)
        XCTAssertEqual(coordinator.activeDrainCount, 0)
        XCTAssertEqual(createdBridges.count, 2)
        XCTAssertTrue(pool.hasStandbyEntry)
        XCTAssertFalse(pool.pendingDeferredWarmRefill)

        // Keep cleanup explicit so background expiration tasks do not linger.
        isAppActive = false
        enginePreference = .mpv
        hasActivePlayer = false
        currentTime += 1
        pool.invalidate(reason: "testCleanup")
        createdBridges.last?.completeShutdown()
    }

    @MainActor
    func testStandbyHandlePoolColdTakeoverConsumesDeferredRefillAndSerializesDrainBarrier() async throws {
        let coordinator = MPVRuntimeDrainCoordinator()
        let cfgA = MPVStandbyHandlePolicy.Config(
            forceHardwareDecode: true, displayFPSOverride: "120", prefersConservativePlayback: false)
        let cfgMismatchHW = MPVStandbyHandlePolicy.Config(
            forceHardwareDecode: false, displayFPSOverride: "120", prefersConservativePlayback: false)
        var createdBridges: [FakeStandbyBridgeHandle] = []

        let pool = MPVStandbyHandlePool(environment: .init(
            drainCoordinator: coordinator,
            isRunningUnitTests: false,
            isAppActive: { true },
            enginePreference: { .mpv },
            hasActivePlayer: { false },
            currentConfig: { cfgA },
            now: { 200.0 },
            makeEntryHandle: { _ in
                let handle = FakeStandbyBridgeHandle(initState: .ready)
                createdBridges.append(handle)
                return (nil, handle)
            },
            registerSystemObservers: false))

        // 1) Deferred refill pending during drain -> cold takeover consumes it so drain completion does not warm.
        let activeDrain = coordinator.beginDrain()
        pool.warmIfNeeded(enginePreference: .mpv, hasActivePlayer: false)
        XCTAssertTrue(pool.pendingDeferredWarmRefill)

        let missDuringDrain = pool.takeResultForTesting(config: cfgA)
        XCTAssertNil(missDuringDrain.adoptedHandle)
        XCTAssertEqual(missDuringDrain.telemetry, .init(takeState: .miss, missReason: "empty:activeDrain"))
        XCTAssertFalse(pool.pendingDeferredWarmRefill, "Cold takeover must consume pending deferred refill")

        coordinator.endDrain(activeDrain)
        try await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertEqual(createdBridges.count, 0, "Draining completion after cold takeover must not wastefully warm")
        XCTAssertFalse(pool.hasStandbyEntry)

        // 2) Take mismatch retires unused standby via MPVRuntimeDrainCoordinator so cold prepare() serializes behind it.
        pool.warmIfNeeded(enginePreference: .mpv, hasActivePlayer: false)
        XCTAssertEqual(createdBridges.count, 1)
        let retiringBridge = createdBridges[0]

        let mismatchTake = pool.takeResultForTesting(config: cfgMismatchHW)
        XCTAssertNil(mismatchTake.adoptedHandle)
        XCTAssertEqual(mismatchTake.telemetry, .init(takeState: .miss, missReason: "configMismatch:hwdec"))
        XCTAssertEqual(retiringBridge.shutdownCallCount, 1)
        XCTAssertEqual(pool.currentPendingStandbyShutdownCount, 1)
        XCTAssertEqual(coordinator.activeDrainCount, 1)

        var coldPrepareResumed = false
        let coldPrepareTask = Task { @MainActor in
            await coordinator.waitForAllDrains()
            coldPrepareResumed = true
        }
        try await Task.sleep(nanoseconds: 25_000_000)
        XCTAssertFalse(coldPrepareResumed, "Cold prepare() must remain blocked until retiring standby finishes teardown")

        retiringBridge.completeShutdown()
        await coldPrepareTask.value
        XCTAssertTrue(coldPrepareResumed)
        XCTAssertEqual(coordinator.activeDrainCount, 0)
        XCTAssertEqual(pool.currentPendingStandbyShutdownCount, 0)
        XCTAssertEqual(createdBridges.count, 1, "Retiring on cold takeover must not trigger a standby refill")
    }

    @MainActor
    func testStandbyHandlePoolTelemetryReadyPendingAndMissReasons() {
        let coordinator = MPVRuntimeDrainCoordinator()
        let cfg = MPVStandbyHandlePolicy.Config(
            forceHardwareDecode: true, displayFPSOverride: "120", prefersConservativePlayback: false)
        var now: CFTimeInterval = 300.0
        var nextInitState: MPVStandbyHandlePolicy.StandbyBridgeInitState = .ready
        var createdBridges: [FakeStandbyBridgeHandle] = []

        let pool = MPVStandbyHandlePool(environment: .init(
            drainCoordinator: coordinator,
            isRunningUnitTests: false,
            isAppActive: { true },
            enginePreference: { .mpv },
            hasActivePlayer: { false },
            currentConfig: { cfg },
            now: { now },
            makeEntryHandle: { _ in
                let handle = FakeStandbyBridgeHandle(initState: nextInitState)
                createdBridges.append(handle)
                return (nil, handle)
            },
            registerSystemObservers: false))

        // Never warmed -> empty:neverWarmed
        let initialMiss = pool.takeResultForTesting(config: cfg)
        XCTAssertNil(initialMiss.adoptedHandle)
        XCTAssertEqual(initialMiss.telemetry, .init(takeState: .miss, missReason: "empty:neverWarmed"))

        // Ready take
        nextInitState = .ready
        pool.warmIfNeeded(enginePreference: .mpv, hasActivePlayer: false)
        let readyTake = pool.takeResultForTesting(config: cfg)
        XCTAssertNotNil(readyTake.adoptedHandle)
        XCTAssertEqual(readyTake.telemetry, .init(takeState: .ready, missReason: "none"))

        // Immediate second take -> empty:alreadyTaken
        let takenMiss = pool.takeResultForTesting(config: cfg)
        XCTAssertNil(takenMiss.adoptedHandle)
        XCTAssertEqual(takenMiss.telemetry, .init(takeState: .miss, missReason: "empty:alreadyTaken"))

        // Pending take (prewarm still running on bridge queue)
        nextInitState = .pending
        pool.warmIfNeeded(enginePreference: .mpv, hasActivePlayer: false)
        let pendingTake = pool.takeResultForTesting(config: cfg)
        XCTAssertNotNil(pendingTake.adoptedHandle)
        XCTAssertEqual(pendingTake.telemetry, .init(takeState: .pending, missReason: "none"))

        // Failed prewarm -> miss:initFailed + retired
        nextInitState = .failed
        pool.warmIfNeeded(enginePreference: .mpv, hasActivePlayer: false)
        let failedTake = pool.takeResultForTesting(config: cfg)
        XCTAssertNil(failedTake.adoptedHandle)
        XCTAssertEqual(failedTake.telemetry, .init(takeState: .miss, missReason: "initFailed"))
        createdBridges.last?.completeShutdown()

        // Background invalidation -> empty:background
        nextInitState = .ready
        pool.warmIfNeeded(enginePreference: .mpv, hasActivePlayer: false)
        pool.invalidate(reason: "background")
        createdBridges.last?.completeShutdown()
        let bgMiss = pool.takeResultForTesting(config: cfg)
        XCTAssertNil(bgMiss.adoptedHandle)
        XCTAssertEqual(bgMiss.telemetry, .init(takeState: .miss, missReason: "empty:background"))

        // Expired entry -> expired
        pool.warmIfNeeded(enginePreference: .mpv, hasActivePlayer: false)
        now += MPVStandbyHandlePolicy.maxIdleLifetimeSeconds + 1.0
        let expiredTake = pool.takeResultForTesting(config: cfg)
        XCTAssertNil(expiredTake.adoptedHandle)
        XCTAssertEqual(expiredTake.telemetry, .init(takeState: .miss, missReason: "expired"))
        createdBridges.last?.completeShutdown()

        // Disabled unit-test host pool -> disabled
        let disabledPool = MPVStandbyHandlePool(environment: .init(
            drainCoordinator: coordinator,
            isRunningUnitTests: true,
            isAppActive: { true },
            enginePreference: { .mpv },
            hasActivePlayer: { false },
            currentConfig: { cfg },
            now: { now },
            makeEntryHandle: { _ in (nil, FakeStandbyBridgeHandle()) },
            registerSystemObservers: false))
        let disabledTake = disabledPool.takeResultForTesting(config: cfg)
        XCTAssertNil(disabledTake.adoptedHandle)
        XCTAssertEqual(disabledTake.telemetry, .disabled)
    }

    @MainActor
    func testTryAdoptReadyStandbySynchronouslyMatchesOneShotAndFIFOQueueOrdering() {
        let bridge = MPVRuntimeBridge()
        let wid: Int64 = 0x1234_5678

        // 1) Pending / failed / none states reject synchronous adoption.
        XCTAssertNil(bridge.tryAdoptReadyStandbySynchronously(
            widValue: wid, forceHardwareDecode: true, displayFPSOverride: "120", generation: 1))
        bridge.debugSeedStandbyStateForTesting(initState: .pending, widValue: wid)
        XCTAssertNil(bridge.tryAdoptReadyStandbySynchronously(
            widValue: wid, forceHardwareDecode: true, displayFPSOverride: "120", generation: 1))
        bridge.debugSeedStandbyStateForTesting(initState: .failed, widValue: wid)
        XCTAssertNil(bridge.tryAdoptReadyStandbySynchronously(
            widValue: wid, forceHardwareDecode: true, displayFPSOverride: "120", generation: 1))

        // 2) Ready standby rejects any config mismatch (widValue, forceHardwareDecode, displayFPSOverride)
        //    without consuming the ready slot.
        bridge.debugSeedStandbyStateForTesting(
            initState: .ready, widValue: wid, forceHardwareDecode: true, displayFPSOverride: "120")
        XCTAssertNil(bridge.tryAdoptReadyStandbySynchronously(
            widValue: wid + 1, forceHardwareDecode: true, displayFPSOverride: "120", generation: 2))
        XCTAssertNil(bridge.tryAdoptReadyStandbySynchronously(
            widValue: wid, forceHardwareDecode: false, displayFPSOverride: "120", generation: 2))
        XCTAssertNil(bridge.tryAdoptReadyStandbySynchronously(
            widValue: wid, forceHardwareDecode: true, displayFPSOverride: "60", generation: 2))

        // 3) Exact match adopts synchronously with zero suspension and enforces FIFO generation update.
        let outcome = bridge.tryAdoptReadyStandbySynchronously(
            widValue: wid, forceHardwareDecode: true, displayFPSOverride: "120", generation: 7)
        XCTAssertEqual(outcome, .adoptedStandby)

        // Subsequent queue.sync (like loadMedia) observes generation=7 and standbyHandleAvailableForAdoption=false strictly in FIFO order.
        let snap = bridge.debugQueueStateSnapshot()
        XCTAssertEqual(snap.currentGeneration, 7)
        XCTAssertFalse(snap.standbyHandleAvailableForAdoption)

        // 4) One-shot: a second synchronous adoption attempt returns nil.
        XCTAssertNil(bridge.tryAdoptReadyStandbySynchronously(
            widValue: wid, forceHardwareDecode: true, displayFPSOverride: "120", generation: 8))

        // 5) Shutdown bridge rejects synchronous adoption even if previously seeded.
        bridge.debugSeedStandbyStateForTesting(
            initState: .ready, widValue: wid, forceHardwareDecode: true, displayFPSOverride: "120")
        bridge.shutdownAsync()
        XCTAssertNil(bridge.tryAdoptReadyStandbySynchronously(
            widValue: wid, forceHardwareDecode: true, displayFPSOverride: "120", generation: 9))
    }
    #endif

    func testVideoDetailInitialPushOptimizationPolicy() {
        XCTAssertTrue(VideoDetailInitialPushOptimizationPolicy.shouldUseLightweightInitialPlaceholder(
            hasPrecreatedRoute: true, prefersBlackInitialPlayback: false, isPortraitFeed: false))
        XCTAssertTrue(VideoDetailInitialPushOptimizationPolicy.shouldUseLightweightInitialPlaceholder(
            hasPrecreatedRoute: false, prefersBlackInitialPlayback: true, isPortraitFeed: false))
        XCTAssertFalse(VideoDetailInitialPushOptimizationPolicy.shouldUseLightweightInitialPlaceholder(
            hasPrecreatedRoute: false, prefersBlackInitialPlayback: false, isPortraitFeed: false))
        XCTAssertFalse(VideoDetailInitialPushOptimizationPolicy.shouldUseLightweightInitialPlaceholder(
            hasPrecreatedRoute: true, prefersBlackInitialPlayback: true, isPortraitFeed: true))

        XCTAssertFalse(VideoDetailInitialPushOptimizationPolicy.shouldInstallSplitSheetContainer(
            isTwoColumnSplitActive: false, hasActiveSplitSheetRoute: false))
        XCTAssertTrue(VideoDetailInitialPushOptimizationPolicy.shouldInstallSplitSheetContainer(
            isTwoColumnSplitActive: true, hasActiveSplitSheetRoute: false))
        XCTAssertTrue(VideoDetailInitialPushOptimizationPolicy.shouldInstallSplitSheetContainer(
            isTwoColumnSplitActive: false, hasActiveSplitSheetRoute: true))

        // Compact portrait inline-overlay visibility remains accurate even without splitSheetContainer installed (P1-2).
        XCTAssertFalse(VideoDetailInitialPushOptimizationPolicy.hasActiveInlineOverlay(
            hasInstalledSplitInlineComposer: false, hasActiveModalCommentComposer: false,
            hasCommentDialogSheet: false, hasCommentThreadSheet: false))
        XCTAssertTrue(VideoDetailInitialPushOptimizationPolicy.hasActiveInlineOverlay(
            hasInstalledSplitInlineComposer: false, hasActiveModalCommentComposer: true,
            hasCommentDialogSheet: false, hasCommentThreadSheet: false))
        XCTAssertTrue(VideoDetailInitialPushOptimizationPolicy.hasActiveInlineOverlay(
            hasInstalledSplitInlineComposer: false, hasActiveModalCommentComposer: false,
            hasCommentDialogSheet: true, hasCommentThreadSheet: false))
        XCTAssertTrue(VideoDetailInitialPushOptimizationPolicy.hasActiveInlineOverlay(
            hasInstalledSplitInlineComposer: false, hasActiveModalCommentComposer: false,
            hasCommentDialogSheet: false, hasCommentThreadSheet: true))
        XCTAssertTrue(VideoDetailInitialPushOptimizationPolicy.hasActiveInlineOverlay(
            hasInstalledSplitInlineComposer: true, hasActiveModalCommentComposer: false,
            hasCommentDialogSheet: false, hasCommentThreadSheet: false))
    }

    func testIOSAudioBufferOptionLazyScaletempo2AndAudioSessionPrewarmGuard() {
        XCTAssertEqual(MPVPlayerRenderingEngine.audioBufferOption, "0.2")
        XCTAssertEqual(MPVPlayerRenderingEngine.audioFilterOption, "scaletempo2=max-speed=4.0")

        // Default 1.0x skips mounting scaletempo2 at startup; non-1.0x applies it lazily.
        XCTAssertFalse(MPVPlayerRenderingEngine.requiresAudioTimeStretchFilter(for: 1.0))
        XCTAssertFalse(MPVPlayerRenderingEngine.requiresAudioTimeStretchFilter(for: 1.0005))
        XCTAssertEqual(MPVPlayerRenderingEngine.audioFilterValue(for: 1.0), "")
        for speed in [0.5, 0.75, 1.25, 1.5, 2.0, 3.0, 4.0] {
            XCTAssertTrue(MPVPlayerRenderingEngine.requiresAudioTimeStretchFilter(for: speed))
            XCTAssertEqual(MPVPlayerRenderingEngine.audioFilterValue(for: speed), "scaletempo2=max-speed=4.0")
        }

        // Foreground AVAudioSession prewarm guard: only active foreground autoplay without interrupting other playback.
        XCTAssertTrue(PlaybackAudioSession.shouldPrewarmForForegroundVideoOpen(
            wantsPlayback: true, isAppActive: true, isRunningUnitTests: false, hasOtherActivePlayback: false))
        XCTAssertFalse(PlaybackAudioSession.shouldPrewarmForForegroundVideoOpen(
            wantsPlayback: false, isAppActive: true, isRunningUnitTests: false, hasOtherActivePlayback: false))
        XCTAssertFalse(PlaybackAudioSession.shouldPrewarmForForegroundVideoOpen(
            wantsPlayback: true, isAppActive: false, isRunningUnitTests: false, hasOtherActivePlayback: false))
        XCTAssertFalse(PlaybackAudioSession.shouldPrewarmForForegroundVideoOpen(
            wantsPlayback: true, isAppActive: true, isRunningUnitTests: false, hasOtherActivePlayback: true))
        XCTAssertFalse(PlaybackAudioSession.shouldPrewarmForForegroundVideoOpen(
            wantsPlayback: true, isAppActive: true, isRunningUnitTests: true, hasOtherActivePlayback: false))
    }

    func testInitialResumeSeekEventIgnoredWhileUserSeekStillRetires() throws {
        // MPV's own initial `start=+T` seek during resume startup has seekGeneration == 0
        // and requestedSeekTarget == nil; it must be ignored so local audio is not destroyed.
        XCTAssertTrue(MPVPlayerRenderingEngine.shouldIgnoreInitialResumeSeekEvent(
            resumeTime: 125.0, seekGeneration: 0, requestedSeekTarget: nil))
        XCTAssertTrue(MPVPlayerRenderingEngine.shouldIgnoreInitialResumeSeekEvent(
            resumeTime: 0.11, seekGeneration: 0, requestedSeekTarget: nil))

        // Cold starts (resumeTime <= 0.1) and non-finite resume values are never ignored.
        XCTAssertFalse(MPVPlayerRenderingEngine.shouldIgnoreInitialResumeSeekEvent(
            resumeTime: 0.0, seekGeneration: 0, requestedSeekTarget: nil))
        XCTAssertFalse(MPVPlayerRenderingEngine.shouldIgnoreInitialResumeSeekEvent(
            resumeTime: 0.1, seekGeneration: 0, requestedSeekTarget: nil))
        XCTAssertFalse(MPVPlayerRenderingEngine.shouldIgnoreInitialResumeSeekEvent(
            resumeTime: .nan, seekGeneration: 0, requestedSeekTarget: nil))
        XCTAssertFalse(MPVPlayerRenderingEngine.shouldIgnoreInitialResumeSeekEvent(
            resumeTime: .infinity, seekGeneration: 0, requestedSeekTarget: nil))

        // Any genuine app/user seek (seekGeneration > 0 or requestedSeekTarget != nil)
        // must NEVER be ignored.
        XCTAssertFalse(MPVPlayerRenderingEngine.shouldIgnoreInitialResumeSeekEvent(
            resumeTime: 125.0, seekGeneration: 1, requestedSeekTarget: nil))
        XCTAssertFalse(MPVPlayerRenderingEngine.shouldIgnoreInitialResumeSeekEvent(
            resumeTime: 125.0, seekGeneration: 0, requestedSeekTarget: 42.0))
        XCTAssertFalse(MPVPlayerRenderingEngine.shouldIgnoreInitialResumeSeekEvent(
            resumeTime: 125.0, seekGeneration: 1, requestedSeekTarget: 42.0))

        // End-to-end state interaction: initial resume seek leaves in-flight local audio intact,
        // whereas a user seek transitions positionCache to seekGeneration == 1 and retires cleanly.
        var positionCache = MPVPositionCacheState(generation: 7)
        let primaryRaw = "https://upos-sz-mirrorcos.bilivideo.com/resume-seek-primary.m4s"
        let backupRaw = "https://upos-sz-mirrorhw.bilivideo.com/resume-seek-backup.m4s"
        let primaryURL = try XCTUnwrap(URL(string: primaryRaw))
        let backupURL = try XCTUnwrap(URL(string: backupRaw))
        let stream = try JSONDecoder().decode(
            DASHStream.self,
            from: Data("""
            {"id":30280,"baseUrl":"\(primaryRaw)","backupUrl":["\(backupRaw)"],"bandwidth":128000,"codecs":"mp4a.40.2"}
            """.utf8))
        let tokenURL = try XCTUnwrap(URL(string: "http://127.0.0.1:43001/mpv-audio/resume-token"))
        let owner = MPVAudioRelayBindingExperiment.Owner(
            attempt: .mobile(7),
            seekEpoch: 0,
            mediaBVID: "BV1resumeSeek",
            cid: 777,
            sourceScope: PlaybackSourceContextScope(accountScope: "acct-7", networkGeneration: 1),
            relayScope: MPVStableVideoRangeRelayScope(
                sessionID: "BV1resumeSeek-7",
                accountScope: "acct-7",
                representationID: "audio-30280",
                approvedURLs: [primaryURL],
                isAutomaticSelection: true),
            selectedAudio: stream,
            reusableUntil: Date().addingTimeInterval(600))
        let receipt = SharedAudioAttemptReceipt(admitted: [primaryURL, backupURL])

        var audioStartup = SharedAudioStartupState()
        let t0 = DispatchTime(uptimeNanoseconds: 50_000_000_000)
        audioStartup.begin(
            mediaURL: "http://127.0.0.1:43001/video",
            primary: nil,
            deferred: primaryRaw,
            fallback: [backupRaw],
            outerBudget: 6.7,
            isPrimary: true,
            receipt: receipt,
            isResume: true)
        audioStartup.loadStart = t0
        XCTAssertEqual(audioStartup.reduce(.fileLoaded(selected: false, now: t0 + 0.05)), .attachDeferred(primaryRaw))
        guard case .submitLocal(_, let cmdID) = audioStartup.beginExperimentalRelay(
            owner: owner, current: owner, token: tokenURL, now: t0 + 0.05, enabled: true,
            authorizesAudioToken: { url, current in url == tokenURL && current == owner })
        else { return XCTFail("Expected .submitLocal") }
        XCTAssertEqual(
            audioStartup.reduceExperimentalRelay(.submit(status: 0), id: cmdID, now: t0 + 0.051, current: owner, mediaMatches: true),
            .wait)

        // Initial start=+125s MPV_EVENT_SEEK: ignored -> experimental relay stays alive.
        XCTAssertTrue(MPVPlayerRenderingEngine.shouldIgnoreInitialResumeSeekEvent(
            resumeTime: 125.0,
            seekGeneration: positionCache.seekGeneration,
            requestedSeekTarget: positionCache.requestedSeekTarget))
        XCTAssertTrue(audioStartup.hasInFlightExperimentalRelay)

        // Genuine user seek to 200s: not ignored -> clearAbortIntent retires to rebuildInconclusive.
        _ = positionCache.requestSeek(200.0)
        XCTAssertFalse(MPVPlayerRenderingEngine.shouldIgnoreInitialResumeSeekEvent(
            resumeTime: 125.0,
            seekGeneration: positionCache.seekGeneration,
            requestedSeekTarget: positionCache.requestedSeekTarget))
        XCTAssertEqual(audioStartup.clearAbortIntent(), .rebuildInconclusive)
    }

    func testSharedAudioStartupStateResumeVerificationDeadlineExtendedAndClampedByHard() throws {
        XCTAssertEqual(MPVAudioRecoveryTiming.primaryVerification, 0.65, accuracy: 1e-9)
        XCTAssertEqual(MPVAudioRecoveryTiming.resumeExperimentalVerification, 1.8, accuracy: 1e-9)

        let primaryRaw = "https://upos-sz-mirrorcos.bilivideo.com/verify-primary.m4s"
        let backupRaw = "https://upos-sz-mirrorhw.bilivideo.com/verify-backup.m4s"
        let primaryURL = try XCTUnwrap(URL(string: primaryRaw))
        let backupURL = try XCTUnwrap(URL(string: backupRaw))
        let stream = try JSONDecoder().decode(
            DASHStream.self,
            from: Data("""
            {"id":30280,"baseUrl":"\(primaryRaw)","backupUrl":["\(backupRaw)"],"bandwidth":128000,"codecs":"mp4a.40.2"}
            """.utf8))
        let tokenURL = try XCTUnwrap(URL(string: "http://127.0.0.1:43002/mpv-audio/verify-token"))
        let owner = MPVAudioRelayBindingExperiment.Owner(
            attempt: .mobile(9),
            seekEpoch: 0,
            mediaBVID: "BV1verify9",
            cid: 999,
            sourceScope: PlaybackSourceContextScope(accountScope: "acct-9", networkGeneration: 1),
            relayScope: MPVStableVideoRangeRelayScope(
                sessionID: "BV1verify9-9",
                accountScope: "acct-9",
                representationID: "audio-30280",
                approvedURLs: [primaryURL],
                isAutomaticSelection: true),
            selectedAudio: stream,
            reusableUntil: Date().addingTimeInterval(600))
        let receipt = SharedAudioAttemptReceipt(admitted: [primaryURL, backupURL])

        func runPositiveACK(isResume: Bool, outerBudget: TimeInterval, ackOffset: TimeInterval, awaitingPrecheck: Bool) throws -> (SharedAudioStartupState, UInt64, DispatchTime, DispatchTime) {
            var state = SharedAudioStartupState()
            let t0 = DispatchTime(uptimeNanoseconds: 60_000_000_000)
            if awaitingPrecheck {
                state.beginAwaitingPrecheck(mediaURL: "http://127.0.0.1:43002/video", outerBudget: outerBudget, isResume: isResume)
                state.loadStart = t0
                XCTAssertEqual(state.deliverAudioPrecheckOutcome(
                    primary: nil, deferred: primaryRaw, fallback: [backupRaw],
                    receipt: receipt, exhausted: false, now: t0 + 0.02), .storedForFileLoaded)
            } else {
                state.begin(
                    mediaURL: "http://127.0.0.1:43002/video",
                    primary: nil, deferred: primaryRaw, fallback: [backupRaw],
                    outerBudget: outerBudget, isPrimary: true, receipt: receipt, isResume: isResume)
                state.loadStart = t0
            }
            XCTAssertEqual(state.isResume, isResume)
            XCTAssertEqual(state.reduce(.fileLoaded(selected: false, now: t0 + 0.05)), .attachDeferred(primaryRaw))
            guard case .submitLocal(_, let cmdID) = state.beginExperimentalRelay(
                owner: owner, current: owner, token: tokenURL, now: t0 + 0.05, enabled: true,
                authorizesAudioToken: { url, current in url == tokenURL && current == owner })
            else {
                XCTFail("Expected .submitLocal")
                throw CancellationError()
            }
            XCTAssertEqual(
                state.reduceExperimentalRelay(.submit(status: 0), id: cmdID, now: t0 + 0.055, current: owner, mediaMatches: true),
                .wait)
            let ackAt = t0 + ackOffset
            XCTAssertEqual(
                state.reduceExperimentalRelay(.commandReply(status: 0), id: cmdID, now: ackAt, current: owner, mediaMatches: true),
                .wait)
            return (state, cmdID, t0, ackAt)
        }

        // Cold open (isResume == false): stays strictly 0.65 s post-ACK.
        var (coldState, coldCmd, _, coldAck) = try runPositiveACK(isResume: false, outerBudget: 6.7, ackOffset: 0.1, awaitingPrecheck: false)
        XCTAssertEqual(coldState.verificationDeadline, coldAck + 0.65)
        XCTAssertEqual(
            coldState.reduceExperimentalRelay(.readiness(observedFilename: tokenURL.absoluteString, selected: true, sampleRate: nil),
                id: coldCmd, now: coldAck + 0.60, current: owner, mediaMatches: true),
            .wait)
        XCTAssertEqual(
            coldState.reduceExperimentalRelay(.readiness(observedFilename: tokenURL.absoluteString, selected: true, sampleRate: nil),
                id: coldCmd, now: coldAck + 0.66, current: owner, mediaMatches: true),
            .rebuildInconclusive)

        // Resume open (isResume == true, awaitingPrecheck): extends to 1.8 s post-ACK.
        var (resumeState, resumeCmd, _, resumeAck) = try runPositiveACK(isResume: true, outerBudget: 6.7, ackOffset: 0.1, awaitingPrecheck: true)
        XCTAssertEqual(resumeState.verificationDeadline, resumeAck + 1.8)
        XCTAssertEqual(
            resumeState.reduceExperimentalRelay(.readiness(observedFilename: tokenURL.absoluteString, selected: true, sampleRate: nil),
                id: resumeCmd, now: resumeAck + 0.85, current: owner, mediaMatches: true),
            .wait)
        XCTAssertEqual(
            resumeState.reduceExperimentalRelay(.readiness(observedFilename: tokenURL.absoluteString, selected: true, sampleRate: nil),
                id: resumeCmd, now: resumeAck + 1.75, current: owner, mediaMatches: true),
            .wait)
        XCTAssertEqual(
            resumeState.reduceExperimentalRelay(.readiness(observedFilename: tokenURL.absoluteString, selected: true, sampleRate: nil),
                id: resumeCmd, now: resumeAck + 1.81, current: owner, mediaMatches: true),
            .rebuildInconclusive)

        // Resume open near hard outer budget: strictly clamped to hard deadline!
        let (clampedState, _, clampedT0, clampedAck) = try runPositiveACK(isResume: true, outerBudget: 1.0, ackOffset: 0.2, awaitingPrecheck: false)
        let hard = clampedT0 + 1.0
        XCTAssertTrue(clampedAck + 1.8 > hard)
        XCTAssertEqual(clampedState.verificationDeadline, hard)
    }

    func testReferenceAudioLoadMediaDispositionDefersSurfaceLayoutWhileRetiringRealInvalidations() {
        // Ultra-fast video preflight (rlyP <= 25ms) before UIKit push finishes Metal layout:
        // preserve admission in `.awaitingPresentation` while owner, foreground, and video are valid.
        XCTAssertEqual(
            MPVPlayerRenderingEngine.referenceAudioLoadMediaDisposition(
                resumeTime: 0, allowsResumeAudio: false, videoAllowed: true, ownerEligible: true, surfaceReady: false),
            .deferUntilSurfaceReady)
        XCTAssertEqual(
            MPVPlayerRenderingEngine.referenceAudioLoadMediaDisposition(
                resumeTime: 45, allowsResumeAudio: true, videoAllowed: true, ownerEligible: true, surfaceReady: false),
            .deferUntilSurfaceReady)

        // When surface is already ready and all checks pass: confirm immediately.
        XCTAssertEqual(
            MPVPlayerRenderingEngine.referenceAudioLoadMediaDisposition(
                resumeTime: 0, allowsResumeAudio: false, videoAllowed: true, ownerEligible: true, surfaceReady: true),
            .confirmNow)
        XCTAssertEqual(
            MPVPlayerRenderingEngine.referenceAudioLoadMediaDisposition(
                resumeTime: 45, allowsResumeAudio: true, videoAllowed: true, ownerEligible: true, surfaceReady: true),
            .confirmNow)

        // Real invalidations still retire immediately regardless of surface readiness.
        XCTAssertEqual(
            MPVPlayerRenderingEngine.referenceAudioLoadMediaDisposition(
                resumeTime: 0, allowsResumeAudio: false, videoAllowed: false, ownerEligible: true, surfaceReady: false),
            .retire)
        XCTAssertEqual(
            MPVPlayerRenderingEngine.referenceAudioLoadMediaDisposition(
                resumeTime: 0, allowsResumeAudio: false, videoAllowed: true, ownerEligible: false, surfaceReady: false),
            .retire)
        XCTAssertEqual(
            MPVPlayerRenderingEngine.referenceAudioLoadMediaDisposition(
                resumeTime: 45, allowsResumeAudio: false, videoAllowed: true, ownerEligible: true, surfaceReady: true),
            .retire)

        // Verify PendingForegroundAdmission stays alive through deferred layout and still
        // retires immediately on foreground loss before confirmation.
        let resignNote = Notification.Name("reference-audio-defer-test-\(UUID().uuidString)")
        let deferredOffer = MacReadyAudioHandoffPolicy.PendingForegroundAdmission(
            requiresPresentationReady: true, retirementNotification: resignNote)
        let deferredAuth = SharedForegroundAudioAuthorization(
            securityOwner: { true }, startupAdmission: { deferredOffer.permitsConsumption })
        XCTAssertTrue(deferredOffer.isCurrent)
        XCTAssertFalse(deferredAuth.permitsLocalStartup())
        // Surface finishes layout before FILE_LOADED -> presentation confirmed -> local startup permitted.
        XCTAssertTrue(deferredOffer.confirmPresentation(eligible: true))
        XCTAssertTrue(deferredAuth.permitsLocalStartup())

        // Foreground loss while awaiting deferred layout still permanently retires the offer.
        let interruptedOffer = MacReadyAudioHandoffPolicy.PendingForegroundAdmission(
            requiresPresentationReady: true, retirementNotification: resignNote)
        XCTAssertTrue(interruptedOffer.isCurrent)
        NotificationCenter.default.post(name: resignNote, object: nil)
        XCTAssertFalse(interruptedOffer.isCurrent)
        XCTAssertFalse(interruptedOffer.confirmPresentation(eligible: true))
    }
    #endif
}
