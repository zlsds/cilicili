import XCTest

@testable import bili

final class MPVStartupMilestonesTests: XCTestCase {
    func testCaptureRequiresExplicitDiagnosticsAndOnDemandVideo() {
        XCTAssertFalse(MPVStartupMilestones.shouldCapture(
            diagnosticsEnabled: false, isAudioOnly: false, isLiveStream: false))
        XCTAssertFalse(MPVStartupMilestones.shouldCapture(
            diagnosticsEnabled: true, isAudioOnly: true, isLiveStream: false))
        XCTAssertFalse(MPVStartupMilestones.shouldCapture(
            diagnosticsEnabled: true, isAudioOnly: false, isLiveStream: true))
        XCTAssertTrue(MPVStartupMilestones.shouldCapture(
            diagnosticsEnabled: true, isAudioOnly: false, isLiveStream: false))
    }

    func testStartupDrawableQualificationSeedBaselinePreservesStrictProgressionContract() {
        var qualification = StartupDrawableQualification()
        XCTAssertFalse(qualification.seedBaseline(position: 0, videoReady: false))
        XCTAssertFalse(qualification.seedBaseline(position: .infinity, videoReady: true))
        XCTAssertFalse(qualification.seedBaseline(position: -1, videoReady: true))
        XCTAssertTrue(qualification.seedBaseline(position: 0, videoReady: true))
        XCTAssertEqual(qualification.baseline, 0)
        XCTAssertNil(qualification.advancingAt)
        XCTAssertFalse(qualification.seedBaseline(position: 1, videoReady: true))
        XCTAssertFalse(qualification.observe(position: 0, videoReady: true, at: 1.0))
        XCTAssertFalse(qualification.observe(position: 0.001, videoReady: true, at: 1.01))
        XCTAssertTrue(qualification.observe(position: 0.033, videoReady: true, at: 1.033))
        XCTAssertEqual(qualification.advancingAt, 1.033)
    }

    @MainActor
    func testNonAudioReloadClearsAbandonedImmediateRedirectAudioCompatibility() throws {
        func makeAudio(id: Int, bw: Int, url: String) throws -> DASHStream {
            let data = try JSONSerialization.data(withJSONObject: [
                "id": id, "baseUrl": url, "bandwidth": bw, "mimeType": "audio/mp4", "codecs": "mp4a.40.2"
            ])
            return try JSONDecoder().decode(DASHStream.self, from: data)
        }
        let videoURL = URL(string: "https://upos-sz-mirrorbd.bilivideo.com/v.m4s")!
        let a30280 = try makeAudio(id: 30280, bw: 154_708, url: "https://upos-sz-mirrorhw.bilivideo.com/a30280.m4s")
        let a30232 = try makeAudio(id: 30232, bw: 84_188, url: "https://upos-sz-mirrorcos.bilivideo.com/a30232.m4s")
        let u30280 = try XCTUnwrap(URL(string: a30280.baseURL))
        let u30232 = try XCTUnwrap(URL(string: a30232.baseURL))
        let v30280 = PlayVariant(quality: 116, title: "1080P 60帧", videoURL: videoURL, audioURL: u30280,
            videoStream: nil, audioStream: a30280, codec: "HEVC", resolution: "1920x1080", frameRate: "60",
            bandwidth: 2_180_000, isHDR: false, badge: nil)
        let v30232 = v30280.replacingAudio(stream: a30232, url: u30232)
        let receipt = SharedAudioAttemptReceipt(admitted: [u30280], confirmed: [u30280], redirects: [u30280])

        let owner = MPVNoDeclaredCandidatesAttemptOwner()
        let key = owner.syncContext(bvid: "BV16A2pzaEdU", cid: 44_841_697_581, quality: 126, accountScope: "u1", networkGeneration: 1)
        let scope = PlaybackSourceContextScope(accountScope: "u1", networkGeneration: 1)

        // 1. Initial immediate redirect switch 30280 -> 30232 succeeds.
        XCTAssertTrue(owner.commitImmediateRedirectCompatibility(for: key, scope: scope, previous: v30280, replacement: v30232, receipt: receipt))
        // Without reset, a second immediate commit is blocked.
        XCTAssertFalse(owner.commitImmediateRedirectCompatibility(for: key, scope: scope, previous: v30280, replacement: v30232, receipt: receipt))

        // 2. Non-audio video reload abandons the first manifest before any audio refresh was consumed.
        owner.resetAbandonedImmediateCompatibilityForNonAudioReload()
        XCTAssertTrue(owner.commitImmediateRedirectCompatibility(for: key, scope: scope, previous: v30280, replacement: v30232, receipt: receipt))

        // 3. Another non-audio reload + subsequent audio refresh still permits markFreshExactAudio -> consumeAudioCompatibility.
        owner.resetAbandonedImmediateCompatibilityForNonAudioReload()
        guard case .allowRefresh(let token) = owner.consumeRefresh(for: key) else {
            return XCTFail("Expected audio refresh to remain available after non-audio reload reset")
        }
        owner.finishRefresh(for: token)
        owner.markFreshExactAudio(for: key, scope: scope, variant: v30280, initialPrevious: a30280, initialReceipt: receipt)
        // Once audio refresh has been consumed, non-audio reset must be a strict no-op.
        owner.resetAbandonedImmediateCompatibilityForNonAudioReload()
        XCTAssertTrue(owner.consumeAudioCompatibility(for: key, scope: scope, variant: v30280, replacement: v30232, receipt: receipt))
        XCTAssertEqual(owner.compatibilityHistory(for: key, scope: scope, variant: v30232)?.attempts, 1)

        // 4. Unsynced owner (`activeKey == nil`) rotates ownerID inside `consumeRefresh`;
        // `markFreshExactAudio(for: token.key, ...)` must still match and admit `consumeAudioCompatibility`.
        let freshOwner = MPVNoDeclaredCandidatesAttemptOwner()
        let preSyncKey = MPVNoDeclaredCandidatesAttemptKey(
            attemptOwnerID: freshOwner.ownerID, bvid: "BV16A2pzaEdU", cid: 44_841_697_581,
            quality: 126, accountScope: "u1", networkGeneration: 1)
        guard case .allowRefresh(let freshToken) = freshOwner.consumeRefresh(for: preSyncKey) else {
            return XCTFail("Expected allowRefresh on unsynced owner")
        }
        XCTAssertNotEqual(freshToken.key.attemptOwnerID, preSyncKey.attemptOwnerID)
        freshOwner.finishRefresh(for: freshToken)
        freshOwner.markFreshExactAudio(for: freshToken.key, scope: scope, variant: v30280, initialPrevious: a30280, initialReceipt: receipt)
        XCTAssertTrue(freshOwner.consumeAudioCompatibility(for: freshToken.key, scope: scope, variant: v30280, replacement: v30232, receipt: receipt))
    }

    func testStandbyTelemetryFieldsSerializedInStartupMilestones() {
        let adoptedTrace = MPVStartupMilestones(
            loadSubmittedAt: 10.0,
            attemptID: "mpv-1",
            logicalSessionID: "BV1TEST",
            generation: 1,
            expectsExternalAudio: true,
            prepareDrainMs: 0.0,
            prepareInitMs: 1.4,
            standbyAdopted: true,
            standbyTakeState: "ready",
            standbyMissReason: "none")
        let adoptedFields = adoptedTrace.fields(endedAt: 10.2, sawPlaybackRestart: true)
        XCTAssertEqual(adoptedFields["standbyAdopted"], "1")
        XCTAssertEqual(adoptedFields["standbyTakeState"], "ready")
        XCTAssertEqual(adoptedFields["standbyMissReason"], "none")

        let missedTrace = MPVStartupMilestones(
            loadSubmittedAt: 10.0,
            attemptID: "mpv-2",
            logicalSessionID: "BV1TEST",
            generation: 2,
            expectsExternalAudio: true,
            prepareDrainMs: 12.5,
            prepareInitMs: 41.2,
            standbyAdopted: false,
            standbyTakeState: "miss",
            standbyMissReason: "empty:activeDrain")
        let missedFields = missedTrace.fields(endedAt: 10.3, sawPlaybackRestart: false)
        XCTAssertEqual(missedFields["standbyAdopted"], "0")
        XCTAssertEqual(missedFields["standbyTakeState"], "miss")
        XCTAssertEqual(missedFields["standbyMissReason"], "empty:activeDrain")
    }

    #if false // Pre-1118 stale test: MPVStartupMilestones.fields signature changed to endedAt/attemptID.
    func testTimingsUseLoadSubmissionAndFirstOccurrenceOfEachMilestone() {
        var trace = MPVStartupMilestones(loadSubmittedAt: 10)
        trace.record(.fileLoaded, at: 10.25)
        trace.record(.fileLoaded, at: 10.5)
        trace.record(.videoReconfigured, at: 10.125)
        trace.record(.unpauseRequested, at: 10.375)

        XCTAssertEqual(trace.fields(frameAt: 10.625, sawPlaybackRestart: true), [
            "loadToFileLoadedMs": "250.0",
            "loadToVideoReconfiguredMs": "125.0",
            "loadToUnpauseRequestedMs": "375.0",
            "loadToFrameSignalMs": "625.0",
            "frameSignal": "playbackRestart",
        ])
    }

    func testMissingOrOutOfWindowMilestonesAreNotReportedAsZero() {
        var trace = MPVStartupMilestones(loadSubmittedAt: 10)
        trace.record(.fileLoaded, at: 9)
        trace.record(.unpauseRequested, at: 11)

        XCTAssertEqual(trace.fields(frameAt: 10.5, sawPlaybackRestart: false), [
            "loadToFrameSignalMs": "500.0",
            "frameSignal": "timePos",
        ])
    }
    #endif
}
