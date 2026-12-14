import AVFoundation
import QuartzCore
import UIKit
import XCTest

@testable import bili

final class MPVPlayerRenderingEngineTests: XCTestCase {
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
        XCTAssertEqual(hostView.metalLayer.contentsGravity, .resize)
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
}
