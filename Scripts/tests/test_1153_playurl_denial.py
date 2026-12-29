"""Offline 1153 regression: run production Swift transactions with in-memory inputs; no app build or HTTP."""
from pathlib import Path
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[2]
def read(path): return (ROOT / "bili/Sources" / path).read_text()
MODEL = read("Models/CiliSharedPlaybackModels.swift")
RACE = read("Features/Player/SharedPlaybackStartupPolicy.swift")
API = read("Services/BiliAPIClient+VideoPlayback.swift")
STATE = read("Services/BiliAPIClient.swift")
UI = read("Features/VideoDetail/VideoDetailPlayURLActions.swift")
def span(s, a, b): return s[s.index(a):s.index(b, s.index(a))]

class TerminalServicePolicy(unittest.TestCase):
    def test_live_swift_transactions(self):
        code = r"""
import Foundation
import QuartzCore
import os
enum PlaybackStreamSourcePreference { case app,web }
enum PlaybackStartupRequestSchedulingPolicy { static let staggeredFallbackDelayNanoseconds: UInt64 = 1 }
struct SharedPlayURLTargetUnavailableError: Error {}
struct WBIKeys:Sendable {}
enum PlayURLCodecPreference:String,Sendable {
    case automatic,hevc,avc,av1
    var selectionCodecFamily: String {rawValue}
    var allowsUnavailableQualityFallback:Bool {true}
}
struct VideoCodecPreference:Sendable {let codecOrder:[String]=["hevc"]}
struct SharedStartupWebpageIdentityUnavailableError: Error {}
enum SharedPiliPlusWBIStartupPolicy { static func shouldRescue(after:Error)->Bool { false } }
struct PlayURLData: Sendable {
    let highestPlayableQuality:Int
    var playVariants:[Int] { highestPlayableQuality > 0 ? [highestPlayableQuality]:[] }
    var durl:[String]? { nil }
    func withoutAudioRecoveryLaneOrigin()->Self {self}
    func mergingPlayableStreams(from:Self)->Self {self}
    func hasPlayableMediaQuality(_ q:Int)->Bool {highestPlayableQuality==q}
}
enum SharedPlayURLCodecPolicy {
    static func shouldTryAlternatePlayURLCodec(after:Error)->Bool { false }
    static func shouldContinueCodecFallback(for data:PlayURLData,requestedQuality:Int,requestedCodecFamily:String?,allowsUnavailableQualityFallback:Bool)->Bool {data.highestPlayableQuality < requestedQuality}
    static func preferredStartupCandidate(_ old:PlayURLData?,_ new:PlayURLData,requestedQuality:Int)->PlayURLData? {
        guard startupCandidateQuality(in:new,requestedQuality:requestedQuality) != nil else{return old}
        return (old?.highestPlayableQuality ?? 0) > new.highestPlayableQuality ? old:new
    }
    static func preferredPlayURLCandidate(_ old:PlayURLData?,_ new:PlayURLData,requestedQuality:Int)->PlayURLData {new}
    static func startupCandidateQuality(in x:PlayURLData,requestedQuality:Int)->Int? {x.highestPlayableQuality>0 ? x.highestPlayableQuality:nil}
    static func canUseUnavailablePreferredStartupFallback(_ d:PlayURLData,requestedQuality:Int,isAuthoritativeSource:Bool)->Bool {false}
}
""" + span(read("Models/CiliSharedPrimitives.swift"), "nonisolated enum BiliAPIError", "nonisolated protocol BiliCacheable") + MODEL[MODEL.index("nonisolated enum SharedPlayURLCodecFallbackTransaction"):] + span(RACE,"nonisolated enum StartupPlayURLRoute:","actor StartupPlayURLRoutePerformanceStore") + span(RACE,"nonisolated struct PiliPlusWebpageHedgeReadyState","/// Webpage fallback requires") + span(RACE,"nonisolated enum StartupWBIRouteHint:", "actor StartupWBIRouteHintStore") + "enum Hint {" + span(API,"    nonisolated static func admittedStartupRouteHint", "    nonisolated static let webpageHedgePromotion") + "}" + r"""
actor Calls {
    var values:[String]=[]
    func append(_ value:String){values.append(value)}
}
struct Entry {let task:Task<Void,Never>}
struct Failure {let error:BiliAPIError}
struct CacheKey:Hashable {let bvid:String;let cid:Int}
struct Req:Hashable {let cacheKey:CacheKey}
actor Hints {func clear(containing:String,cid:Int?){}}
actor TestState {
    let startupWBIRouteHints=Hints()
    var playURLStageTasks:[String:Entry]=[:], playURLRequestTasks:[Req:Entry]=[:], playURLFailureCache:[String:Failure]=[:]
    func seed(_ b:String,_ cid:Int,denial:BiliAPIError)->(Task<Void,Never>,Task<Void,Never>){
        let a=Task<Void,Never>{try? await Task.sleep(for:.seconds(60))}
        let r=Task<Void,Never>{try? await Task.sleep(for:.seconds(60))}
        let key="stage|\(b)|\(cid)|80|auth"
        playURLStageTasks[key+"|net=1"]=Entry(task:a)
        playURLRequestTasks[Req(cacheKey:.init(bvid:b,cid:cid))]=Entry(task:r)
        playURLFailureCache[key]=Failure(error:denial)
        return(a,r)
    }
""" + span(STATE,"    func clearPlayURLFailuresAndTasks(", "    func clearAllPlayURLFailuresAndTasks") + "}" + r"""
typealias Full = SharedFullPlayURLFallbackTransaction
func expectCode(_ error:Error?,_ code:Int){guard case BiliAPIError.api(code,"sentinel")?=error as? BiliAPIError else {fatalError("lost original \(String(describing:error))")}}
for code in [-351,-352] {
    let denial=BiliAPIError.api(code:code,message:"sentinel")
    for (i,stage) in Full.Stage.allCases.enumerated() {
        let calls=Calls()
        do {
            _=try await Full.run(source:.app,requestedQuality:80,admission:.establishedMobile){ s in
                await calls.append(s.rawValue)
                if s==stage{throw denial}
                throw BiliAPIError.emptyPlayURL
            }
            fatalError("accepted denial")
        } catch { expectCode(error,code) }
        let trace=await calls.values
        precondition(trace==Array(Full.Stage.allCases.prefix(i+1)).map(\.rawValue))
    }
    let plan=StartupPlayURLRoutingPlan(schedulingDecision:.race,shouldRaceWBI:true,piliPlusStyleEnabled:true,allowsDelayedHedge:false)
    let calls=Calls()
    let out=await SharedStartupPlayURLRace.run(routingPlan:plan,requestedQuality:80,startupGrace:0,webpageHedge:nil){ route,_ in
        await calls.append(route.rawValue)
        return .init(stage:"startupWBI",route:route,elapsedMilliseconds:0,data:nil,error:denial,isAuthoritativePlayURLSource:true)
    }
    let trace=await calls.values
    precondition(trace==["wbi"] && out.best==nil);expectCode(out.lastError,code)
    let retained=try await Full.run(source:.app,requestedQuality:80,admission:.establishedMobile,initialBest:.init(highestPlayableQuality:64)){ _ in throw denial }
    precondition(retained.highestPlayableQuality==64)
    // A lower but already playable normal candidate can finish; a terminal
    // codec result must carry denial to the enclosing route without retry.
    var held:Full.ServiceDeniedWithCandidate?
    for strict in [false,true] {
        let trace=Calls()
        do {
            _=try await SharedPlayURLCodecFallbackTransaction.run(requestedQuality:80,
                codecPreference:.init(),ordered:[.hevc,.avc,.av1],initialState:(),
                terminalErrorsStayTerminal:strict){ codec,_ in
                    await trace.append(codec.rawValue)
                    if codec == .hevc {return (.init(highestPlayableQuality:64),())}
                    throw denial
                }
            fatalError("lost terminal signal")
        } catch {
            if strict {expectCode(error,code)}
            else {
                let candidate=error as? Full.ServiceDeniedWithCandidate
                expectCode(candidate?.denial,code)
                precondition(candidate?.candidate.highestPlayableQuality==64)
                held=candidate
            }
        }
        let stages=await trace.values
        precondition(stages==["hevc","avc"])
    }
    guard let held else{fatalError("missing candidate")}
    let heldRaceCalls=Calls()
    let heldRace=await SharedStartupPlayURLRace.run(routingPlan:plan,requestedQuality:80,startupGrace:0,webpageHedge:nil){ route,_ in
        await heldRaceCalls.append(route.rawValue)
        return .init(stage:"startupWBI",route:route,elapsedMilliseconds:0,data:nil,error:held,isAuthoritativePlayURLSource:true)
    }
    let heldRaceTrace=await heldRaceCalls.values
    precondition(heldRaceTrace==["wbi"] && heldRace.best?.data.highestPlayableQuality==64 && heldRace.best?.isVerifiedUnavailablePreferredFallback==false)
    expectCode(heldRace.lastError,code)
    let priorRaceCalls=Calls()
    let priorRace=await SharedStartupPlayURLRace.run(routingPlan:plan,requestedQuality:80,startupGrace:0,webpageHedge:nil){ route,_ in
        await priorRaceCalls.append(route.rawValue)
        return .init(stage:route.rawValue,route:route,elapsedMilliseconds:0,
            data:route == .wbi ? .init(highestPlayableQuality:64):nil,
            error:route == .webpage ? denial:nil,isAuthoritativePlayURLSource:true)
    }
    let priorTrace=await priorRaceCalls.values
    precondition(priorTrace==["wbi","webpage"] && priorRace.best?.data.highestPlayableQuality==64 && priorRace.best?.isVerifiedUnavailablePreferredFallback==false)
    expectCode(priorRace.lastError,code)
    let fullCalls=Calls()
    let fullHeld=try await Full.run(source:.app,requestedQuality:80,admission:.establishedMobile){ stage in
        await fullCalls.append(stage.rawValue)
        throw held
    }
    let fullTrace=await fullCalls.values
    precondition(fullTrace==["wbiPrimary"] && fullHeld.highestPlayableQuality==64)
    do {
        _=try await Full.run(source:.app,requestedQuality:80,admission:.establishedMobile,preservesServiceDenialWithCandidate:true){_ in throw held}
        fatalError("lost foreground terminal outcome")
    }catch{
        let carried=error as? Full.ServiceDeniedWithCandidate
        expectCode(carried?.denial,code)
        precondition(carried?.candidate.highestPlayableQuality==64)
    }
    do {
        _=try await Full.run(source:.app,requestedQuality:80,admission:.authenticatedOnly,initialBest:.init(highestPlayableQuality:64)){ _ in throw denial}
        fatalError("desktop policy retained rejected candidate")
    }catch{expectCode(error,code)}
    let state=TestState(),a=await state.seed("BVx",2,denial:denial),b=await state.seed("BVx",20,denial:denial)
    await state.clearPlayURLFailuresAndTasks(containing:"BVx",cid:2)
    precondition(a.0.isCancelled && a.1.isCancelled && !b.0.isCancelled && !b.1.isCancelled)
    let failures=await state.playURLFailureCache;precondition(failures.count==2)
    b.0.cancel();b.1.cancel()
}
precondition(Hint.admittedStartupRouteHint(.webpageOnly,allowsWebpageForCID:false)==nil)
precondition(Hint.admittedStartupRouteHint(.webpageOnly,allowsWebpageForCID:true) == .webpageOnly)
precondition(Hint.admittedStartupRouteHint(.compatibilityWBI,allowsWebpageForCID:false) == .compatibilityWBI)
"""
        subprocess.run(["xcrun","swift","-"], input=code, text=True, check=True, timeout=40)

    def test_adapter_wiring(self):
        recovery = span(UI,"private func recoverPlayURLAfterFailure(", "private func applyRecoveredPlayURLData")
        for block in recovery.split("} catch {")[1:]:
            self.assertLess(block.index("SharedFullPlayURLFallbackTransaction.serviceDenial(error)"),block.index("checkInterrupted("))
        self.assertEqual(recovery.count("if SharedFullPlayURLFallbackTransaction.serviceDenial(error) != nil"), 2)
        for entry in ['case .failed(let refreshError):','signpostMessage = "bvid=\\(loadBVID) cancelled"']:
            self.assertIn("finishServiceDenial(", UI[UI.index(entry):UI.index(entry)+1100])
        top = span(UI, "if SharedFullPlayURLFallbackTransaction.serviceDenial(error) != nil {", "if await restartIfPageHydrated(requestGeneration)")
        self.assertLess(top.index("retainServiceDenialCachedCandidate"),top.index("finishServiceDenial"))
        self.assertIn("return",top)
        cached = span(UI,"private func retainServiceDenialCachedCandidate(", "private func finishServiceDenial")
        for guard in ["owner.entryIntent.allowsNetworkFailureCacheFallback","ownsPlayURLLoad(owner)","owner.context.matches(scopeToken)","expected:identity","cacheOwner:cacheOwner","requiredCacheContext:owner.context","loadOwner:owner","hasLocalServiceDenialHistoryGate(cid:owner.cid)"]:
            self.assertIn(guard,cached)
        self.assertNotIn("loadPlayURL(",cached)
        self.assertNotIn("cachedPlayablePlayURLFallback(",cached)
        self.assertIn('if let denial = SharedFullPlayURLFallbackTransaction.serviceDenial(error)',API)
        self.assertIn('if requestSource == .foreground {', API)
        self.assertIn('!hasLocalServiceDenialHistoryGate(cid:cid) { return .discarded }', UI)
        race = span(API,"func fetchRacedStartupPlayURL(", "private func startupPlayURLAttempt(")
        self.assertLess(race.index("serviceDenial(error)"),race.index("appEndpointPlayURLRescue("))
        self.assertIn("allowsWebpage: allowsWebpageForCID",race)
        stage = span(API,"func runCachedPlayURLStage(", "nonisolated static func playURLFailureCacheKey(")
        self.assertIn("playURLStageTask(for: stageKey)",stage)
        self.assertIn("cachedPlayURLFailure(for: cacheKey)",stage)
        self.assertIn("storePlayURLFailure(error, for: cacheKey)",stage)
        for line in UI.splitlines():
            if any(k in line for k in ("clearCachedPlayURLFailures(bvid:", "shared.invalidate(bvid:", "shared.invalidatePlayURLCache(for:")):
                self.assertIn(", cid: cid)",line)
if __name__ == "__main__": unittest.main()
