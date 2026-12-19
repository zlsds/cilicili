import XCTest

@testable import bili

final class PlaybackCDNProbeIsolationTests: XCTestCase {
    func testNetworkTransitionAndABERejectStaleProbeContexts() {
        var gate = PlaybackCDNProbeEpochGate()
        let wifi = "wifi|automatic"
        let cellular = "cellular|automatic"
        let first = gate.makeContext(contextKey: wifi, networkGeneration: 0)
        XCTAssertTrue(gate.accepts(first, currentContextKey: wifi, currentNetworkGeneration: 0))
        XCTAssertFalse(gate.accepts(first, currentContextKey: cellular, currentNetworkGeneration: 1))
        XCTAssertFalse(gate.accepts(first, currentContextKey: wifi, currentNetworkGeneration: 2))
        let next = gate.makeContext(contextKey: wifi, networkGeneration: 2)
        XCTAssertTrue(gate.accepts(next, currentContextKey: wifi, currentNetworkGeneration: 2))
        XCTAssertFalse(gate.accepts(next, currentContextKey: wifi, currentNetworkGeneration: 3))
    }

    func testContextEpochChangeRejectsOldContext() {
        var gate = PlaybackCDNProbeEpochGate()
        let before = gate.makeContext(contextKey: "wifi|automatic", networkGeneration: 3)
        gate.noteNetworkContextChange()
        let after = gate.makeContext(contextKey: "wifi|ipv6Only", networkGeneration: 3)
        XCTAssertFalse(gate.accepts(before, currentContextKey: "wifi|ipv6Only", currentNetworkGeneration: 3))
        XCTAssertTrue(gate.accepts(after, currentContextKey: "wifi|ipv6Only", currentNetworkGeneration: 3))
    }

    func testSelectedAndServingStaySeparateAndNeverStoreSignedQuery() throws {
        let signedVideo = try XCTUnwrap(
            URL(string: "https://upos-sz-mirrorali.bilivideo.com/upgcxcode/a.m4s?deadline=1&sign=video-secret"))
        let signedAudio = try XCTUnwrap(
            URL(string: "https://upos-tf-all-hz.bilivideo.com/upgcxcode/a.m4s?sign=audio-secret"))
        let attribution = PlaybackCDNRouteAttribution(
            engineName: "MPV", selectedVideoURL: signedVideo, selectedAudioURL: signedAudio,
            observedVideoServingURL: URL(string: "https://upos-sz-mirror08h.bilivideo.com/v?sign=x"))
        XCTAssertEqual(attribution.selectedVideo.host, "upos-sz-mirrorali.bilivideo.com")
        XCTAssertEqual(attribution.selectedAudio.host, "upos-tf-all-hz.bilivideo.com")
        XCTAssertEqual(attribution.selectedVideo.evidence, .selected)
        XCTAssertEqual(attribution.servingVideo.evidence, .unknown)
        XCTAssertNil(attribution.servingVideo.host)
        XCTAssertTrue(attribution.servingVideoText.contains("未观测"))
        XCTAssertFalse(attribution.selectedVideoText.contains("sign"))
        XCTAssertFalse(attribution.selectedAudioText.contains("sign"))
    }

    func testObservedServingKeepsAudioAndVideoSeparateWithoutQuery() throws {
        let video = try XCTUnwrap(URL(string: "https://upos-sz-mirrorali.bilivideo.com/v.m4s?sign=v-secret"))
        let audio = try XCTUnwrap(URL(string: "https://upos-tf-all-hz.bilivideo.com/a.m4s?sign=a-secret"))
        let servingVideo = try XCTUnwrap(
            URL(string: "https://upos-sz-mirror08h.bilivideo.com/redirected.m4s?deadline=2&sign=secret"))
        let attribution = PlaybackCDNRouteAttribution(
            engineName: "AVPlayer / 系统解码", selectedVideoURL: video, selectedAudioURL: audio,
            observedVideoServingURL: servingVideo)
        XCTAssertEqual(attribution.servingVideo.host, "upos-sz-mirror08h.bilivideo.com")
        XCTAssertEqual(attribution.servingVideo.evidence, .observedServing)
        XCTAssertEqual(attribution.servingAudio.evidence, .unknown)
        XCTAssertFalse(attribution.servingVideoText.contains("sign"))
        XCTAssertFalse(attribution.servingVideoText.contains("deadline"))
    }

    func testOfflineControlsSingleBadAllBadAndHealthyKeepsRecommendationStable() {
        let previous = snapshot(recommended: .ali, results: [result(.ali, elapsed: 180)])
        let singleBad = snapshot(
            recommended: .cos, results: [result(.cos, elapsed: 210), result(.ali, elapsed: 180, succeeded: false)])
        XCTAssertEqual(singleBad.stabilizedRecommendation(previous: previous).recommendedPreference, .cos)

        let allBad = snapshot(
            recommended: nil,
            results: [result(.ali, elapsed: 120, succeeded: false), result(.cos, elapsed: 130, succeeded: false)])
        let allBadStabilized = allBad.stabilizedRecommendation(previous: previous)
        XCTAssertEqual(allBadStabilized.recommendedPreference, .ali)
        XCTAssertTrue(allBadStabilized.result(for: .ali)?.isActionableForPlaybackRecommendation == true)

        let healthy = snapshot(recommended: .cos, results: [result(.cos, elapsed: 165), result(.ali, elapsed: 180)])
        XCTAssertEqual(healthy.stabilizedRecommendation(previous: previous).recommendedPreference, .ali)
    }

    private func snapshot(recommended: PlaybackCDNPreference?, results: [PlaybackCDNProbeResult])
        -> PlaybackCDNProbeSnapshot
    {
        PlaybackCDNProbeSnapshot(
            probedAt: Date(timeIntervalSince1970: 1_000), recommendedPreference: recommended, results: results)
    }

    private func result(_ preference: PlaybackCDNPreference, elapsed: Int, succeeded: Bool = true)
        -> PlaybackCDNProbeResult
    {
        PlaybackCDNProbeResult(
            preference: preference, elapsedMilliseconds: elapsed, didSucceed: succeeded,
            errorDescription: succeeded ? nil : "failed", probeMode: .realPlaybackURL)
    }
}
