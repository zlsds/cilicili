import XCTest
@testable import bili

@MainActor final class HLSAudioBootstrapRetryTests: XCTestCase {
    private enum Failure: Error { case video, audio }
    func testOnlyAudioFailureAdvancesAudioRepresentation() async throws {
        var tried: [Int] = []
        let chosen = try await BiliHLSManifestBuilder.resolveAudioBridge(count: 3, eligible: true) { i in
            tried.append(i)
            if i == 0 { throw HLSAudioBootstrapFailure(cause: Failure.audio) }
            return i
        }
        XCTAssertEqual(chosen, 1)
        XCTAssertEqual(tried, [0, 1])
        tried = []
        do {
            _ = try await BiliHLSManifestBuilder.resolveAudioBridge(count: 3, eligible: true) { i -> Int in
                tried.append(i); throw Failure.video
            }
            XCTFail("expected original video failure")
        } catch Failure.video {}
        XCTAssertEqual(tried, [0])
    }
    func testExhaustedSharedAudioStopsAndHealthyPrimaryDoesNotRetry() async throws {
        var tried: [Int] = []
        do {
            _ = try await BiliHLSManifestBuilder.resolveAudioBridge(count: 2, eligible: true) { i -> Int in
                tried.append(i); throw HLSAudioBootstrapFailure(cause: Failure.audio)
            }
            XCTFail("expected terminal audio error")
        } catch is HLSAudioRoutesExhausted {}
        XCTAssertEqual(tried, [0, 1])
        tried = []
        _ = try await BiliHLSManifestBuilder.resolveAudioBridge(count: 3, eligible: true) { i in tried.append(i); return i }
        XCTAssertEqual(tried, [0])
    }
}
