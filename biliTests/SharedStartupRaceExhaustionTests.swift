import XCTest
import os

#if os(macOS)
@testable import CiliciliMac
#else
@testable import bili
#endif

final class SharedStartupRaceExhaustionTests: XCTestCase {
    private func parallel(wbi:Bool=true)->StartupPlayURLRoutingPlan {
        .init(schedulingDecision:.race,shouldRaceWBI:wbi,piliPlusStyleEnabled:false)
    }
    private func lowerCandidate() throws -> PlayURLData {
        try JSONDecoder().decode(PlayURLData.self,from:Data(#"{"quality":80,"accept_quality":[80,112],"durl":[{"url":"https://upos-sz-estgoss.bilivideo.com/fixture.mp4"}]}"#.utf8))
    }
    func testAllRealParallelRoutesFailWithoutDiagnosticTimer() async {
        for usesWBI in [false,true] {
            let real=OSAllocatedUnfairLock(initialState:Set<StartupPlayURLRoute>())
            let timeouts=OSAllocatedUnfairLock(initialState:0)
            let result=await SharedStartupPlayURLRace.run(routingPlan:parallel(wbi:usesWBI),requestedQuality:112,
                startupGrace:500_000_000,webpageHedge:nil,request:{route,_ in
                    real.withLock{$0.insert(route)}
                    return .init(stage:"fixture",route:route,elapsedMilliseconds:10,data:nil,error:BiliAPIError.emptyPlayURL,isAuthoritativePlayURLSource:false)
                },onGraceExpired:{timeouts.withLock{$0+=1}})
            XCTAssertNil(result.best);XCTAssertEqual(result.observedErrors.count,usesWBI ? 2:1)
            XCTAssertEqual(real.withLock{$0},usesWBI ? Set([.webpage,.wbi]):Set([.webpage]))
            XCTAssertEqual(timeouts.withLock{$0},0)
        }
    }
    func testAllRealParallelRoutesMissKeepsExistingBestFallbackWithoutTimer() async throws {
        let data=try lowerCandidate()
        let timeouts=OSAllocatedUnfairLock(initialState:0)
        let result=await SharedStartupPlayURLRace.run(routingPlan:parallel(),requestedQuality:112,
            startupGrace:500_000_000,webpageHedge:nil,request:{route,_ in
                .init(stage:"fixture",route:route,elapsedMilliseconds:10,data:route == .webpage ? data:nil,
                      error:route == .wbi ? BiliAPIError.emptyPlayURL:nil,isAuthoritativePlayURLSource:false)
            },onGraceExpired:{timeouts.withLock{$0+=1}})
        XCTAssertEqual(result.best?.responseRoute,.webpage)
        XCTAssertEqual(result.best.flatMap{SharedPlayURLCodecPolicy.startupCandidateQuality(in:$0.data,requestedQuality:112)},80)
        XCTAssertEqual(result.best?.isVerifiedUnavailablePreferredFallback,false)
        XCTAssertEqual(timeouts.withLock{$0},0)
    }
    func testDiagnosticTimerStillFiresIfRealRouteRemainsPending() async {
        let (events,signal)=AsyncStream<Void>.makeStream()
        let timeouts=OSAllocatedUnfairLock(initialState:0)
        let result=await SharedStartupPlayURLRace.run(routingPlan:parallel(wbi:false),requestedQuality:112,
            startupGrace:1_000_000,webpageHedge:nil,request:{route,_ in
                var iterator=events.makeAsyncIterator();_ = await iterator.next()
                return .init(stage:"fixture",route:route,elapsedMilliseconds:10,data:nil,error:BiliAPIError.emptyPlayURL,isAuthoritativePlayURLSource:false)
            },onGraceExpired:{timeouts.withLock{$0+=1};signal.yield(());signal.finish()})
        XCTAssertNil(result.best);XCTAssertEqual(result.observedErrors.count,1)
        XCTAssertEqual(timeouts.withLock{$0},1)
    }
    func testDeferredFallbackStillStartsAfterWBIRealFailure() async throws {
        let data=try lowerCandidate()
        let real=OSAllocatedUnfairLock(initialState:[StartupPlayURLRoute]())
        let timeouts=OSAllocatedUnfairLock(initialState:0)
        let plan=StartupPlayURLRoutingPlan(schedulingDecision:.init(primaryRoute:.wbi,fallbackRoute:.webpage),
            shouldRaceWBI:true,piliPlusStyleEnabled:true,allowsDelayedHedge:false)
        let result=await SharedStartupPlayURLRace.run(routingPlan:plan,requestedQuality:112,
            startupGrace:500_000_000,webpageHedge:nil,request:{route,_ in
                real.withLock{$0.append(route)}
                return .init(stage:"fixture",route:route,elapsedMilliseconds:10,data:route == .webpage ? data:nil,
                    error:route == .wbi ? BiliAPIError.emptyPlayURL:nil,isAuthoritativePlayURLSource:false)
            },onGraceExpired:{timeouts.withLock{$0+=1}})
        XCTAssertEqual(real.withLock{$0},[.wbi,.webpage])
        XCTAssertEqual(result.best?.responseRoute,.webpage)
        XCTAssertEqual(timeouts.withLock{$0},0)
    }

    private func deferredPlan() -> StartupPlayURLRoutingPlan {
        .init(schedulingDecision:.init(primaryRoute:.wbi,fallbackRoute:.webpage),
            shouldRaceWBI:true,piliPlusStyleEnabled:true)
    }
    private func targetCandidate() throws -> PlayURLData {
        try JSONDecoder().decode(PlayURLData.self,from:Data(#"{"quality":112,"accept_quality":[80,112],"durl":[{"url":"https://upos-sz-estgoss.bilivideo.com/target.mp4"}]}"#.utf8))
    }
    func testAlreadyDeferredLowerHedgeSkipsOnlyDuplicateGrace() async throws {
        let lower=try lowerCandidate()
        let (deferredAdmission,signal)=AsyncStream<Void>.makeStream()
        let requests=OSAllocatedUnfairLock(initialState:[StartupPlayURLRoute]())
        let hedgeRequests=OSAllocatedUnfairLock(initialState:0)
        let graceCalls=OSAllocatedUnfairLock(initialState:[UInt64]())
        let observations=OSAllocatedUnfairLock(initialState:[String]())
        let hedge=SharedStartupPlayURLRace.makeHedge(delayNanoseconds:0,requestedQuality:112,request:{
            hedgeRequests.withLock{$0+=1}
            var iterator=deferredAdmission.makeAsyncIterator();_ = await iterator.next()
            return lower
        })
        let result=await SharedStartupPlayURLRace.run(routingPlan:deferredPlan(),requestedQuality:112,
            startupGrace:0,webpageHedge:hedge,waitForHedgePromotionGrace:{ ns in graceCalls.withLock{$0.append(ns)} },
            request:{ route,ownedHedge in
                requests.withLock{$0.append(route)}
                if route == .wbi {
                    return .init(stage:"wbi",route:route,elapsedMilliseconds:1,data:nil,error:BiliAPIError.emptyPlayURL,isAuthoritativePlayURLSource:true)
                }
                // This signal occurs only after startedDeferred=true and the real route is admitted.
                signal.yield(());signal.finish()
                do {
                    let owned=try XCTUnwrap(ownedHedge)
                    return .init(stage:"webpage",route:route,elapsedMilliseconds:1,data:try await owned.task.value,error:nil,isAuthoritativePlayURLSource:true)
                }catch{
                    return .init(stage:"webpage",route:route,elapsedMilliseconds:1,data:nil,error:error,isAuthoritativePlayURLSource:true)
                }
            },onObservation:{observation in observations.withLock{$0.append(observation.attempt.stage)}})
        XCTAssertEqual(requests.withLock{$0},[.wbi,.webpage])
        XCTAssertEqual(hedgeRequests.withLock{$0},1)
        XCTAssertEqual(graceCalls.withLock{$0},[])
        XCTAssertEqual(observations.withLock{$0},["wbi","webpage"])
        XCTAssertEqual(result.best?.responseRoute,.webpage)
        XCTAssertEqual(result.best?.candidateQuality,80)
        XCTAssertEqual(result.best?.isVerifiedUnavailablePreferredFallback,false)
        XCTAssertEqual(result.observedErrors.count,1)
    }
    func testUnclaimedHedgeKeepsFullPromotionGraceAndTargetWin() async throws {
        let target=try targetCandidate()
        let graceCalls=OSAllocatedUnfairLock(initialState:[UInt64]())
        let requests=OSAllocatedUnfairLock(initialState:[StartupPlayURLRoute]())
        let observations=OSAllocatedUnfairLock(initialState:[String]())
        // Actor-independent virtual grace: exercise actual queue/order without wall-clock thresholds.
        let hedge=SharedStartupPlayURLRace.makeHedge(delayNanoseconds:0,requestedQuality:112,request:{target})
        let result=await SharedStartupPlayURLRace.run(routingPlan:deferredPlan(),requestedQuality:112,
            startupGrace:0,webpageHedge:hedge,hedgePromotionGraceNanoseconds:220_000_000,
            waitForHedgePromotionGrace:{ ns in graceCalls.withLock{$0.append(ns)};await Task.yield() },
            request:{ route,_ in
                requests.withLock{$0.append(route)}
                // WBI is logically pending; timeout only prevents deadlock on a regression.
                try? await Task.sleep(nanoseconds:2_000_000_000)
                return .init(stage:"wbi",route:route,elapsedMilliseconds:1,data:nil,error:CancellationError(),isAuthoritativePlayURLSource:true)
            },onObservation:{observation in observations.withLock{$0.append(observation.attempt.stage)}})
        XCTAssertEqual(graceCalls.withLock{$0},[220_000_000])
        XCTAssertFalse(requests.withLock{$0}.contains(.webpage))
        XCTAssertEqual(observations.withLock{$0},["startupWebpageHedge"])
        XCTAssertEqual(result.best?.responseRoute,.webpage)
        XCTAssertEqual(result.best?.candidateQuality,112)
        XCTAssertEqual(result.best?.hasRequestedMedia,true)
        XCTAssertTrue(result.observedErrors.isEmpty)
    }
    func testDeferredAdmissionDuringGraceStillDropsDuplicateObserver() async throws {
        let lower=try lowerCandidate()
        let (graceEntered,graceSignal)=AsyncStream<Void>.makeStream()
        let (deferredAdmission,deferredSignal)=AsyncStream<Void>.makeStream()
        let observations=OSAllocatedUnfairLock(initialState:[String]())
        let graceCalls=OSAllocatedUnfairLock(initialState:[UInt64]())
        let hedge=SharedStartupPlayURLRace.makeHedge(delayNanoseconds:0,requestedQuality:112,request:{lower})
        let result=await SharedStartupPlayURLRace.run(routingPlan:deferredPlan(),requestedQuality:112,
            startupGrace:0,webpageHedge:hedge,waitForHedgePromotionGrace:{ ns in
                graceCalls.withLock{$0.append(ns)};graceSignal.yield(());graceSignal.finish()
                var iterator=deferredAdmission.makeAsyncIterator();_ = await iterator.next()
            },request:{route,ownedHedge in
                if route == .wbi {
                    var iterator=graceEntered.makeAsyncIterator();_ = await iterator.next()
                    return .init(stage:"wbi",route:route,elapsedMilliseconds:1,data:nil,error:BiliAPIError.emptyPlayURL,isAuthoritativePlayURLSource:true)
                }
                deferredSignal.yield(());deferredSignal.finish()
                do {
                    let owned=try XCTUnwrap(ownedHedge)
                    return .init(stage:"webpage",route:route,elapsedMilliseconds:1,data:try await owned.task.value,error:nil,isAuthoritativePlayURLSource:true)
                }catch{return .init(stage:"webpage",route:route,elapsedMilliseconds:1,data:nil,error:error,isAuthoritativePlayURLSource:true)}
            },onObservation:{observation in observations.withLock{$0.append(observation.attempt.stage)}})
        XCTAssertEqual(graceCalls.withLock{$0},[220_000_000])
        XCTAssertEqual(observations.withLock{$0},["wbi","webpage"])
        XCTAssertEqual(result.best?.responseRoute,.webpage)
        XCTAssertEqual(result.best?.candidateQuality,80)
    }
    func testDeferredSameHedgePreservesTargetAndTerminalServiceDenial() async throws {
        let target=try targetCandidate()
        for denied in [false,true] {
            let (deferredAdmission,signal)=AsyncStream<Void>.makeStream()
            let hedgeRequests=OSAllocatedUnfairLock(initialState:0)
            let observations=OSAllocatedUnfairLock(initialState:[String]())
            let hedge=SharedStartupPlayURLRace.makeHedge(delayNanoseconds:0,requestedQuality:112,request:{
                hedgeRequests.withLock{$0+=1}
                var iterator=deferredAdmission.makeAsyncIterator();_ = await iterator.next()
                if denied { throw BiliAPIError.api(code:-352,message:"fixture risk denial") }
                return target
            })
            let result=await SharedStartupPlayURLRace.run(routingPlan:deferredPlan(),requestedQuality:112,
                startupGrace:0,webpageHedge:hedge,request:{route,ownedHedge in
                    if route == .wbi {
                        return .init(stage:"wbi",route:route,elapsedMilliseconds:1,data:nil,error:BiliAPIError.emptyPlayURL,isAuthoritativePlayURLSource:true)
                    }
                    signal.yield(());signal.finish()
                    do {
                        let owned=try XCTUnwrap(ownedHedge)
                        return .init(stage:"webpage",route:route,elapsedMilliseconds:1,data:try await owned.task.value,error:nil,isAuthoritativePlayURLSource:true)
                    }catch{return .init(stage:"webpage",route:route,elapsedMilliseconds:1,data:nil,error:error,isAuthoritativePlayURLSource:true)}
                },onObservation:{observation in observations.withLock{$0.append(observation.attempt.stage)}})
            XCTAssertEqual(hedgeRequests.withLock{$0},1)
            XCTAssertEqual(observations.withLock{$0},["wbi","webpage"])
            if denied {
                XCTAssertNil(result.best);XCTAssertEqual(result.observedErrors.count,2)
                guard let error=result.lastError as? BiliAPIError,case .api(code:-352,message:_)=error else {return XCTFail("missing terminal service denial")}
            }else{
                XCTAssertEqual(result.best?.responseRoute,.webpage)
                XCTAssertEqual(result.best?.candidateQuality,112)
                XCTAssertEqual(result.best?.hasRequestedMedia,true)
                XCTAssertEqual(result.observedErrors.count,1)
            }
        }
    }

}
