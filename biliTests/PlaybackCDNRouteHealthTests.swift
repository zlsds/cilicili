import XCTest

@testable import bili

final class PlaybackCDNRouteHealthTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 2_000_000)
    private let wifiScope = PlaybackCDNRouteHealthScope(networkClass: "wifi")
    private let unknownScope = PlaybackCDNRouteHealthScope(networkClass: "unknown")
    private let cellularScope = PlaybackCDNRouteHealthScope(networkClass: "cellular")
    private let hosts = [
        "upos-sz-mirrorali.bilivideo.com", "upos-sz-mirror08h.bilivideo.com", "upos-sz-mirrorcos.bilivideo.com",
    ]

    func testNoHistoryKeepsExistingOrder() {
        var model = PlaybackCDNRouteHealthModel()
        let urls = hosts.map { url($0) }
        XCTAssertEqual(
            model.orderedURLs(urls, fallbackOrder: [urls[1], urls[0], urls[2]], scope: wifiScope, now: now),
            [urls[1], urls[0], urls[2]])
    }

    func testStablePrimaryIsNotDemotedForSlightlyFasterChallenger() {
        var model = PlaybackCDNRouteHealthModel()
        addSamples(&model, host: hosts[0], count: 6, startupMs: 480)
        addSamples(&model, host: hosts[1], count: 6, startupMs: 300)
        let urls = hosts.map { url($0) }
        XCTAssertEqual(model.orderedURLs(urls, scope: wifiScope, now: now).first, urls[0])
    }

    func testPersistentlyDegradedPrimaryPromotesTrustedStableCandidate() {
        var model = PlaybackCDNRouteHealthModel()
        addSamples(&model, host: hosts[0], count: 3, startupMs: 2_300, slow: true, buffered: true)
        model.record(sample(hosts[0], minutesAgo: 2, succeeded: false), scope: wifiScope, now: now)
        addSamples(&model, host: hosts[1], count: 4, startupMs: 320)
        addSamples(&model, host: hosts[2], count: 4, startupMs: 330)
        let urls = hosts.map { url($0) }
        XCTAssertEqual(model.orderedURLs(urls, scope: wifiScope, now: now).first, urls[1])
    }

    func testAllSlowKeepsExistingOrderWithoutThrash() {
        var model = PlaybackCDNRouteHealthModel()
        for host in hosts { addSamples(&model, host: host, count: 4, startupMs: 2_500, slow: true, buffered: true) }
        let urls = hosts.map { url($0) }
        XCTAssertEqual(model.orderedURLs(urls, scope: wifiScope, now: now), urls)
    }

    func testSingleFailureOrSingleSampleDoesNotReorder() {
        var model = PlaybackCDNRouteHealthModel()
        model.record(sample(hosts[0], minutesAgo: 1, succeeded: false), scope: wifiScope, now: now)
        addSamples(&model, host: hosts[1], count: 4, startupMs: 300)
        let urls = hosts.map { url($0) }
        XCTAssertEqual(model.orderedURLs(urls, scope: wifiScope, now: now), urls)
    }

    func testUnknownNetworkKeepsExistingOrder() {
        var model = PlaybackCDNRouteHealthModel()
        addSamples(&model, host: hosts[0], count: 4, startupMs: 2_400, slow: true, buffered: true)
        addSamples(&model, host: hosts[1], count: 4, startupMs: 300)
        let urls = hosts.map { url($0) }
        XCTAssertEqual(model.orderedURLs(urls, scope: unknownScope, now: now), urls)
    }

    func testTrustedEvidenceRequiresCandidateSamplesAndKeepsHealthyPrimary() {
        var model = PlaybackCDNRouteHealthModel()
        addSamples(&model, host: hosts[0], count: 4, startupMs: 350)
        addSamples(&model, host: hosts[1], count: 4, startupMs: 280)
        let urls = hosts.map { url($0) }
        XCTAssertTrue(model.hasTrustedEvidence(urls, scope: wifiScope, now: now))
        XCTAssertEqual(model.orderedURLs(urls, fallbackOrder: urls, scope: wifiScope, now: now).first, urls[0])
        var empty = PlaybackCDNRouteHealthModel()
        XCTAssertFalse(empty.hasTrustedEvidence(urls, scope: wifiScope, now: now))
        addSamples(&empty, host: hosts[0], count: 1, startupMs: 300)
        XCTAssertFalse(empty.hasTrustedEvidence(urls, scope: wifiScope, now: now))
    }

    func testRecentWindowAndTTLExpireOldDegradation() {
        var model = PlaybackCDNRouteHealthModel()
        for minutesAgo in [180.0, 240.0] {
            model.record(sample(hosts[0], minutesAgo: minutesAgo, startupMs: 350), scope: wifiScope, now: now)
        }
        for index in 0..<2 {
            model.record(sample(hosts[0], minutesAgo: Double(index + 1), succeeded: false), scope: wifiScope, now: now)
        }
        addSamples(&model, host: hosts[1], count: 4, startupMs: 300)
        let urls = hosts.map { url($0) }
        XCTAssertEqual(model.orderedURLs(urls, scope: wifiScope, now: now).first, urls[1])
        let later = now.addingTimeInterval(90 * 60)
        for index in 0..<4 {
            model.record(
                sample(hosts[1], minutesAgo: -Double(35 + index), startupMs: 2_400, slow: true, buffered: true),
                scope: wifiScope, now: later)
        }
        XCTAssertEqual(model.orderedURLs(urls, fallbackOrder: urls, scope: wifiScope, now: later).first, urls[1])
        let recoveryTime = later.addingTimeInterval(60)
        // Marginal >= 250ms startups must NOT clear degradation / trigger recovery.
        model.record(sample(hosts[0], minutesAgo: -1, startupMs: 300), scope: wifiScope, now: recoveryTime)
        model.record(sample(hosts[0], minutesAgo: -2, startupMs: 310), scope: wifiScope, now: recoveryTime)
        XCTAssertEqual(
            model.orderedURLs(urls, fallbackOrder: urls, scope: wifiScope, now: recoveryTime).first, urls[1])
        // Two genuinely fast (< 250ms) startups recover the primary.
        model.record(sample(hosts[0], minutesAgo: -3, startupMs: 180), scope: wifiScope, now: recoveryTime)
        XCTAssertEqual(
            model.orderedURLs(urls, fallbackOrder: urls, scope: wifiScope, now: recoveryTime).first, urls[1])
        model.record(sample(hosts[0], minutesAgo: -4, startupMs: 175), scope: wifiScope, now: recoveryTime)
        XCTAssertEqual(
            model.orderedURLs(urls, fallbackOrder: urls, scope: wifiScope, now: recoveryTime).first, urls[0])
        var stale = PlaybackCDNRouteHealthModel()
        for _ in 0..<4 {
            stale.record(sample(hosts[0], minutesAgo: 26 * 60, succeeded: false), scope: wifiScope, now: now)
        }
        XCTAssertEqual(stale.summary(host: hosts[0], scope: wifiScope, now: now).trustedSamples, 0)
    }

    func testDegradedStickyHostIsDropped() {
        var model = PlaybackCDNRouteHealthModel()
        for index in 0..<4 {
            model.record(sample(hosts[0], minutesAgo: Double(index + 1), succeeded: false), scope: wifiScope, now: now)
        }
        addSamples(&model, host: hosts[1], count: 4, startupMs: 300)
        let urls = hosts.map { url($0) }
        XCTAssertEqual(model.orderedURLs(urls, fallbackOrder: urls, scope: wifiScope, now: now).first, urls[1])
        addSamples(&model, host: hosts[1], count: 3, startupMs: 2_400, slow: true, buffered: true)
        addSamples(&model, host: hosts[2], count: 4, startupMs: 320)
        XCTAssertEqual(model.orderedURLs(urls, fallbackOrder: urls, scope: wifiScope, now: now).first, urls[2])
    }

    func testScopeSeparatesProtocolAndGeneration() {
        let wifi = PlaybackCDNRouteHealthScope(
            networkClass: "wifi", protocolFamily: "automatic", networkGeneration: 1)
        let ipv4 = PlaybackCDNRouteHealthScope(
            networkClass: "wifi", protocolFamily: "ipv4Only", networkGeneration: 1)
        let nextNetwork = PlaybackCDNRouteHealthScope(
            networkClass: "wifi", protocolFamily: "automatic", networkGeneration: 2)
        var model = PlaybackCDNRouteHealthModel()
        for index in 0..<4 {
            model.record(
                sample(hosts[0], minutesAgo: Double(index + 1), succeeded: false), scope: wifi, now: now)
        }
        XCTAssertTrue(model.hasDegradedServingEvidence(host: hosts[0], scope: wifi, now: now))
        XCTAssertFalse(model.hasDegradedServingEvidence(host: hosts[0], scope: ipv4, now: now))
        XCTAssertFalse(model.hasDegradedServingEvidence(host: hosts[0], scope: nextNetwork, now: now))
    }

    func testStorePersistsHostOnlyAndSeparatesNetworks() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "cdn-route-health-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PlaybackCDNRouteHealthStore(directory: directory)
        store.record(
            url: url(hosts[0], path: "a.m4s?sign=secret"), scope: wifiScope, succeeded: true, isStartup: true,
            slowStartup: true, buffered: true, startupMilliseconds: 2_400, now: now)
        let wifi = store.summary(host: hosts[0], scope: wifiScope, now: now)
        let cellular = store.summary(host: hosts[0], scope: cellularScope, now: now)
        XCTAssertEqual(wifi.trustedSamples, 1)
        XCTAssertEqual(cellular.trustedSamples, 0)
        XCTAssertFalse(wifi.host.contains("sign"))
        store.resetForTesting()
        XCTAssertEqual(store.summary(host: hosts[0], scope: wifiScope, now: now).trustedSamples, 0)
    }

    func testLatencyOutweighsSampleVolumeAndObservedSlowHostNeverPinsAboveCleanMirrors() {
        let scope = PlaybackCDNRouteHealthScope(networkClass: "wifi", protocolFamily: "automatic", networkGeneration: 42)
        let slowCos = "upos-sz-mirrorcos.bilivideo.com"
        let fastHw = "upos-sz-mirrorhw.bilivideo.com"
        let cleanUnobserved = "upos-sz-mirrorhwo1.bilivideo.com"
        let sparseSlowEst = "upos-sz-estgoss.bilivideo.com"
        var model = PlaybackCDNRouteHealthModel()

        // 12 clean-but-240ms samples vs 3 clean 120ms samples: real latency beats sample volume.
        for i in 0..<12 {
            model.record(sample(slowCos, minutesAgo: Double(i + 1), startupMs: 240, slow: false), scope: scope, now: now)
        }
        for i in 0..<3 {
            model.record(sample(fastHw, minutesAgo: Double(i + 1), startupMs: 120, slow: false), scope: scope, now: now)
        }
        let cos240Summary = model.summary(host: slowCos, scope: scope, now: now)
        let hw120Summary = model.summary(host: fastHw, scope: scope, now: now)
        XCTAssertLessThan(hw120Summary.score, cos240Summary.score)

        // Observed-slow host (>= 250ms, even with only 2 samples so not degraded) must NOT pin above clean unobserved mirrors.
        for i in 0..<2 {
            model.record(sample(sparseSlowEst, minutesAgo: Double(i + 1), startupMs: 310, slow: true), scope: scope, now: now)
        }
        let lookup: (String, PlaybackCDNRouteHealthScope) -> PlaybackCDNRouteHealthSummary = { host, s in
            model.summary(host: host, scope: s, now: self.now)
        }
        let plan = MPVDeclaredAutoRoutePlan.resolve(
            primary: url(sparseSlowEst),
            backups: [url(cleanUnobserved), url(fastHw)],
            requestedPreference: .automatic,
            scope: scope,
            healthSummary: lookup,
            isCellularNetwork: false,
            excludeBiliMCDN: true,
            now: now)
        XCTAssertEqual(plan.orderedURLs, [url(fastHw), url(cleanUnobserved), url(sparseSlowEst)])
    }

    func testAudioCandidatePlannerAndVariantBuilderDemoteObservedSlowHostsBelowUnprovenCleanMirrors() {
        let scope = PlaybackCDNRouteHealthScope(networkClass: "wifi", protocolFamily: "automatic", networkGeneration: 43)
        let slowEst = "upos-sz-estgoss.bilivideo.com"
        let cleanUnobserved = "upos-sz-mirroralib.bilivideo.com"
        let fastHw = "upos-sz-mirrorhw.bilivideo.com"
        var model = PlaybackCDNRouteHealthModel()

        // 2 slow samples (>= 250ms, not yet `isDegraded` which needs >= 3 samples) must still demote estgoss
        // below BOTH fast trusted and clean unproven declared audio mirrors, even if video matched estgoss.
        for i in 0..<2 {
            model.record(sample(slowEst, minutesAgo: Double(i + 1), startupMs: 360, slow: true), scope: scope, now: now)
        }
        for i in 0..<3 {
            model.record(sample(fastHw, minutesAgo: Double(i + 1), startupMs: 80, slow: false), scope: scope, now: now)
        }
        let lookup: (String, PlaybackCDNRouteHealthScope) -> PlaybackCDNRouteHealthSummary = { host, s in
            model.summary(host: host, scope: s, now: self.now)
        }
        let audioStream = DASHStream(
            id: 30280,
            url: url(slowEst, path: "upgcxcode/1/audio.m4s"),
            backupURLs: [
                url(cleanUnobserved, path: "upgcxcode/1/audio.m4s"),
                url(fastHw, path: "upgcxcode/1/audio.m4s"),
            ],
            bandwidth: 165_000,
            codecs: "mp4a.40.2")

        let planned = MPVDeclaredAudioCandidatePlanner.plan(
            selectedStream: audioStream,
            selectedURL: url(slowEst, path: "upgcxcode/1/audio.m4s"),
            advertised: [audioStream],
            isAutomaticSelection: true,
            scope: scope,
            knownFailedHosts: [],
            preferredHealthyVideoHost: slowEst,
            healthSummary: lookup,
            isCellularNetwork: false,
            excludeBiliMCDN: true,
            now: now)
        XCTAssertEqual(planned.runnableURLs, [
            url(fastHw, path: "upgcxcode/1/audio.m4s"),
            url(cleanUnobserved, path: "upgcxcode/1/audio.m4s"),
            url(slowEst, path: "upgcxcode/1/audio.m4s"),
        ])

        let ordered = MPVDeclaredAutoVariantBuilder.orderedAudioURLs(
            for: audioStream,
            hint: .none,
            scope: scope,
            prefersBackupAudioURL: false,
            preferredHealthyVideoHost: slowEst,
            healthSummary: lookup,
            isCellularNetwork: false,
            excludeBiliMCDN: true,
            now: now)
        XCTAssertEqual(ordered, [
            url(fastHw, path: "upgcxcode/1/audio.m4s"),
            url(cleanUnobserved, path: "upgcxcode/1/audio.m4s"),
            url(slowEst, path: "upgcxcode/1/audio.m4s"),
        ])
    }

    func testTopHealthyPreconnectOriginsReturnsFastObservedUPOSHostsOnly() {
        let scope = PlaybackCDNRouteHealthScope(networkClass: "wifi", protocolFamily: "automatic", networkGeneration: 55)
        let otherScope = PlaybackCDNRouteHealthScope(networkClass: "wifi", protocolFamily: "automatic", networkGeneration: 56)
        var model = PlaybackCDNRouteHealthModel()

        // No observed history -> empty (no hardcoded magic origins).
        XCTAssertTrue(model.topHealthyPreconnectOrigins(scope: scope, limit: 3, now: now).isEmpty)

        // Fast healthy UPOS hosts, plus slow, failed, and MCDN hosts that must be excluded.
        model.record(sample("upos-sz-mirrorhw.bilivideo.com", minutesAgo: 1, startupMs: 132), scope: scope, now: now)
        model.record(sample("upos-sz-mirrorhwo1.bilivideo.com", minutesAgo: 1, startupMs: 150), scope: scope, now: now)
        model.record(sample("upos-sz-mirrorali.bilivideo.com", minutesAgo: 1, startupMs: 170), scope: scope, now: now)
        model.record(sample("upos-sz-mirrorbd.bilivideo.com", minutesAgo: 1, startupMs: 210), scope: scope, now: now)
        model.record(sample("upos-sz-mirrorcos.bilivideo.com", minutesAgo: 1, startupMs: 280, slow: true), scope: scope, now: now)
        model.record(sample("upos-sz-estgoss.bilivideo.com", minutesAgo: 1, succeeded: false, startupMs: 120), scope: scope, now: now)
        model.record(sample("xy11x22.mcdn.bilivideo.cn", minutesAgo: 1, startupMs: 90), scope: scope, now: now)

        let top3 = model.topHealthyPreconnectOrigins(scope: scope, limit: 3, now: now)
        XCTAssertEqual(top3.map(\.absoluteString), [
            "https://upos-sz-mirrorhw.bilivideo.com/",
            "https://upos-sz-mirrorhwo1.bilivideo.com/",
            "https://upos-sz-mirrorali.bilivideo.com/",
        ])
        XCTAssertTrue(model.topHealthyPreconnectOrigins(scope: otherScope, limit: 3, now: now).isEmpty)
    }

    private func addSamples(
        _ model: inout PlaybackCDNRouteHealthModel, host: String, count: Int, startupMs: Int, slow: Bool = false,
        buffered: Bool = false
    ) {
        for index in 0..<count {
            model.record(
                sample(host, minutesAgo: Double(index + 1), startupMs: startupMs, slow: slow, buffered: buffered),
                scope: wifiScope, now: now)
        }
    }

    private func sample(
        _ host: String, minutesAgo: Double, succeeded: Bool = true, startupMs: Int? = 400, slow: Bool = false,
        buffered: Bool = false, isStartup: Bool = true
    ) -> PlaybackCDNRouteHealthSample {
        PlaybackCDNRouteHealthSample(
            host: host, networkClass: "wifi", recordedAt: now.addingTimeInterval(-minutesAgo * 60),
            succeeded: succeeded, isStartup: isStartup, slowStartup: slow, buffered: buffered,
            startupMilliseconds: startupMs)
    }

    private func url(_ host: String, path: String = "upgcxcode/1/1.m4s") -> URL {
        URL(string: "https://\(host)/\(path)")!
    }
}
