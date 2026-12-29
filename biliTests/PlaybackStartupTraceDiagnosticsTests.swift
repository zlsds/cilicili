import XCTest

@testable import bili

final class PlaybackStartupTraceDiagnosticsTests: XCTestCase {
    @MainActor func testPostFrameProbeCandidatesFilterMCDNBeforeBoundedPrefix() throws {
        let blocked=try XCTUnwrap(URL(string:"https://edge.mcdn.bilivideo.cn/video"))
        let good=try XCTUnwrap(URL(string:"https://upos-sz-mirrorhw.bilivideo.com/video?os=mcdn"))
        let other=try XCTUnwrap(URL(string:"https://upos-sz-mirrorcos.bilivideo.com/video"))
        XCTAssertEqual(PlaybackStartupURLProbeService.candidateURLs(primary:blocked,backups:[blocked,good,other,good],excludeBiliMCDN:true),[good,other])
        XCTAssertEqual(PlaybackStartupURLProbeService.candidateURLs(primary:blocked,backups:[blocked,good,other,good],excludeBiliMCDN:false),[blocked,good,other])
    }

    @MainActor func testRelatedCandidateTraceKeepsIdentityFromStartupWarmupThroughClick() {
        let bvid = "gate7-\(UUID().uuidString)"
        let cid = Int.random(in: 1_000_000...9_999_999)
        let traceID = PlayerMetricsLog.ensureRelatedCandidateTrace(
            bvid: bvid, cid: cid, source: "relatedStartup", requestedQuality: 112, requestedCodec: "avc", visible: false
        )
        PlayerMetricsLog.updateRelatedCandidateTrace(
            traceID: traceID, event: "prefetchScheduled", state: "scheduled",
            fields: ["preloadSource": "relatedStartup"])
        PlayerMetricsLog.updateRelatedCandidateTrace(traceID: traceID, event: "prefetchStarted", state: "running")
        PlayerMetricsLog.updateRelatedCandidateTrace(traceID: traceID, event: "prefetchCompleted", state: "completed")
        let visibleTraceID = PlayerMetricsLog.ensureRelatedCandidateTrace(
            bvid: bvid, cid: cid, source: "relatedRow", requestedQuality: 112, requestedCodec: "avc", visible: true)
        XCTAssertEqual(visibleTraceID, traceID)
        PlayerMetricsLog.markRelatedCandidateClicked(bvid: bvid, cid: cid)
        let context = PlayerMetricsLog.takeRelatedCandidateClickContext(bvid: bvid, cid: cid)
        XCTAssertEqual(context?.traceID, traceID)
        XCTAssertEqual(context?.state, "completed")
        XCTAssertEqual(context?.source, "relatedStartup")
        XCTAssertEqual(context?.requestedQuality, 112)
        XCTAssertEqual(context?.requestedCodec, "avc")
        PlayerMetricsLog.recordRelatedCandidateClickResolution(
            traceID: traceID, stateAtClick: "completed", consumeResult: "completedCacheHit", leadBucket: "500-1000ms",
            qualityMatch: true, codecPolicyMatch: true, preloadSource: "relatedStartup", at: CACurrentMediaTime())
        let relatedExport = PlayerPerformanceCopyTextFormatter.performanceCopyText(
            metricsID: bvid, session: PlayerPerformanceStore.shared.session(for: bvid))
        for event in [
            "event=candidateSelected", "event=candidateVisible", "event=prefetchScheduled", "event=prefetchStarted",
            "event=prefetchCompleted", "event=userClicked", "event=foregroundConsume",
            "consumeResult=completedCacheHit",
        ] { XCTAssertTrue(relatedExport.contains(event), "missing \(event) in related prefetch export") }
        XCTAssertNil(PlayerMetricsLog.takeRelatedCandidateClickContext(bvid: bvid, cid: cid))
    }
    @MainActor func testPerformanceLogExportsRelatedPrefetchFunnelSummary() {
        let exported = PlayerPerformanceCopyTextFormatter.performanceLogCopyText(
            sessions: [], sampleGroups: [],
            relatedPrefetchFunnelSummary: "candidateVisible=4,candidateSelected=3,userClicked=1")
        XCTAssertTrue(exported.contains("relatedPrefetchFunnel:"))
        XCTAssertTrue(exported.contains("candidateVisible=4,candidateSelected=3,userClicked=1"))
    }
    @MainActor func testRelatedClickRetainsTraceWhenResolvedCIDDiffersFromCandidateCID() {
        let bvid = "gate7-cid-mismatch-\(UUID().uuidString)"
        let candidateCID = Int.random(in: 1_000_000...9_999_999)
        let traceID = PlayerMetricsLog.ensureRelatedCandidateTrace(
            bvid: bvid, cid: candidateCID, source: "relatedRow", requestedQuality: 80, requestedCodec: "avc",
            visible: true)
        PlayerMetricsLog.markRelatedCandidateClicked(bvid: bvid, cid: candidateCID)
        let context = PlayerMetricsLog.takeRelatedCandidateClickContext(bvid: bvid, cid: candidateCID + 1)
        XCTAssertEqual(context?.traceID, traceID)
        XCTAssertEqual(context?.cid, candidateCID)
        XCTAssertEqual(
            RelatedPrefetchDiagnostics.consumeResult(
                cacheSource: nil, stateAtClick: .completed, missReason: "prefetchMissDifferentIdentity"),
            .missDifferentIdentity)
    }
    func testRelatedPrefetchStateAtClickUsesEventTimesRatherThanLookupTime() {
        XCTAssertEqual(
            RelatedPrefetchDiagnostics.stateAtClick(
                storedState: "completed", scheduledAt: 10, startedAt: 10.12, completedAt: 10.5, clickAt: 10.3), .running
        )
        XCTAssertEqual(
            RelatedPrefetchDiagnostics.stateAtClick(
                storedState: "completed", scheduledAt: 10, startedAt: 10.12, completedAt: 10.5, clickAt: 10.6),
            .completed)
        XCTAssertEqual(
            RelatedPrefetchDiagnostics.stateAtClick(
                storedState: "scheduled", scheduledAt: 10, startedAt: nil, completedAt: nil, clickAt: 10.05), .scheduled
        )
        XCTAssertEqual(
            RelatedPrefetchDiagnostics.stateAtClick(
                storedState: "completed", scheduledAt: 10, startedAt: 10.1, completedAt: 10.2, clickAt: 10.7,
                cacheExpiresAt: 10.6), .expired)
        XCTAssertEqual(
            RelatedPrefetchDiagnostics.stateAtClick(
                storedState: "completedUncached", scheduledAt: 10, startedAt: 10.1, completedAt: 10.2, clickAt: 10.7),
            .completedUncached)
    }
    func testRelatedPrefetchLeadTimeBuckets() {
        XCTAssertEqual(RelatedPrefetchDiagnostics.leadMilliseconds(startedAt: 1, clickAt: 1.15)!, 150, accuracy: 0.001)
        XCTAssertEqual(RelatedPrefetchDiagnostics.leadBucket(for: 150), "lt200ms")
        XCTAssertEqual(RelatedPrefetchDiagnostics.leadBucket(for: 350), "200-500ms")
        XCTAssertEqual(RelatedPrefetchDiagnostics.leadBucket(for: 750), "500-1000ms")
        XCTAssertEqual(RelatedPrefetchDiagnostics.leadBucket(for: 1_500), "1-2s")
        XCTAssertEqual(RelatedPrefetchDiagnostics.leadBucket(for: 2_500), "gt2s")
        XCTAssertEqual(RelatedPrefetchDiagnostics.leadBucket(for: nil), "unknown")
    }
    func testRelatedPrefetchConsumeClassificationSeparatesPendingAndCache() {
        XCTAssertEqual(
            RelatedPrefetchDiagnostics.consumeResult(
                cacheSource: "pendingCache", stateAtClick: .running, missReason: nil), .pendingJoin)
        XCTAssertEqual(
            RelatedPrefetchDiagnostics.consumeResult(
                cacheSource: "playableCache", stateAtClick: .completed, missReason: nil), .completedCacheHit)
        XCTAssertEqual(
            RelatedPrefetchDiagnostics.consumeResult(cacheSource: nil, stateAtClick: .notScheduled, missReason: nil),
            .missNoPrefetch)
        XCTAssertEqual(
            RelatedPrefetchDiagnostics.consumeResult(
                cacheSource: nil, stateAtClick: .completed, missReason: "prefetchMissDifferentCodec"),
            .missDifferentCodec)
        XCTAssertEqual(
            RelatedPrefetchDiagnostics.consumeResult(
                cacheSource: nil, stateAtClick: .completed, missReason: "prefetchExpired"), .missExpired)
    }
    func testRelatedPrefetchScenariosProduceExpectedClickStateAndConsumeResult() {
        let completedState = RelatedPrefetchDiagnostics.stateAtClick(
            storedState: "completed", scheduledAt: 1, startedAt: 1.02, completedAt: 1.3, clickAt: 1.4)
        XCTAssertEqual(completedState, .completed)
        XCTAssertEqual(
            RelatedPrefetchDiagnostics.consumeResult(
                cacheSource: "completedCache", stateAtClick: completedState, missReason: nil), .completedCacheHit)
        let pendingState = RelatedPrefetchDiagnostics.stateAtClick(
            storedState: "running", scheduledAt: 1, startedAt: 1.02, completedAt: nil, clickAt: 1.2)
        XCTAssertEqual(pendingState, .running)
        XCTAssertEqual(
            RelatedPrefetchDiagnostics.consumeResult(
                cacheSource: "pendingCache", stateAtClick: pendingState, missReason: nil), .pendingJoin)
        let earlyClickState = RelatedPrefetchDiagnostics.stateAtClick(
            storedState: "scheduled", scheduledAt: 1.3, startedAt: nil, completedAt: nil, clickAt: 1.2)
        XCTAssertEqual(earlyClickState, .notScheduled)
        XCTAssertEqual(
            RelatedPrefetchDiagnostics.consumeResult(
                cacheSource: nil, stateAtClick: earlyClickState, missReason: "prefetchNotStarted"), .missNoPrefetch)
        let failedState = RelatedPrefetchDiagnostics.stateAtClick(
            storedState: "failed", scheduledAt: 1, startedAt: 1.02, completedAt: 1.1, clickAt: 1.2)
        XCTAssertEqual(failedState, .failed)
        XCTAssertEqual(
            RelatedPrefetchDiagnostics.consumeResult(
                cacheSource: nil, stateAtClick: failedState, missReason: "prefetchDidNotProduceCache"), .prefetchFailed)
        XCTAssertEqual(
            RelatedPrefetchDiagnostics.consumeResult(
                cacheSource: nil, stateAtClick: .completedUncached, missReason: "playURLNotReusable"),
            .completedUncached)
        let expiredState = RelatedPrefetchDiagnostics.stateAtClick(
            storedState: "completed", scheduledAt: 1, startedAt: 1.02, completedAt: 1.1, clickAt: 2.2, cacheExpiresAt: 2
        )
        XCTAssertEqual(expiredState, .expired)
        XCTAssertEqual(
            RelatedPrefetchDiagnostics.consumeResult(
                cacheSource: nil, stateAtClick: expiredState, missReason: "prefetchExpired"), .missExpired)
    }
    func testQualityCodecAndSanitizedHostClassification() {
        XCTAssertEqual(
            RelatedPrefetchDiagnostics.qualityCodecMatch(
                requestedQuality: 112, prefetchQuality: 64, requestedCodec: "avc", prefetchCodec: "hevc"
            ).quality, false)
        XCTAssertEqual(
            RelatedPrefetchDiagnostics.qualityCodecMatch(
                requestedQuality: 112, prefetchQuality: 112, requestedCodec: "avc", prefetchCodec: "avc"
            ).codec, true)
        XCTAssertEqual(
            RelatedPrefetchDiagnostics.qualityCodecMatch(
                requestedQuality: 112, prefetchQuality: 112, requestedCodec: "avc", prefetchCodec: "hevc"
            ).codec, false)
        XCTAssertEqual(RelatedPrefetchDiagnostics.cdnHostLabel("upos-sz-mirrorali.bilivideo.com"), "upos-sz-mirrorali")
        XCTAssertEqual(RelatedPrefetchDiagnostics.cdnHostLabel(nil), "unknown")
    }
    func testManifestStageEventsKeepTrackAndRangeMetricsSeparate() {
        let video = RelatedPrefetchDiagnostics.stageEvent(
            from: "videoIndexRangeFirstByte source=network bytes=128 ttfbMs=42.5")
        let audio = RelatedPrefetchDiagnostics.stageEvent(
            from: "audioIndexRangeFirstByte source=memoryCache bytes=96 ttfbMs=-")
        XCTAssertEqual(video.name, "videoIndexRangeFirstByte")
        XCTAssertEqual(video.fields["source"], "network")
        XCTAssertEqual(video.fields["bytes"], "128")
        XCTAssertEqual(video.fields["ttfbMs"], "42.5")
        XCTAssertEqual(audio.name, "audioIndexRangeFirstByte")
        XCTAssertEqual(audio.fields["source"], "memoryCache")
        XCTAssertEqual(audio.fields["bytes"], "96")
        XCTAssertEqual(audio.fields["ttfbMs"], "-")
        let unstructured = RelatedPrefetchDiagnostics.stageEvent(
            from: "renditions=7.2 video=q112-avc videoRefs=4 audioRefs=4")
        XCTAssertEqual(unstructured.name, "renditions")
        XCTAssertEqual(unstructured.fields["value"], "7.2")
        XCTAssertEqual(unstructured.fields["video"], "q112-avc")
        XCTAssertEqual(unstructured.fields["videoRefs"], "4")
        XCTAssertEqual(unstructured.fields["audioRefs"], "4")
    }
    @MainActor func testManifestStageExportRetainsStartupRangeEventsAcrossFullTrace() {
        let metricsID = "gate7-trace-retention-\(UUID().uuidString)"
        let store = PlayerPerformanceStore.shared
        store.record(
            .manifestStage, metricsID: metricsID, message: "videoIndexRangeFirstByte source=network ttfbMs=42.5")
        for index in 0..<26 {
            store.record(.manifestStage, metricsID: metricsID, message: "startupStage\(index)=complete")
        }
        store.record(.manifestStage, metricsID: metricsID, message: "videoMediaFirstByte source=network ttfbMs=88.0")
        store.record(.manifestStage, metricsID: metricsID, message: "audioMediaFirstByte source=memoryCache ttfbMs=-")
        let exported = PlayerPerformanceCopyTextFormatter.performanceCopyText(
            metricsID: metricsID, session: store.session(for: metricsID))
        XCTAssertTrue(exported.contains("videoIndexRangeFirstByte source=network ttfbMs=42.5"))
        XCTAssertTrue(exported.contains("videoMediaFirstByte source=network ttfbMs=88.0"))
        XCTAssertTrue(exported.contains("audioMediaFirstByte source=memoryCache ttfbMs=-"))
    }
}

// Phase 1 measures an actual callback, not a validated landing at the requested PTS.
private struct ResumeFixtureError: Error, CustomStringConvertible { let description: String }
@MainActor private func verifyResumeDiagnosticsLedger() throws {
    var now = 10.0
    var events: [[String:String]] = []
    let db = StartupTapMeasurementLedger(clock:{now},eventSink:{events.append($0)})
    let owner = UUID()
    let cid = 97
    let bv = "BV-resume-fixture"
    func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw ResumeFixtureError(description:message) }
    }
    func near(_ value: Double?, _ expected: Double) -> Bool {
        value.map { abs($0-expected)<0.0001 } ?? false
    }
    func begin() throws -> StartupTapIntent {
        guard let t=db.begin(bvid:bv,cid:cid,source:"fixture",at:now,ownerID:owner),
              db.claim(bvid:bv,cid:cid,at:now,ownerID:owner)?.id==t.id,
              db.bind(t,bvid:bv,cid:cid) else { throw ResumeFixtureError(description:"bind") }
        return t
    }
    func resume(_ t:StartupTapIntent,_ pos:Double=28) throws -> StartupResumeMeasurement {
        guard let k=db.beginResumeMeasurement(t,owner:owner,cid:cid,target:pos) else {
            throw ResumeFixtureError(description:"beginResume")
        }
        return k
    }
    func snapshot(_ t:StartupTapIntent)->StartupLaunchDiagnosticsSnapshot? {
        db.snapshot(ownerID:owner,tapID:t.id,bvid:bv,cid:cid)
    }
    for source in [StartupResumeFrameSource.mpvEngine, .avplayerEngine, .metalDrawable] {
        let t=try begin(), k=try resume(t)
        try check(db.claimResumePreparation(k) && !db.claimResumePreparation(k),"one native prepare per attempt")
        db.evidence(t,values:["apiReadyMs":"100","cache":"ready"])
        db.stage(t,attempt:k.attempt,name:"loadSubmittedMs",at:now+0.2)
        db.stage(t,attempt:k.attempt,name:"fileLoadedMs",at:now+0.35)
        db.stage(t,attempt:k.attempt,name:"audioReadyMs",at:now+0.45)
        if source == .metalDrawable {
            db.stage(t,attempt:k.attempt,name:"videoAdvanceMs",at:now+0.5)
            db.complete(t,attempt:k.attempt,presentedAt:now+0.7,armedAt:now+0.6,observedAt:now+0.71)
        } else {
            db.recordResumeFrame(k,source:source,at:now+0.7)
        }
        db.recordResumeFrame(k,source:.mpvEngine,at:now+0.91)
        guard let s=snapshot(t) else { throw ResumeFixtureError(description:"completed snapshot") }
        try check(s.totalEvidenceKind == .resumeUnqualifiedFrame && near(s.totalMs,700),"700ms raw")
        try check(s.initialTargetSeconds==28 && s.attemptTargetSeconds==28 && s.resumeFrameSource==source,"target and source")
        try check(s.qualifiedDrawableMs==nil && !s.isResumeExcluded && db.cacheOutcomeSnapshot().total==0,"cold separation")
        try check(near(s.apiReadyMs,100) && near(s.loadSubmittedMs,200) && near(s.fileLoadedMs,350) && near(s.audioReadyMs,450),"phases retained")
        let presentation=StartupDiagnosticsPresentation.make(snapshot:s,isResume:true)
        try check(presentation.totalMs==s.totalMs && presentation.totalText.contains("目标位置未验证"),"UI raw label")
        try check(presentation.stageRows[5].state == .unrecorded,"no fabricated target landing or qualified stage")
        now+=2
    }
    let t=try begin(), first=try resume(t)
    let invalids=[
        StartupResumeMeasurement(tap:t,owner:UUID(),cid:cid,attempt:first.attempt,target:28),
        StartupResumeMeasurement(tap:t,owner:owner,cid:cid+1,attempt:first.attempt,target:28),
        StartupResumeMeasurement(tap:t,owner:owner,cid:cid,attempt:UUID(),target:28),
        StartupResumeMeasurement(tap:t,owner:owner,cid:cid,attempt:first.attempt,target:29)]
    for k in invalids { db.recordResumeFrame(k,source:.mpvEngine,at:now+0.7) }
    try check(snapshot(t)?.totalMs==nil && !events.contains(where:{$0["tapID"]==t.id.uuidString && $0["phase"]=="resumeUnqualifiedFrame"}),"reject wrong identity")
    db.stage(t,attempt:first.attempt,name:"fileLoadedMs",at:now+0.25)
    db.recordAttemptFailure(t,bvid:bv,cid:cid,attempt:first.attempt,reason:"connectionTimeout")
    try check(near(snapshot(t)?.fileLoadedMs,250),"failed-attempt timeline survives")
    let second=try resume(t,45)
    db.recordResumeFrame(first,source:.avplayerEngine,at:now+0.8)
    try check(snapshot(t)?.totalMs==nil && snapshot(t)?.initialTargetSeconds==28 && snapshot(t)?.attemptTargetSeconds==45,"retry cannot replace first target")
    db.stage(t,attempt:second.attempt,name:"loadSubmittedMs",at:now+0.5)
    db.recordLaunchFailure(t,bvid:bv,cid:cid,attempt:second.attempt,reason:"audioUnavailable")
    try check(snapshot(t)?.totalEvidenceKind == .failed && near(snapshot(t)?.loadSubmittedMs,500),"terminal failure keeps stages")
    now+=2
    let replaced=try begin(), stale=try resume(replaced)
    let expired=try begin(), old=try resume(expired)
    db.recordResumeFrame(stale,source:.avplayerEngine,at:now+0.4)
    try check(snapshot(replaced)==nil && snapshot(expired)?.totalMs==nil,"owner supersession")
    db.stage(expired,attempt:old.attempt,name:"fileLoadedMs",at:now+0.2)
    now+=31
    db.recordResumeFrame(old,source:.mpvEngine,at:now)
    try check(snapshot(expired)?.totalMs==nil && near(snapshot(expired)?.fileLoadedMs,200),"late evidence refused; partial retained")
    // The native receipt is already marked, but its MainActor callback has not
    // run: completion still observes the seek and cannot count it as cold.
    let late=try begin()
    guard let lateAttempt=db.beginAttempt(late,bvid:bv) else { throw ResumeFixtureError(description:"late attempt") }
    db.recordPosition(0,for:late,owner:owner,cid:cid,attempt:lateAttempt)
    let receipt=StartupLateHistorySeekReceipt(target:28)
    try check(!db.registerLateHistorySeek(late,owner:owner,cid:cid+1,attempt:lateAttempt,receipt:receipt),"reject unrelated CID")
    try check(db.registerLateHistorySeek(late,owner:owner,cid:cid,attempt:lateAttempt,receipt:receipt),"register native receipt")
    receipt.markIssued(at:now+0.4)
    now+=0.71
    db.complete(late,attempt:lateAttempt,presentedAt:now-0.01,armedAt:now-0.11,observedAt:now)
    db.recordLateHistorySeekIssued(receipt,tapID:late.id,bvid:bv,cid:cid,nativeAttemptID:lateAttempt)
    try check(snapshot(late)?.initialTargetSeconds==0 && snapshot(late)?.attemptTargetSeconds==0 &&
        snapshot(late)?.lateHistoryTargetSeconds==28 && near(snapshot(late)?.lateHistorySeekIssuedMs,400),"keep initial zero and separate late history target")
    try check(snapshot(late)?.totalEvidenceKind == .resumeUnqualifiedFrame && near(snapshot(late)?.totalMs,700) &&
        db.cacheOutcomeSnapshot().total==0,"late history raw only")
    now+=2
    let cold=try begin()
    guard let attempt=db.beginAttempt(cold,bvid:bv) else { throw ResumeFixtureError(description:"cold attempt") }
    db.recordPosition(0,for:cold,owner:owner,cid:cid,attempt:attempt)
    db.evidence(cold,values:["cache":"miss"])
    db.complete(cold,attempt:attempt,presentedAt:now+0.7,armedAt:now+0.6,observedAt:now+0.71)
    try check(snapshot(cold)?.totalEvidenceKind == .qualifiedDrawable && near(snapshot(cold)?.totalMs,700) && db.cacheOutcomeSnapshot().miss==1,"cold qualified unchanged")
    let completedSnapshot=snapshot(cold)
    let afterCold=StartupLateHistorySeekReceipt(target:28)
    try check(!db.registerLateHistorySeek(cold,owner:owner,cid:cid,attempt:attempt,receipt:afterCold),"completed cold not reopened")
    afterCold.markIssued(at:now+1)
    db.recordLateHistorySeekIssued(afterCold,tapID:cold.id,bvid:bv,cid:cid,nativeAttemptID:attempt)
    try check(snapshot(cold)==completedSnapshot && db.cacheOutcomeSnapshot().total==1,"late seek after completion does not rewrite cold")
    try check(events.contains(where:{$0["event"]=="lateHistorySeekIssued" && $0["tapID"]==cold.id.uuidString}),"independent late event even after terminal snapshot")
    // Actual drawable 100.3 is older than native seek issuance 100.4, but the
    // independent issued notification runs on MainActor before the queued
    // drawable callback. Qualification follows the physical clock, not arrival.
    now=100
    let reverse=try begin()
    guard let reverseAttempt=db.beginAttempt(reverse,bvid:bv) else { throw ResumeFixtureError(description:"reverse attempt") }
    db.recordPosition(0,for:reverse,owner:owner,cid:cid,attempt:reverseAttempt)
    db.evidence(reverse,values:["cache":"miss"])
    let reverseReceipt=StartupLateHistorySeekReceipt(target:28)
    try check(db.registerLateHistorySeek(reverse,owner:owner,cid:cid,attempt:reverseAttempt,receipt:reverseReceipt),"reverse receipt")
    reverseReceipt.markIssued(at:100.4)
    now=100.5
    db.recordLateHistorySeekIssued(reverseReceipt,tapID:reverse.id,bvid:bv,cid:cid,nativeAttemptID:reverseAttempt)
    try check(snapshot(reverse)?.lateHistoryTargetSeconds==nil,"notification alone cannot commit cohort")
    db.complete(reverse,attempt:reverseAttempt,presentedAt:100.3,armedAt:100.2,observedAt:100.31)
    try check(snapshot(reverse)?.totalEvidenceKind == .qualifiedDrawable && near(snapshot(reverse)?.totalMs,300) &&
        snapshot(reverse)?.lateHistoryTargetSeconds==nil && db.cacheOutcomeSnapshot().total==2,
        "earlier actual drawable remains cold despite notification delivery order")
    try check(events.contains(where:{$0["event"]=="lateHistorySeekIssued" && $0["tapID"]==reverse.id.uuidString}),"reversed callback late event preserved")
}

extension PlaybackStartupTraceDiagnosticsTests {
    @MainActor func testResumeDiagnosticsKeepRawFramesSeparateFromQualifiedColdStarts() throws { try verifyResumeDiagnosticsLedger() }
}
