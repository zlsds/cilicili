import XCTest
@testable import bili

final class SponsorBlockServerRegistryTests: XCTestCase {
    func testBundledFallbackHas12ValidNodes() {
        let snapshot = SponsorBlockServerRegistry.sanitize(snapshot: .bundledFallback)
        XCTAssertEqual(snapshot.schemaVersion, 4)
        XCTAssertEqual(snapshot.servers.count, 12)
        XCTAssertEqual(snapshot.servers.filter { $0.role == .primary }.count, 2)
        XCTAssertEqual(snapshot.servers.filter { $0.role == .mirror }.count, 10)
    }

    func testSanitizeTrimsTrailingSlashFiltersRetiredAndDeduplicates() throws {
        let mirrorNode = SponsorBlockServerListSnapshot.bundledFallback.servers[2]
        let rawWithSlash = mirrorNode.url + "/"
        let retiredPrimary = SponsorBlockServerNode(
            url: "https://bsbsb.top/api", role: .primary, region: "CN", mode: .readWrite)
        let dupA = SponsorBlockServerNode(
            url: rawWithSlash, role: .mirror, region: mirrorNode.region, mode: mirrorNode.mode)
        let dupB = SponsorBlockServerNode(
            url: mirrorNode.url, role: .mirror, region: mirrorNode.region, mode: mirrorNode.mode)

        let rawSnapshot = SponsorBlockServerListSnapshot(
            schemaVersion: 4,
            updatedAt: "2026-12-20T00:00:00Z",
            servers: [dupA, dupB, retiredPrimary])
        let sanitized = SponsorBlockServerRegistry.sanitize(snapshot: rawSnapshot)
        XCTAssertEqual(sanitized.servers.count, 1)
        XCTAssertEqual(sanitized.servers[0].apiBaseURL, mirrorNode.apiBaseURL)
    }

    func testAutoRoutingPrefersPrimariesThenLowestLatencyAndSkipsCooldown() async throws {
        let registry = SponsorBlockServerRegistry(
            cacheFileURL: nil,
            registryURLs: [],
            cacheTTL: 43_200,
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )
        let prts = SponsorBlockServerPolicy.defaultBaseURL
        let mirrors = SponsorBlockServerListSnapshot.bundledFallback.servers.filter { $0.role == .mirror }
        let mirrorFast = try XCTUnwrap(mirrors[0].apiBaseURL)
        let mirrorSlow = try XCTUnwrap(mirrors[1].apiBaseURL)

        await registry.recordFailure(for: prts)
        await registry.recordSuccess(for: mirrorSlow, latencyMilliseconds: 240)
        await registry.recordSuccess(for: mirrorFast, latencyMilliseconds: 35)

        let ordered = await registry.orderedAutoServerURLs(forWrite: false)
        XCTAssertFalse(ordered.contains(prts))
        XCTAssertEqual(ordered.first, SponsorBlockServerPolicy.backupBaseURL)
        if let fastIndex = ordered.firstIndex(of: mirrorFast), let slowIndex = ordered.firstIndex(of: mirrorSlow) {
            XCTAssertLessThan(fastIndex, slowIndex)
        } else {
            XCTFail("Expected both probed mirrors in ordered list")
        }
    }

    func testWriteRoutingSkipsReadOnlyNodes() async throws {
        let primaryURL = SponsorBlockServerPolicy.defaultBaseURL
        let backupURL = SponsorBlockServerPolicy.backupBaseURL
        let snapshot = SponsorBlockServerListSnapshot(
            schemaVersion: 4,
            updatedAt: "2026-12-20T00:00:00Z",
            servers: [
                SponsorBlockServerNode(url: primaryURL.absoluteString, role: .primary, region: "SG", mode: .readOnly),
                SponsorBlockServerNode(url: backupURL.absoluteString, role: .mirror, region: "CF", mode: .readWrite),
            ])
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let cacheFile = tempDir.appendingPathComponent("cache.json")
        struct Payload: Encodable {
            let snapshot: SponsorBlockServerListSnapshot
            let etagsByURL: [String: String]
            let fetchedAt: Date
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let encoded = try encoder.encode(
            Payload(snapshot: snapshot, etagsByURL: [:], fetchedAt: Date(timeIntervalSinceReferenceDate: 1_700_000_000)))
        try encoded.write(to: cacheFile)

        let registry = SponsorBlockServerRegistry(
            cacheFileURL: cacheFile,
            registryURLs: [],
            cacheTTL: 43_200,
            now: { Date(timeIntervalSinceReferenceDate: 1_700_000_000) }
        )
        let isRO = await registry.isReadOnly(serverBaseURL: primaryURL)
        XCTAssertTrue(isRO)
        let writeChain = await registry.orderedAutoServerURLs(forWrite: true)
        XCTAssertEqual(writeChain, [backupURL])
    }
}
