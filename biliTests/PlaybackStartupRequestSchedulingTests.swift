import Foundation
import os
import XCTest

@testable import bili

final class PlaybackStartupRequestSchedulingTests: XCTestCase {
    func testExplicitRawReservationPreservesActualOwnerUntilVerifiedAndRetiresUnclaimedTransport() throws {
        let bvid="BV1xx411c7mD",cid=342
        let pages=[VideoPage(cid:341,page:1,part:nil,duration:nil,dimension:nil),
            VideoPage(cid:cid,page:2,part:nil,duration:nil,dimension:nil)]
        let link=BiliPlaybackLinkAdmission(bvid:bvid,aid:123,page:2,cid:cid)
        let part=try XCTUnwrap(link.overlapCandidate)
        let scope=SharedForegroundLinkScope(accountMID:17,credentialVersion:9,networkGeneration:5,configured:.app,requestedQuality:112)
        let wrong=SharedForegroundLinkScope(accountMID:17,credentialVersion:9,networkGeneration:6,configured:.app,requestedQuality:112)
        typealias Reservation=SharedExplicitLinkRawReservation<SharedForegroundLinkScope,UUID>
        func reservation() throws->Reservation {try XCTUnwrap(.init(part:part,scope:scope,intentAt:100))}
        let accepted=try reservation(), handle=UUID()
        let cancels=OSAllocatedUnfairLock(initialState:0)
        XCTAssertFalse(accepted.permitsProducer(ownerID:accepted.ownerID,now:101))
        XCTAssertTrue(accepted.attach(handle,cancel:{cancels.withLock{$0+=1}}))
        XCTAssertTrue(accepted.permitsProducer(ownerID:accepted.ownerID,now:101))
        XCTAssertFalse(accepted.permitsProducer(ownerID:UUID(),now:101))
        XCTAssertFalse(accepted.permitsProducer(ownerID:accepted.ownerID,now:20_000_000_101))
        XCTAssertTrue(accepted.verify(admission:link,authoritativeBVID:bvid,authoritativeAID:123,
            defaultCID:341,pages:pages,currentScope:scope,now:120))
        let adopted=try XCTUnwrap(accepted.take(ownerID:accepted.ownerID,bvid:bvid,cid:cid,currentScope:scope,now:130))
        XCTAssertEqual(adopted.handle,handle)
        XCTAssertEqual(adopted.ownerID,accepted.ownerID)
        XCTAssertEqual(adopted.intentAt,100)
        XCTAssertEqual(adopted.verifiedAt,120)
        accepted.retire()
        XCTAssertTrue(accepted.permitsProducer(ownerID:accepted.ownerID,now:130))
        XCTAssertEqual(cancels.withLock{$0},0,"Old route retirement after real transfer does not cancel new owner.")
        XCTAssertNil(accepted.take(ownerID:accepted.ownerID,bvid:bvid,cid:cid,currentScope:scope,now:130))

        for arm in ["unverified","owner","scope","expiry"] {
            let r=try reservation(), retired=OSAllocatedUnfairLock(initialState:0)
            XCTAssertTrue(r.attach(handle,cancel:{retired.withLock{$0+=1}}))
            if arm != "unverified" {
                XCTAssertTrue(r.verify(admission:link,authoritativeBVID:bvid,authoritativeAID:123,
                    defaultCID:341,pages:pages,currentScope:scope,now:120))
            }
            XCTAssertNil(r.take(ownerID:arm=="owner" ? UUID():r.ownerID,bvid:bvid,cid:cid,
                currentScope:arm=="scope" ? wrong:scope,now:arm=="expiry" ? 20_000_000_101:130))
            r.retire()
            XCTAssertEqual(retired.withLock{$0},1)
        }
        let late=try reservation(), lateCancel=OSAllocatedUnfairLock(initialState:0)
        late.retire()
        XCTAssertFalse(late.attach(handle,cancel:{lateCancel.withLock{$0+=1}}))
        XCTAssertEqual(lateCancel.withLock{$0},1)
        XCTAssertFalse(late.verify(admission:link,authoritativeBVID:bvid,authoritativeAID:123,
            defaultCID:341,pages:pages,currentScope:scope,now:120))
    }

    func testSharedVerifiedExplicitPartClaimRejectsWrongQualityExpiryAndReplay() throws {
        let bvid="BV1xx411c7mD",cid=342
        let pages=[VideoPage(cid:341,page:1,part:nil,duration:nil,dimension:nil),
            VideoPage(cid:cid,page:2,part:nil,duration:nil,dimension:nil)]
        let admission=BiliPlaybackLinkAdmission(bvid:bvid,aid:123,page:2,cid:cid)
        let scope=SharedForegroundLinkScope(accountMID:17,credentialVersion:9,networkGeneration:5,configured:.app,requestedQuality:112)
        let otherQuality=SharedForegroundLinkScope(accountMID:17,credentialVersion:9,networkGeneration:5,configured:.app,requestedQuality:80)
        func claim(_ part:BiliPlaybackLinkAdmission,
            _ captured:SharedForegroundLinkScope,_ current:SharedForegroundLinkScope)
            -> SharedVerifiedLinkPartClaim<SharedForegroundLinkScope>? {
            .verified(admission:part,authoritativeBVID:bvid,authoritativeAID:123,defaultCID:341,pages:pages,
                capturedScope:captured,currentScope:current,now:100)
        }
        XCTAssertNil(claim(admission,scope,otherQuality))
        XCTAssertNil(claim(.init(bvid:bvid,aid:123,page:1,cid:cid),scope,scope))
        let accepted=try XCTUnwrap(claim(admission,scope,scope))
        XCTAssertTrue(accepted.take(bvid:bvid,cid:cid,currentScope:scope,now:120))
        XCTAssertFalse(accepted.take(bvid:bvid,cid:cid,currentScope:scope,now:120))
        for (part,current,time) in [(341,scope,UInt64(120)),(cid,otherQuality,120),(cid,scope,20_000_000_101)] {
            let rejected=try XCTUnwrap(claim(admission,scope,scope))
            XCTAssertFalse(rejected.take(bvid:bvid,cid:part,currentScope:current,now:time))
            XCTAssertFalse(rejected.take(bvid:bvid,cid:cid,currentScope:scope,now:120))
        }
    }

    func testValidatedForegroundLinkOneShotColdReadyPendingAndSuperseded() throws {
        let bvid = "BV1xx411c7mD", cid = 342
        let scope = SharedForegroundLinkScope(accountMID: 17, credentialVersion: 9,
            networkGeneration: 5, configured: .app, requestedQuality:112)
        let admission = BiliPlaybackLinkAdmission(bvid:bvid,aid:nil,page:2,cid:cid)
        let pages = [VideoPage(cid:341,page:1,part:nil,duration:nil,dimension:nil),
                     VideoPage(cid:cid,page:2,part:nil,duration:nil,dimension:nil)]
        let owner = UUID(), replacement = UUID(), transportOwnerID = UUID()
        let origin = try XCTUnwrap(MPVExhaustedAudioLaneRecovery.OriginScope(bvid:bvid,cid:cid,
            accountMID:17,credentialVersion:9,networkGeneration:5,configured:.app,authenticated:true))
        let proof = MPVExhaustedAudioLaneRecovery.ForegroundTransportOwnerProof(ownerID:transportOwnerID,startedAt:111)
        let response = MPVExhaustedAudioLaneRecovery.ResponseOrigin(scope:origin,profile:.piliPlusWBI,
            requestStartedAt:110,foregroundTransportOwner:proof)
        func receipt() throws -> SharedForegroundLinkReceipt {
            try XCTUnwrap(.verified(admission:admission,authoritativeBVID:bvid,authoritativeAID:nil,
                defaultCID:341,pages:pages,capturedScope:scope,currentScope:scope,now:100))
        }
        let qualityChange = try receipt()
        qualityChange.bind(owner:owner,loadID:1,bvid:bvid,cid:cid,entry:.manualPage)
        XCTAssertNil(qualityChange.take(owner:owner,loadID:1,bvid:bvid,cid:cid,entry:.manualPage,
            cacheMiss:true,foreground:true,currentScope:scope,requestedQuality:80,
            transportOwnerID:transportOwnerID,response:response,now:120))
        XCTAssertNil(qualityChange.take(owner:owner,loadID:1,bvid:bvid,cid:cid,entry:.manualPage,
            cacheMiss:true,foreground:true,currentScope:scope,requestedQuality:112,
            transportOwnerID:transportOwnerID,response:response,now:120))
        let cold = try receipt()
        cold.bind(owner:owner,loadID:1,bvid:bvid,cid:cid,entry:.manualPage)
        let grant = try XCTUnwrap(cold.take(owner:owner,loadID:1,bvid:bvid,cid:cid,entry:.manualPage,
            cacheMiss:true,foreground:true,currentScope:scope,requestedQuality:112,transportOwnerID:transportOwnerID,response:response,now:120))
        XCTAssertTrue(grant.permits(bvid:bvid,cid:cid,now:121))
        XCTAssertFalse(grant.permits(bvid:bvid,cid:341,now:121))
        XCTAssertNil(cold.take(owner:owner,loadID:1,bvid:bvid,cid:cid,entry:.manualPage,
            cacheMiss:true,foreground:true,currentScope:scope,requestedQuality:112,transportOwnerID:transportOwnerID,response:response,now:120))
        let auth = SharedForegroundAudioAuthorization(securityOwner:{ true },
            startupAdmission:{ grant.permits(bvid:bvid,cid:cid,now:121) })
        XCTAssertTrue(auth.permitsRawFallback())
        XCTAssertTrue(auth.permitsLocalStartup())
        grant.retire()
        XCTAssertFalse(grant.permits(bvid:bvid,cid:cid,now:121))
        XCTAssertFalse(auth.permitsLocalStartup())
        XCTAssertTrue(auth.permitsRawFallback(), "Retired optimization must not retire signed media ownership")
        let denied = SharedForegroundAudioAuthorization(securityOwner:{ false },startupAdmission:{ true })
        XCTAssertFalse(denied.permitsRawFallback())
        XCTAssertFalse(denied.permitsLocalStartup())
        for foreground in [true,false] {
            let cached = try receipt()
            cached.bind(owner:owner,loadID:1,bvid:bvid,cid:cid,entry:.manualPage)
            XCTAssertNil(cached.take(owner:owner,loadID:1,bvid:bvid,cid:cid,entry:.manualPage,
                cacheMiss:false,foreground:foreground,currentScope:scope,requestedQuality:112,transportOwnerID:transportOwnerID,response:response,now:120))
            XCTAssertNil(cached.take(owner:owner,loadID:1,bvid:bvid,cid:cid,entry:.manualPage,
                cacheMiss:true,foreground:true,currentScope:scope,requestedQuality:112,transportOwnerID:transportOwnerID,response:response,now:120))
        }
        let superseded = try receipt()
        superseded.bind(owner:owner,loadID:1,bvid:bvid,cid:cid,entry:.manualPage)
        superseded.bind(owner:replacement,loadID:2,bvid:bvid,cid:cid,entry:.manualPage)
        XCTAssertNil(superseded.take(owner:owner,loadID:1,bvid:bvid,cid:cid,entry:.manualPage,
            cacheMiss:true,foreground:true,currentScope:scope,requestedQuality:112,transportOwnerID:transportOwnerID,response:response,now:120))
        XCTAssertNil(superseded.take(owner:replacement,loadID:2,bvid:bvid,cid:cid,entry:.manualPage,
            cacheMiss:true,foreground:true,currentScope:scope,requestedQuality:112,transportOwnerID:transportOwnerID,response:response,now:120))
        let duplicate = [pages[0], pages[1], pages[1]]
        XCTAssertNil(SharedForegroundLinkReceipt.verified(admission:admission,authoritativeBVID:bvid,authoritativeAID:nil,
            defaultCID:341,pages:duplicate,capturedScope:scope,currentScope:scope,now:100))
        XCTAssertNil(SharedForegroundLinkReceipt.verified(admission:admission,authoritativeBVID:"BV1HkUUzUEdf",authoritativeAID:nil,
            defaultCID:341,pages:pages,capturedScope:scope,currentScope:scope,now:100))
        let wrongScope = SharedForegroundLinkScope(accountMID:17,credentialVersion:9,networkGeneration:6,configured:.app,requestedQuality:112)
        XCTAssertNil(SharedForegroundLinkReceipt.verified(admission:admission,authoritativeBVID:bvid,authoritativeAID:nil,
            defaultCID:341,pages:pages,capturedScope:scope,currentScope:wrongScope,now:100))
        for rejected in [
            MPVExhaustedAudioLaneRecovery.ResponseOrigin(scope:origin,profile:.legacy(.app),
                requestStartedAt:110,foregroundTransportOwner:proof),
            // Caller timestamps are not authority; a joined speculative or cached
            // response has either no proof or another owner's proof.
            .init(scope:origin,profile:.piliPlusWBI,requestStartedAt:110,transportUncoalesced:true),
            .init(scope:origin,profile:.piliPlusWBI,requestStartedAt:110,
                foregroundTransportOwner:.init(ownerID:UUID(),startedAt:111)),
            .init(scope:origin,profile:.piliPlusWBI,requestStartedAt:110,
                foregroundTransportOwner:.init(ownerID:transportOwnerID,startedAt:99))
        ] {
            let fresh = try receipt()
            fresh.bind(owner:owner,loadID:1,bvid:bvid,cid:cid,entry:.manualPage)
            XCTAssertNil(fresh.take(owner:owner,loadID:1,bvid:bvid,cid:cid,entry:.manualPage,
                cacheMiss:true,foreground:true,currentScope:scope,requestedQuality:112,transportOwnerID:transportOwnerID,response:rejected,now:120))
        }
        let absent = try receipt()
        absent.bind(owner:owner,loadID:1,bvid:bvid,cid:cid,entry:.manualPage)
        XCTAssertNil(absent.take(owner:owner,loadID:1,bvid:bvid,cid:cid,entry:.manualPage,
            cacheMiss:true,foreground:true,currentScope:scope,requestedQuality:112,transportOwnerID:nil,response:response,now:120))
        let expired = try receipt()
        expired.bind(owner:owner,loadID:1,bvid:bvid,cid:cid,entry:.manualPage)
        XCTAssertNil(expired.take(owner:owner,loadID:1,bvid:bvid,cid:cid,entry:.manualPage,
            cacheMiss:true,foreground:true,currentScope:scope,requestedQuality:112,transportOwnerID:transportOwnerID,response:response,now:20_000_000_101))
    }

    @MainActor func testExpectedPlayURLCancellationDoesNotBecomeAPlaybackFailure() {
        XCTAssertTrue(VideoDetailViewModel.isExpectedPlayURLCancellation(CancellationError()))
        XCTAssertTrue(VideoDetailViewModel.isExpectedPlayURLCancellation(URLError(.cancelled)))
        XCTAssertTrue(
            VideoDetailViewModel.isExpectedPlayURLCancellation(
                NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)))
        XCTAssertFalse(VideoDetailViewModel.isExpectedPlayURLCancellation(URLError(.timedOut)))
    }
    @MainActor func testSchedulerRacesUntilAStartSourceHasEnoughAcceptedSamples() async {
        let scheduler = StartupPlayURLRoutePerformanceStore(
            sampleLimit: 4, minimumAcceptedSamples: 3, minimumMedianAdvantageMilliseconds: 35)
        await scheduler.record(route: .webpage, networkClass: .wifi, elapsedMilliseconds: 260, accepted: true)
        await scheduler.record(route: .wbi, networkClass: .wifi, elapsedMilliseconds: 100, accepted: true)
        let decision = await scheduler.decision(networkClass: .wifi, wbiAvailable: true)
        XCTAssertFalse(decision.usesStaggeredFallback)
    }
    @MainActor func testSchedulerStaggersTheSlowerSourceAfterLearning() async {
        let scheduler = StartupPlayURLRoutePerformanceStore(
            sampleLimit: 4, minimumAcceptedSamples: 3, minimumMedianAdvantageMilliseconds: 35)
        for elapsedMilliseconds in [280, 300, 290] {
            await scheduler.record(
                route: .webpage, networkClass: .wifi, elapsedMilliseconds: elapsedMilliseconds, accepted: true)
        }
        for elapsedMilliseconds in [110, 120, 105] {
            await scheduler.record(
                route: .wbi, networkClass: .wifi, elapsedMilliseconds: elapsedMilliseconds, accepted: true)
        }
        let decision = await scheduler.decision(networkClass: .wifi, wbiAvailable: true)
        XCTAssertTrue(decision.usesStaggeredFallback)
        XCTAssertEqual(decision.primaryRoute, .wbi)
        XCTAssertEqual(decision.fallbackRoute, .webpage)
    }
    @MainActor func testSchedulerUsesAProvenWinnerBeforeTheFallbackHasSamples() async {
        let scheduler = StartupPlayURLRoutePerformanceStore(
            sampleLimit: 4, minimumAcceptedSamples: 3, minimumMedianAdvantageMilliseconds: 35)
        for elapsedMilliseconds in [110, 120, 105] {
            await scheduler.record(
                route: .wbi, networkClass: .wifi, elapsedMilliseconds: elapsedMilliseconds, accepted: true)
        }
        let decision = await scheduler.decision(networkClass: .wifi, wbiAvailable: true)
        XCTAssertTrue(decision.usesStaggeredFallback)
        XCTAssertEqual(decision.primaryRoute, .wbi)
        XCTAssertEqual(decision.fallbackRoute, .webpage)
    }
    @MainActor func testSchedulerUsesFullRaceWhenWBIIsUnavailable() async {
        let scheduler = StartupPlayURLRoutePerformanceStore(
            minimumAcceptedSamples: 1, minimumMedianAdvantageMilliseconds: 0)
        await scheduler.record(route: .webpage, networkClass: .wifi, elapsedMilliseconds: 300, accepted: true)
        await scheduler.record(route: .wbi, networkClass: .wifi, elapsedMilliseconds: 100, accepted: true)
        let decision = await scheduler.decision(networkClass: .wifi, wbiAvailable: false)
        XCTAssertFalse(decision.usesStaggeredFallback)
    }
    @MainActor func testSchedulerDiagnosticDescribesTheStaggeredRouteOrder() {
        let decision = StartupPlayURLSchedulingDecision(primaryRoute: .wbi, fallbackRoute: .webpage)
        XCTAssertEqual(
            decision.diagnosticMessage,
            "startupScheduler=adaptive mode=staggered primary=wbi fallback=webpage delay=180ms")
    }
    @MainActor func testPiliPlusDefersWebpageFallbackUntilWBIFailure() {
        let decision = StartupPlayURLSchedulingDecision(primaryRoute: .wbi, fallbackRoute: .webpage)
        XCTAssertTrue(decision.defersWebpageFallbackUntilWBIFailure(piliPlusStyleEnabled: true))
        XCTAssertEqual(
            decision.diagnosticMessage(piliPlusStyleEnabled: true),
            "startupScheduler=adaptive mode=hedged primary=wbi fallback=webpage delay=280ms start=delayed cancel=promptWaiter+underlying"
        )
        XCTAssertEqual(PiliPlusStylePlayURLSelectionExperiment.webpageHedgeDelayNanoseconds, 280_000_000)
    }
    @MainActor func testRoutingPlanReleasesWebpageOnlyAfterWBIFailure() {
        let plan = StartupPlayURLRoutingPlan(
            schedulingDecision: StartupPlayURLSchedulingDecision(primaryRoute: .wbi, fallbackRoute: .webpage),
            shouldRaceWBI: true, piliPlusStyleEnabled: true)
        XCTAssertTrue(plan.startsWebpageHedge)
        XCTAssertEqual(plan.deferredFallbackRoute(forUnacceptableResultFrom: .wbi), .webpage)
        XCTAssertNil(plan.deferredFallbackRoute(forUnacceptableResultFrom: .webpage))
    }
    @MainActor func testWebpageOnlyRoutingPlanDoesNotStartWBIOrHedge() {
        let plan = StartupPlayURLRoutingPlan(
            schedulingDecision: .race, shouldRaceWBI: false, piliPlusStyleEnabled: true)
        XCTAssertFalse(plan.shouldRaceWBI)
        XCTAssertFalse(plan.startsWebpageHedge)
        XCTAssertNil(plan.deferredFallbackRoute(forUnacceptableResultFrom: .wbi))
    }
    @MainActor func testPiliPlusUsesWBIFirstWhileSchedulerIsStillLearning() {
        let decision = StartupPlayURLSchedulingDecision.race.preferringWBIForPiliPlus(
            piliPlusStyleEnabled: true, wbiAvailable: true)
        XCTAssertEqual(decision.primaryRoute, .wbi)
        XCTAssertEqual(decision.fallbackRoute, .webpage)
        XCTAssertTrue(decision.defersWebpageFallbackUntilWBIFailure(piliPlusStyleEnabled: true))
    }
    @MainActor func testPiliPlusOverridesLearnedWebpagePreference() {
        let decision = StartupPlayURLSchedulingDecision(primaryRoute: .webpage, fallbackRoute: .wbi)
            .preferringWBIForPiliPlus(piliPlusStyleEnabled: true, wbiAvailable: true)
        XCTAssertEqual(decision.primaryRoute, .wbi)
        XCTAssertEqual(decision.fallbackRoute, .webpage)
        XCTAssertTrue(decision.defersWebpageFallbackUntilWBIFailure(piliPlusStyleEnabled: true))
    }
    @MainActor func testPiliPlusKeepsFullRaceWhenWBIIsUnavailable() {
        let decision = StartupPlayURLSchedulingDecision.race.preferringWBIForPiliPlus(
            piliPlusStyleEnabled: true, wbiAvailable: false)
        XCTAssertFalse(decision.usesStaggeredFallback)
    }
    @MainActor func testNonPiliPlusAndWebpagePrimaryKeepStaggeredFallback() {
        let wbiPrimary = StartupPlayURLSchedulingDecision(primaryRoute: .wbi, fallbackRoute: .webpage)
        let webpagePrimary = StartupPlayURLSchedulingDecision(primaryRoute: .webpage, fallbackRoute: .wbi)
        XCTAssertFalse(wbiPrimary.defersWebpageFallbackUntilWBIFailure(piliPlusStyleEnabled: false))
        XCTAssertFalse(webpagePrimary.defersWebpageFallbackUntilWBIFailure(piliPlusStyleEnabled: true))
        XCTAssertEqual(webpagePrimary.diagnosticMessage(piliPlusStyleEnabled: true), webpagePrimary.diagnosticMessage)
    }
    @MainActor func testPerformanceCopyKeepsStartupSchedulerMessage() {
        var session = PlayerPerformanceSession(id: "BVstartupScheduler")
        session.startupSchedulerMessage = "startupScheduler=adaptive mode=race learning"
        let copy = PlayerPerformanceCopyTextFormatter.performanceCopyText(
            metricsID: session.metricsID, session: session)
        XCTAssertTrue(copy.contains("startupScheduler:\n  startupScheduler=adaptive mode=race learning"))
    }
    @MainActor func testStartupSchedulerRetainsEnoughMessagesForWBIRecoveryDiagnostics() {
        XCTAssertGreaterThanOrEqual(PlayerPerformanceStore.startupSchedulerDiagnosticPartLimit, 8)
    }
    @MainActor func testFallbackTrackerKeepsTheTerminalStatus() async {
        let cancelledBeforeStart = StartupPlayURLFallbackTracker()
        await cancelledBeforeStart.markCancelledBeforeStart()
        await cancelledBeforeStart.markStarted()
        let cancelledStatus = await cancelledBeforeStart.currentStatus()
        XCTAssertEqual(cancelledStatus, .cancelledBeforeStart)
        let started = StartupPlayURLFallbackTracker()
        await started.markStarted()
        await started.markCancelledBeforeStart()
        let startedStatus = await started.currentStatus()
        XCTAssertEqual(startedStatus, .started)
    }
    @MainActor func testDeferredFallbackTracksSuccessAndWBIFailureSeparately() async {
        let notNeeded = StartupPlayURLFallbackTracker(initialStatus: .deferred)
        await notNeeded.markNotNeeded()
        await notNeeded.markStartedAfterWBIFailure()
        let notNeededStatus = await notNeeded.currentStatus()
        XCTAssertEqual(notNeededStatus, .notNeeded)
        let started = StartupPlayURLFallbackTracker(initialStatus: .deferred)
        await started.markStartedAfterWBIFailure()
        await started.markNotNeeded()
        let startedStatus = await started.currentStatus()
        XCTAssertEqual(startedStatus, .startedAfterWBIFailure)
    }
    @MainActor func testExpiredRequestLeaseRejectsLateSchedulerFeedback() async {
        let scheduler = StartupPlayURLRoutePerformanceStore(
            minimumAcceptedSamples: 1, minimumMedianAdvantageMilliseconds: 0)
        let requestLease = StartupPlayURLRequestLease()
        requestLease.invalidate()
        let recorded = await scheduler.record(
            route: .wbi, networkClass: .wifi, elapsedMilliseconds: 18_437, accepted: true, requestLease: requestLease)
        let decision = await scheduler.decision(networkClass: .wifi, wbiAvailable: true)
        XCTAssertFalse(recorded)
        XCTAssertFalse(StartupPlayURLFeedbackEligibility.allows(requestLease))
        XCTAssertFalse(decision.usesStaggeredFallback)
    }
    @MainActor func testPreloadRequestsDoNotRecordSchedulerFeedback() {
        XCTAssertTrue(StartupPlayURLRequestSource.foreground.recordsSchedulerFeedback)
        XCTAssertFalse(StartupPlayURLRequestSource.preload.recordsSchedulerFeedback)
    }
    @MainActor func testSharedTaskWaiterCancelsWithoutCancellingUnderlyingRequest() async throws {
        let underlying = Task<Int, Error> {
            try await Task.sleep(for: .milliseconds(80))
            return 42
        }
        let waiter = Task<Int, Error> { try await BiliAPIClient.awaitSharedTask(underlying) }
        waiter.cancel()
        do {
            _ = try await waiter.value
            XCTFail("Cancelled waiter should throw")
        } catch is CancellationError {
            // Expected: cancellation belongs to this waiter, not the shared request.
        }
        let underlyingValue = try await underlying.value
        XCTAssertEqual(underlyingValue, 42)
    }
    @MainActor func testWBIHealthRequiresTwoFailuresBeforeSuppression() async {
        let health = StartupWBIHealthStore(failureThreshold: 2, failureWindow: 20, suppressionDuration: 30)
        let first = await health.recordFailure(reason: "network.-1001", now: 100)
        let statusAfterFirst = await health.suppressionStatus(now: 101)
        let second = await health.recordFailure(reason: "network.-1001", now: 102)
        let statusAfterSecond = await health.suppressionStatus(now: 103)
        XCTAssertEqual(first, .observed(consecutiveFailures: 1))
        XCTAssertNil(statusAfterFirst)
        XCTAssertEqual(
            second, .suppressed(StartupWBISuppressionStatus(reason: "network.-1001", remainingMilliseconds: 30_000)))
        XCTAssertEqual(statusAfterSecond?.reason, "network.-1001")
        XCTAssertEqual(statusAfterSecond?.remainingMilliseconds, 29_000)
    }
    @MainActor func testWBIHealthSuccessResetsPendingFailureStreak() async {
        let health = StartupWBIHealthStore(failureThreshold: 2, failureWindow: 20, suppressionDuration: 30)
        _ = await health.recordFailure(reason: "api.-403", now: 100)
        let didReset = await health.recordSuccess()
        let nextFailure = await health.recordFailure(reason: "api.-403", now: 101)
        XCTAssertTrue(didReset)
        XCTAssertEqual(nextFailure, .observed(consecutiveFailures: 1))
    }
    @MainActor func testContentSpecificEmptyPlayURLDoesNotSuppressWBIForOtherVideos() {
        XCTAssertNil(BiliAPIClient.startupWBIHealthFailureReason(for: BiliAPIError.emptyPlayURL))
        XCTAssertNil(BiliAPIClient.startupWBIHealthFailureReason(for: BiliAPIError.unsupportedHardwarePlayback("AV1")))
        XCTAssertEqual(BiliAPIClient.startupWBIHealthFailureReason(for: URLError(.timedOut)), "network.-1001")
    }
    @MainActor func testPiliPlusCompatibilityRescueRejectsUnrelatedAPIErrors() {
        XCTAssertTrue(BiliAPIClient.shouldRescuePiliPlusWBI(after: BiliAPIError.emptyPlayURL))
        XCTAssertFalse(BiliAPIClient.shouldRescuePiliPlusWBI(after: BiliAPIError.emptyData))
        XCTAssertFalse(
            BiliAPIClient.shouldRescuePiliPlusWBI(after: BiliAPIError.api(code: -352, message: "risk control")))
    }
    @MainActor func testWBIRouteHintIsScopedAndExpires() async {
        let store = StartupWBIRouteHintStore(duration: 10)
        let key = StartupWBIRouteHintKey(
            bvid: "BVrouteHint", cid: 1, requestedQuality: 116, accountMID: 42, credentialVersion: 3)
        let otherAccount = StartupWBIRouteHintKey(
            bvid: key.bvid, cid: key.cid, requestedQuality: key.requestedQuality, accountMID: 43,
            credentialVersion: key.credentialVersion)
        let otherCID = StartupWBIRouteHintKey(
            bvid: key.bvid, cid: 2, requestedQuality: key.requestedQuality, accountMID: key.accountMID,
            credentialVersion: key.credentialVersion)
        let otherCredential = StartupWBIRouteHintKey(
            bvid: key.bvid, cid: key.cid, requestedQuality: key.requestedQuality, accountMID: key.accountMID,
            credentialVersion: 4)
        await store.store(.webpageOnly, for: key, now: 100)
        let storedHint = await store.hint(for: key, now: 109)
        let otherAccountHint = await store.hint(for: otherAccount, now: 109)
        let otherCIDHint = await store.hint(for: otherCID, now: 109)
        let otherCredentialHint = await store.hint(for: otherCredential, now: 109)
        let recoveredHint = await store.hint(for: key, now: 111)
        let webpageOnlyPlan = StartupPlayURLRoutingPlan(
            schedulingDecision: .race, shouldRaceWBI: storedHint != .webpageOnly, piliPlusStyleEnabled: true)
        let recoveredPlan = StartupPlayURLRoutingPlan(
            schedulingDecision: .race, shouldRaceWBI: recoveredHint != .webpageOnly, piliPlusStyleEnabled: true)
        XCTAssertEqual(storedHint, .webpageOnly)
        XCTAssertNil(otherAccountHint)
        XCTAssertNil(otherCIDHint)
        XCTAssertNil(otherCredentialHint)
        XCTAssertNil(recoveredHint)
        XCTAssertFalse(webpageOnlyPlan.shouldRaceWBI)
        XCTAssertTrue(recoveredPlan.shouldRaceWBI)
    }
    @MainActor func testWBIRouteHintCanClearOneVideoWithoutAffectingAnother() async {
        let store = StartupWBIRouteHintStore(duration: 10)
        let first = StartupWBIRouteHintKey(
            bvid: "BVfirst", cid: 1, requestedQuality: 116, accountMID: nil, credentialVersion: 1)
        let second = StartupWBIRouteHintKey(
            bvid: "BVsecond", cid: 2, requestedQuality: 116, accountMID: nil, credentialVersion: 1)
        await store.store(.webpageOnly, for: first, now: 100)
        await store.store(.compatibilityWBI, for: second, now: 100)
        await store.clear(containing: first.bvid)
        let firstHint = await store.hint(for: first, now: 101)
        let secondHint = await store.hint(for: second, now: 101)
        XCTAssertNil(firstHint)
        XCTAssertEqual(secondHint, .compatibilityWBI)
    }
    @MainActor func testPiliPlusSampleGroupingSeparatesSchedulerVersions() {
        XCTAssertEqual(
            PiliPlusStylePlayURLSelectionExperiment.sampleGroupStrategy(
                startupSchedulerMessage: "strategy=piliPlusConditionalWBIRescueV17", isEnabled: true
            ).key, "piliPlusConditionalWBIRescueV17")
        XCTAssertEqual(
            PiliPlusStylePlayURLSelectionExperiment.sampleGroupStrategy(
                startupSchedulerMessage: "strategy=piliPlusPromptWinnerCancellationV16", isEnabled: true
            ).key, "piliPlusPromptWinnerCancellationV16")
        XCTAssertEqual(
            PiliPlusStylePlayURLSelectionExperiment.sampleGroupStrategy(
                startupSchedulerMessage: "strategy=piliPlusBaseQualitySelectionV15", isEnabled: true
            ).key, "piliPlusBaseQualitySelectionV15")
        XCTAssertEqual(
            PiliPlusStylePlayURLSelectionExperiment.sampleGroupStrategy(
                startupSchedulerMessage: "strategy=piliPlusWBIResponseDiagnosticsV13", isEnabled: true
            ).key, "piliPlusWBIResponseDiagnosticsV13")
        XCTAssertEqual(
            PiliPlusStylePlayURLSelectionExperiment.sampleGroupStrategy(
                startupSchedulerMessage: "strategy=piliPlusStreamingWebpagePlayInfoV11", isEnabled: true
            ).key, "piliPlusStreamingWebpagePlayInfoV11")
        XCTAssertEqual(
            PiliPlusStylePlayURLSelectionExperiment.sampleGroupStrategy(
                startupSchedulerMessage: "strategy=piliPlusScopedWBIHealthV10", isEnabled: true
            ).key, "piliPlusScopedWBIHealthV10")
        XCTAssertEqual(
            PiliPlusStylePlayURLSelectionExperiment.sampleGroupStrategy(
                startupSchedulerMessage: "strategy=piliPlusCancellableWebpageHedgeV9", isEnabled: true
            ).key, "piliPlusCancellableWebpageHedgeV9")
        XCTAssertEqual(
            PiliPlusStylePlayURLSelectionExperiment.sampleGroupStrategy(
                startupSchedulerMessage: "strategy=piliPlusBaseQualityWBIWebpageRaceV8", isEnabled: true
            ).key, "piliPlusBaseQualityWBIWebpageRaceV8")
        XCTAssertEqual(
            PiliPlusStylePlayURLSelectionExperiment.sampleGroupStrategy(
                startupSchedulerMessage: "strategy=piliPlusStandardWBIWebpageRaceV7", isEnabled: true
            ).key, "piliPlusStandardWBIWebpageRaceV7")
        XCTAssertEqual(
            PiliPlusStylePlayURLSelectionExperiment.sampleGroupStrategy(
                startupSchedulerMessage: "strategy=piliPlusStandardWBIRaceV6", isEnabled: true
            ).key, "piliPlusStandardWBIRaceV6")
        XCTAssertEqual(
            PiliPlusStylePlayURLSelectionExperiment.sampleGroupStrategy(
                startupSchedulerMessage: "strategy=piliPlusLegacyFirstFallbackV5", isEnabled: true
            ).key, "piliPlusLegacyFirstFallbackV5")
        XCTAssertEqual(
            PiliPlusStylePlayURLSelectionExperiment.sampleGroupStrategy(
                startupSchedulerMessage: "strategy=piliPlusStaggeredRescueV4", isEnabled: true
            ).key, "piliPlusStaggeredRescueV4")
        XCTAssertEqual(
            PiliPlusStylePlayURLSelectionExperiment.sampleGroupStrategy(
                startupSchedulerMessage: "route=singleWBIBaseQ80", isEnabled: true
            ).key, "piliPlusSingleResponseV1")
        XCTAssertEqual(
            PiliPlusStylePlayURLSelectionExperiment.sampleGroupStrategy(
                startupSchedulerMessage: "route=singleWBITargetQ", isEnabled: true
            ).key, "piliPlusTargetRaceV2")
        XCTAssertEqual(
            PiliPlusStylePlayURLSelectionExperiment.sampleGroupStrategy(
                startupSchedulerMessage: "strategy=piliPlusTargetRescueV3", isEnabled: true
            ).key, "piliPlusTargetRescueV3")
        let currentStrategy = PiliPlusStylePlayURLSelectionExperiment.sampleGroupStrategy(
            startupSchedulerMessage: "strategy=\(PiliPlusStylePlayURLSelectionExperiment.currentStrategyKey)",
            isEnabled: true)
        XCTAssertEqual(currentStrategy.key, PiliPlusStylePlayURLSelectionExperiment.currentStrategyKey)
        XCTAssertEqual(currentStrategy.title, "取流策略：V18")
        let fallbackDeadlineStrategy = PiliPlusStylePlayURLSelectionExperiment.sampleGroupStrategy(
            startupSchedulerMessage:
                "strategy=\(PiliPlusStylePlayURLSelectionExperiment.currentStrategyKey) fallbackDeadline=on",
            isEnabled: true)
        XCTAssertEqual(fallbackDeadlineStrategy.key, PlayableFallbackDeadlineExperiment.strategyKey)
        XCTAssertEqual(fallbackDeadlineStrategy.title, "取流策略：V18 + 降级限时实验")
    }
    @MainActor func testPiliPlusWebpageHedgeDiagnosticIncludesCancellationPhase() {
        let message = BiliAPIClient.piliPlusWebpageHedgeDiagnosticMessage(
            event: "webpageHedgeCancelled", delayMilliseconds: 0, elapsedMilliseconds: 112, phase: "inFlight",
            requestElapsedMilliseconds: 22)
        XCTAssertTrue(message.contains("event=webpageHedgeCancelled"))
        XCTAssertTrue(message.contains("strategy=\(PiliPlusStylePlayURLSelectionExperiment.currentStrategyKey)"))
        XCTAssertTrue(message.contains("delay=0ms"))
        XCTAssertTrue(message.contains("phase=inFlight"))
        XCTAssertTrue(message.contains("request=22ms"))
    }
    @MainActor func testPiliPlusWebpageStreamDiagnosticIncludesSavedBytes() {
        let message = BiliAPIClient.piliPlusWebpageStreamDiagnosticMessage(
            mode: "incremental", receivedBytes: 120_000, expectedBytes: 500_000, elapsedMilliseconds: 210)
        XCTAssertTrue(message.contains("mode=incremental"))
        XCTAssertTrue(message.contains("strategy=\(PiliPlusStylePlayURLSelectionExperiment.currentStrategyKey)"))
        XCTAssertTrue(message.contains("received=120000"))
        XCTAssertTrue(message.contains("expected=500000"))
        XCTAssertTrue(message.contains("saved=380000"))
    }
}
