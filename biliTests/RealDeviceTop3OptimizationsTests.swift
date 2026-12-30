import Foundation
import XCTest

@testable import bili

final class RealDeviceTop3OptimizationsTests: XCTestCase {
    // MARK: - Top 1: BVID 严格提取、av2bv 转换、PlayURL 查询参数与 WebpageHedge 唤醒门控
    func testStrictBVIDExtractionRejectsAppRecommendTrackingTokens() {
        let bogusURIs = [
            "bilibili://video/117668514367970?track_id=abc_BVeE_123",
            "bilibili://video/117668514367970?spmid=x.BVibf.0", "bilibili://video/117668514367970?track_id=BVrLSjn",
            "bilibili://video/117668514367970?track_id=BVpKPFIXisPp",
            "bilibili://video/117668514367970?track_id=BVTbgZFcvly",
            "bilibili://video/117668514367970?track_id=BVbusbtlTEd",
            "bilibili://video/117668514367970?track_id=BVwHRxoxuD",
            "bilibili://video/117668514367970?track_id=BVMqMclbA",
            "bilibili://video/117668514367970?track_id=BVdBIryfGZ",
        ]
        for uri in bogusURIs {
            XCTAssertNil(
                BiliVideoID.extractBVID(from: uri),
                "Tracking token inside URI must not be misidentified as BVID: \(uri)")
        }
        XCTAssertEqual(BiliVideoID.extractBVID(from: "https://www.bilibili.com/video/BV157ydz5ELt?p=1"), "BV157ydz5ELt")
        XCTAssertEqual(BiliVideoID.extractBVID(from: "bilibili://video/BV1Ygy7zvEBj?from=app"), "BV1Ygy7zvEBj")
    }
    func testAvToBVMatchesRealDevicePairs() {
        XCTAssertEqual(BiliVideoID.avToBV(117_668_514_367_970), "BV157ydz5ELt")
        XCTAssertEqual(BiliVideoID.avToBV(117_660_662_696_601), "BV1Ygy7zvEBj")
        XCTAssertEqual(BiliVideoID.avToBV(117_669_856_675_918), "BV1EhyozsEkA")
        XCTAssertEqual(BiliVideoID.avToBV(117_603_989_200_873), "BV1oYWo6JEZm")
        XCTAssertNil(BiliVideoID.avToBV(0))
        XCTAssertNil(BiliVideoID.avToBV(-1))
    }
    func testRecommendFeedItemConvertsAidToCanonicalBVIDEvenWithBogusBVInURI() throws {
        let json = """
            {
              "param": "117668514367970",
              "goto": "av",
              "card_goto": "av",
              "title": "真机复现推荐卡",
              "uri": "bilibili://video/117668514367970?track_id=foo_BVibf_bar&spmid=BVeE"
            }
            """
        let decoded = try JSONDecoder.bili.decode(RecommendFeedItem.self, from: Data(json.utf8))
        let item = try XCTUnwrap(decoded.asVideoItem())
        XCTAssertEqual(item.bvid, "BV157ydz5ELt")
        XCTAssertEqual(item.aid, 117_668_514_367_970)
    }
    func testPlayURLQueriesNeverSendSyntheticAVIDAsBVID() {
        let piliQuery = BiliAPIClient.piliPlusStylePlayURLQuery(
            bvid: "av117668514367970", cid: 43_549_525_172, qn: 64, tryLook: false)
        XCTAssertEqual(piliQuery["bvid"], "BV157ydz5ELt")
        XCTAssertNil(piliQuery["avid"])
        let standardQuery = BiliAPIClient.playURLQuery(
            bvid: "av117669856675918", cid: 43_549_525_172, qn: 64, streamSource: .web)
        XCTAssertEqual(standardQuery["bvid"], "BV1EhyozsEkA")
    }
    func testWebpageHedgeDelayGateWakesImmediatelyOnTriggerAndCancelsBeforeStart() async throws {
        let gate = PiliPlusWebpageHedgeDelayGate()
        let start = CFAbsoluteTimeGetCurrent()
        let waitTask = Task { try await gate.wait(nanoseconds: 2_000_000_000) }
        try await Task.sleep(nanoseconds: 25_000_000)
        await gate.trigger()
        try await waitTask.value
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
        XCTAssertLessThan(elapsedMs, 300, "trigger() must wake delayed hedge immediately without waiting full delay")
        let cancelGate = PiliPlusWebpageHedgeDelayGate()
        let cancelTask = Task { try await cancelGate.wait(nanoseconds: 2_000_000_000) }
        try await Task.sleep(nanoseconds: 20_000_000)
        cancelTask.cancel()
        do {
            try await cancelTask.value
            XCTFail("Expected CancellationError when cancelled before delay expires")
        } catch is CancellationError {
            // Expected
        }
    }
    // MARK: - Top 2: 蜂窝 sidx 220ms 阶梯 fastFallback 与 pending 超时救援
    func testBootstrapFetchPolicyEnablesStaggeredFastFallbackOnNormalCellular() {
        let normalCellular = PlaybackEnvironment(
            networkClass: .cellular, isLowPowerModeEnabled: false, isThermallyConstrained: false,
            thermalPressure: .nominal)
        let cellularPolicy = HLSRemoteByteRangeRequestPolicy.bootstrapFetchPolicy(
            urlCount: 3, environment: normalCellular)
        XCTAssertTrue(cellularPolicy.fetchStrategy.isFastFallback)
        XCTAssertEqual(cellularPolicy.remoteRequestPolicy.firstFallbackDelayNanoseconds, 220_000_000)
        XCTAssertEqual(cellularPolicy.remoteRequestPolicy.attempts, 1)
        let wifi = PlaybackEnvironment(
            networkClass: .wifi, isLowPowerModeEnabled: false, isThermallyConstrained: false, thermalPressure: .nominal)
        let wifiPolicy = HLSRemoteByteRangeRequestPolicy.bootstrapFetchPolicy(urlCount: 3, environment: wifi)
        XCTAssertTrue(wifiPolicy.fetchStrategy.isFastFallback)
        XCTAssertEqual(wifiPolicy.remoteRequestPolicy.firstFallbackDelayNanoseconds, 18_000_000)
        let lowPowerCellular = PlaybackEnvironment(
            networkClass: .cellular, isLowPowerModeEnabled: true, isThermallyConstrained: false,
            thermalPressure: .nominal)
        let constrainedPolicy = HLSRemoteByteRangeRequestPolicy.bootstrapFetchPolicy(
            urlCount: 3, environment: lowPowerCellular)
        XCTAssertFalse(constrainedPolicy.fetchStrategy.isFastFallback)
        let lowDataMode = PlaybackEnvironment(
            networkClass: .constrained, isLowPowerModeEnabled: false, isThermallyConstrained: false,
            thermalPressure: .nominal)
        XCTAssertFalse(
            HLSRemoteByteRangeRequestPolicy.bootstrapFetchPolicy(urlCount: 3, environment: lowDataMode).fetchStrategy
                .isFastFallback)
    }
    func testPendingWaiterTimeoutAndRaceReturnPromptlyWithoutBlockingOnSlowExistingTask() async throws {
        let slowForTimeout = Task<String, Error> {
            try await Task.sleep(nanoseconds: 3_000_000_000)
            return "too-late"
        }
        defer { slowForTimeout.cancel() }
        let timeoutStart = CFAbsoluteTimeGetCurrent()
        do {
            _ = try await HLSCachePendingWaiter.value(of: slowForTimeout, timeout: 40_000_000)
            XCTFail("Expected Timeout.timedOut")
        } catch HLSCachePendingWaiter.Timeout.timedOut {
            let timeoutElapsedMs = (CFAbsoluteTimeGetCurrent() - timeoutStart) * 1000
            XCTAssertLessThan(timeoutElapsedMs, 400, "Timeout must detach promptly without waiting for 3s task")
        }
        let slowExisting = Task<String, Error> {
            try await Task.sleep(nanoseconds: 3_000_000_000)
            return "slow"
        }
        defer { slowExisting.cancel() }
        let fastRescue = Task<String, Error> {
            try await Task.sleep(nanoseconds: 25_000_000)
            return "rescued"
        }
        let raceStart = CFAbsoluteTimeGetCurrent()
        let outcome = try await HLSCachePendingWaiter.race(existing: slowExisting, rescue: fastRescue)
        let raceElapsedMs = (CFAbsoluteTimeGetCurrent() - raceStart) * 1000
        XCTAssertEqual(outcome.value, "rescued")
        XCTAssertTrue(outcome.rescued)
        XCTAssertLessThan(raceElapsedMs, 400, "Race must return immediately when rescue wins")
    }
    // MARK: - Top 3: 播放器退出竞态、Holder 释放兜底与相关视频多层压栈上限
    @MainActor func testFinishTransitionRunningBeforeOnDisappearStillStopsPlayer() {
        RelatedVideoSuspendedPlaybackRegistry.shared.reset()
        let (detailVM, engine, _) = makeDetailViewModel(bvid: "BV157ydz5ELt")
        detailVM.libraryStore.setAutoPictureInPictureOnExitEnabled(false)
        // 模拟 transitionCoordinator completion 早于 SwiftUI .onDisappear 触发
        detailVM.markExitingVideoDetailRoute()
        detailVM.finishPlaybackStopAfterNavigationTransition()
        detailVM.stopPlaybackForNavigation()
        XCTAssertEqual(engine.stopCallCount, 1)
        XCTAssertNil(detailVM.stablePlayerViewModel)
    }
    @MainActor func testHolderCleanupStopsAlreadyInvalidatedPlayer() async {
        RelatedVideoSuspendedPlaybackRegistry.shared.reset()
        let (detailVM, engine, player) = makeDetailViewModel(bvid: "BV1Ygy7zvEBj")
        detailVM.libraryStore.setAutoPictureInPictureOnExitEnabled(false)
        // 模拟 .onDisappear 已将页面置为 invalidated 但漏调 finishPlaybackStopAfterNavigationTransition
        detailVM.stopPlaybackForNavigation()
        XCTAssertEqual(engine.stopCallCount, 0)
        let cleanup = VideoDetailViewModelHolderCleanupActions(viewModel: detailVM).makeCleanupPlayback()
        cleanup()
        try? await Task.sleep(nanoseconds: 50_000_000)
        withExtendedLifetime(player) {
            XCTAssertEqual(engine.stopCallCount, 1)
            XCTAssertFalse(engine.hasMedia)
            XCTAssertNil(detailVM.stablePlayerViewModel)
        }
    }

    @MainActor func testPrecreatedVideoDetailRouteStoreClaimsOnceAndDisposesUnclaimedOrSuperseded() async {
        let store = PrecreatedVideoDetailRouteStore()
        var disposedBVIDs: [String] = []

        // 1. Pre-created VM is claimed once by exact routeID; wrong routeID returns nil without disposing.
        let (vmA, _, _) = makeDetailViewModel(bvid: "BV1precreateA")
        let routeA = UUID()
        let wrongRoute = UUID()
        store.store(routeID: routeA, viewModel: vmA, timeoutNanoseconds: 5_000_000_000) { disposedBVIDs.append($0.detail.bvid) }
        XCTAssertTrue(store.hasUnclaimedEntry)
        XCTAssertNil(store.claim(routeID: wrongRoute))
        XCTAssertTrue(disposedBVIDs.isEmpty)
        let claimedA = store.claim(routeID: routeA)
        XCTAssertTrue(claimedA === vmA)
        XCTAssertFalse(store.hasUnclaimedEntry)
        XCTAssertNil(store.claim(routeID: routeA), "Pre-created VM must only be claimed once")
        XCTAssertTrue(disposedBVIDs.isEmpty, "Claimed VM must not be disposed by store")

        // 2. Replacing slot with a newer route immediately disposes the prior unclaimed VM.
        let (vmB, _, _) = makeDetailViewModel(bvid: "BV1precreateB")
        let (vmC, _, _) = makeDetailViewModel(bvid: "BV1precreateC")
        store.store(routeID: UUID(), viewModel: vmB, timeoutNanoseconds: 5_000_000_000) { disposedBVIDs.append($0.detail.bvid) }
        store.store(routeID: UUID(), viewModel: vmC, timeoutNanoseconds: 5_000_000_000) { disposedBVIDs.append($0.detail.bvid) }
        XCTAssertEqual(disposedBVIDs, ["BV1precreateB"])

        // 3. Explicit discard (e.g., cilicili://home or pop) disposes the unclaimed VM immediately.
        store.discardUnclaimed()
        XCTAssertEqual(disposedBVIDs, ["BV1precreateB", "BV1precreateC"])
        XCTAssertFalse(store.hasUnclaimedEntry)

        // 4. Unclaimed timeout disposes VM cleanly without leaks.
        let (vmD, _, _) = makeDetailViewModel(bvid: "BV1precreateD")
        store.store(routeID: UUID(), viewModel: vmD, timeoutNanoseconds: 30_000_000) { disposedBVIDs.append($0.detail.bvid) }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(disposedBVIDs, ["BV1precreateB", "BV1precreateC", "BV1precreateD"])
        XCTAssertFalse(store.hasUnclaimedEntry)
    }
    @MainActor func testDeepRelatedVideoStackEvictsOlderSuspendedPlayerKeepingAtMostOne() {
        RelatedVideoSuspendedPlaybackRegistry.shared.reset()
        defer { RelatedVideoSuspendedPlaybackRegistry.shared.reset() }
        let (vmA, engineA, _) = makeDetailViewModel(bvid: "BV157ydz5ELt")
        let (vmB, engineB, _) = makeDetailViewModel(bvid: "BV1Ygy7zvEBj")
        defer {
            vmA.stopPlaybackForDeallocation()
            vmB.stopPlaybackForDeallocation()
        }
        // A -> B：保留 A 挂起，仅暂停不销毁，确保 1 层返回秒续播
        vmA.markRelatedVideoNavigation()
        vmA.stopPlaybackForNavigation()
        vmA.finishPlaybackStopAfterNavigationTransition()
        XCTAssertEqual(engineA.pauseCallCount, 1)
        XCTAssertEqual(engineA.stopCallCount, 0)
        XCTAssertNotNil(vmA.stablePlayerViewModel)
        // B -> C：保留 B 挂起，自动驱逐更深层的 A，避免栈内堆叠多套 AVPlayer/LocalHLSProxyServer
        vmB.markRelatedVideoNavigation()
        // UIKit completion can precede SwiftUI onDisappear.
        vmB.finishPlaybackStopAfterNavigationTransition()
        vmB.stopPlaybackForNavigation()
        XCTAssertEqual(engineB.pauseCallCount, 1)
        XCTAssertEqual(engineB.stopCallCount, 0)
        XCTAssertNotNil(vmB.stablePlayerViewModel)
        XCTAssertEqual(engineA.stopCallCount, 1)
        XCTAssertNil(vmA.stablePlayerViewModel)
    }
    @MainActor func testDeepRelatedVideoStackKeepsRegistryAcrossCoveredTransitionsAndBack() async {
        RelatedVideoSuspendedPlaybackRegistry.shared.reset()
        defer { RelatedVideoSuspendedPlaybackRegistry.shared.reset() }
        let (a, ea, _) = makeDetailViewModel(bvid: "BV157ydz5ELt")
        let (b, eb, _) = makeDetailViewModel(bvid: "BV1Ygy7zvEBj")
        let (c, ec, _) = makeDetailViewModel(bvid: "BV1J7UXzHEmh")
        defer { a.stopPlaybackForDeallocation(); b.stopPlaybackForDeallocation(); c.stopPlaybackForDeallocation() }
        a.stablePlayerViewModel?.setPlaybackRate(.x20)
        a.markRelatedVideoNavigation(); a.stopPlaybackForNavigation(); a.finishPlaybackStopAfterNavigationTransition()
        b.markRelatedVideoNavigation(); b.stopPlaybackForNavigation(); b.finishPlaybackStopAfterNavigationTransition()
        XCTAssertNil(a.stablePlayerViewModel)
        XCTAssertEqual(ea.stopCallCount, 1)
        XCTAssertEqual(a.evictedNavigationIntent?.rate, .x20)
        XCTAssertNil(a.selectedPlayVariant)
        XCTAssertNil(a.currentPlayURLData)
        c.markRelatedVideoNavigation(); c.stopPlaybackForNavigation(); c.finishPlaybackStopAfterNavigationTransition()
        XCTAssertNil(b.stablePlayerViewModel)
        XCTAssertEqual(eb.stopCallCount, 1)
        XCTAssertNotNil(c.stablePlayerViewModel); XCTAssertEqual(ec.stopCallCount, 0)
        // D -> C: retain the exact C player, don't destroy it on visual return.
        await c.resumePlaybackAfterCoveredNavigationIfNeeded()
        XCTAssertNotNil(c.stablePlayerViewModel); XCTAssertEqual(ec.stopCallCount, 0)
        XCTAssertFalse(c.isAwaitingRelatedVideoReturnPlayback)
        // A cancelled exit is not committed; actual subsequent exit stops C.
        c.markExitingVideoDetailRoute(); c.clearExitingVideoDetailRoute()
        XCTAssertNotNil(c.stablePlayerViewModel); XCTAssertEqual(ec.stopCallCount, 0)
        c.libraryStore.setAutoPictureInPictureOnExitEnabled(false)
        c.markExitingVideoDetailRoute(); c.stopPlaybackForNavigation(); c.finishPlaybackStopAfterNavigationTransition()
        XCTAssertNil(c.stablePlayerViewModel); XCTAssertEqual(ec.stopCallCount, 1)
    }

    @MainActor func testEvictedRelatedPageWithoutPlayerStillRetainsLogicalIntent() {
        let (vm, _, _) = makeDetailViewModel(bvid: "BV157ydz5ELt")
        RelatedVideoSuspendedPlaybackRegistry.shared.reset()
        defer { vm.stopPlaybackForDeallocation(); RelatedVideoSuspendedPlaybackRegistry.shared.reset() }
        vm.stopAndClearStablePlayer()
        vm.markRelatedVideoNavigation()
        vm.pendingNavigationResumeTime = 18
        vm.evictSuspendedPlayerForDeepNavigationStack()
        XCTAssertEqual(vm.evictedNavigationIntent?.bvid, vm.detail.bvid)
        XCTAssertEqual(vm.evictedNavigationIntent?.cid, vm.selectedCID)
        XCTAssertNil(vm.evictedNavigationIntent?.rate)
        let originalScope = vm.evictedNavigationIntent?.scope
        vm.evictSuspendedPlayerForDeepNavigationStack()
        XCTAssertEqual(vm.evictedNavigationIntent?.scope, originalScope)
        XCTAssertEqual(vm.pendingNavigationResumeTime, 18)
    }

    @MainActor func testActuallyRemovedCoveredPageDoesNotKeepSuspendedSlot() {
        let (vm, engine, _) = makeDetailViewModel(bvid: "BV157ydz5ELt")
        RelatedVideoSuspendedPlaybackRegistry.shared.reset()
        defer { vm.stopPlaybackForDeallocation(); RelatedVideoSuspendedPlaybackRegistry.shared.reset() }
        vm.markRelatedVideoNavigation(); vm.stopPlaybackForNavigation()
        vm.finishPlaybackStopAfterNavigationTransition()
        XCTAssertNotNil(vm.stablePlayerViewModel); XCTAssertEqual(engine.stopCallCount, 0)
        vm.markExitingVideoDetailRoute(); vm.finishPlaybackStopAfterNavigationTransition()
        XCTAssertNil(vm.stablePlayerViewModel); XCTAssertEqual(engine.stopCallCount, 1)
    }

    func testInteractiveEdgeSwipeBackVisibilityPolicyBlocksWhileTransitionCoordinatorActive() {
        // Mid-interactive-pop: UIKit already places B as topViewController and sets isViewActive = true,
        // but transitionCoordinator / nav.transitionCoordinator is non-nil. Must NOT report visible for return!
        XCTAssertFalse(
            VideoDetailRouteVisibilityPolicy.isRouteVisibleForPlaybackReturn(
                isViewActive: true,
                hasWindow: true,
                hasTransitionCoordinator: true,
                hasNavigationTransitionCoordinator: false,
                hasNavigationController: true,
                isTopViewController: true,
                isMovingFromParent: false,
                isBeingDismissed: false,
                isRemovedOrLeavingNavigationHierarchy: false))
        XCTAssertFalse(
            VideoDetailRouteVisibilityPolicy.isRouteVisibleForPlaybackReturn(
                isViewActive: true,
                hasWindow: true,
                hasTransitionCoordinator: false,
                hasNavigationTransitionCoordinator: true,
                hasNavigationController: true,
                isTopViewController: true,
                isMovingFromParent: false,
                isBeingDismissed: false,
                isRemovedOrLeavingNavigationHierarchy: false))
        // Once transition completes (both transition coordinators are nil), top route B is visible for return.
        XCTAssertTrue(
            VideoDetailRouteVisibilityPolicy.isRouteVisibleForPlaybackReturn(
                isViewActive: true,
                hasWindow: true,
                hasTransitionCoordinator: false,
                hasNavigationTransitionCoordinator: false,
                hasNavigationController: true,
                isTopViewController: true,
                isMovingFromParent: false,
                isBeingDismissed: false,
                isRemovedOrLeavingNavigationHierarchy: false))
        // Standalone/modal host without UINavigationController remains visible when active and not dismissing.
        XCTAssertTrue(
            VideoDetailRouteVisibilityPolicy.isRouteVisibleForPlaybackReturn(
                isViewActive: true,
                hasWindow: true,
                hasTransitionCoordinator: false,
                hasNavigationTransitionCoordinator: false,
                hasNavigationController: false,
                isTopViewController: nil,
                isMovingFromParent: false,
                isBeingDismissed: false,
                isRemovedOrLeavingNavigationHierarchy: false))
    }

    @MainActor func testInteractivePopBackBlocksPrematureReturnPreservesCancelledTopAndHandsOffCleanly() async {
        RelatedVideoSuspendedPlaybackRegistry.shared.reset()
        defer { RelatedVideoSuspendedPlaybackRegistry.shared.reset() }
        let (vmB, engineB, playerB) = makeDetailViewModel(bvid: "BV157ydz5ELt")
        let (vmC, engineC, playerC) = makeDetailViewModel(bvid: "BV1Ygy7zvEBj")
        defer {
            vmB.stopPlaybackForDeallocation()
            vmC.stopPlaybackForDeallocation()
        }
        vmB.libraryStore.setAutoPictureInPictureOnExitEnabled(false)
        vmC.libraryStore.setAutoPictureInPictureOnExitEnabled(false)

        var isInteractiveTransitionActive = false
        var topRouteIsB = false
        vmB.isRouteVisibleForPlaybackReturn = {
            VideoDetailRouteVisibilityPolicy.isRouteVisibleForPlaybackReturn(
                isViewActive: topRouteIsB,
                hasWindow: true,
                hasTransitionCoordinator: isInteractiveTransitionActive,
                hasNavigationTransitionCoordinator: isInteractiveTransitionActive,
                hasNavigationController: true,
                isTopViewController: topRouteIsB,
                isMovingFromParent: false,
                isBeingDismissed: false,
                isRemovedOrLeavingNavigationHierarchy: false)
        }

        // B -> C: suspend B, activate C.
        ActivePlaybackCoordinator.shared.activate(playerB)
        vmB.markRelatedVideoNavigation()
        vmB.stopPlaybackForNavigation()
        vmB.finishPlaybackStopAfterNavigationTransition()
        ActivePlaybackCoordinator.shared.activate(playerC)
        XCTAssertTrue(ActivePlaybackCoordinator.shared.isActive(playerC))
        XCTAssertEqual(engineB.stopCallCount, 0)
        XCTAssertTrue(vmB.isPlaybackInvalidatedForNavigation)
        XCTAssertTrue(vmB.isAwaitingRelatedVideoReturnPlayback)

        // (a) Interactive edge-swipe starts: UIKit sets topViewController = B while transitionCoordinator != nil.
        isInteractiveTransitionActive = true
        topRouteIsB = true
        vmC.markExitingVideoDetailRoute()
        await vmB.resumePlaybackAfterCoveredNavigationIfNeeded()
        // B must NOT hijack playback or consume its pending return flags mid-swipe; C remains active!
        XCTAssertTrue(vmB.isPlaybackInvalidatedForNavigation)
        XCTAssertTrue(vmB.isAwaitingRelatedVideoReturnPlayback)
        XCTAssertTrue(ActivePlaybackCoordinator.shared.isActive(playerC))
        XCTAssertFalse(ActivePlaybackCoordinator.shared.isActive(playerB))

        // (b) Cancelled interactive pop: C clears exiting flag and keeps playing smoothly.
        isInteractiveTransitionActive = false
        topRouteIsB = false
        vmC.clearExitingVideoDetailRoute()
        XCTAssertNotNil(vmC.stablePlayerViewModel)
        XCTAssertEqual(engineC.stopCallCount, 0)
        XCTAssertTrue(ActivePlaybackCoordinator.shared.isActive(playerC))

        // (c) Committed pop: C tears down synchronously in transition completion BEFORE B's viewDidAppear resume.
        isInteractiveTransitionActive = true
        topRouteIsB = true
        vmC.markExitingVideoDetailRoute()
        vmC.stopPlaybackForNavigation()
        vmC.finishPlaybackStopAfterNavigationTransition()
        XCTAssertEqual(engineC.stopCallCount, 1)
        XCTAssertNil(vmC.stablePlayerViewModel)

        // Transition finishes: B's viewDidAppear runs with transitionCoordinator == nil and cleanly resumes.
        isInteractiveTransitionActive = false
        await vmB.resumePlaybackAfterCoveredNavigationIfNeeded()
        XCTAssertFalse(vmB.isPlaybackInvalidatedForNavigation)
        XCTAssertFalse(vmB.isAwaitingRelatedVideoReturnPlayback)
        XCTAssertNotNil(vmB.stablePlayerViewModel)
        XCTAssertEqual(engineB.stopCallCount, 0)
        XCTAssertTrue(ActivePlaybackCoordinator.shared.isActive(playerB))

        // Defense in depth: a late/redundant stop on already-popped playerC must never deactivate newly active playerB.
        playerC.stop()
        XCTAssertTrue(ActivePlaybackCoordinator.shared.isActive(playerB))
    }
    @MainActor private func makeDetailViewModel(bvid: String) -> (
        VideoDetailViewModel, PlayerLifecycleEngineSpy, PlayerStateViewModel
    ) {
        let suiteName = "Top3OptimizationsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let sessionStore = SessionStore(
            keychain: KeychainStore.inMemory(service: "cc.bili.tests.top3.\(UUID().uuidString)"))
        let libraryStore = LibraryStore(userDefaults: defaults)
        let api = BiliAPIClient(
            session: URLSession(configuration: .ephemeral), sessionStore: sessionStore, libraryStore: libraryStore,
            homeRecommendDiagnosticsStore: .shared)
        let seed = VideoItem(
            bvid: bvid, aid: 117_668_514_367_970, title: "测试视频 \(bvid)", pic: nil, desc: nil, duration: 300,
            pubdate: nil, owner: nil, stat: nil, cid: 43_549_525_172, pages: nil, dimension: nil)
        let detailVM = VideoDetailViewModel(
            seedVideo: seed, api: api, libraryStore: libraryStore, sessionStore: sessionStore,
            sponsorBlockService: SponsorBlockService(session: URLSession(configuration: .ephemeral)))
        let engine = PlayerLifecycleEngineSpy(isPlaying: true)
        let player = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/\(bvid).m4s"), audioURL: nil, title: seed.title,
            referer: "https://www.bilibili.com/video/\(bvid)", engine: engine)
        detailVM.stablePlayerViewModel = player
        return (detailVM, engine, player)
    }
}
