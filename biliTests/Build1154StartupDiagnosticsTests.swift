import XCTest
@testable import bili

final class Build1154StartupDiagnosticsTests: XCTestCase {

    @MainActor
    func testCompleteSixStagePresentationAndExportAreIdentical() throws {
        var now = 10_000.0
        let ledger = StartupTapMeasurementLedger(clock: { now }, eventSink: { _ in })
        let ownerID = UUID()

        let tap = try XCTUnwrap(ledger.begin(bvid: "BV1ios6stage", cid: 9001, source: "homeCard", at: now))
        let claimed = try XCTUnwrap(ledger.claim(bvid: "BV1ios6stage", cid: 9001, at: now + 0.010, targetOwnerID: ownerID))
        XCTAssertEqual(claimed.id, tap.id)
        XCTAssertTrue(ledger.bind(tap, bvid: "BV1ios6stage", cid: 9001))

        ledger.recordDetailReady(tap, at: now + 0.022)
        ledger.recordAPIAdmitted(tap, at: now + 0.030)
        ledger.recordAPIReady(tap, cacheDisposition: "miss", playURLSource: "network", at: now + 0.498)
        ledger.recordViewModelInit(tap, engine: .mpv, at: now + 0.540)

        let attempt = try XCTUnwrap(ledger.beginAttempt(tap, bvid: "BV1ios6stage"))
        ledger.stage(tap, attempt: attempt, name: "loadSubmittedMs", at: now + 0.620)
        ledger.stage(tap, attempt: attempt, name: "fileLoadedMs", at: now + 0.890)
        ledger.stage(tap, attempt: attempt, name: "audioReadyMs", at: now + 1.090)
        ledger.stage(tap, attempt: attempt, name: "videoAdvanceMs", at: now + 1.210)
        now = now + 1.280
        ledger.complete(tap, attempt: attempt, presentedAt: now, armedAt: now - 0.070, observedAt: now)

        let presentation = ledger.presentation(ownerID: ownerID, tapID: tap.id, bvid: "BV1ios6stage", cid: 9001)
        XCTAssertEqual(presentation.totalEvidenceKind, .qualifiedDrawable)
        XCTAssertEqual(presentation.totalText, "1280 ms（首帧上屏证据）")
        XCTAssertEqual(presentation.stageRows.map(\.title), StartupDiagnosticsPresentation.stageTitles)
        XCTAssertEqual(
            presentation.stageRows.map(\.value),
            ["498 ms", "122 ms", "270 ms", "200 ms", "120 ms", "70 ms"])

        let contextByTitle = Dictionary(uniqueKeysWithValues: presentation.contextRows.map { ($0.title, $0.value) })
        XCTAssertEqual(contextByTitle["详情就绪"], "距点击 +22 ms")
        XCTAssertEqual(contextByTitle["取流准入"], "距点击 +30 ms")
        XCTAssertEqual(contextByTitle["取流就绪"], "距点击 +498 ms")
        XCTAssertEqual(contextByTitle["VM 初始化"], "距点击 +540 ms")
        XCTAssertEqual(contextByTitle["取流缓存"], "未命中")
        XCTAssertEqual(contextByTitle["取流来源"], "网络请求")
        XCTAssertEqual(contextByTitle["引擎与口径"], "MPV · 首帧上屏证据")
        XCTAssertEqual(contextByTitle[StartupDiagnosticsPresentation.submitCaliberTitle], "入队（非底层 loadfile）")

        // Verify UI rows and copied export lines match 1-to-1 and exclude legacy 4 independent timers.
        let expectedExport = [
            "总首帧：\(presentation.totalText)",
            StartupDiagnosticsPresentation.phaseNote,
        ] + presentation.stageRows.map { "\($0.title)：\($0.value)" }
          + presentation.contextRows.map { "\($0.title)：\($0.value)" }
        XCTAssertEqual(presentation.exportLines, expectedExport)
        for legacyTitle in ["视频详情：", "播放地址：", "播放器首帧：", "播放器准备："] {
            XCTAssertFalse(presentation.exportLines.contains { $0.hasPrefix(legacyTitle) })
        }
    }

    @MainActor
    func testMissingFieldsAndParallelStagesNeverRenderFakeZero() throws {
        let now = 20_000.0
        let ledger = StartupTapMeasurementLedger(clock: { now }, eventSink: { _ in })
        let ownerID = UUID()

        let tap = try XCTUnwrap(ledger.begin(bvid: "BV1iospar", cid: 9002, source: "homeCard", at: now))
        _ = try XCTUnwrap(ledger.claim(bvid: "BV1iospar", cid: 9002, at: now, targetOwnerID: ownerID))
        XCTAssertTrue(ledger.bind(tap, bvid: "BV1iospar", cid: 9002))

        ledger.recordAPIReady(tap, cacheDisposition: "ready", at: now + 0.180)
        let attempt = try XCTUnwrap(ledger.beginAttempt(tap, bvid: "BV1iospar"))
        ledger.stage(tap, attempt: attempt, name: "loadSubmittedMs", at: now + 0.220)
        ledger.stage(tap, attempt: attempt, name: "fileLoadedMs", at: now + 0.340)
        // Video advances 15 ms before audio becomes ready; qualified drawable not yet observed.
        ledger.stage(tap, attempt: attempt, name: "audioReadyMs", at: now + 0.455)
        ledger.stage(tap, attempt: attempt, name: "videoAdvanceMs", at: now + 0.440)

        let presentation = ledger.presentation(ownerID: ownerID, tapID: tap.id, bvid: "BV1iospar", cid: 9002, isPending: true)
        XCTAssertEqual(presentation.totalText, "等待首帧")
        XCTAssertEqual(presentation.stageRows[4].value, "并行（早于前项 15 ms · 距点击 +440 ms）")
        XCTAssertEqual(presentation.stageRows[5].value, "未记录")
        XCTAssertNotEqual(presentation.stageRows[5].value, "0 ms")
    }

    @MainActor
    func testIsolationAcrossOwnerCIDRetryResumeAndDifferentEngines() throws {
        var now = 30_000.0
        let ledger = StartupTapMeasurementLedger(clock: { now }, eventSink: { _ in })
        let owner1 = UUID()
        let owner2 = UUID()

        let tap1 = try XCTUnwrap(ledger.begin(bvid: "BV1iosiso", cid: 101, source: "homeCard", at: now))
        _ = try XCTUnwrap(ledger.claim(bvid: "BV1iosiso", cid: 101, at: now, targetOwnerID: owner1))
        XCTAssertTrue(ledger.bind(tap1, bvid: "BV1iosiso", cid: 101))
        ledger.recordAPIReady(tap1, cacheDisposition: "miss", at: now + 0.200)
        let attempt1 = try XCTUnwrap(ledger.beginAttempt(tap1, bvid: "BV1iosiso"))
        ledger.stage(tap1, attempt: attempt1, name: "loadSubmittedMs", at: now + 0.250)
        // Retry resets attempt 1 stages.
        let attempt2 = try XCTUnwrap(ledger.beginAttempt(tap1, bvid: "BV1iosiso"))
        ledger.stage(tap1, attempt: attempt1, name: "fileLoadedMs", at: now + 0.300) // stale attempt ignored
        ledger.stage(tap1, attempt: attempt2, name: "loadSubmittedMs", at: now + 0.310)
        ledger.stage(tap1, attempt: attempt2, name: "fileLoadedMs", at: now + 0.410)
        ledger.stage(tap1, attempt: attempt2, name: "audioReadyMs", at: now + 0.510)
        ledger.stage(tap1, attempt: attempt2, name: "videoAdvanceMs", at: now + 0.580)
        now = now + 0.620
        ledger.complete(tap1, attempt: attempt2, presentedAt: now, armedAt: now - 0.040, observedAt: now)

        // Old owner isolated from new owner.
        XCTAssertNil(ledger.snapshot(ownerID: owner2, tapID: nil, bvid: "BV1iosiso", cid: 101))
        // Same BVID different CID isolated.
        XCTAssertNil(ledger.snapshot(ownerID: owner1, tapID: tap1.id, bvid: "BV1iosiso", cid: 202))
        // Stale attempt1 isolated from attempt2.
        XCTAssertNil(ledger.snapshot(ownerID: owner1, tapID: tap1.id, bvid: "BV1iosiso", cid: 101, attemptID: attempt1))
        XCTAssertEqual(
            ledger.presentation(ownerID: owner1, tapID: tap1.id, bvid: "BV1iosiso", cid: 101, attemptID: attempt2).stageRows[1].value,
            "110 ms")

        // Resume exclusion on owner2.
        let resumeTap = try XCTUnwrap(ledger.begin(bvid: "BV1iosres", cid: 303, source: "homeCard", at: now))
        _ = try XCTUnwrap(ledger.claim(bvid: "BV1iosres", cid: 303, at: now, targetOwnerID: owner2))
        XCTAssertTrue(ledger.bind(resumeTap, bvid: "BV1iosres", cid: 303))
        ledger.evidence(resumeTap, values: ["cohort": "resume"])
        ledger.invalidate(resumeTap, reason: "startupResumeExcluded")
        let resumePres = ledger.presentation(ownerID: owner2, tapID: resumeTap.id, bvid: "BV1iosres", cid: 303)
        XCTAssertEqual(resumePres.totalText, "旧版未记录续播耗时")
        XCTAssertTrue(resumePres.stageRows.allSatisfy { $0.value == "未记录" })

        // AVPlayer engine marker distinguishes itself from qualifiedDrawable.
        let avOwner = UUID()
        let avTap = try XCTUnwrap(ledger.begin(bvid: "BV1iosav", cid: 404, source: "homeCard", at: now))
        _ = try XCTUnwrap(ledger.claim(bvid: "BV1iosav", cid: 404, at: now, targetOwnerID: avOwner))
        XCTAssertTrue(ledger.bind(avTap, bvid: "BV1iosav", cid: 404))
        ledger.recordAPIReady(avTap, cacheDisposition: "cacheOther", at: now + 0.060)
        ledger.recordViewModelInit(avTap, engine: .avplayer, at: now + 0.085)
        ledger.recordEngineFirstFrameMarker(avTap, engine: .avplayer, at: now + 0.720)
        let avPres = ledger.presentation(ownerID: avOwner, tapID: avTap.id, bvid: "BV1iosav", cid: 404)
        XCTAssertEqual(avPres.totalEvidenceKind, .engineFirstFrameMarker)
        XCTAssertEqual(avPres.totalText, "720 ms（引擎首帧标记）")
        XCTAssertEqual(avPres.stageRows[0].value, "60 ms")
        XCTAssertTrue(avPres.stageRows.dropFirst().allSatisfy { $0.value == "未记录" })
        let avCtx = Dictionary(uniqueKeysWithValues: avPres.contextRows.map { ($0.title, $0.value) })
        XCTAssertEqual(avCtx["取流缓存"], "命中")
        XCTAssertEqual(avCtx["引擎与口径"], "AVPlayer · 引擎首帧标记")
    }

    @MainActor
    func testNetworkDiagnosticsRenderStoreTracksStartupOwnerTapAndCIDIdentity() {
        let store = VideoDetailNetworkDiagnosticsRenderStore()
        let ownerA = UUID()
        let tapA = UUID()
        let tapB = UUID()

        var snap = VideoDetailNetworkDiagnosticsRenderSnapshot()
        snap.videoTitle = "Test Video"
        snap.metricsID = "BV1render"
        snap.selectedCID = 1001
        snap.startupDiagnosticsOwnerID = ownerA
        snap.startupTapID = tapA
        store.update(snap)

        XCTAssertEqual(store.metricsID, "BV1render")
        XCTAssertEqual(store.selectedCID, 1001)
        XCTAssertEqual(store.startupDiagnosticsOwnerID, ownerA)
        XCTAssertEqual(store.startupTapID, tapA)

        snap.selectedCID = 1002
        snap.startupTapID = tapB
        store.update(snap)
        XCTAssertEqual(store.selectedCID, 1002)
        XCTAssertEqual(store.startupTapID, tapB)

        // A -> B -> A switch clears startupTapID and does not restore tapA on return.
        snap.selectedCID = 1001
        snap.startupTapID = nil
        store.update(snap)
        XCTAssertEqual(store.selectedCID, 1001)
        XCTAssertNil(store.startupTapID)
    }

    @MainActor
    func testABACIDSwitchWrongCIDAndNilTapIDAreRejected() throws {
        var now = 40_000.0
        let ledger = StartupTapMeasurementLedger(clock: { now }, eventSink: { _ in })
        let ownerID = UUID()

        let tapA = try XCTUnwrap(ledger.begin(bvid: "BV1iosaba", cid: 111, source: "homeCard", at: now))
        _ = try XCTUnwrap(ledger.claim(bvid: "BV1iosaba", cid: 111, at: now, targetOwnerID: ownerID))
        XCTAssertTrue(ledger.bind(tapA, bvid: "BV1iosaba", cid: 111))
        ledger.recordAPIReady(tapA, bvid: "BV1iosaba", cid: 111, cacheDisposition: "miss", playURLSource: "network", at: now + 0.150)
        let attA = try XCTUnwrap(ledger.beginAttempt(tapA, bvid: "BV1iosaba"))
        ledger.stage(tapA, attempt: attA, name: "loadSubmittedMs", at: now + 0.200)
        ledger.stage(tapA, attempt: attA, name: "fileLoadedMs", at: now + 0.300)
        ledger.stage(tapA, attempt: attA, name: "audioReadyMs", at: now + 0.360)
        ledger.stage(tapA, attempt: attA, name: "videoAdvanceMs", at: now + 0.420)
        now = now + 0.460
        ledger.complete(tapA, attempt: attA, presentedAt: now, armedAt: now - 0.040, observedAt: now)

        // Nil tapID is NEVER a wildcard for A.
        XCTAssertNil(ledger.snapshot(ownerID: ownerID, tapID: nil, bvid: "BV1iosaba", cid: 111))
        // Wrong CID with valid tapID is rejected.
        XCTAssertNil(ledger.snapshot(ownerID: ownerID, tapID: tapA.id, bvid: "BV1iosaba", cid: 222))

        // Switch A -> B clears snapshot; returning to A with nil tapID stays unrecorded.
        ledger.clearSnapshot(ownerID: ownerID)
        XCTAssertNil(ledger.snapshot(ownerID: ownerID, tapID: tapA.id, bvid: "BV1iosaba", cid: 111))
        let backToA = ledger.presentation(ownerID: ownerID, tapID: nil, bvid: "BV1iosaba", cid: 111)
        XCTAssertEqual(backToA.totalEvidenceKind, .unrecorded)
        XCTAssertEqual(backToA.totalText, "未记录")
        XCTAssertNil(backToA.totalMs)
        XCTAssertTrue(backToA.stageRows.allSatisfy { $0.value == "未记录" })
    }

    @MainActor
    func testImmutablePlayerLaunchProvenanceFenceBlocksStaleOfflineSeekedAndInvalidatedCallbacks() {
        let tap = StartupTapIntent(id: UUID(), bvid: "BV1fence", cid: 555, at: 50_000.0, source: "homeCard")
        let provenance = StartupPlayerLaunchProvenance(
            playerTap: tap,
            playerBVID: "BV1fence",
            playerCID: 555,
            playerGeneration: 3,
            playURLGeneration: 2,
            playURLLoadStartTime: 50_000.025,
            navigationLifecycleGeneration: 7,
            isOffline: false,
            isAudioOnly: false,
            engine: .avplayer)

        func check(
            bvid: String = "BV1fence",
            cid: Int? = 555,
            tapID: UUID? = tap.id,
            playerGen: UInt64 = 3,
            playURLGen: Int = 2,
            loadStart: CFTimeInterval? = 50_000.025,
            navGen: UInt64 = 7,
            navInvalidated: Bool = false,
            audioOnly: Bool = false,
            offline: Bool = false
        ) -> Bool {
            StartupPlayerLaunchProvenance.accepts(
                provenance: provenance,
                currentBVID: bvid,
                currentCID: cid,
                currentTapID: tapID,
                currentPlayerGeneration: playerGen,
                currentPlayURLGeneration: playURLGen,
                currentPlayURLLoadStartTime: loadStart,
                currentNavigationGeneration: navGen,
                isPlaybackInvalidatedForNavigation: navInvalidated,
                isCurrentAudioOnly: audioOnly,
                isCurrentOffline: offline)
        }

        XCTAssertTrue(check())
        XCTAssertFalse(check(cid: 556), "CID switch must reject callback")
        XCTAssertFalse(check(bvid: "BV1other"), "BVID switch must reject callback")
        XCTAssertFalse(check(tapID: nil), "cleared/seeked tap must reject callback")
        XCTAssertFalse(check(tapID: UUID()), "superseded tap must reject callback")
        XCTAssertFalse(check(playerGen: 4), "superseded player generation must reject callback")
        XCTAssertFalse(check(playURLGen: 3), "retried PlayURL generation must reject callback")
        XCTAssertFalse(check(loadStart: 50_001.0), "retried PlayURL start time must reject callback")
        XCTAssertFalse(check(navGen: 8), "changed navigation generation must reject callback")
        XCTAssertFalse(check(navInvalidated: true), "invalidated navigation must reject callback")
        XCTAssertFalse(check(audioOnly: true), "audio-only playback must reject callback")
        XCTAssertFalse(check(offline: true), "offline playback must reject callback")
    }

    @MainActor
    func testRawRestartMarkerLegacyCaliberAndMissingTotalNeverFallBackToVM() throws {
        var now = 60_000.0
        let ledger = StartupTapMeasurementLedger(clock: { now }, eventSink: { _ in })
        let ownerID = UUID()

        let tap = try XCTUnwrap(ledger.begin(bvid: "BV1caliber", cid: 606, source: "homeCard", at: now))
        _ = try XCTUnwrap(ledger.claim(bvid: "BV1caliber", cid: 606, at: now, targetOwnerID: ownerID))
        XCTAssertTrue(ledger.bind(tap, bvid: "BV1caliber", cid: 606))
        ledger.recordAPIReady(tap, bvid: "BV1caliber", cid: 606, cacheDisposition: "miss", playURLSource: "network", at: now + 0.180)
        ledger.recordViewModelInit(tap, bvid: "BV1caliber", cid: 606, engine: .mpv, at: now + 0.200)

        let att = try XCTUnwrap(ledger.beginAttempt(tap, bvid: "BV1caliber"))
        ledger.stage(tap, attempt: att, name: "loadSubmittedMs", at: now + 0.240)
        ledger.stage(tap, attempt: att, name: "fileLoadedMs", at: now + 0.340)
        ledger.stage(tap, attempt: att, name: "restartMarkerMs", at: now + 0.430)
        ledger.recordEngineFirstFrameMarker(tap, bvid: "BV1caliber", cid: 606, attempt: att, engine: .mpv, at: now + 0.435)

        let pending = ledger.presentation(
            ownerID: ownerID,
            tapID: tap.id,
            bvid: "BV1caliber",
            cid: 606,
            attemptID: att,
            legacyFirstFrameTotalMs: 790,
            fallbackEngine: .mpv,
            isPending: true)
        XCTAssertEqual(pending.totalEvidenceKind, .pending)
        XCTAssertEqual(pending.totalText, "等待首帧")
        XCTAssertNil(pending.totalMs)
        let pendingCtx = Dictionary(uniqueKeysWithValues: pending.contextRows.map { ($0.title, $0.value) })
        XCTAssertEqual(pendingCtx[StartupDiagnosticsPresentation.rawRestartMarkerTitle], "距点击 +430 ms")
        XCTAssertEqual(pendingCtx[StartupDiagnosticsPresentation.legacyFirstFrameTotalTitle], "790 ms")

        ledger.stage(tap, attempt: att, name: "audioReadyMs", at: now + 0.500)
        ledger.stage(tap, attempt: att, name: "videoAdvanceMs", at: now + 0.550)
        now = now + 0.600
        ledger.complete(tap, attempt: att, presentedAt: now, armedAt: now - 0.050, observedAt: now)

        let completed = ledger.presentation(
            ownerID: ownerID,
            tapID: tap.id,
            bvid: "BV1caliber",
            cid: 606,
            attemptID: att,
            legacyFirstFrameTotalMs: 790)
        XCTAssertEqual(completed.totalEvidenceKind, .qualifiedDrawable)
        XCTAssertEqual(completed.totalText, "600 ms（首帧上屏证据）")
        XCTAssertEqual(completed.legacyFirstFrameTotalMs, 790)
        let completedCtx = Dictionary(uniqueKeysWithValues: completed.contextRows.map { ($0.title, $0.value) })
        XCTAssertEqual(completedCtx[StartupDiagnosticsPresentation.legacyFirstFrameTotalTitle], "790 ms")
        let expectedExport = [
            "总首帧：\(completed.totalText)",
            StartupDiagnosticsPresentation.phaseNote,
        ] + completed.stageRows.map { "\($0.title)：\($0.value)" }
          + completed.contextRows.map { "\($0.title)：\($0.value)" }
        XCTAssertEqual(completed.exportLines, expectedExport)

        // Missing snapshot NEVER falls back to VM elapsed.
        let unrecorded = StartupDiagnosticsPresentation.make(snapshot: nil, legacyFirstFrameTotalMs: nil)
        XCTAssertEqual(unrecorded.totalEvidenceKind, .unrecorded)
        XCTAssertEqual(unrecorded.totalText, "未记录")
        XCTAssertNil(unrecorded.totalMs)
    }

    private final class LockedNotificationCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func increment() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    @MainActor
    func testSingleSnapshotSourceUIAndExportNeverMixLiveStoreAndCoalescesNotifications() throws {
        var now = 70_000.0
        let center = NotificationCenter()
        let delivered = LockedNotificationCounter()
        let observer = center.addObserver(
            forName: StartupTapMeasurementLedger.snapshotDidChangeNotification,
            object: nil,
            queue: nil
        ) { _ in delivered.increment() }
        defer { center.removeObserver(observer) }

        let ledger = StartupTapMeasurementLedger(clock: { now }, eventSink: { _ in }, notificationCenter: center)
        let ownerID = UUID()
        let tap = try XCTUnwrap(ledger.begin(bvid: "BV1single", cid: nil, source: "homeCard", at: now))
        _ = try XCTUnwrap(ledger.claim(bvid: "BV1single", cid: nil, at: now + 0.005, targetOwnerID: ownerID))

        // Deferred binding: provisional detailReady/apiAdmitted do not prematurely lock CID.
        ledger.recordDetailReady(tap, bvid: "BV1single", cid: nil, at: now + 0.015)
        ledger.recordAPIAdmitted(tap, bvid: "BV1single", cid: nil, at: now + 0.020)
        XCTAssertTrue(ledger.bind(tap, bvid: "BV1single", cid: 707))
        ledger.recordAPIReady(tap, bvid: "BV1single", cid: 707, cacheDisposition: "ready", playURLSource: "pendingCache", at: now + 0.110)
        let att = try XCTUnwrap(ledger.beginAttempt(tap, bvid: "BV1single"))
        ledger.stage(tap, attempt: att, name: "loadSubmittedMs", at: now + 0.145)
        ledger.stage(tap, attempt: att, name: "nativeLoadfileCallMs", at: now + 0.160)
        ledger.stage(tap, attempt: att, name: "fileLoadedMs", at: now + 0.260)
        ledger.stage(tap, attempt: att, name: "audioReadyMs", at: now + 0.340)
        ledger.stage(tap, attempt: att, name: "videoAdvanceMs", at: now + 0.400)
        now = now + 0.440
        ledger.complete(tap, attempt: att, presentedAt: now, armedAt: now - 0.040, observedAt: now)

        // ZERO synchronous NotificationCenter dispatches during startup writes.
        XCTAssertEqual(delivered.value, 0)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(delivered.value, 1)

        // Single immutable snapshot drives BOTH UI rows and export lines:
        // even if live resumeTargetTime > 0.25 or live store has a different playURLSource,
        // PlaybackNetworkDiagnosticsSheet.makeStartupPresentation renders ONLY the immutable snapshot.
        let matchedPres = PlaybackNetworkDiagnosticsSheet.makeStartupPresentation(
            ownerID: ownerID,
            tapID: tap.id,
            metricsID: "BV1single",
            selectedCID: 707,
            playerViewModel: nil,
            resumeTargetTime: 42.0,
            currentSession: nil,
            ledger: ledger)
        XCTAssertEqual(matchedPres.totalText, "440 ms（首帧上屏证据）")
        XCTAssertEqual(
            matchedPres.stageRows.map(\.value),
            ["110 ms", "50 ms", "100 ms", "80 ms", "60 ms", "40 ms"])
        let matchedCtx = Dictionary(uniqueKeysWithValues: matchedPres.contextRows.map { ($0.title, $0.value) })
        XCTAssertEqual(matchedCtx["取流来源"], "预加载结果")
        XCTAssertEqual(matchedCtx["VM 初始化"], "未记录")
        XCTAssertEqual(matchedCtx[StartupDiagnosticsPresentation.submitCaliberTitle], "底层 loadfile")

        // When tapID is nil (e.g. A -> B -> A without tap), NEVER leak live resumeTargetTime or live source.
        let nilTapPres = PlaybackNetworkDiagnosticsSheet.makeStartupPresentation(
            ownerID: ownerID,
            tapID: nil,
            metricsID: "BV1single",
            selectedCID: 707,
            playerViewModel: nil,
            resumeTargetTime: 42.0,
            currentSession: nil,
            ledger: ledger)
        XCTAssertEqual(nilTapPres.totalEvidenceKind, .unrecorded)
        XCTAssertEqual(nilTapPres.totalText, "未记录")
        let nilTapCtx = Dictionary(uniqueKeysWithValues: nilTapPres.contextRows.map { ($0.title, $0.value) })
        XCTAssertEqual(nilTapCtx["取流来源"], "未记录")
        XCTAssertTrue(nilTapPres.stageRows.allSatisfy { $0.value == "未记录" })
    }

    @MainActor
    func testLegacyBVIDOnlySessionNeverLeaksAcrossCIDSwitchesOrStaleOpens() throws {
        var now = 80_000.0
        let ledger = StartupTapMeasurementLedger(clock: { now }, eventSink: { _ in })
        let ownerID = UUID()
        let routeOpenedAt = Date()

        // Launch CID 100 on BV1legacy.
        let tapA = try XCTUnwrap(ledger.begin(bvid: "BV1legacy", cid: 100, source: "homeCard", at: now))
        _ = try XCTUnwrap(ledger.claim(bvid: "BV1legacy", cid: 100, at: now, targetOwnerID: ownerID))
        XCTAssertTrue(ledger.bind(tapA, bvid: "BV1legacy", cid: 100))
        ledger.recordAPIReady(tapA, bvid: "BV1legacy", cid: 100, cacheDisposition: "miss", playURLSource: "network", at: now + 0.180)
        ledger.recordEngineFirstFrameMarker(tapA, bvid: "BV1legacy", cid: 100, engine: .avplayer, at: now + 0.760)

        var bvidSession = PlayerPerformanceSession(id: "BV1legacy")
        bvidSession.openedAt = routeOpenedAt.addingTimeInterval(-0.05)
        bvidSession.firstFrameTotalMilliseconds = 777

        // Exact initial launch on CID 100 preserves legacy firstFrameTotalMilliseconds as a distinct row.
        let exactPres = PlaybackNetworkDiagnosticsSheet.makeStartupPresentation(
            ownerID: ownerID,
            tapID: tapA.id,
            metricsID: "BV1legacy",
            selectedCID: 100,
            playerViewModel: nil,
            resumeTargetTime: nil,
            currentSession: bvidSession,
            legacySessionBoundCID: 100,
            legacySessionMatchesCurrentLaunch: true,
            routeOpenedAt: routeOpenedAt,
            ledger: ledger)
        XCTAssertEqual(exactPres.legacyFirstFrameTotalMs, 777)
        let exactCtx = Dictionary(uniqueKeysWithValues: exactPres.contextRows.map { ($0.title, $0.value) })
        XCTAssertEqual(exactCtx[StartupDiagnosticsPresentation.legacyFirstFrameTotalTitle], "777 ms")

        // Switch CID 100 -> 200 on the SAME BVID (even if CID 200 has its own active snapshot):
        // stale BVID-only PlayerPerformanceSession from CID 100 MUST NOT leak into CID 200.
        now += 2.0
        let tapB = try XCTUnwrap(ledger.begin(bvid: "BV1legacy", cid: 200, source: "partSwitch", at: now))
        _ = try XCTUnwrap(ledger.claim(bvid: "BV1legacy", cid: 200, at: now, targetOwnerID: ownerID))
        XCTAssertTrue(ledger.bind(tapB, bvid: "BV1legacy", cid: 200))
        ledger.recordAPIReady(tapB, bvid: "BV1legacy", cid: 200, cacheDisposition: "miss", playURLSource: "network", at: now + 0.120)
        ledger.recordEngineFirstFrameMarker(tapB, bvid: "BV1legacy", cid: 200, engine: .avplayer, at: now + 0.490)

        let switchedCIDPres = PlaybackNetworkDiagnosticsSheet.makeStartupPresentation(
            ownerID: ownerID,
            tapID: tapB.id,
            metricsID: "BV1legacy",
            selectedCID: 200,
            playerViewModel: nil,
            resumeTargetTime: nil,
            currentSession: bvidSession,
            legacySessionBoundCID: 100,
            legacySessionMatchesCurrentLaunch: false,
            routeOpenedAt: routeOpenedAt,
            ledger: ledger)
        XCTAssertNil(switchedCIDPres.legacyFirstFrameTotalMs)
        let switchedCtx = Dictionary(uniqueKeysWithValues: switchedCIDPres.contextRows.map { ($0.title, $0.value) })
        XCTAssertNil(switchedCtx[StartupDiagnosticsPresentation.legacyFirstFrameTotalTitle])

        // Even with default (unproven) legacy flags, BVID-only session NEVER leaks.
        let unprovenPres = PlaybackNetworkDiagnosticsSheet.makeStartupPresentation(
            ownerID: ownerID,
            tapID: tapB.id,
            metricsID: "BV1legacy",
            selectedCID: 200,
            playerViewModel: nil,
            resumeTargetTime: nil,
            currentSession: bvidSession,
            ledger: ledger)
        XCTAssertNil(unprovenPres.legacyFirstFrameTotalMs)

        // Stale session opened >5s before current routeOpenedAt is rejected even on same CID.
        var staleSession = bvidSession
        staleSession.openedAt = routeOpenedAt.addingTimeInterval(-30.0)
        let staleMatched = PlaybackNetworkDiagnosticsSheet.matchedLegacySession(
            staleSession,
            metricsID: "BV1legacy",
            selectedCID: 200,
            legacySessionBoundCID: 200,
            legacySessionMatchesCurrentLaunch: true,
            routeOpenedAt: routeOpenedAt,
            matchedSnapshot: ledger.snapshot(ownerID: ownerID, tapID: tapB.id, bvid: "BV1legacy", cid: 200))
        XCTAssertNil(staleMatched)
    }

    @MainActor
    func testAVPlayerAndTerminalFailurePersistPast31SecondsAndRetryAPIProvenanceIsLabeled() throws {
        var now = 90_000.0
        let ledger = StartupTapMeasurementLedger(clock: { now }, eventSink: { _ in })

        // 1. AVPlayer terminal completion persists >31s and rejects late callbacks.
        let avOwner = UUID()
        let avTap = try XCTUnwrap(ledger.begin(bvid: "BV1iosav31", cid: 9101, source: "homeCard", at: now))
        _ = try XCTUnwrap(ledger.claim(bvid: "BV1iosav31", cid: 9101, at: now, targetOwnerID: avOwner))
        XCTAssertTrue(ledger.bind(avTap, bvid: "BV1iosav31", cid: 9101))
        ledger.recordAPIReady(avTap, bvid: "BV1iosav31", cid: 9101, cacheDisposition: "ready", playURLSource: "pendingCache", at: now + 0.110)
        ledger.recordAPIReady(avTap, bvid: "BV1iosav31", cid: 9101, cacheDisposition: "miss", playURLSource: "networkRecovery", at: now + 0.360)
        ledger.recordEngineFirstFrameMarker(avTap, bvid: "BV1iosav31", cid: 9101, engine: .avplayer, at: now + 0.720)
        ledger.recordLaunchFailure(avTap, bvid: "BV1iosav31", cid: 9101, reason: "lateAfterComplete")

        // 2. Terminal failure persists >31s and rejects late callbacks.
        let failOwner = UUID()
        let failTap = try XCTUnwrap(ledger.begin(bvid: "BV1iosfail31", cid: 9102, source: "homeCard", at: now))
        _ = try XCTUnwrap(ledger.claim(bvid: "BV1iosfail31", cid: 9102, at: now, targetOwnerID: failOwner))
        XCTAssertTrue(ledger.bind(failTap, bvid: "BV1iosfail31", cid: 9102))
        ledger.recordAPIReady(failTap, bvid: "BV1iosfail31", cid: 9102, cacheDisposition: "miss", playURLSource: "network", at: now + 0.150)
        ledger.recordLaunchFailure(failTap, bvid: "BV1iosfail31", cid: 9102, reason: "openFailure: https://cdn.example.com/v?token=xyz")
        ledger.recordEngineFirstFrameMarker(failTap, bvid: "BV1iosfail31", cid: 9102, engine: .avplayer, at: now + 0.900)

        now += 35.0
        let avPres = ledger.presentation(ownerID: avOwner, tapID: avTap.id, bvid: "BV1iosav31", cid: 9101)
        XCTAssertEqual(avPres.totalEvidenceKind, .engineFirstFrameMarker)
        XCTAssertEqual(avPres.totalText, "720 ms（引擎首帧标记）")
        let avCtx = Dictionary(uniqueKeysWithValues: avPres.contextRows.map { ($0.title, $0.value) })
        XCTAssertEqual(avCtx[StartupDiagnosticsPresentation.initialAPIReadyTitle], "距点击 +110 ms")
        XCTAssertEqual(avCtx[StartupDiagnosticsPresentation.initialPlayURLSourceTitle], "预加载结果")
        XCTAssertEqual(avCtx[StartupDiagnosticsPresentation.retryAttemptTitle], "第 2 次取流")
        XCTAssertEqual(avCtx[StartupDiagnosticsPresentation.retryAPIReadyTitle], "距点击 +360 ms")
        XCTAssertEqual(avCtx[StartupDiagnosticsPresentation.retryRecoveryIntervalTitle], "250 ms")
        XCTAssertEqual(avCtx[StartupDiagnosticsPresentation.retryPlayURLSourceTitle], "完整取流恢复")

        let failPres = ledger.presentation(ownerID: failOwner, tapID: failTap.id, bvid: "BV1iosfail31", cid: 9102)
        XCTAssertEqual(failPres.totalEvidenceKind, .failed)
        XCTAssertEqual(failPres.totalText, "未成功起播")
        XCTAssertEqual(failPres.stageRows[0].value, "150 ms")
        let failCtx = Dictionary(uniqueKeysWithValues: failPres.contextRows.map { ($0.title, $0.value) })
        XCTAssertEqual(failCtx["启动状态备注"], "openFailure: [url-redacted]")
    }
}
