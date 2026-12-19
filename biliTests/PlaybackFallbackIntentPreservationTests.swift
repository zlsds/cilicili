import XCTest

@testable import bili

@MainActor
final class PlaybackFallbackIntentPreservationTests: XCTestCase {
    private func makeVariant(
        quality: Int = 120,
        title: String,
        codec: String,
        codecid: Int,
        urlString: String
    ) -> PlayVariant {
        let videoURL = URL(string: urlString)!
        let audioURL = URL(string: "https://example.invalid/audio.m4s")!
        let videoStream = DASHStream(
            id: quality,
            url: videoURL,
            bandwidth: 8_000_000,
            codecs: codec,
            codecid: codecid,
            width: 3840,
            height: 2160,
            frameRate: "60")
        let audioStream = DASHStream(
            id: 30280,
            url: audioURL,
            bandwidth: 192_000,
            codecs: "mp4a.40.2",
            codecid: 0)
        return PlayVariant(
            quality: quality,
            title: title,
            videoURL: videoURL,
            audioURL: audioURL,
            videoStream: videoStream,
            audioStream: audioStream,
            codec: codec,
            resolution: "3840x2160",
            frameRate: "60",
            bandwidth: 8_000_000,
            isHDR: false,
            badge: nil)
    }

    private func makeDetail(
        av1: PlayVariant,
        hevc: PlayVariant,
        initialPlaying: Bool,
        initialTime: TimeInterval
    ) throws -> (VideoDetailViewModel, PlayerStateViewModel, PlayerLifecycleEngineSpy) {
        let dependencies = AppDependencies()
        let video = try JSONDecoder.bili.decode(
            VideoItem.self,
            from: Data(#"{"bvid":"BVFallbackIntentTest","title":"Fallback Intent Test","cid":101,"duration":300}"#.utf8))
        let detail = VideoDetailViewModel(
            seedVideo: video,
            api: dependencies.api,
            libraryStore: dependencies.libraryStore,
            sessionStore: dependencies.sessionStore,
            sponsorBlockService: dependencies.sponsorBlockService)
        detail.selectedCID = 101
        detail.playVariants = [av1, hevc]
        detail.selectedPlayVariant = av1

        let engine = PlayerLifecycleEngineSpy(isPlaying: initialPlaying)
        engine.snapshotTime = initialTime
        let player = PlayerStateViewModel(
            videoURL: av1.videoURL,
            audioURL: av1.audioURL,
            videoStream: av1.videoStream,
            audioStream: av1.audioStream,
            title: video.title,
            referer: "https://www.bilibili.com/video/\(video.bvid)",
            durationHint: 300,
            resumeTime: initialTime,
            dynamicRange: .sdr,
            metricsID: video.bvid,
            engine: engine)
        detail.configureStablePlayerStartupCallbacks(player)
        player.setPlaybackIntent(initialPlaying)
        detail.stablePlayerViewModel = player
        detail.stablePlayerIdentity = detail.playerIdentity(for: av1)

        addTeardownBlock { @MainActor in
            detail.cancelPlaybackRecoveryReloadTask()
            detail.stopAndClearStablePlayer()
            player.stop(reason: .navigation)
        }
        return (detail, player, engine)
    }

    func testActiveAV1FailurePreservesAutoplayOnHEVCFallback() throws {
        let av1 = makeVariant(
            title: "4K AV1", codec: "av01.0.13M.08", codecid: 13, urlString: "https://example.invalid/av1-fail.m4s")
        let hevc = makeVariant(
            title: "4K HEVC", codec: "hvc1.1.6.L153.90", codecid: 12, urlString: "https://example.invalid/hevc-ok.m4s")
        let (detail, initialPlayer, engine) = try makeDetail(
            av1: av1, hevc: hevc, initialPlaying: true, initialTime: 42)

        engine.onPlaybackStateChange?(.failed("loading failed"))

        let replacement = try XCTUnwrap(detail.stablePlayerViewModel)
        XCTAssertTrue(replacement !== initialPlayer, "Fallback should replace the failed AV1 player.")
        XCTAssertEqual(detail.selectedPlayVariant?.id, hevc.id)
        XCTAssertTrue(
            replacement.wantsAutoplay,
            "Active AV1 failure must preserve autoplay intent onto the HEVC fallback player.")
        XCTAssertEqual(replacement.configuredResumeTime, 42, accuracy: 0.5)
    }

    func testInitiallyPausedAV1FailureStaysPausedOnHEVCFallback() throws {
        let av1 = makeVariant(
            title: "4K AV1", codec: "av01.0.13M.08", codecid: 13, urlString: "https://example.invalid/av1-paused-fail.m4s")
        let hevc = makeVariant(
            title: "4K HEVC", codec: "hvc1.1.6.L153.90", codecid: 12, urlString: "https://example.invalid/hevc-paused-ok.m4s")
        let (detail, initialPlayer, engine) = try makeDetail(
            av1: av1, hevc: hevc, initialPlaying: false, initialTime: 35)

        engine.onPlaybackStateChange?(.failed("loading failed"))

        let replacement = try XCTUnwrap(detail.stablePlayerViewModel)
        XCTAssertTrue(replacement !== initialPlayer)
        XCTAssertEqual(detail.selectedPlayVariant?.id, hevc.id)
        XCTAssertFalse(
            replacement.wantsAutoplay,
            "Initially paused AV1 failure must remain paused on the HEVC fallback player.")
        XCTAssertEqual(replacement.configuredResumeTime, 35, accuracy: 0.5)
    }

    func testStaleAndDuplicatedFailureCannotTransferIntent() throws {
        let av1 = makeVariant(
            title: "4K AV1", codec: "av01.0.13M.08", codecid: 13, urlString: "https://example.invalid/av1-stale.m4s")
        let hevc = makeVariant(
            title: "4K HEVC", codec: "hvc1.1.6.L153.90", codecid: 12, urlString: "https://example.invalid/hevc-stale.m4s")
        let (detail, stalePlayer, staleEngine) = try makeDetail(
            av1: av1, hevc: hevc, initialPlaying: true, initialTime: 18)

        // First failure switches to HEVC with preserved autoplay intent.
        staleEngine.onPlaybackStateChange?(.failed("loading failed"))
        let activeReplacement = try XCTUnwrap(detail.stablePlayerViewModel)
        XCTAssertTrue(activeReplacement !== stalePlayer)
        XCTAssertNil(
            stalePlayer.consumeFailurePlaybackIntent(),
            "Failure intent snapshot must be cleared after synchronous callback consumption.")

        // Pause the active replacement player, then fire a duplicate/stale failure on the old player.
        activeReplacement.pause()
        XCTAssertFalse(activeReplacement.wantsAutoplay)
        staleEngine.onPlaybackStateChange?(.failed("loading failed"))

        XCTAssertTrue(detail.stablePlayerViewModel === activeReplacement)
        XCTAssertFalse(
            activeReplacement.wantsAutoplay,
            "Stale or duplicated failure callback must not transfer intent or resume the paused replacement.")
    }

    func testExplicitPauseIncrementsGenerationAndPreventsSnapshotLeak() throws {
        let av1 = makeVariant(
            title: "4K AV1", codec: "av01.0.13M.08", codecid: 13, urlString: "https://example.invalid/av1-pause.m4s")
        let hevc = makeVariant(
            title: "4K HEVC", codec: "hvc1.1.6.L153.90", codecid: 12, urlString: "https://example.invalid/hevc-pause.m4s")
        let (_, player, _) = try makeDetail(
            av1: av1, hevc: hevc, initialPlaying: true, initialTime: 10)

        let before = player.explicitPauseGeneration
        player.pause()
        XCTAssertEqual(player.explicitPauseGeneration, before &+ 1)
        XCTAssertNil(player.consumeFailurePlaybackIntent())
    }
}
