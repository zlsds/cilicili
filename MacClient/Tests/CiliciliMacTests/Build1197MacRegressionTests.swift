import Foundation
import XCTest

@testable import CiliciliMac

@MainActor
final class Build1197MacRegressionTests: XCTestCase {

    func testSharedProbeURLSessionLeaseRejectsInvalidatedReadsWithoutCrash() async throws {
        let session = SharedPlaybackTransport.makePlaybackCDNProbeSession(speedTest: true)
        let lease = SharedProbeURLSessionLease(session: session)
        lease.invalidate()

        let request = URLRequest(url: URL(string: "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/1/2/1197-mac.m4s")!)
        do {
            _ = try await lease.read(request, limit: 1)
            XCTFail("Expected CancellationError after lease.invalidate()")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testRecommendedSnapshotStructuredTimeoutCancellationDrainOnMac() async throws {
        let probeURL = URL(string: "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/1/2/1197-mac-cancel.m4s?os=upos")!
        for _ in 0..<8 {
            let task = Task(priority: .utility) {
                let lease = SharedProbeURLSessionLease(
                    session: SharedPlaybackTransport.makePlaybackCDNProbeSession(speedTest: true))
                defer { lease.invalidate() }
                _ = await PlaybackCDNProbeService.$prefixReader.withValue({ req, count, bare in
                    try await Task.sleep(nanoseconds: 50_000_000)
                    try Task.checkCancellation()
                    return try await lease.read(req, limit: count, smallBareHostLimit: bare)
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
            task.cancel()
            await task.value
        }
    }
}
