import Foundation
import XCTest
@testable import CiliciliMac

/// Deterministic controls for the actual shared precheck scheduler. All
/// responses are synthetic; no real network, account, media, or native handle.
private actor HedgeGate {
    typealias Disposition=MPVAudioStartupPrecheck.ProbeDisposition
    private var started=Set<URL>(),cancelled=Set<URL>()
    private var pending:[URL:CheckedContinuation<Disposition,Never>]=[:]
    private var released:[URL:Disposition]=[:]
    private var active=0
    private var maxActive=0
    private var proofReady=false
    func probe(_ url:URL) async -> Disposition {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                started.insert(url)
                if cancelled.contains(url){continuation.resume(returning:.unconfirmed);return}
                if let result=released.removeValue(forKey:url){continuation.resume(returning:result);return}
                active+=1;maxActive=max(maxActive,active)
                pending[url]=continuation
            }
        } onCancel:{Task{await self.cancel(url)}}
    }
    func release(_ url:URL,_ result:Disposition) {
        if let c=pending.removeValue(forKey:url){active-=1;c.resume(returning:result)}
        else{released[url]=result}
    }
    func cancel(_ url:URL){
        cancelled.insert(url)
        if let c=pending.removeValue(forKey:url){active-=1;c.resume(returning:.unconfirmed)}
    }
    func markProof(){proofReady=true}
    func sawProof()->Bool{proofReady}
    func saw(_ url:URL)->Bool{started.contains(url)}
    func sawCancellation(_ url:URL)->Bool{cancelled.contains(url)}
    func peak()->Int{maxActive}
    func hasStarted(_ urls:[URL])->Bool{Set(urls).isSubset(of:started)}
}
final class MPVCompatibleHedgeExperimentTests:XCTestCase {
    private func url(_ id:String)->URL { URL(string:"https://upos-sz-mirrorcoso1.bilivideo.com/upgcxcode/fixture/\(id)")! }
    private func wait(_ body:@escaping @Sendable () async->Bool) async -> Bool {
        // Wait on explicit scheduler events, not guessed transport latency.
        let limit=ContinuousClock.now.advanced(by:.seconds(2))
        while ContinuousClock.now<limit {
            if await body(){return true}
            try? await Task.sleep(for:.milliseconds(1))
        }
        return false
    }
    private func run(_ primary:[URL],backup:URL,gate:HedgeGate,scope:@escaping @Sendable ()->Bool={true})
        ->Task<MPVAudioStartupPrecheck.Outcome,Never> {
        Task {
            await MPVAudioStartupPrecheck.run(runnableURLs:primary,knownFailedURLs:[],budgetSeconds:4,
                scopeValidator:scope,compatibleHedge:.init(url:backup,verify:{await gate.probe(backup) == .playable},
                    onReady:{_ in Task{await gate.markProof()}}),probe:{await gate.probe($0)})
        }
    }
    func testCompatibleProofAgeNeverAuthorizesStaleOrFutureEvidence() {
        let now=ContinuousClock.now,source=url("compatible")
        XCTAssertTrue(MPVAudioStartupPrecheck.CompatibleHedgeProof(url:source,verifiedAt:now,elapsedMs:20).isFresh)
        XCTAssertFalse(MPVAudioStartupPrecheck.CompatibleHedgeProof(url:source,
            verifiedAt:now.advanced(by:.seconds(-2)),elapsedMs:20).isFresh)
        XCTAssertFalse(MPVAudioStartupPrecheck.CompatibleHedgeProof(url:source,
            verifiedAt:now.advanced(by:.seconds(2)),elapsedMs:20).isFresh)
    }
    func testCompatibleProofNeverBeatsHealthyPrimaryEvenIfVerifiedFirst()async {
        let (a,b,c)=(url("a"),url("b"),url("compatible")),gate=HedgeGate(),task=run([a,b],backup:c,gate:gate)
        defer{task.cancel()}
        let didStart=await wait{await gate.hasStarted([a,b,c])};XCTAssertTrue(didStart)
        await gate.release(c,.playable)
        let didVerify=await wait{await gate.sawProof()};XCTAssertTrue(didVerify)
        await gate.release(a,.playable)
        let outcome=await task.value
        XCTAssertTrue(outcome.compatibleHedgeStarted);XCTAssertNil(outcome.compatibleHedgeProof)
        XCTAssertEqual(outcome.audioFiles,[a.absoluteString])
        XCTAssertFalse(outcome.allConfirmedUnavailable)
        XCTAssertFalse(outcome.confirmedFailedURLs.contains(c))
        let peak=await gate.peak();XCTAssertLessThanOrEqual(peak,3)
    }
    func testAllConfirmedPrimaryFailureTransfersOnlyReadySeparateProof()async {
        let (a,b,c)=(url("a"),url("b"),url("compatible")),gate=HedgeGate(),task=run([a,b],backup:c,gate:gate)
        defer{task.cancel()}
        let didStart=await wait{await gate.hasStarted([a,b,c])};XCTAssertTrue(didStart)
        await gate.release(c,.playable)
        let didVerify=await wait{await gate.sawProof()};XCTAssertTrue(didVerify)
        await gate.release(a,.httpFailure(host:"synthetic",statusCode:302))
        await gate.release(b,.httpFailure(host:"synthetic",statusCode:302))
        let outcome=await task.value
        XCTAssertTrue(outcome.allConfirmedUnavailable)
        XCTAssertTrue(outcome.audioFiles.isEmpty);XCTAssertNil(outcome.fallbackAudio)
        XCTAssertEqual(outcome.compatibleHedgeProof?.url,c)
        XCTAssertEqual(outcome.confirmedFailedURLs,Set([a,b]))
        XCTAssertEqual(outcome.confirmedRedirectFailures,Set([a,b]))
        XCTAssertEqual(outcome.probedCount,2)
    }
    func testAllThreePrimarySlotsHavePriorityAndHedgeNeverExceedsThree()async {
        let (a,b,c,d)=(url("a"),url("b"),url("c"),url("compatible")),gate=HedgeGate()
        let task=run([a,b,c],backup:d,gate:gate);defer{task.cancel()}
        let primariesStarted=await wait{await gate.hasStarted([a,b,c])};XCTAssertTrue(primariesStarted)
        let early=await gate.saw(d);XCTAssertFalse(early)
        await gate.release(a,.httpFailure(host:"synthetic",statusCode:302))
        let spareStarted=await wait{await gate.saw(d)};XCTAssertTrue(spareStarted)
        let peak=await gate.peak();XCTAssertLessThanOrEqual(peak,3)
        task.cancel()
        let outcome=await task.value;XCTAssertNil(outcome.compatibleHedgeProof)
        let cancelled=await wait{await gate.sawCancellation(d)};XCTAssertTrue(cancelled)
    }
    func testPendingOrStaleCompatibleNeverWaitsOrEscapesOwner()async {
        let (a,b,c)=(url("a"),url("b"),url("compatible"))
        let gate=HedgeGate(),task=run([a,b],backup:c,gate:gate)
        defer{task.cancel()}
        let started=await wait{await gate.hasStarted([a,b,c])};XCTAssertTrue(started)
        await gate.release(a,.httpFailure(host:"synthetic",statusCode:302))
        await gate.release(b,.httpFailure(host:"synthetic",statusCode:302))
        // We intentionally never release compatible. The existing primary
        // exhaustion must return and its lease cancels the losing hedge.
        let outcome=await task.value
        XCTAssertTrue(outcome.allConfirmedUnavailable);XCTAssertNil(outcome.compatibleHedgeProof)
        let cancelled=await wait{await gate.sawCancellation(c)};XCTAssertTrue(cancelled)
        let stale=HedgeGate(),staleTask=run([a,b],backup:c,gate:stale,scope:{false})
        defer{staleTask.cancel()}
        let staleStarted=await wait{await stale.hasStarted([a,b,c])};XCTAssertTrue(staleStarted)
        await stale.release(c,.playable)
        let verified=await wait{await stale.sawProof()};XCTAssertTrue(verified)
        await stale.release(a,.httpFailure(host:"synthetic",statusCode:302))
        await stale.release(b,.httpFailure(host:"synthetic",statusCode:302))
        let staleOutcome=await staleTask.value
        XCTAssertTrue(staleOutcome.allConfirmedUnavailable);XCTAssertNil(staleOutcome.compatibleHedgeProof)
    }
    func testUnconfirmedPrimaryNeverAuthorizesCompatibleProof()async {
        let (a,b,c)=(url("a"),url("b"),url("compatible")),gate=HedgeGate(),task=run([a,b],backup:c,gate:gate)
        defer{task.cancel()}
        let started=await wait{await gate.hasStarted([a,b,c])};XCTAssertTrue(started)
        await gate.release(c,.playable)
        let verified=await wait{await gate.sawProof()};XCTAssertTrue(verified)
        await gate.release(a,.httpFailure(host:"synthetic",statusCode:302))
        await gate.release(b,.unconfirmed)
        let outcome=await task.value
        XCTAssertFalse(outcome.allConfirmedUnavailable);XCTAssertNil(outcome.compatibleHedgeProof)
    }
}
