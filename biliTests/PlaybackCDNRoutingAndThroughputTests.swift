import XCTest

@testable import bili

final class PlaybackCDNRoutingAndThroughputTests: XCTestCase {
    private let cosov = URL(
        string: "https://upos-sz-mirrorcosov.bilivideo.com/upgcxcode/01/video.m4s?os=cosovbv&upsig=cosov-signature")!
    private let akamai = URL(
        string:
            "https://upos-hz-mirrorakam.akamaized.net/upgcxcode/01/video.m4s?os=akam&upsig=akamai-signature&hdnts=exp%3D123~hmac%3Dabc&x=one%2btwo"
    )!
    private let mcdnResource = URL(
        string: "https://xy11x22x33x44xy.mcdn.bilivideo.cn:4483/v1/resource/video.m4s?token=abc")!
    private let mcdnQueryMirror = URL(
        string: "https://upos-sz-mirrorcoso1.bilivideo.com/upgcxcode/01/video.m4s?os=mcdn&upsig=mcdn-sig")!
    private let mountainToysPCDN = URL(string: "https://node01.edge.mountaintoys.cn/v1/resource/video.m4s")!
    private let szbdyd = URL(
        string: "https://abc.szbdyd.com:8443/upgcxcode/01/video.m4s?xy_usource=upos-sz-mirrorhw.bilivideo.com")!
    private let hwMirror = URL(
        string: "https://upos-sz-mirrorhw.bilivideo.com/upgcxcode/01/video.m4s?os=hw&upsig=hw-signature")!
    func testAkamaiSelectsIntactSignedURLWithoutRewritingOrReencoding() {
        let fromBackup = PlaybackCDNPreference.akamai.preferredURLs(primary: cosov, backups: [akamai])
        XCTAssertEqual(fromBackup.primary?.absoluteString, akamai.absoluteString)
        XCTAssertEqual(fromBackup.backups.map(\.absoluteString), [cosov.absoluteString])
        let fromPrimary = PlaybackCDNPreference.akamai.preferredURLs(primary: akamai, backups: [cosov])
        XCTAssertEqual(fromPrimary.primary?.absoluteString, akamai.absoluteString)
        let afterMCDN = PlaybackCDNPreference.akamai.preferredURLs(primary: mcdnResource, backups: [cosov, akamai])
        XCTAssertEqual(afterMCDN.primary?.absoluteString, akamai.absoluteString)
        // Explicit Akamai choice must remain primary even on cellular networks,
        // while automatic/backup modes continue prioritizing Bili domains on cellular.
        let akamaiOnCellular = PlaybackCDNPreference.akamai.preferredURLs(
            primary: cosov, backups: [akamai], isCellularNetwork: true)
        XCTAssertEqual(akamaiOnCellular.primary?.absoluteString, akamai.absoluteString)
        XCTAssertEqual(akamaiOnCellular.backups.map(\.absoluteString), [cosov.absoluteString])
        let autoOnCellular = PlaybackCDNPreference.automatic.preferredURLs(
            primary: akamai, backups: [cosov], isCellularNetwork: true)
        XCTAssertEqual(autoOnCellular.primary?.absoluteString, cosov.absoluteString)
    }
    func testAkamaiWithoutSignedBackupPreservesOriginalURLAndRejectsLookalikeHost() {
        let lookalike = URL(string: "https://upos-hz-mirrorakam.akamaized.net.example.com/upgcxcode/01/video.m4s")!
        let noAkamai = PlaybackCDNPreference.akamai.preferredURLs(primary: cosov, backups: [lookalike])
        XCTAssertEqual(noAkamai.primary?.absoluteString, cosov.absoluteString)
        XCTAssertFalse(
            ([noAkamai.primary].compactMap { $0 } + noAkamai.backups).contains {
                $0.host == PlaybackCDNPreference.akamai.host
            })
        let withRealAkamai = PlaybackCDNPreference.akamai.preferredURLs(primary: cosov, backups: [lookalike, akamai])
        XCTAssertEqual(withRealAkamai.primary?.absoluteString, akamai.absoluteString)
    }
    func testManualDomesticMirrorPrefersNonAkamaiSourceBeforeRewriting() {
        let result = PlaybackCDNPreference.ali.preferredURLs(primary: akamai, backups: [cosov])
        XCTAssertEqual(result.primary?.host, "upos-sz-mirrorali.bilivideo.com")
        XCTAssertTrue(result.primary?.absoluteString.contains("upsig=cosov-signature") == true)
    }
    func testBackupURLSkipsPCDNAndPrefersCleanOfficialMirror() {
        let mcdnPrimary = PlaybackCDNPreference.backupURL.preferredURLs(
            primary: mcdnResource, backups: [mcdnQueryMirror, cosov, akamai])
        XCTAssertEqual(mcdnPrimary.primary, cosov)
        XCTAssertEqual(mcdnPrimary.backups.first, akamai)
        let mcdnBackup = PlaybackCDNPreference.backupURL.preferredURLs(
            primary: cosov, backups: [mcdnResource, mountainToysPCDN])
        XCTAssertEqual(mcdnBackup.primary, cosov)
        let twoCleanMirrors = PlaybackCDNPreference.backupURL.preferredURLs(primary: cosov, backups: [hwMirror])
        XCTAssertEqual(twoCleanMirrors.primary, hwMirror)
        XCTAssertEqual(twoCleanMirrors.backups, [cosov])
    }
    func testBackupURLRescuesWhenAllCandidatesArePCDNOrMCDN() {
        let onlyMCDNResource = PlaybackCDNPreference.backupURL.preferredURLs(primary: mcdnResource, backups: [], excludeBiliMCDN: false)
        XCTAssertEqual(onlyMCDNResource.primary?.host, "proxy-tf-all-ws.bilivideo.com")
        XCTAssertTrue(onlyMCDNResource.backups.contains(mcdnResource))
        let onlyMCDNQuery = PlaybackCDNPreference.backupURL.preferredURLs(primary: mcdnQueryMirror, backups: [])
        XCTAssertEqual(onlyMCDNQuery.primary?.host, "upos-sz-mirrorali.bilivideo.com")
        let onlySZBDYD = PlaybackCDNPreference.backupURL.preferredURLs(primary: szbdyd, backups: [])
        XCTAssertEqual(onlySZBDYD.primary?.host, "upos-sz-mirrorhw.bilivideo.com")
        XCTAssertEqual(onlySZBDYD.primary?.port, 443)
    }
    func testAutomaticDemotesPCDNAndRescuesAllPCDNOnFirstPlay() {
        let mixed = PlaybackCDNPreference.automatic.preferredURLs(
            primary: mcdnResource, backups: [mcdnQueryMirror, hwMirror], excludeBiliMCDN: false)
        XCTAssertEqual(mixed.primary, hwMirror)
        XCTAssertTrue(mixed.backups.contains(mcdnResource))
        let onlyPCDN = PlaybackCDNPreference.automatic.preferredURLs(primary: mcdnResource, backups: [], excludeBiliMCDN: false)
        XCTAssertEqual(onlyPCDN.primary?.host, "proxy-tf-all-ws.bilivideo.com")
        XCTAssertTrue(onlyPCDN.backups.contains(mcdnResource))
    }
    func testBaseURLRetainsRawOrderEvenWhenPrimaryIsMCDN() {
        let base = PlaybackCDNPreference.baseURL.preferredURLs(primary: mcdnResource, backups: [cosov, akamai], excludeBiliMCDN: false)
        XCTAssertEqual(base.primary, mcdnResource)
    }
    func testExplicitBiliMCDNPolicyIsDNSBoundAndDefaultsToExcluded() throws {
        for raw in ["https://mcdn.bilivideo.cn/x",
                    "https://a.MCDN.BILIVIDEO.CN.:8082/x",
                    "https://a.mcdn.bilivideo.com/x"] {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertTrue(SharedDeclaredPlaybackNetworkSelection.isBiliMCDNURL(url))
            XCTAssertFalse(SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL(url, excludeBiliMCDN: true))
            XCTAssertTrue(SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL(url, excludeBiliMCDN: false))
        }
        for url in [hwMirror, mcdnQueryMirror, mountainToysPCDN, szbdyd,
                    URL(string: "https://mcdn.bilivideo.cn.example.invalid/x")!,
                    URL(string: "https://10.1.2.3/x")!] {
            XCTAssertFalse(SharedDeclaredPlaybackNetworkSelection.isBiliMCDNURL(url))
            XCTAssertTrue(SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL(url, excludeBiliMCDN: true))
        }
        let suite = "CiliMCDNPolicyTest." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let excluded = SharedDeclaredPlaybackNetworkSelection.current(defaults: defaults)
        XCTAssertTrue(excluded.excludeBiliMCDN)
        defaults.set(false, forKey: SharedDeclaredPlaybackNetworkSelection.excludeBiliMCDNStorageKey)
        let allowed = SharedDeclaredPlaybackNetworkSelection.current(defaults: defaults)
        XCTAssertFalse(allowed.excludeBiliMCDN)
        XCTAssertNotEqual(allowed, excluded)
        XCTAssertFalse(excluded.permitsDeclaredMediaURL(mcdnResource))
        XCTAssertTrue(allowed.permitsDeclaredMediaURL(mcdnResource))
    }

    func testExcludedMCDNNeverReentersViaBaseBackupOrDeclaredAutoRoutes() {
        for preference in [PlaybackCDNPreference.automatic, .baseURL, .backupURL] {
            let blocked = preference.preferredURLs(primary: mcdnResource, backups: [], excludeBiliMCDN: true)
            XCTAssertNil(blocked.primary)
            XCTAssertTrue(blocked.backups.isEmpty)
            let mixed = preference.preferredURLs(primary: mcdnResource, backups: [hwMirror], excludeBiliMCDN: true)
            XCTAssertEqual(mixed.primary, hwMirror)
            XCTAssertTrue(mixed.backups.isEmpty)
        }
        let strict = MPVDeclaredAutoRoutePlan.resolve(primary: mcdnResource, backups: [hwMirror],
            excludeBiliMCDN: true)
        XCTAssertEqual(strict.orderedURLs, [hwMirror])
        XCTAssertEqual(strict.relayEligibleURLs, [hwMirror])
        XCTAssertEqual(strict.declaredCount, 2)
        let none = MPVDeclaredAutoRoutePlan.resolve(primary: mcdnResource, backups: [], excludeBiliMCDN: true)
        XCTAssertNil(none.primaryURL)
        XCTAssertEqual(none.mode, .noDeclaredCandidates)
        let permissive = MPVDeclaredAutoRoutePlan.resolve(primary: mcdnResource, backups: [], excludeBiliMCDN: false)
        XCTAssertEqual(permissive.primaryURL, mcdnResource)
        let manual = SharedDeclaredPlaybackNetworkSelection(mode: "baseURL", customHost: nil,
            protocolFamily: "automatic", excludeBiliMCDN: true)
        XCTAssertNil(manual.declaredManualURL(primary: mcdnResource, backups: [], isCellularNetwork: false))
        XCTAssertEqual(manual.declaredManualURL(primary: mcdnResource, backups: [hwMirror], isCellularNetwork: false), hwMirror)
    }

    func testExcludedAudioRoutesAreNotFailedEvidenceAndDoNotReenterBackup() throws {
        let data: [String: Any] = ["id": 30280, "bandwidth": 192000, "codecs": "mp4a.40.2",
            "baseUrl": mcdnResource.absoluteString, "backupUrl": [hwMirror.absoluteString]]
        let stream = try JSONDecoder().decode(DASHStream.self, from: JSONSerialization.data(withJSONObject: data))
        let plan = MPVDeclaredAudioCandidatePlanner.plan(selectedStream: stream, selectedURL: mcdnResource,
            advertised: [stream], isAutomaticSelection: true, scope: .current(),
            knownFailedHosts: [mcdnResource.host!], preferredHealthyVideoHost: nil, excludeBiliMCDN: true)
        XCTAssertEqual(plan.runnableURLs, [hwMirror])
        XCTAssertTrue(plan.knownFailedURLs.isEmpty)
        let pinned = MPVDeclaredAudioCandidatePlanner.plan(selectedStream: stream, selectedURL: mcdnResource,
            advertised: [stream], isAutomaticSelection: false, scope: .current(),
            knownFailedHosts: [], preferredHealthyVideoHost: nil, excludeBiliMCDN: true)
        XCTAssertTrue(pinned.runnableURLs.isEmpty)
        XCTAssertTrue(pinned.knownFailedURLs.isEmpty)
        let backup = MPVDeclaredAutoVariantBuilder.orderedAudioURLs(for: stream, hint: .none,
            prefersBackupAudioURL: true, excludeBiliMCDN: true)
        XCTAssertEqual(backup, [hwMirror])
        let permitted = MPVDeclaredAutoVariantBuilder.orderedAudioURLs(for: stream, hint: .none,
            prefersBackupAudioURL: true, excludeBiliMCDN: false)
        XCTAssertTrue(permitted.contains(mcdnResource))
    }

    func testFreshExactAudioRecheckCannotReadmitPolicyExcludedCandidates() throws {
        func stream(_ url: URL, backups: [URL] = []) throws -> DASHStream {
            let payload: [String: Any] = ["id": 30280, "bandwidth": 192000, "codecs": "mp4a.40.2",
                "baseUrl": url.absoluteString, "backupUrl": backups.map(\.absoluteString)]
            return try JSONDecoder().decode(DASHStream.self, from: JSONSerialization.data(withJSONObject: payload))
        }
        let previous = try stream(hwMirror)
        let current = try stream(mcdnResource, backups: [cosov])
        let existing = MPVDeclaredAudioCandidatePlanner.Plan(runnableURLs: [], knownFailedURLs: [mcdnResource, cosov])
        let strict = existing.recheckingOneFreshExactURL(previous: previous, current: current, excludeBiliMCDN: true)
        XCTAssertEqual(strict.runnableURLs, [cosov])
        XCTAssertTrue(strict.knownFailedURLs.isEmpty)
        let onlyExcluded = MPVDeclaredAudioCandidatePlanner.Plan(runnableURLs: [], knownFailedURLs: [mcdnResource])
        let forbidden = onlyExcluded.recheckingOneFreshExactURL(previous: previous, current: current, excludeBiliMCDN: true)
        XCTAssertTrue(forbidden.runnableURLs.isEmpty)
        XCTAssertTrue(forbidden.knownFailedURLs.isEmpty)
        let permitted = onlyExcluded.recheckingOneFreshExactURL(previous: previous, current: current, excludeBiliMCDN: false)
        XCTAssertEqual(permitted.runnableURLs, [mcdnResource])
    }

    func testFreshSameSpecOnlyExcludedRoutesAllowsConfirmedCompatibleAudioPlanning() throws {
        func stream(_ id: Int, _ rate: Int, _ url: URL, backups: [URL] = []) throws -> DASHStream {
            let payload: [String: Any] = ["id": id, "bandwidth": rate, "codecs": "mp4a.40.2",
                "baseUrl": url.absoluteString, "backupUrl": backups.map(\.absoluteString)]
            return try JSONDecoder().decode(DASHStream.self, from: JSONSerialization.data(withJSONObject: payload))
        }
        let previous = try stream(30280, 192000, cosov)
        let blocked = try stream(30280, 192000, mcdnResource)
        let validExact = try stream(30280, 192000, mcdnResource, backups: [cosov])
        let compatible = try stream(30232, 128000, hwMirror)

        // Both fresh recovery adapters must bypass the exact branch only when no
        // permitted exact route exists. A later duplicate same-spec row is valid.
        XCTAssertNil(MPVAudioCompatibilityPolicy.firstPermittedSameSpecAudio(in: [blocked, compatible],
            matching: previous, excludeBiliMCDN: true))
        XCTAssertEqual(MPVAudioCompatibilityPolicy.firstPermittedSameSpecAudio(in: [blocked, validExact, compatible],
            matching: previous, excludeBiliMCDN: true), validExact)
        XCTAssertEqual(MPVAudioCompatibilityPolicy.permittedDeclaredURLs(for: validExact, excludeBiliMCDN: true), [cosov])
        XCTAssertEqual(MPVAudioCompatibilityPolicy.firstPermittedSameSpecAudio(in: [blocked, compatible],
            matching: previous, excludeBiliMCDN: false), blocked)

        // This is candidate planning, not authorization: the existing confirmed
        // audio-exhaustion guard still owns consumption on iOS and Mac.
        let payload: [String: Any] = ["quality": 80, "dash": ["audio": [
            ["id": 30280, "baseUrl": mcdnResource.absoluteString, "bandwidth": 192000, "codecs": "mp4a.40.2"],
            ["id": 30232, "baseUrl": hwMirror.absoluteString, "bandwidth": 128000, "codecs": "mp4a.40.2"]]]]
        let data = try JSONDecoder().decode(PlayURLData.self, from: JSONSerialization.data(withJSONObject: payload))
        let replacement = try XCTUnwrap(MPVAudioCompatibilityPolicy.candidate(in: data, excluding: previous,
            scope: .current(), knownFailedHosts: [], preferredVideoHost: nil, excludeBiliMCDN: true))
        XCTAssertEqual(replacement.stream.id, compatible.id)
        XCTAssertEqual(replacement.url, hwMirror)
    }

    func testExcludedCodecUsesAllowedSameQualityAndRoutableAudioBeforeLowerQuality() throws {
        let blocked = mcdnResource.absoluteString
        let normal = hwMirror.absoluteString
        let payload: [String: Any] = ["quality": 80, "accept_quality": [80, 64],
            "dash": ["video": [
                ["id": 80, "baseUrl": blocked, "bandwidth": 2000000, "codecs": "hvc1", "codecid": 12, "width": 1920, "height": 1080],
                ["id": 80, "baseUrl": normal, "bandwidth": 1800000, "codecs": "avc1", "codecid": 7, "width": 1920, "height": 1080],
                ["id": 64, "baseUrl": normal, "bandwidth": 600000, "codecs": "avc1", "codecid": 7, "width": 1280, "height": 720]],
                "audio": [
                    ["id": 30280, "baseUrl": blocked, "bandwidth": 192000, "codecs": "mp4a.40.2"],
                    ["id": 30232, "baseUrl": normal, "bandwidth": 128000, "codecs": "mp4a.40.2"]]]]
        let data = try JSONDecoder().decode(PlayURLData.self, from: JSONSerialization.data(withJSONObject: payload))
        try XCTSkipUnless(data.dash?.video?.prefix(2).allSatisfy(\.isHardwareDecodingCompatibleVideo) == true)
        let variants = MPVDeclaredAutoVariantBuilder.playVariants(from: data, hint: .none,
            codecPreference: .fallbackWithoutAV1, requiresHardwareDecode: true, prefersBackupAudioURL: false,
            excludeBiliMCDN: true)
        let chosen = try XCTUnwrap(variants.first { $0.quality == 80 && $0.isPlayable })
        XCTAssertEqual(chosen.videoStream?.codecid, 7)
        XCTAssertEqual(chosen.videoURL, hwMirror)
        XCTAssertEqual(chosen.audioStream?.id, 30232)
    }

    func testThroughputAwareSortingDemotesThrottledNodeAndPrefersHighBandwidth() {
        let throttledLowRTT = PlaybackCDNProbeResult(
            preference: .cos, elapsedMilliseconds: 25, didSucceed: true, errorDescription: nil,
            probeMode: .realPlaybackURL, measuredBytes: 262_144, downloadKilobytesPerSecond: 320)
        let fastThroughput = PlaybackCDNProbeResult(
            preference: .hw, elapsedMilliseconds: 55, didSucceed: true, errorDescription: nil,
            probeMode: .realPlaybackURL, measuredBytes: 262_144, downloadKilobytesPerSecond: 10_240)
        let moderateThroughput = PlaybackCDNProbeResult(
            preference: .ali, elapsedMilliseconds: 35, didSucceed: true, errorDescription: nil,
            probeMode: .realPlaybackURL, measuredBytes: 262_144, downloadKilobytesPerSecond: 1_200)
        let sorted = PlaybackCDNProbeService.sortedResults([throttledLowRTT, moderateThroughput, fastThroughput])
        XCTAssertEqual(sorted.map(\.preference), [.hw, .ali, .cos])
        XCTAssertEqual(fastThroughput.formattedMetricsSummary, "55 ms · 10.0 MB/s")
        XCTAssertEqual(throttledLowRTT.formattedMetricsSummary, "25 ms · 320 KB/s")
        XCTAssertTrue(throttledLowRTT.isThrottledThroughput)
        XCTAssertFalse(fastThroughput.isThrottledThroughput)
    }
    func testGroupsCoverEveryPreferenceWithoutDuplicates() {
        let grouped = PlaybackCDNGroup.allCases.flatMap { PlaybackCDNPreference.preferences(in: $0) }
        XCTAssertEqual(Set(grouped), Set(PlaybackCDNPreference.allCases))
        XCTAssertEqual(grouped.count, PlaybackCDNPreference.allCases.count)
        XCTAssertTrue(
            PlaybackCDNPreference.domesticProbeCandidates.count < PlaybackCDNPreference.manualProbeCandidates.count)
        XCTAssertTrue(PlaybackCDNPreference.domesticProbeCandidates.allSatisfy { $0.group != .overseas })
    }
    private func makeMediaURL(
        scheme: String = "https", hostLabels: [String], port: Int? = nil, path: String, percentEncodedQuery: String? = nil
    ) -> URL {
        var components = URLComponents()
        components.scheme = scheme
        components.host = hostLabels.joined(separator: ".")
        components.port = port
        components.path = path
        components.percentEncodedQuery = percentEncodedQuery
        return components.url!
    }
    func testExpandedPCDNAndBadMirrorBlocklistDemotesAndRescues() {
        let ppio = makeMediaURL(
            scheme: "http", hostLabels: ["upos-sz-302ppio", "bilivideo", "com"], port: 8443,
            path: "/upgcxcode/01/video.m4s", percentEncodedQuery: "os=upos&sig=a%2Bb")
        let kodo = makeMediaURL(
            hostLabels: ["upos-sz-302kodo", "bilivideo", "com"], path: "/upgcxcode/01/video.m4s", percentEncodedQuery: "os=upos")
        let generic302 = makeMediaURL(
            hostLabels: ["upos-sz-302bstar", "bilivideo", "com"], path: "/upgcxcode/01/video.m4s", percentEncodedQuery: "os=upos")
        let mirror14b = makeMediaURL(
            hostLabels: ["upos-sz-mirror14b", "bilivideo", "com"], path: "/upgcxcode/01/video.m4s", percentEncodedQuery: "os=upos")
        let nexus = makeMediaURL(hostLabels: ["edge1", "nexusedgeio", "com"], path: "/v1/resource/video.m4s")
        let ahdoh = makeMediaURL(hostLabels: ["node2", "ahdohpiechei", "com"], path: "/v1/resource/video.m4s")

        for bad in [ppio, kodo, generic302, mirror14b, nexus, ahdoh] {
            let auto = PlaybackCDNPreference.automatic.preferredURLs(primary: bad, backups: [hwMirror])
            XCTAssertEqual(auto.primary, hwMirror, "Expected \(bad.absoluteString) to be demoted behind clean mirror")
            let backup = PlaybackCDNPreference.backupURL.preferredURLs(primary: bad, backups: [hwMirror])
            XCTAssertEqual(backup.primary, hwMirror, "Expected backupURL to skip \(bad.absoluteString)")
        }

        let rescuedWithPort = PlaybackCDNPreference.automatic.preferredURLs(primary: ppio, backups: [])
        XCTAssertEqual(rescuedWithPort.primary?.scheme, "https")
        XCTAssertEqual(rescuedWithPort.primary?.host, ["upos-sz-mirrorali", "bilivideo", "com"].joined(separator: "."))
        XCTAssertNil(rescuedWithPort.primary?.port)
        XCTAssertEqual(
            rescuedWithPort.primary?.absoluteString,
            makeMediaURL(
                hostLabels: ["upos-sz-mirrorali", "bilivideo", "com"],
                path: "/upgcxcode/01/video.m4s",
                percentEncodedQuery: "os=upos&sig=a%2Bb").absoluteString)

        let manualFromPort = PlaybackCDNPreference.cos.preferredURLs(primary: ppio, backups: [])
        XCTAssertEqual(manualFromPort.primary?.scheme, "https")
        XCTAssertEqual(manualFromPort.primary?.host, ["upos-sz-mirrorcos", "bilivideo", "com"].joined(separator: "."))
        XCTAssertNil(manualFromPort.primary?.port)

        let unrelated302 = makeMediaURL(
            hostLabels: ["custom-302ppio", "example", "com"], path: "/upgcxcode/01/video.m4s")
        XCTAssertEqual(
            PlaybackCDNPreference.automatic.preferredURLs(primary: unrelated302, backups: [hwMirror]).primary,
            unrelated302)
    }
}
