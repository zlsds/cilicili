import XCTest

@testable import bili

final class PlaybackRate3x1080p60MitigationTests: XCTestCase {
    private func makeDASHVideo(width: Int, height: Int, frameRate: String, codecs: String = "hvc1.1.6.L123.90")
        -> DASHStream
    {
        let id = min(width, height) > 1080 ? 120 : 116
        let json = """
            {
              "id": \(id),
              "baseUrl": "https://example.invalid/\(id).m4s",
              "backupUrl": [],
              "bandwidth": 2000000,
              "codecs": "\(codecs)",
              "width": \(width),
              "height": \(height),
              "frameRate": "\(frameRate)",
              "mimeType": "video/mp4"
            }
            """
        return try! JSONDecoder().decode(DASHStream.self, from: Data(json.utf8))
    }

    private func makeVariant(
        quality: Int,
        urlSuffix: String = "v1",
        width: Int = 1440,
        height: Int = 1080,
        frameRate: String = "60",
        codecs: String = "hvc1.1.6.L123.90",
        dynamicRange: BiliVideoDynamicRange = .sdr,
        isPending: Bool = false,
        playable: Bool = true
    ) -> PlayVariant {
        PlayVariant(
            quality: quality,
            title: quality == 120 ? "4K 超高清" : "1080P 60帧",
            videoURL: playable ? URL(string: "https://example.invalid/\(quality)-\(urlSuffix).m4s") : nil,
            audioURL: URL(string: "https://example.invalid/audio.m4s"),
            videoStream: makeDASHVideo(width: width, height: height, frameRate: frameRate, codecs: codecs),
            audioStream: nil,
            codec: codecs,
            resolution: "\(width)x\(height)",
            frameRate: frameRate,
            bandwidth: 2_000_000,
            isHDR: dynamicRange == .hdr10,
            badge: nil,
            dynamicRangeOverride: dynamicRange,
            isAvailabilityPending: isPending)
    }

    func testShowsOnlyForLocked3xVideoHighLoadWithCompatibleQ116Candidate() {
        let active4K60 = makeVariant(quality: 120, width: 2880, height: 2160, frameRate: "60", codecs: "av01.0.13M.08")
        let q116OK = makeVariant(quality: 116, width: 1440, height: 1080, frameRate: "60")
        let variants = [active4K60, q116OK]

        // Visible when locked via menu (.idle) or long-press lock (.locked)
        XCTAssertEqual(
            PlaybackRate3x1080p60MitigationPolicy.candidate(
                playbackRate: .x30, speedBoostPhase: .idle, isVideoMode: true,
                isSwitchingPlayQuality: false, activeVariant: active4K60, availableVariants: variants)?.id,
            q116OK.id)
        XCTAssertEqual(
            PlaybackRate3x1080p60MitigationPolicy.candidate(
                playbackRate: .x30, speedBoostPhase: .locked, isVideoMode: true,
                isSwitchingPlayQuality: false, activeVariant: active4K60, availableVariants: variants)?.id,
            q116OK.id)

        // Hidden for non-3x, temporary boost, restoring, audio-only, switching
        XCTAssertNil(
            PlaybackRate3x1080p60MitigationPolicy.candidate(
                playbackRate: .x20, speedBoostPhase: .idle, isVideoMode: true,
                isSwitchingPlayQuality: false, activeVariant: active4K60, availableVariants: variants))
        XCTAssertNil(
            PlaybackRate3x1080p60MitigationPolicy.candidate(
                playbackRate: .x30, speedBoostPhase: .boosting, isVideoMode: true,
                isSwitchingPlayQuality: false, activeVariant: active4K60, availableVariants: variants))
        XCTAssertNil(
            PlaybackRate3x1080p60MitigationPolicy.candidate(
                playbackRate: .x30, speedBoostPhase: .restoring, isVideoMode: true,
                isSwitchingPlayQuality: false, activeVariant: active4K60, availableVariants: variants))
        XCTAssertNil(
            PlaybackRate3x1080p60MitigationPolicy.candidate(
                playbackRate: .x30, speedBoostPhase: .locked, isVideoMode: false,
                isSwitchingPlayQuality: false, activeVariant: active4K60, availableVariants: variants))
        XCTAssertNil(
            PlaybackRate3x1080p60MitigationPolicy.candidate(
                playbackRate: .x30, speedBoostPhase: .locked, isVideoMode: true,
                isSwitchingPlayQuality: true, activeVariant: active4K60, availableVariants: variants))

        // Hidden when active is already 1080p60 or 4K30
        let active1080p60 = makeVariant(quality: 116, width: 1440, height: 1080, frameRate: "60")
        let active4K30 = makeVariant(quality: 120, width: 2880, height: 2160, frameRate: "30")
        XCTAssertNil(
            PlaybackRate3x1080p60MitigationPolicy.candidate(
                playbackRate: .x30, speedBoostPhase: .idle, isVideoMode: true,
                isSwitchingPlayQuality: false, activeVariant: active1080p60, availableVariants: variants))
        XCTAssertNil(
            PlaybackRate3x1080p60MitigationPolicy.candidate(
                playbackRate: .x30, speedBoostPhase: .idle, isVideoMode: true,
                isSwitchingPlayQuality: false, activeVariant: active4K30, availableVariants: variants))
    }

    func testRejectsIncompatibleCandidatesAndSupportsPortrait() {
        let active4K60 = makeVariant(quality: 120, width: 2160, height: 3840, frameRate: "60000/1001")
        let badPending = makeVariant(
            quality: 116, urlSuffix: "p", width: 1080, height: 1920, frameRate: "60", isPending: true)
        let badHDR = makeVariant(
            quality: 116, urlSuffix: "h", width: 1080, height: 1920, frameRate: "60", dynamicRange: .hdr10)
        let badFPS = makeVariant(quality: 116, urlSuffix: "f", width: 1080, height: 1920, frameRate: "30")
        let badUnplayable = makeVariant(
            quality: 116, urlSuffix: "u", width: 1080, height: 1920, frameRate: "60", playable: false)
        let badTooLarge = makeVariant(quality: 116, urlSuffix: "l", width: 1080, height: 2048, frameRate: "60")
        let goodPortrait = makeVariant(quality: 116, urlSuffix: "ok", width: 1080, height: 1920, frameRate: "59.94")

        let picked = PlaybackRate3x1080p60MitigationPolicy.candidate(
            playbackRate: .x30, speedBoostPhase: .locked, isVideoMode: true,
            isSwitchingPlayQuality: false, activeVariant: active4K60,
            availableVariants: [badPending, badHDR, badFPS, badUnplayable, badTooLarge, goodPortrait])
        XCTAssertEqual(picked?.id, goodPortrait.id)
    }

    func testRevalidatesCandidateIdentityAndBlocksDuplicateSwitch() {
        let active4K60 = makeVariant(quality: 120, width: 2880, height: 2160, frameRate: "60")
        let displayed = makeVariant(quality: 116, urlSuffix: "a", width: 1440, height: 1080, frameRate: "60")
        let replaced = makeVariant(quality: 116, urlSuffix: "b", width: 1440, height: 1080, frameRate: "60")

        XCTAssertFalse(
            PlaybackRate3x1080p60MitigationPolicy.canApplyTap(
                displayedCandidateID: displayed.id, freshCandidate: replaced))
        XCTAssertFalse(
            PlaybackRate3x1080p60MitigationPolicy.canApplyTap(
                displayedCandidateID: displayed.id, freshCandidate: nil))
        XCTAssertTrue(
            PlaybackRate3x1080p60MitigationPolicy.canApplyTap(
                displayedCandidateID: displayed.id, freshCandidate: displayed))
        XCTAssertNil(
            PlaybackRate3x1080p60MitigationPolicy.candidate(
                playbackRate: .x30, speedBoostPhase: .locked, isVideoMode: true,
                isSwitchingPlayQuality: true, activeVariant: active4K60, availableVariants: [active4K60, displayed]))
    }

    func testUsesCurrentIntentOnlyRespectsUserPauseDuringAsyncSwitch() {
        // Mitigation path: user pauses while async warmup runs -> must stay paused.
        XCTAssertFalse(
            VideoDetailViewModel.resolveManualSwitchShouldResumePlayback(
                initialIntent: true, currentIntent: false, usesCurrentIntentOnly: true))
        XCTAssertFalse(
            VideoDetailViewModel.resolveManualSwitchShouldResumePlayback(
                initialIntent: false, currentIntent: false, usesCurrentIntentOnly: true))
        XCTAssertTrue(
            VideoDetailViewModel.resolveManualSwitchShouldResumePlayback(
                initialIntent: false, currentIntent: true, usesCurrentIntentOnly: true))

        // Existing default behavior stays unchanged for other callers.
        XCTAssertTrue(
            VideoDetailViewModel.resolveManualSwitchShouldResumePlayback(
                initialIntent: true, currentIntent: false, usesCurrentIntentOnly: false))
    }
}
