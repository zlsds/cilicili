import Foundation
import XCTest

@testable import bili

final class MPV3xZeroStutterOptimizationTests: XCTestCase {
    // MARK: - Default Codec Preference (HEVC-first)

    func testDefaultCodecOrderPrefersHEVCBeforeH264BeforeAV1WhenAV1Supported() {
        let preference = VideoCodecPreference.defaultPreference(supportsAV1Decode: true)
        XCTAssertEqual(preference.codecOrder, [.hevc, .h264, .av1])

        let h264 = makeStream(codecs: "avc1.64002a", bandwidth: 8_000)
        let hevc = makeStream(codecs: "hev1.1.6.L120.90", bandwidth: 12_000)
        let av1 = makeStream(codecs: "av01.0.08M.08", bandwidth: 6_000)

        let selected = CoreVideoPlayerManager.selectBestStream(
            from: [av1, h264, hevc],
            preference: preference,
            supportsAV1HardwareDecode: true)
        XCTAssertEqual(selected?.codecs, hevc.codecs)

        let fallbackToH264 = CoreVideoPlayerManager.selectBestStream(
            from: [av1, h264],
            preference: preference,
            supportsAV1HardwareDecode: true)
        XCTAssertEqual(fallbackToH264?.codecs, h264.codecs)

        let fallbackToAV1 = CoreVideoPlayerManager.selectBestStream(
            from: [av1],
            preference: preference,
            supportsAV1HardwareDecode: true)
        XCTAssertEqual(fallbackToAV1?.codecs, av1.codecs)
    }

    func testDefaultCodecOrderOmitsAV1WhenUnsupported() {
        let preference = VideoCodecPreference.defaultPreference(supportsAV1Decode: false)
        XCTAssertEqual(preference.codecOrder, [.hevc, .h264])
        XCTAssertFalse(preference.codecOrder.contains(.av1))
    }

    func testStoredUnsetAndAutoDefaultToHEVCFirstWhileExplicitAV1StillWins() {
        let suiteName = "MPV3xZeroStutterOptimizationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(
            VideoCodecPreference.stored(in: defaults, supportsAV1Decode: true).codecOrder,
            [.hevc, .h264, .av1])
        XCTAssertNil(defaults.object(forKey: VideoCodecPreference.storageKey))

        defaults.set("auto", forKey: VideoCodecPreference.storageKey)
        XCTAssertEqual(
            VideoCodecPreference.stored(in: defaults, supportsAV1Decode: true).codecOrder,
            [.hevc, .h264, .av1])
        XCTAssertEqual(defaults.string(forKey: VideoCodecPreference.storageKey), "hevc,h264,av1")

        defaults.set("preferAV1", forKey: VideoCodecPreference.storageKey)
        let explicitAV1 = VideoCodecPreference.stored(in: defaults, supportsAV1Decode: true)
        XCTAssertEqual(explicitAV1.codecOrder, [.av1, .hevc, .h264])
        let h264 = makeStream(codecs: "avc1.64002a", bandwidth: 8_000)
        let hevc = makeStream(codecs: "hev1.1.6.L120.90", bandwidth: 12_000)
        let av1 = makeStream(codecs: "av01.0.08M.08", bandwidth: 6_000)
        XCTAssertEqual(
            CoreVideoPlayerManager.selectBestStream(
                from: [h264, hevc, av1],
                preference: explicitAV1,
                supportsAV1HardwareDecode: true)?.codecs,
            av1.codecs)

        XCTAssertEqual(
            VideoCodecPreference.stored(in: defaults, supportsAV1Decode: false).codecOrder,
            [.hevc, .h264])
    }

    // MARK: - gpu-next Lightweight Startup Options

    func testGPUNextEfficiencyPolicyContainsAllSevenLightweightOptions() {
        let options = MPVGPUNextEfficiencyPolicy.startupOptions
        XCTAssertEqual(options.count, 7)

        let expected: [(String, String)] = [
            ("scale", "bilinear"),
            ("dscale", "bilinear"),
            ("cscale", "bilinear"),
            ("dither", "no"),
            ("deband", "no"),
            ("correct-downscaling", "no"),
            ("sigmoid-upscaling", "no"),
        ]
        for (index, pair) in expected.enumerated() {
            XCTAssertEqual(options[index].0, pair.0)
            XCTAssertEqual(options[index].1, pair.1)
        }
    }

    // MARK: - Rate-Scaled Cache & Hysteresis

    func testDemuxerBufferPolicyScalesCacheAndHysteresisOnNormalMode() {
        let base = MPVDemuxerBufferPolicy.configuration(prefersConservativePlayback: false)
        XCTAssertEqual(base.cacheSecs, 20)
        XCTAssertEqual(base.hysteresisSecs, 13)

        let c1x = MPVDemuxerBufferPolicy.cacheSecs(baseSecs: base.cacheSecs, playbackRate: 1.0, prefersConservativePlayback: false)
        XCTAssertEqual(c1x, 20)
        XCTAssertEqual(MPVDemuxerBufferPolicy.hysteresisSecs(cacheSecs: c1x), 13)

        let c2x = MPVDemuxerBufferPolicy.cacheSecs(baseSecs: base.cacheSecs, playbackRate: 2.0, prefersConservativePlayback: false)
        XCTAssertEqual(c2x, 40)
        XCTAssertEqual(MPVDemuxerBufferPolicy.hysteresisSecs(cacheSecs: c2x), 27)

        let c3x = MPVDemuxerBufferPolicy.cacheSecs(baseSecs: base.cacheSecs, playbackRate: 3.0, prefersConservativePlayback: false)
        XCTAssertEqual(c3x, 60)
        XCTAssertEqual(MPVDemuxerBufferPolicy.hysteresisSecs(cacheSecs: c3x), 40)

        let c4x = MPVDemuxerBufferPolicy.cacheSecs(baseSecs: base.cacheSecs, playbackRate: 4.0, prefersConservativePlayback: false)
        XCTAssertEqual(c4x, 60)
        XCTAssertEqual(MPVDemuxerBufferPolicy.hysteresisSecs(cacheSecs: c4x), 40)

        let cSlow = MPVDemuxerBufferPolicy.cacheSecs(baseSecs: base.cacheSecs, playbackRate: 0.5, prefersConservativePlayback: false)
        XCTAssertEqual(cSlow, 20)
        let cNaN = MPVDemuxerBufferPolicy.cacheSecs(baseSecs: base.cacheSecs, playbackRate: .nan, prefersConservativePlayback: false)
        XCTAssertEqual(cNaN, 20)
    }

    func testDemuxerBufferPolicyScalesCacheAndHysteresisOnConservativeMode() {
        let base = MPVDemuxerBufferPolicy.configuration(prefersConservativePlayback: true)
        XCTAssertEqual(base.cacheSecs, 12)
        XCTAssertEqual(base.hysteresisSecs, 8)

        let c1x = MPVDemuxerBufferPolicy.cacheSecs(baseSecs: base.cacheSecs, playbackRate: 1.0, prefersConservativePlayback: true)
        XCTAssertEqual(c1x, 12)
        XCTAssertEqual(MPVDemuxerBufferPolicy.hysteresisSecs(cacheSecs: c1x), 8)

        let c2x = MPVDemuxerBufferPolicy.cacheSecs(baseSecs: base.cacheSecs, playbackRate: 2.0, prefersConservativePlayback: true)
        XCTAssertEqual(c2x, 24)
        XCTAssertEqual(MPVDemuxerBufferPolicy.hysteresisSecs(cacheSecs: c2x), 16)

        let c3x = MPVDemuxerBufferPolicy.cacheSecs(baseSecs: base.cacheSecs, playbackRate: 3.0, prefersConservativePlayback: true)
        XCTAssertEqual(c3x, 30)
        XCTAssertEqual(MPVDemuxerBufferPolicy.hysteresisSecs(cacheSecs: c3x), 20)

        XCTAssertEqual(MPVDemuxerBufferPolicy.hysteresisSecs(cacheSecs: 1), 4)
        XCTAssertEqual(MPVDemuxerBufferPolicy.hysteresisSecs(cacheSecs: 5), 4)
        XCTAssertEqual(MPVDemuxerBufferPolicy.hysteresisSecs(cacheSecs: 6), 4)
    }

    private func makeStream(codecs: String, bandwidth: Int = 1_000) -> DashStream {
        DashStream(
            id: 80,
            url: URL(string: "https://upos.example.test/\(UUID().uuidString).m4s")!,
            bandwidth: bandwidth,
            codecs: codecs,
            width: 1920,
            height: 1080,
            mimeType: "video/mp4")
    }
}
