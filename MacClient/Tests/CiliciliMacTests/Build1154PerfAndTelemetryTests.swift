import XCTest
import os
@testable import CiliciliMac

final class Build1154PerfAndTelemetryTests: XCTestCase {
    func testSharedWBIResponsePreparationBuildsOnceAndPreservesDenialsCIDAndQuality() throws {
        let json="""
        {"quality":80,"accept_quality":[112,80],"dash":{"video":[{"id":80,"baseUrl":"https://upos-sz-mirrorcos.bilivideo.com/v.m4s?deadline=1999999999","bandwidth":2200000,"codecs":"avc1.640028","codecid":7,"width":1920,"height":1080,"frameRate":"30"}],"audio":[{"id":30280,"baseUrl":"https://upos-sz-mirrorcos.bilivideo.com/a.m4s?deadline=1999999999","bandwidth":128000,"codecs":"mp4a.40.2"}]}}
        """
        let data=try JSONDecoder().decode(PlayURLData.self,from:Data(json.utf8))
        let policy=PlayURLData.CanonicalVariantProjection.Policy(cdnPreference:.automatic,
            codecPreference:.forceH264,requiresHardwareDecode:false,prefersBackupAudioURL:false,
            declaredNetwork:nil,isCellularNetwork:false,excludeBiliMCDN:true)
        var buildCount=0
        func build(_ raw:PlayURLData,_ p:PlayURLData.CanonicalVariantProjection.Policy)->[PlayVariant] {
            buildCount+=1
            return raw.playVariants(cdnPreference:p.cdnPreference,codecPreference:p.codecPreference,
                requiresHardwareDecode:p.requiresHardwareDecode,prefersBackupAudioURL:p.prefersBackupAudioURL,
                declaredNetwork:p.declaredNetwork,isCellularNetwork:p.isCellularNetwork,excludeBiliMCDN:p.excludeBiliMCDN)
        }
        let prepared=try SharedPlayURLCodecPolicy.preparePiliPlusResponse(data,policy:policy,requestedQuality:80,buildVariants:build)
        XCTAssertEqual(prepared.selectedQuality,80)
        let bound=try SharedPlayURLCodecPolicy.validatedPiliPlusResponse(prepared.data,projection:prepared.projection,
            selectedQuality:prepared.selectedQuality,requestedQuality:80,bvid:"BVSharedWBI1",cid:123)
        XCTAssertEqual(bound.quality,80)
        XCTAssertEqual(bound.data.startupCIDBoundIdentity,.init(bvid:"BVSharedWBI1",cid:123))
        XCTAssertTrue(bound.data.targetQualityAvailabilitySummary(80,responseProjection:prepared.projection).contains("playable=yes"))
        XCTAssertEqual(buildCount,1)
        let missing=try SharedPlayURLCodecPolicy.preparePiliPlusResponse(data,policy:policy,requestedQuality:112,buildVariants:build)
        XCTAssertEqual(missing.selectedQuality,80)
        XCTAssertThrowsError(try SharedPlayURLCodecPolicy.validatedPiliPlusResponse(missing.data,projection:missing.projection,
            selectedQuality:missing.selectedQuality,requestedQuality:112,bvid:"BVSharedWBI1",cid:123)){
            XCTAssertTrue($0 is SharedPlayURLTargetUnavailableError)
        }
        XCTAssertEqual(buildCount,2)
        for code in [-351,-352] {
            let denial=try JSONDecoder().decode(PlayURLData.self,from:Data("{\"code\":\(code)}".utf8))
            XCTAssertThrowsError(try SharedPlayURLCodecPolicy.preparePiliPlusResponse(denial,policy:policy,requestedQuality:80,buildVariants:build)){
                guard case .api(let actual,_)=($0 as? BiliAPIError) else{return XCTFail("service denial changed: \($0)")}
                XCTAssertEqual(actual,code)
            }
        }
        XCTAssertEqual(buildCount,2,"inner service denials must not build media projections")
    }



    // MARK: - Helpers

    private func decodePlayURL(_ json: [String: Any]) throws -> PlayURLData {
        let data = try JSONSerialization.data(withJSONObject: json)
        return try JSONDecoder().decode(PlayURLData.self, from: data)
    }

    private func makeVideoStream(
        id: Int,
        codecs: String,
        codecid: Int,
        baseURL: String,
        backupURL: [String] = [],
        bandwidth: Int = 2_000_000,
        width: Int = 1920,
        height: Int = 1080,
        frameRate: String = "30"
    ) -> [String: Any] {
        [
            "id": id,
            "baseUrl": baseURL,
            "backupUrl": backupURL,
            "bandwidth": bandwidth,
            "codecs": codecs,
            "codecid": codecid,
            "width": width,
            "height": height,
            "frameRate": frameRate,
            "mimeType": "video/mp4"
        ]
    }

    private func makeAudioStream(
        id: Int = 30280,
        codecs: String = "mp4a.40.2",
        baseURL: String = "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/audio_primary.m4s?deadline=1999999999",
        backupURL: [String] = ["https://upos-sz-mirrorhw.bilivideo.com/upgcxcode/audio_backup.m4s?deadline=1999999999"],
        bandwidth: Int = 192_000
    ) -> [String: Any] {
        [
            "id": id,
            "baseUrl": baseURL,
            "backupUrl": backupURL,
            "bandwidth": bandwidth,
            "codecs": codecs,
            "mimeType": "audio/mp4"
        ]
    }

    // MARK: - Requirement 1: Canonical single-pass playVariants projection

    func testCanonicalProjectionInvokesBuilderExactlyOnceAcrossAllFallbackProofChecks() throws {
        let v80URL = "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/v80_hevc.m4s?deadline=1999999999"
        let v64URL = "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/v64_avc.m4s?deadline=1999999999"
        let audioPrimaryURL = "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/audio_primary.m4s?deadline=1999999999"

        let data = try decodePlayURL([
            "code": 0,
            "quality": 80,
            "accept_quality": [80, 64, 32],
            "accept_description": ["高清 1080P", "高清 720P", "清晰 480P"],
            "dash": [
                "duration": 120,
                "video": [
                    makeVideoStream(id: 80, codecs: "hev1.1.6.L120.90", codecid: 12, baseURL: v80URL),
                    makeVideoStream(id: 64, codecs: "avc1.640028", codecid: 7, baseURL: v64URL)
                ],
                "audio": [makeAudioStream(id: 30280, baseURL: audioPrimaryURL)]
            ]
        ])

        var buildCount = 0
        let projection = data.canonicalVariantProjection(
            cdnPreference: .automatic,
            codecPreference: .preferHEVC,
            requiresHardwareDecode: true,
            prefersBackupAudioURL: false,
            buildVariants: { playURL, policy in
                buildCount += 1
                return playURL.playVariants(
                    cdnPreference: policy.cdnPreference,
                    codecPreference: policy.codecPreference,
                    requiresHardwareDecode: policy.requiresHardwareDecode,
                    prefersBackupAudioURL: policy.prefersBackupAudioURL,
                    declaredNetwork: policy.declaredNetwork,
                    isCellularNetwork: policy.isCellularNetwork)
            })

        // Independent ground-truth assertions (no self-comparison against projection helpers)
        XCTAssertEqual(buildCount, 1)
        XCTAssertTrue(projection.hasPlayableStreamPayload)
        XCTAssertEqual(projection.highestPlayableQuality, 80)
        XCTAssertEqual(projection.explicitlyAdvertisedQualities, Set([80, 64, 32]))
        XCTAssertEqual(projection.advertisedQualities, Set([80, 64, 32]))
        XCTAssertEqual(projection.variants.map(\.quality), [80, 64, 32])
        XCTAssertEqual(projection.variants.filter(\.isPlayable).map(\.quality), [80, 64])

        XCTAssertFalse(projection.hasPlayableMediaQuality(116))
        XCTAssertTrue(projection.hasPlayableMediaQuality(80))
        XCTAssertTrue(projection.hasPlayableMediaQuality(64))
        XCTAssertFalse(projection.hasPlayableMediaQuality(32))
        XCTAssertTrue(projection.hasExplicitlyUnavailableQuality(116))
        XCTAssertFalse(projection.hasExplicitlyUnavailableQuality(80))
        XCTAssertFalse(projection.shouldRefetchForPreferredQuality(116))
        XCTAssertTrue(projection.canUseUnavailablePreferredStartupFallback(requestedQuality: 116, isAuthoritativeSource: true))
        XCTAssertFalse(projection.canUseUnavailablePreferredStartupFallback(requestedQuality: 116, isAuthoritativeSource: false))
        XCTAssertTrue(projection.canUsePiliPlusCompatibilityResponse(requestedQuality: 116))
        XCTAssertEqual(projection.startupCandidateQuality(requestedQuality: 116), 80)

        let fallback = try XCTUnwrap(projection.verifiedUnavailableFallbackCandidate(requestedQuality: 116))
        XCTAssertEqual(fallback.selectedQuality, 80)
        XCTAssertEqual(fallback.videoStream.id, 80)
        XCTAssertEqual(fallback.videoStream.videoCodecFamily, .hevc)
        XCTAssertEqual(fallback.videoStream.baseURL, v80URL)
        XCTAssertEqual(fallback.audioStream.id, 30280)
        XCTAssertEqual(fallback.audioStream.baseURL, audioPrimaryURL)
        XCTAssertEqual(fallback.variant.quality, 80)
        XCTAssertEqual(fallback.variant.videoURL?.absoluteString, v80URL)
        XCTAssertEqual(fallback.variant.audioURL?.absoluteString, audioPrimaryURL)

        let proof = VerifiedStartupFallbackProof(
            bvid: "BV1xx411c7mD",
            cid: 123456,
            page: nil,
            requestedQuality: 116,
            selectedQuality: fallback.selectedQuality,
            networkGeneration: 7,
            cachePlatform: "mac-startup-wbi-v18-web-preferHEVC",
            requiresHardwareDecode: true,
            prefersBackupAudioURL: false,
            verifiedVideoStream: fallback.videoStream,
            verifiedAudioStream: fallback.audioStream,
            isCIDBound: true)
        XCTAssertTrue(proof.permitsCachedFallback(
            data: data, bvid: "BV1xx411c7mD", cid: 123456, page: nil,
            requestedQuality: 116, networkGeneration: 7,
            cachePlatform: "mac-startup-wbi-v18-web-preferHEVC",
            requiresHardwareDecode: true, prefersBackupAudioURL: false,
            selected: fallback.variant, projection: projection))
        XCTAssertFalse(proof.permitsCachedFallback(
            data: data, bvid: "BV1xx411c7mD", cid: 999999, page: nil,
            requestedQuality: 116, networkGeneration: 7,
            cachePlatform: "mac-startup-wbi-v18-web-preferHEVC",
            requiresHardwareDecode: true, prefersBackupAudioURL: false,
            selected: fallback.variant, projection: projection))

        // Strictly 1 projection pass across every check above
        XCTAssertEqual(buildCount, 1)
    }

    func testSharedStartupPlayURLRaceAndPostRaceFallbackResolveInSingleProjectionPass() async throws {
        let v80HEVCURL = "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/v80_hevc.m4s?deadline=1999999999"
        let v80H264URL = "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/v80_h264.m4s?deadline=1999999999"
        let audioPrimaryURL = "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/audio_primary.m4s?deadline=1999999999"
        let audioBackupURL = "https://upos-sz-mirrorhw.bilivideo.com/upgcxcode/audio_backup.m4s?deadline=1999999999"

        let data = try decodePlayURL([
            "code": 0,
            "quality": 80,
            "accept_quality": [80, 64],
            "accept_description": ["高清 1080P", "高清 720P"],
            "dash": [
                "duration": 180,
                "video": [
                    makeVideoStream(id: 80, codecs: "hev1.1.6.L120.90", codecid: 12, baseURL: v80HEVCURL, bandwidth: 2_000_000),
                    makeVideoStream(id: 80, codecs: "avc1.640028", codecid: 7, baseURL: v80H264URL, bandwidth: 2_400_000)
                ],
                "audio": [makeAudioStream(id: 30280, baseURL: audioPrimaryURL, backupURL: [audioBackupURL])]
            ]
        ])

        let initialPolicy = PlayURLData.CanonicalVariantProjection.Policy(
            cdnPreference: .automatic,
            codecPreference: .preferHEVC,
            requiresHardwareDecode: true,
            prefersBackupAudioURL: false,
            declaredNetwork: nil,
            isCellularNetwork: false,
            excludeBiliMCDN: false)

        let buildCounter = OSAllocatedUnfairLock(initialState: 0)
        let countedBuilder: @Sendable (PlayURLData, PlayURLData.CanonicalVariantProjection.Policy) -> [PlayVariant] = { playURL, policy in
            buildCounter.withLock { $0 += 1 }
            return playURL.playVariants(
                cdnPreference: policy.cdnPreference,
                codecPreference: policy.codecPreference,
                requiresHardwareDecode: policy.requiresHardwareDecode,
                prefersBackupAudioURL: policy.prefersBackupAudioURL,
                declaredNetwork: policy.declaredNetwork,
                isCellularNetwork: policy.isCellularNetwork)
        }

        let decisionSchedule = StartupPlayURLSchedulingDecision(
            primaryRoute: .wbi,
            fallbackRoute: nil)
        let routingPlan = StartupPlayURLRoutingPlan(
            schedulingDecision: decisionSchedule,
            shouldRaceWBI: true,
            piliPlusStyleEnabled: true,
            allowsWebpage: false,
            allowsDelayedHedge: false)

        let outcome = await SharedStartupPlayURLRace.run(
            routingPlan: routingPlan,
            requestedQuality: 116,
            startupGrace: 0,
            webpageHedge: nil,
            projectionPolicy: initialPolicy,
            buildVariants: countedBuilder,
            request: { route, _ in
                StartupPlayURLAttempt(
                    stage: "startupWBI",
                    route: route,
                    elapsedMilliseconds: 45,
                    data: data,
                    error: nil,
                    isAuthoritativePlayURLSource: true)
            })

        let best = try XCTUnwrap(outcome.best)
        XCTAssertEqual(best.responseRoute, .wbi)
        XCTAssertTrue(best.isVerifiedUnavailablePreferredFallback)

        // Exact post-race path used by Catalog.swift:2414-2435
        let resolved = best.resolveDecision(
            requestedQuality: 116,
            currentPolicy: initialPolicy,
            buildVariants: countedBuilder)

        // Strictly 1 playVariants projection across race + post-race fallback extraction
        XCTAssertEqual(buildCounter.withLock { $0 }, 1)
        XCTAssertFalse(resolved.hasRequestedMedia)
        XCTAssertEqual(resolved.candidateQuality, 80)

        let fallback = try XCTUnwrap(resolved.verifiedFallbackCandidate)
        XCTAssertEqual(fallback.selectedQuality, 80)
        XCTAssertEqual(fallback.videoStream.id, 80)
        XCTAssertEqual(fallback.videoStream.videoCodecFamily, .hevc)
        XCTAssertEqual(fallback.audioStream.id, 30280)
        XCTAssertEqual(fallback.variant.videoURL?.absoluteString, v80HEVCURL)
        XCTAssertEqual(fallback.variant.audioURL?.absoluteString, audioPrimaryURL)

        // Policy drift across await MUST recompute rather than reusing stale policy results
        let driftedPolicy = PlayURLData.CanonicalVariantProjection.Policy(
            cdnPreference: .automatic,
            codecPreference: .forceH264,
            requiresHardwareDecode: true,
            prefersBackupAudioURL: true,
            declaredNetwork: nil,
            isCellularNetwork: false,
            excludeBiliMCDN: false)
        let recomputed = best.resolveDecision(
            requestedQuality: 116,
            currentPolicy: driftedPolicy,
            buildVariants: countedBuilder)

        XCTAssertEqual(buildCounter.withLock { $0 }, 2)
        let driftedFallback = try XCTUnwrap(recomputed.verifiedFallbackCandidate)
        XCTAssertEqual(driftedFallback.selectedQuality, 80)
        XCTAssertEqual(driftedFallback.videoStream.id, 80)
        XCTAssertEqual(driftedFallback.videoStream.videoCodecFamily, .h264)
        XCTAssertEqual(driftedFallback.audioStream.id, 30280)
        XCTAssertEqual(driftedFallback.variant.videoURL?.absoluteString, v80H264URL)
        XCTAssertEqual(driftedFallback.variant.audioURL?.absoluteString, audioBackupURL)
    }

    func testCanonicalProjectionHFRAndAdvertisedHFRFallbackGroundTruth() throws {
        let v116Fps60URL = "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/v116_60.m4s?deadline=1999999999"
        let v80Fps30URL = "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/v80_30.m4s?deadline=1999999999"

        let hfr60Data = try decodePlayURL([
            "code": 0,
            "quality": 116,
            "accept_quality": [116, 80],
            "accept_description": ["高清 1080P60", "高清 1080P"],
            "dash": [
                "duration": 90,
                "video": [
                    makeVideoStream(id: 116, codecs: "hev1.1.6.L120.90", codecid: 12, baseURL: v116Fps60URL, frameRate: "60"),
                    makeVideoStream(id: 80, codecs: "hev1.1.6.L120.90", codecid: 12, baseURL: v80Fps30URL, frameRate: "30")
                ],
                "audio": [makeAudioStream()]
            ]
        ])

        let p60 = hfr60Data.canonicalVariantProjection(
            codecPreference: .preferHEVC, requiresHardwareDecode: true, prefersBackupAudioURL: false)
        XCTAssertTrue(p60.hasPlayableMediaQuality(116))
        XCTAssertEqual(p60.startupCandidateQuality(requestedQuality: 116), 116)
        XCTAssertTrue(p60.hasPlayableAdvertisedHFRFallback(quality: 116, codecFamily: .hevc))
        XCTAssertFalse(p60.hasPlayableAdvertisedHFRFallback(quality: 116, codecFamily: .h264))
        XCTAssertNil(p60.verifiedUnavailableFallbackCandidate(requestedQuality: 116))

        // Low-fps 116 (30fps AVC) when 120 is requested: 120 is explicitly unavailable,
        // 116 fails true HFR playable-quality check (<50fps) yet satisfies advertised HFR fallback.
        let v116Fps30URL = "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/v116_30.m4s?deadline=1999999999"
        let hfr30FallbackData = try decodePlayURL([
            "code": 0,
            "quality": 116,
            "accept_quality": [116, 80],
            "accept_description": ["高清 1080P60", "高清 1080P"],
            "dash": [
                "duration": 90,
                "video": [
                    makeVideoStream(id: 116, codecs: "avc1.640028", codecid: 7, baseURL: v116Fps30URL, frameRate: "30")
                ],
                "audio": [makeAudioStream()]
            ]
        ])

        let p30 = hfr30FallbackData.canonicalVariantProjection(
            codecPreference: .preferHEVC, requiresHardwareDecode: true, prefersBackupAudioURL: false)
        XCTAssertFalse(p30.hasPlayableMediaQuality(116))
        XCTAssertTrue(p30.hasMediaPayloadQuality(116))
        XCTAssertTrue(p30.hasPlayableAdvertisedHFRFallback(quality: 116))
        XCTAssertTrue(p30.hasPlayableAdvertisedHFRFallback(quality: 116, codecFamily: .h264))
        XCTAssertFalse(p30.hasPlayableAdvertisedHFRFallback(quality: 116, codecFamily: .hevc))
        XCTAssertTrue(p30.hasExplicitlyUnavailableQuality(120))
        XCTAssertTrue(p30.canUseUnavailablePreferredStartupFallback(requestedQuality: 120, isAuthoritativeSource: true))
        XCTAssertFalse(p30.canUseUnavailablePreferredStartupFallback(requestedQuality: 120, isAuthoritativeSource: false))
        XCTAssertEqual(p30.startupCandidateQuality(requestedQuality: 120), 116)

        let hfrFallback = try XCTUnwrap(p30.verifiedUnavailableFallbackCandidate(requestedQuality: 120))
        XCTAssertEqual(hfrFallback.selectedQuality, 116)
        XCTAssertEqual(hfrFallback.videoStream.id, 116)
        XCTAssertEqual(hfrFallback.videoStream.videoCodecFamily, .h264)
        XCTAssertEqual(hfrFallback.audioStream.id, 30280)
        XCTAssertEqual(hfrFallback.variant.videoURL?.absoluteString, v116Fps30URL)
    }

    func testCanonicalProjectionIsolatesDifferingCodecAudioAndMCDNPolicies() throws {
        let data = try decodePlayURL([
            "code": 0,
            "quality": 80,
            "accept_quality": [80],
            "accept_description": ["高清 1080P"],
            "dash": [
                "duration": 60,
                "video": [
                    makeVideoStream(
                        id: 80, codecs: "av01.0.08M.08", codecid: 13,
                        baseURL: "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/v80_av1.m4s?deadline=1999999999",
                        bandwidth: 1_500_000
                    ),
                    makeVideoStream(
                        id: 80, codecs: "hev1.1.6.L120.90", codecid: 12,
                        baseURL: "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/v80_hevc.m4s?deadline=1999999999",
                        bandwidth: 2_000_000
                    ),
                    makeVideoStream(
                        id: 80, codecs: "avc1.640028", codecid: 7,
                        baseURL: "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/v80_h264.m4s?deadline=1999999999",
                        bandwidth: 2_500_000
                    )
                ],
                "audio": [makeAudioStream()]
            ]
        ])

        let hevcProj = data.canonicalVariantProjection(
            cdnPreference: .automatic, codecPreference: .forceHEVC, requiresHardwareDecode: true, prefersBackupAudioURL: false)
        let h264Proj = data.canonicalVariantProjection(
            cdnPreference: .automatic, codecPreference: .forceH264, requiresHardwareDecode: true, prefersBackupAudioURL: true)
        let mcdnExcludedPolicy = PlayURLData.CanonicalVariantProjection.Policy(
            cdnPreference: .automatic, codecPreference: .forceHEVC, requiresHardwareDecode: true,
            prefersBackupAudioURL: false, declaredNetwork: nil, isCellularNetwork: false, excludeBiliMCDN: true)
        let mcdnAllowedPolicy = PlayURLData.CanonicalVariantProjection.Policy(
            cdnPreference: .automatic, codecPreference: .forceHEVC, requiresHardwareDecode: true,
            prefersBackupAudioURL: false, declaredNetwork: nil, isCellularNetwork: false, excludeBiliMCDN: false)

        XCTAssertNotEqual(hevcProj.policy, h264Proj.policy)
        XCTAssertNotEqual(mcdnExcludedPolicy, mcdnAllowedPolicy)
        XCTAssertEqual(hevcProj.firstPlayableVariant(quality: 80)?.videoStream?.videoCodecFamily, .hevc)
        XCTAssertEqual(h264Proj.firstPlayableVariant(quality: 80)?.videoStream?.videoCodecFamily, .h264)
        XCTAssertEqual(
            hevcProj.firstPlayableVariant(quality: 80)?.audioURL?.absoluteString,
            "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/audio_primary.m4s?deadline=1999999999")
        XCTAssertEqual(
            h264Proj.firstPlayableVariant(quality: 80)?.audioURL?.absoluteString,
            "https://upos-sz-mirrorhw.bilivideo.com/upgcxcode/audio_backup.m4s?deadline=1999999999")
    }

    func testCanonicalProjectionHandlesMissingAudioDuplicateAcceptQualityAndDURL() throws {
        // Missing audio: DASH video cannot pair without audio
        let missingAudio = try decodePlayURL([
            "code": 0,
            "quality": 80,
            "accept_quality": [80, 64],
            "dash": [
                "duration": 60,
                "video": [
                    makeVideoStream(
                        id: 80, codecs: "hev1.1.6.L120.90", codecid: 12,
                        baseURL: "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/v80.m4s?deadline=1999999999"
                    )
                ],
                "audio": []
            ]
        ])
        let missingProj = missingAudio.canonicalVariantProjection(
            codecPreference: .preferHEVC, requiresHardwareDecode: true, prefersBackupAudioURL: false)
        XCTAssertFalse(missingProj.hasPlayableStreamPayload)
        XCTAssertFalse(missingProj.hasPlayableMediaQuality(80))
        XCTAssertNil(missingProj.startupCandidateQuality(requestedQuality: 80))
        XCTAssertNil(missingProj.verifiedUnavailableFallbackCandidate(requestedQuality: 116))

        // Duplicate accept_quality entries: deduplicated in first-seen order with first description retained
        let v80URL = "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/v80.m4s?deadline=1999999999"
        let v64URL = "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/v64.m4s?deadline=1999999999"
        let dupAccept = try decodePlayURL([
            "code": 0,
            "quality": 80,
            "accept_quality": [80, 80, 64, 64, 32],
            "accept_description": ["1080P", "1080P-dup", "720P", "720P-dup", "480P"],
            "dash": [
                "duration": 60,
                "video": [
                    makeVideoStream(id: 80, codecs: "hev1.1.6.L120.90", codecid: 12, baseURL: v80URL),
                    makeVideoStream(id: 64, codecs: "hev1.1.6.L120.90", codecid: 12, baseURL: v64URL)
                ],
                "audio": [makeAudioStream()]
            ]
        ])
        let dupProj = dupAccept.canonicalVariantProjection(
            codecPreference: .preferHEVC, requiresHardwareDecode: true, prefersBackupAudioURL: false)
        XCTAssertEqual(dupProj.variants.map(\.quality), [80, 64, 32])
        let playableVariants = dupProj.variants.filter(\.isPlayable)
        XCTAssertEqual(playableVariants.map(\.quality), [80, 64])
        XCTAssertEqual(playableVariants[0].title, "1080P")
        XCTAssertEqual(playableVariants[0].videoStream?.videoCodecFamily, .hevc)
        XCTAssertEqual(playableVariants[0].videoURL?.absoluteString, v80URL)
        XCTAssertEqual(playableVariants[0].audioStream?.id, 30280)
        XCTAssertEqual(playableVariants[1].title, "720P")
        XCTAssertEqual(playableVariants[1].videoURL?.absoluteString, v64URL)
        XCTAssertEqual(dupProj.advertisedQualities, Set([80, 64, 32]))
        XCTAssertEqual(dupProj.highestPlayableQuality, 80)

        // Progressive single-file DURL (no DASH audio/videoStream)
        let durlURL = "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/single.mp4?deadline=1999999999"
        let durlData = try decodePlayURL([
            "code": 0,
            "quality": 64,
            "accept_quality": [64, 32],
            "durl": [
                ["url": durlURL]
            ]
        ])
        let durlProj = durlData.canonicalVariantProjection(
            codecPreference: .preferHEVC, requiresHardwareDecode: true, prefersBackupAudioURL: false)
        XCTAssertTrue(durlProj.hasPlayableStreamPayload)
        XCTAssertTrue(durlProj.hasPlayableMediaQuality(64))
        let durlVariant = try XCTUnwrap(durlProj.firstPlayableVariant(quality: 64))
        XCTAssertTrue(durlVariant.isProgressiveFastStart)
        XCTAssertEqual(durlVariant.videoURL?.absoluteString, durlURL)
        XCTAssertNil(durlVariant.videoStream)
        XCTAssertNil(durlVariant.audioStream)
        XCTAssertNil(durlProj.verifiedUnavailableFallbackCandidate(requestedQuality: 80))
    }

    // MARK: - Requirement 2: Passive Telemetry & Preserved Budget/Hedge Constants

    func testPreservedTimeoutAndHedgeBudgetConstantsAreUnchanged() {
        // 150 ms hedge delay
        XCTAssertEqual(MPVOpenRangeHedgeGate.defaultHedgeDelayNanoseconds, 150_000_000)
        // 250 ms audio round-1 single-open timeout & 420 ms general audio precheck budget
        XCTAssertEqual(MPVAudioStartupPrecheck.singleOpenRound1BudgetSeconds, 0.25, accuracy: 1e-9)
        XCTAssertEqual(MPVAudioStartupPrecheck.budgetSeconds, 0.42, accuracy: 1e-9)
        // 650 ms video open-range trial total budget (tightened from 900 ms in 1177)
        XCTAssertEqual(MPVStableVideoRangeRelayPolicy.videoOpenRangeTrialMaxBudgetSeconds, 0.65, accuracy: 1e-9)
        // 1.7 s native audio attach command timeout
        XCTAssertEqual(MPVAudioRecoveryTiming.attachCommandTimeout, 1.7, accuracy: 1e-9)
    }

    func testImmutableDiagSnapshotPreservesSnapshotAgainstCallerMutationAndRejectsInvalidJSON() throws {
        var mutableNested: [String: Any] = ["phase": "initial", "bytes": 1024]
        var payload: [String: Any] = [
            "event": "preflightJoinTimingV1",
            "workerDoneMs": 42.5,
            "ok": true,
            "nested": mutableNested,
            "items": [1, "two", NSNull()]
        ]
        let capturedAt = Date(timeIntervalSince1970: 1_700_000_000.125)
        let snapshot = try XCTUnwrap(MacImmutableDiagSnapshot.capture(payload, at: capturedAt))

        // Mutate caller structures after capture — snapshot must remain immutable.
        mutableNested["phase"] = "mutated"
        payload["event"] = "mutated"
        payload["workerDoneMs"] = 999.0

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let encoded = try XCTUnwrap(snapshot.encodeJSONData(timestampFormatter: formatter))
        let decoded = try XCTUnwrap(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])

        XCTAssertEqual(decoded["event"] as? String, "preflightJoinTimingV1")
        XCTAssertEqual(decoded["workerDoneMs"] as? Double, 42.5)
        XCTAssertEqual(decoded["ok"] as? Bool, true)
        XCTAssertEqual(decoded["ts"] as? String, "2023-11-14T22:13:20.125Z")
        let decodedNested = try XCTUnwrap(decoded["nested"] as? [String: Any])
        XCTAssertEqual(decodedNested["phase"] as? String, "initial")
        XCTAssertEqual(decodedNested["bytes"] as? Int, 1024)

        // Invalid values (NaN, Infinity, non-JSON object) must fail closed without throwing
        XCTAssertNil(MacImmutableDiagSnapshot.capture(["event": "bad", "nan": Double.nan]))
        XCTAssertNil(MacImmutableDiagSnapshot.capture(["event": "bad", "inf": Double.infinity]))
        XCTAssertNil(MacImmutableDiagSnapshot.capture(["event": "bad", "obj": NSObject()]))
    }

    func testPreflightJoinTelemetryComputesWorkerActorAndEnqueueTimestamps() throws {
        let tapAt = 100.0
        var join = MacPreflightJoinTelemetry(attempt: UUID())
        join.videoWorkerDoneAt = 100.120
        join.videoActorReturnAt = 100.128
        join.audioWorkerDoneAt = 100.145
        join.audioActorReturnAt = 100.155
        join.nativeEnqueueAt = 100.165

        let evidence = join.evidenceFields(tapAt: tapAt)
        XCTAssertEqual(evidence["workerDoneMs"], "145.0")
        XCTAssertEqual(evidence["actorReturnMs"], "155.0")
        XCTAssertEqual(evidence["nativeEnqueueMs"], "165.0")
        XCTAssertEqual(evidence["videoWorkerDoneMs"], "120.0")
        XCTAssertEqual(evidence["audioWorkerDoneMs"], "145.0")
        XCTAssertEqual(evidence["workerToActorReturnMs"], "10.0")
        XCTAssertEqual(evidence["actorReturnToNativeEnqueueMs"], "10.0")

        let diag = join.diagPayload(tapAt: tapAt)
        XCTAssertNotNil(MacImmutableDiagSnapshot.capture(diag))
        XCTAssertEqual(try XCTUnwrap(diag["workerDoneMs"] as? Double), 145.0, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(diag["actorReturnMs"] as? Double), 155.0, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(diag["nativeEnqueueMs"] as? Double), 165.0, accuracy: 0.01)
    }

    func testStartupNetworkClockReportsObservedWindowsAndExplicitUnknownWhenUnobserved() {
        let tapAt = 100.0

        // Observed live /view and WBI network windows
        let observed = MacStartupNetworkClock(
            viewNetworkStartAt: 100.012,
            viewNetworkEndAt: 100.095,
            wbiNetworkStartAt: 100.015,
            wbiNetworkEndAt: 100.140)
        let observedFields = observed.evidenceFields(tapAt: tapAt)
        XCTAssertEqual(observedFields["viewNetworkStartMs"], "12.0")
        XCTAssertEqual(observedFields["viewNetworkEndMs"], "95.0")
        XCTAssertEqual(observedFields["viewNetworkDurationMs"], "83.0")
        XCTAssertEqual(observedFields["wbiNetworkStartMs"], "15.0")
        XCTAssertEqual(observedFields["wbiNetworkEndMs"], "140.0")
        XCTAssertEqual(observedFields["wbiNetworkDurationMs"], "125.0")

        // Unobserved windows (e.g. cached /view, suppressed WBI, or PGC) emit explicit "unknown"
        let emptyFields = MacStartupNetworkClock().evidenceFields(tapAt: tapAt)
        XCTAssertEqual(emptyFields["viewNetworkStartMs"], "unknown")
        XCTAssertEqual(emptyFields["viewNetworkEndMs"], "unknown")
        XCTAssertEqual(emptyFields["viewNetworkDurationMs"], "unknown")
        XCTAssertEqual(emptyFields["wbiNetworkStartMs"], "unknown")
        XCTAssertEqual(emptyFields["wbiNetworkEndMs"], "unknown")
        XCTAssertEqual(emptyFields["wbiNetworkDurationMs"], "unknown")

        // Pre-tap speculative WBI start: tap-relative start is "unknown" (never negative),
        // while post-tap end and true HTTP duration remain exact.
        let preTap = MacStartupNetworkClock(
            viewNetworkStartAt: nil,
            viewNetworkEndAt: nil,
            wbiNetworkStartAt: 99.950,
            wbiNetworkEndAt: 100.020)
        let preTapFields = preTap.evidenceFields(tapAt: tapAt)
        XCTAssertEqual(preTapFields["wbiNetworkStartMs"], "unknown")
        XCTAssertEqual(preTapFields["wbiNetworkEndMs"], "20.0")
        XCTAssertEqual(preTapFields["wbiNetworkDurationMs"], "70.0")
    }

    func testAudioPostVerifyTimingAndAudioEvidenceSerializeCleanly() throws {
        let tapAt = 500.0
        let postVerify = MacAudioPostVerifyTiming(
            audioVerifiedAt: 500.310,
            unpauseBeginAt: 500.312,
            unpauseDoneAt: 500.320,
            readyEmittedAt: 500.340)

        let evidence = postVerify.evidenceFields(tapAt: tapAt)
        XCTAssertEqual(evidence["audioVerifiedMs"], "310.0")
        XCTAssertEqual(evidence["unpauseBeginMs"], "312.0")
        XCTAssertEqual(evidence["unpauseDoneMs"], "320.0")
        XCTAssertEqual(evidence["readyEmittedMs"], "340.0")
        XCTAssertEqual(evidence["verifiedToUnpauseMs"], "2.0")
        XCTAssertEqual(evidence["unpauseDurationMs"], "8.0")
        XCTAssertEqual(evidence["unpauseToReadyMs"], "20.0")
        XCTAssertEqual(evidence["verifiedToReadyMs"], "30.0")

        let postVerifyPayload = postVerify.diagPayload(tapAt: tapAt)
        XCTAssertNotNil(MacImmutableDiagSnapshot.capture(postVerifyPayload))

        var audioEv = MacNativeAudioEvidence(
            phase: .experimentalLocalReply,
            audioRound: 1,
            candidateIndex: 0,
            commandID: 7,
            rc: -12,
            abortRequested: true,
            roundMs: 1705.2,
            commandMs: 1700.4,
            selected: nil,
            exactFilename: nil,
            selectedReceiptCandidateIndex: nil,
            sampleRate: nil,
            abortReason: "timeoutAborted",
            audioRelayByteProgress: "observed",
            audioRelayPhase: "firstBytesDelivered",
            audioRelayRequestCount: 1,
            audioRelayFirstChunkBytes: 4096,
            audioRelayDeliveredBytes: 16384,
            audioRelayFirstByteMs: 18.5,
            audioRelayLastByteMs: 42.0)
        let observedPayload = audioEv.payload
        XCTAssertEqual(observedPayload["nativeRC"] as? Int32, -12)
        XCTAssertEqual(observedPayload["abortRequested"] as? Bool, true)
        XCTAssertEqual(observedPayload["abortReason"] as? String, "timeoutAborted")
        XCTAssertEqual(observedPayload["audioRelayByteProgress"] as? String, "observed")
        XCTAssertEqual(observedPayload["audioRelayDeliveredBytes"] as? Int64, 16384)
        XCTAssertNotNil(MacImmutableDiagSnapshot.capture(observedPayload))

        // Unobserved audio relay byte progress must explicitly report "unknown"
        audioEv.audioRelayByteProgress = "unknown"
        audioEv.audioRelayDeliveredBytes = nil
        let unknownPayload = audioEv.payload
        XCTAssertEqual(unknownPayload["audioRelayByteProgress"] as? String, "unknown")
        XCTAssertNotNil(MacImmutableDiagSnapshot.capture(unknownPayload))
    }

    func testDirectSingleDURLMilestonesEmitExplicitUnknownForUnobservableFields() throws {
        let tapAt = 200.0
        var startupMilestones = MacNativeStartupMilestones()
        startupMilestones.directSingleDURLMilestones = MacDirectSingleDURLMilestones(routeKind: "directSingleDURL")
        startupMilestones.record(.startFile, at: 200.050)
        startupMilestones.record(.fileLoaded, at: 202.150)

        let evidence = startupMilestones.fields(tapAt: tapAt)
        XCTAssertEqual(evidence["durlRouteKind"], "directSingleDURL")
        XCTAssertEqual(evidence["durlStartFileMs"], "50.0")
        XCTAssertEqual(evidence["durlFileLoadedMs"], "2150.0")
        XCTAssertEqual(evidence["durlStartFileToFileLoadedMs"], "2100.0")
        // Unobservable sub-milestones must emit explicit "unknown", never fabricated numbers
        XCTAssertEqual(evidence["durlFirstDemuxCacheMs"], "unknown")
        XCTAssertEqual(evidence["durlConnectMs"], "unknown")
        XCTAssertEqual(evidence["durlFirstByteMs"], "unknown")
        XCTAssertEqual(evidence["durlTailIndexMs"], "unknown")
        XCTAssertEqual(evidence["durlRetryCount"], "unknown")

        // When passive demux cache becomes observable, only that field becomes numeric
        startupMilestones.directSingleDURLMilestones?.firstDemuxCacheAt = 201.800
        let diag = try XCTUnwrap(startupMilestones.directSingleDURLMilestones?.diagPayload(tapAt: tapAt))
        XCTAssertEqual(diag["durlRouteKind"] as? String, "directSingleDURL")
        XCTAssertEqual(try XCTUnwrap(diag["durlFirstDemuxCacheMs"] as? Double), 1800.0, accuracy: 0.01)
        XCTAssertEqual(diag["durlConnectMs"] as? String, "unknown")
        XCTAssertEqual(diag["durlFirstByteMs"] as? String, "unknown")
        XCTAssertEqual(diag["durlTailIndexMs"] as? String, "unknown")
        XCTAssertEqual(diag["durlRetryCount"] as? String, "unknown")
        XCTAssertNotNil(MacImmutableDiagSnapshot.capture(diag))
    }

    func testOpenRangeHedgeGateReportsPassiveStartAndCancelReasons() async {
        // Case 1: Hedge delay elapses before primary proof -> .hedgeDelayElapsed
        let gateDelay = MPVOpenRangeHedgeGate()
        let delayReason = await gateDelay.waitForBackupWithReason(after: {
            try await Task.sleep(nanoseconds: 1_000_000)
        })
        XCTAssertEqual(delayReason, .hedgeDelayElapsed)
        XCTAssertTrue(delayReason.shouldStartBackup)

        // Case 2: Primary attempt ends before delay -> .primaryAttemptEnded
        let gateEnded = MPVOpenRangeHedgeGate()
        gateEnded.primaryAttemptEnded()
        let endedReason = await gateEnded.waitForBackupWithReason(after: {
            try await Task.sleep(nanoseconds: 5_000_000_000)
        })
        XCTAssertEqual(endedReason, .primaryAttemptEnded)
        XCTAssertTrue(endedReason.shouldStartBackup)

        // Case 3: Primary proves body before delay -> .notStartedPrimaryProven
        let gateProven = MPVOpenRangeHedgeGate()
        gateProven.primaryProven()
        let provenReason = await gateProven.waitForBackupWithReason(after: {
            try await Task.sleep(nanoseconds: 5_000_000_000)
        })
        XCTAssertEqual(provenReason, .notStartedPrimaryProven)
        XCTAssertFalse(provenReason.shouldStartBackup)

        // HedgeTelemetry serializes cleanly
        var hedge = MPVStableVideoRangeRelay.HedgeTelemetry()
        hedge.primaryHeaderValidatedMs = 45
        hedge.primaryBodyVerifiedMs = 62
        hedge.backupTriggerReason = "none"
        hedge.winnerRole = "primary"
        hedge.backupCancelReason = "notStartedPrimaryProven"
        let fields = hedge.diagFields
        XCTAssertEqual(fields["primaryHeaderMs"] as? Int, 45)
        XCTAssertEqual(fields["primaryBodyMs"] as? Int, 62)
        XCTAssertEqual(fields["hedgeWinner"] as? String, "primary")
        XCTAssertEqual(fields["backupCancelReason"] as? String, "notStartedPrimaryProven")
        XCTAssertNotNil(MacImmutableDiagSnapshot.capture(fields))
    }

    // MARK: - Final Dot Cross-Review Corrections

    private final class MockRangeOutputSink: HLSRangeOutputSink {
        struct FailWriteError: Error {}
        private let failAtWriteIndex: OSAllocatedUnfairLock<Set<Int>>
        private let state = OSAllocatedUnfairLock(initialState: (writes: [Data](), closed: false, callCount: 0))

        init(failAtWriteIndices: Set<Int> = []) {
            self.failAtWriteIndex = OSAllocatedUnfairLock(initialState: failAtWriteIndices)
        }

        func write(_ data: Data) async throws {
            let idx = state.withLock { s -> Int in
                let current = s.callCount
                s.callCount += 1
                return current
            }
            if failAtWriteIndex.withLock({ $0.contains(idx) }) {
                throw FailWriteError()
            }
            state.withLock { $0.writes.append(data) }
        }

        func close() {
            state.withLock { $0.closed = true }
        }

        var writtenByteCount: Int {
            state.withLock { $0.writes.reduce(0) { $0 + $1.count } }
        }
    }

    func testObservingAudioRangeSinkCountsBodyBytesForSplitCoalescedAndSinglePacketPrefix() async throws {
        // Case (a): split header across multiple writes (including straddling write) + subsequent body writes
        do {
            let mock = MockRangeOutputSink()
            let recorded = OSAllocatedUnfairLock(initialState: [Int]())
            let header = Data("HTTP/1.1 206 Partial Content\r\nContent-Type: audio/mp4\r\n\r\n".utf8)
            let sink = MPVStableVideoRangeRelay.ObservingAudioRangeSink(
                inner: mock,
                headerByteCount: header.count
            ) { bytes in
                recorded.withLock { $0.append(bytes) }
            }

            let part1 = header.prefix(20)
            let part2 = header.dropFirst(20)
            try await sink.write(Data(part1))
            try await sink.write(Data(part2))
            try await sink.write(Data(repeating: 0xAA, count: 512))
            try await sink.write(Data(repeating: 0xBB, count: 1024))

            XCTAssertEqual(recorded.withLock { $0 }, [512, 1024])
            XCTAssertEqual(mock.writtenByteCount, header.count + 1536)
        }

        // Case (b): coalesced header + first body chunk in very first write + subsequent body writes
        do {
            let mock = MockRangeOutputSink()
            let recorded = OSAllocatedUnfairLock(initialState: [Int]())
            let header = Data("HTTP/1.1 206 Partial Content\r\nContent-Length: 12288\r\n\r\n".utf8)
            let firstBody = Data(repeating: 0x11, count: 4096)
            let secondBody = Data(repeating: 0x22, count: 8192)
            let sink = MPVStableVideoRangeRelay.ObservingAudioRangeSink(
                inner: mock,
                headerByteCount: header.count
            ) { bytes in
                recorded.withLock { $0.append(bytes) }
            }

            var coalesced = Data()
            coalesced.append(header)
            coalesced.append(firstBody)
            try await sink.write(coalesced)
            try await sink.write(secondBody)

            XCTAssertEqual(recorded.withLock { $0 }, [4096, 8192])
            XCTAssertEqual(recorded.withLock { $0.reduce(0, +) }, 12288)
        }

        // Case (c): entire prefix satisfied in a single coalesced first packet
        do {
            let mock = MockRangeOutputSink()
            let recorded = OSAllocatedUnfairLock(initialState: [Int]())
            let header = Data("HTTP/1.1 206 Partial Content\r\nContent-Length: 2048\r\n\r\n".utf8)
            let entirePrefix = Data(repeating: 0x33, count: 2048)
            let sink = MPVStableVideoRangeRelay.ObservingAudioRangeSink(
                inner: mock,
                headerByteCount: header.count
            ) { bytes in
                recorded.withLock { $0.append(bytes) }
            }

            var singlePacket = Data()
            singlePacket.append(header)
            singlePacket.append(entirePrefix)
            try await sink.write(singlePacket)

            XCTAssertEqual(recorded.withLock { $0 }, [2048])
        }

        // Failed writes must NEVER consume header bytes or report body bytes
        do {
            let mock = MockRangeOutputSink(failAtWriteIndices: [0, 2])
            let recorded = OSAllocatedUnfairLock(initialState: [Int]())
            let header = Data("HTTP/1.1 206 Partial Content\r\n\r\n".utf8)
            let sink = MPVStableVideoRangeRelay.ObservingAudioRangeSink(
                inner: mock,
                headerByteCount: header.count
            ) { bytes in
                recorded.withLock { $0.append(bytes) }
            }

            var coalesced = Data()
            coalesced.append(header)
            coalesced.append(Data(repeating: 0x44, count: 1000))
            do {
                try await sink.write(coalesced)
                XCTFail("Expected write 0 to throw")
            } catch {}
            XCTAssertEqual(recorded.withLock { $0 }, [])

            // Write 1 succeeds: header must still be deducted accurately from this successful write
            try await sink.write(coalesced)
            XCTAssertEqual(recorded.withLock { $0 }, [1000])

            // Write 2 fails: must not count body bytes
            do {
                try await sink.write(Data(repeating: 0x55, count: 500))
                XCTFail("Expected write 2 to throw")
            } catch {}
            XCTAssertEqual(recorded.withLock { $0 }, [1000])
        }
    }

    func testExperimentalAudioScopedByteProgressFencesSeekEpochAndConnectionAndMinimizesMainLockFlushes() throws {
        let routeID = UUID()
        var scoped = MPVStableVideoRangeRelay.ExperimentalAudioScopedByteProgress(routeID: routeID, seekEpoch: 0)

        // GET 1 on seekEpoch 0, connection 10
        let box1 = try XCTUnwrap(scoped.beginGET(connectionID: 10, seekEpoch: 0, requestedStartByte: 0, requestedLengthBytes: 65536))
        XCTAssertTrue(box1.recordBodyChunk(4096, at: 100.010))
        // Subsequent chunks stay lock-local without requiring main-lock flush
        XCTAssertFalse(box1.recordBodyChunk(8192, at: 100.020))
        XCTAssertFalse(box1.recordBodyChunk(4096, at: 100.030))

        // Mid-stream snapshot sees all locally accumulated bytes even before flush
        let midSnapCapture = try XCTUnwrap(scoped.captureForSnapshot(expectedSeekEpoch: 0))
        let midSnap = midSnapCapture.1?.overlay(onto: midSnapCapture.0) ?? midSnapCapture.0
        XCTAssertEqual(midSnap.seekEpoch, 0)
        XCTAssertEqual(midSnap.connectionID, 10)
        XCTAssertEqual(midSnap.requestCount, 1)
        XCTAssertEqual(midSnap.firstChunkBytes, 4096)
        XCTAssertEqual(midSnap.totalDeliveredBytes, 16384)
        XCTAssertEqual(midSnap.phase, "firstBytesDelivered")

        // Superseding GET 2 on same seekEpoch (connection 11) fences stale connection 10
        let box2 = try XCTUnwrap(scoped.beginGET(connectionID: 11, seekEpoch: 0, requestedStartByte: 16384, requestedLengthBytes: 32768))
        XCTAssertFalse(scoped.flushFirstBodyByte(key: box1.key, counts: box1.snapshot()))
        XCTAssertFalse(scoped.finish(key: box1.key, counts: box1.snapshot(), phase: "cancelled"))

        XCTAssertTrue(box2.recordBodyChunk(2048, at: 100.050))
        XCTAssertTrue(scoped.flushFirstBodyByte(key: box2.key, counts: box2.snapshot()))
        let get2Capture = try XCTUnwrap(scoped.captureForSnapshot(expectedSeekEpoch: 0))
        let get2Snap = get2Capture.1?.overlay(onto: get2Capture.0) ?? get2Capture.0
        XCTAssertEqual(get2Snap.connectionID, 11)
        XCTAssertEqual(get2Snap.requestCount, 2)
        XCTAssertEqual(get2Snap.totalDeliveredBytes, 2048)
        XCTAssertEqual(get2Snap.phase, "firstBytesDelivered")

        // Advancing seekEpoch resets progress cleanly and blocks stale seekEpoch 0 flushes/completions
        scoped.resetForSeekEpoch(1)
        XCTAssertNil(scoped.captureForSnapshot(expectedSeekEpoch: 0))
        XCTAssertFalse(scoped.flushFirstBodyByte(key: box2.key, counts: box2.snapshot()))
        XCTAssertFalse(scoped.finish(key: box2.key, counts: box2.snapshot(), phase: "abortedAfterResponse"))

        let seek1Capture = try XCTUnwrap(scoped.captureForSnapshot(expectedSeekEpoch: 1))
        XCTAssertEqual(seek1Capture.0.seekEpoch, 1)
        XCTAssertNil(seek1Capture.0.connectionID)
        XCTAssertEqual(seek1Capture.0.requestCount, 0)
        XCTAssertEqual(seek1Capture.0.totalDeliveredBytes, 0)
        XCTAssertEqual(seek1Capture.0.phase, "awaitingRequest")

        // GET on seekEpoch 1 completes cleanly
        let box3 = try XCTUnwrap(scoped.beginGET(connectionID: 12, seekEpoch: 1, requestedStartByte: 100_000, requestedLengthBytes: 4096))
        XCTAssertTrue(box3.recordBodyChunk(4096, at: 101.010))
        XCTAssertTrue(scoped.finish(key: box3.key, counts: box3.snapshot(), phase: "completed"))
        let doneCapture = try XCTUnwrap(scoped.captureForSnapshot(expectedSeekEpoch: 1))
        XCTAssertEqual(doneCapture.0.totalDeliveredBytes, 4096)
        XCTAssertEqual(doneCapture.0.phase, "completed")
        XCTAssertNil(doneCapture.1)
    }

    func testImmutableDiagSnapshotPreservesExactBoolVsNumericZeroOneJSONRoundtrip() throws {
        let payload: [String: Any] = [
            "boolTrue": true,
            "boolFalse": false,
            "intZero": Int(0),
            "intOne": Int(1),
            "int64Zero": Int64(0),
            "int64One": Int64(1),
            "uintZero": UInt(0),
            "uintOne": UInt(1),
            "doubleZero": Double(0.0),
            "doubleOne": Double(1.0),
            "nsBoolTrue": NSNumber(value: true),
            "nsBoolFalse": NSNumber(value: false),
            "nsIntZero": NSNumber(value: 0),
            "nsIntOne": NSNumber(value: 1),
            "nsDoubleZero": NSNumber(value: 0.0),
            "nsDoubleOne": NSNumber(value: 1.0)
        ]

        let snapshot = try XCTUnwrap(MacImmutableDiagSnapshot.capture(payload, at: Date(timeIntervalSince1970: 1_700_000_000)))
        XCTAssertEqual(snapshot.fields["boolTrue"], .bool(true))
        XCTAssertEqual(snapshot.fields["boolFalse"], .bool(false))
        XCTAssertEqual(snapshot.fields["intZero"], .int64(0))
        XCTAssertEqual(snapshot.fields["intOne"], .int64(1))
        XCTAssertEqual(snapshot.fields["int64Zero"], .int64(0))
        XCTAssertEqual(snapshot.fields["int64One"], .int64(1))
        XCTAssertEqual(snapshot.fields["uintZero"], .uint64(0))
        XCTAssertEqual(snapshot.fields["uintOne"], .uint64(1))
        XCTAssertEqual(snapshot.fields["doubleZero"], .double(0.0))
        XCTAssertEqual(snapshot.fields["doubleOne"], .double(1.0))
        XCTAssertEqual(snapshot.fields["nsBoolTrue"], .bool(true))
        XCTAssertEqual(snapshot.fields["nsBoolFalse"], .bool(false))
        XCTAssertEqual(snapshot.fields["nsIntZero"], .int64(0))
        XCTAssertEqual(snapshot.fields["nsIntOne"], .int64(1))
        XCTAssertEqual(snapshot.fields["nsDoubleZero"], .double(0.0))
        XCTAssertEqual(snapshot.fields["nsDoubleOne"], .double(1.0))

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let jsonData = try XCTUnwrap(snapshot.encodeJSONData(timestampFormatter: formatter))
        let jsonText = try XCTUnwrap(String(data: jsonData, encoding: .utf8))

        // Verify exact serialized JSON tokens (true/false vs 0/1)
        XCTAssertTrue(jsonText.contains("\"boolTrue\":true"), jsonText)
        XCTAssertTrue(jsonText.contains("\"boolFalse\":false"), jsonText)
        XCTAssertTrue(jsonText.contains("\"intZero\":0"), jsonText)
        XCTAssertTrue(jsonText.contains("\"intOne\":1"), jsonText)
        XCTAssertTrue(jsonText.contains("\"doubleZero\":0"), jsonText)
        XCTAssertTrue(jsonText.contains("\"doubleOne\":1"), jsonText)
        XCTAssertTrue(jsonText.contains("\"nsBoolTrue\":true"), jsonText)
        XCTAssertTrue(jsonText.contains("\"nsBoolFalse\":false"), jsonText)
        XCTAssertTrue(jsonText.contains("\"nsIntZero\":0"), jsonText)
        XCTAssertTrue(jsonText.contains("\"nsIntOne\":1"), jsonText)
        XCTAssertTrue(jsonText.contains("\"nsDoubleZero\":0"), jsonText)
        XCTAssertTrue(jsonText.contains("\"nsDoubleOne\":1"), jsonText)

        // Roundtrip through JSONSerialization -> MacImmutableDiagSnapshot must keep Bool vs numeric distinct
        let decoded = try XCTUnwrap(try JSONSerialization.jsonObject(with: jsonData) as? [String: Any])
        let roundtripped = try XCTUnwrap(MacImmutableDiagSnapshot.capture(decoded, at: snapshot.capturedAt))
        XCTAssertEqual(roundtripped.fields["boolTrue"], .bool(true))
        XCTAssertEqual(roundtripped.fields["boolFalse"], .bool(false))
        XCTAssertEqual(roundtripped.fields["nsBoolTrue"], .bool(true))
        XCTAssertEqual(roundtripped.fields["nsBoolFalse"], .bool(false))
        XCTAssertNotEqual(roundtripped.fields["intZero"], .bool(false))
        XCTAssertNotEqual(roundtripped.fields["intOne"], .bool(true))
        XCTAssertNotEqual(roundtripped.fields["doubleZero"], .bool(false))
        XCTAssertNotEqual(roundtripped.fields["doubleOne"], .bool(true))
        XCTAssertNotEqual(roundtripped.fields["nsIntZero"], .bool(false))
        XCTAssertNotEqual(roundtripped.fields["nsIntOne"], .bool(true))
    }

    func testDirectSingleDURLMilestonesEnforcePostRestartUnknownRouteMatchAndAttemptBinding() throws {
        let tapAt = 300.0
        let attemptA = UUID()
        let attemptB = UUID()

        // Route classification matches launchPlan consistently
        XCTAssertEqual(MacDirectSingleDURLMilestones.routeKind(hasRelay: true, isProgressiveFastStart: true), "relayDASH")
        XCTAssertEqual(MacDirectSingleDURLMilestones.routeKind(hasRelay: false, isProgressiveFastStart: true), "directSingleDURL")
        XCTAssertEqual(MacDirectSingleDURLMilestones.routeKind(hasRelay: false, isProgressiveFastStart: false), "directDASH")
        XCTAssertEqual(MacDirectSingleDURLMilestones.routeKind(hasRelay: false, isProgressiveFastStart: true, isLocalFile: true), "directDASH")

        // 1. Late demux marker from a prior attempt MUST be rejected
        var milestones = MacNativeStartupMilestones(attemptID: attemptB)
        milestones.directSingleDURLMilestones = MacDirectSingleDURLMilestones(
            routeKind: MacDirectSingleDURLMilestones.directSingleDURLRouteKind,
            attemptID: attemptB
        )
        milestones.record(.startFile, at: 300.040)
        XCTAssertFalse(milestones.recordDirectSingleDURLDemuxCache(at: 300.200, attemptID: attemptA, sawRestart: false))
        XCTAssertEqual(milestones.fields(tapAt: tapAt, expectedAttemptID: attemptB, expectedRouteKind: "directSingleDURL")["durlFirstDemuxCacheMs"], "unknown")

        // 2. Valid pre-fileLoaded / pre-restart demux cache marker for matching attempt is accepted
        XCTAssertTrue(milestones.recordDirectSingleDURLDemuxCache(at: 300.350, attemptID: attemptB, sawRestart: false))
        milestones.record(.fileLoaded, at: 300.500)
        milestones.record(.restart, at: 300.600)
        let validFields = milestones.fields(tapAt: tapAt, expectedAttemptID: attemptB, expectedRouteKind: "directSingleDURL")
        XCTAssertEqual(validFields["durlFirstDemuxCacheMs"], "350.0")
        XCTAssertEqual(validFields["durlFirstDemuxCacheKind"], MacDirectSingleDURLMilestones.demuxCacheMarkerSemantics)
        XCTAssertEqual(validFields["durlFirstByteMs"], "unknown")

        // 3. Mismatched attempt or mismatched launchPlan route kind MUST NOT emit DURL milestones
        XCTAssertTrue(milestones.fields(tapAt: tapAt, expectedAttemptID: attemptA, expectedRouteKind: "directSingleDURL").isEmpty)
        let wrongRouteFields = milestones.fields(tapAt: tapAt, expectedAttemptID: attemptB, expectedRouteKind: "directDASH")
        XCTAssertNil(wrongRouteFields["durlRouteKind"])
        XCTAssertNil(wrongRouteFields["durlFirstDemuxCacheMs"])
        XCTAssertFalse(try XCTUnwrap(milestones.directSingleDURLMilestones?.matches(attemptID: attemptA, expectedRouteKind: "directSingleDURL")))
        XCTAssertFalse(try XCTUnwrap(milestones.directSingleDURLMilestones?.matches(attemptID: attemptB, expectedRouteKind: "relayDASH")))

        // 4. Post-restart (and post-fileLoaded) demux cache marker MUST emit explicit "unknown"
        var postRestart = MacNativeStartupMilestones(attemptID: attemptB)
        postRestart.directSingleDURLMilestones = MacDirectSingleDURLMilestones(
            routeKind: MacDirectSingleDURLMilestones.directSingleDURLRouteKind,
            attemptID: attemptB
        )
        postRestart.record(.startFile, at: 300.040)
        postRestart.record(.fileLoaded, at: 300.500)
        postRestart.record(.restart, at: 300.600)
        XCTAssertFalse(postRestart.recordDirectSingleDURLDemuxCache(at: 300.750, attemptID: attemptB, sawRestart: true))
        XCTAssertFalse(postRestart.recordDirectSingleDURLDemuxCache(at: 300.550, attemptID: attemptB, sawRestart: false))
        // Even if assigned directly after restartAt/fileLoadedAt, serialization enforces "unknown"
        postRestart.directSingleDURLMilestones?.firstDemuxCacheAt = 300.750
        let postRestartEvidence = postRestart.fields(tapAt: tapAt, expectedAttemptID: attemptB, expectedRouteKind: "directSingleDURL")
        XCTAssertEqual(postRestartEvidence["durlFirstDemuxCacheMs"], "unknown")
        let postRestartDiag = try XCTUnwrap(postRestart.directSingleDURLMilestones?.diagPayload(tapAt: tapAt))
        XCTAssertEqual(postRestartDiag["durlFirstDemuxCacheMs"] as? String, "unknown")
    }

    // MARK: - R4 Stream C: Captured excludeBiliMCDN Policy, Policy Drift, /view Receipt Window, WBI Scope, Mac playURLSource

    func testCanonicalProjectionHonorsCapturedExcludeBiliMCDNAndEnforcesDefaultMCDNRejection() throws {
        let mcdn112URL = "https://xy119x147x1x1xy.mcdn.bilivideo.cn:4483/v1/resource/v112_mcdn.m4s?deadline=1999999999"
        let clean80URL = "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/v80_clean.m4s?deadline=1999999999"
        let data = try decodePlayURL([
            "code": 0,
            "quality": 112,
            "accept_quality": [112, 80],
            "accept_description": ["高清 1080P+", "高清 1080P"],
            "dash": [
                "duration": 60,
                "video": [
                    makeVideoStream(
                        id: 112, codecs: "hev1.1.6.L120.90", codecid: 12,
                        baseURL: mcdn112URL, backupURL: [], bandwidth: 4_000_000
                    ),
                    makeVideoStream(
                        id: 80, codecs: "hev1.1.6.L120.90", codecid: 12,
                        baseURL: clean80URL, backupURL: [], bandwidth: 2_000_000
                    )
                ],
                "audio": [makeAudioStream()]
            ]
        ])

        // Default policy MUST continue strictly excluding MCDN URLs.
        let defaultPolicy = PlayURLData.CanonicalVariantProjection.Policy.currentDefault()
        if defaultPolicy.excludeBiliMCDN {
            let defaultProjection = data.canonicalVariantProjection(policy: defaultPolicy)
            XCTAssertFalse(defaultProjection.hasPlayableMediaQuality(112))
            XCTAssertTrue(defaultProjection.hasPlayableMediaQuality(80))
            XCTAssertEqual(defaultProjection.startupCandidateQuality(requestedQuality: 112), 80)
            XCTAssertNil(defaultProjection.firstPlayableVariant(quality: 112))
        }

        // Captured policy excludeBiliMCDN: true vs false MUST produce genuinely distinct
        // candidate variants from the captured Policy without reading live global UserDefaults.
        let excludeMCDNPolicy = PlayURLData.CanonicalVariantProjection.Policy(
            cdnPreference: .automatic, codecPreference: .preferHEVC, requiresHardwareDecode: true,
            prefersBackupAudioURL: false, declaredNetwork: nil, isCellularNetwork: false, excludeBiliMCDN: true)
        let allowMCDNPolicy = PlayURLData.CanonicalVariantProjection.Policy(
            cdnPreference: .automatic, codecPreference: .preferHEVC, requiresHardwareDecode: true,
            prefersBackupAudioURL: false, declaredNetwork: nil, isCellularNetwork: false, excludeBiliMCDN: false)

        let excludedProjection = data.canonicalVariantProjection(policy: excludeMCDNPolicy)
        let allowedProjection = data.canonicalVariantProjection(policy: allowMCDNPolicy)

        XCTAssertFalse(excludedProjection.hasPlayableMediaQuality(112))
        XCTAssertTrue(excludedProjection.hasPlayableMediaQuality(80))
        XCTAssertEqual(excludedProjection.startupCandidateQuality(requestedQuality: 112), 80)
        XCTAssertEqual(excludedProjection.firstPlayableVariant(quality: 80)?.videoURL?.absoluteString, clean80URL)

        XCTAssertTrue(allowedProjection.hasPlayableMediaQuality(112))
        XCTAssertEqual(allowedProjection.startupCandidateQuality(requestedQuality: 112), 112)
        XCTAssertNotNil(allowedProjection.firstPlayableVariant(quality: 112)?.videoURL)
        // Automatic mode rescues /v1/resource/ MCDN URLs when excludeBiliMCDN is false,
        // whereas excludeBiliMCDN: true rejects them completely before rescue.
        XCTAssertEqual(
            allowedProjection.firstPlayableVariant(quality: 112)?.videoURL?.host,
            "proxy-tf-all-ws.bilivideo.com")
        // With .baseURL preference, excludeBiliMCDN: false keeps the exact MCDN URL while true rejects it.
        let baseAllowMCDNPolicy = PlayURLData.CanonicalVariantProjection.Policy(
            cdnPreference: .baseURL, codecPreference: .preferHEVC, requiresHardwareDecode: true,
            prefersBackupAudioURL: false, declaredNetwork: nil, isCellularNetwork: false, excludeBiliMCDN: false)
        let baseExcludeMCDNPolicy = PlayURLData.CanonicalVariantProjection.Policy(
            cdnPreference: .baseURL, codecPreference: .preferHEVC, requiresHardwareDecode: true,
            prefersBackupAudioURL: false, declaredNetwork: nil, isCellularNetwork: false, excludeBiliMCDN: true)
        XCTAssertEqual(
            data.canonicalVariantProjection(policy: baseAllowMCDNPolicy).firstPlayableVariant(quality: 112)?.videoURL?.absoluteString,
            mcdn112URL)
        XCTAssertNil(
            data.canonicalVariantProjection(policy: baseExcludeMCDNPolicy).firstPlayableVariant(quality: 112))

        // MCDN primary + clean backup stream: excludeBiliMCDN: true selects clean backup,
        // and MCDN-only stream is filtered out.
        let mixedBackupData = try decodePlayURL([
            "code": 0,
            "quality": 80,
            "accept_quality": [80],
            "dash": [
                "duration": 60,
                "video": [
                    makeVideoStream(
                        id: 80, codecs: "hev1.1.6.L120.90", codecid: 12,
                        baseURL: mcdn112URL, backupURL: [clean80URL], bandwidth: 2_000_000
                    )
                ],
                "audio": [makeAudioStream()]
            ]
        ])
        let mixedExcluded = mixedBackupData.canonicalVariantProjection(policy: excludeMCDNPolicy)
        XCTAssertEqual(mixedExcluded.firstPlayableVariant(quality: 80)?.videoURL?.absoluteString, clean80URL)
    }

    func testPolicyDriftRefusesCachedProjectionReuseAndInvalidatesVerifiedFallback() async throws {
        // Case A: 112 is explicitly unavailable; fallback 80 is MCDN-only.
        // Race runs under excludeBiliMCDN: false -> verified fallback 80 is valid.
        // When policy drifts to excludeBiliMCDN: true -> reuse is refused AND verifiedFallbackCandidate is invalidated.
        let mcdn80URL = "https://xy119x147x1x1xy.mcdn.bilivideo.cn:4483/v1/resource/v80_mcdn.m4s?deadline=1999999999"
        let mcdnFallbackData = try decodePlayURL([
            "code": 0,
            "quality": 80,
            "accept_quality": [80],
            "accept_description": ["高清 1080P"],
            "dash": [
                "duration": 60,
                "video": [
                    makeVideoStream(
                        id: 80, codecs: "hev1.1.6.L120.90", codecid: 12,
                        baseURL: mcdn80URL, backupURL: [], bandwidth: 2_000_000
                    )
                ],
                "audio": [makeAudioStream()]
            ]
        ])

        let allowMCDNPolicy = PlayURLData.CanonicalVariantProjection.Policy(
            cdnPreference: .automatic, codecPreference: .preferHEVC, requiresHardwareDecode: true,
            prefersBackupAudioURL: false, declaredNetwork: nil, isCellularNetwork: false, excludeBiliMCDN: false)
        let excludeMCDNPolicy = PlayURLData.CanonicalVariantProjection.Policy(
            cdnPreference: .automatic, codecPreference: .preferHEVC, requiresHardwareDecode: true,
            prefersBackupAudioURL: false, declaredNetwork: nil, isCellularNetwork: false, excludeBiliMCDN: true)

        let routingPlan = StartupPlayURLRoutingPlan(
            schedulingDecision: .init(primaryRoute: .wbi, fallbackRoute: nil),
            shouldRaceWBI: true, piliPlusStyleEnabled: true, allowsWebpage: false, allowsDelayedHedge: false)
        let outcome = await SharedStartupPlayURLRace.run(
            routingPlan: routingPlan,
            requestedQuality: 112,
            startupGrace: 0,
            webpageHedge: nil,
            projectionPolicy: allowMCDNPolicy,
            request: { _, _ in
                StartupPlayURLAttempt(
                    stage: "startupWBI", route: .wbi, elapsedMilliseconds: 25,
                    data: mcdnFallbackData, error: nil, isAuthoritativePlayURLSource: true)
            })
        let best = try XCTUnwrap(outcome.best)
        XCTAssertTrue(best.isVerifiedUnavailablePreferredFallback)
        XCTAssertEqual(best.verifiedFallbackCandidate?.selectedQuality, 80)

        // Same policy: reuses single-pass race projection without recomputing.
        let samePolicyDecision = best.resolveDecision(requestedQuality: 112, currentPolicy: allowMCDNPolicy)
        XCTAssertTrue(samePolicyDecision.didReuseProjection)
        XCTAssertFalse(samePolicyDecision.hasRequestedMedia)
        XCTAssertTrue(samePolicyDecision.isVerifiedUnavailablePreferredFallback)
        XCTAssertEqual(samePolicyDecision.verifiedFallbackCandidate?.selectedQuality, 80)

        // Policy drifts to excludeBiliMCDN: true -> refuses cached reuse and invalidates fallback!
        let driftedDecision = best.resolveDecision(requestedQuality: 112, currentPolicy: excludeMCDNPolicy)
        XCTAssertFalse(driftedDecision.didReuseProjection)
        XCTAssertFalse(driftedDecision.hasRequestedMedia)
        XCTAssertFalse(driftedDecision.isVerifiedUnavailablePreferredFallback)
        XCTAssertNil(driftedDecision.verifiedFallbackCandidate)
        XCTAssertNil(driftedDecision.candidateQuality)

        // Case B: VerifiedStartupFallbackProof rejects excludeBiliMCDN drift.
        let cachedFallback = try XCTUnwrap(samePolicyDecision.verifiedFallbackCandidate)
        let proof = VerifiedStartupFallbackProof(
            bvid: "BV1mcdn00001", cid: 1001, page: nil,
            requestedQuality: 112, selectedQuality: cachedFallback.selectedQuality,
            networkGeneration: 7, cachePlatform: "mac-startup-wbi-v18-web-hevc",
            requiresHardwareDecode: true, prefersBackupAudioURL: false,
            verifiedVideoStream: cachedFallback.videoStream,
            verifiedAudioStream: cachedFallback.audioStream,
            isCIDBound: true,
            excludeBiliMCDN: false)
        let allowProjection = mcdnFallbackData.canonicalVariantProjection(policy: allowMCDNPolicy)
        let excludeProjection = mcdnFallbackData.canonicalVariantProjection(policy: excludeMCDNPolicy)
        XCTAssertTrue(proof.permitsCachedFallback(
            data: mcdnFallbackData, bvid: "BV1mcdn00001", cid: 1001, page: nil,
            requestedQuality: 112, networkGeneration: 7, cachePlatform: "mac-startup-wbi-v18-web-hevc",
            requiresHardwareDecode: true, prefersBackupAudioURL: false,
            selected: cachedFallback.variant, projection: allowProjection, excludeBiliMCDN: false))
        XCTAssertFalse(proof.permitsCachedFallback(
            data: mcdnFallbackData, bvid: "BV1mcdn00001", cid: 1001, page: nil,
            requestedQuality: 112, networkGeneration: 7, cachePlatform: "mac-startup-wbi-v18-web-hevc",
            requiresHardwareDecode: true, prefersBackupAudioURL: false,
            selected: cachedFallback.variant, projection: excludeProjection))

        // Case C: Codec policy drift recomputes verifiedFallbackCandidate to match new codec policy.
        let cleanHEVC80 = "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/v80_hevc.m4s?deadline=1999999999"
        let cleanH26480 = "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/v80_h264.m4s?deadline=1999999999"
        let codecDriftData = try decodePlayURL([
            "code": 0,
            "quality": 80,
            "accept_quality": [80],
            "dash": [
                "duration": 60,
                "video": [
                    makeVideoStream(id: 80, codecs: "hev1.1.6.L120.90", codecid: 12, baseURL: cleanHEVC80),
                    makeVideoStream(id: 80, codecs: "avc1.640028", codecid: 7, baseURL: cleanH26480)
                ],
                "audio": [makeAudioStream()]
            ]
        ])
        let hevcPolicy = PlayURLData.CanonicalVariantProjection.Policy(
            cdnPreference: .automatic, codecPreference: .forceHEVC, requiresHardwareDecode: true,
            prefersBackupAudioURL: false, declaredNetwork: nil, isCellularNetwork: false, excludeBiliMCDN: true)
        let h264Policy = PlayURLData.CanonicalVariantProjection.Policy(
            cdnPreference: .automatic, codecPreference: .forceH264, requiresHardwareDecode: true,
            prefersBackupAudioURL: false, declaredNetwork: nil, isCellularNetwork: false, excludeBiliMCDN: true)
        let codecOutcome = await SharedStartupPlayURLRace.run(
            routingPlan: routingPlan, requestedQuality: 112, startupGrace: 0, webpageHedge: nil,
            projectionPolicy: hevcPolicy,
            request: { _, _ in
                StartupPlayURLAttempt(
                    stage: "startupWBI", route: .wbi, elapsedMilliseconds: 20,
                    data: codecDriftData, error: nil, isAuthoritativePlayURLSource: true)
            })
        let codecBest = try XCTUnwrap(codecOutcome.best)
        XCTAssertEqual(codecBest.verifiedFallbackCandidate?.videoStream.videoCodecFamily, .hevc)
        let h264Decision = codecBest.resolveDecision(requestedQuality: 112, currentPolicy: h264Policy)
        XCTAssertFalse(h264Decision.didReuseProjection)
        XCTAssertTrue(h264Decision.isVerifiedUnavailablePreferredFallback)
        XCTAssertEqual(h264Decision.verifiedFallbackCandidate?.videoStream.videoCodecFamily, .h264)
        XCTAssertEqual(h264Decision.verifiedFallbackCandidate?.variant.videoURL?.absoluteString, cleanH26480)
    }

    @MainActor
    func testResolvedSearchReceiptUsesSharedOneShotExactPartClaimBeforeAdoptingRawFlight() throws {
        let bvid="BV1xx411c7mD",cid=342
        let auth=BiliAccountCredentialSnapshot(accountMID:17,cookieHeader:"SESSDATA=test",anonymousCookieHeader:"",
            accessKey:nil,credentialKind:.web,isLoggedIn:true,csrfToken:"csrf",version:9,isPurposeEnabled:true)
        let scope=DesktopCatalog.StartupWarmScope(accountVersion:9,accountMID:17,loggedIn:true,purposeEnabled:true,
            network:.init(networkClass:"wifi",protocolFamily:"automatic",networkGeneration:5),codec:.preferHEVC,
            backupAudio:false,requiresHardwareDecode:true,isCellularNetwork:false,networkSelection:.automatic,
            streamSource:.defaultValue,fallbackDeadlineEnabled:false)
        let key=DesktopCatalog.StartupWarmKey(bvid:bvid,cid:nil,page:nil,preferredQuality:112,
            codecPolicy:scope.codec.rawValue,scope:scope)
        let otherQuality=DesktopCatalog.StartupWarmKey(bvid:bvid,cid:nil,page:nil,preferredQuality:80,
            codecPolicy:scope.codec.rawValue,scope:scope)
        let pages=[VideoPage(cid:341,page:1,part:nil,duration:nil,dimension:nil),
            VideoPage(cid:cid,page:2,part:nil,duration:nil,dimension:nil)]
        let details=DesktopCatalog.Details(cid:341,desc:nil,pages:pages,dimension:nil,aid:123,bvid:bvid)
        let exact=BiliPlaybackLinkAdmission(bvid:bvid,aid:123,page:2,cid:cid)
        let keys=WBIKeys(imgKey:String(repeating:"a",count:32),subKey:String(repeating:"b",count:32))
        typealias Reservation=SharedExplicitLinkRawReservation<DesktopCatalog.StartupWarmKey,DesktopCatalog.PreloadedSearchWBI>
        typealias RawTask=Task<(result:Result<PlayURLData,Error>,requestStartedAt:UInt64),Never>
        func reservation(_ captured:DesktopCatalog.StartupWarmKey,verified:Bool)throws->(Reservation,RawTask) {
            let r=try XCTUnwrap(Reservation(part:try XCTUnwrap(exact.overlapCandidate),scope:captured))
            let query=SharedPiliPlusWBIStartupPolicy.primaryProbeQuality(requestedQuality:112)
            let handle=DesktopCatalog.PreloadedSearchWBI(cid:cid,queryQuality:query,keys:keys,key:key,rawOwnerID:r.ownerID)
            XCTAssertTrue(r.attach(handle,cancel:{handle.cancel()}))
            let raw=RawTask {
                try? await Task.sleep(for:.seconds(5))
                return (.failure(CancellationError()),0)
            }
            handle.attachHTTP(raw)
            if verified {
                XCTAssertTrue(r.verify(admission:exact,authoritativeBVID:bvid,authoritativeAID:123,
                    defaultCID:341,pages:pages,currentScope:captured))
            }
            return (r,raw)
        }
        let (accepted,raw)=try reservation(key,verified:true)
        defer{raw.cancel()}
        let receipt=DesktopCatalog.ResolvedSearchDetailReceipt(details:details,key:key,account:auth,requestedCID:cid,
            expiresAt:Date().addingTimeInterval(20),preflightReservation:accepted)
        let adopted=try XCTUnwrap(receipt.takeWithPreloadedWBI(expectedKey:key,account:auth,selectedCID:cid))
        XCTAssertEqual(adopted.preloadedWBI?.rawOwnerID,accepted.ownerID)
        XCTAssertNil(receipt.takeWithPreloadedWBI(expectedKey:key,account:auth,selectedCID:cid))
        accepted.retire()
        XCTAssertFalse(raw.isCancelled)
        adopted.preloadedWBI?.cancel()
        XCTAssertTrue(raw.isCancelled)
        // A foreign or unverified reservation may not expose its raw handle.
        for (rejected,raw) in [try reservation(otherQuality,verified:true),try reservation(key,verified:false)] {
            defer{raw.cancel()}
            let receipt=DesktopCatalog.ResolvedSearchDetailReceipt(details:details,key:key,account:auth,requestedCID:cid,
                expiresAt:Date().addingTimeInterval(20),preflightReservation:rejected)
            let result=try XCTUnwrap(receipt.takeWithPreloadedWBI(expectedKey:key,account:auth,selectedCID:cid))
            XCTAssertNil(result.preloadedWBI)
            XCTAssertEqual(result.details.bvid,bvid)
            XCTAssertFalse(rejected.isReserved)
            XCTAssertTrue(raw.isCancelled)
        }
    }

    @MainActor
    func testResolvedSearchDetailReceiptCarriesViewNetworkWindowAndPreTapReportsUnknown() throws {
        let auth = BiliAccountCredentialSnapshot(
            accountMID: 42, cookieHeader: "SESSDATA=test", anonymousCookieHeader: "",
            accessKey: nil, credentialKind: .web, isLoggedIn: true, csrfToken: "csrf",
            version: 1, isPurposeEnabled: true)
        let scope = DesktopCatalog.StartupWarmScope(
            accountVersion: 1, accountMID: 42, loggedIn: true, purposeEnabled: true,
            network: PlaybackCDNRouteHealthScope.current(), codec: .preferHEVC,
            backupAudio: false, requiresHardwareDecode: true, isCellularNetwork: false,
            networkSelection: .automatic, streamSource: .defaultValue, fallbackDeadlineEnabled: false)
        let key = DesktopCatalog.StartupWarmKey(
            bvid: "BV1search001", cid: nil, page: nil, preferredQuality: 80,
            codecPolicy: VideoCodecPreference.preferHEVC.rawValue, scope: scope)
        let details = DesktopCatalog.Details(
            cid: 9001, desc: nil, pages: nil, dimension: nil, aid: 123, bvid: "BV1search001")

        // 1. Receipt carries exact /view (start, end) window on one-shot matching consumption.
        let receipt = DesktopCatalog.ResolvedSearchDetailReceipt(
            details: details, key: key, account: auth, requestedCID: 9001,
            expiresAt: Date().addingTimeInterval(20),
            viewNetworkWindow: (start: 200.015, end: 200.095))
        let taken = try XCTUnwrap(receipt.takeWithPreloadedWBI(expectedKey: key, account: auth, selectedCID: 9001))
        XCTAssertEqual(taken.details.cid, 9001)
        XCTAssertEqual(try XCTUnwrap(taken.viewNetworkWindow?.start), 200.015, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(taken.viewNetworkWindow?.end), 200.095, accuracy: 0.0001)
        // One-shot: replay returns nil.
        XCTAssertNil(receipt.takeWithPreloadedWBI(expectedKey: key, account: auth, selectedCID: 9001))

        // 2. Expired or mismatched receipt returns nil and drops window.
        let expiredReceipt = DesktopCatalog.ResolvedSearchDetailReceipt(
            details: details, key: key, account: auth, requestedCID: 9001,
            expiresAt: Date().addingTimeInterval(-1),
            viewNetworkWindow: (start: 200.015, end: 200.095))
        XCTAssertNil(expiredReceipt.takeWithPreloadedWBI(expectedKey: key, account: auth, selectedCID: 9001))

        // 3. Cold search post-tap /view window reports exact tap-relative start/end/duration.
        let coldClock = MacStartupNetworkClock(
            viewNetworkStartAt: taken.viewNetworkWindow?.start,
            viewNetworkEndAt: taken.viewNetworkWindow?.end,
            wbiNetworkStartAt: 200.020,
            wbiNetworkEndAt: 200.140)
        let coldEvidence = DesktopCatalog.startupNetworkEvidence(
            clock: coldClock, wbiWindowScope: .winningAttempt, tapAt: 200.0, cache: "miss")
        XCTAssertEqual(coldEvidence["viewNetworkStartMs"], "15.0")
        XCTAssertEqual(coldEvidence["viewNetworkEndMs"], "95.0")
        XCTAssertEqual(coldEvidence["viewNetworkDurationMs"], "80.0")
        XCTAssertEqual(coldEvidence["wbiNetworkStartMs"], "20.0")
        XCTAssertEqual(coldEvidence["wbiNetworkEndMs"], "140.0")
        XCTAssertEqual(coldEvidence["wbiNetworkDurationMs"], "120.0")
        XCTAssertEqual(coldEvidence["wbiWindowScope"], "winningAttempt")

        // 4. Pre-tap /view window and cached/warm reuse strictly emit "unknown".
        let preTapClock = MacStartupNetworkClock(
            viewNetworkStartAt: 199.900, viewNetworkEndAt: 199.980,
            wbiNetworkStartAt: 199.910, wbiNetworkEndAt: 199.990)
        let preTapEvidence = DesktopCatalog.startupNetworkEvidence(
            clock: preTapClock, wbiWindowScope: .winningAttempt, tapAt: 200.0, cache: "miss")
        XCTAssertEqual(preTapEvidence["viewNetworkStartMs"], "unknown")
        XCTAssertEqual(preTapEvidence["viewNetworkEndMs"], "unknown")
        XCTAssertEqual(preTapEvidence["viewNetworkDurationMs"], "unknown")
        XCTAssertEqual(preTapEvidence["wbiNetworkStartMs"], "unknown")
        XCTAssertEqual(preTapEvidence["wbiNetworkEndMs"], "unknown")
        XCTAssertEqual(preTapEvidence["wbiNetworkDurationMs"], "unknown")
        XCTAssertEqual(preTapEvidence["wbiWindowScope"], "unknown")

        let warmCachedEvidence = DesktopCatalog.startupNetworkEvidence(
            clock: coldClock, wbiWindowScope: .winningAttempt, tapAt: 200.0, cache: "ready")
        XCTAssertEqual(warmCachedEvidence["viewNetworkStartMs"], "unknown")
        XCTAssertEqual(warmCachedEvidence["viewNetworkEndMs"], "unknown")
        XCTAssertEqual(warmCachedEvidence["viewNetworkDurationMs"], "unknown")
        XCTAssertEqual(warmCachedEvidence["wbiNetworkStartMs"], "unknown")
        XCTAssertEqual(warmCachedEvidence["wbiNetworkEndMs"], "unknown")
        XCTAssertEqual(warmCachedEvidence["wbiNetworkDurationMs"], "unknown")
        XCTAssertEqual(warmCachedEvidence["wbiWindowScope"], "unknown")
    }

    @MainActor
    func testWBIWindowScopeAttributionAndMacPlayURLSourceWiring() throws {
        // 1. WBI winning attempt window is labeled "winningAttempt" ONLY when route == .wbi
        //    and the window came from that winning attempt.
        let winning = DesktopCatalog.resolveWBIWindowObservation(
            responseOrigin: .wbi,
            winningAttemptWindow: (start: 100.010, end: 100.080),
            lastAttemptWindow: (start: 100.090, end: 100.150))
        XCTAssertEqual(winning.scope, .winningAttempt)
        XCTAssertEqual(try XCTUnwrap(winning.window?.start), 100.010, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(winning.window?.end), 100.080, accuracy: 0.0001)

        // 2. Fallback candidate from .wbi without matched winning attempt is labeled "lastAttempt".
        let lastOnly = DesktopCatalog.resolveWBIWindowObservation(
            responseOrigin: .wbi,
            winningAttemptWindow: nil,
            lastAttemptWindow: (start: 100.090, end: 100.150))
        XCTAssertEqual(lastOnly.scope, .lastAttempt)
        XCTAssertEqual(try XCTUnwrap(lastOnly.window?.start), 100.090, accuracy: 0.0001)

        // 3. When webpage or full fallback transaction wins, observed WBI window is "nonWinningAttempt".
        let webpageWon = DesktopCatalog.resolveWBIWindowObservation(
            responseOrigin: .webpage,
            winningAttemptWindow: (start: 100.010, end: 100.080),
            lastAttemptWindow: (start: 100.090, end: 100.150))
        XCTAssertEqual(webpageWon.scope, .nonWinningAttempt)
        XCTAssertEqual(try XCTUnwrap(webpageWon.window?.start), 100.090, accuracy: 0.0001)

        let fallbackWon = DesktopCatalog.resolveWBIWindowObservation(
            responseOrigin: .fallbackTransactionUnknown,
            winningAttemptWindow: nil,
            lastAttemptWindow: (start: 100.030, end: 100.120))
        XCTAssertEqual(fallbackWon.scope, .nonWinningAttempt)

        // 4. Unobserved WBI emits nil window + "unknown" scope.
        let unobserved = DesktopCatalog.resolveWBIWindowObservation(
            responseOrigin: .webpage, winningAttemptWindow: nil, lastAttemptWindow: nil)
        XCTAssertNil(unobserved.window)
        XCTAssertEqual(unobserved.scope, .unknown)

        // 5. Mac playURLSource mapping and ledger wiring alongside playURLRequestSource.
        XCTAssertEqual(DesktopCatalog.startupPlayURLSource(cache: "miss", requestSource: .foreground), "network")
        XCTAssertEqual(DesktopCatalog.startupPlayURLSource(cache: "unusableFallback", requestSource: .foreground), "network")
        XCTAssertEqual(DesktopCatalog.startupPlayURLSource(cache: "ready", requestSource: .preload), "pendingCache")
        XCTAssertEqual(DesktopCatalog.startupPlayURLSource(cache: "ready", requestSource: .foreground), "playableCache")
        XCTAssertEqual(DesktopCatalog.startupPlayURLSource(cache: "joined", requestSource: .preload), "pendingCache")
        XCTAssertEqual(
            DesktopCatalog.startupPlayURLSource(cache: "networkFailureDeferredCache", requestSource: .foreground),
            "playableCacheFallbackAfterNetworkFailure")

        let ledger = StartupTapMeasurementLedger(clock: { 400.0 }, eventSink: { _ in })
        let owner = UUID()
        let tap = try XCTUnwrap(ledger.begin(bvid: "BV1src00001", cid: 505, source: "macCard", at: 400.0, ownerID: owner))
        _ = try XCTUnwrap(ledger.claim(bvid: "BV1src00001", cid: 505, at: 400.005, ownerID: owner))
        XCTAssertTrue(ledger.bind(tap, bvid: "BV1src00001", cid: 505))
        ledger.evidence(tap, values: [
            "cache": "miss",
            "playURLWinningRoute": MacStartupResponseOrigin.wbi.rawValue,
            "playURLRequestSource": StartupPlayURLRequestSource.foreground.rawValue,
            "playURLSource": DesktopCatalog.startupPlayURLSource(cache: "miss", requestSource: .foreground),
            "tapToAPIReadyMs": "42.0"
        ])
        let snap = try XCTUnwrap(ledger.snapshot(ownerID: owner, tapID: tap.id, bvid: "BV1src00001", cid: 505, attemptID: nil))
        XCTAssertEqual(snap.playURLSource, "network")
        let presentation = StartupDiagnosticsPresentation.make(snapshot: snap)
        let sourceRow = try XCTUnwrap(presentation.contextRows.first(where: { $0.title == StartupDiagnosticsPresentation.playURLSourceTitle }))
        XCTAssertEqual(sourceRow.value, "网络请求")
    }
}
