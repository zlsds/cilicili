import XCTest
@testable import CiliciliMac

final class Build1154StartupDiagnosticsLedgerTests: XCTestCase {
    @MainActor func testConfirmedReadyOwnerSurvivesAuthoritativeUnknownCIDBindingOnlyForExactClaimedAction() throws {
        let now=500.0,owner=UUID(),foreign=UUID()
        let ledger=StartupTapMeasurementLedger(clock:{now},eventSink:{_ in},notificationCenter:nil)
        let tap=try XCTUnwrap(ledger.begin(bvid:"BVReady",cid:nil,source:"macCard",at:now,ownerID:owner))
        XCTAssertFalse(ledger.ownsClaimedPhysicalAction(tap,ownerID:owner,bvid:"BVReady",requestedCID:nil))
        let claimed=try XCTUnwrap(ledger.claim(bvid:"BVReady",cid:nil,at:now,ownerID:owner))
        XCTAssertEqual(claimed,tap)
        XCTAssertTrue(ledger.ownsClaimedPhysicalAction(claimed,ownerID:owner,bvid:"BVReady",requestedCID:nil))
        XCTAssertTrue(ledger.bind(claimed,bvid:"BVReady",cid:111))
        XCTAssertTrue(ledger.ownsClaimedPhysicalAction(claimed,ownerID:owner,bvid:"BVReady",requestedCID:nil))
        XCTAssertTrue(ledger.ownsClaimedPhysicalAction(claimed,ownerID:owner,bvid:"BVReady",requestedCID:111))
        XCTAssertFalse(ledger.ownsClaimedPhysicalAction(claimed,ownerID:owner,bvid:"BVReady",requestedCID:222))
        XCTAssertFalse(ledger.ownsClaimedPhysicalAction(claimed,ownerID:foreign,bvid:"BVReady",requestedCID:nil))
        XCTAssertFalse(ledger.ownsClaimedPhysicalAction(claimed,ownerID:owner,bvid:"BVForeign",requestedCID:nil))
        ledger.invalidate(claimed,reason:"navigation")
        XCTAssertFalse(ledger.ownsClaimedPhysicalAction(claimed,ownerID:owner,bvid:"BVReady",requestedCID:nil))
        let measurement=try XCTUnwrap(ledger.beginConfirmedAdmissionOnly(bvid:"BVReady",cid:nil,at:now,ownerID:owner))
        let measurementClaim=try XCTUnwrap(ledger.claim(bvid:"BVReady",cid:nil,at:now,ownerID:owner))
        XCTAssertEqual(measurementClaim,measurement)
        XCTAssertFalse(ledger.ownsClaimedPhysicalAction(measurementClaim,ownerID:owner,bvid:"BVReady",requestedCID:nil))
    }

    #if canImport(Libmpv)
    func testExpiredReadyStartupAdmissionFallsBackToNormalPlaybackWithoutAbortingOwner() throws {
        let foreground=MacReadyAudioHandoffPolicy.PendingForegroundAdmission(requiresPresentationReady:true,retirementNotification:nil)
        XCTAssertTrue(foreground.confirmPresentation(eligible:true))
        let readyLive=SharedReferenceOwnerAuthority(id:UUID())
        let securityLive=SharedReferenceOwnerAuthority(id:UUID())
        let localAdmission=try XCTUnwrap(WindowState.makeLateLocalAdmission(foreground:foreground,readyAdmission:{readyLive.isLive}))
        let securityOwner:@Sendable ()->Bool={securityLive.isLive}
        let release=MPVAudioStartupPrecheck.readyAudioHandoffPolicy(production:true,debugOptIn:false)

        XCTAssertTrue(localAdmission())
        XCTAssertEqual(MacExperimentalAudioRecoveryPolicy.lateNativeAdmission(exactOwner:true,
            authorized:securityOwner(),localAllowed:localAdmission(),enabled:release),.carry)

        // Expiring/retiring the optional READY startup witness must decline
        // only local optimization and keep ordinary raw playback alive.
        readyLive.retire()
        XCTAssertFalse(localAdmission())
        XCTAssertTrue(securityOwner())
        XCTAssertEqual(MacExperimentalAudioRecoveryPolicy.lateNativeAdmission(exactOwner:true,
            authorized:securityOwner(),localAllowed:localAdmission(),enabled:release),.rawLocalUnavailable)

        var discards=0
        let token=URL(string:"http://127.0.0.1:1234/mpv-audio/ready-expired")!
        let resolved=MacExperimentalAudioRecoveryPolicy.resolveLateProof(authorized:securityOwner,take:{
            guard localAdmission() else{return nil}
            return token
        },discard:{discards+=1})
        XCTAssertEqual(resolved,.direct)
        XCTAssertEqual(discards,1)

        // Revoking the actual playback security owner still aborts cleanly.
        securityLive.retire()
        XCTAssertEqual(MacExperimentalAudioRecoveryPolicy.lateNativeAdmission(exactOwner:true,
            authorized:securityOwner(),localAllowed:localAdmission(),enabled:release),.retiredOwner)
        XCTAssertEqual(MacExperimentalAudioRecoveryPolicy.resolveLateProof(authorized:securityOwner,take:{token},
            discard:{discards+=1}),.retire)
        XCTAssertEqual(discards,2)
    }
    #endif


    @MainActor func testRouteReceiptsNeverClaimAnotherPartOrPhysicalAction() throws {
        var now=500.0
        let ledger=StartupTapMeasurementLedger(clock:{now})
        let root=UUID(),vmA=UUID(),vmB=UUID()
        let physical=try XCTUnwrap(ledger.begin(bvid:"BVRoute1",cid:111,source:"homeCard",at:now))
        // First direct open does not consume the unclaimed true physical token.
        now+=0.05
        let a=ledger.admitRoute(bvid:"BVRoute1",expectedCID:111,initialCID:111,at:now,ownerID:root,action:nil,measure:true)
        XCTAssertNotEqual(a.measurementID,physical.id)
        XCTAssertNil(ledger.claim(bvid:"BVRoute1",cid:111,at:now))
        now+=0.05
        let b=ledger.admitRoute(bvid:"BVRoute1",expectedCID:112,initialCID:112,at:now,ownerID:root,action:nil,measure:true)
        XCTAssertNotEqual(a.routeID,b.routeID)
        XCTAssertNil(ledger.claimRoute(a,bvid:"BVRoute1",cid:111,at:now,targetOwnerID:vmA))
        XCTAssertNil(ledger.claimRoute(b,bvid:"BVRoute1",cid:111,at:now,targetOwnerID:vmA))
        let claimed=try XCTUnwrap(ledger.claimRoute(b,bvid:"BVRoute1",cid:112,at:now,targetOwnerID:vmB))
        XCTAssertEqual(claimed.id,b.measurementID)
        XCTAssertTrue(claimed.measurementOnly)
        XCTAssertNil(ledger.claimRoute(b,bvid:"BVRoute1",cid:112,at:now,targetOwnerID:vmA))
        let exactAction=try XCTUnwrap(ledger.begin(bvid:"BVRoute1",cid:112,source:"homeCard",at:now))
        now+=0.05
        let accepted=ledger.admitRoute(bvid:"BVRoute1",expectedCID:nil,initialCID:112,at:now,ownerID:root,action:exactAction,measure:true)
        XCTAssertEqual(accepted.measurementID,exactAction.id)
        let transferred=try XCTUnwrap(ledger.claimRoute(accepted,bvid:"BVRoute1",cid:112,at:now,targetOwnerID:vmA))
        XCTAssertFalse(transferred.measurementOnly)
        XCTAssertEqual(transferred,exactAction)
        let disabled=ledger.admitRoute(bvid:"BVRoute1",expectedCID:112,initialCID:112,at:now,ownerID:root,action:nil,measure:false)
        XCTAssertNil(ledger.claimRoute(disabled,bvid:"BVRoute1",cid:112,at:now,targetOwnerID:UUID()))
    }

    @MainActor func testConfirmedAdmissionOnlyIsNotPhysicalTapAndKeepsExactBoundOwner() throws {
        var now=300.0
        var emitted:[[String:String]]=[]
        let ledger=StartupTapMeasurementLedger(clock:{now},eventSink:{emitted.append($0)})
        let pending=UUID(), owner=UUID()
        let direct=try XCTUnwrap(ledger.beginConfirmedAdmissionOnly(bvid:"BVDirect1",cid:nil,at:now,ownerID:pending))
        XCTAssertTrue(direct.measurementOnly)
        XCTAssertEqual(emitted.last?["phase"],"admission")
        XCTAssertEqual(emitted.last?["physicalTapAvailable"],"0")
        XCTAssertFalse(emitted.contains{$0["phase"]=="tap"})
        XCTAssertNil(ledger.claim(bvid:"BVWrong",cid:109,at:now,ownerID:pending,targetOwnerID:owner))
        let claimed=try XCTUnwrap(ledger.claim(bvid:"BVDirect1",cid:109,at:now+0.01,ownerID:pending,targetOwnerID:owner))
        XCTAssertEqual(claimed,direct)
        XCTAssertTrue(ledger.bind(direct,bvid:"BVDirect1",cid:109))
        XCTAssertFalse(ledger.bind(direct,bvid:"BVDirect1",cid:110))
        ledger.recordEngine(direct,engine:.mpv)
        let attempt=try XCTUnwrap(ledger.beginAttempt(direct,bvid:"BVDirect1"))
        now=300.8
        ledger.complete(direct,attempt:UUID(),presentedAt:300.7,armedAt:300.6,observedAt:now)
        ledger.complete(direct,attempt:attempt,presentedAt:0,armedAt:300.6,observedAt:now)
        XCTAssertNil(ledger.snapshot(ownerID:owner,tapID:direct.id,bvid:"BVDirect1",cid:109)?.admissionToQualifiedDrawableMs)
        ledger.complete(direct,attempt:attempt,presentedAt:300.7,armedAt:300.6,observedAt:now)
        let snapshot=try XCTUnwrap(ledger.snapshot(ownerID:owner,tapID:direct.id,bvid:"BVDirect1",cid:109))
        XCTAssertTrue(snapshot.confirmedAdmissionMeasurementOnly)
        XCTAssertEqual(try XCTUnwrap(snapshot.admissionToQualifiedDrawableMs),700,accuracy:0.001)
        XCTAssertEqual(emitted.last?["physicalTapAvailable"],"0")
        XCTAssertEqual(emitted.last?["startupMeasurementID"],direct.id.uuidString)
        XCTAssertEqual(emitted.last?["startupOwnerID"],owner.uuidString)
        XCTAssertEqual(emitted.last?["presentationEvidence"],"postAdvanceMetalDrawableUpperBound")
        XCTAssertFalse(emitted.contains{$0["phase"]=="tap"})
        XCTAssertNil(ledger.snapshot(ownerID:pending,tapID:direct.id,bvid:"BVDirect1",cid:109))
    }

    @MainActor func testAdmissionOnlyDoesNotDisplaceExistingAcceptedAction() throws {
        var now=400.0
        let ledger=StartupTapMeasurementLedger(clock:{now})
        let owner=UUID()
        let tap=try XCTUnwrap(ledger.begin(bvid:"BVExisting",cid:110,source:"fixture",at:now,ownerID:owner))
        now+=0.1
        XCTAssertNil(ledger.beginConfirmedAdmissionOnly(bvid:"BVDifferent",cid:nil,at:now,ownerID:owner))
        XCTAssertEqual(ledger.claim(bvid:"BVExisting",cid:110,at:now,ownerID:owner),tap)
        XCTAssertFalse(tap.measurementOnly)
    }

    @MainActor func testConfirmedAdmissionUsesSameClockAndExactQualifiedOwner() throws {
        var now=100.0
        var emitted:[[String:String]]=[]
        let ledger=StartupTapMeasurementLedger(clock:{now},eventSink:{emitted.append($0)})
        let pendingOwner=UUID(),owner=UUID()
        let token=try XCTUnwrap(ledger.begin(bvid:"BVAdmission1",cid:101,source:"fixture",at:now,ownerID:pendingOwner))
        XCTAssertFalse(ledger.recordConfirmedAdmission(bvid:"BVAdmission1",cid:102,at:now+0.05,ownerID:pendingOwner))
        XCTAssertFalse(ledger.recordConfirmedAdmission(bvid:"BVAdmission1",cid:101,at:now+0.05,ownerID:pendingOwner,expectedTapID:UUID()))
        XCTAssertTrue(ledger.recordConfirmedAdmission(bvid:"BVAdmission1",cid:101,at:now+0.1,ownerID:pendingOwner,expectedTapID:token.id))
        XCTAssertFalse(ledger.recordConfirmedAdmission(bvid:"BVAdmission1",cid:101,at:now+0.2,ownerID:pendingOwner))
        _ = try XCTUnwrap(ledger.claim(bvid:"BVAdmission1",cid:101,at:now+0.15,ownerID:pendingOwner,targetOwnerID:owner))
        XCTAssertTrue(ledger.bind(token,bvid:"BVAdmission1",cid:101))
        let old=try XCTUnwrap(ledger.beginAttempt(token,bvid:"BVAdmission1"))
        let current=try XCTUnwrap(ledger.beginAttempt(token,bvid:"BVAdmission1"))
        now=100.7
        ledger.complete(token,attempt:old,presentedAt:100.6,armedAt:100.5,observedAt:100.6)
        ledger.complete(token,attempt:current,presentedAt:0,armedAt:100.5,observedAt:now)
        XCTAssertTrue(ledger.active(token,attempt:current))
        ledger.complete(token,attempt:current,presentedAt:100.65,armedAt:100.5,observedAt:now)
        let snapshot=try XCTUnwrap(ledger.snapshot(ownerID:owner,tapID:token.id,bvid:"BVAdmission1",cid:101,attemptID:current))
        XCTAssertEqual(try XCTUnwrap(snapshot.confirmedAdmissionOffsetMs),100,accuracy:0.001)
        XCTAssertEqual(try XCTUnwrap(snapshot.qualifiedDrawableMs),650,accuracy:0.001)
        XCTAssertEqual(try XCTUnwrap(snapshot.admissionToQualifiedDrawableMs),550,accuracy:0.001)
        XCTAssertEqual(emitted.last?["admissionToQualifiedDrawableMs"],"550.0")
        XCTAssertEqual(emitted.last?["startupOwnerID"],owner.uuidString)
        XCTAssertEqual(emitted.last?["presentationEvidence"],"postAdvanceMetalDrawableUpperBound")
        XCTAssertNil(ledger.snapshot(ownerID:UUID(),tapID:token.id,bvid:"BVAdmission1",cid:101))
    }

    @MainActor func testAdmissionResumeEngineMarkerDoesNotBecomeQualifiedDrawable() throws {
        var now=200.0
        var emitted:[[String:String]]=[]
        let ledger=StartupTapMeasurementLedger(clock:{now},eventSink:{emitted.append($0)})
        let owner=UUID()
        let token=try XCTUnwrap(ledger.begin(bvid:"BVAdmission2",cid:102,source:"fixture",at:now,ownerID:owner))
        XCTAssertTrue(ledger.recordConfirmedAdmission(bvid:"BVAdmission2",cid:102,at:now+0.05,ownerID:owner))
        _ = try XCTUnwrap(ledger.claim(bvid:"BVAdmission2",cid:102,at:now+0.06,ownerID:owner))
        XCTAssertTrue(ledger.bind(token,bvid:"BVAdmission2",cid:102))
        let resume=try XCTUnwrap(ledger.beginResumeMeasurement(token,owner:owner,cid:102,target:42))
        now=200.5
        ledger.recordResumeFrame(resume,source:.mpvEngine,at:now)
        let snapshot=try XCTUnwrap(ledger.snapshot(ownerID:owner,tapID:token.id,bvid:"BVAdmission2",cid:102))
        XCTAssertNil(snapshot.admissionToQualifiedDrawableMs)
        XCTAssertEqual(try XCTUnwrap(snapshot.admissionToResumeUnqualifiedFrameMs),450,accuracy:0.001)
        XCTAssertEqual(emitted.last?["targetLandingVerified"],"false")
        XCTAssertNil(emitted.last?["admissionToQualifiedDrawableMs"])
    }


    @MainActor
    func testCompleteSixStageLaunchComputesExactDeltasAndPreservesQualifiedSnapshotAfterCompletion() throws {
        var now = 1000.0
        var emittedEvents: [[String: String]] = []
        let ledger = StartupTapMeasurementLedger(clock: { now }, eventSink: { emittedEvents.append($0) })
        let ownerID = UUID()

        let tap = try XCTUnwrap(ledger.begin(bvid: "BV1complete6", cid: 1001, source: "macCard", at: now, ownerID: ownerID))
        let claimed = try XCTUnwrap(ledger.claim(bvid: "BV1complete6", cid: 1001, at: now + 0.005, ownerID: ownerID))
        XCTAssertEqual(claimed.id, tap.id)
        XCTAssertTrue(ledger.bind(tap, bvid: "BV1complete6", cid: 1001))

        ledger.recordDetailReady(tap, at: now + 0.018)
        ledger.recordAPIAdmitted(tap, at: now + 0.025)
        ledger.recordAPIReady(tap, cacheDisposition: "ready", playURLSource: "pendingCache", at: now + 0.145)
        ledger.recordViewModelInit(tap, engine: .mpv, at: now + 0.160)

        let attempt = try XCTUnwrap(ledger.beginAttempt(tap, bvid: "BV1complete6"))
        ledger.stage(tap, attempt: attempt, name: "loadSubmittedMs", at: now + 0.195)
        ledger.stage(tap, attempt: attempt, name: "fileLoadedMs", at: now + 0.315)
        ledger.stage(tap, attempt: attempt, name: "audioReadyMs", at: now + 0.435)
        ledger.stage(tap, attempt: attempt, name: "videoAdvanceMs", at: now + 0.565)

        let armedAt = now + 0.565
        let presentedAt = now + 0.612
        let observedAt = now + 0.613
        now = observedAt
        ledger.complete(tap, attempt: attempt, presentedAt: presentedAt, armedAt: armedAt, observedAt: observedAt)

        XCTAssertFalse(ledger.active(tap, attempt: attempt), "completed launch must deactivate active record")
        XCTAssertTrue(emittedEvents.contains { $0["phase"] == "qualifiedDrawable" && $0["qualifiedDrawableMs"] == "612.0" })

        let presentation = ledger.presentation(
            ownerID: ownerID,
            tapID: tap.id,
            bvid: "BV1complete6",
            cid: 1001,
            attemptID: attempt)

        XCTAssertEqual(presentation.totalEvidenceKind, .qualifiedDrawable)
        XCTAssertEqual(presentation.totalText, "612 ms（首帧上屏证据）")
        XCTAssertEqual(presentation.stageRows.count, 6)
        XCTAssertEqual(presentation.stageRows.map(\.title), StartupDiagnosticsPresentation.stageTitles)
        XCTAssertEqual(
            presentation.stageRows.map(\.value),
            ["145 ms", "50 ms", "120 ms", "120 ms", "130 ms", "47 ms"])

        let contextByTitle = Dictionary(uniqueKeysWithValues: presentation.contextRows.map { ($0.title, $0.value) })
        XCTAssertEqual(contextByTitle["详情就绪"], "距点击 +18 ms")
        XCTAssertEqual(contextByTitle["取流准入"], "距点击 +25 ms")
        XCTAssertEqual(contextByTitle["取流就绪"], "距点击 +145 ms")
        XCTAssertEqual(contextByTitle["VM 初始化"], "距点击 +160 ms")
        XCTAssertEqual(contextByTitle["取流缓存"], "命中（预热已就绪）")
        XCTAssertEqual(contextByTitle["取流来源"], "预加载结果")
        XCTAssertEqual(contextByTitle["引擎与口径"], "MPV · 首帧上屏证据")
        XCTAssertEqual(contextByTitle[StartupDiagnosticsPresentation.submitCaliberTitle], "入队（非底层 loadfile）")

        // 1-to-1 consistency between UI rows and exported plain-text lines.
        let expectedLines = [
            "总首帧：\(presentation.totalText)",
            StartupDiagnosticsPresentation.phaseNote,
        ] + presentation.stageRows.map { "\($0.title)：\($0.value)" }
          + presentation.contextRows.map { "\($0.title)：\($0.value)" }
        XCTAssertEqual(presentation.exportLines, expectedLines)
    }

    @MainActor
    func testMacEvidenceSubphaseKeysPopulateSameLaunchSixStageMarkers() throws {
        let now = 2000.0
        let ledger = StartupTapMeasurementLedger(clock: { now }, eventSink: { _ in })
        let ownerID = UUID()

        let tap = try XCTUnwrap(ledger.begin(bvid: "BV1macsub", cid: 2002, source: "macCard", at: now, ownerID: ownerID))
        _ = try XCTUnwrap(ledger.claim(bvid: "BV1macsub", cid: 2002, at: now + 0.002, ownerID: ownerID))
        XCTAssertTrue(ledger.bind(tap, bvid: "BV1macsub", cid: 2002))

        ledger.evidence(tap, values: ["macAPIAdmittedMs": "12.0"])
        ledger.evidence(tap, values: ["macAPIResultReceivedMs": "182.0", "cache": "miss"])
        ledger.evidence(tap, values: ["macDetailPublishedMs": "190.0"])
        let attempt = try XCTUnwrap(ledger.beginAttempt(tap, bvid: "BV1macsub"))
        ledger.stage(tap, attempt: attempt, name: "loadSubmittedMs", at: now + 0.210)
        ledger.stage(tap, attempt: attempt, name: "fileLoadedMs", at: now + 0.300)

        let presentation = ledger.presentation(
            ownerID: ownerID,
            tapID: tap.id,
            bvid: "BV1macsub",
            cid: 2002,
            attemptID: attempt,
            fallbackEngine: .mpv,
            isPending: true)

        XCTAssertEqual(presentation.totalEvidenceKind, .pending)
        XCTAssertEqual(presentation.totalText, "等待首帧")
        XCTAssertEqual(
            presentation.stageRows.map(\.value),
            ["182 ms", "28 ms", "90 ms", "未记录", "未记录", "未记录"])
        XCTAssertFalse(presentation.stageRows.suffix(3).contains { $0.value == "0 ms" })

        let contextByTitle = Dictionary(uniqueKeysWithValues: presentation.contextRows.map { ($0.title, $0.value) })
        XCTAssertEqual(contextByTitle["详情就绪"], "未记录", "macDetailPublishedMs must NOT map to detailReadyMs")
        XCTAssertEqual(contextByTitle["取流就绪"], "距点击 +182 ms（接收时刻）", "receive-only fallback must be labeled honestly")
        XCTAssertEqual(contextByTitle["VM 初始化"], "未记录", "persistent/reused Mac VM must not emit fake VM init")
        XCTAssertEqual(contextByTitle["取流缓存"], "未命中")
        XCTAssertEqual(contextByTitle["引擎与口径"], "MPV · 等待首帧")
        XCTAssertEqual(contextByTitle[StartupDiagnosticsPresentation.submitCaliberTitle], "入队（非底层 loadfile）")
    }

    @MainActor
    func testMacAuthoritativeAPIReadyResolutionAndNativeLoadfileCaliber() throws {
        var now = 2500.0
        let ledger = StartupTapMeasurementLedger(clock: { now }, eventSink: { _ in })
        let ownerID = UUID()

        // 1. Unresolved tap -> resolve sets tapToResolutionReadyMs -> populates detailReadyMs.
        let unresolved = try XCTUnwrap(ledger.beginUnresolved(source: "macLink", at: now, ownerID: ownerID))
        let resolved = try XCTUnwrap(ledger.resolve(unresolved, bvid: "BV1macauth", cid: 2501, at: now + 0.032))
        _ = try XCTUnwrap(ledger.claim(bvid: "BV1macauth", cid: 2501, at: now + 0.035, ownerID: ownerID))
        XCTAssertTrue(ledger.bind(resolved, bvid: "BV1macauth", cid: 2501))

        // macAPIResultReceivedMs arrives first as fallback, then authoritative tapToAPIReadyMs upgrades it.
        ledger.evidence(resolved, values: ["macAPIResultReceivedMs": "188.0", "macDetailPublishedMs": "205.0"])
        ledger.evidence(resolved, values: ["tapToAPIReadyMs": "165.0", "cache": "ready"])

        let attempt = try XCTUnwrap(ledger.beginAttempt(resolved, bvid: "BV1macauth"))
        ledger.stage(resolved, attempt: attempt, name: "loadSubmittedMs", at: now + 0.195)
        // Actual native mpv_command loadfile arrives via attempt evidence and supersedes pre-queue loadSubmittedMs.
        ledger.evidence(resolved, attempt: attempt, values: ["nativeLoadfileCallMs": "215.0"])
        ledger.stage(resolved, attempt: attempt, name: "fileLoadedMs", at: now + 0.315)
        ledger.stage(resolved, attempt: attempt, name: "audioReadyMs", at: now + 0.415)
        ledger.stage(resolved, attempt: attempt, name: "videoAdvanceMs", at: now + 0.485)
        now = now + 0.525
        ledger.complete(resolved, attempt: attempt, presentedAt: now, armedAt: now - 0.040, observedAt: now)

        let presentation = ledger.presentation(
            ownerID: ownerID,
            tapID: resolved.id,
            bvid: "BV1macauth",
            cid: 2501,
            attemptID: attempt,
            fallbackEngine: .mpv)

        XCTAssertEqual(presentation.totalText, "525 ms（首帧上屏证据）")
        // Stage 1: 0 -> 165 (tapToAPIReadyMs), Stage 2: 165 -> 215 (nativeLoadfileCallMs = 50), Stage 3: 215 -> 315 (100)
        XCTAssertEqual(
            presentation.stageRows.map(\.value),
            ["165 ms", "50 ms", "100 ms", "100 ms", "70 ms", "40 ms"])
        let ctx = Dictionary(uniqueKeysWithValues: presentation.contextRows.map { ($0.title, $0.value) })
        XCTAssertEqual(ctx["详情就绪"], "距点击 +32 ms")
        XCTAssertEqual(ctx["取流就绪"], "距点击 +165 ms")
        XCTAssertEqual(ctx["VM 初始化"], "未记录")
        XCTAssertEqual(ctx[StartupDiagnosticsPresentation.submitCaliberTitle], "底层 loadfile")
    }

    private final class CoalescedNotificationCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var singleOwners: [UUID?] = []
        private var batchOwners: [Set<UUID>?] = []

        func record(_ notification: Notification) {
            let single = notification.userInfo?[StartupTapMeasurementLedger.snapshotOwnerIDUserInfoKey] as? UUID
            let batch = notification.userInfo?[StartupTapMeasurementLedger.snapshotOwnerIDsUserInfoKey] as? Set<UUID>
            lock.withLock {
                singleOwners.append(single)
                batchOwners.append(batch)
            }
        }

        var count: Int { lock.withLock { singleOwners.count } }
        func singleOwner(at index: Int) -> UUID? { lock.withLock { singleOwners[index] } }
        func batchOwnerSet(at index: Int) -> Set<UUID>? { lock.withLock { batchOwners[index] } }
    }

    @MainActor
    func testDeferredProvisionalCIDBindingAndCoalescedNotifications() throws {
        var now = 2800.0
        let center = NotificationCenter()
        let collector = CoalescedNotificationCollector()
        let token = center.addObserver(
            forName: StartupTapMeasurementLedger.snapshotDidChangeNotification,
            object: nil,
            queue: nil
        ) { notification in
            collector.record(notification)
        }
        defer { center.removeObserver(token) }

        let ledger = StartupTapMeasurementLedger(clock: { now }, eventSink: { _ in }, notificationCenter: center)
        let ownerID = UUID()

        // Tap starts with cid == nil; provisional detailReady & apiAdmitted MUST NOT bind provisional CID 111.
        let tap = try XCTUnwrap(ledger.begin(bvid: "BV1defer", cid: nil, source: "homeCard", at: now))
        _ = try XCTUnwrap(ledger.claim(bvid: "BV1defer", cid: nil, at: now + 0.004, targetOwnerID: ownerID))
        XCTAssertTrue(ledger.matches(tap, bvid: "BV1defer", cid: 111))
        ledger.recordDetailReady(tap, bvid: "BV1defer", cid: nil, at: now + 0.015)
        ledger.recordAPIAdmitted(tap, bvid: "BV1defer", cid: nil, at: now + 0.022)

        // Authoritative CID 222 confirmed later -> bind succeeds because provisional CID 111 was never bound!
        XCTAssertTrue(ledger.bind(tap, bvid: "BV1defer", cid: 222))
        // Commit pre-history captured PlayURL resolution timestamp (now + 0.140) even if commit happens at now + 0.250.
        now = now + 0.250
        ledger.recordAPIReady(tap, bvid: "BV1defer", cid: 222, cacheDisposition: "ready", playURLSource: "pendingCache", at: 2800.140)
        let attempt = try XCTUnwrap(ledger.beginAttempt(tap, bvid: "BV1defer"))
        ledger.stage(tap, attempt: attempt, name: "loadSubmittedMs", at: 2800.260)
        ledger.stage(tap, attempt: attempt, name: "nativeLoadfileCallMs", at: 2800.285)
        ledger.stage(tap, attempt: attempt, name: "fileLoadedMs", at: 2800.385)

        // ZERO synchronous NotificationCenter posts during the hot-path stage writes!
        XCTAssertEqual(collector.count, 0)
        XCTAssertTrue(ledger.hasPendingCoalescedSnapshotNotification)

        // Direct snapshot/presentation reads remain immediately consistent synchronously.
        let snap = try XCTUnwrap(ledger.snapshot(ownerID: ownerID, tapID: tap.id, bvid: "BV1defer", cid: 222))
        XCTAssertEqual(snap.apiReadyMs ?? -1, 140, accuracy: 0.5)
        XCTAssertEqual(snap.submitCaliber, .nativeLoadfile)
        XCTAssertNil(snap.viewModelInitMs)

        // Drain async coalesced notification: exactly ONE notification delivered for all writes in this turn.
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(collector.count, 1)
        XCTAssertFalse(ledger.hasPendingCoalescedSnapshotNotification)
        XCTAssertEqual(collector.singleOwner(at: 0), ownerID)
        XCTAssertEqual(collector.batchOwnerSet(at: 0), Set([ownerID]))
    }

    @MainActor
    func testOutOfOrderParallelStagesAreExplicitlyLabeledInsteadOfClampedToZero() throws {
        var now = 3000.0
        let ledger = StartupTapMeasurementLedger(clock: { now }, eventSink: { _ in })
        let ownerID = UUID()

        let tap = try XCTUnwrap(ledger.begin(bvid: "BV1parallel", cid: 3003, source: "macCard", at: now, ownerID: ownerID))
        _ = try XCTUnwrap(ledger.claim(bvid: "BV1parallel", cid: 3003, at: now, ownerID: ownerID))
        XCTAssertTrue(ledger.bind(tap, bvid: "BV1parallel", cid: 3003))

        // Submission overlaps before API completion by 12 ms, and video advances 18 ms before audio is ready.
        ledger.recordAPIReady(tap, cacheDisposition: "joined", at: now + 0.210)
        let attempt = try XCTUnwrap(ledger.beginAttempt(tap, bvid: "BV1parallel"))
        ledger.stage(tap, attempt: attempt, name: "loadSubmittedMs", at: now + 0.198)
        ledger.stage(tap, attempt: attempt, name: "fileLoadedMs", at: now + 0.310)
        ledger.stage(tap, attempt: attempt, name: "audioReadyMs", at: now + 0.420)
        ledger.stage(tap, attempt: attempt, name: "videoAdvanceMs", at: now + 0.402)
        now = now + 0.460
        ledger.complete(tap, attempt: attempt, presentedAt: now - 0.001, armedAt: now - 0.058, observedAt: now)

        let presentation = ledger.presentation(ownerID: ownerID, tapID: tap.id, bvid: "BV1parallel", cid: 3003, attemptID: attempt)
        XCTAssertEqual(presentation.stageRows[1].value, "并行（早于前项 12 ms · 距点击 +198 ms）")
        if case .parallel(let delta, let offset) = presentation.stageRows[1].state {
            XCTAssertEqual(delta, -12, accuracy: 0.5)
            XCTAssertEqual(offset, 198, accuracy: 0.5)
        } else {
            XCTFail("expected parallel stage 2")
        }

        XCTAssertEqual(presentation.stageRows[4].value, "并行（早于前项 18 ms · 距点击 +402 ms）")
        if case .parallel(let delta, let offset) = presentation.stageRows[4].state {
            XCTAssertEqual(delta, -18, accuracy: 0.5)
            XCTAssertEqual(offset, 402, accuracy: 0.5)
        } else {
            XCTFail("expected parallel stage 5")
        }
    }

    @MainActor
    func testOwnerIsolationCIDIsolationAndBoundedOwnerStore() throws {
        var now = 4000.0
        let ledger = StartupTapMeasurementLedger(clock: { now }, eventSink: { _ in })
        let ownerA = UUID()
        let ownerB = UUID()

        // Default legacyOwner begin transferred to ownerA on claim.
        let tapA = try XCTUnwrap(ledger.begin(bvid: "BV1iso", cid: nil, source: "homeCard", at: now))
        let claimedA = try XCTUnwrap(ledger.claim(bvid: "BV1iso", cid: nil, at: now + 0.005, targetOwnerID: ownerA))
        XCTAssertEqual(claimedA.id, tapA.id)
        XCTAssertTrue(ledger.bind(tapA, bvid: "BV1iso", cid: 100))
        ledger.recordAPIReady(tapA, cacheDisposition: "miss", at: now + 0.100)
        let attemptA = try XCTUnwrap(ledger.beginAttempt(tapA, bvid: "BV1iso"))
        ledger.stage(tapA, attempt: attemptA, name: "loadSubmittedMs", at: now + 0.120)
        ledger.stage(tapA, attempt: attemptA, name: "fileLoadedMs", at: now + 0.200)
        ledger.stage(tapA, attempt: attemptA, name: "audioReadyMs", at: now + 0.250)
        ledger.stage(tapA, attempt: attemptA, name: "videoAdvanceMs", at: now + 0.280)
        now = now + 0.300
        ledger.complete(tapA, attempt: attemptA, presentedAt: now, armedAt: now - 0.020, observedAt: now)

        // Exact match on ownerA + cid 100 succeeds.
        XCTAssertNotNil(ledger.snapshot(ownerID: ownerA, tapID: tapA.id, bvid: "BV1iso", cid: 100))

        // Different owner NEVER sees ownerA's snapshot.
        XCTAssertNil(ledger.snapshot(ownerID: ownerB, tapID: nil, bvid: "BV1iso", cid: 100))
        XCTAssertNil(ledger.snapshot(ownerID: ownerB, tapID: tapA.id, bvid: "BV1iso", cid: 100))

        // Same BVID + same owner but different CID NEVER returns Part 1's snapshot.
        XCTAssertNil(ledger.snapshot(ownerID: ownerA, tapID: nil, bvid: "BV1iso", cid: 200))
        XCTAssertNil(ledger.snapshot(ownerID: ownerA, tapID: tapA.id, bvid: "BV1iso", cid: 200))
        let switchedCIDPresentation = ledger.presentation(ownerID: ownerA, tapID: nil, bvid: "BV1iso", cid: 200)
        XCTAssertEqual(switchedCIDPresentation.totalText, "未记录")
        XCTAssertTrue(switchedCIDPresentation.stageRows.allSatisfy { $0.value == "未记录" })

        // Bounded LRU store retains at most 16 owners and evicts oldest.
        for idx in 0..<20 {
            now += 0.01
            let owner = UUID()
            let t = try XCTUnwrap(ledger.begin(bvid: "BV1cap\(idx)", cid: idx + 1, source: "macCard", at: now, ownerID: owner))
            _ = ledger.claim(bvid: "BV1cap\(idx)", cid: idx + 1, at: now, ownerID: owner)
            XCTAssertTrue(ledger.bind(t, bvid: "BV1cap\(idx)", cid: idx + 1))
        }
        XCTAssertLessThanOrEqual(ledger.retainedSnapshotOwnerCount, 16)
        XCTAssertNil(ledger.snapshot(ownerID: ownerA, tapID: tapA.id, bvid: "BV1iso", cid: 100))
    }

    @MainActor
    func testRetryAttemptResetsAttemptStagesKeepsTapClockAndBlocksStaleAttemptWrites() throws {
        var now = 5000.0
        let ledger = StartupTapMeasurementLedger(clock: { now }, eventSink: { _ in })
        let ownerID = UUID()

        let tap = try XCTUnwrap(ledger.begin(bvid: "BV1retry", cid: 5005, source: "macCard", at: now, ownerID: ownerID))
        _ = try XCTUnwrap(ledger.claim(bvid: "BV1retry", cid: 5005, at: now, ownerID: ownerID))
        XCTAssertTrue(ledger.bind(tap, bvid: "BV1retry", cid: 5005))
        ledger.recordAPIReady(tap, cacheDisposition: "miss", at: now + 0.120)

        let attempt1 = try XCTUnwrap(ledger.beginAttempt(tap, bvid: "BV1retry"))
        ledger.stage(tap, attempt: attempt1, name: "loadSubmittedMs", at: now + 0.150)
        ledger.stage(tap, attempt: attempt1, name: "fileLoadedMs", at: now + 0.260)

        // Retry creates attempt 2: preserves apiReadyMs, clears attempt 1 stages.
        now = now + 0.300
        let attempt2 = try XCTUnwrap(ledger.beginAttempt(tap, bvid: "BV1retry"))
        XCTAssertNotEqual(attempt1, attempt2)

        // Stale attempt 1 cannot write stages or complete.
        ledger.stage(tap, attempt: attempt1, name: "audioReadyMs", at: now + 0.010)
        ledger.complete(tap, attempt: attempt1, presentedAt: now + 0.020, armedAt: now, observedAt: now + 0.020)

        XCTAssertNil(ledger.snapshot(ownerID: ownerID, tapID: tap.id, bvid: "BV1retry", cid: 5005, attemptID: attempt1))
        let midRetry = try XCTUnwrap(ledger.snapshot(ownerID: ownerID, tapID: tap.id, bvid: "BV1retry", cid: 5005, attemptID: attempt2))
        XCTAssertEqual(midRetry.attemptIndex, 2)
        XCTAssertEqual(midRetry.apiReadyMs ?? -1, 120, accuracy: 0.5)
        XCTAssertNil(midRetry.loadSubmittedMs)
        XCTAssertNil(midRetry.fileLoadedMs)
        XCTAssertNil(midRetry.audioReadyMs)
        XCTAssertNil(midRetry.qualifiedDrawableMs)

        // Attempt 2 completes cleanly against original tap clock.
        ledger.stage(tap, attempt: attempt2, name: "loadSubmittedMs", at: 5000.350)
        ledger.stage(tap, attempt: attempt2, name: "fileLoadedMs", at: 5000.430)
        ledger.stage(tap, attempt: attempt2, name: "audioReadyMs", at: 5000.510)
        ledger.stage(tap, attempt: attempt2, name: "videoAdvanceMs", at: 5000.560)
        now = 5000.600
        ledger.complete(tap, attempt: attempt2, presentedAt: 5000.600, armedAt: 5000.560, observedAt: 5000.600)

        let presentation = ledger.presentation(ownerID: ownerID, tapID: tap.id, bvid: "BV1retry", cid: 5005, attemptID: attempt2)
        XCTAssertEqual(presentation.totalText, "600 ms（首帧上屏证据）")
        XCTAssertEqual(presentation.stageRows[0].value, "120 ms")
        XCTAssertEqual(presentation.stageRows[1].value, "230 ms")
    }

    @MainActor
    func testResumeExclusionSeekInvalidationDifferentEngineAndFailureAreNeverFakeZero() throws {
        var now = 6000.0
        let ledger = StartupTapMeasurementLedger(clock: { now }, eventSink: { _ in })

        // 1. Resume exclusion
        let resumeOwner = UUID()
        let resumeTap = try XCTUnwrap(ledger.begin(bvid: "BV1resume", cid: 6001, source: "homeCard", at: now, ownerID: resumeOwner))
        _ = try XCTUnwrap(ledger.claim(bvid: "BV1resume", cid: 6001, at: now, ownerID: resumeOwner))
        XCTAssertTrue(ledger.bind(resumeTap, bvid: "BV1resume", cid: 6001))
        ledger.recordAPIReady(resumeTap, cacheDisposition: "ready", at: now + 0.080)
        ledger.evidence(resumeTap, values: ["cohort": "resume"])
        ledger.invalidate(resumeTap, reason: "startupResumeExcluded")

        let resumePresentation = ledger.presentation(ownerID: resumeOwner, tapID: resumeTap.id, bvid: "BV1resume", cid: 6001)
        XCTAssertEqual(resumePresentation.totalEvidenceKind, .excludedResume)
        // A legacy exclusion has no resume timing snapshot. The new explicit
        // resume series reports raw evidence independently of cold qualification.
        XCTAssertEqual(resumePresentation.totalText, "旧版未记录续播耗时")
        XCTAssertTrue(resumePresentation.stageRows.allSatisfy { $0.value == "未记录" })
        XCTAssertFalse(resumePresentation.stageRows.contains { $0.value == "0 ms" })

        // 2. AVPlayer engine marker without MPV stages
        let avOwner = UUID()
        let avTap = try XCTUnwrap(ledger.begin(bvid: "BV1av", cid: 6002, source: "homeCard", at: now, ownerID: avOwner))
        _ = try XCTUnwrap(ledger.claim(bvid: "BV1av", cid: 6002, at: now, ownerID: avOwner))
        XCTAssertTrue(ledger.bind(avTap, bvid: "BV1av", cid: 6002))
        ledger.recordAPIReady(avTap, cacheDisposition: "miss", at: now + 0.498)
        ledger.recordViewModelInit(avTap, engine: .avplayer, at: now + 0.540)
        ledger.recordEngineFirstFrameMarker(avTap, engine: .avplayer, at: now + 1.190)

        let avPresentation = ledger.presentation(ownerID: avOwner, tapID: avTap.id, bvid: "BV1av", cid: 6002)
        XCTAssertEqual(avPresentation.totalEvidenceKind, .engineFirstFrameMarker)
        XCTAssertEqual(avPresentation.totalText, "1190 ms（引擎首帧标记）")
        XCTAssertEqual(avPresentation.stageRows[0].value, "498 ms")
        for idx in 1..<6 {
            XCTAssertEqual(avPresentation.stageRows[idx].value, "未记录")
        }
        let avContext = Dictionary(uniqueKeysWithValues: avPresentation.contextRows.map { ($0.title, $0.value) })
        XCTAssertEqual(avContext["引擎与口径"], "AVPlayer · 引擎首帧标记")

        // 3. Failure before first frame
        let failOwner = UUID()
        let failTap = try XCTUnwrap(ledger.begin(bvid: "BV1fail", cid: 6003, source: "homeCard", at: now, ownerID: failOwner))
        _ = try XCTUnwrap(ledger.claim(bvid: "BV1fail", cid: 6003, at: now, ownerID: failOwner))
        XCTAssertTrue(ledger.bind(failTap, bvid: "BV1fail", cid: 6003))
        ledger.recordLaunchFailure(failTap, reason: "networkTimeout")

        let failPresentation = ledger.presentation(ownerID: failOwner, tapID: failTap.id, bvid: "BV1fail", cid: 6003)
        XCTAssertEqual(failPresentation.totalEvidenceKind, .failed)
        XCTAssertEqual(failPresentation.totalText, "未成功起播")
        XCTAssertTrue(failPresentation.stageRows.allSatisfy { $0.value == "未记录" })
        let failContext = Dictionary(uniqueKeysWithValues: failPresentation.contextRows.map { ($0.title, $0.value) })
        XCTAssertEqual(failContext["启动状态备注"], "networkTimeout")

        // 4. Seek invalidation before first frame clears active snapshot vs post-completion seek preservation
        let seekOwner = UUID()
        let seekTap = try XCTUnwrap(ledger.begin(bvid: "BV1seek", cid: 6004, source: "homeCard", at: now, ownerID: seekOwner))
        _ = try XCTUnwrap(ledger.claim(bvid: "BV1seek", cid: 6004, at: now, ownerID: seekOwner))
        XCTAssertTrue(ledger.bind(seekTap, bvid: "BV1seek", cid: 6004))
        ledger.invalidate(seekTap, reason: "explicitSeek")
        XCTAssertNil(ledger.snapshot(ownerID: seekOwner, tapID: seekTap.id, bvid: "BV1seek", cid: 6004))
        let seekPresentation = ledger.presentation(ownerID: seekOwner, tapID: seekTap.id, bvid: "BV1seek", cid: 6004)
        XCTAssertEqual(seekPresentation.totalEvidenceKind, .unrecorded)
        XCTAssertEqual(seekPresentation.totalText, "未记录")

        let completedOwner = UUID()
        let completedTap = try XCTUnwrap(ledger.begin(bvid: "BV1done", cid: 6005, source: "homeCard", at: now, ownerID: completedOwner))
        _ = try XCTUnwrap(ledger.claim(bvid: "BV1done", cid: 6005, at: now, ownerID: completedOwner))
        XCTAssertTrue(ledger.bind(completedTap, bvid: "BV1done", cid: 6005))
        ledger.recordAPIReady(completedTap, cacheDisposition: "hit", at: now + 0.100)
        let doneAttempt = try XCTUnwrap(ledger.beginAttempt(completedTap, bvid: "BV1done"))
        ledger.stage(completedTap, attempt: doneAttempt, name: "loadSubmittedMs", at: now + 0.150)
        ledger.stage(completedTap, attempt: doneAttempt, name: "fileLoadedMs", at: now + 0.250)
        ledger.stage(completedTap, attempt: doneAttempt, name: "audioReadyMs", at: now + 0.350)
        ledger.stage(completedTap, attempt: doneAttempt, name: "videoAdvanceMs", at: now + 0.450)
        now = now + 0.500
        ledger.complete(completedTap, attempt: doneAttempt, presentedAt: now, armedAt: now - 0.050, observedAt: now)
        // Post-completion seek or mid-video recovery resume flag must NOT wipe out completed cold-start evidence.
        ledger.invalidate(completedTap, reason: "explicitSeek")
        let preserved = ledger.presentation(
            ownerID: completedOwner,
            tapID: completedTap.id,
            bvid: "BV1done",
            cid: 6005,
            isResume: true)
        XCTAssertEqual(preserved.totalEvidenceKind, .qualifiedDrawable)
        XCTAssertEqual(preserved.totalText, "500 ms（首帧上屏证据）")
    }

    @MainActor
    func testABACIDSwitchAndNilTapIDNeverResurrectStaleSnapshot() throws {
        var now = 7000.0
        let ledger = StartupTapMeasurementLedger(clock: { now }, eventSink: { _ in })
        let ownerID = UUID()

        // Launch A (cid 100) completes.
        let tapA = try XCTUnwrap(ledger.begin(bvid: "BV1aba", cid: 100, source: "macCard", at: now, ownerID: ownerID))
        _ = try XCTUnwrap(ledger.claim(bvid: "BV1aba", cid: 100, at: now, ownerID: ownerID))
        XCTAssertTrue(ledger.bind(tapA, bvid: "BV1aba", cid: 100))
        ledger.recordAPIReady(tapA, bvid: "BV1aba", cid: 100, cacheDisposition: "miss", playURLSource: "network", at: now + 0.110)
        let attA = try XCTUnwrap(ledger.beginAttempt(tapA, bvid: "BV1aba"))
        ledger.stage(tapA, attempt: attA, name: "loadSubmittedMs", at: now + 0.140)
        ledger.stage(tapA, attempt: attA, name: "fileLoadedMs", at: now + 0.220)
        ledger.stage(tapA, attempt: attA, name: "audioReadyMs", at: now + 0.300)
        ledger.stage(tapA, attempt: attA, name: "videoAdvanceMs", at: now + 0.360)
        now = now + 0.400
        ledger.complete(tapA, attempt: attA, presentedAt: now, armedAt: now - 0.040, observedAt: now)

        // Exact non-nil tapID matches A.
        XCTAssertNotNil(ledger.snapshot(ownerID: ownerID, tapID: tapA.id, bvid: "BV1aba", cid: 100))

        // Nil tapID is NEVER a wildcard even for the same (ownerID, bvid, cid).
        XCTAssertNil(ledger.snapshot(ownerID: ownerID, tapID: nil, bvid: "BV1aba", cid: 100))
        let nilTapPres = ledger.presentation(ownerID: ownerID, tapID: nil, bvid: "BV1aba", cid: 100)
        XCTAssertEqual(nilTapPres.totalEvidenceKind, .unrecorded)
        XCTAssertEqual(nilTapPres.totalText, "未记录")
        XCTAssertNil(nilTapPres.totalMs)
        XCTAssertTrue(nilTapPres.stageRows.allSatisfy { $0.value == "未记录" })

        // Switch A -> B clears snapshot and tapID; returning B -> A without a new tap NEVER resurrects old A.
        ledger.clearSnapshot(ownerID: ownerID)
        XCTAssertNil(ledger.snapshot(ownerID: ownerID, tapID: tapA.id, bvid: "BV1aba", cid: 100))
        XCTAssertNil(ledger.snapshot(ownerID: ownerID, tapID: nil, bvid: "BV1aba", cid: 200))
        let returnedA = ledger.presentation(ownerID: ownerID, tapID: nil, bvid: "BV1aba", cid: 100)
        XCTAssertEqual(returnedA.totalEvidenceKind, .unrecorded)
        XCTAssertEqual(returnedA.totalText, "未记录")
        XCTAssertTrue(returnedA.stageRows.allSatisfy { $0.value == "未记录" })
    }

    @MainActor
    func testBindFailureOfflineAndRetryNeverMixOrPolluteAPIReady() throws {
        var now = 8000.0
        let ledger = StartupTapMeasurementLedger(clock: { now }, eventSink: { _ in })
        let ownerID = UUID()

        // 1. Unclaimed tap cannot bind or record apiReady.
        let unclaimed = try XCTUnwrap(ledger.begin(bvid: "BV1unclaimed", cid: 801, source: "macCard", at: now, ownerID: ownerID))
        XCTAssertFalse(ledger.bind(unclaimed, bvid: "BV1unclaimed", cid: 801))
        ledger.recordAPIReady(unclaimed, bvid: "BV1unclaimed", cid: 801, cacheDisposition: "miss", playURLSource: "network", at: now + 0.050)
        XCTAssertNil(ledger.snapshot(ownerID: ownerID, tapID: unclaimed.id, bvid: "BV1unclaimed", cid: 801)?.apiReadyMs)

        // 2. Claimed tap with wrong CID fails bind and rejects apiReady.
        let tap = try XCTUnwrap(ledger.begin(bvid: "BV1bindguard", cid: 802, source: "macCard", at: now, ownerID: ownerID))
        _ = try XCTUnwrap(ledger.claim(bvid: "BV1bindguard", cid: 802, at: now, ownerID: ownerID))
        XCTAssertFalse(ledger.bind(tap, bvid: "BV1bindguard", cid: 999))
        ledger.recordAPIReady(tap, bvid: "BV1bindguard", cid: 999, cacheDisposition: "miss", playURLSource: "network", at: now + 0.060)
        XCTAssertNil(ledger.snapshot(ownerID: ownerID, tapID: tap.id, bvid: "BV1bindguard", cid: 802)?.apiReadyMs)

        // 3. Offline playURLSource is rejected even after bind succeeds.
        XCTAssertTrue(ledger.bind(tap, bvid: "BV1bindguard", cid: 802))
        ledger.recordAPIReady(tap, bvid: "BV1bindguard", cid: 802, cacheDisposition: "unknown", playURLSource: "offline", at: now + 0.070)
        XCTAssertNil(ledger.snapshot(ownerID: ownerID, tapID: tap.id, bvid: "BV1bindguard", cid: 802)?.apiReadyMs)

        // 4. First valid API ready seals timestamp + source + cache; retry's later source MUST NOT overwrite them.
        ledger.recordAPIReady(tap, bvid: "BV1bindguard", cid: 802, cacheDisposition: "ready", playURLSource: "pendingCache", at: now + 0.095)
        ledger.recordAPIReady(tap, bvid: "BV1bindguard", cid: 802, cacheDisposition: "miss", playURLSource: "network", at: now + 0.420)
        ledger.evidence(tap, values: ["cache": "miss", "playURLSource": "network"])
        let snap = try XCTUnwrap(ledger.snapshot(ownerID: ownerID, tapID: tap.id, bvid: "BV1bindguard", cid: 802))
        XCTAssertEqual(snap.apiReadyMs ?? -1, 95, accuracy: 0.5)
        XCTAssertEqual(snap.rawCacheDisposition, "ready")
        XCTAssertEqual(snap.playURLSource, "pendingCache")

        // 5. Expired/superseded/invalidated records clear snapshots and reject late callbacks.
        now = now + 35.0
        XCTAssertNil(ledger.snapshot(ownerID: ownerID, tapID: tap.id, bvid: "BV1bindguard", cid: 802))
        ledger.recordEngineFirstFrameMarker(tap, bvid: "BV1bindguard", cid: 802, engine: .avplayer, at: now)
        ledger.recordLaunchFailure(tap, bvid: "BV1bindguard", cid: 802, reason: "lateError")
        XCTAssertNil(ledger.snapshot(ownerID: ownerID, tapID: tap.id, bvid: "BV1bindguard", cid: 802))
    }

    @MainActor
    func testRawMPVRestartMarkerNeverPromotesToTotalAndRetryResetsTypedAndRawKeys() throws {
        var now = 9000.0
        var emittedEvents: [[String: String]] = []
        let ledger = StartupTapMeasurementLedger(clock: { now }, eventSink: { emittedEvents.append($0) })
        let ownerID = UUID()

        let tap = try XCTUnwrap(ledger.begin(bvid: "BV1mpvrestart", cid: 901, source: "macCard", at: now, ownerID: ownerID))
        _ = try XCTUnwrap(ledger.claim(bvid: "BV1mpvrestart", cid: 901, at: now, ownerID: ownerID))
        XCTAssertTrue(ledger.bind(tap, bvid: "BV1mpvrestart", cid: 901))
        ledger.recordAPIReady(tap, bvid: "BV1mpvrestart", cid: 901, cacheDisposition: "miss", playURLSource: "network", at: now + 0.120)
        ledger.recordViewModelInit(tap, bvid: "BV1mpvrestart", cid: 901, engine: .mpv, at: now + 0.140)

        let att1 = try XCTUnwrap(ledger.beginAttempt(tap, bvid: "BV1mpvrestart"))
        ledger.stage(tap, attempt: att1, name: "loadSubmittedMs", at: now + 0.180)
        ledger.stage(tap, attempt: att1, name: "fileLoadedMs", at: now + 0.290)
        ledger.stage(tap, attempt: att1, name: "restartMarkerMs", at: now + 0.380)
        // MPV engine callback MUST NOT promote to engineFirstFrameMarkerMs or headline total.
        ledger.recordEngineFirstFrameMarker(tap, bvid: "BV1mpvrestart", cid: 901, attempt: att1, engine: .mpv, at: now + 0.385)

        let midSnap = try XCTUnwrap(ledger.snapshot(ownerID: ownerID, tapID: tap.id, bvid: "BV1mpvrestart", cid: 901, attemptID: att1))
        XCTAssertEqual(midSnap.restartMarkerMs ?? -1, 380, accuracy: 0.5)
        XCTAssertNil(midSnap.engineFirstFrameMarkerMs)
        XCTAssertNil(midSnap.totalMs)
        XCTAssertEqual(midSnap.totalEvidenceKind, .pending)

        let midPres = ledger.presentation(
            ownerID: ownerID,
            tapID: tap.id,
            bvid: "BV1mpvrestart",
            cid: 901,
            attemptID: att1,
            fallbackEngine: .mpv,
            isPending: true)
        XCTAssertEqual(midPres.totalEvidenceKind, .pending)
        XCTAssertEqual(midPres.totalText, "等待首帧")
        XCTAssertNil(midPres.totalMs)
        let midCtx = Dictionary(uniqueKeysWithValues: midPres.contextRows.map { ($0.title, $0.value) })
        XCTAssertEqual(midCtx[StartupDiagnosticsPresentation.rawRestartMarkerTitle], "距点击 +380 ms")

        // Retry resets BOTH typed attempt fields (including restartMarkerMs) AND raw record.data keys.
        emittedEvents.removeAll()
        now = now + 0.450
        let att2 = try XCTUnwrap(ledger.beginAttempt(tap, bvid: "BV1mpvrestart"))
        let retrySnap = try XCTUnwrap(ledger.snapshot(ownerID: ownerID, tapID: tap.id, bvid: "BV1mpvrestart", cid: 901, attemptID: att2))
        XCTAssertNil(retrySnap.loadSubmittedMs)
        XCTAssertNil(retrySnap.fileLoadedMs)
        XCTAssertNil(retrySnap.restartMarkerMs)
        XCTAssertNil(retrySnap.engineFirstFrameMarkerMs)
        XCTAssertNil(retrySnap.qualifiedDrawableMs)

        let attemptEvent = try XCTUnwrap(emittedEvents.last { $0["phase"] == "attempt" })
        XCTAssertNil(attemptEvent["loadSubmittedMs"])
        XCTAssertNil(attemptEvent["fileLoadedMs"])
        XCTAssertNil(attemptEvent["restartMarkerMs"])
        XCTAssertNil(attemptEvent["engineFirstFrameMarkerMs"])
        XCTAssertNil(attemptEvent["qualifiedDrawableMs"])
        XCTAssertEqual(attemptEvent["apiReadyMs"], "120.0")

        // Distinct calibers: qualifiedDrawable vs legacyFirstFrameTotalMs vs missing total.
        ledger.stage(tap, attempt: att2, name: "loadSubmittedMs", at: now + 0.050)
        ledger.stage(tap, attempt: att2, name: "fileLoadedMs", at: now + 0.130)
        ledger.stage(tap, attempt: att2, name: "audioReadyMs", at: now + 0.210)
        ledger.stage(tap, attempt: att2, name: "videoAdvanceMs", at: now + 0.260)
        now = now + 0.300
        ledger.complete(tap, attempt: att2, presentedAt: now, armedAt: now - 0.040, observedAt: now)

        let presWithLegacy = ledger.presentation(
            ownerID: ownerID,
            tapID: tap.id,
            bvid: "BV1mpvrestart",
            cid: 901,
            attemptID: att2,
            legacyFirstFrameTotalMs: 810)
        XCTAssertEqual(presWithLegacy.totalEvidenceKind, .qualifiedDrawable)
        XCTAssertEqual(presWithLegacy.totalText, "750 ms（首帧上屏证据）")
        XCTAssertEqual(presWithLegacy.legacyFirstFrameTotalMs, 810)
        let ctxWithLegacy = Dictionary(uniqueKeysWithValues: presWithLegacy.contextRows.map { ($0.title, $0.value) })
        XCTAssertEqual(ctxWithLegacy[StartupDiagnosticsPresentation.legacyFirstFrameTotalTitle], "810 ms")
        let expectedLines = [
            "总首帧：\(presWithLegacy.totalText)",
            StartupDiagnosticsPresentation.phaseNote,
        ] + presWithLegacy.stageRows.map { "\($0.title)：\($0.value)" }
          + presWithLegacy.contextRows.map { "\($0.title)：\($0.value)" }
        XCTAssertEqual(presWithLegacy.exportLines, expectedLines)

        // When active total is missing, NEVER substitute legacy or VM elapsed into headline 总首帧.
        let missingPres = StartupDiagnosticsPresentation.make(
            snapshot: nil,
            legacyFirstFrameTotalMs: 810,
            fallbackEngine: .mpv,
            isPending: false,
            didFail: false,
            isResume: false)
        XCTAssertEqual(missingPres.totalEvidenceKind, .unrecorded)
        XCTAssertEqual(missingPres.totalText, "未记录")
        XCTAssertNil(missingPres.totalMs)
        let missingCtx = Dictionary(uniqueKeysWithValues: missingPres.contextRows.map { ($0.title, $0.value) })
        XCTAssertEqual(missingCtx[StartupDiagnosticsPresentation.legacyFirstFrameTotalTitle], "810 ms")
    }

    @MainActor
    func testTerminalSnapshotsPersistPast31SecondsAndRejectLateCallbacks() throws {
        var now = 11_000.0
        var emittedEvents: [[String: String]] = []
        let ledger = StartupTapMeasurementLedger(clock: { now }, eventSink: { emittedEvents.append($0) })

        // 1. AVPlayer terminal snapshot (engineFirstFrameMarker) retires immediately and survives >31s.
        let avOwner = UUID()
        let avTap = try XCTUnwrap(ledger.begin(bvid: "BV1av31", cid: 1101, source: "homeCard", at: now, ownerID: avOwner))
        _ = try XCTUnwrap(ledger.claim(bvid: "BV1av31", cid: 1101, at: now + 0.004, ownerID: avOwner))
        XCTAssertTrue(ledger.bind(avTap, bvid: "BV1av31", cid: 1101))
        ledger.recordAPIReady(avTap, bvid: "BV1av31", cid: 1101, cacheDisposition: "miss", playURLSource: "network", at: now + 0.140)
        ledger.recordEngineFirstFrameMarker(avTap, bvid: "BV1av31", cid: 1101, engine: .avplayer, at: now + 0.680)
        XCTAssertFalse(ledger.matches(avTap, bvid: "BV1av31", cid: 1101, at: now + 0.700), "AVPlayer terminal completion must retire active record")

        // Late/stale callbacks after AVPlayer completion MUST be rejected.
        ledger.recordLaunchFailure(avTap, bvid: "BV1av31", cid: 1101, reason: "lateFailure")
        ledger.recordAPIReady(avTap, bvid: "BV1av31", cid: 1101, cacheDisposition: "ready", playURLSource: "cache", at: now + 0.900)
        ledger.invalidate(avTap, reason: "explicitSeek")

        // 2. MPV qualifiedDrawable terminal snapshot survives >31s and rejects late callbacks.
        let mpvOwner = UUID()
        let mpvTap = try XCTUnwrap(ledger.begin(bvid: "BV1mpv31", cid: 1102, source: "macCard", at: now, ownerID: mpvOwner))
        _ = try XCTUnwrap(ledger.claim(bvid: "BV1mpv31", cid: 1102, at: now, ownerID: mpvOwner))
        XCTAssertTrue(ledger.bind(mpvTap, bvid: "BV1mpv31", cid: 1102))
        ledger.recordAPIReady(mpvTap, bvid: "BV1mpv31", cid: 1102, cacheDisposition: "ready", playURLSource: "pendingCache", at: now + 0.090)
        let mpvAtt = try XCTUnwrap(ledger.beginAttempt(mpvTap, bvid: "BV1mpv31"))
        ledger.stage(mpvTap, attempt: mpvAtt, name: "loadSubmittedMs", at: now + 0.130)
        ledger.stage(mpvTap, attempt: mpvAtt, name: "fileLoadedMs", at: now + 0.210)
        ledger.stage(mpvTap, attempt: mpvAtt, name: "audioReadyMs", at: now + 0.280)
        ledger.stage(mpvTap, attempt: mpvAtt, name: "videoAdvanceMs", at: now + 0.340)
        ledger.complete(mpvTap, attempt: mpvAtt, presentedAt: now + 0.380, armedAt: now + 0.340, observedAt: now + 0.380)
        ledger.recordLaunchFailure(mpvTap, bvid: "BV1mpv31", cid: 1102, reason: "lateMPVError")

        // 3. Terminal failure snapshot retires active record, redacts/bounds reason, and survives >31s.
        let failOwner = UUID()
        let failTap = try XCTUnwrap(ledger.begin(bvid: "BV1fail31", cid: 1103, source: "macCard", at: now, ownerID: failOwner))
        _ = try XCTUnwrap(ledger.claim(bvid: "BV1fail31", cid: 1103, at: now, ownerID: failOwner))
        XCTAssertTrue(ledger.bind(failTap, bvid: "BV1fail31", cid: 1103))
        ledger.recordAPIReady(failTap, bvid: "BV1fail31", cid: 1103, cacheDisposition: "miss", playURLSource: "foreground", at: now + 0.160)
        let failAtt = try XCTUnwrap(ledger.beginAttempt(failTap, bvid: "BV1fail31"))
        ledger.stage(failTap, attempt: failAtt, name: "loadSubmittedMs", at: now + 0.200)
        let rawReason = "engineFailure: https://xy.bilivideo.com/upgcxcode/a.m4s?sign=secret123 cookie=SESSDATA=abc123 " + String(repeating: "x", count: 140)
        ledger.recordLaunchFailure(failTap, bvid: "BV1fail31", cid: 1103, attempt: failAtt, reason: rawReason)
        XCTAssertFalse(ledger.active(failTap, attempt: failAtt), "terminal failure must retire active record")
        // Late callbacks after terminal failure MUST be rejected.
        ledger.recordEngineFirstFrameMarker(failTap, bvid: "BV1fail31", cid: 1103, engine: .avplayer, at: now + 0.500)
        ledger.stage(failTap, attempt: failAtt, name: "fileLoadedMs", at: now + 0.510)
        ledger.invalidate(failTap, reason: "navigation")

        // Advance clock past 31 seconds AND trigger expired-record sweep via another owner's begin.
        now += 35.0
        _ = ledger.begin(bvid: "BV1sweep", cid: 1199, source: "macCard", at: now, ownerID: UUID())

        // All three terminal snapshots MUST remain readable past >31s!
        let avPres = ledger.presentation(ownerID: avOwner, tapID: avTap.id, bvid: "BV1av31", cid: 1101)
        XCTAssertEqual(avPres.totalEvidenceKind, .engineFirstFrameMarker)
        XCTAssertEqual(avPres.totalText, "680 ms（引擎首帧标记）")
        XCTAssertEqual(avPres.stageRows[0].value, "140 ms")

        let mpvPres = ledger.presentation(ownerID: mpvOwner, tapID: mpvTap.id, bvid: "BV1mpv31", cid: 1102, attemptID: mpvAtt)
        XCTAssertEqual(mpvPres.totalEvidenceKind, .qualifiedDrawable)
        XCTAssertEqual(mpvPres.totalText, "380 ms（首帧上屏证据）")

        let failPres = ledger.presentation(ownerID: failOwner, tapID: failTap.id, bvid: "BV1fail31", cid: 1103)
        XCTAssertEqual(failPres.totalEvidenceKind, .failed)
        XCTAssertEqual(failPres.totalText, "未成功起播")
        XCTAssertEqual(failPres.stageRows[0].value, "160 ms")
        XCTAssertEqual(failPres.stageRows[1].value, "40 ms")
        let failCtx = Dictionary(uniqueKeysWithValues: failPres.contextRows.map { ($0.title, $0.value) })
        let note = try XCTUnwrap(failCtx["启动状态备注"])
        XCTAssertTrue(note.contains("[url-redacted]"))
        XCTAssertFalse(note.contains("secret123"))
        XCTAssertFalse(note.contains("SESSDATA=abc123"))
        XCTAssertLessThanOrEqual(note.count, 121)
        XCTAssertTrue(emittedEvents.contains { $0["phase"] == "unknown" && ($0["reason"]?.contains("[url-redacted]") == true) })
    }

    @MainActor
    func testRetryAPIProvenanceAndMacPlayURLRequestSourceFallbackMapping() throws {
        var now = 12_000.0
        let ledger = StartupTapMeasurementLedger(clock: { now }, eventSink: { _ in })

        // 1. Retry API provenance: first valid API-ready stays sealed, retry records separate timestamp/interval/source.
        let retryOwner = UUID()
        let retryTap = try XCTUnwrap(ledger.begin(bvid: "BV1retprov", cid: 1201, source: "homeCard", at: now, ownerID: retryOwner))
        _ = try XCTUnwrap(ledger.claim(bvid: "BV1retprov", cid: 1201, at: now, ownerID: retryOwner))
        XCTAssertTrue(ledger.bind(retryTap, bvid: "BV1retprov", cid: 1201))
        ledger.recordAPIReady(retryTap, bvid: "BV1retprov", cid: 1201, cacheDisposition: "ready", playURLSource: "pendingCache", at: now + 0.095)
        let att1 = try XCTUnwrap(ledger.beginAttempt(retryTap, bvid: "BV1retprov"))
        ledger.stage(retryTap, attempt: att1, name: "loadSubmittedMs", at: now + 0.130)

        // Recovery reload commits second API ready and begins attempt 2.
        ledger.recordAPIReady(retryTap, bvid: "BV1retprov", cid: 1201, cacheDisposition: "miss", playURLSource: "networkRecovery", at: now + 0.420)
        let att2 = try XCTUnwrap(ledger.beginAttempt(retryTap, bvid: "BV1retprov"))
        ledger.stage(retryTap, attempt: att2, name: "loadSubmittedMs", at: now + 0.460)
        ledger.stage(retryTap, attempt: att2, name: "fileLoadedMs", at: now + 0.540)
        ledger.stage(retryTap, attempt: att2, name: "audioReadyMs", at: now + 0.610)
        ledger.stage(retryTap, attempt: att2, name: "videoAdvanceMs", at: now + 0.650)
        now += 0.690
        ledger.complete(retryTap, attempt: att2, presentedAt: now, armedAt: now - 0.040, observedAt: now)

        let retrySnap = try XCTUnwrap(ledger.snapshot(ownerID: retryOwner, tapID: retryTap.id, bvid: "BV1retprov", cid: 1201, attemptID: att2))
        XCTAssertEqual(retrySnap.attemptIndex, 2)
        XCTAssertEqual(retrySnap.apiReadyMs ?? -1, 95, accuracy: 0.5)
        XCTAssertEqual(retrySnap.playURLSource, "pendingCache")
        XCTAssertEqual(retrySnap.latestRetryAPIReadyMs ?? -1, 420, accuracy: 0.5)
        XCTAssertEqual(retrySnap.latestRetryPlayURLSource, "networkRecovery")
        XCTAssertEqual(retrySnap.retryRecoveryIntervalMs ?? -1, 325, accuracy: 0.5)

        let retryPres = ledger.presentation(ownerID: retryOwner, tapID: retryTap.id, bvid: "BV1retprov", cid: 1201, attemptID: att2)
        let retryCtx = Dictionary(uniqueKeysWithValues: retryPres.contextRows.map { ($0.title, $0.value) })
        XCTAssertNil(retryCtx["取流就绪"], "retry must label initial API ready as 首次取流就绪")
        XCTAssertNil(retryCtx[StartupDiagnosticsPresentation.playURLSourceTitle], "retry must label initial source as 首次取流来源")
        XCTAssertEqual(retryCtx[StartupDiagnosticsPresentation.initialAPIReadyTitle], "距点击 +95 ms")
        XCTAssertEqual(retryCtx[StartupDiagnosticsPresentation.initialPlayURLSourceTitle], "预加载结果")
        XCTAssertEqual(retryCtx[StartupDiagnosticsPresentation.retryAttemptTitle], "第 2 次尝试")
        XCTAssertEqual(retryCtx[StartupDiagnosticsPresentation.retryAPIReadyTitle], "距点击 +420 ms")
        XCTAssertEqual(retryCtx[StartupDiagnosticsPresentation.retryRecoveryIntervalTitle], "325 ms")
        XCTAssertEqual(retryCtx[StartupDiagnosticsPresentation.retryPlayURLSourceTitle], "完整取流恢复")
        XCTAssertTrue(retryPres.exportLines.contains("重试次数：第 2 次尝试"))
        XCTAssertTrue(retryPres.exportLines.contains("当前重试来源：完整取流恢复"))

        // 2. Mac playURLRequestSource fallback mapping (and explicit playURLSource precedence).
        let macOwnerA = UUID()
        let macTapA = try XCTUnwrap(ledger.begin(bvid: "BV1macsrcA", cid: 1202, source: "macCard", at: now, ownerID: macOwnerA))
        _ = try XCTUnwrap(ledger.claim(bvid: "BV1macsrcA", cid: 1202, at: now, ownerID: macOwnerA))
        XCTAssertTrue(ledger.bind(macTapA, bvid: "BV1macsrcA", cid: 1202))
        ledger.evidence(macTapA, values: ["tapToAPIReadyMs": "125.0", "cache": "ready", "playURLRequestSource": "preload"])
        let macPresA = ledger.presentation(ownerID: macOwnerA, tapID: macTapA.id, bvid: "BV1macsrcA", cid: 1202)
        let macCtxA = Dictionary(uniqueKeysWithValues: macPresA.contextRows.map { ($0.title, $0.value) })
        XCTAssertEqual(macCtxA[StartupDiagnosticsPresentation.playURLSourceTitle], "预加载")

        let macOwnerB = UUID()
        let macTapB = try XCTUnwrap(ledger.begin(bvid: "BV1macsrcB", cid: 1203, source: "macCard", at: now, ownerID: macOwnerB))
        _ = try XCTUnwrap(ledger.claim(bvid: "BV1macsrcB", cid: 1203, at: now, ownerID: macOwnerB))
        XCTAssertTrue(ledger.bind(macTapB, bvid: "BV1macsrcB", cid: 1203))
        ledger.evidence(macTapB, values: ["tapToAPIReadyMs": "155.0", "cache": "miss", "playURLRequestSource": "foreground"])
        let macPresB = ledger.presentation(ownerID: macOwnerB, tapID: macTapB.id, bvid: "BV1macsrcB", cid: 1203)
        let macCtxB = Dictionary(uniqueKeysWithValues: macPresB.contextRows.map { ($0.title, $0.value) })
        XCTAssertEqual(macCtxB[StartupDiagnosticsPresentation.playURLSourceTitle], "前台请求")

        let macOwnerC = UUID()
        let macTapC = try XCTUnwrap(ledger.begin(bvid: "BV1macsrcC", cid: 1204, source: "macCard", at: now, ownerID: macOwnerC))
        _ = try XCTUnwrap(ledger.claim(bvid: "BV1macsrcC", cid: 1204, at: now, ownerID: macOwnerC))
        XCTAssertTrue(ledger.bind(macTapC, bvid: "BV1macsrcC", cid: 1204))
        ledger.evidence(macTapC, values: [
            "tapToAPIReadyMs": "110.0",
            "playURLSource": "pendingCache",
            "playURLRequestSource": "preload",
        ])
        let macPresC = ledger.presentation(ownerID: macOwnerC, tapID: macTapC.id, bvid: "BV1macsrcC", cid: 1204)
        let macCtxC = Dictionary(uniqueKeysWithValues: macPresC.contextRows.map { ($0.title, $0.value) })
        XCTAssertEqual(macCtxC[StartupDiagnosticsPresentation.playURLSourceTitle], "预加载结果")
    }

    @MainActor func testRecoverableAttemptFailureAllowsSameTapQualifiedRecoveryAndTerminalFinalizationRetainsPast31s() throws {
        var now: Double = 4000.0
        var events: [[String: String]] = []
        let ledger = StartupTapMeasurementLedger(clock: { now }, eventSink: { events.append($0) }, notificationCenter: nil)

        // 1. Recoverable path: attempt1 fails -> old attempt fenced -> same tap attempt2 succeeds to qualifiedDrawable.
        let recOwner = UUID()
        let recTap = try XCTUnwrap(ledger.begin(bvid: "BV1recok", cid: 2201, source: "card", at: now, ownerID: recOwner))
        _ = try XCTUnwrap(ledger.claim(bvid: "BV1recok", cid: 2201, at: now + 0.01, ownerID: recOwner))
        XCTAssertTrue(ledger.bind(recTap, bvid: "BV1recok", cid: 2201))
        ledger.recordAPIReady(recTap, bvid: "BV1recok", cid: 2201, cacheDisposition: "miss", playURLSource: "network", at: now + 0.10)
        let att1 = try XCTUnwrap(ledger.beginAttempt(recTap, bvid: "BV1recok"))
        ledger.stage(recTap, attempt: att1, name: "nativeLoadfileCallMs", at: now + 0.16)
        ledger.recordAttemptFailure(recTap, bvid: "BV1recok", cid: 2201, attempt: att1, reason: "endFileError(-13)")

        // Stale att1 callbacks are blocked; snapshot stays alive with honest unconfirmed/retrying state.
        XCTAssertFalse(ledger.active(recTap, attempt: att1))
        ledger.stage(recTap, attempt: att1, name: "fileLoadedMs", at: now + 0.22)
        let midSnap = try XCTUnwrap(ledger.snapshot(ownerID: recOwner, tapID: recTap.id, bvid: "BV1recok", cid: 2201))
        XCTAssertNil(midSnap.failureReason)
        XCTAssertNil(midSnap.fileLoadedMs)
        XCTAssertEqual(midSnap.lastAttemptFailureReason, "endFileError(-13)")
        XCTAssertEqual(ledger.presentation(ownerID: recOwner, tapID: recTap.id, bvid: "BV1recok", cid: 2201, isPending: true).totalText, "等待首帧（重试中）")
        XCTAssertEqual(ledger.presentation(ownerID: recOwner, tapID: recTap.id, bvid: "BV1recok", cid: 2201, isPending: false).totalText, "尝试失败（未确认终态）")

        // Same-tap recovery starts att2 and reaches qualifiedDrawable.
        XCTAssertTrue(ledger.bind(recTap, bvid: "BV1recok", cid: 2201))
        let att2 = try XCTUnwrap(ledger.beginAttempt(recTap, bvid: "BV1recok"))
        ledger.recordAPIReady(recTap, bvid: "BV1recok", cid: 2201, cacheDisposition: "miss", playURLSource: "networkRecovery", at: now + 0.32)
        ledger.stage(recTap, attempt: att2, name: "nativeLoadfileCallMs", at: now + 0.38)
        ledger.stage(recTap, attempt: att2, name: "fileLoadedMs", at: now + 0.43)
        ledger.stage(recTap, attempt: att2, name: "audioReadyMs", at: now + 0.49)
        ledger.stage(recTap, attempt: att2, name: "videoAdvanceMs", at: now + 0.54)
        now += 0.60
        ledger.complete(recTap, attempt: att2, presentedAt: now, armedAt: now - 0.05, observedAt: now)

        let okSnap = try XCTUnwrap(ledger.snapshot(ownerID: recOwner, tapID: recTap.id, bvid: "BV1recok", cid: 2201, attemptID: att2))
        XCTAssertEqual(okSnap.totalEvidenceKind, .qualifiedDrawable)
        XCTAssertEqual(okSnap.attemptIndex, 2)
        XCTAssertNil(okSnap.failureReason)
        XCTAssertNil(okSnap.lastAttemptFailureReason)
        XCTAssertEqual(okSnap.qualifiedDrawableMs ?? -1, 600, accuracy: 0.5)

        // 2. Truly terminal path: attempt1 fails -> upper layer confirms terminal failure -> retained >31s, immutable.
        let termOwner = UUID()
        let termTap = try XCTUnwrap(ledger.begin(bvid: "BV1termok", cid: 2202, source: "card", at: now, ownerID: termOwner))
        _ = try XCTUnwrap(ledger.claim(bvid: "BV1termok", cid: 2202, at: now + 0.01, ownerID: termOwner))
        XCTAssertTrue(ledger.bind(termTap, bvid: "BV1termok", cid: 2202))
        let tAtt = try XCTUnwrap(ledger.beginAttempt(termTap, bvid: "BV1termok"))
        ledger.recordAttemptFailure(termTap, bvid: "BV1termok", cid: 2202, attempt: tAtt, reason: "audioExhausted")
        ledger.recordLaunchFailure(termTap, bvid: "BV1termok", cid: 2202, reason: "全部线路不可用")
        XCTAssertNil(ledger.beginAttempt(termTap, bvid: "BV1termok"))
        ledger.recordLaunchFailure(termTap, bvid: "BV1termok", cid: 2202, reason: "staleOverwrite")

        now += 32.0
        let termSnap = try XCTUnwrap(ledger.snapshot(ownerID: termOwner, tapID: termTap.id, bvid: "BV1termok", cid: 2202))
        XCTAssertEqual(termSnap.totalEvidenceKind, .failed)
        XCTAssertEqual(termSnap.failureReason, "全部线路不可用")
        XCTAssertNil(termSnap.lastAttemptFailureReason)
        XCTAssertTrue(events.contains { $0["phase"] == "attemptEnded" && $0["reason"] == "audioExhausted" })
    }
}
