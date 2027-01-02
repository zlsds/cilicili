import Foundation
import XCTest

@testable import CiliciliMac

@MainActor
final class Build1195MacRegressionTests: XCTestCase {

    private func makeAudioStream(base: String, backups: [String]) throws -> DASHStream {
        let payload: [String: Any] = [
            "id": 30280,
            "baseUrl": base,
            "backupUrl": backups,
            "bandwidth": 132000,
            "codecs": "mp4a.40.2",
            "mimeType": "audio/mp4",
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        return try JSONDecoder().decode(DASHStream.self, from: data)
    }

    func testAudioCDNPlannerParityAndUnobservedAudioProbeOnMac() throws {
        let scope = PlaybackCDNRouteHealthScope(networkClass: "wifi", protocolFamily: "automatic", networkGeneration: 195)
        let now = Date()
        let slowURL = URL(string: "https://upos-sz-estgoss.bilivideo.com/audio/m.m4s?os=upos")!
        let hintCosURL = URL(string: "https://upos-sz-mirrorcos.bilivideo.com/audio/m.m4s?os=upos")!
        let fastPriorURL = URL(string: "https://upos-sz-mirrorhw.bilivideo.com/audio/m.m4s?os=upos")!

        let stream = try makeAudioStream(
            base: slowURL.absoluteString,
            backups: [fastPriorURL.absoluteString, hintCosURL.absoluteString]
        )
        let model = PlaybackCDNRouteHealthModel()
        let hint = MPVDeclaredAutoHostHint(preference: .cos, isFresh: true, ageSeconds: 8, isVerifiedRealURL: true)
        let plan = MPVDeclaredAudioCandidatePlanner.plan(
            selectedStream: stream,
            selectedURL: slowURL,
            advertised: [stream],
            isAutomaticSelection: true,
            scope: scope,
            knownFailedHosts: [],
            preferredHealthyVideoHost: nil,
            prefersBackupAudioURL: false,
            hint: hint,
            slowStartupDemotedHosts: [slowURL.host!],
            healthSummary: { h, s in
                if h.lowercased() == fastPriorURL.host!.lowercased() {
                    return .empty(host: h.lowercased(), historicalPriorStartupMilliseconds: 105, historicalPriorSamples: 2)
                }
                return model.summary(host: h, scope: s, now: now)
            },
            isCellularNetwork: false,
            excludeBiliMCDN: true,
            now: now
        )
        XCTAssertEqual(plan.runnableURLs, [hintCosURL, fastPriorURL, slowURL])

        let emptyModel = PlaybackCDNRouteHealthModel()
        let unobserved = DesktopCatalog.unobservedUniqueHostDeclaredURLs(
            from: [hintCosURL],
            audioURLs: [slowURL, fastPriorURL],
            scope: scope,
            now: now,
            limit: 6,
            healthSummary: { host, s in emptyModel.summary(host: host, scope: s, now: now) }
        )
        XCTAssertEqual(Set(unobserved), Set([hintCosURL, slowURL, fastPriorURL]))
    }

    func testRelayWeakETagShortCircuitAndHedgeLoserRecordedTelemetryOnMac() {
        let bd1 = URL(string: "https://upos-sz-mirrorbd.bilivideo.com/upgcxcode/1/2/123-1-30080.m4s?sign=a")!
        let bd2 = URL(string: "https://upos-sz-mirrorbdb.bilivideo.com/upgcxcode/1/2/123-1-30080.m4s?sign=b")!
        let bd3 = URL(string: "https://upos-sz-mirrorbdo1.bilivideo.com/upgcxcode/1/2/123-1-30080.m4s?sign=c")!
        let hw = URL(string: "https://upos-sz-mirrorhw.bilivideo.com/upgcxcode/1/2/123-1-30080.m4s?sign=d")!
        let det206 = HLSRemoteDeterministicIdentityError(
            underlying: .invalidRangeResponse(statusCode: 206, url: bd1, range: .init(start: 0, endInclusive: 0))
        )

        XCTAssertTrue(
            MPVStableVideoRangeRelay.shouldSkipSameFamilyDeterministicIdentityBackup(
                primaryURL: bd1, primaryError: det206, primaryDeterministic: true,
                backupURL: bd2, hedgeFailure: (det206, true), candidateURL: bd3
            )
        )
        XCTAssertFalse(
            MPVStableVideoRangeRelay.shouldSkipSameFamilyDeterministicIdentityBackup(
                primaryURL: bd1, primaryError: det206, primaryDeterministic: true,
                backupURL: bd2, hedgeFailure: (det206, true), candidateURL: hw
            )
        )

        let cache = MPVRelayWeakETagHintCache()
        let now = Date(timeIntervalSince1970: 2_000_000)
        cache.recordHTTP206NoStrongETag(url: bd1, networkGeneration: 3, now: now)
        XCTAssertTrue(cache.hasFreshNoStrongETag(url: bd1, networkGeneration: 3, now: now.addingTimeInterval(599)))
        XCTAssertFalse(cache.hasFreshNoStrongETag(url: bd1, networkGeneration: 3, now: now.addingTimeInterval(601)))

        var snap = MPVStableVideoRangeRelay.TelemetrySnapshot()
        snap.hedgeTelemetry.winnerRole = "hedgedBackup"
        snap.hedgeTelemetry.hedgeLoserRecorded = true
        XCTAssertEqual(snap.hedgeTelemetry.diagFields["hedgeLoserRecorded"] as? Int, 1)
        XCTAssertTrue(snap.startLogMessage(isAutomatic: true).contains("hedgeLoserRecorded=1"))
    }

    func testStartupTapV1RecordsLocalAudioVerifiedObservedBooleanEvidence() throws {
        var emitted: [[String: String]] = []
        var clock = 100.0
        let ledger = StartupTapMeasurementLedger(
            clock: { clock },
            eventSink: { emitted.append($0) },
            notificationCenter: nil
        )
        let owner = UUID()
        let intent = try XCTUnwrap(ledger.begin(bvid: "BV1195Test", cid: 42, source: "macBench", at: clock, ownerID: owner))
        let claimed = try XCTUnwrap(ledger.claim(bvid: "BV1195Test", cid: 42, at: clock, ownerID: owner))
        XCTAssertEqual(claimed, intent)
        XCTAssertTrue(ledger.bind(claimed, bvid: "BV1195Test", cid: 42))
        let attempt = try XCTUnwrap(ledger.beginAttempt(claimed, bvid: "BV1195Test"))
        ledger.evidence(claimed, attempt: attempt, values: ["localAudioVerifiedObserved": "false"])
        ledger.evidence(claimed, attempt: attempt, values: ["localAudioVerifiedObserved": "true"])
        clock += 0.35
        ledger.complete(claimed, attempt: attempt, presentedAt: clock, armedAt: clock - 0.1, observedAt: clock)

        let qualified = try XCTUnwrap(emitted.last(where: { $0["phase"] == "qualifiedDrawable" }))
        XCTAssertEqual(qualified["localAudioVerifiedObserved"], "true")
    }
}
