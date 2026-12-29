import XCTest
import os
import QuartzCore
#if os(macOS)
@testable import CiliciliMac
#else
@testable import bili
#endif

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
        let partial=route([local],preference:preferred,health:[primary.host!:health(primary,trusted:false,score:100)])
        XCTAssertEqual(partial.primaryURL,local)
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
        // Only the actual clean 6.0 point band qualifies, not chained near ties.
        let h=[primary.host!:health(primary,trusted:true,score:100),
               neighbor.host!:health(neighbor,trusted:true,score:106),
               localCarrier.host!:health(localCarrier,trusted:true,score:106.5)]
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
                      local.host!:health(local,trusted:true,score:106.0001)]
        XCTAssertEqual(route([local],preference:preferred,health:material).primaryURL,primary)
        let atBoundary=[primary.host!:health(primary,trusted:true,score:100),
                        local.host!:health(local,trusted:true,score:106)]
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
            XCTAssertEqual(route([local],preference:.automatic,health:[local.host!:clean]).primaryURL,primary)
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
