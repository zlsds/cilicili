import XCTest
import os
import QuartzCore
#if os(macOS)
@testable import CiliciliMac
#else
@testable import bili
#endif

/// All zone tests inject synthetic transport. No actual IP lookup or
/// account/credential access; no response containing real IP is used.
final class BiliFirstPartyZoneLookupTests:XCTestCase {
    private typealias Lookup=BiliFirstPartyZoneLookup
    private struct State:Sendable {
        var now:TimeInterval=100
        var scope:PlaybackCDNRouteHealthScope? = .init(networkClass:"wifi",networkGeneration:10)
        var calls=0
        var allowsAutomatic=true
        var gate:CheckedContinuation<Lookup.Outcome,Never>?
    }
    private static func lookup(_ state:OSAllocatedUnfairLock<State>,automatic:Bool=false)->Lookup {
        Lookup(scopeProvider:{state.withLock{$0.scope}},clock:{state.withLock{$0.now}},transport:{_ in
            await withCheckedContinuation{ continuation in
                state.withLock{$0.calls+=1;$0.gate=continuation}
            }
        },automaticRuntimeEnabled:automatic,automaticScopeAllowed:{scope in
            state.withLock{$0.allowsAutomatic && $0.scope==scope}
        })
    }
    private static func complete(_ state:OSAllocatedUnfairLock<State>,_ outcome:Lookup.Outcome) {
        let gate=state.withLock{value in let gate=value.gate;value.gate=nil;return gate}
        gate?.resume(returning:outcome)
    }
    private static func eventually(_ predicate:()->Bool)async->Bool {
        for _ in 0..<100 {
            if predicate(){return true}
            try? await Task.sleep(nanoseconds:10_000_000)
        }
        return predicate()
    }
    private let profile=BiliFirstPartyZoneProfile(province:"北京",operatorHint:.unicom)
    func testFixedAnonymousRequestConfigurationAndSmallTypedDecode()throws {
        let req=Lookup.request(),config=Lookup.configuration()
        XCTAssertEqual(req.url?.absoluteString,"https://api.bilibili.com/x/web-interface/zone")
        XCTAssertEqual(req.httpMethod,"GET");XCTAssertNil(req.url?.query)
        XCTAssertNil(req.value(forHTTPHeaderField:"Cookie"));XCTAssertNil(req.value(forHTTPHeaderField:"Authorization"))
        XCTAssertNil(req.value(forHTTPHeaderField:"Referer"));XCTAssertNil(req.httpBody)
        XCTAssertFalse(req.httpShouldHandleCookies);XCTAssertNil(config.httpCookieStorage)
        XCTAssertNil(config.urlCredentialStorage);XCTAssertNil(config.urlCache);XCTAssertFalse(config.waitsForConnectivity)
        let good=Data(#"{"code":0,"data":{"country":"中国","country_code":86,"province":"北京","isp":"中国联通","addr":"synthetic-do-not-retain","latitude":1,"longitude":2,"city":"synthetic-city"}}"#.utf8)
        XCTAssertEqual(Lookup.decode(good),.success(profile))
        let carrierOnly=Data(#"{"code":0,"data":{"country":"中国","isp":"移动"}}"#.utf8)
        XCTAssertEqual(Lookup.decode(carrierOnly),.success(.init(province:nil,operatorHint:.mobile)))
        let malformed=Data(#"{"code":0,"data":{"country":"中国","country_code":86,"province":"123.456","isp":"mystery"}}"#.utf8)
        XCTAssertEqual(Lookup.decode(malformed),.unusable)
        let foreign=Data(#"{"code":0,"data":{"country":"中国","country_code":1,"isp":"电信"}}"#.utf8)
        XCTAssertEqual(Lookup.decode(foreign),.unusable)
        XCTAssertEqual(Lookup.decode(Data(#"{"code":-352,"data":[]}"#.utf8)),.denied)
        XCTAssertEqual(Lookup.decode(Data(repeating:0,count:Lookup.maximumResponseBytes+1)),.transient)
    }
    func testSingleFlightEpochRejectionAndExpirationWithoutStartupAwait()async {
        let state=OSAllocatedUnfairLock(initialState:State())
        let lookup=Self.lookup(state)
        let first=state.withLock{$0.scope!}
        XCTAssertNil(lookup.cachedProfile(scope:first))
        XCTAssertTrue(lookup.refreshIfNeeded())
        for _ in 0..<10{XCTAssertFalse(lookup.refreshIfNeeded())}
        let started=await Self.eventually{state.withLock{$0.calls==1}}
        XCTAssertTrue(started)
        XCTAssertNil(lookup.cachedProfile(scope:first))
        Self.complete(state,.success(profile))
        let published=await Self.eventually{lookup.cachedProfile(scope:first)==self.profile}
        XCTAssertTrue(published)
        XCTAssertFalse(lookup.refreshIfNeeded())
        state.withLock{$0.now=2000}
        XCTAssertNil(lookup.cachedProfile(scope:first))
        XCTAssertTrue(lookup.refreshIfNeeded())
        let secondStarted=await Self.eventually{state.withLock{$0.calls==2}}
        XCTAssertTrue(secondStarted)
        let second=PlaybackCDNRouteHealthScope(networkClass:"cellular",networkGeneration:11)
        state.withLock{$0.scope=second}
        XCTAssertFalse(lookup.refreshIfNeeded()) // cancellation is not drain
        XCTAssertNil(lookup.cachedProfile(scope:first));XCTAssertNil(lookup.cachedProfile(scope:second))
        Self.complete(state,.success(profile))
        // Wait for the cancelled transport to complete. The old held result
        // must never be published to the new scope; even after drain there
        // is a global failure cooldown.
        let drained=await Self.eventually{!lookup.refreshInFlight}
        XCTAssertTrue(drained)
        XCTAssertNil(lookup.cachedProfile(scope:second));XCTAssertFalse(lookup.refreshIfNeeded())
        XCTAssertEqual(state.withLock{$0.calls},2)
        state.withLock{$0.now=3000}
        let freshStarted=await Self.eventually{lookup.refreshIfNeeded()}
        XCTAssertTrue(freshStarted)
        let freshObserved=await Self.eventually{state.withLock{$0.calls==3}}
        XCTAssertTrue(freshObserved)
        let fresh=BiliFirstPartyZoneProfile(province:nil,operatorHint:.telecom)
        Self.complete(state,.success(fresh))
        let freshPublished=await Self.eventually{lookup.cachedProfile(scope:second)==fresh}
        XCTAssertTrue(freshPublished)
        XCTAssertNil(lookup.cachedProfile(scope:first))
    }
    func testAutomaticLookupIsLazyOncePerExactPathAndManualSwitchCannotPublish()async {
        let state=OSAllocatedUnfairLock(initialState:State())
        let disabled=Self.lookup(state)
        let first=state.withLock{$0.scope!}
        XCTAssertNil(disabled.automaticProfileAndSchedule(scope:first))
        XCTAssertFalse(disabled.refreshInFlight)
        XCTAssertEqual(state.withLock{$0.calls},0)
        let enabled=Self.lookup(state,automatic:true)
        // A held worker proves the synchronous rank path returns without
        // waiting for the optional first-party response.
        XCTAssertNil(enabled.automaticProfileAndSchedule(scope:first))
        let started=await Self.eventually{state.withLock{$0.calls==1}}
        XCTAssertTrue(started);XCTAssertTrue(enabled.refreshInFlight)
        for _ in 0..<20{XCTAssertNil(enabled.automaticProfileAndSchedule(scope:first))}
        XCTAssertEqual(state.withLock{$0.calls},1)
        state.withLock{$0.allowsAutomatic=false}
        Self.complete(state,.success(profile))
        let drained=await Self.eventually{!enabled.refreshInFlight}
        XCTAssertTrue(drained)
        XCTAssertNil(enabled.cachedProfile(scope:first))
        // Returning to automatic in the same exact scope cannot create a
        // second flight, even if the old response was not published.
        state.withLock{$0.allowsAutomatic=true;$0.now=2000}
        XCTAssertNil(enabled.automaticProfileAndSchedule(scope:first));XCTAssertFalse(enabled.refreshInFlight)
        XCTAssertEqual(state.withLock{$0.calls},1)
        let second=PlaybackCDNRouteHealthScope(networkClass:"cellular",networkGeneration:11)
        state.withLock{$0.scope=second}
        XCTAssertNil(enabled.automaticProfileAndSchedule(scope:second))
        let secondStarted=await Self.eventually{state.withLock{$0.calls==2}}
        XCTAssertTrue(secondStarted)
        Self.complete(state,.success(.init(province:"天津",operatorHint:.telecom)))
        let published=await Self.eventually{enabled.cachedProfile(scope:second)?.operatorHint == .telecom}
        XCTAssertTrue(published)
        XCTAssertEqual(enabled.automaticProfileAndSchedule(scope:second)?.province,"天津")
        XCTAssertNil(enabled.automaticProfileAndSchedule(scope:first))
        state.withLock{$0.now=4000}
        // TTL expiry is neutral, not a new same-generation request.
        XCTAssertNil(enabled.automaticProfileAndSchedule(scope:second));XCTAssertFalse(enabled.refreshInFlight)
        XCTAssertEqual(state.withLock{$0.calls},2)
    }
    func testExplicitDenialStopsEvenNewPathAndElapsedTime()async {
        let state=OSAllocatedUnfairLock(initialState:State()),lookup=Self.lookup(state)
        let first=state.withLock{$0.scope!}
        XCTAssertTrue(lookup.refreshIfNeeded())
        let started=await Self.eventually{state.withLock{$0.calls==1}}
        XCTAssertTrue(started)
        Self.complete(state,.denied)
        let denied=await Self.eventually{lookup.refreshDeniedForProcess && !lookup.refreshInFlight}
        XCTAssertTrue(denied)
        state.withLock{$0.now=100_000;$0.scope = .init(networkClass:"cellular",networkGeneration:12)}
        XCTAssertFalse(lookup.refreshIfNeeded())
        XCTAssertNil(lookup.cachedProfile(scope:first))
        XCTAssertEqual(state.withLock{$0.calls},1)
    }
}

final class PlaybackCDNRegionalPreferenceTests:XCTestCase {
    private let primary=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/test.mp4?sig=one%2Btwo")!
    private let local=URL(string:"https://cn-bj-cu-bcache-01.bilivideo.com/test.mp4?sig=second%2bvalue")!
    private let localCarrier=URL(string:"https://cn-bj-ct-bcache-02.bilivideo.com/test.mp4?sig=third")!
    private let neighbor=URL(string:"https://cn-tj-ct-bcache-03.bilivideo.com/test.mp4?sig=fourth")!
    private let other=URL(string:"https://cn-sh-ct-bcache-04.bilivideo.com/test.mp4?sig=fifth")!
    private let mcdn=URL(string:"https://node.mcdn.bilivideo.cn/test.mp4?sig=sixth")!
    private let scope=PlaybackCDNRouteHealthScope(networkClass:"wifi",networkGeneration:999)
    private var preferred:PlaybackCDNRegionalPreference {
        .configuration(regions:"bj,tj",carrier:"ct")!
    }
    private func route(_ alternatives:[URL], preference:PlaybackCDNRegionalPreference,
        requested:PlaybackCDNPreference = .automatic, hint:MPVDeclaredAutoHostHint = .none,
        failed:Set<String> = [], health:[String:PlaybackCDNRouteHealthSummary] = [:])->MPVDeclaredAutoRoutePlan {
        .resolve(primary:primary,backups:alternatives,requestedPreference:requested,hint:hint,scope:scope,
            liveFailedHosts:failed,healthSummary:{host,_ in health[host] ?? .empty(host:host)},
            isCellularNetwork:false,excludeBiliMCDN:true,regionalPreference:preference)
    }
    private func health(_ url:URL,trusted:Bool,failed:Bool=false,score:Double,
                        samples:Int?=nil,failures:Int?=0,slow:Int=0,buffering:Int=0)->PlaybackCDNRouteHealthSummary {
        .init(host:url.host!,trustedSamples:samples ?? (trusted ? 6:1),recentFailures:failed ? 2:0,
            goodStartups:trusted ? 6:1,slowStartups:slow,bufferingEvents:buffering,recentBufferingEvents:0,
            averageStartupMilliseconds:100,score:score,isDegraded:failed,isTrustedCandidate:trusted && !failed,
            totalFailures:failed ? 2:failures)
    }
    private func recordRegionalWitnesses(_ model:inout PlaybackCDNRouteHealthModel,url:URL,now:Date,
        scope:PlaybackCDNRouteHealthScope?=nil,proof:Bool=true,native:Bool=true,spacing:TimeInterval=12) {
        let scoped=scope ?? self.scope
        for index in 0..<3 {
            let sample=PlaybackCDNRouteHealthSample(host:url.host!,networkClass:scoped.networkClass,
                recordedAt:now.addingTimeInterval(-60+Double(index)*spacing),succeeded:true,isStartup:true,
                slowStartup:false,buffered:false,startupMilliseconds:120)
            model.record(sample,scope:scoped,now:now,cleanRegionalProofURL:proof ? url:nil)
        }
        if native {
            let sample=PlaybackCDNRouteHealthSample(host:url.host!,networkClass:scoped.networkClass,
                recordedAt:now.addingTimeInterval(-5),succeeded:true,isStartup:false,slowStartup:false,buffered:false,
                startupMilliseconds:nil,nativeVideoLegToFirstObservedBodyMilliseconds:95)
            model.record(sample,scope:scoped,now:now,cleanRegionalProofURL:proof ? url:nil)
        }
    }
    func testAutomaticLearnedAffinityRequiresActualCleanURLAndNativeBodyWithinSameLiveNetwork()throws{
        let now=Date(timeIntervalSince1970:200000)
        var model=PlaybackCDNRouteHealthModel()
        recordRegionalWitnesses(&model,url:local,now:now)
        let observed=model.learnedRegionalPreference(scope:scope,now:now)
        XCTAssertEqual(observed.learnedRouteAffinity?.region,"bj")
        XCTAssertEqual(observed.learnedRouteAffinity?.carrier,"cu")
        XCTAssertEqual(observed.storageValue,PlaybackCDNRegionalPreference.automatic.storageValue)
        XCTAssertEqual(route([neighbor,localCarrier,local,mcdn],preference:observed).orderedURLs,
            [local,localCarrier,primary,neighbor])
        let better=[primary.host!:health(primary,trusted:true,score:10),local.host!:health(local,trusted:true,score:50)]
        XCTAssertEqual(route([local],preference:observed,health:better).primaryURL,primary)
        let nearTie=[primary.host!:health(primary,trusted:true,score:10),local.host!:health(local,trusted:true,score:14)]
        XCTAssertEqual(route([local],preference:observed,health:nearTie).primaryURL,local)
        XCTAssertEqual(model.learnedRegionalPreference(scope:.init(networkClass:"wifi",networkGeneration:1000),now:now),.automatic)
        XCTAssertEqual(model.learnedRegionalPreference(scope:.init(networkClass:"cellular",networkGeneration:999),now:now),.automatic)
        XCTAssertEqual(model.learnedRegionalPreference(scope:scope,now:now.addingTimeInterval(7201)),.automatic)
        let persisted=try JSONDecoder().decode(PlaybackCDNRouteHealthModel.self,from:JSONEncoder().encode(model))
        XCTAssertEqual(persisted.learnedRegionalPreference(scope:scope,now:now),.automatic)
        // Distinct conflicting labels are not a physical-region lookup.
        recordRegionalWitnesses(&model,url:other,now:now)
        XCTAssertEqual(model.learnedRegionalPreference(scope:scope,now:now),.automatic)
    }
    func testAutomaticAffinityRejectsHostOnlyMCDNAndRepeatedNearInstantStartupEvents(){
        let now=Date(timeIntervalSince1970:200000)
        var model=PlaybackCDNRouteHealthModel()
        recordRegionalWitnesses(&model,url:local,now:now,proof:false)
        XCTAssertEqual(model.learnedRegionalPreference(scope:scope,now:now),.automatic)
        model=PlaybackCDNRouteHealthModel()
        recordRegionalWitnesses(&model,url:URL(string:"https://cn-bj-cu-bcache-01.bilivideo.com/test?os=mcdn")!,now:now)
        XCTAssertEqual(model.learnedRegionalPreference(scope:scope,now:now),.automatic)
        model=PlaybackCDNRouteHealthModel()
        recordRegionalWitnesses(&model,url:local,now:now,native:false)
        XCTAssertEqual(model.learnedRegionalPreference(scope:scope,now:now),.automatic)
        model=PlaybackCDNRouteHealthModel()
        recordRegionalWitnesses(&model,url:local,now:now,spacing:1)
        XCTAssertEqual(model.learnedRegionalPreference(scope:scope,now:now),.automatic)
        model=PlaybackCDNRouteHealthModel()
        recordRegionalWitnesses(&model,url:local,now:now)
        model.record(.init(host:local.host!,networkClass:scope.networkClass,recordedAt:now,succeeded:false,
            isStartup:false,slowStartup:false,buffered:false,startupMilliseconds:nil),
            scope:scope,now:now,cleanRegionalProofURL:local)
        XCTAssertEqual(model.learnedRegionalPreference(scope:scope,now:now),.automatic)
    }
    func testSharedVariantResolveOnlyConsultsLearnedPreferenceForActualDeclaredRegionalCandidate()throws{
        func data(_ backup:URL?)throws->PlayURLData {
            let backups=backup.map{["\($0.absoluteString)"]} ?? []
            let json:[String:Any]=["quality":80,"accept_quality":[80],"dash":[
                "video":[["id":80,"baseUrl":primary.absoluteString,"backupUrl":backups,
                    "bandwidth":1800000,"codecs":"avc1.640028","codecid":7,"width":1920,"height":1080,"frameRate":"30"]],
                "audio":[["id":30232,"baseUrl":primary.absoluteString,"bandwidth":128000,"codecs":"mp4a.40.2"]]]]
            return try JSONDecoder().decode(PlayURLData.self,from:JSONSerialization.data(withJSONObject:json))
        }
        let now=Date(timeIntervalSince1970:200000)
        var model=PlaybackCDNRouteHealthModel()
        recordRegionalWitnesses(&model,url:local,now:now)
        let learned=model.learnedRegionalPreference(scope:scope,now:now)
        var calls=0
        let provider:(PlaybackCDNRouteHealthScope)->PlaybackCDNRegionalPreference={ observed in
            XCTAssertEqual(observed,self.scope);calls+=1;return learned
        }
        XCTAssertEqual(SharedPlaybackVariantSelection.effectiveRegionalPreference(in:try data(nil),
            configured:.automatic,scope:scope,learned:provider),.automatic)
        XCTAssertEqual(SharedPlaybackVariantSelection.effectiveRegionalPreference(in:try data(local),
            configured:preferred,scope:scope,learned:provider),preferred)
        XCTAssertEqual(calls,0)
        let declared=try data(local)
        let resolved=SharedPlaybackVariantSelection.effectiveRegionalPreference(in:declared,
            configured:.automatic,scope:scope,learned:provider)
        XCTAssertEqual(calls,1);XCTAssertEqual(resolved,learned)
        let variants=SharedPlaybackVariantSelection.variants(from:declared,usesDeclaredAutomaticMPV:true,
            cdnPreference:.automatic,codecPreference:.init(codecOrder:[.h264]),requiresHardwareDecode:false,
            prefersBackupAudioURL:false,scope:scope,health:{host,_ in .empty(host:host)},isCellularNetwork:false,
            effectiveRegionalPreferenceOverride:resolved)
        XCTAssertEqual(variants.first?.videoURL,local)
        XCTAssertEqual(variants.first?.quality,80)
    }
    func testGeneratedProvinceDataAndDocumentedExactAliases(){
        XCTAssertEqual(RegionalProvinceData.provinces.count,31)
        XCTAssertEqual(RegionalProvinceData.provinceCode(providerLabel:"北京"),"bj")
        XCTAssertEqual(RegionalProvinceData.provinceCode(providerLabel:"北京市"),"bj")
        XCTAssertEqual(RegionalProvinceData.provinceCode(providerLabel:"新疆"),"xj")
        XCTAssertEqual(RegionalProvinceData.provinceCode(providerLabel:"內蒙古自治區"),"nm")
        XCTAssertNil(RegionalProvinceData.provinceCode(providerLabel:"unknown"))
        let beijing=RegionalProvinceData.provinces["bj"]!
        XCTAssertEqual(Set(beijing.adjacent),["tj","he"])
        XCTAssertTrue(Set(["sx","sd","nm"]).isSubset(of:Set(beijing.near)))
        XCTAssertEqual(RegionalProvinceData.geographicRank(origin:"bj",regionalLabel:"bj"),0)
        XCTAssertNotNil(RegionalProvinceData.geographicRank(origin:"bj",regionalLabel:"hbsjz"))
        XCTAssertNotNil(RegionalProvinceData.geographicRank(origin:"bj",regionalLabel:"sxty"))
        XCTAssertNil(RegionalProvinceData.geographicRank(origin:"bj",regionalLabel:"hb"))
        XCTAssertNil(RegionalProvinceData.geographicRank(origin:"bj",regionalLabel:"hn"))
        XCTAssertNil(RegionalProvinceData.geographicRank(origin:"bj",regionalLabel:"sx"))
        XCTAssertNil(RegionalProvinceData.geographicRank(origin:"bj",regionalLabel:"hbwh"))
        XCTAssertNil(RegionalProvinceData.geographicRank(origin:"gd",regionalLabel:"bj"))
        XCTAssertEqual(RegionalProvinceData.geographicRank(origin:"gd",regionalLabel:"gd"),0)
        for (code,province) in RegionalProvinceData.provinces {
            XCTAssertFalse(province.adjacent.contains(code));XCTAssertFalse(province.near.contains(code))
            XCTAssertTrue(Set(province.adjacent).isDisjoint(with:Set(province.near)))
            for neighbor in province.adjacent {
                XCTAssertTrue(RegionalProvinceData.provinces[neighbor]?.adjacent.contains(code)==true)
            }
        }
    }
    func testFirstPartyZoneCarrierAndGeographyOnlyInsideCleanDeclaredHealthTier(){
        let zone=PlaybackCDNRegionalPreference.automaticFromZone(.init(province:"北京",operatorHint:.unicom))!
        let heSame=URL(string:"https://cn-hbsjz-cu-01-01.bilivideo.com/test.mp4?sig=opaque")!
        let remoteSame=URL(string:"https://cn-sh-cu-01-01.bilivideo.com/test.mp4?sig=opaque")!
        let ambiguousOther=URL(string:"https://cn-hb-ct-01-01.bilivideo.com/test.mp4?sig=opaque")!
        let eligible=[neighbor,localCarrier,heSame,remoteSame,local,ambiguousOther,mcdn]
        let result=route(eligible,preference:zone)
        XCTAssertEqual(result.orderedURLs,[local,heSame,remoteSame,localCarrier,neighbor,primary,ambiguousOther])
        XCTAssertEqual(Set(result.orderedURLs),Set([primary]+eligible.filter{$0 != mcdn}))
        XCTAssertEqual(zone.rank(ambiguousOther),Int.max)
        // Same operator is only weak secondary evidence; trusted healthy
        // materially better UPOS and verified live hint remain authoritative.
        let faster=[primary.host!:health(primary,trusted:true,score:10),local.host!:health(local,trusted:true,score:50)]
        XCTAssertEqual(route([local],preference:zone,health:faster).primaryURL,primary)
        let nearTie=[primary.host!:health(primary,trusted:true,score:10),local.host!:health(local,trusted:true,score:14)]
        XCTAssertEqual(route([local],preference:zone,health:nearTie).primaryURL,local)
        XCTAssertEqual(route([local],preference:zone,hint:.init(preference:.cos,isFresh:true,ageSeconds:1)).primaryURL,primary)
        XCTAssertEqual(route([local],preference:zone,failed:[local.host!]).primaryURL,primary)
        XCTAssertEqual(zone.storageValue,PlaybackCDNRegionalPreference.automatic.storageValue)
        XCTAssertNil(PlaybackCDNRegionalPreference.automaticFromZone(.init(province:"unknown",operatorHint:nil)))
        let otherZone=PlaybackCDNRegionalPreference.automaticFromZone(.init(province:"上海",operatorHint:nil))!
        XCTAssertEqual(route([local,other],preference:otherZone).primaryURL,other)
        let onlyOperator=PlaybackCDNRegionalPreference.automaticFromZone(.init(province:nil,operatorHint:.mobile))!
        let cmcc=URL(string:"https://ec-jssz-cmcc-01-01.bilivideo.com/test.mp4")!
        XCTAssertEqual(route([local,cmcc],preference:onlyOperator).primaryURL,cmcc)
    }
    func testSharedAutomaticPreferenceUsesZoneBeforeObservedAndNeverConsultsOnManualOrNoDeclaration()throws{
        func data(_ backup:URL?)throws->PlayURLData {
            let backups=backup.map{[$0.absoluteString]} ?? []
            let json:[String:Any]=["quality":80,"accept_quality":[80],"dash":[
                "video":[["id":80,"baseUrl":primary.absoluteString,"backupUrl":backups,
                    "bandwidth":1800000,"codecs":"avc1.640028","codecid":7,"width":1920,"height":1080,"frameRate":"30"]],
                "audio":[["id":30232,"baseUrl":primary.absoluteString,"bandwidth":128000,"codecs":"mp4a.40.2"]]]]
            return try JSONDecoder().decode(PlayURLData.self,from:JSONSerialization.data(withJSONObject:json))
        }
        var zones=0,observations=0
        let observed=PlaybackCDNRegionalPreference(regionCodes:[],carrierCode:nil,
            learnedRouteAffinity:.init(region:"sh",carrier:"ct"))
        let lookup:(PlaybackCDNRouteHealthScope)->BiliFirstPartyZoneProfile?={current in
            XCTAssertEqual(current,self.scope);zones+=1
            return .init(province:"北京",operatorHint:.unicom)
        }
        let learned:(PlaybackCDNRouteHealthScope)->PlaybackCDNRegionalPreference={_ in observations+=1;return observed}
        XCTAssertEqual(SharedPlaybackVariantSelection.effectiveRegionalPreference(in:try data(nil),
            configured:.automatic,scope:scope,learned:learned,zone:lookup),.automatic)
        XCTAssertEqual(SharedPlaybackVariantSelection.effectiveRegionalPreference(in:try data(local),
            configured:preferred,scope:scope,learned:learned,zone:lookup),preferred)
        XCTAssertEqual(SharedPlaybackVariantSelection.effectiveRegionalPreference(in:try data(mcdn),
            configured:.automatic,scope:scope,learned:learned,zone:lookup),.automatic)
        XCTAssertEqual(zones,0);XCTAssertEqual(observations,0)
        let declared=try data(local)
        let selected=SharedPlaybackVariantSelection.effectiveRegionalPreference(in:declared,
            configured:.automatic,scope:scope,learned:learned,zone:lookup)
        XCTAssertEqual(zones,1);XCTAssertEqual(observations,0)
        XCTAssertEqual(selected.zoneRouteAffinity?.provinceCode,"bj")
        let variants=SharedPlaybackVariantSelection.variants(from:declared,usesDeclaredAutomaticMPV:true,
            cdnPreference:.automatic,codecPreference:.init(codecOrder:[.h264]),requiresHardwareDecode:false,
            prefersBackupAudioURL:false,scope:scope,health:{host,_ in .empty(host:host)},isCellularNetwork:false,
            effectiveRegionalPreferenceOverride:selected)
        XCTAssertEqual(variants.first?.videoURL,local);XCTAssertEqual(variants.first?.quality,80)
        let fields=selected.diagnosticFields(data:declared,videoStream:variants.first?.videoStream,
            audioStream:variants.first?.audioStream,progressiveVideo:false,plannedVideoURL:variants.first?.videoURL,
            plannedAudioURL:variants.first?.audioURL,excludeBiliMCDN:true,videoPolicyApplies:true,audioPolicyApplies:true)
        XCTAssertEqual(fields["videoRegionRankingSource"],"automaticFirstPartyZone")
        XCTAssertEqual(fields["videoEligibleZoneGeographicMatchCount"],"1")
        XCTAssertEqual(fields["videoEligibleZoneCarrierMatchCount"],"1")
        XCTAssertEqual(fields["videoZoneProvinceKnown"],"1")
        XCTAssertEqual(fields["videoZoneCarrierKnown"],"1")
        XCTAssertFalse(fields.values.contains(where:{$0=="bj" || $0=="cu" || $0.contains("https://") || $0.contains("北京")}))
        XCTAssertEqual(SharedPlaybackVariantSelection.effectiveRegionalPreference(in:declared,
            configured:.automatic,scope:scope,learned:learned,zone:{_ in nil}),observed)
        XCTAssertEqual(observations,1)
    }
    func testParseOnlyExplicitDomesticDeclaredRegionalLabel(){
        XCTAssertEqual(PlaybackCDNRegionalPreference.DeclaredRegion.parse(local)?.region,"bj")
        XCTAssertEqual(PlaybackCDNRegionalPreference.DeclaredRegion.parse(localCarrier)?.carrier,"ct")
        XCTAssertEqual(PlaybackCDNRegionalPreference.DeclaredRegion.parse(other)?.region,"sh")
        let ec=URL(string:"https://ec-jssz-ct-01-02.bilivideo.com/object")!
        XCTAssertEqual(PlaybackCDNRegionalPreference.DeclaredRegion.parse(ec)?.region,"jssz")
        XCTAssertEqual(PlaybackCDNRegionalPreference.DeclaredRegion.parse(ec)?.carrier,"ct")
        for carrier in ["cc","fx","se"] {
            XCTAssertEqual(PlaybackCDNRegionalPreference.DeclaredRegion.parse(
                URL(string:"https://cn-bj-\(carrier)-01-02.bilivideo.com/object")!)?.region,"bj")
        }
        let unsupported=[primary,mcdn,
            URL(string:"https://cn-hk-ct-bcache.bilivideo.com/test")!,
            URL(string:"https://cn-bj-ct-bcache.bilivideo.com.example.invalid/test")!,
            URL(string:"https://nested.cn-bj-ct-bcache.bilivideo.com/test")!,
            URL(string:"http://cn-bj-ct-bcache.bilivideo.com/test")!,
            URL(string:"https://user@cn-bj-ct-bcache.bilivideo.com/test")!,
            URL(string:"https://cn--ct-bcache.bilivideo.com/test")!,
            URL(string:"https://ec-jssz-ct-01-02.bilivideo.cn/test")!,
            URL(string:"https://ec-nested.cn-bj-ct-bcache.bilivideo.com/test")!,
            URL(string:"https://ec-jssz-ct-01-02.bilivideo.com/test?os=mcdn")!,
            URL(string:"https://xx-jssz-ct-01-02.bilivideo.com/test")!]
        for url in unsupported {XCTAssertNil(PlaybackCDNRegionalPreference.DeclaredRegion.parse(url))}
    }
    func testSeparateNetworkProfileConfigAndExactScope(){
        let name="regional-tests-"+UUID().uuidString
        let defaults=UserDefaults(suiteName:name)!
        defer{defaults.removePersistentDomain(forName:name)}
        XCTAssertEqual(PlaybackCDNRegionalPreference.stored(for:.local,defaults:defaults),.automatic)
        let generic=PlaybackCDNRegionalPreference.configuration(regions:" SH, NJ, sh ",carrier:" CU ")!
        XCTAssertEqual(generic.regionCodes,["sh","nj"])
        XCTAssertEqual(generic.carrierCode,"cu")
        generic.save(for:.local,defaults:defaults)
        preferred.save(for:.cellular,defaults:defaults)
        let wifi=SharedDeclaredPlaybackNetworkSelection.current(defaults:defaults,isCellularNetwork:false)
        let cell=SharedDeclaredPlaybackNetworkSelection.current(defaults:defaults,isCellularNetwork:true)
        XCTAssertEqual(wifi.regionalPreference,generic)
        XCTAssertEqual(cell.regionalPreference,preferred)
        XCTAssertFalse(wifi.permits(cell))
        XCTAssertTrue(wifi.permits(wifi))
        let manual=SharedDeclaredPlaybackNetworkSelection(mode:PlaybackCDNPreference.baseURL.rawValue,customHost:nil,
            protocolFamily:"automatic",regionalPreference:generic)
        XCTAssertEqual(manual.regionalPreference,.automatic)
        XCTAssertNil(PlaybackCDNRegionalPreference.configuration(regions:"",carrier:"ct"))
        XCTAssertNil(PlaybackCDNRegionalPreference.configuration(regions:"bj,,tj",carrier:"ct"))
        XCTAssertNil(PlaybackCDNRegionalPreference.configuration(regions:"hk",carrier:""))
        XCTAssertEqual(PlaybackCDNRegionalPreference.configuration(regions:"",carrier:""),.automatic)
    }
    func testUnknownRegionOnlyReordersExactExistingSignedCandidates(){
        let list=[other,neighbor,local,localCarrier,mcdn]
        let automatic=route(list,preference:.automatic)
        let selected=route(list,preference:preferred)
        XCTAssertEqual(automatic.orderedURLs,[primary,other,neighbor,local,localCarrier])
        XCTAssertEqual(selected.orderedURLs,[localCarrier,local,neighbor,primary,other])
        XCTAssertEqual(Set(selected.orderedURLs.map(\.absoluteString)),Set(automatic.orderedURLs.map(\.absoluteString)))
        XCTAssertEqual(selected.regionalStatus,"selectedDeclared")
        XCTAssertEqual(selected.anchored(at:primary).regionalStatus,"availableNotSelected")
        XCTAssertEqual(selected.excludingFailedURLs([localCarrier,local,neighbor]).regionalStatus,"otherRegionOnly")
        let unavailable=route([other,mcdn],preference:preferred)
        XCTAssertEqual(unavailable.orderedURLs,[primary,other])
        XCTAssertEqual(unavailable.regionalStatus,"otherRegionOnly")
    }
    func testKnownHealthAndVerifiedLiveHintOutrankRegionalPreference(){
        let result=route([local,neighbor,other],preference:preferred,
            failed:[local.host!],health:[primary.host!:health(primary,trusted:true,score:10),
                neighbor.host!:health(neighbor,trusted:true,score:200)])
        XCTAssertEqual(result.orderedURLs,[primary,neighbor,other,local])
        let tie=route([local],preference:preferred,
            health:[primary.host!:health(primary,trusted:true,score:10),local.host!:health(local,trusted:true,score:10)])
        XCTAssertEqual(tie.primaryURL,local)
        // Single clean <180ms sample qualifies for Tier 0 and outranks an unmeasured 0-sample regional host.
        let partial=route([local],preference:preferred,health:[primary.host!:health(primary,trusted:false,score:100)])
        XCTAssertEqual(partial.primaryURL,primary)
        let live=route([local],preference:preferred,hint:.init(preference:.cos,isFresh:true,ageSeconds:1))
        XCTAssertEqual(live.primaryURL,primary)
        XCTAssertEqual(route([local],preference:preferred,requested:.baseURL).primaryURL,primary)
    }
    func testAdjacentScoreTiesCannotChainAcrossAnchorBoundary() {
        // Old comparator creates primary < local < neighbor < primary.
        let h=[primary.host!:health(primary,trusted:true,score:100.012),
               local.host!:health(local,trusted:true,score:100.006),
               neighbor.host!:health(neighbor,trusted:true,score:100.000)]
        XCTAssertEqual(route([local,neighbor],preference:.automatic,health:h).orderedURLs,[local,neighbor,primary])
        XCTAssertEqual(route([neighbor,local],preference:.automatic,health:h).orderedURLs,[neighbor,local,primary])
        let permutations=[[primary,local,neighbor],[primary,neighbor,local],[local,primary,neighbor],
                          [local,neighbor,primary],[neighbor,primary,local],[neighbor,local,primary]]
        for order in permutations {
            let actual=MPVDeclaredAutoRoutePlan.resolve(primary:order[0],backups:Array(order.dropFirst()),
                requestedPreference:.automatic,scope:scope,healthSummary:{host,_ in h[host] ?? .empty(host:host)},
                isCellularNetwork:false,excludeBiliMCDN:true,regionalPreference:.automatic)
            XCTAssertEqual(actual.orderedURLs,order.filter{$0 != primary}+[primary])
        }
        // Configured clean preference uses the wider minimum-anchored band.
        let h2=[primary.host!:health(primary,trusted:true,score:100.000),
                neighbor.host!:health(neighbor,trusted:true,score:100.006),
                localCarrier.host!:health(localCarrier,trusted:true,score:100.012)]
        XCTAssertEqual(route([localCarrier,neighbor],preference:preferred,health:h2).orderedURLs,
            [localCarrier,neighbor,primary])
        // Degraded routes also use disjoint score groups but never region priority.
        let degraded=[primary.host!:health(primary,trusted:false,failed:true,score:100.012),
                      local.host!:health(local,trusted:false,failed:true,score:100.006),
                      neighbor.host!:health(neighbor,trusted:false,failed:true,score:100.000)]
        XCTAssertEqual(route([local,neighbor],preference:preferred,health:degraded).orderedURLs,[local,neighbor,primary])
    }
    func testNonfiniteHealthScoresKeepExactDeterministicSecondaryOrder() {
        let h=[primary.host!:health(primary,trusted:true,score:.nan),
               local.host!:health(local,trusted:true,score:.infinity),
               neighbor.host!:health(neighbor,trusted:true,score:100)]
        XCTAssertEqual(route([local,neighbor],preference:.automatic,health:h).orderedURLs,[neighbor,primary,local])
        XCTAssertEqual(route([local,neighbor],preference:preferred,health:h).orderedURLs,[neighbor,local,primary])
    }

    func testConfiguredRegionalCleanTrustedSixPointBandIsAnchoredAndDeterministic() {
        let permutations=[[primary,localCarrier,neighbor],[primary,neighbor,localCarrier],
            [localCarrier,primary,neighbor],[localCarrier,neighbor,primary],[neighbor,primary,localCarrier],[neighbor,localCarrier,primary]]
        // Only the actual clean 30.0 point band qualifies, not chained near ties.
        let h=[primary.host!:health(primary,trusted:true,score:100),
               neighbor.host!:health(neighbor,trusted:true,score:130),
               localCarrier.host!:health(localCarrier,trusted:true,score:130.5)]
        for order in permutations {
            func actual(_ preference:PlaybackCDNRegionalPreference)->[URL] {
                MPVDeclaredAutoRoutePlan.resolve(primary:order[0],backups:Array(order.dropFirst()),
                    requestedPreference:.automatic,scope:scope,healthSummary:{host,_ in h[host] ?? .empty(host:host)},
                    isCellularNetwork:false,excludeBiliMCDN:true,regionalPreference:preference).orderedURLs
            }
            XCTAssertEqual(actual(preferred),[neighbor,primary,localCarrier])
            XCTAssertEqual(actual(.automatic),[primary,neighbor,localCarrier])
        }
        let material=[primary.host!:health(primary,trusted:true,score:100),
                      local.host!:health(local,trusted:true,score:130.0001)]
        XCTAssertEqual(route([local],preference:preferred,health:material).primaryURL,primary)
        let atBoundary=[primary.host!:health(primary,trusted:true,score:100),
                        local.host!:health(local,trusted:true,score:130)]
        XCTAssertEqual(route([local],preference:preferred,health:atBoundary).primaryURL,local)
        for adverse in [health(local,trusted:true,score:101,failures:1),
                        health(local,trusted:true,score:101,slow:1),
                        health(local,trusted:true,score:101,buffering:1),
                        health(local,trusted:true,score:101,failures:nil)] {
            XCTAssertEqual(route([local],preference:preferred,
                health:[primary.host!:health(primary,trusted:true,score:100),local.host!:adverse]).primaryURL,primary)
        }
    }
    func testSparseSuccessfulRegionalCandidatesPromoteWithoutPromotingNegativeEvidence() {
        for count in 1...2 {
            let clean=health(local,trusted:false,score:99,samples:count)
            XCTAssertEqual(route([local],preference:preferred,health:[local.host!:clean]).primaryURL,local)
            XCTAssertEqual(route([local],preference:.automatic,health:[local.host!:clean]).primaryURL,local)
        }
        for adverse in [health(local,trusted:false,score:99,failures:1),
                        health(local,trusted:false,score:99,slow:1),
                        health(local,trusted:false,score:99,buffering:1),
                        health(local,trusted:false,score:99,failures:nil)] {
            XCTAssertEqual(route([local],preference:preferred,health:[local.host!:adverse]).primaryURL,primary)
        }
    }
    func testRegionalDiagnosticsDistinguishRawSpecEligibilityAndNeverLeakURL()throws {
        let excluded=URL(string:"https://cn-bj-ct-01-02.bilivideo.com/private?os=mcdn&sig=secret")!
        let ec=URL(string:"https://ec-jssz-ct-01-02.bilivideo.com/hidden?sig=secret")!
        let json=try JSONSerialization.data(withJSONObject:["quality":80,"dash":[
            "video":[["id":80,"baseUrl":primary.absoluteString,"backupUrl":[neighbor.absoluteString,excluded.absoluteString,neighbor.absoluteString]],
                     ["id":64,"baseUrl":localCarrier.absoluteString,"backupUrl":[ec.absoluteString]]],
            "audio":[["id":30232,"baseUrl":primary.absoluteString,"backupUrl":[other.absoluteString,excluded.absoluteString]],
                     ["id":30216,"baseUrl":localCarrier.absoluteString,"backupUrl":[ec.absoluteString]]]]])
        let data=try JSONDecoder().decode(PlayURLData.self,from:json)
        let video=try XCTUnwrap(data.dash?.video?.first),audio=try XCTUnwrap(data.dash?.audio?.first)
        let fields=preferred.diagnosticFields(data:data,videoStream:video,audioStream:audio,progressiveVideo:false,
            plannedVideoURL:neighbor,plannedAudioURL:primary,excludeBiliMCDN:true,videoPolicyApplies:true,audioPolicyApplies:true)
        XCTAssertEqual(fields["videoRawRegionalCount"],"4")
        XCTAssertEqual(fields["videoRawMatchedRegionalCount"],"3")
        XCTAssertEqual(fields["videoSpecRegionalCount"],"2")
        XCTAssertEqual(fields["videoEligibleRegionalCount"],"1")
        XCTAssertEqual(fields["videoEligibleMatchedRegionalCount"],"1")
        XCTAssertEqual(fields["videoRegionPreferenceStatus"],"plannedSelectedDeclared")
        XCTAssertEqual(fields["audioRawRegionalCount"],"4")
        XCTAssertEqual(fields["audioSpecMatchedRegionalCount"],"1")
        XCTAssertEqual(fields["audioEligibleMatchedRegionalCount"],"0")
        XCTAssertEqual(fields["audioRegionPreferenceStatus"],"matchedPolicyExcluded")
        XCTAssertEqual(preferred.status(for:[primary],selected:primary),"noDeclaredRegional")
        XCTAssertEqual(preferred.status(for:[other],selected:other),"otherRegionOnly")
        XCTAssertEqual(preferred.status(for:[neighbor],selected:primary),"availableNotSelected")
        let automatic=PlaybackCDNRegionalPreference.automatic.diagnosticFields(data:data,videoStream:video,audioStream:audio,
            progressiveVideo:false,plannedVideoURL:primary,plannedAudioURL:primary,excludeBiliMCDN:true,
            videoPolicyApplies:true,audioPolicyApplies:true)
        XCTAssertEqual(automatic["videoRawRegionalCount"],"4")
        XCTAssertEqual(automatic["videoRawMatchedRegionalCount"],"0")
        XCTAssertEqual(automatic["videoRegionPreferenceStatus"],"automatic")
        let inactive=preferred.diagnosticFields(data:data,videoStream:video,audioStream:audio,progressiveVideo:false,
            plannedVideoURL:primary,plannedAudioURL:primary,excludeBiliMCDN:true,videoPolicyApplies:false,audioPolicyApplies:false)
        XCTAssertEqual(inactive["videoRegionPreferenceStatus"],"policyInactive")
        let explicitBackup=preferred.diagnosticFields(data:data,videoStream:video,audioStream:audio,progressiveVideo:false,
            plannedVideoURL:neighbor,plannedAudioURL:primary,excludeBiliMCDN:true,videoPolicyApplies:true,audioPolicyApplies:false)
        XCTAssertEqual(explicitBackup["videoRegionPreferenceStatus"],"plannedSelectedDeclared")
        XCTAssertEqual(explicitBackup["audioRegionPreferenceStatus"],"policyInactive")
        XCTAssertEqual(explicitBackup["audioRawRegionalCount"],fields["audioRawRegionalCount"])
        XCTAssertEqual(explicitBackup["audioSpecRegionalCount"],fields["audioSpecRegionalCount"])
        let listenAudio=try XCTUnwrap(data.dash?.audio?.last)
        XCTAssertNotEqual(listenAudio,audio)
        let listen=preferred.diagnosticFields(data:data,videoStream:nil,audioStream:listenAudio,progressiveVideo:false,
            plannedVideoURL:nil,plannedAudioURL:localCarrier,excludeBiliMCDN:true,videoPolicyApplies:false,audioPolicyApplies:true)
        XCTAssertEqual(listen["videoRawRegionalCount"],fields["videoRawRegionalCount"])
        XCTAssertEqual(listen["videoSpecRegionalCount"],"0")
        XCTAssertEqual(listen["videoRegionPreferenceStatus"],"policyInactive")
        XCTAssertEqual(listen["audioRawRegionalCount"],fields["audioRawRegionalCount"])
        XCTAssertEqual(listen["audioSpecRegionalCount"],"2")
        XCTAssertEqual(listen["audioEligibleMatchedRegionalCount"],"1")
        XCTAssertEqual(listen["audioRegionPreferenceStatus"],"plannedSelectedDeclared")
        let allValues=[fields,automatic,inactive,explicitBackup,listen].flatMap{Array($0.values)}.joined(separator:" ")
        for raw in ["https://","bilivideo.com","secret","private","hidden","sig="] { XCTAssertFalse(allValues.contains(raw)) }
    }

    @MainActor func testInitialRegionalEvidenceCannotBeOverwrittenByRetry() throws {
        let base=CACurrentMediaTime()-1
        var rows=[[String:String]]()
        let ledger=StartupTapMeasurementLedger(clock:{base+1},eventSink:{rows.append($0)})
        let owner=UUID()
        let intent=try XCTUnwrap(ledger.begin(bvid:"BVRegionFixture",cid:7,source:"homeCard",at:base,ownerID:owner))
        XCTAssertEqual(ledger.claim(bvid:intent.bvid,cid:7,at:base+0.01,ownerID:owner),intent)
        XCTAssertTrue(ledger.bind(intent,bvid:intent.bvid,cid:7))
        ledger.initialRegionalEvidence(intent,values:["videoRegionPreferenceStatus":"plannedSelectedDeclared","videoSpecRegionalCount":"2"])
        ledger.initialRegionalEvidence(intent,values:["videoRegionPreferenceStatus":"noDeclaredRegional","videoSpecRegionalCount":"0"])
        let first=try XCTUnwrap(ledger.beginAttempt(intent,bvid:intent.bvid))
        XCTAssertEqual(rows.last?["regionalEvidenceScope"],"initialPlannedManifest")
        XCTAssertEqual(rows.last?["videoSpecRegionalCount"],"2")
        ledger.initialRegionalEvidence(intent,values:["videoRegionPreferenceStatus":"policyInactive","videoSpecRegionalCount":"1"])
        let retry=try XCTUnwrap(ledger.beginAttempt(intent,bvid:intent.bvid))
        XCTAssertNotEqual(first,retry)
        XCTAssertEqual(rows.last(where:{$0["phase"]=="attemptEnded"})?["videoSpecRegionalCount"],"2")
        XCTAssertEqual(rows.last?["videoRegionPreferenceStatus"],"plannedSelectedDeclared")
        XCTAssertEqual(rows.last?["videoSpecRegionalCount"],"2")
        let next=try XCTUnwrap(ledger.begin(bvid:"BVNextFixture",cid:8,source:"homeCard",at:base+0.1,ownerID:owner))
        XCTAssertEqual(ledger.claim(bvid:next.bvid,cid:8,at:base+0.11,ownerID:owner),next)
        XCTAssertTrue(ledger.bind(next,bvid:next.bvid,cid:8))
        _=try XCTUnwrap(ledger.beginAttempt(next,bvid:next.bvid))
        ledger.initialRegionalEvidence(next,values:["videoSpecRegionalCount":"9"])
        _=try XCTUnwrap(ledger.beginAttempt(next,bvid:next.bvid))
        XCTAssertNil(rows.last?["regionalEvidenceScope"])
        XCTAssertNil(rows.last?["videoSpecRegionalCount"])
    }

    func testMixedProbeScoresUseStrictOrderAcrossAllCompletionPermutations() {
        func result(_ p:PlaybackCDNPreference,_ ms:Int,_ kbps:Double?)->PlaybackCDNProbeResult {
            .init(preference:p,elapsedMilliseconds:ms,didSucceed:true,errorDescription:nil,
                  probeMode:.realPlaybackURL,downloadKilobytesPerSecond:kbps)
        }
        func orders(_ a:PlaybackCDNProbeResult,_ b:PlaybackCDNProbeResult,_ c:PlaybackCDNProbeResult)->[[PlaybackCDNProbeResult]] {
            [[a,b,c],[a,c,b],[b,a,c],[b,c,a],[c,a,b],[c,b,a]]
        }
        // Native old comparator: A<B, B<C, C<A via near-score ties and elapsed.
        let a=result(.ali,130,(130-100.8)*64), b=result(.cos,140,(140-100.4)*64), c=result(.hw,150,(150-100.0)*64)
        for input in orders(a,b,c) {
            XCTAssertEqual(PlaybackCDNProbeService.sortedResults(input).map(\.preference),[.cos,.hw,.ali])
        }
        // Actual measured throughput remains ahead of latency-only; unknown is not scored as 0.
        let m=result(.ali,35,1200), u=result(.cos,45,nil), f=result(.hw,55,10240)
        for input in orders(m,u,f) {
            XCTAssertEqual(PlaybackCDNProbeService.sortedResults(input).map(\.preference),[.hw,.ali,.cos])
        }
        let ties=[result(.cos,45,nil),result(.hw,45,nil)]
        XCTAssertEqual(PlaybackCDNProbeService.sortedResults(ties),PlaybackCDNProbeService.sortedResults(Array(ties.reversed())))
        let throttled=result(.cos,1,64), invalid=result(.hw,0,.nan)
        XCTAssertEqual(PlaybackCDNProbeService.sortedResults([throttled,m,invalid]).map(\.preference),[.ali,.cos,.hw])
    }
    func testCancelledProbeBatchDoesNotScheduleFirstWave() async {
        let started=OSAllocatedUnfairLock(initialState:0),progress=OSAllocatedUnfairLock(initialState:0)
        let task=Task {
            withUnsafeCurrentTask{$0?.cancel()}
            return await PlaybackCDNProbeService.runBoundedProbes(candidates:[.ali,.cos,.hw],maxConcurrency:2,
                operation:{p in started.withLock{$0+=1};return .init(preference:p,elapsedMilliseconds:10,didSucceed:true,errorDescription:nil)},
                onProgress:{_ in progress.withLock{$0+=1}})
        }
        let values=await task.value
        XCTAssertTrue(values.isEmpty);XCTAssertEqual(started.withLock{$0},0);XCTAssertEqual(progress.withLock{$0},0)
    }
    func testCancellationFromProgressDropsOtherCompletionsAndDoesNotRefill() async {
        let started=OSAllocatedUnfairLock(initialState:0),progress=OSAllocatedUnfairLock(initialState:0)
        let task=Task {
            await PlaybackCDNProbeService.runBoundedProbes(candidates:[.ali,.cos,.hw,.bd],maxConcurrency:2,
                operation:{p in started.withLock{$0+=1};return .init(preference:p,elapsedMilliseconds:10,didSucceed:true,errorDescription:nil)},
                onProgress:{_ in progress.withLock{$0+=1};withUnsafeCurrentTask{$0?.cancel()}})
        }
        let values=await task.value
        XCTAssertEqual(values.count,1);XCTAssertEqual(progress.withLock{$0},1)
        XCTAssertLessThanOrEqual(started.withLock{$0},2)
    }

    func testAudioOrdersOnlySameRepresentationUnknownSlotsAndPreservesExplicitBackup()throws{
        let json=try JSONSerialization.data(withJSONObject:["id":30232,"baseUrl":primary.absoluteString,
            "backupUrl":[other.absoluteString,local.absoluteString,mcdn.absoluteString],
            "bandwidth":128000,"codecs":"mp4a.40.2"])
        let stream=try JSONDecoder().decode(DASHStream.self,from:json)
        func plan(common:String?=nil,backup:Bool=false,failed:Set<String> = [],automatic:Bool=true,
                  summaries:[String:PlaybackCDNRouteHealthSummary]=[:])->MPVDeclaredAudioCandidatePlanner.Plan {
            MPVDeclaredAudioCandidatePlanner.plan(selectedStream:stream,selectedURL:primary,advertised:[stream],
                isAutomaticSelection:automatic,scope:scope,knownFailedHosts:failed,
                preferredHealthyVideoHost:common,prefersBackupAudioURL:backup,
                healthSummary:{host,_ in summaries[host] ?? .empty(host:host)},isCellularNetwork:false,excludeBiliMCDN:true,
                regionalPreference:preferred)
        }
        XCTAssertEqual(plan().runnableURLs,[local,primary,other])
        XCTAssertEqual(plan(summaries:[local.host!:health(local,trusted:false,score:100,samples:2)]).runnableURLs,
            [local,primary,other])
        XCTAssertEqual(plan(summaries:[local.host!:health(local,trusted:false,score:100,failures:1)]).runnableURLs,
            [primary,other,local])
        XCTAssertEqual(plan(common:primary.host).runnableURLs,[primary,local,other])
        XCTAssertEqual(plan(backup:true).runnableURLs,[other,local,primary])
        XCTAssertEqual(plan(failed:[local.host!]).runnableURLs,[primary,other])
        XCTAssertEqual(plan(failed:[local.host!]).knownFailedURLs,[local])
        XCTAssertEqual(plan(automatic:false).runnableURLs,[primary])
    }
    func testAudioTrustedCleanRespectsRegionalSixPointBandAndHealthDominance()throws{
        func makeStream(_ urls:[URL])throws->DASHStream {
            let json=try JSONSerialization.data(withJSONObject:["id":30232,"baseUrl":urls[0].absoluteString,
                "backupUrl":urls.dropFirst().map(\.absoluteString),
                "bandwidth":128000,"codecs":"mp4a.40.2"])
            return try JSONDecoder().decode(DASHStream.self,from:json)
        }
        func plan(_ urls:[URL],preference:PlaybackCDNRegionalPreference=preferred,backup:Bool=false,
                  summaries:[String:PlaybackCDNRouteHealthSummary])throws->[URL] {
            let stream=try makeStream(urls)
            return MPVDeclaredAudioCandidatePlanner.plan(selectedStream:stream,selectedURL:urls[0],advertised:[stream],
                isAutomaticSelection:true,scope:scope,knownFailedHosts:[],
                preferredHealthyVideoHost:nil,prefersBackupAudioURL:backup,
                healthSummary:{host,_ in summaries[host] ?? .empty(host:host)},
                isCellularNetwork:false,excludeBiliMCDN:true,regionalPreference:preference).runnableURLs
        }
        // 1) Two clean tier1TrustedClean audio candidates within cleanTrustedScoreBand (30.0)
        // prefer the carrier/region-matched cn-* host across input permutations and cannot chain past anchor+30.0.
        let anchoredSummaries=[
            other.host!:health(other,trusted:true,score:100),
            neighbor.host!:health(neighbor,trusted:true,score:130),
            localCarrier.host!:health(localCarrier,trusted:true,score:130.5)
        ]
        for order in [[other,localCarrier,neighbor],[other,neighbor,localCarrier],
                      [localCarrier,other,neighbor],[localCarrier,neighbor,other],
                      [neighbor,other,localCarrier],[neighbor,localCarrier,other]] {
            XCTAssertEqual(try plan(order,preference:preferred,summaries:anchoredSummaries),
                [neighbor,other,localCarrier])
            XCTAssertEqual(try plan(order,preference:.automatic,summaries:anchoredSummaries),
                [other,neighbor,localCarrier])
        }
        // Within 30.0 band: localCarrier (bj+ct) beats local (bj+cu) and farther other (sh+ct).
        let inBand=[
            other.host!:health(other,trusted:true,score:100),
            local.host!:health(local,trusted:true,score:118),
            localCarrier.host!:health(localCarrier,trusted:true,score:125.5)
        ]
        XCTAssertEqual(try plan([other,local,localCarrier],preference:preferred,summaries:inBand),
            [localCarrier,local,other])
        // Explicit backup-audio preference keeps declared backup order without regional re-ranking.
        XCTAssertEqual(try plan([other,local,localCarrier],preference:preferred,backup:true,summaries:inBand),
            [local,localCarrier,other])
        // 2) Beyond cleanTrustedScoreBand (> 30.0): faster/higher-scored candidate wins.
        let outOfBand=[
            other.host!:health(other,trusted:true,score:100),
            localCarrier.host!:health(localCarrier,trusted:true,score:130.0001)
        ]
        XCTAssertEqual(try plan([other,localCarrier],preference:preferred,summaries:outOfBand),
            [other,localCarrier])
        // 3) Adverse health (failures/slow/buffering/unproved totalFailures) never overrides a clean candidate.
        for adverse in [health(localCarrier,trusted:true,score:101,failures:1),
                        health(localCarrier,trusted:true,score:101,slow:1),
                        health(localCarrier,trusted:true,score:101,buffering:1),
                        health(localCarrier,trusted:true,score:101,failures:nil)] {
            let summaries=[other.host!:health(other,trusted:true,score:100),localCarrier.host!:adverse]
            XCTAssertEqual(try plan([other,localCarrier],preference:preferred,summaries:summaries),
                [other,localCarrier])
        }
    }
    func testObjectFailureDoesNotBecomeNetworkHostFailure(){
        for status in [302,403,404,503] {
            let result=PlaybackCDNProbeResult(preference:.cos,elapsedMilliseconds:12,didSucceed:false,errorDescription:nil,
                probeMode:.realPlaybackURL,httpStatusCode:status,
                failureKind:status==503 ? .httpServerOrTimeout:.httpObjectOrPolicy)
            XCTAssertFalse(result.isHostLevelTransportFailure)
        }
        let hostFailure=PlaybackCDNProbeResult(preference:.cos,elapsedMilliseconds:12,didSucceed:false,errorDescription:nil,
            probeMode:.realPlaybackURL,failureKind:.transportHostFailure)
        XCTAssertTrue(hostFailure.isHostLevelTransportFailure)
    }
}

#if !os(macOS)
extension PlaybackCDNRegionalPreferenceTests {
    @MainActor func testMobileRegionalFallbackKeepsSignedQualityAndCodecOrder()throws{
        let primaryVideo="https://cn-xy-cu-fixture.bilivideo.com/video-hevc.m4s"
        let baseFallback="https://cn-xy-cu-fixture.bilivideo.com/video-avc.m4s"
        let regionalFallback="https://cn-zz-ct-fixture.bilivideo.com/video-avc.m4s?sig=video%2Btoken"
        let baseProgressive="https://cn-xy-cu-fixture.bilivideo.com/video.mp4"
        let regionalProgressive="https://cn-zz-ct-fixture.bilivideo.com/video.mp4?sig=progressive%2Btoken"
        let json=Data("""
        {"quality":80,"accept_quality":[80],"dash":{"video":[
          {"id":80,"baseUrl":"\(primaryVideo)","bandwidth":1800000,"codecs":"hev1.1.6.L120.90","codecid":12,"width":1920,"height":1080,"frameRate":"30"},
          {"id":80,"baseUrl":"\(baseFallback)","backupUrl":["\(regionalFallback)"],"bandwidth":1600000,"codecs":"avc1.640028","codecid":7,"width":1920,"height":1080,"frameRate":"30"}
        ],"audio":[{"id":30232,"baseUrl":"https://cn-xy-cu-fixture.bilivideo.com/audio.m4s","bandwidth":128000,"codecs":"mp4a.40.2"}]},
        "durl":[{"url":"\(baseProgressive)","backup_url":["\(regionalProgressive)"]}]}
        """.utf8)
        let data=try JSONDecoder().decode(PlayURLData.self,from:json)
        let codec=VideoCodecPreference(codecOrder:[.hevc,.h264])
        let regional=PlaybackCDNRegionalPreference.configuration(regions:"zz",carrier:"ct")!
        let startup=try XCTUnwrap(MPVDeclaredAutoVariantBuilder.playVariants(from:data,hint:.none,scope:scope,
            codecPreference:codec,requiresHardwareDecode:false,prefersBackupAudioURL:false,
            healthSummary:{host,_ in .empty(host:host)},isCellularNetwork:false)
            .first{$0.videoStream?.videoCodecFamily == .hevc})
        let alternate=try XCTUnwrap(HLSVideoRenditionPlanner.codecFallbackVariant(startupVariant:startup,
            playURLData:data,cdnPreference:.automatic,codecPreference:codec,
            declaredAutoHint:MPVDeclaredAutoHostHint.none,regionalPreference:regional))
        XCTAssertEqual(alternate.videoURL?.absoluteString,regionalFallback)
        XCTAssertEqual(alternate.quality,startup.quality)
        XCTAssertEqual(alternate.audioURL,startup.audioURL)
        let progressive=try XCTUnwrap(HLSVideoRenditionPlanner.progressiveFallbackVariant(startupVariant:startup,
            playURLData:data,cdnPreference:.automatic,codecPreference:codec,
            declaredAutoHint:MPVDeclaredAutoHostHint.none,regionalPreference:regional))
        XCTAssertEqual(progressive.videoURL?.absoluteString,regionalProgressive)
        XCTAssertEqual(progressive.quality,startup.quality)
        let afterHostFailure=try XCTUnwrap(HLSVideoRenditionPlanner.codecFallbackVariant(startupVariant:startup,
            playURLData:data,cdnPreference:.automatic,codecPreference:codec,
            declaredAutoHint:MPVDeclaredAutoHostHint.none,liveFailedHosts:["cn-zz-ct-fixture.bilivideo.com"],
            regionalPreference:regional))
        XCTAssertEqual(afterHostFailure.videoURL?.absoluteString,baseFallback)
    }
}
#endif
