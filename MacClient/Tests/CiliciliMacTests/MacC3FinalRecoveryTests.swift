import Foundation
import XCTest
@testable import CiliciliMac

final class MacC3FinalRecoveryTests:XCTestCase {
    typealias Policy=MacExperimentalAudioRecoveryPolicy
    func testProductionReadyOnlyPolicyDoesNotAdmitPendingTail() {
        typealias Gate=MacReadyAudioHandoffPolicy
        XCTAssertTrue(Gate.permitsReservation(ready:true,pending:false,production:true))
        XCTAssertFalse(Gate.permitsReservation(ready:false,pending:true,production:true))
        XCTAssertFalse(Gate.permitsReservation(ready:false,pending:false,production:true))
        XCTAssertTrue(Gate.permitsReservation(ready:false,pending:true,production:false))
        XCTAssertFalse(Gate.permitsReservation(ready:false,pending:false,production:false))
    }

    func testProductionPinnedVideoMustBeExactFirstAndHaveActualReusableExpiry() {
        let now=Date(timeIntervalSince1970:2_000_000_000)
        let first=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/video.m4s?deadline=2000000091")!
        let alternate=URL(string:"https://upos-sz-mirrorhw.bilivideo.com/video.m4s?deadline=2000000091")!
        let expired=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/video.m4s?deadline=2000000090")!
        XCTAssertTrue(MacReadyAudioHandoffPolicy.permitsPinnedVideo(first,first:first,now:now))
        XCTAssertFalse(MacReadyAudioHandoffPolicy.permitsPinnedVideo(alternate,first:first,now:now))
        XCTAssertFalse(MacReadyAudioHandoffPolicy.permitsPinnedVideo(nil,first:first,now:now))
        XCTAssertFalse(MacReadyAudioHandoffPolicy.permitsPinnedVideo(expired,first:expired,now:now))
    }

    func testSingleOpenRawAdmissionValidatesFallbackOnlyAndEveryPotentialBackupAtSubmit() throws {
        typealias Gate=MacReadyAudioHandoffPolicy
        let now=Date(timeIntervalSince1970:2000000000),manifestExpiry=Date(timeIntervalSince1970:2000000500)
        let primary=URL(string:"https://fixture.bilivideo.com/audio?deadline=2000000300")!
        let backup=URL(string:"https://backup.bilivideo.com/audio?deadline=2000000091")!
        let expired=URL(string:"https://expired.bilivideo.com/audio?deadline=2000000090")!
        let foreign=URL(string:"https://foreign.bilivideo.com/audio?deadline=2000000300")!
        let mcdn=URL(string:"https://fixture.mcdn.bilivideo.cn/audio?deadline=2000000300")!
        func stream(_ backups:[URL]) throws -> DASHStream {
            try JSONDecoder().decode(DASHStream.self,from:JSONSerialization.data(withJSONObject:[
                "id":30280,"baseUrl":primary.absoluteString,"backupUrl":backups.map(\.absoluteString),
                "codecs":"mp4a.40.2","bandwidth":198618]))
        }
        func allows(_ submitted:[URL],admitted:[URL],backups:[URL],at:Date=now,
            confirmed:Set<URL>=[]) throws -> Bool {
            Gate.permitsOpenRawCandidates(submitted:submitted,receipt:.init(admitted:admitted,confirmed:confirmed),
                stream:try stream(backups),selection:.automatic,manifestExpiry:manifestExpiry,now:at)
        }
        XCTAssertTrue(try allows([backup],admitted:[primary,backup],backups:[backup])) // fallback-only
        XCTAssertFalse(try allows([backup],admitted:[primary,backup],backups:[backup],at:now.addingTimeInterval(1)))
        XCTAssertFalse(try allows([primary,expired],admitted:[primary,expired],backups:[expired]))
        XCTAssertFalse(try allows([primary],admitted:[primary,expired],backups:[expired])) // backup lease might promote it
        XCTAssertTrue(try allows([primary],admitted:[primary,expired],backups:[expired],confirmed:[expired]))
        XCTAssertFalse(try allows([expired],admitted:[primary,expired],backups:[expired],confirmed:[expired]))
        XCTAssertFalse(try allows([foreign],admitted:[primary,backup],backups:[backup]))
        XCTAssertFalse(try allows([mcdn],admitted:[primary,mcdn],backups:[mcdn]))
        XCTAssertFalse(try allows([],admitted:[primary,backup],backups:[backup]))
    }

    func testSingleOpenForegroundReservationRequiresAttachedVisibleOwnedObserver() {
        typealias Gate=MacReadyAudioHandoffPolicy
        func allows(_ state:MacStartupSurfaceAdmissionState,active:Bool=true,key:Bool=true,
            visible:Bool=true,view:Bool=true,observed:Bool=true)->Bool {
            Gate.permitsOpenForegroundReservation(surface:state,appActive:active,keyWindow:key,
                windowVisible:visible,viewVisible:view,retirementObserved:observed)
        }
        XCTAssertTrue(allows(.ready))
        for state in [MacStartupSurfaceAdmissionState.awaitingEarlyAdmissionOwner,.missingHost,.detached,.invalidGeometry]{
            XCTAssertFalse(allows(state))
        }
        XCTAssertFalse(allows(.ready,active:false))
        XCTAssertFalse(allows(.ready,key:false))
        XCTAssertFalse(allows(.ready,visible:false))
        XCTAssertFalse(allows(.ready,view:false))
        XCTAssertFalse(allows(.ready,observed:false))
    }

    func testPendingForegroundRetirementDoesNotRevokeExactRawOwner() {
        let foreground=MacReadyAudioHandoffPolicy.PendingForegroundAdmission()
        XCTAssertTrue(foreground.isCurrent)
        foreground.retire();foreground.retire()
        XCTAssertFalse(foreground.isCurrent)
        // Foreground controls the local proposal, not the raw security owner.
        XCTAssertEqual(Policy.resolveLateProof(authorized:{true},take:{
            foreground.isCurrent ? URL(string:"http://127.0.0.1:1234/mpv-audio/fixture"):nil
        },discard:{}),.direct)
    }

    func testProductionColdCapabilityRejectsWarmManualRecoveryAndUnknownResponse() {
        let tap=StartupTapIntent(id:UUID(),bvid:"fixture",cid:42,at:10,source:"macSearch")
        func allowed(entry:PlaybackLoadEntryIntent = .newOpen,cache:String="miss",
            source:StartupPlayURLRequestSource = .foreground,response:MacStartupResponseOrigin = .wbi,
            at:Double=11,bvid:String="fixture",cid:Int=42)->Bool {
            MacReadyAudioHandoffPolicy.isColdDemand(entry:entry,cache:cache,source:source,
                response:response,completedAt:at,tap:tap,bvid:bvid,cid:cid)
        }
        XCTAssertTrue(allowed())
        for cache in ["ready","joined","unusableFallback","networkFailureDeferredCache"] {
            XCTAssertFalse(allowed(cache:cache))
        }
        for entry in [PlaybackLoadEntryIntent.manualPage,.evictedReturn,.historyContinuation,.recovery]{
            XCTAssertFalse(allowed(entry:entry))
        }
        for response in [MacStartupResponseOrigin.webpage,.fallbackTransactionUnknown,.unknown,.pgc]{
            XCTAssertFalse(allowed(response:response))
        }
        XCTAssertFalse(allowed(source:.preload))
        XCTAssertFalse(allowed(at:9))
        XCTAssertFalse(allowed(at:41))
        XCTAssertFalse(allowed(bvid:"different"))
        XCTAssertFalse(allowed(cid:43))
        XCTAssertFalse(allowed(cid:0))
    }

    func testExactResolvedSearchAndLinkCanAdmitColdManualPageWithoutChangingEntrySemantics() {
        typealias Gate=MacReadyAudioHandoffPolicy
        func tap(_ source:String,cid:Int?=42,id:UUID=UUID())->StartupTapIntent {
            .init(id:id,bvid:"fixture",cid:cid,at:10,source:source)
        }
        func decision(_ tap:StartupTapIntent,entry:PlaybackLoadEntryIntent = .manualPage,
            requestedCID:Int?=42,actualCID:Int=42,consumed:Bool=true,cache:String="miss")->Gate.ColdDemandDisposition {
            Gate.coldDemandDisposition(entry:entry,cache:cache,source:.foreground,response:.wbi,
                completedAt:11,tap:tap,bvid:"fixture",cid:actualCID,requestedCID:requestedCID,
                consumedSearchReceipt:consumed)
        }
        for source in ["macSearchSubmission","macLink"]{
            let accepted=tap(source)
            XCTAssertEqual(decision(accepted),.admitted)
            XCTAssertEqual(decision(accepted,consumed:false),.entryIneligible)
            XCTAssertEqual(decision(accepted,requestedCID:43),.entryIneligible)
            XCTAssertEqual(decision(accepted,actualCID:43),.entryIneligible)
            XCTAssertEqual(decision(accepted,requestedCID:nil),.entryIneligible)
            XCTAssertEqual(decision(tap(source,cid:nil)),.entryIneligible)
            XCTAssertEqual(decision(accepted,cache:"ready"),.cacheNotCold)
            XCTAssertEqual(decision(accepted,entry:.recovery),.entryIneligible)
            XCTAssertEqual(decision(accepted,entry:.historyContinuation),.entryIneligible)

            // Same tap's immutable admission is the only proof at native
            // launch. Never reinterpret it as another part or entry kind.
            let capability=Gate.ColdCapability(tapID:accepted.id,entry:.manualPage,bvid:"fixture",cid:42)
            func current(_ currentTap:StartupTapIntent,entry:PlaybackLoadEntryIntent? = .manualPage,
                requestedCID:Int?=42,cid:Int=42,bvid:String="fixture",now:Double=12)->Bool{
                capability.matches(tap:currentTap,entry:entry,bvid:bvid,cid:cid,requestedCID:requestedCID,now:now)
            }
            XCTAssertTrue(current(accepted))
            XCTAssertFalse(current(tap(source))) // newer navigation
            XCTAssertFalse(current(tap(source,cid:43,id:accepted.id))) // changed part
            XCTAssertFalse(current(accepted,entry:.newOpen))
            XCTAssertFalse(current(accepted,entry:.recovery))
            XCTAssertFalse(current(accepted,entry:nil))
            XCTAssertFalse(current(accepted,requestedCID:43))
            XCTAssertFalse(current(accepted,cid:43))
            XCTAssertFalse(current(accepted,bvid:"different"))
            XCTAssertFalse(current(accepted,now:41))
        }
        // Card, in-player part selection or automatic next episode cannot
        // borrow the explicit Search/link exception even with a valid CID.
        for source in ["macCard","manualPage","autoNext","macSearch"]{
            XCTAssertEqual(decision(tap(source)),.entryIneligible)
        }
    }

    func testNativeLateAdmissionUsesEffectiveReleasePolicyAndKeepsRawOnLocalOnlyRefusal() {
        // Release has no bit15 Debug preference. Its reviewed production
        // enablement must nevertheless reach the actual native launch gate.
        let release=MPVAudioStartupPrecheck.readyAudioHandoffPolicy(production:true,debugOptIn:false)
        XCTAssertTrue(release)
        XCTAssertEqual(Policy.lateNativeAdmission(exactOwner:true,authorized:true,localAllowed:true,enabled:release),.carry)
        XCTAssertEqual(Policy.lateNativeAdmission(exactOwner:true,authorized:true,localAllowed:false,enabled:release),.rawLocalUnavailable)
        XCTAssertFalse(MPVAudioStartupPrecheck.readyAudioHandoffPolicy(production:false,debugOptIn:false))
        XCTAssertEqual(Policy.lateNativeAdmission(exactOwner:true,authorized:true,localAllowed:true,enabled:false),.rawLocalDisabled)
        XCTAssertTrue(MPVAudioStartupPrecheck.readyAudioHandoffPolicy(production:false,debugOptIn:true))
        // A stale signed owner never gets a raw fallback from either branch.
        for local in [true,false]{
            XCTAssertEqual(Policy.lateNativeAdmission(exactOwner:false,authorized:true,localAllowed:local,enabled:release),.retiredOwner)
            XCTAssertEqual(Policy.lateNativeAdmission(exactOwner:true,authorized:false,localAllowed:local,enabled:release),.retiredOwner)
        }
        XCTAssertEqual(Policy.lateNativeAdmission(exactOwner:true,authorized:true,localAllowed:true),
            MPVAudioStartupPrecheck.readyAudioHandoffEnabled ? .carry:.rawLocalDisabled)
    }

    func testLateProofReadyTransfersWithoutDiscardingAcceptedReservation() {
        let token=URL(string:"http://127.0.0.1:1234/mpv-audio/fixture")!
        var takes=0,discards=0
        XCTAssertEqual(Policy.resolveLateProof(authorized:{true},take:{takes+=1;return token},
            discard:{discards+=1}),.local(token))
        XCTAssertEqual(takes,1)
        XCTAssertEqual(discards,0)
    }
    func testLateProofMissCancelsBeforeOrdinaryRawAndDoesNotWait() {
        var order=[String]()
        let decision=Policy.resolveLateProof(authorized:{order.append("auth");return true},
            take:{order.append("take");return nil},discard:{order.append("discard")})
        XCTAssertEqual(decision,.direct)
        XCTAssertEqual(order,["auth","take","auth","discard","auth"])
    }
    func testLateProofInvalidBeforeOrDuringTakeCannotFallThroughToRaw() {
        let token=URL(string:"http://127.0.0.1:1234/mpv-audio/fixture")!
        var takes=0,discards=0,authorized=false
        XCTAssertEqual(Policy.resolveLateProof(authorized:{authorized},take:{takes+=1;return token},
            discard:{discards+=1}),.retire)
        XCTAssertEqual(takes,0)
        XCTAssertEqual(discards,1)
        authorized=true
        XCTAssertEqual(Policy.resolveLateProof(authorized:{authorized},
            take:{takes+=1;authorized=false;return token},discard:{discards+=1}),.retire)
        XCTAssertEqual(takes,1)
        XCTAssertEqual(discards,2)
        authorized=true
        XCTAssertEqual(Policy.resolveLateProof(authorized:{authorized},take:{takes+=1;return nil},
            discard:{discards+=1;authorized=false}),.retire)
        XCTAssertEqual(takes,2)
        XCTAssertEqual(discards,3)
    }

    func testLateRawOwnerIsReevaluatedAfterSubmitBeforeBackupAndReadyWithoutInheritingLocalCap() {
        var valid=true
        let submit=DispatchTime(uptimeNanoseconds:2_000_000_000)
        let obsoleteLocalCap=submit + .milliseconds(1)
        let rawOwner={valid}
        // Same predicate used for each native command, ACK, backup and
        // readiness event. A missed local proposal must not own the local cap.
        XCTAssertTrue(Policy.permitsStartup(now:submit,deadline:obsoleteLocalCap,rawOwner:rawOwner,localTrial:nil))
        XCTAssertTrue(Policy.permitsStartup(now:submit + .seconds(1),deadline:obsoleteLocalCap,rawOwner:rawOwner,localTrial:nil))
        valid=false
        XCTAssertFalse(Policy.permitsStartup(now:submit + .seconds(1),deadline:nil,rawOwner:rawOwner,localTrial:nil))
        XCTAssertFalse(Policy.permitsStartup(now:submit + .seconds(2),deadline:nil,rawOwner:rawOwner,localTrial:nil))
        XCTAssertTrue(Policy.permitsStartup(now:submit + .seconds(2),deadline:nil,rawOwner:nil,localTrial:nil))
        XCTAssertFalse(Policy.permitsStartup(now:submit + .seconds(1),deadline:obsoleteLocalCap,rawOwner:nil,localTrial:{true}))
    }

    func testRejectedOrExpiredProspectiveLocalProofDoesNotFenceOrdinaryRaw() {
        XCTAssertFalse(Policy.ownsStartupFence(rawRebuild:false,localTrial:false))
        XCTAssertTrue(Policy.ownsStartupFence(rawRebuild:true,localTrial:false))
        XCTAssertTrue(Policy.ownsStartupFence(rawRebuild:false,localTrial:true))
        // An offered proof is never the actual local-trial bit; only the
        // real FILE_LOADED local submit action activates it.
        XCTAssertFalse(Policy.ownsStartupFence(rawRebuild:false,localTrial:false))
    }
    func testOnlyActualRawExhaustionCanResumeBaselineRecoveryBeforeOriginalCap() {
        let raw=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/a.m4s?fixture=1")!
        let backup=URL(string:"https://upos-sz-mirrorhw.bilivideo.com/a.m4s?fixture=2")!
        var receipt=SharedAudioAttemptReceipt(admitted:[raw,backup],confirmed:[backup])
        let now=DispatchTime(uptimeNanoseconds:2_000_000_000),cap=now + .seconds(1)
        func allowed(_ receipt:SharedAudioAttemptReceipt?,at:DispatchTime=DispatchTime(uptimeNanoseconds:2_000_000_000),
            authorization:Bool=true,attachment:Bool=false,localCommand:Bool=false,accepted:Bool=false,
            pending:Bool=false,ended:Bool=false)->Bool{
            Policy.permitsRawExhaustion(now:at,deadline:cap,authorized:authorization,
                noLocalAttachment:!attachment,noLocalCommand:!localCommand,noAcceptedLocal:!accepted,
                noPending:!pending,exactReceipt:receipt,endedBeforeAudio:ended)
        }
        // A local negative ACK / retirement is not a native raw attempt.
        XCTAssertFalse(allowed(receipt))
        receipt.submitted(raw.absoluteString)
        XCTAssertFalse(allowed(receipt,pending:true))
        receipt.terminal(raw.absoluteString)
        XCTAssertTrue(allowed(receipt))
        XCTAssertFalse(allowed(receipt,at:cap))
        XCTAssertFalse(allowed(receipt,authorization:false))
        XCTAssertFalse(allowed(receipt,attachment:true))
        XCTAssertFalse(allowed(receipt,localCommand:true))
        XCTAssertFalse(allowed(receipt,accepted:true))
        XCTAssertFalse(allowed(receipt,pending:true))
        XCTAssertFalse(allowed(receipt,ended:true))
        receipt.invalidate()
        XCTAssertFalse(allowed(receipt))
    }
    func testRetiredAcceptedSeekRestartsAtNativePositionNotStaleUIOrOriginalStart() {
        XCTAssertEqual(Policy.seekTarget(args:["seek","10","relative+exact"],position:23,duration:100),33)
        XCTAssertEqual(Policy.seekTarget(args:["seek","-50","relative+exact"],position:23,duration:100),0)
        XCTAssertEqual(Policy.seekTarget(args:["seek","90","absolute+exact"],position:nil,duration:80),80)
        XCTAssertEqual(Policy.seekTarget(args:["seek","0","absolute+exact"],position:nil,duration:80),0)
        XCTAssertNil(Policy.seekTarget(args:["seek","10","relative+exact"],position:nil,duration:100))
        XCTAssertNil(Policy.seekTarget(args:["seek","nan","absolute+exact"],position:23,duration:100))
        XCTAssertNil(Policy.seekTarget(args:["seek","10","unknown"],position:23,duration:100))
    }

    @MainActor func testRedirectTrapReplacementPreservesConfirmedColdAudioCapabilityAcrossSecondAttempt() throws {
        let bytes = Data(#"""
        {"quality":116,"dash":{"video":[
          {"id":116,"baseUrl":"https://upos-sz-mirrorhw.bilivideo.com/upgcxcode/a.m4s","backupUrl":["https://xy116x196x134x48xy.mcdn.bilivideo.cn/upgcxcode/a.m4s"],"bandwidth":2000000,"codecs":"hev1.1.6.L120.90","codecid":12,"width":1920,"height":1080,"frameRate":"60","mimeType":"video/mp4"},
          {"id":116,"baseUrl":"https://upos-sz-mirrorcoso1.bilivideo.com/upgcxcode/b.m4s","backupUrl":["https://cn-zz-ct-fixture.bilivideo.com/upgcxcode/b.m4s?sig=synthetic%2Btoken"],"bandwidth":1800000,"codecs":"av01.0.08M.08","codecid":13,"width":1920,"height":1080,"frameRate":"60","mimeType":"video/mp4"}
        ],"audio":[{"id":30280,"baseUrl":"https://upos-sz-mirrorzos.bilivideo.com/upgcxcode/c.m4s","codecs":"mp4a.40.2","bandwidth":128000,"mimeType":"audio/mp4"}]}}
        """#.utf8)
        let data = try JSONDecoder.bili.decode(PlayURLData.self, from: bytes)
        let scope = PlaybackCDNRouteHealthScope(networkClass: "wifi", networkGeneration: 7)
        let codec = VideoCodecPreference(codecOrder: [.hevc, .av1])
        let manifest = MacRenditionManifest(bvid: "BV1test12345", cid: 42, data: data,
            expiresAt: .distantFuture, backup: false, cellular: false)
        let now = CACurrentMediaTime()
        let ledger = StartupTapMeasurementLedger(clock: { now + 0.5 }, eventSink: { _ in })
        let owner = UUID()
        let startedTap = try XCTUnwrap(ledger.begin(bvid: "BV1test12345", cid: 42, source: "macSearchSubmission", at: now, ownerID: owner))
        let tap = try XCTUnwrap(ledger.claim(bvid: "BV1test12345", cid: 42, at: now, ownerID: owner))
        XCTAssertEqual(tap.id, startedTap.id)
        XCTAssertTrue(ledger.bind(tap, bvid: "BV1test12345", cid: 42))
        let capability = MacReadyAudioHandoffPolicy.ColdCapability(tapID: tap.id, entry: .manualPage, bvid: "BV1test12345", cid: 42)
        var plan = try XCTUnwrap(MacDeclaredPlaybackPlan.resolve(data: data, scope: scope, credentialVersion: 7,
            accountMID: 1, codec: codec, preferredQuality: 116, health: { host, _ in .empty(host: host) }))
            .retaining(manifest)
        plan.confirmedColdAudioCapability = capability

        let attempt1 = try XCTUnwrap(ledger.beginAttempt(tap, bvid: "BV1test12345"))
        XCTAssertTrue(ledger.isInitialAttempt(tap, attempt: attempt1))

        let replacement = try XCTUnwrap(plan.sameQualityCleanRedirectAlternative(
            health: { host, _ in .empty(host: host) }, currentScope: scope, currentCodec: codec, isAutomaticSelection: true))
        XCTAssertEqual(replacement.confirmedColdAudioCapability, capability)
        XCTAssertTrue(replacement.confirmedColdAudioCapability?.matches(
            tap: tap, entry: .manualPage, bvid: "BV1test12345", cid: 42, requestedCID: 42, now: now + 0.5) == true)

        let attempt2 = try XCTUnwrap(ledger.beginAttempt(tap, bvid: "BV1test12345"))
        XCTAssertNotEqual(attempt1, attempt2)
        XCTAssertFalse(ledger.isInitialAttempt(tap, attempt: attempt2))
        XCTAssertTrue(ledger.matches(tap, bvid: "BV1test12345", cid: 42, at: now + 0.5))
    }

    func testSingleOpenPinnedVideoAllowsVerifiedApprovedBackupCandidateAndRejectsMCDNOrExpired() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let primary = URL(string: "https://upos-sz-mirrorcos.bilivideo.com/video.m4s?deadline=2000000091")!
        let backup = URL(string: "https://upos-sz-mirrorhw.bilivideo.com/video.m4s?deadline=2000000091")!
        let foreign = URL(string: "https://upos-sz-mirrorali.bilivideo.com/video.m4s?deadline=2000000091")!
        let mcdn = URL(string: "https://xy116x196x134x48xy.mcdn.bilivideo.cn/video.m4s?deadline=2000000091")!
        let expired = URL(string: "https://upos-sz-mirrorhw.bilivideo.com/video.m4s?deadline=2000000090")!

        XCTAssertTrue(MacReadyAudioHandoffPolicy.permitsPinnedVideo(primary, in: [primary, backup], now: now))
        XCTAssertTrue(MacReadyAudioHandoffPolicy.permitsPinnedVideo(backup, in: [primary, backup], now: now))
        XCTAssertFalse(MacReadyAudioHandoffPolicy.permitsPinnedVideo(foreign, in: [primary, backup], now: now))
        XCTAssertFalse(MacReadyAudioHandoffPolicy.permitsPinnedVideo(mcdn, in: [primary, mcdn], now: now))
        XCTAssertFalse(MacReadyAudioHandoffPolicy.permitsPinnedVideo(expired, in: [primary, expired], now: now))
        XCTAssertFalse(MacReadyAudioHandoffPolicy.permitsPinnedVideo(nil, in: [primary, backup], now: now))
    }

    func testPreloadedSearchWBICancelPreventsLateHTTPAttachmentAndStopsBothTasks() async {
        let keys = WBIKeys(imgKey: String(repeating: "a", count: 32), subKey: String(repeating: "b", count: 32))
        let scope = DesktopCatalog.StartupWarmScope(
            accountVersion: 1, accountMID: 1, loggedIn: true, purposeEnabled: true,
            network: PlaybackCDNRouteHealthScope(networkClass: "wifi", protocolFamily: "automatic", networkGeneration: 1),
            codec: VideoCodecPreference(codecOrder: [.hevc, .av1, .h264]),
            backupAudio: false, requiresHardwareDecode: true, isCellularNetwork: false,
            networkSelection: .automatic, streamSource: .web, fallbackDeadlineEnabled: false)
        let key = DesktopCatalog.StartupWarmKey(bvid: "BV1test12345", cid: nil, page: nil,
            preferredQuality: 80, codecPolicy: scope.codec.rawValue, scope: scope)
        let handle = DesktopCatalog.PreloadedSearchWBI(cid: 42, queryQuality: 80, keys: keys, key: key)
        let httpTask = Task<(result: Result<PlayURLData, Error>, requestStartedAt: UInt64), Never> {
            try? await Task.sleep(for: .seconds(5))
            return (.failure(CancellationError()), 0)
        }
        handle.cancel()
        handle.attachHTTP(httpTask)
        XCTAssertTrue(httpTask.isCancelled)
        let result = await handle.awaitPreflight()
        XCTAssertNil(result)
    }
}
