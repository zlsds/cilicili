import Foundation
import Network
import QuartzCore
import XCTest
import os

#if os(macOS)
@testable import CiliciliMac
#else
@testable import bili
#endif

final class HLSPlaybackTransferSchedulerTests: XCTestCase {
    func testConfirmedReferenceAudioReservationDoesNotAuthorizeLocalReadUntilActualPresentation() {
        typealias Policy=MacReadyAudioHandoffPolicy
        XCTAssertTrue(Policy.permitsReferenceOpenPreflight(confirmed:true,ownerCurrent:true,appActive:true,wantsPlayback:true))
        XCTAssertFalse(Policy.permitsReferenceOpenPreflight(confirmed:false,ownerCurrent:true,appActive:true,wantsPlayback:true))
        XCTAssertFalse(Policy.permitsReferenceOpenPreflight(confirmed:true,ownerCurrent:false,appActive:true,wantsPlayback:true))
        XCTAssertFalse(Policy.permitsReferenceOpenPreflight(confirmed:true,ownerCurrent:true,appActive:false,wantsPlayback:true))
        XCTAssertFalse(Policy.permitsReferenceOpenPreflight(confirmed:true,ownerCurrent:true,appActive:true,wantsPlayback:false))
        let offer=Policy.PendingForegroundAdmission(requiresPresentationReady:true)
        let native=SharedForegroundAudioAuthorization(securityOwner:{true},startupAdmission:{offer.permitsConsumption})
        XCTAssertTrue(offer.isCurrent) // actual confirmed demand owns the preflight
        XCTAssertFalse(native.permitsLocalStartup())
        XCTAssertTrue(native.permitsRawFallback())
        let mounted=Policy.permitsOpenForegroundReservation(surface:.ready,appActive:true,keyWindow:true,windowVisible:true,viewVisible:true,retirementObserved:true)
        XCTAssertTrue(offer.confirmPresentation(eligible:mounted))
        XCTAssertTrue(native.permitsLocalStartup())
        offer.retire() // pause/seek/background/detach or owner replacement
        XCTAssertFalse(offer.isCurrent)
        XCTAssertFalse(native.permitsLocalStartup())
        XCTAssertTrue(native.permitsRawFallback())
        XCTAssertFalse(offer.confirmPresentation(eligible:true)) // cannot be revived by a late layout
    }
    func testReferenceAudioOfferRetiresOnActualForegroundLossBeforeFirstMount() {
        let notification=Notification.Name("reference-audio-test-\(UUID().uuidString)")
        let offer=MacReadyAudioHandoffPolicy.PendingForegroundAdmission(requiresPresentationReady:true,retirementNotification:notification)
        XCTAssertTrue(offer.isCurrent);XCTAssertFalse(offer.permitsConsumption)
        NotificationCenter.default.post(name:notification,object:nil)
        XCTAssertFalse(offer.isCurrent)
        XCTAssertFalse(offer.confirmPresentation(eligible:true))
    }
    func testReferenceAudioNoMountAtNativeGrantAndRejectedSurfaceNeverRevive() {
        typealias Policy=MacReadyAudioHandoffPolicy
        for candidate in [MacStartupSurfaceAdmissionState.missingHost,.detached,.invalidGeometry,.awaitingEarlyAdmissionOwner] {
            let offer=Policy.PendingForegroundAdmission(requiresPresentationReady:true)
            let gate=Policy.permitsOpenForegroundReservation(surface:candidate,appActive:true,keyWindow:true,windowVisible:true,viewVisible:true,retirementObserved:true)
            XCTAssertFalse(gate);XCTAssertFalse(offer.confirmPresentation(eligible:gate))
            XCTAssertFalse(offer.isCurrent);XCTAssertFalse(offer.permitsConsumption)
            XCTAssertFalse(offer.confirmPresentation(eligible:true))
        }
        let earlyRetired=Policy.PendingForegroundAdmission(requiresPresentationReady:true)
        earlyRetired.retire()
        XCTAssertFalse(earlyRetired.confirmPresentation(eligible:true))
        // Existing non-reference mechanism continues to require its old
        // presentation gate at admission; its lifetime semantics are unchanged.
        let legacy=Policy.PendingForegroundAdmission()
        XCTAssertTrue(legacy.permitsConsumption);legacy.retire();XCTAssertFalse(legacy.permitsConsumption)
    }
#if DEBUG
    private struct ReferenceExecuteFixture: Sendable {
        let plan: MacDeclaredPlaybackPlan
        let catalog: DesktopCatalog
        let movie: Movie
        let cid: Int
        let videoURL: URL
        let audioURL: URL
        let config: @Sendable (URLSessionConfiguration) -> Void
    }

    @MainActor private func referenceExecuteFixture() throws -> ReferenceExecuteFixture {
        let videoURL=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/reference-fixture-video.m4s?deadline=4100000000")!
        let audioURL=URL(string:"https://upos-sz-mirrorbd.bilivideo.com/reference-fixture-audio.m4s?deadline=4100000000")!
        func stream(_ obj:[String:Any])throws->DASHStream {
            try JSONDecoder().decode(DASHStream.self,from:JSONSerialization.data(withJSONObject:obj))
        }
        let video=try stream(["id":80,"baseUrl":videoURL.absoluteString,"codecs":"avc1.640028","codecid":7,"bandwidth":1000000])
        let audio=try stream(["id":30280,"baseUrl":audioURL.absoluteString,"codecs":"mp4a.40.2","bandwidth":128000])
        let variant=PlayVariant(quality:80,title:"reference fixture",videoURL:videoURL,audioURL:audioURL,
            videoStream:video,audioStream:audio,codec:"AVC",resolution:"1080",frameRate:nil,bandwidth:1000000,isHDR:false,badge:nil)
        let namespace="cc.bili.tests.reference-execute.\(UUID().uuidString)"
        #if os(macOS)
        let account=SessionStore(keychain:.inMemoryOnly(service:namespace))
        try account.saveLoginCookies(["DedeUserID":"310011","SESSDATA":"fixture","bili_jct":"fixture-csrf"],credentialKind:.web)
        #else
        let account=SessionStore(keychain:.inMemory(service:namespace))
        try account.saveLoginCookies(["DedeUserID":"310011","SESSDATA":"fixture","bili_jct":"fixture-csrf"])
        #endif
        let config:@Sendable(URLSessionConfiguration)->Void={config in config.protocolClasses=[ReferenceDASHAudioFixtureProtocol.self]}
        let apiConfig=URLSessionConfiguration.ephemeral
        config(apiConfig) // All accidental API requests fail locally; never issue real network.
        let catalog=DesktopCatalog(account:account,configuration:apiConfig,referenceAuthority:.init(defaults:.standard,accountPolicy:{
            .init(multiAccountEnabled:true,guestModeEnabled:false,privacyGeneration:0)
        }))
        let auth=catalog.snapshot(),network=SharedDeclaredPlaybackNetworkSelection.current()
        let scope=PlaybackCDNRouteHealthScope.current()
        XCTAssertTrue(auth.isLoggedIn)
        let movie=Movie(bvid:"BV17x411w7KC",title:"reference fixture",pic:nil,owner:nil,startupCID:111)
        let raw=PlayURLData(code:nil,message:nil,durl:nil,dash:.init(duration:10,video:[video],audio:[audio]),
            quality:80,acceptQuality:[80],acceptDescription:nil,supportFormats:nil,lastPlayTime:nil,lastPlayCID:nil)
        let manifest=MacRenditionManifest(bvid:movie.bvid,cid:111,data:raw,expiresAt:Date().addingTimeInterval(600),
            backup:PlaybackAudioURLPolicy.stored(),cellular:CellularBiliTrafficCompatibility.currentState.isCellularNetwork)
        let plan=MacDeclaredPlaybackPlan(scope:scope,credentialVersion:auth.version,accountMID:auth.accountMID,videoCandidates:[videoURL],
            audioCandidates:[audioURL],knownFailedAudioCandidates:[],audioProbePrefixBytes:1,requiresHardwareDecode:true,
            variant:variant,manualManifest:manifest,networkSelection:network,streamSource:.stored())
        XCTAssertTrue(catalog.isCurrentSelection(plan))
        return .init(plan:plan,catalog:catalog,movie:movie,cid:111,videoURL:videoURL,audioURL:audioURL,config:config)
    }

    @MainActor private func referenceSessionID(_ attempt:MPVDirectVideoOpenReceipt.Attempt,bvid:String)->String {
        switch attempt {case .desktop(let id):return id.uuidString;case .mobile(let generation):return "\(bvid)-\(generation)"}
    }

    @MainActor func testCatalogReadyReferenceReservationStartsActualProducersBeforeSingleNativeAdoption() async throws {
        let fixture=try referenceExecuteFixture(),plan=fixture.plan
        ReferenceDASHAudioFixtureProtocol.requests.withLock{$0=[]}
        let mediaID=UUID(),upstream=ScriptedRangeTransport(fullPayload:Data(repeating:65,count:8192),strongETags:["\"fixture-proof\""],
            handler:{_,_ in .chunks([Data([65])],terminalError:nil)})
        let reservation=try XCTUnwrap(SharedReferenceEarlyDASHReservation.start(plan:plan,mediaID:mediaID,
            foregroundProof:false,securityOwner:{true},ownerCurrent:true,debugConfigureSession:fixture.config,
            debugRelayFactory:{scope,_ in try MPVStableVideoRangeRelay(scope:scope,httpHeaders:[:],transport:upstream)}))
        defer{reservation.retire()}
        for _ in 0..<100 {
            if !upstream.recordedRanges.isEmpty,!ReferenceDASHAudioFixtureProtocol.requests.withLock({$0}).isEmpty {break}
            try await Task.sleep(nanoseconds:5_000_000)
        }
        XCTAssertEqual(upstream.recordedRanges,["bytes=0-0"])
        XCTAssertEqual(ReferenceDASHAudioFixtureProtocol.requests.withLock{$0},["GET bytes=0-0"],"Actual workers run before native owner claims reservation")
        XCTAssertNil(reservation.take(plan:plan,generation:2,ownerCurrent:true))
        XCTAssertNil(reservation.take(plan:plan,generation:1,ownerCurrent:false))
        let claim=try XCTUnwrap(reservation.take(plan:plan,generation:1,ownerCurrent:true))
        XCTAssertNil(reservation.take(plan:plan,generation:1,ownerCurrent:true))
        XCTAssertEqual(claim.round.nativeAttempt,.mobile(1));XCTAssertEqual(claim.round.mediaID,mediaID)
        let relay=try XCTUnwrap(claim.relay);defer{relay.stop()}
        let recovery=SharedReferenceDASHRecoveryOwner(mediaID:mediaID,movie:fixture.movie,cid:fixture.cid,catalog:fixture.catalog)
        let result=try await claim.round.execute(recovery:recovery,initialDirectURL:claim.initialDirectURL,initialExcludedVideo:[],
            relaySessionID:claim.relaySessionID,metricsID:fixture.movie.bvid,deadline:claim.deadline,
            ownerCurrent:{fixture.catalog.isCurrentSelection($0)},foregroundProof:{false},securityOwner:{true},nativeOwner:{_ in nil},
            onPlanCommit:{_,_ in XCTFail("Healthy early reservation cannot change plan");return false},onRound:{_ in XCTFail("No duplicate producer")},
            onRelay:{_ in XCTFail("No duplicate relay")},onVideoFailures:{_ in XCTFail("Healthy fixture")})
        XCTAssertTrue(result.owner===claim.round);XCTAssertTrue(result.relay===relay)
        XCTAssertTrue(claim.round.take(selection:result.selection,ownerCurrent:true,actualRelay:relay))
        XCTAssertTrue(reservation.markNativeTransferred(claim.round))
        XCTAssertFalse(reservation.markNativeTransferred(claim.round))
        XCTAssertFalse(reservation.retireBeforeNativeTransfer(),"Coordinator must not tear down an already-transferred playback relay")
        XCTAssertEqual(upstream.recordedRanges,["bytes=0-0"])
        XCTAssertEqual(ReferenceDASHAudioFixtureProtocol.requests.withLock{$0},["GET bytes=0-0"])
    }

    @MainActor func testEarlyReferenceReservationRetiresActualPendingWorkerOnForegroundLoss() async throws {
        let fixture=try referenceExecuteFixture(),plan=fixture.plan
        ReferenceDASHAudioFixtureProtocol.requests.withLock{$0=[]}
        let notification=Notification.Name("early-reference-owner-fixture-\(UUID())")
        let retired=OSAllocatedUnfairLock(initialState:0)
        let upstream=ScriptedRangeTransport(fullPayload:Data(repeating:65,count:8192),strongETags:["\"fixture-proof\""],
            handler:{_,_ in .stallAfter([])})
        let reservation=try XCTUnwrap(SharedReferenceEarlyDASHReservation.start(plan:plan,mediaID:UUID(),
            foregroundProof:false,securityOwner:{true},ownerCurrent:true,foregroundRetirement:notification,
            onForegroundRetired:{retired.withLock{$0+=1}},debugConfigureSession:fixture.config,
            debugRelayFactory:{scope,_ in try MPVStableVideoRangeRelay(scope:scope,httpHeaders:[:],transport:upstream)}))
        for _ in 0..<100 {if !upstream.recordedRanges.isEmpty{break};try await Task.sleep(nanoseconds:5_000_000)}
        XCTAssertEqual(upstream.recordedRanges,["bytes=0-0"])
        NotificationCenter.default.post(name:notification,object:nil)
        XCTAssertEqual(retired.withLock{$0},1)
        XCTAssertNil(reservation.take(plan:plan,generation:1,ownerCurrent:true))
        XCTAssertFalse(reservation.retireBeforeNativeTransfer())
        NotificationCenter.default.post(name:notification,object:nil)
        XCTAssertEqual(retired.withLock{$0},1)
        XCTAssertEqual(upstream.recordedRanges,["bytes=0-0"],"No additional request after logical owner retires")
    }

    @MainActor func testOffMainEarlyDASHLaunchRunsWhileMainActorBlockedAndAdoptsCleanly() async throws {
        let fixture=try referenceExecuteFixture(),plan=fixture.plan
        ReferenceDASHAudioFixtureProtocol.requests.withLock{$0=[]}
        let mediaID=UUID()
        let upstream=ScriptedRangeTransport(fullPayload:Data(repeating:65,count:8192),strongETags:["\"fixture-proof\""],
            handler:{_,_ in .chunks([Data([65])],terminalError:nil)})
        let launchedReady=DispatchSemaphore(value:0)
        let launchBox=OSAllocatedUnfairLock<SharedReferenceEarlyDASHReservation.OffMainLaunch?>(initialState:nil)
        let offMainThreadFlag=OSAllocatedUnfairLock(initialState:false)
        let worker=Task.detached(priority:.userInitiated) {
            offMainThreadFlag.withLock{$0 = !Thread.isMainThread}
            let launch=SharedReferenceEarlyDASHReservation.OffMainLaunch.start(
                plan:plan,mediaID:mediaID,foregroundProof:false,securityOwner:{true},ownerCurrent:{true},
                debugConfigureSession:fixture.config,
                debugRelayFactory:{scope,_ in try MPVStableVideoRangeRelay(scope:scope,httpHeaders:[:],transport:upstream)})
            launchBox.withLock{$0=launch}
            let deadline=Date().addingTimeInterval(2)
            while Date()<deadline {
                if !upstream.recordedRanges.isEmpty,!ReferenceDASHAudioFixtureProtocol.requests.withLock({$0}).isEmpty {break}
                try? await Task.sleep(nanoseconds:5_000_000)
            }
            launchedReady.signal()
        }
        // Deliberately block @MainActor until off-main launch AND both CDN probes run.
        XCTAssertEqual(launchedReady.wait(timeout:.now()+3),.success,
            "Off-main EarlyDASHReservation launch and CDN range probes must progress while @MainActor is blocked")
        _ = await worker.value
        XCTAssertTrue(offMainThreadFlag.withLock{$0})
        XCTAssertEqual(upstream.recordedRanges,["bytes=0-0"])
        XCTAssertEqual(ReferenceDASHAudioFixtureProtocol.requests.withLock{$0},["GET bytes=0-0"])

        let launch=try XCTUnwrap(launchBox.withLock{$0})
        XCTAssertTrue(launch.isRunning)
        let reservation=try XCTUnwrap(SharedReferenceEarlyDASHReservation.adoptOffMainLaunch(launch,ownerCurrent:true))
        defer{reservation.retire()}
        XCTAssertFalse(launch.isRunning)
        XCTAssertNil(SharedReferenceEarlyDASHReservation.adoptOffMainLaunch(launch,ownerCurrent:true),"Adoption must be one-shot")
        let claim=try XCTUnwrap(reservation.take(plan:plan,generation:1,ownerCurrent:true))
        XCTAssertEqual(claim.round.nativeAttempt,.mobile(1))
        XCTAssertEqual(claim.round.mediaID,mediaID)
        let relay=try XCTUnwrap(claim.relay);defer{relay.stop()}
        let recovery=SharedReferenceDASHRecoveryOwner(mediaID:mediaID,movie:fixture.movie,cid:fixture.cid,catalog:fixture.catalog)
        let result=try await claim.round.execute(recovery:recovery,initialDirectURL:claim.initialDirectURL,initialExcludedVideo:[],
            relaySessionID:claim.relaySessionID,metricsID:fixture.movie.bvid,deadline:claim.deadline,
            ownerCurrent:{fixture.catalog.isCurrentSelection($0)},foregroundProof:{false},securityOwner:{true},nativeOwner:{_ in nil},
            onPlanCommit:{_,_ in XCTFail("Healthy off-main reservation cannot change plan");return false},onRound:{_ in XCTFail("No duplicate producer")},
            onRelay:{_ in XCTFail("No duplicate relay")},onVideoFailures:{_ in XCTFail("Healthy fixture")})
        XCTAssertTrue(result.owner===claim.round);XCTAssertTrue(result.relay===relay)
        XCTAssertTrue(claim.round.take(selection:result.selection,ownerCurrent:true,actualRelay:relay))
        XCTAssertTrue(reservation.markNativeTransferred(claim.round))
        XCTAssertEqual(upstream.recordedRanges,["bytes=0-0"])
        XCTAssertEqual(ReferenceDASHAudioFixtureProtocol.requests.withLock{$0},["GET bytes=0-0"])
    }

    @MainActor func testOffMainEarlyDASHLaunchRetiresOnForegroundLossOrOwnerInvalidationBeforeAdoption() async throws {
        let fixture=try referenceExecuteFixture(),plan=fixture.plan
        ReferenceDASHAudioFixtureProtocol.requests.withLock{$0=[]}
        let upstreamA=ScriptedRangeTransport(fullPayload:Data(repeating:65,count:8192),strongETags:["\"fixture-proof\""],
            handler:{_,_ in .stallAfter([])})
        // 1) Suppressed when ownerCurrent is false before launch.
        let suppressed=SharedReferenceEarlyDASHReservation.OffMainLaunch.start(
            plan:plan,mediaID:UUID(),foregroundProof:false,securityOwner:{true},ownerCurrent:{false},
            debugConfigureSession:fixture.config,
            debugRelayFactory:{scope,_ in try MPVStableVideoRangeRelay(scope:scope,httpHeaders:[:],transport:upstreamA)})
        XCTAssertNil(suppressed)
        XCTAssertTrue(upstreamA.recordedRanges.isEmpty)
        XCTAssertTrue(ReferenceDASHAudioFixtureProtocol.requests.withLock{$0}.isEmpty)

        // 2) Retired immediately when foregroundRetirement notification fires before @MainActor adoption.
        let notification=Notification.Name("offmain-early-dash-retire-\(UUID())")
        let upstreamB=ScriptedRangeTransport(fullPayload:Data(repeating:65,count:8192),strongETags:["\"fixture-proof\""],
            handler:{_,_ in .stallAfter([])})
        let launchB=try XCTUnwrap(SharedReferenceEarlyDASHReservation.OffMainLaunch.start(
            plan:plan,mediaID:UUID(),foregroundProof:false,securityOwner:{true},ownerCurrent:{true},
            foregroundRetirement:notification,debugConfigureSession:fixture.config,
            debugRelayFactory:{scope,_ in try MPVStableVideoRangeRelay(scope:scope,httpHeaders:[:],transport:upstreamB)}))
        for _ in 0..<100 {if !upstreamB.recordedRanges.isEmpty{break};try await Task.sleep(nanoseconds:5_000_000)}
        XCTAssertEqual(upstreamB.recordedRanges,["bytes=0-0"])
        NotificationCenter.default.post(name:notification,object:nil)
        XCTAssertFalse(launchB.isRunning)
        XCTAssertNil(SharedReferenceEarlyDASHReservation.adoptOffMainLaunch(launchB,ownerCurrent:true))

        // 3) Retired cleanly if owner invalidates right before adoption.
        let upstreamC=ScriptedRangeTransport(fullPayload:Data(repeating:65,count:8192),strongETags:["\"fixture-proof\""],
            handler:{_,_ in .stallAfter([])})
        let launchC=try XCTUnwrap(SharedReferenceEarlyDASHReservation.OffMainLaunch.start(
            plan:plan,mediaID:UUID(),foregroundProof:false,securityOwner:{true},ownerCurrent:{true},
            debugConfigureSession:fixture.config,
            debugRelayFactory:{scope,_ in try MPVStableVideoRangeRelay(scope:scope,httpHeaders:[:],transport:upstreamC)}))
        XCTAssertTrue(launchC.isRunning)
        for _ in 0..<100 {if !upstreamC.recordedRanges.isEmpty{break};try await Task.sleep(nanoseconds:5_000_000)}
        XCTAssertNil(SharedReferenceEarlyDASHReservation.adoptOffMainLaunch(launchC,ownerCurrent:false))
        XCTAssertFalse(launchC.isRunning)
        try await Task.sleep(nanoseconds:30_000_000)
    }

    /// Actual common prepare with synthetic upstream only. A valid 206
    /// response followed by zero body bytes is not an object rejection. Both
    /// physical native adapters get at most the same exact raw declaration.
    @MainActor func testReferencePrepareSilentAnchorDoesNotTurnIntoPermanentCDNFailure() async throws {
        guard NetworkPathSnapshot.shared.networkUnavailable==false else{throw XCTSkip("Requires a known satisfied host path; no network configuration is changed")}
        let fixture=try referenceExecuteFixture(),plan=fixture.plan
        for nativeAttempt in [MPVDirectVideoOpenReceipt.Attempt.desktop(UUID()),.mobile(177)] {
            ReferenceDASHAudioFixtureProtocol.requests.withLock{$0=[]}
            let session=referenceSessionID(nativeAttempt,bvid:fixture.movie.bvid)
            let relayScope=try SharedReferenceDASHPreparation.resolveScope(plan:plan,preferred:fixture.videoURL,
                sessionID:session,excluded:[]).get()
            let upstream=ScriptedRangeTransport(fullPayload:Data(repeating:65,count:8192),strongETags:["\"fixture-proof\""],
                handler:{_,_ in .stallAfter([])})
            let relay=try MPVStableVideoRangeRelay(scope:relayScope,httpHeaders:[:],transport:upstream)
            defer{relay.stop()}
            let owner=SharedReferenceDASHPreparation(plan:plan,mediaID:UUID(),attempt:UUID(),nativeAttempt:nativeAttempt)
            let recovery=SharedReferenceDASHRecoveryOwner(mediaID:owner.mediaID,movie:fixture.movie,cid:fixture.cid,
                catalog:fixture.catalog,reconnectNetworkUnavailable:{false})
            XCTAssertNotNil(owner.beginAudio(debugConfigureSession:fixture.config));XCTAssertNotNil(owner.beginVideo(relay))
            let started=CACurrentMediaTime()
            let prepared=try await owner.execute(recovery:recovery,initialDirectURL:nil,initialExcludedVideo:[],
                relaySessionID:session,metricsID:fixture.movie.bvid,deadline:started+5,
                ownerCurrent:{fixture.catalog.isCurrentSelection($0)},foregroundProof:{false},securityOwner:{true},
                nativeOwner:{_ in nil},onPlanCommit:{_,_ in XCTFail("Timed-out preflight is not alternate codec/quality evidence");return false},
                onRound:{_ in XCTFail("No duplicate producer")},onRelay:{_ in},
                onVideoFailures:{urls in XCTAssertTrue(urls.isEmpty,"No body is not confirmed object failure")})
            XCTAssertLessThan(CACurrentMediaTime()-started,5.5)
            XCTAssertEqual(prepared.selection.video,fixture.videoURL)
            XCTAssertNil(prepared.anchor);XCTAssertNil(prepared.relay)
            XCTAssertEqual(prepared.selection.audioFiles,[fixture.audioURL])
            XCTAssertEqual(upstream.recordedRanges,["bytes=0-0"])
            let evidence=relay.startCandidateEvidenceSnapshot()[fixture.videoURL]
            // If the outer deadline beat the inner proof, absent evidence is
            // honest; no confirmed-unplayable marker is allowed either way.
            XCTAssertTrue(evidence==nil || evidence?.disposition == .timedOut || evidence?.disposition == .cancelled)
            XCTAssertEqual(ReferenceDASHAudioFixtureProtocol.requests.withLock{$0},["GET bytes=0-0"])
            XCTAssertTrue(owner.take(selection:prepared.selection,ownerCurrent:true,actualRelay:nil))
            XCTAssertFalse(owner.take(selection:prepared.selection,ownerCurrent:true,actualRelay:nil))
            XCTAssertFalse(recovery.declaredRefreshUsed);XCTAssertEqual(recovery.refreshAttempts,0)
            let timedOut=HLSBridgeRemoteFailure.midStreamStall(url:fixture.videoURL,
                range:.init(start:0,endInclusive:0),stallSeconds:4.8).reason
            // Even a later actual native terminal with this typed reason does
            // not enter *offline* delayed recovery while path is satisfied.
            // This is the existing policy gap, not a claimed real native event.
            XCTAssertNil(recovery.deferTerminalReconnect(plan:plan,reason:timedOut,position:0,wantsPlayback:true,
                ownerCurrent:true,actualNativeTerminal:true))
        }
    }

    @MainActor func testActualMacReferenceOwnerRunsOneHTTPAudioAndVideoProducerBeforeSingleNativeGrant() async throws {
        let fixture=try referenceExecuteFixture(),plan=fixture.plan
        for nativeAttempt in [MPVDirectVideoOpenReceipt.Attempt.desktop(UUID()),.mobile(13)] {
            ReferenceDASHAudioFixtureProtocol.requests.withLock{$0=[]}
            let session=referenceSessionID(nativeAttempt,bvid:fixture.movie.bvid)
            let relayScope=try SharedReferenceDASHPreparation.resolveScope(plan:plan,preferred:fixture.videoURL,
                sessionID:session,excluded:[]).get()
            let upstream=ScriptedRangeTransport(fullPayload:Data(repeating:65,count:8192),strongETags:["\"fixture-proof\""],
                handler:{_,_ in .chunks([Data([65])],terminalError:nil)})
            let relay=try MPVStableVideoRangeRelay(scope:relayScope,httpHeaders:[:],transport:upstream)
            defer{relay.stop()}
            let owner=SharedReferenceDASHPreparation(plan:plan,mediaID:UUID(),attempt:UUID(),nativeAttempt:nativeAttempt)
            let recovery=SharedReferenceDASHRecoveryOwner(mediaID:owner.mediaID,movie:fixture.movie,cid:fixture.cid,catalog:fixture.catalog)
            XCTAssertNotNil(owner.beginAudio(debugConfigureSession:fixture.config))
            XCTAssertNotNil(owner.beginAudio(debugConfigureSession:fixture.config),"Repeated admission cannot start another HTTP")
            XCTAssertNotNil(owner.beginVideo(relay))
            XCTAssertNotNil(owner.beginVideo(relay),"Repeated admission cannot start another video preflight")
            let prepared=try await owner.execute(recovery:recovery,initialDirectURL:nil,initialExcludedVideo:[],
                relaySessionID:session,metricsID:fixture.movie.bvid,deadline:CACurrentMediaTime()+2,
                ownerCurrent:{fixture.catalog.isCurrentSelection($0)},foregroundProof:{false},securityOwner:{true},
                nativeOwner:{_ in nil},onPlanCommit:{_,_ in XCTFail("No recovery permitted on healthy fixture");return false},
                onRound:{_ in XCTFail("Unexpected replacement producer")},onRelay:{_ in XCTFail("Unexpected relay replacement")},
                onVideoFailures:{_ in XCTFail("Healthy fixture cannot publish an excluded route")})
            XCTAssertTrue(prepared.owner===owner)
            XCTAssertTrue(prepared.relay===relay)
            XCTAssertEqual(prepared.anchor,fixture.videoURL)
            XCTAssertEqual(prepared.selection.audioFiles,[fixture.audioURL])
            XCTAssertEqual(prepared.audio.outcome.audioFiles,[fixture.audioURL.absoluteString])
            XCTAssertEqual(recovery.refreshAttempts,0)
            XCTAssertEqual(upstream.recordedRanges,["bytes=0-0"])
            XCTAssertEqual(ReferenceDASHAudioFixtureProtocol.requests.withLock{$0},["GET bytes=0-0"])
            let foreign=SharedAudioAttemptReceipt(admitted:[])
            guard case .stale=owner.prepare(video:prepared.selection.video,receipt:foreign,ownerCurrent:true)
            else{return XCTFail("A foreign receipt cannot read this owner's existing grant")}
            guard case .submit(let staged)=owner.prepare(video:prepared.selection.video,receipt:prepared.receipt,ownerCurrent:true)
            else{return XCTFail("Direct adapter staging must read the actual existing PreparedRound grant")}
            XCTAssertEqual(staged.video,prepared.selection.video)
            XCTAssertEqual(staged.audioFiles,prepared.selection.audioFiles)
            XCTAssertEqual(staged.fallbackAudio,prepared.selection.fallbackAudio)
            XCTAssertEqual(staged.deferredInitialPrimary,prepared.selection.deferredInitialPrimary)
            guard case .stale=owner.prepare(video:prepared.selection.video,receipt:prepared.receipt,ownerCurrent:false)
            else{return XCTFail("Retired adapter cannot read the PreparedRound")}
            XCTAssertEqual(upstream.recordedRanges,["bytes=0-0"])
            XCTAssertEqual(ReferenceDASHAudioFixtureProtocol.requests.withLock{$0},["GET bytes=0-0"])
            XCTAssertFalse(owner.take(selection:prepared.selection,ownerCurrent:false,actualRelay:relay))
            XCTAssertFalse(owner.take(selection:prepared.selection,ownerCurrent:true,actualRelay:nil))
            XCTAssertTrue(owner.take(selection:prepared.selection,ownerCurrent:true,actualRelay:relay))
            XCTAssertFalse(owner.take(selection:prepared.selection,ownerCurrent:true,actualRelay:relay))
            XCTAssertNil(owner.beginAudio(debugConfigureSession:fixture.config))
            XCTAssertNil(owner.beginVideo(relay))
        }
    }

    @MainActor func testActualReferenceExecuteRejectsExcludedInitialDirectAndRetiresWithoutHTTP() async throws {
        let fixture=try referenceExecuteFixture(),plan=fixture.plan
        for nativeAttempt in [MPVDirectVideoOpenReceipt.Attempt.desktop(UUID()),.mobile(14)] {
            ReferenceDASHAudioFixtureProtocol.requests.withLock{$0=[]}
            let session=referenceSessionID(nativeAttempt,bvid:fixture.movie.bvid)
            guard case .failure=SharedReferenceDASHPreparation.resolveScope(plan:plan,preferred:fixture.videoURL,
                    sessionID:session,excluded:[fixture.videoURL]) else{return XCTFail("Excluded exact primary must not resolve relay scope")}
            let owner=SharedReferenceDASHPreparation(plan:plan,mediaID:UUID(),attempt:UUID(),nativeAttempt:nativeAttempt)
            let recovery=SharedReferenceDASHRecoveryOwner(mediaID:owner.mediaID,movie:fixture.movie,cid:fixture.cid,catalog:fixture.catalog)
            do {
                _=try await owner.execute(recovery:recovery,initialDirectURL:fixture.videoURL,initialExcludedVideo:[fixture.videoURL],
                    relaySessionID:session,metricsID:fixture.movie.bvid,deadline:CACurrentMediaTime()+2,
                    ownerCurrent:{fixture.catalog.isCurrentSelection($0)},foregroundProof:{false},securityOwner:{true},nativeOwner:{_ in nil},
                    onPlanCommit:{_,_ in XCTFail("Rejected scope cannot replace plan");return false},onRound:{_ in XCTFail("Rejected scope cannot start another producer")},
                    onRelay:{_ in XCTFail("Rejected scope cannot publish relay")},onVideoFailures:{_ in XCTFail("Local policy is not transport failure")})
                XCTFail("Excluded direct seed unexpectedly returned a native grant")
            }catch SharedReferenceDASHPreparation.Failure.noVideoDeclaration {}
            XCTAssertEqual(recovery.refreshAttempts,0)
            XCTAssertTrue(ReferenceDASHAudioFixtureProtocol.requests.withLock{$0}.isEmpty)
            XCTAssertNil(owner.beginAudio(debugConfigureSession:fixture.config),"Rejected owner must retire")
        }
    }

    @MainActor func testActualReferenceExecuteRetiresOwnerDuringHeldRangeWithoutRecoveryOrGrant() async throws {
        let fixture=try referenceExecuteFixture(),plan=fixture.plan
        for nativeAttempt in [MPVDirectVideoOpenReceipt.Attempt.desktop(UUID()),.mobile(15)] {
            ReferenceDASHAudioFixtureProtocol.requests.withLock{$0=[]}
            let session=referenceSessionID(nativeAttempt,bvid:fixture.movie.bvid)
            let relayScope=try SharedReferenceDASHPreparation.resolveScope(plan:plan,preferred:fixture.videoURL,
                sessionID:session,excluded:[]).get()
            let upstream=ScriptedRangeTransport(fullPayload:Data(repeating:65,count:8192),strongETags:["\"fixture-proof\""],
                handler:{_,_ in .delayedChunks([Data([65])],delayMilliseconds:200,terminalError:nil)})
            let relay=try MPVStableVideoRangeRelay(scope:relayScope,httpHeaders:[:],transport:upstream)
            defer{relay.stop()}
            let owner=SharedReferenceDASHPreparation(plan:plan,mediaID:UUID(),attempt:UUID(),nativeAttempt:nativeAttempt)
            let recovery=SharedReferenceDASHRecoveryOwner(mediaID:owner.mediaID,movie:fixture.movie,cid:fixture.cid,catalog:fixture.catalog)
            let current=OSAllocatedUnfairLock(initialState:true)
            XCTAssertNotNil(owner.beginAudio(debugConfigureSession:fixture.config))
            XCTAssertNotNil(owner.beginVideo(relay))
            let task=Task { @MainActor in
                try await owner.execute(recovery:recovery,initialDirectURL:nil,initialExcludedVideo:[],
                    relaySessionID:session,metricsID:fixture.movie.bvid,deadline:CACurrentMediaTime()+2,
                    ownerCurrent:{ _ in current.withLock{$0} },foregroundProof:{false},securityOwner:{current.withLock{$0}},nativeOwner:{_ in nil},
                    onPlanCommit:{_,_ in XCTFail("Retired owner cannot replace plan");return false},onRound:{_ in XCTFail("Retired owner cannot open another producer")},
                    onRelay:{_ in XCTFail("Retired owner cannot publish relay")},onVideoFailures:{_ in XCTFail("Retirement is not route failure")})
            }
            for _ in 0..<100 {
                if !upstream.recordedRanges.isEmpty { break }
                try await Task.sleep(nanoseconds:5_000_000)
            }
            XCTAssertEqual(upstream.recordedRanges,["bytes=0-0"],"Observe actual first Range before retirement")
            current.withLock{$0=false}
            do {_=try await task.value;XCTFail("Retired owner cannot publish a native grant")}
            catch SharedReferenceDASHPreparation.Failure.ownerRetired {}
            XCTAssertEqual(recovery.refreshAttempts,0)
            XCTAssertEqual(upstream.recordedRanges,["bytes=0-0"])
            XCTAssertNil(owner.beginAudio(debugConfigureSession:fixture.config))
            XCTAssertNil(owner.beginVideo(relay))
            XCTAssertNil(relay.preNativeRetainedPlaybackURL(networkGeneration:plan.scope.networkGeneration))
        }
    }

#endif

    private let wifiEnv = PlaybackEnvironment(
        networkClass: .wifi, isLowPowerModeEnabled: false, isThermallyConstrained: false, thermalPressure: .nominal)
    private let cellularEnv = PlaybackEnvironment(
        networkClass: .cellular, isLowPowerModeEnabled: false, isThermallyConstrained: false, thermalPressure: .nominal)
    private let constrainedEnv = PlaybackEnvironment(
        networkClass: .constrained, isLowPowerModeEnabled: false, isThermallyConstrained: false,
        thermalPressure: .nominal)
    private let lowPowerWifiEnv = PlaybackEnvironment(
        networkClass: .wifi, isLowPowerModeEnabled: true, isThermallyConstrained: false, thermalPressure: .nominal)

    func testSharedRangeCancellationAfterHeaderOrBodyNeverOpensAnotherLeg() async throws {
        let primary=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/range-fixture")!
        let backup=URL(string:"https://upos-sz-mirrorbd.bilivideo.com/range-fixture")!
        let payload=Data(repeating:33,count:128*1024),header=Data("HEAD".utf8)
        for firstSize in [128*1024,32*1024] {
            let transport=ScriptedRangeTransport(fullPayload:payload,strongETags:["\"fixture\""]){_,_ in
                .chunks([Data(payload.prefix(firstSize))],terminalError:URLError(.networkConnectionLost))
            }
            let sink=RecordingRangeSink(cancelAfterWrites:1)
            let receipts=OSAllocatedUnfairLock(initialState:0)
            let charges=OSAllocatedUnfairLock(initialState:0)
            let task=Task {
                try await HLSRemoteRangeStreamer.streamResilient(range:.init(start:0,endInclusive:Int64(payload.count-1)),
                    from:primary,fallbackURLs:[backup],headers:[:],responseHeader:header,sink:sink,cacheLimit:0,
                    transport:transport,identityPolicy:.init(expectedTotalLength:Int64(payload.count),expectedStrongETag:"\"fixture\"",
                        requireStrict206:true,currentNetworkGeneration:{7},nextAttemptSequence:{1},
                        onBeforeResumeAttempt:{_ in charges.withLock{$0+=1};return true},
                        onVerifiedLegDelivered:{_,_,_,_ in receipts.withLock{$0+=1}}))
            }
            do {_ = try await task.value;XCTFail("expected cancellation after response")}
            catch HLSRangeStreamError.responseAlreadyStarted(let error) {
                XCTAssertTrue(error is CancellationError)
                XCTAssertFalse(HLSBridgeRemoteFailure.reason(for:error).shouldRecordSourceFailure)
            } catch {XCTFail("unexpected failure \(error)")}
            XCTAssertEqual(transport.recordedRanges,["bytes=0-131071"])
            XCTAssertTrue(sink.wasClosed)
            // Large direct chunks split the header; small chunks coalesce it.
            let expected=firstSize>96*1024 ? header:header+Data(payload.prefix(firstSize))
            XCTAssertEqual(sink.collectedData(),expected)
            XCTAssertEqual(receipts.withLock{$0},0);XCTAssertEqual(charges.withLock{$0},0)
        }
    }

    func testSharedRangeCancelledUpstreamCannotFlushBufferedTailOrRetry() async throws {
        let primary=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/cancelled-fixture")!
        let backup=URL(string:"https://upos-sz-mirrorbd.bilivideo.com/cancelled-fixture")!
        let payload=Data(repeating:71,count:64*1024),header=Data("HEAD".utf8)
        let transport=ScriptedRangeTransport(fullPayload:payload){_,_ in
            .chunks([Data(payload.prefix(32*1024)),Data(payload[32*1024..<40*1024])],terminalError:URLError(.cancelled))
        }
        let sink=RecordingRangeSink()
        do {
            _ = try await HLSRemoteRangeStreamer.streamResilient(range:.init(start:0,endInclusive:Int64(payload.count-1)),
                from:primary,fallbackURLs:[backup],headers:[:],responseHeader:header,sink:sink,cacheLimit:0,
                startupChunkSize:32*1024,transport:transport)
            XCTFail("expected cancelled upstream")
        } catch HLSRangeStreamError.responseAlreadyStarted(let error) {
            XCTAssertTrue(error is CancellationError)
        } catch {XCTFail("unexpected failure \(error)")}
        XCTAssertTrue(sink.wasClosed)
        XCTAssertEqual(sink.collectedData(),header+Data(payload.prefix(32*1024)))
        XCTAssertEqual(transport.recordedRanges.count,1)
    }

    func testSharedRangeCancellationAtRetryEdgeClosesStartedResponse() async throws {
        let primary=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/retry-fixture")!
        let payload=Data(repeating:67,count:64*1024),header=Data("HEAD".utf8)
        let transport=ScriptedRangeTransport(fullPayload:payload){_,_ in
            .chunks([Data(payload.prefix(32*1024))],terminalError:URLError(.networkConnectionLost))
        }
        let sink=RecordingRangeSink()
        let task=Task {
            try await HLSRemoteRangeStreamer.streamResilient(range:.init(start:0,endInclusive:Int64(payload.count-1)),
                from:primary,headers:[:],responseHeader:header,sink:sink,cacheLimit:0,transport:transport,
                onStartupLegObservation:{observation in
                    if observation.phase == .terminal {withUnsafeCurrentTask{$0?.cancel()}}
                })
        }
        do {_ = try await task.value;XCTFail("expected retry cancellation")}
        catch HLSRangeStreamError.responseAlreadyStarted(let error) {XCTAssertTrue(error is CancellationError)}
        catch {XCTFail("unexpected failure \(error)")}
        XCTAssertEqual(transport.recordedRanges.count,1)
        XCTAssertEqual(sink.collectedData(),header+Data(payload.prefix(32*1024)))
        XCTAssertTrue(sink.wasClosed)
    }

    func testSharedRangeLocalCacheErrorNeverReplaysAcceptedBytesOrScoresHost() async throws {
        let primary=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/cache-fixture")!
        let backup=URL(string:"https://upos-sz-mirrorbd.bilivideo.com/cache-fixture")!
        let payload=Data(repeating:90,count:64*1024),header=Data("HEAD".utf8)
        for failFinish in [false,true] {
            let transport=ScriptedRangeTransport(fullPayload:payload){_,_ in
                .chunks([Data(payload.prefix(32*1024)),Data(payload.suffix(32*1024))],terminalError:nil)
            }
            let sink=RecordingRangeSink(),cache=ThrowingRangeCache(failFinish:failFinish)
            do {
                _ = try await HLSRemoteRangeStreamer.streamResilient(range:.init(start:0,endInclusive:Int64(payload.count-1)),
                    from:primary,fallbackURLs:[backup],headers:[:],responseHeader:header,sink:sink,cacheLimit:Int64(payload.count),
                    transport:transport,cacheCollectorOverride:cache)
                XCTFail("expected local cache error")
            } catch HLSRangeStreamError.responseAlreadyStarted(let error) {
                let reason=HLSBridgeRemoteFailure.reason(for:error)
                XCTAssertEqual(reason.layer,.local);XCTAssertFalse(reason.shouldRecordSourceFailure)
            } catch {XCTFail("unexpected failure \(error)")}
            XCTAssertEqual(transport.recordedRanges.count,1);XCTAssertTrue(sink.wasClosed)
            XCTAssertEqual(sink.collectedData(),header+(failFinish ? payload:Data(payload.prefix(32*1024))))
            XCTAssertEqual(cache.appendCount,failFinish ? 2:1);XCTAssertTrue(cache.wasCancelled)
        }
        // Native cacheLimit=0 must not even consult the injected cache.
        let transport=ScriptedRangeTransport(fullPayload:payload){_,_ in .chunks([payload],terminalError:nil)}
        let sink=RecordingRangeSink(),cache=ThrowingRangeCache(failFinish:false)
        let result=try await HLSRemoteRangeStreamer.streamResilient(range:.init(start:0,endInclusive:Int64(payload.count-1)),
            from:primary,headers:[:],responseHeader:header,sink:sink,cacheLimit:0,transport:transport,cacheCollectorOverride:cache)
        XCTAssertEqual(result.bytesReceived,payload.count);XCTAssertEqual(sink.collectedData(),header+payload)
        XCTAssertEqual(cache.appendCount,0);XCTAssertFalse(cache.wasCancelled)
    }

    func testSharedRangeLocalSinkTransportErrorIsNeverAttributedToCDN() async throws {
        let primary=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/sink-fixture")!
        let backup=URL(string:"https://upos-sz-mirrorbd.bilivideo.com/sink-fixture")!
        let payload=Data(repeating:9,count:128*1024),header=Data("HEAD".utf8)
        let transport=ScriptedRangeTransport(fullPayload:payload){_,_ in .chunks([payload],terminalError:nil)}
        let sink=RecordingRangeSink(failAfterWrites:1,failure:URLError(.networkConnectionLost))
        do {
            _ = try await HLSRemoteRangeStreamer.streamResilient(range:.init(start:0,endInclusive:Int64(payload.count-1)),
                from:primary,fallbackURLs:[backup],headers:[:],responseHeader:header,sink:sink,cacheLimit:0,transport:transport)
            XCTFail("expected local sink error")
        } catch HLSRangeStreamError.responseAlreadyStarted(let error) {
            let reason=HLSBridgeRemoteFailure.reason(for:error)
            XCTAssertEqual(reason.layer,.local);XCTAssertFalse(reason.shouldRecordSourceFailure)
        } catch {XCTFail("unexpected failure \(error)")}
        XCTAssertEqual(sink.collectedData(),header);XCTAssertTrue(sink.wasClosed)
        XCTAssertEqual(transport.recordedRanges.count,1)
    }

    func testNativeVideoBodyHealthAdmissionIsOneInitialExactNativeRequest() {
        let scope=PlaybackCDNRouteHealthScope(networkClass:"wifi",protocolFamily:"ipv4Only",networkGeneration:7)
        let a=MPVNativeVideoBodyHealthAdmission(sessionID:"owner",scope:scope,deadline:5)
        XCTAssertTrue(MPVNativeVideoBodyHealthAdmission.permitsSource(automatic:true,usedRescue:false))
        XCTAssertFalse(MPVNativeVideoBodyHealthAdmission.permitsSource(automatic:true,usedRescue:true))
        XCTAssertFalse(MPVNativeVideoBodyHealthAdmission.permitsSource(automatic:false,usedRescue:false))
        func get(session:String="owner",epoch:UInt64=7,now:Double=4,count:Int=1,start:Int64=0,openEnded:Bool=true)->Bool {
            a.permitsFirstGET(sessionID:session,epoch:epoch,now:now,getCount:count,start:start,openEnded:openEnded)
        }
        XCTAssertTrue(get());XCTAssertFalse(get(session:"next"));XCTAssertFalse(get(epoch:8))
        XCTAssertFalse(get(now:5.01));XCTAssertFalse(get(now:.nan));XCTAssertFalse(get(count:2))
        XCTAssertFalse(get(start:1));XCTAssertFalse(get(openEnded:false))
        XCTAssertTrue(a.permitsDelivery(epoch:7,sequence:1,handoff:false,cancelled:false))
        XCTAssertFalse(a.permitsDelivery(epoch:8,sequence:1,handoff:false,cancelled:false))
        XCTAssertFalse(a.permitsDelivery(epoch:7,sequence:2,handoff:false,cancelled:false))
        XCTAssertFalse(a.permitsDelivery(epoch:7,sequence:1,handoff:true,cancelled:false))
        XCTAssertFalse(a.permitsDelivery(epoch:7,sequence:1,handoff:false,cancelled:true))
    }
    func testNativeVideoBodyReceiptRequiresActualPositiveStrictUnredirectedFirstLeg() async throws {
        let url=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/video.m4s?opaque=fixture")!
        let payload=Data(repeating:17,count:8192)
        struct Case: Sendable {
            var failure:VideoHandoffFixture.Failure?=nil
            var observedNoRedirects:Bool?=true
            var collects=true
            var sequence:UInt64=1
            var sinkFailure=false
            var cancel=false
        }
        let cases=[Case(),Case(failure:.empty),Case(failure:.negativeStatus),Case(failure:.foreignURL),
                   Case(failure:.weakETag),Case(failure:.partialRange),Case(observedNoRedirects:false),
                   Case(observedNoRedirects:nil),Case(collects:false),Case(sequence:2),Case(sinkFailure:true),Case(cancel:true)]
        for (index,c) in cases.enumerated() {
            let fixture=VideoHandoffFixture(payload:payload,failure:c.failure,observedNoRedirects:c.observedNoRedirects,
                beforeResponse:{if c.cancel {withUnsafeCurrentTask{$0?.cancel()}}})
            let observed=OSAllocatedUnfairLock(initialState:[Int?]())
            let sink=RecordingRangeSink(failAfterWrites:c.sinkFailure ? 0:nil)
            let task=Task {
                try await HLSRemoteRangeStreamer.streamResilient(range:.init(start:0,endInclusive:8191),from:url,
                    headers:[:],responseHeader:Data("HEAD".utf8),sink:sink,cacheLimit:0,transport:fixture,
                    identityPolicy:.init(expectedTotalLength:8192,expectedStrongETag:"\"video-proof\"",requireStrict206:true,
                        maxResumes:0,currentNetworkGeneration:{7},nextAttemptSequence:{c.sequence},
                        collectsInitialNativeVideoBody:c.collects,onVerifiedLegDelivered:{_,_,_,ms in observed.withLock{$0.append(ms)}}))
            }
            if index==0 {
                let output=try await task.value
                XCTAssertEqual(output.bytesReceived,8192)
                let receipts=observed.withLock{$0}
                XCTAssertEqual(receipts.count,1);XCTAssertNotNil(receipts.first ?? nil)
                XCTAssertEqual(fixture.ranges,["bytes=0-8191"])
            } else {
                _ = try? await task.value
                XCTAssertTrue(observed.withLock{$0.allSatisfy{$0==nil}},"case \(index)")
            }
        }
    }
    func testNativeVideoHealthOptionalFieldPreservesLegacyAndAllRankingInputs() throws {
        let now=Date(timeIntervalSince1970:2_000_000)
        let host="upos-sz-mirrorcos.bilivideo.com"
        let scope=PlaybackCDNRouteHealthScope(networkClass:"wifi",networkGeneration:1)
        let old=PlaybackCDNRouteHealthSample(host:host,networkClass:"wifi",recordedAt:now,
            succeeded:true,isStartup:false,slowStartup:false,buffered:false,startupMilliseconds:nil)
        let data=try JSONEncoder().encode(old)
        XCTAssertNil((try JSONSerialization.jsonObject(with:data) as? [String:Any])?["nativeVideoLegToFirstObservedBodyMilliseconds"])
        XCTAssertNil(try JSONDecoder().decode(PlaybackCDNRouteHealthSample.self,from:data).nativeVideoLegToFirstObservedBodyMilliseconds)
        var sample=old;sample.nativeVideoLegToFirstObservedBodyMilliseconds=187
        XCTAssertEqual(try JSONDecoder().decode(PlaybackCDNRouteHealthSample.self,from:JSONEncoder().encode(sample)),sample)
        var baseline=PlaybackCDNRouteHealthModel(),observed=PlaybackCDNRouteHealthModel()
        baseline.record(old,scope:scope,now:now);observed.record(sample,scope:scope,now:now)
        let baselineSummary=baseline.summary(host:host,scope:scope,now:now)
        let observedSummary=observed.summary(host:host,scope:scope,now:now)
        XCTAssertNil(baselineSummary.medianRecentNativeRangeBodyMilliseconds)
        XCTAssertEqual(observedSummary.medianRecentNativeRangeBodyMilliseconds,187)
        XCTAssertEqual(observedSummary.ewmaStartupMilliseconds,187)
        XCTAssertLessThan(observedSummary.score,baselineSummary.score)
        XCTAssertEqual(observedSummary.trustedSamples,baselineSummary.trustedSamples)
        XCTAssertEqual(observedSummary.isDegraded,baselineSummary.isDegraded)
        XCTAssertEqual(observed.samplesByKey.values.first?.first?.nativeVideoLegToFirstObservedBodyMilliseconds,187)
        XCTAssertEqual(observed.summary(host:host,scope:scope,now:now).trustedSamples,1)
        XCTAssertEqual(observed.summary(host:host,scope:.init(networkClass:"wifi",networkGeneration:2),now:now).trustedSamples,0)
        XCTAssertEqual(observed.rehydratedFromDisk(networkGeneration:1,now:now).summary(host:host,scope:scope,now:now).trustedSamples,0)
        for invalid in [-1,60_001] {
            sample.nativeVideoLegToFirstObservedBodyMilliseconds=invalid
            observed.record(sample,scope:scope,now:now)
            XCTAssertNil(observed.samplesByKey.values.first?.last?.nativeVideoLegToFirstObservedBodyMilliseconds)
        }
        for flags in [(true,true),(false,false)] {
            let invalid=PlaybackCDNRouteHealthSample(host:host,networkClass:"wifi",recordedAt:now,
                succeeded:flags.0,isStartup:flags.1,slowStartup:false,buffered:false,startupMilliseconds:nil,
                nativeVideoLegToFirstObservedBodyMilliseconds:1)
            // Failed or anchor/startup rows cannot carry native-body observations.
            observed.record(invalid,scope:scope,now:now)
            XCTAssertNil(observed.samplesByKey.values.first?.last?.nativeVideoLegToFirstObservedBodyMilliseconds)
        }
    }

    func testVideoSingleRequestReleasePolicyKeepsDebugABAndRequiresActualSignedExpiry() {
        XCTAssertFalse(MPVVideoOpenRangeHandoff.policyEnabled(debug:true,explicitDebug:false))
        XCTAssertTrue(MPVVideoOpenRangeHandoff.policyEnabled(debug:true,explicitDebug:true))
        XCTAssertTrue(MPVVideoOpenRangeHandoff.policyEnabled(debug:false,explicitDebug:false))
        let now=Date(timeIntervalSince1970:2_000_000_000)
        func allows(_ query:String)->Bool {
            MPVVideoOpenRangeHandoff.signedURLHasReusableExpiry(URL(string:"https://upos-sz-mirrorcos.bilivideo.com/video.m4s?"+query)!,now:now)
        }
        XCTAssertFalse(allows("opaque=fixture"))
        XCTAssertFalse(allows("deadline=1999999999"))
        XCTAssertFalse(allows("deadline=2000000090"))
        XCTAssertTrue(allows("deadline=2000000091"))
    }

    #if DEBUG
    private func audioOpenRangeOwner(generation:UInt64,expiry:Date,source:URL,backups:[URL]=[]) throws
        -> (MPVAudioRelayBindingExperiment.Owner,MPVStableVideoRangeRelayScope) {
        let audio=try JSONDecoder().decode(DASHStream.self,from:JSONSerialization.data(withJSONObject:[
            "id":30280,"baseUrl":source.absoluteString,"backupUrl":backups.map(\.absoluteString),"codecs":"mp4a.40.2","bandwidth":198618,
            "SegmentBase":["Initialization":"0-1023","indexRange":"1024-2047"]]))
        let attempt=UUID(),account="fixture-account"
        let scope=MPVStableVideoRangeRelayScope(sessionID:attempt.uuidString,accountScope:account,
            representationID:MPVStableVideoRangeRelay.experimentalAudioRepresentationID(audio),
            approvedURLs:[source],isAutomaticSelection:true)
        let videoScope=MPVStableVideoRangeRelayScope(sessionID:attempt.uuidString,accountScope:account,
            representationID:"fixture-video",approvedURLs:[source],isAutomaticSelection:true)
        return(.init(attempt:.desktop(attempt),seekEpoch:0,mediaBVID:"fixture",cid:42,
            sourceScope:.init(accountScope:account,networkGeneration:generation),relayScope:scope,
            selectedAudio:audio,reusableUntil:expiry),videoScope)
    }

    func testSharedRetainedAudioRoundExactOwnerAndNoVideoTransfer() throws {
        typealias Policy=SharedAudioRecoveryVideoRetention
        let videoURL=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/video.m4s?deadline=4100000000")!
        let videoBackup=URL(string:"https://upos-sz-mirrorbd.bilivideo.com/video.m4s?deadline=4100000000")!
        let audio1URL=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/audio.m4s?deadline=4100000000")!
        let audio2URL=URL(string:"https://upos-sz-mirrorbd.bilivideo.com/audio2.m4s?deadline=4100000000")!
        func stream(_ fields:[String:Any]) throws -> DASHStream {
            try JSONDecoder().decode(DASHStream.self,from:JSONSerialization.data(withJSONObject:fields))
        }
        let video=try stream(["id":112,"baseUrl":videoURL.absoluteString,"backupUrl":[videoBackup.absoluteString],
            "codecs":"hev1.1.6.L120.B0","codecid":12,"bandwidth":1_500_000,"width":1920,"height":1080,"frame_rate":"30"])
        let audio1=try stream(["id":30280,"baseUrl":audio1URL.absoluteString,"codecs":"mp4a.40.2","bandwidth":198618])
        let audio2=try stream(["id":30232,"baseUrl":audio2URL.absoluteString,"codecs":"mp4a.40.2","bandwidth":99618])
        func variant(videoURL:URL,quality:Int=112)->PlayVariant {
            .init(quality:quality,title:"fixture",videoURL:videoURL,audioURL:audio1URL,
                videoStream:video,audioStream:audio1,codec:"HEVC",resolution:"1080",frameRate:"30",
                bandwidth:1_500_000,isHDR:false,badge:nil)
        }
        let oldVariant=variant(videoURL:videoURL)
        let nextVariant=oldVariant.replacingAudio(stream:audio2,url:audio2URL)
        XCTAssertTrue(Policy.sameVideoRendition(oldVariant,nextVariant))
        XCTAssertFalse(Policy.sameVideoRendition(oldVariant,variant(videoURL:videoBackup)))
        XCTAssertFalse(Policy.sameVideoRendition(oldVariant,variant(videoURL:videoURL,quality:80)))
        let now=Date(timeIntervalSince1970:1_800_000_000)
        let expiry=now.addingTimeInterval(3600),account="123|7"
        func declaration(credential:Int=7,epoch:UInt64=4,expiry overrideExpiry:Date?=nil,
                         urls overrideURLs:[URL]?=nil,quality:Int=112)->Policy.Declaration {
            .init(bvid:"fixture",cid:42,accountMID:123,credentialVersion:credential,accountScope:"123|\(credential)",
                networkScope:.init(networkClass:"wifi",networkGeneration:epoch),networkSelection:.automatic,
                streamSource:.defaultValue,requiresHardwareDecode:true,prefersBackup:false,cellular:false,
                video:video,quality:quality,range:.sdr,selectedURL:videoURL.absoluteString,
                orderedVideoURLs:(overrideURLs ?? [videoURL,videoBackup]).map(\.absoluteString),reusableUntil:overrideExpiry ?? expiry)
        }
        let old=Policy.AudioRound(video:declaration(),variant:oldVariant,candidates:[audio1URL],scopedExcluded:[])
        let next=Policy.AudioRound(video:declaration(),variant:nextVariant,candidates:[audio2URL],scopedExcluded:[])
        let strict=SharedAudioAttemptReceipt(admitted:[audio1URL],confirmed:[audio1URL],redirects:[audio1URL])
        let noRedirect=SharedAudioAttemptReceipt(admitted:[audio1URL],confirmed:[audio1URL])
        let loopback=URL(string:"http://127.0.0.1:12345/fixture")!
        let desktopAttempt=UUID()
        for attempt in [MPVDirectVideoOpenReceipt.Attempt.desktop(desktopAttempt),.mobile(8)] {
            let session:String
            switch attempt {
            case .desktop(let uuid):session=uuid.uuidString
            case .mobile(let generation):session="fixture-\(generation)"
            }
            let relayScope=try MPVStableVideoRangeRelayScope.resolveDeclaredVideo(stream:video,selectedVideoURL:videoURL,
                sessionID:session,accountScope:account,cdnPreference:.automatic,usesAutomaticSelection:true,
                approvedDeclaredOrder:[videoURL,videoBackup]).get()
            func owner(mediaID:String="owner",seekEpoch:UInt64=0,paused:Bool=false,
                       resume:Double=0,relayScope overrideScope:MPVStableVideoRangeRelayScope?=nil)->Policy.Owner {
                .init(mediaOwnerID:mediaID,attempt:attempt,relayScope:overrideScope ?? relayScope,seekEpoch:seekEpoch,resumeTime:resume,paused:paused)
            }
            let currentOwner=owner()
            XCTAssertTrue(Policy.mayRetain(previous:old,next:next,exhausted:strict,owner:currentOwner,
                currentRound:1,ownerCurrent:true,now:now))
            let receipt=try XCTUnwrap(Policy.issue(previous:old,next:next,exhausted:strict,owner:currentOwner,
                currentRound:1,ownerCurrent:true,verifiedRelayURL:loopback,now:now))
            XCTAssertTrue(receipt.permits(owner:currentOwner,round:next,roundNumber:2,verifiedRelayURL:loopback,ownerCurrent:true,now:now))
            // The actual native Relay proof is mandatory; expired, stale,
            // changed seek/pause/media/round or wrong URL cannot consume it.
            XCTAssertFalse(receipt.permits(owner:currentOwner,round:next,roundNumber:2,verifiedRelayURL:nil,ownerCurrent:true,now:now))
            XCTAssertFalse(receipt.permits(owner:currentOwner,round:next,roundNumber:2,verifiedRelayURL:loopback,ownerCurrent:false,now:now))
            XCTAssertFalse(receipt.permits(owner:currentOwner,round:next,roundNumber:2,verifiedRelayURL:loopback,ownerCurrent:true,now:expiry))
            XCTAssertFalse(receipt.permits(owner:currentOwner,round:next,roundNumber:3,verifiedRelayURL:loopback,ownerCurrent:true,now:now))
            for changedOwner in [owner(mediaID:"other"),owner(seekEpoch:1),owner(paused:true),owner(resume:1)] {
                XCTAssertFalse(receipt.permits(owner:changedOwner,round:next,roundNumber:2,verifiedRelayURL:loopback,ownerCurrent:true,now:now))
            }
            for changedDeclaration in [declaration(credential:8),declaration(epoch:5),
                declaration(expiry:expiry.addingTimeInterval(1)),declaration(urls:[videoBackup,videoURL]),declaration(quality:80)] {
                let changed=Policy.AudioRound(video:changedDeclaration,variant:nextVariant,candidates:[audio2URL],scopedExcluded:[])
                XCTAssertFalse(Policy.mayRetain(previous:old,next:changed,exhausted:strict,owner:currentOwner,
                    currentRound:1,ownerCurrent:true,now:now))
                XCTAssertFalse(receipt.permits(owner:currentOwner,round:changed,roundNumber:2,verifiedRelayURL:loopback,ownerCurrent:true,now:now))
            }
            let wrongScope=MPVStableVideoRangeRelayScope(sessionID:"other",accountScope:relayScope.accountScope,
                representationID:relayScope.representationID,approvedURLs:relayScope.approvedURLs,isAutomaticSelection:true)
            XCTAssertFalse(Policy.mayRetain(previous:old,next:next,exhausted:strict,owner:owner(relayScope:wrongScope),
                currentRound:1,ownerCurrent:true,now:now))
            XCTAssertFalse(Policy.mayRetain(previous:old,next:next,exhausted:noRedirect,owner:currentOwner,
                currentRound:1,ownerCurrent:true,now:now))
            XCTAssertFalse(Policy.mayRetain(previous:old,next:next,exhausted:strict,owner:currentOwner,
                currentRound:3,ownerCurrent:true,now:now))
            XCTAssertNil(Policy.issue(previous:old,next:next,exhausted:strict,owner:currentOwner,
                currentRound:1,ownerCurrent:true,verifiedRelayURL:nil,now:now))
            XCTAssertNil(Policy.issue(previous:old,next:next,exhausted:strict,owner:currentOwner,
                currentRound:1,ownerCurrent:true,verifiedRelayURL:videoURL,now:now))
        }
    }

    func testSharedPreparationAdmissionNoAudioDirectAndManualFallbackArePreserved() throws {
        let video=URL(string:"file:///tmp/fixture-progressive.mp4")!
        let audio=URL(string:"file:///tmp/fixture-audio.m4a")!
        let progressive=SharedRelayStartupExecution.admitPreparation(video:video,ownerCurrent:true,
            audio:.direct(files:[],fallback:nil,expectsExternalAudio:false))
        guard case .submit(let direct)=progressive else{return XCTFail("progressive/no external track must stay playable")}
        XCTAssertEqual(direct.video,video)
        XCTAssertTrue(direct.audioFiles.isEmpty)
        XCTAssertNil(direct.fallbackAudio)
        XCTAssertNil(direct.deferredInitialPrimary)
        let manual=SharedRelayStartupExecution.admitPreparation(video:video,ownerCurrent:true,
            audio:.direct(files:[audio],fallback:[],expectsExternalAudio:true))
        guard case .submit(let selected)=manual else{return XCTFail("manual exact track must remain")}
        XCTAssertEqual(selected.audioFiles,[audio])
        XCTAssertEqual(selected.fallbackAudio,[])
        XCTAssertEqual(manual.diagnosticLabel,"submit")
        let expectedButMissing=SharedRelayStartupExecution.admitPreparation(video:video,ownerCurrent:true,
            audio:.direct(files:[],fallback:nil,expectsExternalAudio:true))
        XCTAssertEqual(expectedButMissing.diagnosticLabel,"noAdmissibleCandidate")
        XCTAssertNil(expectedButMissing.selection)
        let fallbackOnly=SharedRelayStartupExecution.admitPreparation(video:video,ownerCurrent:true,
            audio:.direct(files:[],fallback:[audio],expectsExternalAudio:true))
        XCTAssertEqual(fallbackOnly.selection?.fallbackAudio,[audio])
    }

    func testSharedPreparationAdmissionValidDeferredRawAndFallbackWithoutForeignOrFailedRoute() throws {
        let video=URL(string:"https://fixture.bilivideo.com/video.m4s?deadline=4100000000")!
        let primary=URL(string:"https://fixture.bilivideo.com/audio.m4s?token=exact%2Fvalue")!
        let backup=URL(string:"https://backup-fixture.bilivideo.com/audio.m4s?deadline=4100000000")!
        let foreign=URL(string:"https://foreign.invalid/audio.m4s")!
        let receipt=SharedAudioAttemptReceipt(admitted:[primary,backup],confirmed:[backup])
        func outcome(files:[String]=[],fallback:[String]?=nil,deferred:String?=nil)->MPVAudioStartupPrecheck.Outcome {
            .init(audioFiles:files,fallbackAudio:fallback,allConfirmedUnavailable:false,lastFailedAudioHost:nil,lastFailedStatusCode:nil,
                lastFailureReason:nil,elapsedMs:1,skippedDeadCount:0,probedCount:1,deferredInitialPrimary:deferred)
        }
        let deferred=SharedRelayStartupExecution.admitPreparation(video:video,ownerCurrent:true,
            audio:.prechecked(outcome(fallback:[backup.absoluteString,foreign.absoluteString],deferred:primary.absoluteString),receipt:receipt))
        guard case .submit(let ready)=deferred else{return XCTFail("exact local/deferred winner should remain playable")}
        XCTAssertEqual(ready.video,video)
        XCTAssertEqual(ready.deferredInitialPrimary,primary)
        XCTAssertEqual(ready.fallbackAudio,[])
        XCTAssertTrue(ready.audioFiles.isEmpty)
        let raw=SharedRelayStartupExecution.admitPreparation(video:video,ownerCurrent:true,
            audio:.prechecked(outcome(files:[primary.absoluteString]),receipt:receipt))
        guard case .submit(let synchronous)=raw else{return XCTFail("verified raw track must remain usable")}
        XCTAssertEqual(synchronous.audioFiles,[primary])
        XCTAssertEqual(synchronous.fallbackAudio,[]) // external verification sentinel
        let fallbackOnly=SharedRelayStartupExecution.admitPreparation(video:video,ownerCurrent:true,
            audio:.prechecked(outcome(fallback:[foreign.absoluteString,primary.absoluteString],deferred:backup.absoluteString),receipt:receipt))
        guard case .submit(let fallback)=fallbackOnly else{return XCTFail("do not discard a still-admitted fallback")}
        XCTAssertNil(fallback.deferredInitialPrimary)
        XCTAssertEqual(fallback.fallbackAudio,[primary])
        XCTAssertTrue(fallback.audioFiles.isEmpty)
    }

    func testSharedPreparationAdmissionDistinctRecoveryAndStaleOwner() {
        let video=URL(string:"https://fixture.bilivideo.com/video.m4s")!
        let audio=URL(string:"https://fixture.bilivideo.com/audio.m4s")!
        func result(confirmed:Bool)->MPVAudioStartupPrecheck.Outcome {
            .init(audioFiles:[],fallbackAudio:nil,allConfirmedUnavailable:confirmed,lastFailedAudioHost:nil,lastFailedStatusCode:nil,
                lastFailureReason:nil,elapsedMs:1,skippedDeadCount:0,probedCount:0)
        }
        let receipt=SharedAudioAttemptReceipt(admitted:[audio])
        let unknown=SharedRelayStartupExecution.admitPreparation(video:video,ownerCurrent:true,
            audio:.prechecked(result(confirmed:false),receipt:receipt))
        XCTAssertEqual(unknown.diagnosticLabel,"noAdmissibleCandidate")
        XCTAssertNil(unknown.selection)
        XCTAssertFalse(receipt.hasExhaustedEligible)
        var actualConfirmed=MPVAudioStartupPrecheck.Outcome(audioFiles:[],fallbackAudio:nil,allConfirmedUnavailable:true,
            lastFailedAudioHost:audio.host,lastFailedStatusCode:302,lastFailureReason:"redirect",elapsedMs:1,skippedDeadCount:0,probedCount:1)
        actualConfirmed.confirmedFailedURLs=[audio]
        let confirmed=SharedRelayStartupExecution.admitPreparation(video:video,ownerCurrent:true,
            audio:.prechecked(actualConfirmed,receipt:.init(admitted:[audio],confirmed:[audio])))
        XCTAssertEqual(confirmed.diagnosticLabel,"confirmedExhausted")
        let scopedOnly=SharedRelayStartupExecution.admitPreparation(video:video,ownerCurrent:true,
            audio:.prechecked(result(confirmed:true),receipt:.init(admitted:[],scopedExcluded:[audio])))
        XCTAssertEqual(scopedOnly.diagnosticLabel,"noAdmissibleCandidate")
        let mismatchedReceipt=SharedRelayStartupExecution.admitPreparation(video:video,ownerCurrent:true,
            audio:.prechecked(actualConfirmed,receipt:receipt))
        XCTAssertEqual(mismatchedReceipt.diagnosticLabel,"noAdmissibleCandidate")
        actualConfirmed.confirmedFailedURLs=[video]
        let mismatchedObservation=SharedRelayStartupExecution.admitPreparation(video:video,ownerCurrent:true,
            audio:.prechecked(actualConfirmed,receipt:.init(admitted:[audio],confirmed:[audio])))
        XCTAssertEqual(mismatchedObservation.diagnosticLabel,"noAdmissibleCandidate")
        var transient=result(confirmed:false)
        transient.transientUnavailableURLs=[audio]
        let temporary=SharedRelayStartupExecution.admitPreparation(video:video,ownerCurrent:true,
            audio:.prechecked(transient,receipt:receipt))
        XCTAssertEqual(temporary.diagnosticLabel,"transientUnavailable")
        XCTAssertFalse(receipt.hasExhaustedEligible)
        var staleReceipt=receipt;staleReceipt.invalidate()
        let stale=SharedRelayStartupExecution.admitPreparation(video:video,ownerCurrent:true,
            audio:.prechecked(result(confirmed:false),receipt:staleReceipt))
        XCTAssertEqual(stale.diagnosticLabel,"stale")
        XCTAssertEqual(SharedRelayStartupExecution.admitPreparation(video:video,ownerCurrent:false,
            audio:.direct(files:[],fallback:nil,expectsExternalAudio:false)).diagnosticLabel,"stale")
        XCTAssertEqual(SharedRelayStartupExecution.admitPreparation(video:video,ownerCurrent:false,
            audio:.prechecked(result(confirmed:true),receipt:receipt)).diagnosticLabel,"stale")
    }

    func testSharedScopedOnlyReceiptRequiresExactCoverageBeforeCompatibility() throws {
        let primary=URL(string:"https://fixture.bilivideo.com/audio.m4s")!
        let backup=URL(string:"https://backup-fixture.bilivideo.com/audio.m4s")!
        let declared=try JSONDecoder().decode(DASHStream.self,from:JSONSerialization.data(withJSONObject:[
            "id":30280,"baseUrl":primary.absoluteString,"backupUrl":[backup.absoluteString],"codecs":"mp4a.40.2","bandwidth":198618]))
        let hostOnly=SharedAudioAttemptReceipt(admitted:[],scopedExcluded:[primary,backup])
        XCTAssertTrue(hostOnly.matchesDeclaredStream(declared))
        XCTAssertFalse(hostOnly.hasExhaustedEligible)
        XCTAssertFalse(hostOnly.authorizesCompatibleAudio(for:declared))
        let partial=SharedAudioAttemptReceipt(admitted:[],scopedExcluded:[primary,backup],confirmed:[primary])
        XCTAssertFalse(partial.hasExhaustedEligible)
        XCTAssertFalse(partial.authorizesCompatibleAudio(for:declared))
        let exactPrior=SharedAudioAttemptReceipt(admitted:[],scopedExcluded:[primary,backup],confirmed:[primary,backup])
        XCTAssertTrue(exactPrior.hasExhaustedEligible)
        XCTAssertTrue(exactPrior.authorizesCompatibleAudio(for:declared))
        XCTAssertFalse(exactPrior.authorizesSecondCompatibleAudio(for:declared))
        let actualAdmitted=SharedAudioAttemptReceipt(admitted:[primary],scopedExcluded:[backup],confirmed:[primary],redirects:[primary])
        XCTAssertTrue(actualAdmitted.hasExhaustedEligible)
        XCTAssertTrue(actualAdmitted.authorizesCompatibleAudio(for:declared))
        XCTAssertTrue(actualAdmitted.authorizesSecondCompatibleAudio(for:declared))
        let unprobedAdmitted=SharedAudioAttemptReceipt(admitted:[primary,backup],confirmed:[primary],redirects:[primary])
        XCTAssertFalse(unprobedAdmitted.hasExhaustedEligible)
        XCTAssertFalse(unprobedAdmitted.authorizesCompatibleAudio(for:declared))
    }

    func testSharedEarlyArbitrationEvidenceCannotRetireAfterVideoJoinOrWithoutProof() {
        XCTAssertFalse(SharedRelayStartupExecution.shouldResolveEarlyAudio(videoJoinStarted:false,evidence:.notTerminal))
        XCTAssertTrue(SharedRelayStartupExecution.shouldResolveEarlyAudio(videoJoinStarted:false,evidence:.currentAttemptTerminal))
        XCTAssertTrue(SharedRelayStartupExecution.shouldResolveEarlyAudio(videoJoinStarted:false,evidence:.exactRedirectRecoveryAuthorized))
        XCTAssertFalse(SharedRelayStartupExecution.shouldResolveEarlyAudio(videoJoinStarted:true,evidence:.currentAttemptTerminal))
        XCTAssertFalse(SharedRelayStartupExecution.shouldResolveEarlyAudio(videoJoinStarted:true,evidence:.exactRedirectRecoveryAuthorized))
    }


    // The same actual event collector runs in Mac and iOS targets. These
    // non-cooperative held producers deliberately ignore Task cancellation;
    // every test releases them even when an assertion fails.
    func testSharedPreparationEarlyAudioRetiresWithoutDrainingHeldVideo() async throws {
        for boundary in [SharedRelayStartupExecution.JoinBoundary.videoAdmissionFirst,.bothBeforeAdmission] {
            let held=AsyncGate(),entered=AsyncGate()
            defer {held.open()}
            let counts=OSAllocatedUnfairLock(initialState:[0,0,0])
            let video=Task.detached {
                counts.withLock{$0[0]+=1};entered.open()
                await held.wait()
                return SharedRelayStartupExecution.Result(url:nil,scheduledAt:0,workerDoneAt:1)
            }
            await entered.wait()
            let audio=Task.detached {counts.withLock{$0[1]+=1};return 302}
            let collector=Task{@MainActor in
                await SharedRelayStartupExecution.collect(video:video,audio:audio,boundary:boundary,
                    stopOwnedVideo:{counts.withLock{$0[2]+=1}},onEarlyAudio:{evidence in
                        SharedRelayStartupExecution.shouldResolveEarlyAudio(videoJoinStarted:false,
                            evidence:evidence==302 ? .exactRedirectRecoveryAuthorized:.notTerminal)
                            ? .retireOwnedVideo:.wait
                    })
            }
            let finished=await PendingTaskDeadline.finishes(collector,within:1_000_000_000)
            XCTAssertTrue(finished,"return before held video producer acknowledges cancellation")
            XCTAssertTrue(video.isCancelled)
            XCTAssertFalse(audio.isCancelled)
            XCTAssertEqual(counts.withLock{$0},[1,1,1])
            held.open()
            if case .earlyAudio(let result)=await collector.value {XCTAssertEqual(result,302)}
            else{XCTFail("expected early audio")}
            _=await video.value
        }
    }


    func testSharedPreparationCommittedAdapterRecoveryIsNotCanceledTwice() async throws {
        let held=AsyncGate()
        defer{held.open()}
        let counts=OSAllocatedUnfairLock(initialState:[0,0])
        let video=Task.detached {
            await held.wait()
            return SharedRelayStartupExecution.Result(url:nil,scheduledAt:0,workerDoneAt:1)
        }
        let audio=Task.detached {302}
        let collector=Task{@MainActor in
            await SharedRelayStartupExecution.collect(video:video,audio:audio,boundary:.videoAdmissionFirst,
                stopOwnedVideo:{counts.withLock{$0[1]+=1}},onEarlyAudio:{result in
                    guard result==302 else{return .wait}
                    // The real adapter commits its previous owner's retirement
                    // synchronously; the event collector must not retire it again.
                    video.cancel();counts.withLock{$0[0]+=1};return .ownerTransitioned
                })
        }
        let finished=await PendingTaskDeadline.finishes(collector,within:1_000_000_000)
        XCTAssertTrue(finished)
        XCTAssertTrue(video.isCancelled)
        XCTAssertFalse(audio.isCancelled)
        XCTAssertEqual(counts.withLock{$0},[1,0])
        held.open()
        if case .earlyAudio(let evidence)=await collector.value{XCTAssertEqual(evidence,302)}
        else{XCTFail("expected committed recovery")}
        _=await video.value
    }

    func testSharedPreparationVideoFirstDoesNotCancelBorrowedAudioAndPairWaits() async throws {
        for boundary in [SharedRelayStartupExecution.JoinBoundary.videoAdmissionFirst,.bothBeforeAdmission] {
            let held=AsyncGate(),entered=AsyncGate()
            defer{held.open()}
            let counts=OSAllocatedUnfairLock(initialState:[0,0,0])
            let audio=Task.detached {
                counts.withLock{$0[1]+=1};entered.open()
                await held.wait();return 206
            }
            await entered.wait()
            let video=Task.detached {
                counts.withLock{$0[0]+=1}
                return SharedRelayStartupExecution.Result(url:URL(string:"http://127.0.0.1:1/test"),scheduledAt:0,workerDoneAt:1)
            }
            let collector=Task{@MainActor in
                await SharedRelayStartupExecution.collect(video:video,audio:audio,boundary:boundary,
                    stopOwnedVideo:{counts.withLock{$0[2]+=1}},onEarlyAudio:{_ in .wait})
            }
            if boundary == .videoAdmissionFirst {
                let finished=await PendingTaskDeadline.finishes(collector,within:1_000_000_000)
                XCTAssertTrue(finished,"desktop route admission must not wait for held audio")
                if finished,case .video(let result,let observed)=await collector.value {
                    XCTAssertNotNil(result.url);XCTAssertNil(observed)
                }else if finished{XCTFail("expected video")}
            }else{
                let prematurelyFinished=await PendingTaskDeadline.finishes(collector,within:30_000_000)
                XCTAssertFalse(prematurelyFinished)
            }
            XCTAssertFalse(audio.isCancelled)
            held.open()
            if case .video(let result,let observed)=await collector.value {
                XCTAssertNotNil(result.url)
                if boundary == .bothBeforeAdmission {XCTAssertEqual(observed,206)}
            }else{XCTFail("expected video")}
            let sameAudio=await audio.value
            XCTAssertEqual(sameAudio,206)
            XCTAssertEqual(counts.withLock{$0},[1,1,0])
        }
    }

    func testSharedPreparationOwnerCancellationDoesNotDrainOrCancelNextOwner() async throws {
        let oldVideoGate=AsyncGate(),oldAudioGate=AsyncGate()
        defer{oldVideoGate.open();oldAudioGate.open()}
        let counts=OSAllocatedUnfairLock(initialState:[0,0,0])
        let oldVideo=Task.detached {
            await oldVideoGate.wait()
            return SharedRelayStartupExecution.Result(url:nil,scheduledAt:0,workerDoneAt:1)
        }
        let oldAudio=Task.detached {await oldAudioGate.wait();return 302}
        let old=Task{@MainActor in
            await SharedRelayStartupExecution.collect(video:oldVideo,audio:oldAudio,boundary:.bothBeforeAdmission,
                stopOwnedVideo:{counts.withLock{$0[0]+=1}},onEarlyAudio:{_ in
                    counts.withLock{$0[1]+=1};return .retireOwnedVideo})
        }
        let newVideo=Task.detached {
            return SharedRelayStartupExecution.Result(url:URL(string:"http://127.0.0.1:1/new"),scheduledAt:0,workerDoneAt:1)
        }
        let newAudio=Task.detached {206}
        old.cancel()
        let finished=await PendingTaskDeadline.finishes(old,within:1_000_000_000)
        XCTAssertTrue(finished)
        XCTAssertTrue(oldVideo.isCancelled);XCTAssertTrue(oldAudio.isCancelled)
        let next=await SharedRelayStartupExecution.collect(video:newVideo,audio:newAudio,boundary:.bothBeforeAdmission,
            stopOwnedVideo:{counts.withLock{$0[2]+=1}},onEarlyAudio:{_ in .wait})
        XCTAssertFalse(newVideo.isCancelled);XCTAssertFalse(newAudio.isCancelled)
        if case .video(let result,let audio)=next{XCTAssertEqual(result.url?.path,"/new");XCTAssertEqual(audio,206)}
        else{XCTFail("next owner must remain independent")}
        oldVideoGate.open();oldAudioGate.open()
        if case .cancelled=await old.value {}else{XCTFail("old owner cannot publish a late value")}
        _=await oldVideo.value;_=await oldAudio.value
        XCTAssertEqual(counts.withLock{$0},[1,0,0])
    }


    @MainActor func testSharedVideoAdmissionUsesExactRestoredAnchorAndManualBlock() {
        typealias V=SharedRelayStartupExecution
        typealias Relay=MPVStableVideoRangeRelay
        let restored=URL(string:"https://upos-sz-mirrorbd.bilivideo.com/upgcxcode/v.m4s?token=real%2Fa")!
        let rewritten=URL(string:"https://upos-sz-mirrorbd.bilivideo.com/upgcxcode/v.m4s?token=foreign")!
        let backup=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/v.m4s?token=backup")!
        let local=URL(string:"http://127.0.0.1:9/fixture")!
        let blocked=Relay.RelayStartCandidateEvidence(url:restored,disposition:.confirmedUnplayable,reason:"rejected",statusCode:404)
        func choose(_ evidence:[URL:Relay.RelayStartCandidateEvidence]=[:],_ excluded:Set<URL>=[],
            automatic:Bool=false,localURL:URL?=nil,anchor:URL?=nil,current:Bool=true)->V.VideoRouteAdmission<Int>{
            V.resolveVideo(localURL:localURL,pinnedAnchor:anchor,approvedURLs:[restored,backup],evidence:evidence,
                excludedURLs:excluded,isAutomaticSelection:automatic,excludeBiliMCDN:true,ownerCurrent:current,
                cleanAlternate:{nil})
        }
        if case .direct(let url)=choose(){XCTAssertEqual(url.absoluteString,restored.absoluteString)}
        else{XCTFail("must use intact declaration, not rewritten selected input")}
        XCTAssertNil(Relay.selectDirectFallbackURL(primaryURL:rewritten,approvedURLs:[restored,backup],
            evidence:[:],isAutomaticSelection:false,excludeBiliMCDN:true))
        if case .terminal(let evidence)=choose([restored:blocked]){
            XCTAssertEqual(evidence.confirmedFailures,[restored])
        }else{XCTFail("manual blocked must not directly open primary or backup")}
        if case .direct(let url)=choose([restored:blocked],automatic:true){XCTAssertEqual(url,backup)}
        else{XCTFail("automatic can use exact declared backup")}
        if case .direct(let url)=choose([:], [restored],automatic:true){XCTAssertEqual(url,backup)}
        else{XCTFail("already excluded primary must not be retried")}
        if case .ready(let url)=choose(localURL:local,anchor:restored){XCTAssertEqual(url,local)}
        else{XCTFail("authorized listener")}
        if case .direct(let url)=choose(localURL:local,anchor:rewritten){XCTAssertEqual(url,restored)}
        else{XCTFail("foreign listener proof must not submit local, only exact current raw anchor")}
        if case .terminal(let evidence)=choose([restored:blocked],localURL:local,anchor:rewritten){
            XCTAssertEqual(evidence.reason,"localRelayAnchorUnverified")
            XCTAssertFalse(evidence.hasCurrentConfirmedCoverage)
        }else{XCTFail("invalid listener must not reopen a blocked anchor")}
        if case .stale=choose(current:false){}else{XCTFail("stale owner cannot submit")}
    }

    @MainActor func testSharedVideoAdmissionExactRedirectTrapAndRestrictedMCDNFallback() {
        typealias V=SharedRelayStartupExecution
        typealias Relay=MPVStableVideoRangeRelay
        let primary=URL(string:"https://upos-sz-mirrorbd.bilivideo.com/upgcxcode/video.m4s?token=one")!
        let mcdn=URL(string:"https://xy1.mcdn.bilivideo.cn/upgcxcode/video.m4s?token=two")!
        let alternate=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/alternate.m4s?token=three")!
        let rejected=Relay.RelayStartCandidateEvidence(url:primary,disposition:.confirmedUnplayable,reason:"disallowedRedirect",statusCode:302)
        var providerCalls=0
        func choose(_ evidence:[URL:Relay.RelayStartCandidateEvidence],exclude:Bool,provide:Bool,
                    automatic:Bool=true)->V.VideoRouteAdmission<String>{
            V.resolveVideo(localURL:nil,pinnedAnchor:nil,approvedURLs:[primary,mcdn],evidence:evidence,
                excludedURLs:[],isAutomaticSelection:automatic,excludeBiliMCDN:exclude,ownerCurrent:true,
                cleanAlternate:{providerCalls+=1;return provide ? .init(payload:"sameQ",url:alternate):nil})
        }
        if case .sameQualityAlternate(let value,let proof,let direct)=choose([primary:rejected],exclude:false,provide:true){
            XCTAssertEqual(value,"sameQ");XCTAssertEqual(proof,.redirectTrap);XCTAssertEqual(direct,mcdn)
        }else{XCTFail("exact redirect trap should prefer clean same-quality alternate")}
        if case .direct(let url)=choose([primary:rejected],exclude:false,provide:false){XCTAssertEqual(url,mcdn)}
        else{XCTFail("preserve explicitly permitted restricted fallback")}
        if case .terminal=choose([primary:rejected],exclude:true,provide:false){}else{XCTFail("blocked MCDN must stay blocked")}
        let before=providerCalls
        if case .terminal=choose([primary:rejected],exclude:false,provide:true,automatic:false){}else{XCTFail("manual must not switch codec")}
        XCTAssertEqual(providerCalls,before)
        let mismatch=Relay.RelayStartCandidateEvidence(url:alternate,disposition:.confirmedUnplayable,reason:"disallowedRedirect",statusCode:302)
        if case .direct(let url)=choose([primary:mismatch],exclude:false,provide:true){XCTAssertEqual(url,primary)}
        else{XCTFail("mismatched exact evidence cannot authorize rescue")}
    }

    @MainActor func testSharedVideoAdmissionOnlyConfirmedExhaustionAuthorizesNonRedirectAlternate() {
        typealias V=SharedRelayStartupExecution
        typealias Relay=MPVStableVideoRangeRelay
        let primary=URL(string:"https://upos-sz-mirrorbd.bilivideo.com/upgcxcode/video.m4s")!
        let backup=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/video.m4s")!
        let alternate=URL(string:"https://upos-sz-mirrorhw.bilivideo.com/upgcxcode/new.m4s")!
        func failure(_ url:URL,_ disposition:Relay.RelayURLProbeDisposition,_ code:Int?)->Relay.RelayStartCandidateEvidence{
            .init(url:url,disposition:disposition,reason:"fixture",statusCode:code)
        }
        var calls=0
        func choose(_ evidence:[URL:Relay.RelayStartCandidateEvidence],excluded:Set<URL>=[],candidate:URL?=nil)->V.VideoRouteAdmission<Int>{
            V.resolveVideo(localURL:nil,pinnedAnchor:nil,approvedURLs:[primary,backup],evidence:evidence,
                excludedURLs:excluded,isAutomaticSelection:true,excludeBiliMCDN:true,ownerCurrent:true,
                cleanAlternate:{calls+=1;return .init(payload:80,url:candidate ?? alternate)})
        }
        let all=[primary:failure(primary,.confirmedUnplayable,404),backup:failure(backup,.confirmedUnplayable,404)]
        if case .sameQualityAlternate(let value,let proof,let direct)=choose(all){
            XCTAssertEqual(value,80);XCTAssertEqual(proof,.confirmedDeclaredExhaustion);XCTAssertNil(direct)
            XCTAssertNotEqual(proof.recoveryReason,V.VideoAlternateProof.redirectTrap.recoveryReason)
            XCTAssertTrue(V.VideoAlternateProof.matchesRecoveryReason(proof.recoveryReason))
        }else{XCTFail("both exact confirmed and no direct candidate")}
        if case .terminal=choose(all,candidate:backup){}else{XCTFail("same failed URL cannot become alternate")}
        let previous=calls
        if case .terminal(let info)=choose([primary:failure(primary,.transientUnavailable,503),backup:all[backup]!] ){
            XCTAssertTrue(info.hasCurrentTransient);XCTAssertEqual(info.confirmedFailures,[backup])
            XCTAssertFalse(info.hasCurrentConfirmedCoverage)
        }else{XCTFail("temporary failure cannot authorize codec shortcut")}
        if case .terminal=choose([primary:failure(primary,.confirmedUnplayable,403),backup:all[backup]!]){}
        else{XCTFail("auth failure must retain existing upper recovery")}
        if case .terminal(let info)=choose([:],excluded:[primary,backup]){
            XCTAssertFalse(info.hasCurrentConfirmedCoverage);XCTAssertTrue(info.confirmedFailures.isEmpty)
        }else{XCTFail("no fresh confirmation cannot authorize shortcut")}
        let redirect=Relay.RelayStartCandidateEvidence(url:primary,disposition:.confirmedUnplayable,
            reason:"disallowedRedirect",statusCode:302)
        for code in [403,429] {
            if case .terminal(let info)=choose([primary:redirect,backup:failure(backup,.confirmedUnplayable,code)]){
                XCTAssertTrue(info.hasCurrentConfirmedCoverage)
            }else{XCTFail("mixed denied302 + auth/rate vetoes both alternate proofs")}
        }
        XCTAssertEqual(calls,previous)
    }


    @MainActor func testSharedVideoAdmissionConstructorFailureUsesScopeFactoryAnchor() throws {
        typealias V=SharedRelayStartupExecution
        let host="upos-sz-mirrorbd.bilivideo.com"
        let original=URL(string:"https://\(host)/upgcxcode/v.m4s?sign=literal%2Fa")!
        let rewrite=URL(string:"https://\(host)/upgcxcode/v.m4s?sign=rewritten")!
        let fixture="""
        {"id":80,"baseUrl":"\(original.absoluteString)","bandwidth":1200000,"codecs":"avc1.640028","codecid":7,"width":1920,"height":1080,"frameRate":"30"}
        """
        let stream=try JSONDecoder.bili.decode(DASHStream.self,from:Data(fixture.utf8))
        // Use a known mirror preference so its host matches the restored
        // manual declaration. No live setting change or listener is needed.
        let preference=PlaybackCDNPreference.bd
        XCTAssertEqual(preference.host,host)
        let scope=try MPVStableVideoRangeRelayScope.resolveDeclaredVideo(stream:stream,selectedVideoURL:rewrite,
            sessionID:"constructor",cdnPreference:preference,usesAutomaticSelection:false,excludeBiliMCDN:true).get()
        XCTAssertEqual(scope.approvedURLs.first?.absoluteString,original.absoluteString)
        let result:V.VideoRouteAdmission<Void>=V.resolveVideo(localURL:nil,pinnedAnchor:nil,approvedURLs:scope.approvedURLs,
            evidence:[:],excludedURLs:[],isAutomaticSelection:scope.isAutomaticSelection,excludeBiliMCDN:true,
            ownerCurrent:true,cleanAlternate:{nil})
        if case .direct(let chosen)=result{XCTAssertEqual(chosen.absoluteString,original.absoluteString)}
        else{XCTFail("constructor failure is not remote negative evidence")}
        let stale:V.VideoRouteAdmission<Void>=V.resolveVideo(localURL:nil,pinnedAnchor:nil,approvedURLs:scope.approvedURLs,
            evidence:[:],excludedURLs:[],isAutomaticSelection:scope.isAutomaticSelection,excludeBiliMCDN:true,
            ownerCurrent:false,cleanAlternate:{XCTFail("stale context cannot request alternate");return nil})
        if case .stale=stale{}else{XCTFail("retired context cannot raw submit")}
    }


    // Both actual adapters now use videoAdmissionFirst. A failed video can
    // enter route recovery before the unrelated owned audio completes, while
    // a valid video consumes that same single audio handle later.
    @MainActor func testSharedVideoFirstTerminalRetiresOwnedSlowAudioBeforeReplacement() async {
        typealias V=SharedRelayStartupExecution
        typealias Relay=MPVStableVideoRangeRelay
        let held=AsyncGate(),entered=AsyncGate()
        defer{held.open()}
        let starts=OSAllocatedUnfairLock(initialState:0)
        let audio=Task.detached {starts.withLock{$0+=1};entered.open();await held.wait();return 206}
        await entered.wait()
        let video=Task.detached {V.Result(url:nil,scheduledAt:0,workerDoneAt:1)}
        let join=Task{@MainActor in
            await V.collect(video:video,audio:audio,boundary:.videoAdmissionFirst,
                stopOwnedVideo:{},onEarlyAudio:{_ in .wait})
        }
        let finished=await PendingTaskDeadline.finishes(join,within:1_000_000_000)
        XCTAssertTrue(finished,"video failure admission cannot wait for unrelated held audio")
        if !finished{held.open()}
        if case .video(let result,nil)=await join.value {
            let primary=URL(string:"https://upos-sz-mirrorbd.bilivideo.com/v.m4s")!
            let evidence=Relay.RelayStartCandidateEvidence(url:primary,disposition:.confirmedUnplayable,reason:"fixture",statusCode:404)
            let route:V.VideoRouteAdmission<Void>=V.resolveVideo(localURL:result.url,pinnedAnchor:nil,
                approvedURLs:[primary],evidence:[primary:evidence],excludedURLs:[],
                isAutomaticSelection:true,excludeBiliMCDN:true,ownerCurrent:true,cleanAlternate:{nil})
            guard case .terminal=route else{return XCTFail("expected current video terminal")}
            // Production adapter performs this before publishing failure.
            audio.cancel()
            XCTAssertTrue(audio.isCancelled)
            let nextVideo=Task.detached{V.Result(url:URL(string:"http://127.0.0.1:9/new"),scheduledAt:0,workerDoneAt:1)}
            let nextAudio=Task.detached{206}
            let next=await V.collect(video:nextVideo,audio:nextAudio,boundary:.videoAdmissionFirst,
                stopOwnedVideo:{},onEarlyAudio:{_ in .wait})
            if case .video(let nextResult,_)=next{XCTAssertEqual(nextResult.url?.path,"/new")}
            else{XCTFail("replacement owner blocked by old audio")}
            XCTAssertFalse(nextAudio.isCancelled);XCTAssertFalse(nextVideo.isCancelled)
        }else{XCTFail("expected video result while audio still held")}
        held.open();_=await audio.value;XCTAssertEqual(starts.withLock{$0},1)
    }

    @MainActor func testSharedVideoFirstSuccessConsumesSameSlowAudioWithoutSecondProducer() async {
        typealias V=SharedRelayStartupExecution
        let held=AsyncGate(),entered=AsyncGate()
        defer{held.open()}
        let starts=OSAllocatedUnfairLock(initialState:0)
        let audio=Task.detached {starts.withLock{$0+=1};entered.open();await held.wait();return 206}
        await entered.wait()
        let local=URL(string:"http://127.0.0.1:9/video")!
        let declared=URL(string:"https://upos-sz-mirrorbd.bilivideo.com/v.m4s")!
        let video=Task.detached{V.Result(url:local,scheduledAt:0,workerDoneAt:1)}
        let join=Task{@MainActor in
            await V.collect(video:video,audio:audio,boundary:.videoAdmissionFirst,
                stopOwnedVideo:{},onEarlyAudio:{_ in .wait})
        }
        let finished=await PendingTaskDeadline.finishes(join,within:1_000_000_000)
        XCTAssertTrue(finished)
        if !finished{held.open()}
        if case .video(let result,nil)=await join.value {
            let route:V.VideoRouteAdmission<Void>=V.resolveVideo(localURL:result.url,pinnedAnchor:declared,
                approvedURLs:[declared],evidence:[:],excludedURLs:[],isAutomaticSelection:true,
                excludeBiliMCDN:true,ownerCurrent:true,cleanAlternate:{nil})
            if case .ready(let chosen)=route{XCTAssertEqual(chosen,local)}
            else{XCTFail("valid video should remain ready")}
        }else{XCTFail("audio not yet available")}
        XCTAssertFalse(audio.isCancelled)
        held.open()
        let result=await audio.value
        XCTAssertEqual(result,206);XCTAssertEqual(starts.withLock{$0},1)
    }


    @MainActor func testSharedVideoFirstDirectCanWaitSameBoundAudioBeforeClosing() async {
        typealias V=SharedRelayStartupExecution
        let held=AsyncGate(),entered=AsyncGate()
        defer{held.open()}
        let counts=OSAllocatedUnfairLock(initialState:[0,0])
        let audio=Task.detached{counts.withLock{$0[0]+=1};entered.open();await held.wait();return 206}
        await entered.wait()
        let video=Task.detached{V.Result(url:nil,scheduledAt:0,workerDoneAt:1)}
        let joined=Task{@MainActor in
            await V.collect(video:video,audio:audio,boundary:.videoAdmissionFirst,
                stopOwnedVideo:{counts.withLock{$0[1]+=1}},onEarlyAudio:{_ in .wait})
        }
        let finished=await PendingTaskDeadline.finishes(joined,within:1_000_000_000)
        XCTAssertTrue(finished)
        if !finished{held.open()}
        if case .video(let result,nil)=await joined.value{
            let candidate=URL(string:"https://upos-sz-mirrorbd.bilivideo.com/v.m4s")!
            let route:V.VideoRouteAdmission<Void>=V.resolveVideo(localURL:result.url,pinnedAnchor:nil,
                approvedURLs:[candidate],evidence:[:],excludedURLs:[],isAutomaticSelection:true,
                excludeBiliMCDN:true,ownerCurrent:true,cleanAlternate:{nil})
            if case .direct(let exact)=route{XCTAssertEqual(exact,candidate)}
            else{XCTFail("unknown video preflight allows exact declared direct")}
        }else{XCTFail("audio still held")}
        // If audio owns an outstanding relay reservation, route admission
        // is early but listener retirement waits on the existing audio task.
        XCTAssertFalse(audio.isCancelled);XCTAssertEqual(counts.withLock{$0},[1,0])
        held.open()
        let outcome=await audio.value
        XCTAssertEqual(outcome,206)
        counts.withLock{$0[1]+=1}
        XCTAssertEqual(counts.withLock{$0},[1,1])
    }

    @MainActor func testSharedVideoFirstKeepsActualMobileNoUsableAudioEarlyTerminal() async {
        typealias V=SharedRelayStartupExecution
        let held=AsyncGate(),entered=AsyncGate()
        defer{held.open()}
        let video=Task.detached{entered.open();await held.wait();return V.Result(url:nil,scheduledAt:0,workerDoneAt:1)}
        await entered.wait()
        let url=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/a.m4s")!
        var outcome=MPVAudioStartupPrecheck.Outcome(audioFiles:[],fallbackAudio:nil,allConfirmedUnavailable:true,
            lastFailedAudioHost:url.host,lastFailedStatusCode:302,lastFailureReason:"disallowedRedirect",elapsedMs:10,
            skippedDeadCount:0,probedCount:1)
        outcome.confirmedFailedURLs=[url];outcome.confirmedRedirectFailures=[url]
        let actual=outcome
        let audio=Task.detached{actual}
        let stopped=OSAllocatedUnfairLock(initialState:0)
        let join=Task{@MainActor in
            await V.collect(video:video,audio:audio,boundary:.videoAdmissionFirst,
                stopOwnedVideo:{stopped.withLock{$0+=1}},onEarlyAudio:{observed in
                    V.shouldResolveEarlyAudio(videoJoinStarted:false,
                        evidence:observed.noUsableAudioThisAttempt ? .currentAttemptTerminal:.notTerminal)
                        ? .retireOwnedVideo:.wait
                })
        }
        let finished=await PendingTaskDeadline.finishes(join,within:1_000_000_000)
        XCTAssertTrue(finished)
        XCTAssertTrue(video.isCancelled);XCTAssertEqual(stopped.withLock{$0},1)
        held.open()
        if case .earlyAudio(let observed)=await join.value{XCTAssertTrue(observed.noUsableAudioThisAttempt)}
        else{XCTFail("genuine terminal audio still takes priority before video admission")}
        _=await video.value
    }


    @MainActor func testSharedVideoFirstSlowAudioScopeRetiresWithoutAdmittingReplacement() async {
        typealias V=SharedRelayStartupExecution
        let held=AsyncGate(),entered=AsyncGate()
        defer{held.open()}
        let token=OSAllocatedUnfairLock(initialState:"account-old")
        let oldAudio=Task.detached{entered.open();await held.wait();return 206}
        await entered.wait()
        let video=Task.detached{V.Result(url:URL(string:"http://127.0.0.1:9/video"),scheduledAt:0,workerDoneAt:1)}
        let joined=Task{@MainActor in
            await V.collect(video:video,audio:oldAudio,boundary:.videoAdmissionFirst,stopOwnedVideo:{},onEarlyAudio:{_ in .wait})
        }
        let finished=await PendingTaskDeadline.finishes(joined,within:1_000_000_000)
        XCTAssertTrue(finished)
        if !finished{held.open()}
        if case .video(_,nil)=await joined.value{}else{XCTFail("video first")}
        XCTAssertEqual(V.preparationOwnerDisposition(generationCurrent:true,cancelled:false,scopeCurrent:true,
            capturedContextToken:"account-old",currentContextToken:token.withLock{$0}),.current)
        token.withLock{$0="account-new"}
        held.open();_=await oldAudio.value
        XCTAssertEqual(V.preparationOwnerDisposition(generationCurrent:true,cancelled:false,scopeCurrent:true,
            capturedContextToken:"account-old",currentContextToken:token.withLock{$0}),.staleScope)
        XCTAssertEqual(V.preparationOwnerDisposition(generationCurrent:true,cancelled:false,scopeCurrent:false,
            capturedContextToken:"account-new",currentContextToken:token.withLock{$0}),.staleScope)
        XCTAssertEqual(V.preparationOwnerDisposition(generationCurrent:false,cancelled:false,scopeCurrent:true,
            capturedContextToken:"account-old",currentContextToken:token.withLock{$0}),.superseded)
        XCTAssertEqual(V.preparationOwnerDisposition(generationCurrent:true,cancelled:true,scopeCurrent:true,
            capturedContextToken:"account-new",currentContextToken:token.withLock{$0}),.superseded)
        let url=URL(string:"https://upos-sz-mirrorbd.bilivideo.com/v.m4s")!
        let old=V.admitPreparation(video:url,ownerCurrent:V.preparationOwnerDisposition(generationCurrent:true,
            cancelled:false,scopeCurrent:true,capturedContextToken:"account-old",currentContextToken:token.withLock{$0}) == .current,
            audio:.direct(files:[],fallback:nil,expectsExternalAudio:false))
        XCTAssertEqual(old.diagnosticLabel,"stale");XCTAssertNil(old.selection)
        let replacement=V.admitPreparation(video:url,ownerCurrent:V.preparationOwnerDisposition(generationCurrent:true,
            cancelled:false,scopeCurrent:true,capturedContextToken:"account-new",currentContextToken:token.withLock{$0}) == .current,
            audio:.direct(files:[],fallback:nil,expectsExternalAudio:false))
        XCTAssertNotNil(replacement.selection)
    }

    @MainActor func testSharedVideoFirstLostLocalAnchorAfterSlowAudioUsesOnlyExactRawOrTechnicalFailure() async {
        typealias V=SharedRelayStartupExecution
        typealias Relay=MPVStableVideoRangeRelay
        let held=AsyncGate(),entered=AsyncGate()
        defer{held.open()}
        let local=URL(string:"http://127.0.0.1:9/video")!
        let declared=URL(string:"https://upos-sz-mirrorbd.bilivideo.com/v.m4s?token=exact")!
        let other=URL(string:"https://upos-sz-mirrorbd.bilivideo.com/v.m4s?token=other")!
        let audio=Task.detached{entered.open();await held.wait();return 206}
        await entered.wait()
        let pinned=OSAllocatedUnfairLock<URL?>(initialState:declared)
        let video=Task.detached{V.Result(url:local,scheduledAt:0,workerDoneAt:1)}
        let joined=Task{@MainActor in
            await V.collect(video:video,audio:audio,boundary:.videoAdmissionFirst,stopOwnedVideo:{},onEarlyAudio:{_ in .wait})
        }
        let finished=await PendingTaskDeadline.finishes(joined,within:1_000_000_000)
        XCTAssertTrue(finished)
        if !finished{held.open()}
        if case .video(let result,nil)=await joined.value {
            let route:V.VideoRouteAdmission<Void>=V.resolveVideo(localURL:result.url,pinnedAnchor:pinned.withLock{$0},
                approvedURLs:[declared],evidence:[:],excludedURLs:[],isAutomaticSelection:true,excludeBiliMCDN:true,
                ownerCurrent:true,cleanAlternate:{nil})
            if case .ready(let chosen)=route{XCTAssertEqual(chosen,local)}
            else{XCTFail("initial exact live listener should be admitted")}
        }else{XCTFail("video first")}
        XCTAssertTrue(V.localVideoAnchorStillCurrent(admitted:declared,current:pinned.withLock{$0},sameRelay:true))
        pinned.withLock{$0=nil};held.open();_=await audio.value
        XCTAssertFalse(V.localVideoAnchorStillCurrent(admitted:declared,current:pinned.withLock{$0},sameRelay:true))
        XCTAssertFalse(V.localVideoAnchorStillCurrent(admitted:declared,current:other,sameRelay:true))
        XCTAssertFalse(V.localVideoAnchorStillCurrent(admitted:declared,current:declared,sameRelay:false))
        let fallback:V.VideoRouteAdmission<Void>=V.resolveVideo(localURL:local,pinnedAnchor:nil,
            approvedURLs:[declared],evidence:[:],excludedURLs:[],isAutomaticSelection:true,excludeBiliMCDN:true,
            ownerCurrent:true,cleanAlternate:{nil})
        if case .direct(let chosen)=fallback{XCTAssertEqual(chosen.absoluteString,declared.absoluteString)}
        else{XCTFail("lost local may only recover current exact raw declaration")}
        let failed:V.VideoRouteAdmission<Void>=V.resolveVideo(localURL:local,pinnedAnchor:nil,
            approvedURLs:[declared],evidence:[:],excludedURLs:[declared],isAutomaticSelection:true,excludeBiliMCDN:true,
            ownerCurrent:true,cleanAlternate:{nil})
        if case .terminal(let evidence)=failed{
            XCTAssertEqual(evidence.reason,"localRelayAnchorUnverified")
            XCTAssertFalse(evidence.hasCurrentConfirmedCoverage);XCTAssertTrue(evidence.confirmedFailures.isEmpty)
        }else{XCTFail("blocked raw cannot be replayed or converted to hard CDN failure")}
    }

    func testSharedOrdinaryProbeAdmissionRecheckedAfterNoProducerAtAbsoluteDeadline() async throws {
        let url=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/audio.m4s?deadline=4100000000")!
        let generation=await settledNetworkGeneration(),expiry=Date(timeIntervalSince1970:4100000000)
        let (owner,videoScope)=try audioOpenRangeOwner(generation:generation,expiry:expiry,source:url)
        let auth=MPVVideoOpenRangeHandoff.Authorization(networkGeneration:generation,reusableUntil:expiry,
            isCurrent:{true},isSecurityOwnerCurrent:{true})
        let fixture=VideoHandoffFixture(payload:Data(repeating:65,count:8192))
        let budget=MPVAudioStartupPrecheck.InitialRoundBudget(hasOpenReservation:true,isInitialRound:true,
            allowsAggressiveBudget:false)
        // Ineligible initializer has no actual parked producer. Ordinary
        // admission would be allowed until the same absolute owner deadline.
        let observation=await MPVVideoOpenRangeHandoff.runAudioCandidate(slot:.init(owner:owner,source:url),
            videoScope:videoScope,requiredBytes:1,headers:[:],base:fixture,authorization:auth,deadlineAt:budget.deadlineAt)
        XCTAssertNil(observation)
        XCTAssertTrue(budget.permitsOrdinaryProbe(now:budget.deadline.advanced(by:.milliseconds(-1)),cancelled:false))
        XCTAssertFalse(budget.permitsOrdinaryProbe(now:budget.deadline,cancelled:false))
        XCTAssertFalse(budget.permitsOrdinaryProbe(now:budget.deadline.advanced(by:.milliseconds(-1)),cancelled:true))
        // Exactly the shared guard that is applied before the real ordinary
        // request in both adapters. No raw probe when expiry won the race.
        if budget.permitsOrdinaryProbe(now:budget.deadline,cancelled:false) {
            _=fixture.startParked(request:URLRequest(url:url),maximumBytes:1024)
        }
        XCTAssertTrue(fixture.ranges.isEmpty)
    }

    func testSharedInitialRoundBudgetUsesOneDeadlineAndRetainsConservativeLateProofWindow() {
        let start=ContinuousClock.now
        let mobile=MPVAudioStartupPrecheck.InitialRoundBudget(hasOpenReservation:true,isInitialRound:true,
            allowsAggressiveBudget:false,mediaNow:100,clockNow:start)
        let desktop=MPVAudioStartupPrecheck.InitialRoundBudget(hasOpenReservation:true,isInitialRound:true,
            allowsAggressiveBudget:true,mediaNow:100,clockNow:start)
        XCTAssertEqual(mobile.seconds,0.42,accuracy:0.0001)
        XCTAssertEqual(mobile.deadlineAt,100.42,accuracy:0.0001)
        XCTAssertEqual(mobile.deadline,start.advanced(by:.milliseconds(420)))
        XCTAssertEqual(desktop.seconds,0.25,accuracy:0.0001)
        XCTAssertEqual(desktop.deadlineAt,100.25,accuracy:0.0001)
        XCTAssertEqual(desktop.deadline,start.advanced(by:.milliseconds(250)))
        // Positive control: a verified local initialization at 365 ms may
        // still be consumed on mobile. It cannot fit the existing Mac cap.
        XCTAssertLessThan(start.advanced(by:.milliseconds(365)),mobile.deadline)
        XCTAssertGreaterThan(start.advanced(by:.milliseconds(365)),desktop.deadline)
        for (reservation,initial) in [(false,true),(true,false),(false,false)] {
            let budget=MPVAudioStartupPrecheck.InitialRoundBudget(hasOpenReservation:reservation,isInitialRound:initial,
                allowsAggressiveBudget:true,mediaNow:100,clockNow:start)
            XCTAssertEqual(budget.deadline,mobile.deadline)
            XCTAssertEqual(budget.deadlineAt,mobile.deadlineAt)
        }
    }

    func testSharedInitialRoundExpiredBeforeWorkerStartsNeverLaunchesProbe() async {
        let url=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/audio.m4s?deadline=4100000000")!
        let count=OSAllocatedUnfairLock(initialState:0)
        let budget=MPVAudioStartupPrecheck.InitialRoundBudget(hasOpenReservation:true,isInitialRound:true,
            allowsAggressiveBudget:false,mediaNow:CACurrentMediaTime()-1,clockNow:.now.advanced(by:.seconds(-1)))
        let result=await MPVAudioStartupPrecheck.run(runnableURLs:[url],knownFailedURLs:[],
            initialRoundBudget:budget,probe:{_ in count.withLock{$0+=1};return .playable})
        XCTAssertEqual(count.withLock{$0},0)
        XCTAssertFalse(result.allConfirmedUnavailable)
        XCTAssertEqual(result.fallbackAudio,[url.absoluteString])
        XCTAssertEqual(result.lastFailureReason,"precheckBudgetExpired")
        XCTAssertNil(result.deferredInitialPrimary)
        XCTAssertTrue(result.confirmedFailedURLs.isEmpty)
    }

    func testSharedOpenAudioCandidateExactOwnerParityAndOneProducer() async throws {
        let url=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/audio.m4s?deadline=4100000000")!
        let generation=await settledNetworkGeneration(),expiry=Date(timeIntervalSince1970:4100000000)
        let (desktop,videoScope)=try audioOpenRangeOwner(generation:generation,expiry:expiry,source:url)
        let mobile=MPVAudioRelayBindingExperiment.Owner(attempt:.mobile(7),seekEpoch:desktop.seekEpoch,
            mediaBVID:desktop.mediaBVID,cid:desktop.cid,sourceScope:desktop.sourceScope,
            relayScope:desktop.relayScope,selectedAudio:desktop.selectedAudio,reusableUntil:desktop.reusableUntil)
        let auth=MPVVideoOpenRangeHandoff.Authorization(networkGeneration:generation,reusableUntil:expiry,
            isCurrent:{true},isSecurityOwnerCurrent:{true})
        for owner in [desktop,mobile] {
            let fixture=VideoHandoffFixture(payload:Data(repeating:65,count:8192))
            let slot=MPVVideoOpenRangeHandoff.AudioInitializationSlot(owner:owner,source:url)
            let budget=MPVAudioStartupPrecheck.InitialRoundBudget(hasOpenReservation:true,isInitialRound:true,
                allowsAggressiveBudget:false)
            let outcome=await MPVAudioStartupPrecheck.run(runnableURLs:[url],knownFailedURLs:[],
                initialRoundBudget:budget,firstByteEvidence:.init(),sameTrackBackupURLs:[url],
                preferDeferredPrimaryForOpenAudio:true,probe:{candidate in
                    guard candidate==url,let observation=await MPVVideoOpenRangeHandoff.runAudioCandidate(
                        slot:slot,videoScope:videoScope,requiredBytes:1024,headers:[:],base:fixture,
                        authorization:auth,deadlineAt:budget.deadlineAt) else{return .unconfirmed}
                    return observation.disposition
                })
            defer{outcome.backupProbeLease?.dispose()}
            XCTAssertEqual(outcome.deferredInitialPrimary,url.absoluteString)
            XCTAssertTrue(outcome.audioFiles.isEmpty)
            XCTAssertTrue(outcome.confirmedFailedURLs.isEmpty)
            XCTAssertEqual(fixture.ranges,["bytes=0-"])
            // Same owner receipt, actual one-time offer and winner freeze.
            let proof=try XCTUnwrap(slot.freeze(deferredWinner:outcome.deferredInitialPrimary))
            XCTAssertNil(slot.freeze(deferredWinner:outcome.deferredInitialPrimary))
            let receipt=SharedAudioAttemptReceipt(admitted:[url],confirmed:outcome.confirmedFailedURLs)
            let lease=try XCTUnwrap(proof.take(currentOwner:owner,deferredWinner:url,receipt:receipt))
            XCTAssertNil(proof.take(currentOwner:owner,deferredWinner:url,receipt:receipt))
            let repeated=await MPVVideoOpenRangeHandoff.runAudioCandidate(slot:slot,videoScope:videoScope,
                requiredBytes:1024,headers:[:],base:fixture,authorization:auth,deadlineAt:CACurrentMediaTime()+0.42)
            XCTAssertEqual(repeated?.disposition,.unconfirmed)
            XCTAssertEqual(repeated?.phase,"spentUnconfirmed:duplicateReserve")
            XCTAssertEqual(fixture.ranges,["bytes=0-"])
            lease.cancelUnused()
            XCTAssertEqual(fixture.cancels,1)
        }
    }

    func testSharedOpenAudioCandidateOnlyPermitsOrdinaryWhenUnstartedAndCurrent() async throws {
        let url=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/audio.m4s?deadline=4100000000")!
        let generation=await settledNetworkGeneration(),expiry=Date(timeIntervalSince1970:4100000000)
        let (owner,videoScope)=try audioOpenRangeOwner(generation:generation,expiry:expiry,source:url)
        let auth=MPVVideoOpenRangeHandoff.Authorization(networkGeneration:generation,reusableUntil:expiry,
            isCurrent:{true},isSecurityOwnerCurrent:{true})
        let rejected=VideoHandoffFixture(payload:Data(repeating:65,count:8192),failure:.gzipEncoding)
        let spent=await MPVVideoOpenRangeHandoff.runAudioCandidate(slot:.init(owner:owner,source:url),videoScope:videoScope,
            requiredBytes:1024,headers:[:],base:rejected,authorization:auth,deadlineAt:CACurrentMediaTime()+0.42)
        XCTAssertEqual(spent?.disposition,.unconfirmed)
        XCTAssertEqual(spent?.phase,"spentUnconfirmed:invalidIdentityOrETag")
        XCTAssertNil(spent?.initializerVerifiedMs)
        XCTAssertEqual(rejected.ranges,["bytes=0-"])
        XCTAssertEqual(rejected.cancels,1)
        let negative=VideoHandoffFixture(payload:Data(repeating:65,count:8192),failure:.negativeStatus)
        let denied=await MPVVideoOpenRangeHandoff.runAudioCandidate(slot:.init(owner:owner,source:url),videoScope:videoScope,
            requiredBytes:1024,headers:[:],base:negative,authorization:auth,deadlineAt:CACurrentMediaTime()+0.42)
        XCTAssertEqual(denied?.disposition,.httpFailure(host:url.host!,statusCode:302))
        XCTAssertEqual(denied?.phase,"confirmedHTTP")
        XCTAssertEqual(negative.ranges,["bytes=0-"])
        let noProducer=VideoHandoffFixture(payload:Data(repeating:65,count:8192))
        let ordinary=await MPVVideoOpenRangeHandoff.runAudioCandidate(slot:.init(owner:owner,source:url),videoScope:videoScope,
            requiredBytes:1,headers:[:],base:noProducer,authorization:auth,deadlineAt:CACurrentMediaTime()+0.42)
        XCTAssertNil(ordinary)
        let expired=await MPVVideoOpenRangeHandoff.runAudioCandidate(slot:.init(owner:owner,source:url),videoScope:videoScope,
            requiredBytes:1024,headers:[:],base:noProducer,authorization:auth,deadlineAt:CACurrentMediaTime()-1)
        XCTAssertEqual(expired?.disposition,.unconfirmed)
        XCTAssertEqual(expired?.phase,"notStartedDeadlineExpired")
        let staleAuth=MPVVideoOpenRangeHandoff.Authorization(networkGeneration:generation,reusableUntil:expiry,
            isCurrent:{false},isSecurityOwnerCurrent:{false})
        let stale=await MPVVideoOpenRangeHandoff.runAudioCandidate(slot:.init(owner:owner,source:url),videoScope:videoScope,
            requiredBytes:1024,headers:[:],base:noProducer,authorization:staleAuth,deadlineAt:CACurrentMediaTime()+0.42)
        XCTAssertEqual(stale?.disposition,.unconfirmed)
        XCTAssertEqual(stale?.phase,"notStartedOwnerChanged")
        XCTAssertTrue(noProducer.ranges.isEmpty)
    }

    func testAudioOpenRangeInitializerUsesOneActualProducerAndOneDeferredWinnerClaim() async throws {
        let url=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/audio.m4s?deadline=4100000000")!
        let generation=await settledNetworkGeneration(),expiry=Date(timeIntervalSince1970:4100000000)
        let (owner,videoScope)=try audioOpenRangeOwner(generation:generation,expiry:expiry,source:url)
        let payload=Data((0..<8192).map{UInt8(65+($0%26))})
        let fixture=VideoHandoffFixture(payload:payload)
        let auth=MPVVideoOpenRangeHandoff.Authorization(networkGeneration:generation,reusableUntil:expiry,
            isCurrent:{true},isSecurityOwnerCurrent:{true})
        let slot=MPVVideoOpenRangeHandoff.AudioInitializationSlot(owner:owner,source:url)
        let prepared=await MPVVideoOpenRangeHandoff.prepareAudioInitialization(slot:slot,videoScope:videoScope,
            requiredBytes:1024,headers:[:],base:fixture,authorization:auth,deadlineAt:CACurrentMediaTime()+1,enabled:true)
        guard case .ready(let proof)=prepared else{return XCTFail("strict full initializer required")}
        XCTAssertEqual(proof.requiredInitializationBytes,1024)
        // Fixture initially emits only 64 bytes; must receive full declared init.
        XCTAssertGreaterThanOrEqual(proof.receivedInitializationBytes,1024)
        XCTAssertEqual(fixture.ranges,["bytes=0-"])
        XCTAssertEqual(fixture.parkedLimits,[HLSAudioTailHandoffExperiment.maximumParkedBytes])
        let repeated=await MPVVideoOpenRangeHandoff.prepareAudioInitialization(slot:slot,videoScope:videoScope,
            requiredBytes:1024,headers:[:],base:fixture,authorization:auth,deadlineAt:CACurrentMediaTime()+1,enabled:true)
        guard case .spentUnconfirmed=repeated else{return XCTFail("cannot repeat spent primary")}
        XCTAssertEqual(fixture.ranges,["bytes=0-"])
        let receipt=SharedAudioAttemptReceipt(admitted:[url])
        let lease=try XCTUnwrap(proof.take(currentOwner:owner,deferredWinner:url,receipt:receipt))
        XCTAssertNil(proof.take(currentOwner:owner,deferredWinner:url,receipt:receipt))
        let header=Data("fixture-header\r\n".utf8),sink=RecordingRangeSink()
        let result=try await HLSRemoteRangeStreamer.streamResilient(range:.init(start:0,endInclusive:8191),
            from:url,headers:[:],responseHeader:header,sink:sink,cacheLimit:0,transport:lease,
            identityPolicy:.init(expectedTotalLength:8192,expectedStrongETag:"\"video-proof\"",
                maxResumes:0,requestTimeoutSeconds:MPVStableVideoRangeRelayPolicy.transportSafetyTimeoutSeconds))
        XCTAssertEqual(result.bytesReceived,8192);XCTAssertTrue(lease.didClaim)
        XCTAssertEqual(fixture.ranges,["bytes=0-"])
        XCTAssertEqual(sink.collectedData(),header+payload)
        let second=HLSRemoteRangeStreamer.makeRangeRequest(url:url,range:.init(start:0,endInclusive:8191),
            headers:[:],ifRangeStrongETag:"\"video-proof\"",forceIdentityEncoding:true,
            requestTimeoutInterval:MPVStableVideoRangeRelayPolicy.transportSafetyTimeoutSeconds)
        do{_=try await lease.start(request:second).response();XCTFail("no second open")}
        catch{XCTAssertTrue(error is CancellationError)}
        XCTAssertEqual(fixture.ranges,["bytes=0-"])
    }

    func testAudioOpenRangeRejectsHeaderInsufficientBodyAndUsesNoSecondProbe() async throws {
        let url=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/audio.m4s?deadline=4100000000")!
        let generation=await settledNetworkGeneration(),expiry=Date(timeIntervalSince1970:4100000000)
        let (owner,videoScope)=try audioOpenRangeOwner(generation:generation,expiry:expiry,source:url)
        let auth=MPVVideoOpenRangeHandoff.Authorization(networkGeneration:generation,reusableUntil:expiry,
            isCurrent:{true},isSecurityOwnerCurrent:{true})
        for failure in [VideoHandoffFixture.Failure.foreignURL,.gzipEncoding,.partialRange,.empty,.oversized,.audioCapExceeded,.shortEOF,.negativeStatus] {
            let fixture=VideoHandoffFixture(payload:Data(repeating:65,count:8192),failure:failure)
            let slot=MPVVideoOpenRangeHandoff.AudioInitializationSlot(owner:owner,source:url)
            let result=await MPVVideoOpenRangeHandoff.prepareAudioInitialization(slot:slot,videoScope:videoScope,
                requiredBytes:1024,headers:[:],base:fixture,authorization:auth,deadlineAt:CACurrentMediaTime()+1,enabled:true)
            if failure == .negativeStatus{
                guard case .confirmedHTTP(302)=result else{return XCTFail("actual redirect refusal")}
            }else{
                guard case .spentUnconfirmed=result else{return XCTFail("never mint proof from incomplete/foreign body")}
            }
            XCTAssertEqual(fixture.ranges,["bytes=0-"]);XCTAssertEqual(fixture.cancels,1)
            let repeated=await MPVVideoOpenRangeHandoff.prepareAudioInitialization(slot:slot,videoScope:videoScope,
                requiredBytes:1024,headers:[:],base:fixture,authorization:auth,deadlineAt:CACurrentMediaTime()+1,enabled:true)
            guard case .spentUnconfirmed=repeated else{return XCTFail("spent candidate cannot be probed again")}
            XCTAssertEqual(fixture.ranges,["bytes=0-"])
        }
        for (receipt,customURL) in [(Optional<Bool>.none,Optional<URL>.none),(Optional(false),URL(string:"https://unapproved.invalid/audio.m4s"))] {
            let fixture=VideoHandoffFixture(payload:Data(repeating:65,count:8192),observedNoRedirects:receipt,customResponderURL:customURL)
            let slot=MPVVideoOpenRangeHandoff.AudioInitializationSlot(owner:owner,source:url)
            let result=await MPVVideoOpenRangeHandoff.prepareAudioInitialization(slot:slot,videoScope:videoScope,
                requiredBytes:1024,headers:[:],base:fixture,authorization:auth,deadlineAt:CACurrentMediaTime()+1,enabled:true)
            guard case .spentUnconfirmed=result else{return XCTFail("unknown or unapproved redirect proof must not be admitted")}
            XCTAssertEqual(fixture.ranges,["bytes=0-"]);XCTAssertEqual(fixture.cancels,1)
        }
    }

    func testAudioOpenRangePrecheckDeadlineAndPostInitTruncatedEOFRemainSeparate() async throws {
        let url=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/audio.m4s?deadline=4100000000")!
        let generation=await settledNetworkGeneration(),expiry=Date(timeIntervalSince1970:4100000000)
        let (owner,videoScope)=try audioOpenRangeOwner(generation:generation,expiry:expiry,source:url)
        let auth=MPVVideoOpenRangeHandoff.Authorization(networkGeneration:generation,reusableUntil:expiry,
            isCurrent:{true},isSecurityOwnerCurrent:{true})
        let fixture=VideoHandoffFixture(payload:Data(repeating:65,count:8192),failure:.stallHeader)
        let slot=MPVVideoOpenRangeHandoff.AudioInitializationSlot(owner:owner,source:url)
        let started=CACurrentMediaTime()
        let expired=await MPVVideoOpenRangeHandoff.prepareAudioInitialization(slot:slot,videoScope:videoScope,
            requiredBytes:1024,headers:[:],base:fixture,authorization:auth,deadlineAt:started+0.08,enabled:true)
        guard case .spentUnconfirmed=expired else{return XCTFail("bounded actual parked task should cancel")}
        XCTAssertLessThan(CACurrentMediaTime()-started,1.0)
        XCTAssertEqual(fixture.ranges,["bytes=0-"]);XCTAssertEqual(fixture.cancels,1)

        let truncated=VideoHandoffFixture(payload:Data(repeating:65,count:8192),failure:.partialBodyAfterInitializer)
        let next=MPVVideoOpenRangeHandoff.AudioInitializationSlot(owner:owner,source:url)
        let result=await MPVVideoOpenRangeHandoff.prepareAudioInitialization(slot:next,videoScope:videoScope,
            requiredBytes:1024,headers:[:],base:truncated,authorization:auth,deadlineAt:CACurrentMediaTime()+1,enabled:true)
        guard case .ready(let proof)=result else{return XCTFail("complete init is not whole object EOF")}
        let lease=try XCTUnwrap(proof.take(currentOwner:owner,deferredWinner:url,receipt:.init(admitted:[url])))
        let sink=RecordingRangeSink()
        do{
            _=try await HLSRemoteRangeStreamer.streamResilient(range:.init(start:0,endInclusive:8191),
                from:url,headers:[:],responseHeader:Data("fixture".utf8),sink:sink,cacheLimit:0,transport:lease,
                identityPolicy:.init(expectedTotalLength:8192,expectedStrongETag:"\"video-proof\"",
                    maxResumes:0,requestTimeoutSeconds:MPVStableVideoRangeRelayPolicy.transportSafetyTimeoutSeconds))
            XCTFail("initializer does not grant final EOF or a cold retry")
        }catch{}
        XCTAssertEqual(truncated.ranges,["bytes=0-"])
    }

    func testAudioOpenRangeHonorsOverlapBudgetPast420msWhileOrdinaryCallerStopsAt420ms() async throws {
        let url=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/audio.m4s?deadline=4100000000")!
        let generation=await settledNetworkGeneration(),expiry=Date(timeIntervalSince1970:4100000000)
        let (owner,videoScope)=try audioOpenRangeOwner(generation:generation,expiry:expiry,source:url)
        let auth=MPVVideoOpenRangeHandoff.Authorization(networkGeneration:generation,reusableUntil:expiry,
            isCurrent:{true},isSecurityOwnerCurrent:{true})
        let payload=Data((0..<8192).map{UInt8(65+($0%26))})

        // 1) Overlap 0.65 s budget must NOT be truncated at 0.42 s: a 480 ms response succeeds.
        let overlapFixture=VideoHandoffFixture(payload:payload,responseDelayNanoseconds:480_000_000)
        let overlapSlot=MPVVideoOpenRangeHandoff.AudioInitializationSlot(owner:owner,source:url)
        let overlapStart=CACurrentMediaTime()
        let overlapBudget=MPVAudioStartupPrecheck.InitialRoundBudget(
            hasOpenReservation:true,isInitialRound:true,allowsAggressiveBudget:true,
            overlapsVideoLoad:true,mediaNow:overlapStart)
        XCTAssertEqual(overlapBudget.seconds,MPVAudioStartupPrecheck.overlapSingleOpenRound1BudgetSeconds,accuracy:0.001)
        let overlapResult=await MPVVideoOpenRangeHandoff.prepareAudioInitialization(
            slot:overlapSlot,videoScope:videoScope,requiredBytes:1024,headers:[:],base:overlapFixture,
            authorization:auth,deadlineAt:overlapBudget.deadlineAt,enabled:true)
        let overlapElapsed=CACurrentMediaTime()-overlapStart
        guard case .ready(let proof)=overlapResult else{
            return XCTFail("Expected overlap 0.65s caller to succeed past 0.42s, got \(overlapResult)")
        }
        XCTAssertGreaterThanOrEqual(overlapElapsed,0.44,"Fixture response was delayed past 420ms")
        XCTAssertGreaterThanOrEqual(proof.receivedInitializationBytes,1024)
        proof.discard()

        // 2) Ordinary 0.42 s caller must still stop at 0.42 s with deadlineExceeded.
        let ordinaryFixture=VideoHandoffFixture(payload:payload,responseDelayNanoseconds:560_000_000)
        let ordinarySlot=MPVVideoOpenRangeHandoff.AudioInitializationSlot(owner:owner,source:url)
        let ordinaryStart=CACurrentMediaTime()
        let ordinaryBudget=MPVAudioStartupPrecheck.InitialRoundBudget(
            hasOpenReservation:true,isInitialRound:true,allowsAggressiveBudget:false,
            overlapsVideoLoad:false,mediaNow:ordinaryStart)
        XCTAssertEqual(ordinaryBudget.seconds,MPVAudioStartupPrecheck.budgetSeconds,accuracy:0.001)
        let ordinaryResult=await MPVVideoOpenRangeHandoff.prepareAudioInitialization(
            slot:ordinarySlot,videoScope:videoScope,requiredBytes:1024,headers:[:],base:ordinaryFixture,
            authorization:auth,deadlineAt:ordinaryBudget.deadlineAt,enabled:true)
        let ordinaryElapsed=CACurrentMediaTime()-ordinaryStart
        guard case .spentUnconfirmed(let ordinaryReason)=ordinaryResult else{
            return XCTFail("Expected ordinary 0.42s caller to expire before 560ms response, got \(ordinaryResult)")
        }
        XCTAssertEqual(ordinaryReason,"deadlineExceeded")
        XCTAssertLessThan(ordinaryElapsed,0.53,"Ordinary caller must stop near 0.42s, not wait for 560ms response")
        XCTAssertEqual(ordinaryFixture.cancels,1)

        // 3) Delayed secondary hedge receives only remaining round-1 absolute deadlineAt.
        let hedgeFixture=VideoHandoffFixture(payload:payload,responseDelayNanoseconds:500_000_000)
        let hedgeSlot=MPVVideoOpenRangeHandoff.AudioInitializationSlot(owner:owner,source:url)
        let roundStart=CACurrentMediaTime()
        let sharedRoundBudget=MPVAudioStartupPrecheck.InitialRoundBudget(
            hasOpenReservation:true,isInitialRound:true,allowsAggressiveBudget:true,
            overlapsVideoLoad:true,mediaNow:roundStart)
        try await Task.sleep(nanoseconds:300_000_000)
        let hedgeStart=CACurrentMediaTime()
        let hedgeResult=await MPVVideoOpenRangeHandoff.prepareAudioInitialization(
            slot:hedgeSlot,videoScope:videoScope,requiredBytes:1024,headers:[:],base:hedgeFixture,
            authorization:auth,deadlineAt:sharedRoundBudget.deadlineAt,enabled:true)
        let hedgeElapsed=CACurrentMediaTime()-hedgeStart
        guard case .spentUnconfirmed(let hedgeReason)=hedgeResult else{
            return XCTFail("Expected delayed hedge to inherit remaining round-1 budget, got \(hedgeResult)")
        }
        XCTAssertEqual(hedgeReason,"deadlineExceeded")
        XCTAssertLessThan(hedgeElapsed,0.46,"Delayed hedge must not get a fresh 0.65s window")
        XCTAssertEqual(hedgeFixture.cancels,1)
    }

    func testAudioOpenRangeLostWinnerOrStaleOwnerRetiresAndRangeMismatchDoesNotOpenAnotherLeg() async throws {
        let url=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/audio.m4s?deadline=4100000000")!
        let other=URL(string:"https://upos-sz-mirrorhw.bilivideo.com/audio.m4s?deadline=4100000000")!
        let generation=await settledNetworkGeneration(),expiry=Date(timeIntervalSince1970:4100000000)
        let (owner,videoScope)=try audioOpenRangeOwner(generation:generation,expiry:expiry,source:url)
        for mode in 0..<4{
            let live=OSAllocatedUnfairLock(initialState:true)
            let auth=MPVVideoOpenRangeHandoff.Authorization(networkGeneration:generation,reusableUntil:expiry,
                isCurrent:{live.withLock{$0}},isSecurityOwnerCurrent:{live.withLock{$0}})
            let fixture=VideoHandoffFixture(payload:Data(repeating:65,count:8192))
            let slot=MPVVideoOpenRangeHandoff.AudioInitializationSlot(owner:owner,source:url)
            let result=await MPVVideoOpenRangeHandoff.prepareAudioInitialization(slot:slot,videoScope:videoScope,
                requiredBytes:1024,headers:[:],base:fixture,authorization:auth,deadlineAt:CACurrentMediaTime()+1,enabled:true)
            guard case .ready(let proof)=result else{return XCTFail("valid fixture")}
            if mode==1{live.withLock{$0=false}}
            let receipt=SharedAudioAttemptReceipt(admitted:[url])
            let admitted=proof.take(currentOwner:owner,deferredWinner:mode==0 ? other:url,receipt:receipt)
            if mode<2 {
                XCTAssertNil(admitted);XCTAssertEqual(fixture.cancels,1)
            }else{
                let lease=try XCTUnwrap(admitted)
                if mode==3{live.withLock{$0=false}}
                let req=HLSRemoteRangeStreamer.makeRangeRequest(url:url,range:.init(start:mode==2 ? 1:0,endInclusive:8191),
                    headers:[:],ifRangeStrongETag:"\"video-proof\"",forceIdentityEncoding:true,
                    requestTimeoutInterval:MPVStableVideoRangeRelayPolicy.transportSafetyTimeoutSeconds)
                do{_=try await lease.start(request:req).response();XCTFail("stale/mismatched cannot expose parked media")}
                catch{XCTAssertTrue(error is CancellationError)}
                XCTAssertFalse(lease.didClaim);XCTAssertEqual(fixture.cancels,1)
            }
            XCTAssertEqual(fixture.ranges,["bytes=0-"])
        }
    }
    func testAudioOpenRangeClaimRevocationCannotExposeBufferedHeaderOrBody() async throws {
        let url=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/audio.m4s?deadline=4100000000")!
        let generation=await settledNetworkGeneration(),expiry=Date(timeIntervalSince1970:4100000000)
        let (owner,videoScope)=try audioOpenRangeOwner(generation:generation,expiry:expiry,source:url)
        for mode in 0..<4{
            let security=OSAllocatedUnfairLock(initialState:true)
            let claim=OSAllocatedUnfairLock(initialState:true)
            let relay=OSAllocatedUnfairLock(initialState:true)
            let path=OSAllocatedUnfairLock(initialState:true)
            let auth=MPVVideoOpenRangeHandoff.Authorization(networkGeneration:generation,reusableUntil:expiry,
                isCurrent:{path.withLock{$0}},isSecurityOwnerCurrent:{security.withLock{$0}},
                claimIsCurrent:{claim.withLock{$0}},relayAlive:{relay.withLock{$0}})
            let fixture=VideoHandoffFixture(payload:Data(repeating:65,count:8192))
            let slot=MPVVideoOpenRangeHandoff.AudioInitializationSlot(owner:owner,source:url)
            let result=await MPVVideoOpenRangeHandoff.prepareAudioInitialization(slot:slot,videoScope:videoScope,
                requiredBytes:1024,headers:[:],base:fixture,authorization:auth,deadlineAt:CACurrentMediaTime()+1,enabled:true)
            guard case .ready(let proof)=result else{return XCTFail("valid actual initialization")}
            let lease=try XCTUnwrap(proof.take(currentOwner:owner,deferredWinner:url,receipt:.init(admitted:[url])))
            let req=HLSRemoteRangeStreamer.makeRangeRequest(url:url,range:.init(start:0,endInclusive:8191),
                headers:[:],ifRangeStrongETag:"\"video-proof\"",forceIdentityEncoding:true,
                requestTimeoutInterval:MPVStableVideoRangeRelayPolicy.transportSafetyTimeoutSeconds)
            let stream=lease.start(request:req)
            XCTAssertTrue(lease.didClaim)
            if mode==0{security.withLock{$0=false}}
            if mode==1{claim.withLock{$0=false}}
            if mode==2{relay.withLock{$0=false}}
            if mode<3{
                do{_=try await stream.response();XCTFail("revoked claim must not expose buffered header")}
                catch{XCTAssertTrue(error is CancellationError)}
                // Retirement is absorbing even if a faulty transient snapshot
                // later looks current. The exact claimed leg is not reusable.
                security.withLock{$0=true};claim.withLock{$0=true};relay.withLock{$0=true}
            }else{
                path.withLock{$0=false}
                // A completed claim survives loss of an optional optimization.
                _=try await stream.response()
                security.withLock{$0=false}
            }
            var iterator=stream.chunks.makeAsyncIterator()
            do{_=try await iterator.next();XCTFail("revoked claim must not expose buffered body")}
            catch{XCTAssertTrue(error is CancellationError)}
            XCTAssertEqual(fixture.ranges,["bytes=0-"])
            XCTAssertEqual(fixture.cancels,1)
        }
    }

    func testAudioOpenRangeChecksClaimAgainAfterAwaitingTailChunk() async throws {
        let url=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/audio.m4s?deadline=4100000000")!
        let generation=await settledNetworkGeneration(),expiry=Date(timeIntervalSince1970:4100000000)
        let (owner,videoScope)=try audioOpenRangeOwner(generation:generation,expiry:expiry,source:url)
        let live=OSAllocatedUnfairLock(initialState:true)
        let auth=MPVVideoOpenRangeHandoff.Authorization(networkGeneration:generation,reusableUntil:expiry,
            isCurrent:{true},isSecurityOwnerCurrent:{live.withLock{$0}})
        let fixture=VideoHandoffFixture(payload:Data(repeating:65,count:8192),
            beforeTailRead:{live.withLock{$0=false}})
        let slot=MPVVideoOpenRangeHandoff.AudioInitializationSlot(owner:owner,source:url)
        let result=await MPVVideoOpenRangeHandoff.prepareAudioInitialization(slot:slot,videoScope:videoScope,
            requiredBytes:1024,headers:[:],base:fixture,authorization:auth,deadlineAt:CACurrentMediaTime()+1,enabled:true)
        guard case .ready(let proof)=result else{return XCTFail("valid initial bytes")}
        let lease=try XCTUnwrap(proof.take(currentOwner:owner,deferredWinner:url,receipt:.init(admitted:[url])))
        let req=HLSRemoteRangeStreamer.makeRangeRequest(url:url,range:.init(start:0,endInclusive:8191),
            headers:[:],ifRangeStrongETag:"\"video-proof\"",forceIdentityEncoding:true,
            requestTimeoutInterval:MPVStableVideoRangeRelayPolicy.transportSafetyTimeoutSeconds)
        let stream=lease.start(request:req)
        _=try await stream.response()
        var iterator=stream.chunks.makeAsyncIterator()
        let initial=try await iterator.next()
        XCTAssertEqual(initial?.count,1024)
        do{_=try await iterator.next();XCTFail("tail which arrived after owner change must not escape")}
        catch{XCTAssertTrue(error is CancellationError)}
        XCTAssertEqual(fixture.ranges,["bytes=0-"]);XCTAssertEqual(fixture.cancels,1)
    }
    func testSingleOpenAudioSchedulerFreezesProofBeforeNativeConsumerWithoutObserver() async throws {
        let primary=URL(string:"https://fixture.bilivideo.com/audio.m4s?deadline=4100000000")!
        let backup=URL(string:"https://backup-fixture.bilivideo.com/audio.m4s?deadline=4100000000")!
        let generation=await settledNetworkGeneration(),expiry=Date(timeIntervalSince1970:4100000000)
        let (owner,videoScope)=try audioOpenRangeOwner(generation:generation,expiry:expiry,source:primary,backups:[backup])
        let fixture=VideoHandoffFixture(payload:Data(repeating:65,count:8192))
        let slot=MPVVideoOpenRangeHandoff.AudioInitializationSlot(owner:owner,source:primary)
        let auth=MPVVideoOpenRangeHandoff.Authorization(networkGeneration:generation,reusableUntil:expiry,
            isCurrent:{true},isSecurityOwnerCurrent:{true})
        let backupGate=AsyncStream<Void>.makeStream()
        let deadline=CACurrentMediaTime()+MPVAudioStartupPrecheck.budgetSeconds
        let result=await MPVAudioStartupPrecheck.run(runnableURLs:[primary,backup],knownFailedURLs:[],
            firstByteEvidence:.init(),sameTrackBackupURLs:[primary,backup],probe:{url in
                if url==backup{
                    var wait=backupGate.stream.makeAsyncIterator();_=await wait.next()
                    return .unconfirmed
                }
                let prepared=await MPVVideoOpenRangeHandoff.prepareAudioInitialization(slot:slot,videoScope:videoScope,
                    requiredBytes:1024,headers:[:],base:fixture,authorization:auth,deadlineAt:deadline,enabled:true)
                guard case .ready(let proof)=prepared,slot.offer(proof) else{return .unconfirmed}
                return .playable
            })
        defer{backupGate.continuation.finish();result.backupProbeLease?.dispose()}
        XCTAssertEqual(result.deferredInitialPrimary,primary.absoluteString)
        XCTAssertNotNil(result.backupProbeLease)
        let proof=try XCTUnwrap(slot.freeze(deferredWinner:result.deferredInitialPrimary))
        XCTAssertNil(slot.freeze(deferredWinner:result.deferredInitialPrimary))
        let receipt=SharedAudioAttemptReceipt(admitted:[primary,backup],confirmed:result.confirmedFailedURLs,
            redirects:result.confirmedRedirectFailures,unconfirmed:result.unconfirmedProbeURLs)
        let lease=try XCTUnwrap(proof.take(currentOwner:owner,deferredWinner:primary,receipt:receipt))
        XCTAssertEqual(fixture.ranges,["bytes=0-"])
        XCTAssertEqual(fixture.parkedLimits,[HLSAudioTailHandoffExperiment.maximumParkedBytes])
        XCTAssertTrue(result.confirmedFailedURLs.isEmpty)
        lease.cancelUnused()
        XCTAssertEqual(fixture.cancels,1)
    }

    func testSingleOpenAudioLateOfferAfterAnotherSchedulerWinnerCancelsWithoutClaim() async throws {
        let primary=URL(string:"https://fixture.bilivideo.com/audio.m4s?deadline=4100000000")!
        let backup=URL(string:"https://backup-fixture.bilivideo.com/audio.m4s?deadline=4100000000")!
        let generation=await settledNetworkGeneration(),expiry=Date(timeIntervalSince1970:4100000000)
        let (owner,videoScope)=try audioOpenRangeOwner(generation:generation,expiry:expiry,source:primary,backups:[backup])
        let fixture=VideoHandoffFixture(payload:Data(repeating:65,count:8192))
        let slot=MPVVideoOpenRangeHandoff.AudioInitializationSlot(owner:owner,source:primary)
        let auth=MPVVideoOpenRangeHandoff.Authorization(networkGeneration:generation,reusableUntil:expiry,
            isCurrent:{true},isSecurityOwnerCurrent:{true})
        let prepared=AsyncStream<Void>.makeStream(),release=AsyncStream<Void>.makeStream(),finished=AsyncStream<Bool>.makeStream()
        let deadline=CACurrentMediaTime()+MPVAudioStartupPrecheck.budgetSeconds
        let result=await MPVAudioStartupPrecheck.run(runnableURLs:[primary,backup],knownFailedURLs:[],
            firstByteEvidence:.init(),sameTrackBackupURLs:[primary,backup],probe:{url in
                if url==backup {
                    var wait=prepared.stream.makeAsyncIterator();_=await wait.next();return .playable
                }
                let result=await MPVVideoOpenRangeHandoff.prepareAudioInitialization(slot:slot,videoScope:videoScope,
                    requiredBytes:1024,headers:[:],base:fixture,authorization:auth,deadlineAt:deadline,enabled:true)
                prepared.continuation.finish()
                guard case .ready(let proof)=result else{finished.continuation.yield(false);finished.continuation.finish();return .unconfirmed}
                var wait=release.stream.makeAsyncIterator();_=await wait.next()
                let accepted=slot.offer(proof)
                finished.continuation.yield(accepted);finished.continuation.finish()
                return .playable // actual strict backup evidence, local leg retired
            })
        defer{prepared.continuation.finish();release.continuation.finish();finished.continuation.finish();result.backupProbeLease?.dispose()}
        XCTAssertEqual(result.deferredInitialPrimary,backup.absoluteString)
        XCTAssertNil(slot.freeze(deferredWinner:result.deferredInitialPrimary))
        release.continuation.finish()
        var done=finished.stream.makeAsyncIterator()
        let accepted=await done.next()
        XCTAssertEqual(accepted,false)
        XCTAssertEqual(fixture.ranges,["bytes=0-"]);XCTAssertEqual(fixture.cancels,1)
    }

    func testSingleOpenAudioTransportInitialAndAcceptedColdReadUseDifferentExactLegs() async throws {
        let url=URL(string:"https://fixture.bilivideo.com/audio.m4s?deadline=4100000000")!
        let generation=await settledNetworkGeneration(),expiry=Date(timeIntervalSince1970:4100000000)
        let (owner,videoScope)=try audioOpenRangeOwner(generation:generation,expiry:expiry,source:url)
        let payload=Data(repeating:65,count:8192),fixture=VideoHandoffFixture(payload:payload)
        let scope=OSAllocatedUnfairLock(initialState:true)
        let auth=MPVVideoOpenRangeHandoff.Authorization(networkGeneration:generation,reusableUntil:expiry,
            isCurrent:{scope.withLock{$0}},isSecurityOwnerCurrent:{scope.withLock{$0}})
        let slot=MPVVideoOpenRangeHandoff.AudioInitializationSlot(owner:owner,source:url)
        let prepared=await MPVVideoOpenRangeHandoff.prepareAudioInitialization(slot:slot,videoScope:videoScope,
            requiredBytes:1024,headers:[:],base:fixture,authorization:auth,deadlineAt:CACurrentMediaTime()+1,enabled:true)
        guard case .ready(let proof)=prepared else{return XCTFail("verified initialization")}
        let lease=try XCTUnwrap(proof.take(currentOwner:owner,deferredWinner:url,receipt:.init(admitted:[url])))
        let initialTransport=MPVOpenAudioRequestTransport(lease:lease,base:fixture,initial:true,
            ownsRequest:{scope.withLock{$0}},permitsNewRequest:{scope.withLock{$0}})
        let request=HLSRemoteRangeStreamer.makeRangeRequest(url:url,range:.init(start:0,endInclusive:8191),
            headers:[:],ifRangeStrongETag:"\"video-proof\"",forceIdentityEncoding:true,
            requestTimeoutInterval:MPVStableVideoRangeRelayPolicy.transportSafetyTimeoutSeconds)
        let header=Data("fixture-header".utf8),sink=RecordingRangeSink()
        let policy=HLSRemoteIdentityPolicy(expectedTotalLength:8192,expectedStrongETag:"\"video-proof\"",
            maxResumes:0,requestTimeoutSeconds:MPVStableVideoRangeRelayPolicy.transportSafetyTimeoutSeconds)
        let delivered=try await HLSRemoteRangeStreamer.streamResilient(range:.init(start:0,endInclusive:8191),
            from:url,headers:[:],responseHeader:header,sink:sink,cacheLimit:0,transport:initialTransport,identityPolicy:policy)
        XCTAssertEqual(delivered.bytesReceived,8192);XCTAssertEqual(sink.collectedData(),header+payload)
        XCTAssertEqual(fixture.ranges,["bytes=0-"])
        do{_=try await initialTransport.start(request:request).response();XCTFail("no initial cold retry")}
        catch{XCTAssertTrue(error is CancellationError)}
        XCTAssertEqual(fixture.ranges,["bytes=0-"])
        // The caller switches this arm only after the real native selected/decoded
        // gate; new accepted demand is cold exact, not replayed startup bytes.
        let cold=MPVOpenAudioRequestTransport(lease:lease,base:fixture,initial:false,
            ownsRequest:{scope.withLock{$0}},permitsNewRequest:{scope.withLock{$0}})
        _=try await cold.start(request:request).response()
        XCTAssertEqual(fixture.ranges,["bytes=0-","bytes=0-8191"])
        let foreign=VideoHandoffFixture(payload:payload,failure:.foreignURL)
        let foreignCold=MPVOpenAudioRequestTransport(lease:lease,base:foreign,initial:false,
            ownsRequest:{scope.withLock{$0}},permitsNewRequest:{scope.withLock{$0}})
        do{_=try await foreignCold.start(request:request).response();XCTFail("different responder")}
        catch{}
        XCTAssertEqual(foreign.cancels,1)
        scope.withLock{$0=false}
        do{_=try await cold.start(request:request).response();XCTFail("stale owner")}
        catch{XCTAssertTrue(error is CancellationError)}
        XCTAssertEqual(fixture.ranges,["bytes=0-","bytes=0-8191"])
    }

    func testSingleOpenAudioMultiCandidateWinnerPublishesWinningMirrorAndDiscardsLosingSlots() async throws {
        let primary=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/audio.m4s?deadline=4100000000")!
        let mirror1=URL(string:"https://upos-sz-mirrorbd.bilivideo.com/audio.m4s?deadline=4100000000")!
        let mirror2=URL(string:"https://upos-sz-mirrorhwb.bilivideo.com/audio.m4s?deadline=4100000000")!
        let generation=await settledNetworkGeneration(),expiry=Date(timeIntervalSince1970:4100000000)
        let (owner0,videoScope)=try audioOpenRangeOwner(generation:generation,expiry:expiry,source:primary,backups:[mirror1,mirror2])
        let owner1=MPVAudioRelayBindingExperiment.Owner(attempt:owner0.attempt,seekEpoch:0,mediaBVID:owner0.mediaBVID,cid:owner0.cid,
            sourceScope:owner0.sourceScope,relayScope:.init(sessionID:owner0.relayScope.sessionID,accountScope:owner0.relayScope.accountScope,
                representationID:owner0.relayScope.representationID,approvedURLs:[mirror1],isAutomaticSelection:true),
            selectedAudio:owner0.selectedAudio,reusableUntil:expiry)
        let owner2=MPVAudioRelayBindingExperiment.Owner(attempt:owner0.attempt,seekEpoch:0,mediaBVID:owner0.mediaBVID,cid:owner0.cid,
            sourceScope:owner0.sourceScope,relayScope:.init(sessionID:owner0.relayScope.sessionID,accountScope:owner0.relayScope.accountScope,
                representationID:owner0.relayScope.representationID,approvedURLs:[mirror2],isAutomaticSelection:true),
            selectedAudio:owner0.selectedAudio,reusableUntil:expiry)
        let auth=MPVVideoOpenRangeHandoff.Authorization(networkGeneration:generation,reusableUntil:expiry,
            isCurrent:{true},isSecurityOwnerCurrent:{true})
        let slot0=MPVVideoOpenRangeHandoff.AudioInitializationSlot(owner:owner0,source:primary)
        let slot1=MPVVideoOpenRangeHandoff.AudioInitializationSlot(owner:owner1,source:mirror1)
        let slot2=MPVVideoOpenRangeHandoff.AudioInitializationSlot(owner:owner2,source:mirror2)
        let f0=VideoHandoffFixture(payload:Data(repeating:65,count:8192))
        let f1=VideoHandoffFixture(payload:Data(repeating:66,count:8192),failure:.negativeStatus)
        let f2=VideoHandoffFixture(payload:Data(repeating:67,count:8192))
        let releasePrimary=AsyncStream<Void>.makeStream()
        let mirror1Done=AsyncStream<Void>.makeStream()
        let deadline=CACurrentMediaTime()+MPVAudioStartupPrecheck.budgetSeconds
        let result=await MPVAudioStartupPrecheck.run(runnableURLs:[primary,mirror1,mirror2],knownFailedURLs:[],
            firstByteEvidence:.init(),sameTrackBackupURLs:[primary,mirror1,mirror2],probe:{url in
                if url==primary {
                    var wait=releasePrimary.stream.makeAsyncIterator();_=await wait.next()
                    let r=await MPVVideoOpenRangeHandoff.prepareAudioInitialization(slot:slot0,videoScope:videoScope,
                        requiredBytes:1024,headers:[:],base:f0,authorization:auth,deadlineAt:deadline,enabled:true)
                    guard case .ready(let p)=r,slot0.offer(p) else{return .unconfirmed}
                    return .playable
                }
                if url==mirror1 {
                    defer { mirror1Done.continuation.finish() }
                    let r=await MPVVideoOpenRangeHandoff.prepareAudioInitialization(slot:slot1,videoScope:videoScope,
                        requiredBytes:1024,headers:[:],base:f1,authorization:auth,deadlineAt:deadline,enabled:true)
                    if case .confirmedHTTP(let code)=r{return .httpFailure(host:url.host ?? "unknown",statusCode:code)}
                    return .unconfirmed
                }
                var waitMirror1=mirror1Done.stream.makeAsyncIterator();_=await waitMirror1.next()
                let r=await MPVVideoOpenRangeHandoff.prepareAudioInitialization(slot:slot2,videoScope:videoScope,
                    requiredBytes:1024,headers:[:],base:f2,authorization:auth,deadlineAt:deadline,enabled:true)
                guard case .ready(let p)=r,slot2.offer(p) else{return .unconfirmed}
                return .playable
            })
        defer{mirror1Done.continuation.finish();releasePrimary.continuation.finish();result.backupProbeLease?.dispose()}
        XCTAssertEqual(result.deferredInitialPrimary,mirror2.absoluteString)
        let winningProof=[slot0,slot1,slot2].compactMap{$0.freeze(deferredWinner:result.deferredInitialPrimary)}
        XCTAssertEqual(winningProof.count,1)
        let proof=try XCTUnwrap(winningProof.first)
        XCTAssertEqual(proof.source.absoluteString,mirror2.absoluteString)
        XCTAssertEqual(proof.owner,owner2)
        // A sibling mirror's confirmed HTTP 302 must not block publishing the healthy winner.
        let receipt=SharedAudioAttemptReceipt(admitted:[primary,mirror1,mirror2],confirmed:[mirror1],
            redirects:[mirror1],unconfirmed:result.unconfirmedProbeURLs)
        let lease=try XCTUnwrap(proof.take(currentOwner:owner2,deferredWinner:mirror2,receipt:receipt))
        XCTAssertEqual(f2.ranges,["bytes=0-"])
        lease.cancelUnused()
        XCTAssertEqual(f2.cancels,1)
        XCTAssertEqual(f1.cancels,1)
    }

    func testAudioOpenRangeSpentUnconfirmedReportsTypedSafeRejectionReasons() async throws {
        let url=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/audio.m4s?deadline=4100000000")!
        let generation=await settledNetworkGeneration(),expiry=Date(timeIntervalSince1970:4100000000)
        let (owner,videoScope)=try audioOpenRangeOwner(generation:generation,expiry:expiry,source:url)
        let auth=MPVVideoOpenRangeHandoff.Authorization(networkGeneration:generation,reusableUntil:expiry,
            isCurrent:{true},isSecurityOwnerCurrent:{true})
        let expectations:[(VideoHandoffFixture.Failure,String)]=[
            (.foreignURL,"foreignResponderURL"),
            (.gzipEncoding,"invalidIdentityOrETag"),
            (.partialRange,"invalidContentRange"),
            (.audioCapExceeded,"parkedLimitExceeded"),
            (.shortEOF,"shortBody"),
        ]
        for (failure,expectedReason) in expectations {
            let fixture=VideoHandoffFixture(payload:Data(repeating:65,count:8192),failure:failure)
            let slot=MPVVideoOpenRangeHandoff.AudioInitializationSlot(owner:owner,source:url)
            let result=await MPVVideoOpenRangeHandoff.prepareAudioInitialization(slot:slot,videoScope:videoScope,
                requiredBytes:1024,headers:[:],base:fixture,authorization:auth,deadlineAt:CACurrentMediaTime()+1,enabled:true)
            guard case .spentUnconfirmed(let reason)=result else{return XCTFail("expected spentUnconfirmed for \(failure)")}
            XCTAssertEqual(reason,expectedReason,"unexpected reason for \(failure)")
            let dup=await MPVVideoOpenRangeHandoff.prepareAudioInitialization(slot:slot,videoScope:videoScope,
                requiredBytes:1024,headers:[:],base:fixture,authorization:auth,deadlineAt:CACurrentMediaTime()+1,enabled:true)
            guard case .spentUnconfirmed(let dupReason)=dup else{return XCTFail("expected duplicateReserve")}
            XCTAssertEqual(dupReason,"duplicateReserve")
        }
        let unverified=VideoHandoffFixture(payload:Data(repeating:65,count:8192),observedNoRedirects:nil)
        let unverifiedSlot=MPVVideoOpenRangeHandoff.AudioInitializationSlot(owner:owner,source:url)
        let unverifiedRes=await MPVVideoOpenRangeHandoff.prepareAudioInitialization(slot:unverifiedSlot,videoScope:videoScope,
            requiredBytes:1024,headers:[:],base:unverified,authorization:auth,deadlineAt:CACurrentMediaTime()+1,enabled:true)
        guard case .spentUnconfirmed(let unverifiedReason)=unverifiedRes else{return XCTFail("expected unverifiedNoRedirects")}
        XCTAssertEqual(unverifiedReason,"unverifiedNoRedirects")
    }

    func testSingleOpenAudioAcceptsAbsentETagForLeg1WhileRejectingWeakETagAndPostLeg1Resume() async throws {
        let url=URL(string:"https://upos-sz-mirrorbd.bilivideo.com/audio.m4s?deadline=4100000000")!
        let generation=await settledNetworkGeneration(),expiry=Date(timeIntervalSince1970:4100000000)
        let (owner,videoScope)=try audioOpenRangeOwner(generation:generation,expiry:expiry,source:url)
        let payload=Data(repeating:66,count:8192)
        let auth=MPVVideoOpenRangeHandoff.Authorization(networkGeneration:generation,reusableUntil:expiry,
            isCurrent:{true},isSecurityOwnerCurrent:{true})

        // Single-open audio leg 1 accepts valid 206 + Content-Range + identity when ETag is absent (Bilibili UPOS mirrorbd/estgoss).
        let absentFixture=VideoHandoffFixture(payload:payload,failure:.absentETag)
        let slot=MPVVideoOpenRangeHandoff.AudioInitializationSlot(owner:owner,source:url)
        let observed=await MPVVideoOpenRangeHandoff.runAudioCandidate(slot:slot,videoScope:videoScope,
            requiredBytes:1024,headers:[:],base:absentFixture,authorization:auth,deadlineAt:CACurrentMediaTime()+1)
        XCTAssertEqual(observed?.disposition,.playable)
        XCTAssertEqual(observed?.phase,"verifiedInitializer")
        XCTAssertEqual(observed?.status,206)
        let proof=try XCTUnwrap(slot.freeze(deferredWinner:url.absoluteString))
        let lease=try XCTUnwrap(proof.take(currentOwner:owner,deferredWinner:url,receipt:.init(admitted:[url])))
        XCTAssertEqual(lease.descriptor.strongETag,"")

        // Leg 1 consumes the already-open stream without If-Range; post-leg1 range resume MUST be refused without a strong ETag.
        let consumed=OSAllocatedUnfairLock(initialState:false)
        let transport=MPVOpenAudioRequestTransport(lease:lease,base:absentFixture,initial:true,
            ownsRequest:{true},permitsNewRequest:{true},
            usesInitialLease:{consumed.withLock{v in guard !v else{return false};v=true;return true}})
        let req1=HLSRemoteRangeStreamer.makeRangeRequest(url:url,range:.init(start:0,endInclusive:8191),
            headers:[:],ifRangeStrongETag:nil,forceIdentityEncoding:true,
            requestTimeoutInterval:MPVStableVideoRangeRelayPolicy.transportSafetyTimeoutSeconds)
        XCTAssertNil(req1.value(forHTTPHeaderField:"If-Range"))
        let resp1=try await transport.start(request:req1).response() as? HTTPURLResponse
        XCTAssertEqual(resp1?.statusCode,206)
        let req2=HLSRemoteRangeStreamer.makeRangeRequest(url:url,range:.init(start:4096,endInclusive:8191),
            headers:[:],ifRangeStrongETag:nil,forceIdentityEncoding:true,
            requestTimeoutInterval:MPVStableVideoRangeRelayPolicy.transportSafetyTimeoutSeconds)
        do {
            _ = try await transport.start(request:req2).response()
            XCTFail("Post-leg1 range resume without strong ETag must be rejected")
        } catch is CancellationError {
            // Expected fail-closed rejection
        }
        XCTAssertEqual(absentFixture.ranges,["bytes=0-"],"Absent-ETag audio route must never open a second upstream range leg")

        // Present weak ETag and unquoted ETag are ALSO accepted on single-open audio leg 1 with empty strongETag,
        // while post-leg1 resume remains blocked and video relays (initialOnly == false) still strictly reject them.
        for audioETagFailure in [VideoHandoffFixture.Failure.weakETag, .unquotedETag] {
            let etagFixture=VideoHandoffFixture(payload:payload,failure:audioETagFailure)
            let etagSlot=MPVVideoOpenRangeHandoff.AudioInitializationSlot(owner:owner,source:url)
            let etagObserved=await MPVVideoOpenRangeHandoff.runAudioCandidate(slot:etagSlot,videoScope:videoScope,
                requiredBytes:1024,headers:[:],base:etagFixture,authorization:auth,deadlineAt:CACurrentMediaTime()+1)
            XCTAssertEqual(etagObserved?.disposition,.playable,"expected playable for \(audioETagFailure)")
            XCTAssertEqual(etagObserved?.phase,"verifiedInitializer")
            let etagProof=try XCTUnwrap(etagSlot.freeze(deferredWinner:url.absoluteString))
            let etagLease=try XCTUnwrap(etagProof.take(currentOwner:owner,deferredWinner:url,receipt:.init(admitted:[url])))
            XCTAssertEqual(etagLease.descriptor.strongETag,"")
            let etagConsumed=OSAllocatedUnfairLock(initialState:false)
            let etagTransport=MPVOpenAudioRequestTransport(lease:etagLease,base:etagFixture,initial:true,
                ownsRequest:{true},permitsNewRequest:{true},
                usesInitialLease:{etagConsumed.withLock{v in guard !v else{return false};v=true;return true}})
            let leg1Req=HLSRemoteRangeStreamer.makeRangeRequest(url:url,range:.init(start:0,endInclusive:8191),
                headers:[:],ifRangeStrongETag:nil,forceIdentityEncoding:true,
                requestTimeoutInterval:MPVStableVideoRangeRelayPolicy.transportSafetyTimeoutSeconds)
            let leg1Resp=try await etagTransport.start(request:leg1Req).response() as? HTTPURLResponse
            XCTAssertEqual(leg1Resp?.statusCode,206)
            let leg2Req=HLSRemoteRangeStreamer.makeRangeRequest(url:url,range:.init(start:4096,endInclusive:8191),
                headers:[:],ifRangeStrongETag:nil,forceIdentityEncoding:true,
                requestTimeoutInterval:MPVStableVideoRangeRelayPolicy.transportSafetyTimeoutSeconds)
            do {
                _ = try await etagTransport.start(request:leg2Req).response()
                XCTFail("Post-leg1 range resume without strong ETag must be rejected for \(audioETagFailure)")
            } catch is CancellationError {}
            XCTAssertEqual(etagFixture.ranges,["bytes=0-"])
        }

        // Video open-range handoff (initialOnly == false) STILL strictly requires a strong quoted ETag.
        for videoETagFailure in [VideoHandoffFixture.Failure.absentETag, .weakETag, .unquotedETag] {
            let videoReject=OSAllocatedUnfairLock<String?>(initialState:nil)
            let videoLease=await MPVVideoOpenRangeHandoff.prepare(url:url,headers:[:],base:VideoHandoffFixture(payload:payload,failure:videoETagFailure),
                authorization:auth,deadlineAt:CACurrentMediaTime()+1,initialOnly:false,
                onRejection:{reason in videoReject.withLock{if $0==nil{$0=reason}}})
            XCTAssertNil(videoLease,"video relay must reject \(videoETagFailure)")
            XCTAssertEqual(videoReject.withLock{$0},"invalidIdentityOrETag")
        }
    }

    func testVideoDirectFallbackPreservesAudioOnlyLoopbackRelayAndFreezesLosingTasks() async throws {
        let videoURL=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/video.m4s?deadline=4100000000")!
        let audioWin=URL(string:"https://upos-sz-mirrorhw.bilivideo.com/audio-win.m4s?deadline=4100000000")!
        let audioLose=URL(string:"https://upos-sz-mirrorbd.bilivideo.com/audio-lose.m4s?deadline=4100000000")!
        let generation=await settledNetworkGeneration(),expiry=Date(timeIntervalSince1970:4100000000)
        let payload=Data(repeating:77,count:8192)
        let audioStream=try JSONDecoder().decode(DASHStream.self,from:JSONSerialization.data(withJSONObject:[
            "id":30280,"baseUrl":audioWin.absoluteString,"backupUrl":[audioLose.absoluteString],"codecs":"mp4a.40.2","bandwidth":128_000,
            "SegmentBase":["Initialization":"0-511","indexRange":"512-1023"]]))
        let videoScope=MPVStableVideoRangeRelayScope(sessionID:"BV1p02test-1",accountScope:"100|1",
            representationID:"80|avc1",approvedURLs:[videoURL],isAutomaticSelection:true)
        let ownerWin=MPVAudioRelayBindingExperiment.Owner(attempt:.mobile(1),seekEpoch:0,mediaBVID:"BV1p02test",cid:42,
            sourceScope:.init(accountScope:"100|1",networkGeneration:generation),
            relayScope:.init(sessionID:videoScope.sessionID,accountScope:videoScope.accountScope,
                representationID:MPVStableVideoRangeRelay.experimentalAudioRepresentationID(audioStream),
                approvedURLs:[audioWin],isAutomaticSelection:true),
            selectedAudio:audioStream,reusableUntil:expiry)
        let ownerLose=MPVAudioRelayBindingExperiment.Owner(attempt:.mobile(1),seekEpoch:0,mediaBVID:"BV1p02test",cid:42,
            sourceScope:.init(accountScope:"100|1",networkGeneration:generation),
            relayScope:.init(sessionID:videoScope.sessionID,accountScope:videoScope.accountScope,
                representationID:MPVStableVideoRangeRelay.experimentalAudioRepresentationID(audioStream),
                approvedURLs:[audioLose],isAutomaticSelection:true),
            selectedAudio:audioStream,reusableUntil:expiry)
        let auth=MPVVideoOpenRangeHandoff.Authorization(networkGeneration:generation,reusableUntil:expiry,
            isCurrent:{true},isSecurityOwnerCurrent:{true})

        // 1. AudioInitializationSlot.freeze immediately cancels losing in-flight bytes=0- HTTP tasks.
        let started=AsyncStream<Void>.makeStream()
        let stalledFixture=VideoHandoffFixture(payload:payload,failure:.stallHeader,beforeResponse:{started.continuation.finish()})
        let loseSlot=MPVVideoOpenRangeHandoff.AudioInitializationSlot(owner:ownerLose,source:audioLose)
        let loseTask=Task.detached {
            await MPVVideoOpenRangeHandoff.runAudioCandidate(slot:loseSlot,videoScope:videoScope,
                requiredBytes:1024,headers:[:],base:stalledFixture,authorization:auth,deadlineAt:CACurrentMediaTime()+5)
        }
        var waitStarted=started.stream.makeAsyncIterator()
        _=await waitStarted.next()
        XCTAssertEqual(stalledFixture.cancels,0)
        XCTAssertNil(loseSlot.freeze(deferredWinner:audioWin.absoluteString))
        XCTAssertEqual(stalledFixture.cancels,1,"freeze must cancel losing in-flight audio candidate immediately")
        _ = await loseTask.value

        // 2. When video probeAnchor fails (weak ETag -> direct fallback) with an active audioReservation,
        //    the relay keeps its loopback NWListener alive so audio-only single-open still publishes & serves.
        struct SplitVideoAudioTransport: HLSRemoteRangeTransport {
            let video: VideoHandoffFixture
            let audio: VideoHandoffFixture
            let videoURL: URL
            func start(request: URLRequest) -> any HLSRemoteRangeTransportStream {
                request.url == videoURL ? video.start(request: request) : audio.start(request: request)
            }
            func startParked(request: URLRequest, maximumBytes: Int) -> (any HLSRemoteRangeTransportStream)? {
                request.url == videoURL
                    ? video.startParked(request: request, maximumBytes: maximumBytes)
                    : audio.startParked(request: request, maximumBytes: maximumBytes)
            }
        }
        let split=SplitVideoAudioTransport(
            video:VideoHandoffFixture(payload:payload,failure:.weakETag),
            audio:VideoHandoffFixture(payload:payload,failure:.weakETag),
            videoURL:videoURL)
        let relay=try MPVStableVideoRangeRelay(scope:videoScope,httpHeaders:[:],transport:split)
        defer { relay.stop() }
        let reservation=try XCTUnwrap(relay.reserveOpenAudioInitializations(
            owners:[ownerWin],isCurrentOwner:{true},isCurrentAdmission:{true},enabled:true))
        do {
            _ = try await relay.start()
            XCTFail("Expected video anchor probe with weak ETag to throw unsupportedMedia")
        } catch {
            // Expected video fallback to .direct
        }
        XCTAssertTrue(relay.isAliveForAudioOnly,"Relay listener must remain alive for audio-only serving after video direct fallback")
        XCTAssertNil(relay.pinnedDeclaredVideoURL(for:videoURL))
        XCTAssertTrue(MacReadyAudioHandoffPolicy.permitsVideoForAudioRelay(videoURL:videoURL,relay:relay,in:[videoURL]))
        XCTAssertFalse(MacReadyAudioHandoffPolicy.permitsVideoForAudioRelay(videoURL:URL(fileURLWithPath:"/tmp/local.mp4"),relay:relay,in:[videoURL]))
        let obs=await relay.runOpenAudioCandidate(reservation,source:audioWin,requiredBytes:1024,deadlineAt:CACurrentMediaTime()+1)
        XCTAssertEqual(obs?.disposition,.playable)
        let proof=try XCTUnwrap(reservation.freeze(deferredWinner:audioWin.absoluteString))
        let receipt=SharedAudioAttemptReceipt(admitted:[audioWin,audioLose])
        XCTAssertTrue(relay.publishOpenAudioInitialization(reservation,proof:proof,winner:audioWin,receipt:receipt))
        // Wait briefly for loopback listener port if still settling.
        var taken:(url:URL?,disposition:MPVStableVideoRangeRelay.ExperimentalAudioTakeDisposition)=(nil,.listenerUnavailable)
        for _ in 0..<20 {
            if relay.experimentalAudioReservationDisposition(for:ownerWin) == .ready {
                taken=relay.takeReadyExperimentalAudioResult(for:ownerWin)
                if taken.disposition == .ready { break }
            }
            try? await Task.sleep(nanoseconds:10_000_000)
        }
        XCTAssertEqual(taken.disposition,.ready)
        XCTAssertTrue(taken.url?.path.hasPrefix("/mpv-audio/") == true)
        // Because audio used a weak ETag (strongETag == ""), post-acceptance seek on local relay must stay blocked.
        XCTAssertFalse(relay.advanceExperimentalAudioSeek(for:ownerWin,to:1))
        // Direct video + audio-only loopback relay MUST still be permitted for seek retirement & raw rebuild
        // even though relay.authorizesLocalPlaybackURL(videoURL) is false, while foreign/file/stopped URLs are denied.
        XCTAssertFalse(relay.authorizesLocalPlaybackURL(videoURL))
        XCTAssertTrue(MacReadyAudioHandoffPolicy.permitsVideoForAudioRelayRetirement(videoURL:videoURL,relay:relay))
        XCTAssertTrue(MacReadyAudioHandoffPolicy.permitsVideoForAudioRelayRetirement(videoURL:videoURL,relay:relay,approvedCandidates:[videoURL]))
        let foreignVideo=URL(string:"https://upos-sz-mirrorhw.bilivideo.com/other.m4s?deadline=4100000000")!
        XCTAssertFalse(MacReadyAudioHandoffPolicy.permitsVideoForAudioRelayRetirement(videoURL:foreignVideo,relay:relay))
        XCTAssertFalse(MacReadyAudioHandoffPolicy.permitsVideoForAudioRelayRetirement(videoURL:URL(fileURLWithPath:"/tmp/local.mp4"),relay:relay))
        // After discardExperimentalAudioRoute (as in MacMPVBackend.destroy() / late.discard() before raw fallback/rebuild),
        // audioReservation is nil so new proof publication is blocked, while retirement & raw-fallback authorization
        // stay permitted until relay.stop() closes the relay.
        relay.discardExperimentalAudioRoute(for:ownerWin)
        XCTAssertFalse(relay.isAliveForAudioOnly)
        XCTAssertFalse(MacReadyAudioHandoffPolicy.permitsVideoForAudioRelay(videoURL:videoURL,relay:relay,in:[videoURL]))
        XCTAssertTrue(relay.isAliveForAudioOnlyRetirement)
        XCTAssertTrue(MacReadyAudioHandoffPolicy.permitsVideoForAudioRelayRetirement(videoURL:videoURL,relay:relay))
        XCTAssertTrue(MacReadyAudioHandoffPolicy.permitsVideoForAudioRelayRetirement(videoURL:videoURL,relay:relay,approvedCandidates:[videoURL]))
        XCTAssertFalse(MacReadyAudioHandoffPolicy.permitsVideoForAudioRelayRetirement(videoURL:foreignVideo,relay:relay))
        XCTAssertFalse(MacReadyAudioHandoffPolicy.permitsVideoForAudioRelayRetirement(videoURL:URL(fileURLWithPath:"/tmp/local.mp4"),relay:relay))
        relay.stop()
        XCTAssertFalse(relay.isAliveForAudioOnly,"Relay stop must cleanly tear down audio-only loopback listener")
        XCTAssertFalse(relay.isAliveForAudioOnlyRetirement)
        XCTAssertFalse(MacReadyAudioHandoffPolicy.permitsVideoForAudioRelayRetirement(videoURL:videoURL,relay:relay))
    }

    func testOpenAudioPreAcceptanceLoopbackSeekLeg2StrongETagAndWeakETagFailClosed() async throws {
        let videoURL=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/video-seek.m4s?deadline=4100000000")!
        let audioURL=URL(string:"https://upos-sz-mirrorbd.bilivideo.com/audio-seek.m4s?deadline=4100000000")!
        let generation=await settledNetworkGeneration(),expiry=Date(timeIntervalSince1970:4100000000)
        let (owner,baseVideoScope)=try audioOpenRangeOwner(generation:generation,expiry:expiry,source:audioURL)
        let videoScope=MPVStableVideoRangeRelayScope(sessionID:baseVideoScope.sessionID,
            accountScope:baseVideoScope.accountScope,representationID:baseVideoScope.representationID,
            approvedURLs:[videoURL],isAutomaticSelection:true)
        // Distinct byte pattern per offset so any slice mismatch is caught immediately.
        let payload=Data((0..<8192).map { UInt8(($0 / 64) & 0xFF) })

        final class RangeAwareOpenAudioTransport:HLSRemoteRangeTransport,@unchecked Sendable {
            private struct ExactStream:HLSRemoteRangeTransportStream {
                let urlResponse:HTTPURLResponse
                let slice:Data
                var observedNoRedirects:Bool? { true }
                func response() async throws -> URLResponse { urlResponse }
                var chunks:AsyncThrowingStream<Data,Error> {
                    AsyncThrowingStream { cont in
                        cont.yield(slice)
                        cont.finish()
                    }
                }
                func releaseParkedLimit()->Bool { true }
                func cancel() {}
            }
            let payload:Data
            let videoURL:URL
            let audioETag:String
            private let lock=OSAllocatedUnfairLock(initialState:(audioRequests:[(range:String,ifRange:String?)](),parkedCount:0))
            var audioRequests:[(range:String,ifRange:String?)] { lock.withLock { $0.audioRequests } }
            var parkedCount:Int { lock.withLock { $0.parkedCount } }
            init(payload:Data,videoURL:URL,audioETag:String) {
                self.payload=payload;self.videoURL=videoURL;self.audioETag=audioETag
            }
            func startParked(request:URLRequest,maximumBytes:Int)->(any HLSRemoteRangeTransportStream)? {
                lock.withLock { $0.parkedCount += 1 }
                return start(request:request)
            }
            func start(request:URLRequest)->any HLSRemoteRangeTransportStream {
                let rangeHeader=request.value(forHTTPHeaderField:"Range") ?? "bytes=0-\(payload.count - 1)"
                let isAudio = request.url?.absoluteString != videoURL.absoluteString
                if isAudio {
                    lock.withLock { $0.audioRequests.append((rangeHeader, request.value(forHTTPHeaderField:"If-Range"))) }
                }
                let startByte:Int
                let endByte:Int
                if rangeHeader == "bytes=0-" {
                    startByte = 0; endByte = payload.count - 1
                } else if let parsed = HTTPByteRange(httpHeaderValue: rangeHeader) {
                    startByte = Int(parsed.start); endByte = Int(parsed.endInclusive)
                } else {
                    startByte = 0; endByte = payload.count - 1
                }
                let slice = Data(payload[startByte...endByte])
                let etag = isAudio ? audioETag : "\"video-strong-etag\""
                let resp = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 206,
                    httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Range": "bytes \(startByte)-\(endByte)/\(payload.count)",
                        "Content-Length": "\(slice.count)",
                        "Content-Type": isAudio ? "audio/mp4" : "video/mp4",
                        "Accept-Ranges": "bytes",
                        "Content-Encoding": "identity",
                        "ETag": etag
                    ])!
                return ExactStream(urlResponse: resp, slice: slice)
            }
        }

        // Part A: Strong ETag — pre-acceptance Leg-1 (`bytes=0-8191`) serves from single parked stream,
        // and pre-acceptance Leg-2 (`bytes=4096-8191`, before `markExperimentalAudioAccepted`) routes
        // through warm upstream with `If-Range` strong ETag and returns exact 206 bytes!
        let strongTransport=RangeAwareOpenAudioTransport(payload:payload,videoURL:videoURL,audioETag:"\"audio-strong-etag\"")
        let strongRelay=try MPVStableVideoRangeRelay(scope:videoScope,httpHeaders:[:],transport:strongTransport)
        defer { strongRelay.stop() }
        let strongRes=try XCTUnwrap(strongRelay.reserveOpenAudioInitializations(
            owners:[owner],isCurrentOwner:{true},isCurrentAdmission:{true},enabled:true))
        _ = try await strongRelay.start()
        let strongObs=await strongRelay.runOpenAudioCandidate(strongRes,source:audioURL,requiredBytes:1024,deadlineAt:CACurrentMediaTime()+1)
        XCTAssertEqual(strongObs?.disposition,.playable)
        let strongProof=try XCTUnwrap(strongRes.freeze(deferredWinner:audioURL.absoluteString))
        XCTAssertTrue(strongRelay.publishOpenAudioInitialization(strongRes,proof:strongProof,winner:audioURL,
            receipt:SharedAudioAttemptReceipt(admitted:[audioURL])))
        var strongTaken:(url:URL?,disposition:MPVStableVideoRangeRelay.ExperimentalAudioTakeDisposition)=(nil,.listenerUnavailable)
        for _ in 0..<20 {
            if strongRelay.experimentalAudioReservationDisposition(for:owner) == .ready {
                strongTaken=strongRelay.takeReadyExperimentalAudioResult(for:owner)
                if strongTaken.disposition == .ready { break }
            }
            try? await Task.sleep(nanoseconds:10_000_000)
        }
        let localStrongURL=try XCTUnwrap(strongTaken.url)

        let session=URLSession(configuration:.ephemeral)
        defer { session.invalidateAndCancel() }

        // Leg-1 (range.start == 0) before acceptance — consumes parked stream (`bytes=0-`) with zero extra upstream requests!
        var leg1Req=URLRequest(url:localStrongURL)
        leg1Req.setValue("bytes=0-8191",forHTTPHeaderField:"Range")
        let (leg1Data,leg1Resp)=try await session.data(for:leg1Req)
        XCTAssertEqual((leg1Resp as? HTTPURLResponse)?.statusCode,206)
        XCTAssertEqual(leg1Data,payload)
        XCTAssertEqual(strongTransport.audioRequests.map(\.range),["bytes=0-"])

        // Leg-2 (range.start > 0) STILL before `markExperimentalAudioAccepted` — routes through warm upstream with `If-Range`!
        var leg2Req=URLRequest(url:localStrongURL)
        leg2Req.setValue("bytes=4096-8191",forHTTPHeaderField:"Range")
        let (leg2Data,leg2Resp)=try await session.data(for:leg2Req)
        XCTAssertEqual((leg2Resp as? HTTPURLResponse)?.statusCode,206)
        XCTAssertEqual(leg2Data,Data(payload[4096..<8192]))
        XCTAssertEqual(strongTransport.audioRequests.count,2)
        XCTAssertEqual(strongTransport.audioRequests.last?.range,"bytes=4096-8191")
        XCTAssertEqual(strongTransport.audioRequests.last?.ifRange,"\"audio-strong-etag\"",
            "Pre-acceptance Leg-2 seek must enforce strong ETag via If-Range")

        // Part B: Weak ETag (empty strongETag) — Leg-1 (`bytes=0-8191`) STILL succeeds (`1175` fix),
        // while pre-acceptance Leg-2 (`bytes=4096-8191`) fails closed cleanly (502) with zero extra upstream requests!
        let weakTransport=RangeAwareOpenAudioTransport(payload:payload,videoURL:videoURL,audioETag:"W/\"weak-audio\"")
        let weakRelay=try MPVStableVideoRangeRelay(scope:videoScope,httpHeaders:[:],transport:weakTransport)
        defer { weakRelay.stop() }
        let weakRes=try XCTUnwrap(weakRelay.reserveOpenAudioInitializations(
            owners:[owner],isCurrentOwner:{true},isCurrentAdmission:{true},enabled:true))
        _ = try await weakRelay.start()
        let weakObs=await weakRelay.runOpenAudioCandidate(weakRes,source:audioURL,requiredBytes:1024,deadlineAt:CACurrentMediaTime()+1)
        XCTAssertEqual(weakObs?.disposition,.playable)
        let weakProof=try XCTUnwrap(weakRes.freeze(deferredWinner:audioURL.absoluteString))
        XCTAssertTrue(weakRelay.publishOpenAudioInitialization(weakRes,proof:weakProof,winner:audioURL,
            receipt:SharedAudioAttemptReceipt(admitted:[audioURL])))
        var weakTaken:(url:URL?,disposition:MPVStableVideoRangeRelay.ExperimentalAudioTakeDisposition)=(nil,.listenerUnavailable)
        for _ in 0..<20 {
            if weakRelay.experimentalAudioReservationDisposition(for:owner) == .ready {
                weakTaken=weakRelay.takeReadyExperimentalAudioResult(for:owner)
                if weakTaken.disposition == .ready { break }
            }
            try? await Task.sleep(nanoseconds:10_000_000)
        }
        let localWeakURL=try XCTUnwrap(weakTaken.url)

        var weakLeg1Req=URLRequest(url:localWeakURL)
        weakLeg1Req.setValue("bytes=0-8191",forHTTPHeaderField:"Range")
        let (weakLeg1Data,weakLeg1Resp)=try await session.data(for:weakLeg1Req)
        XCTAssertEqual((weakLeg1Resp as? HTTPURLResponse)?.statusCode,206)
        XCTAssertEqual(weakLeg1Data,payload)
        XCTAssertEqual(weakTransport.audioRequests.map(\.range),["bytes=0-"])

        var weakLeg2Req=URLRequest(url:localWeakURL)
        weakLeg2Req.setValue("bytes=4096-8191",forHTTPHeaderField:"Range")
        do {
            let (_,weakLeg2Resp)=try await session.data(for:weakLeg2Req)
            XCTAssertEqual((weakLeg2Resp as? HTTPURLResponse)?.statusCode,502,
                "Weak ETag pre-acceptance Leg-2 seek must fail closed cleanly so MPV falls back to raw remote audio")
        } catch {
            // `serveExperimentalAudio` closes the loopback socket immediately on `CancellationError`
            // (fail-closed) so MPV switches to raw remote audio without receiving any unvalidated bytes.
        }
        XCTAssertEqual(weakTransport.audioRequests.map(\.range),["bytes=0-"],
            "Weak ETag pre-acceptance Leg-2 rejection must not issue any unvalidated upstream Range GET")
    }

    func testOverlappedAudioPrecheckStateBeforeAndAfterFileLoadedAndBudget() throws {
        // Verify 650ms overlap budget (aligned with videoOpenRangeTrialMaxBudgetSeconds) while preserving 250ms legacy singleOpenRound1BudgetSeconds.
        XCTAssertEqual(MPVAudioStartupPrecheck.singleOpenRound1BudgetSeconds,0.25,accuracy:1e-9)
        XCTAssertEqual(MPVAudioStartupPrecheck.overlapSingleOpenRound1BudgetSeconds,0.65,accuracy:1e-9)
        let overlapBudget=MPVAudioStartupPrecheck.InitialRoundBudget(
            hasOpenReservation:true,isInitialRound:true,allowsAggressiveBudget:true,overlapsVideoLoad:true)
        XCTAssertEqual(overlapBudget.seconds,0.65,accuracy:1e-9)
        let legacyBudget=MPVAudioStartupPrecheck.InitialRoundBudget(
            hasOpenReservation:true,isInitialRound:true,allowsAggressiveBudget:true,overlapsVideoLoad:false)
        XCTAssertEqual(legacyBudget.seconds,0.25,accuracy:1e-9)

        let audio1=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/a1.m4s?deadline=4100000000")!
        let audio2=URL(string:"https://upos-sz-mirrorhw.bilivideo.com/a2.m4s?deadline=4100000000")!
        let receipt=SharedAudioAttemptReceipt(admitted:[audio1,audio2])
        let audioStream=DASHStream(id:30280,url:audio1,backupURLs:[audio2],bandwidth:128_000,codecs:"mp4a.40.2")
        let owner=MPVAudioRelayBindingExperiment.Owner(attempt:.mobile(7),seekEpoch:0,mediaBVID:"BV1overlap01",cid:99,
            sourceScope:.init(accountScope:"100|1",networkGeneration:1),
            relayScope:.init(sessionID:"BV1overlap01-7",accountScope:"100|1",
                representationID:MPVStableVideoRangeRelay.experimentalAudioRepresentationID(audioStream),
                approvedURLs:[audio1],isAutomaticSelection:true),
            selectedAudio:audioStream,reusableUntil:Date(timeIntervalSince1970:4100000000))
        let tokenURL=URL(string:"http://127.0.0.1:54321/mpv-audio/tok.m4s")!
        let t0=DispatchTime(uptimeNanoseconds:100_000_000_000)

        // (a) Precheck finishes BEFORE FILE_LOADED -> .storedForFileLoaded -> FILE_LOADED returns .attachDeferred + localAudio=1.
        var beforeState=SharedAudioStartupState()
        beforeState.beginAwaitingPrecheck(mediaURL:"http://127.0.0.1:54321/mpv-video/v.m4s",outerBudget:6.7)
        beforeState.loadStart=t0
        XCTAssertTrue(beforeState.active)
        XCTAssertTrue(beforeState.awaitingPrecheck)
        XCTAssertEqual(beforeState.deliverAudioPrecheckOutcome(
            primary:nil,deferred:audio1.absoluteString,fallback:[audio2.absoluteString],
            receipt:receipt,exhausted:false,now:t0+0.05),.storedForFileLoaded)
        XCTAssertFalse(beforeState.awaitingPrecheck)
        XCTAssertEqual(beforeState.reduce(.fileLoaded(selected:false,now:t0+0.08)),.attachDeferred(audio1.absoluteString))
        let localBefore=beforeState.beginExperimentalRelay(owner:owner,current:owner,token:tokenURL,now:t0+0.08,enabled:true,
            authorizesAudioToken:{_,_ in true})
        if case .submitLocal(let admitted,_) = localBefore {
            XCTAssertEqual(admitted,tokenURL)
        } else {
            XCTFail("Expected .submitLocal for pre-FILE_LOADED delivery, got \(localBefore)")
        }

        // (b) Precheck finishes AFTER FILE_LOADED -> FILE_LOADED arms deadline and stays paused until delivery -> .attachNow + localAudio=1.
        var afterState=SharedAudioStartupState()
        afterState.beginAwaitingPrecheck(mediaURL:"http://127.0.0.1:54321/mpv-video/v.m4s",outerBudget:6.7)
        afterState.loadStart=t0
        let flEffect=afterState.reduce(.fileLoaded(selected:false,now:t0+0.05))
        if case .armDeadline(let dl) = flEffect {
            XCTAssertNotNil(dl)
        } else {
            XCTFail("Expected .armDeadline while awaitingPrecheck, got \(flEffect)")
        }
        XCTAssertFalse(afterState.canInspect,"Must not inspect or unpause while awaitingPrecheck")
        XCTAssertEqual(afterState.reduce(.check(now:t0+0.10,mediaMatches:true,exactReady:false,selected:false)),.wait)
        XCTAssertEqual(afterState.deliverAudioPrecheckOutcome(
            primary:nil,deferred:audio1.absoluteString,fallback:[audio2.absoluteString],
            receipt:receipt,exhausted:false,now:t0+0.12),.attachNow(primary:audio1.absoluteString,isDeferredPrimary:true))
        let localAfter=afterState.beginExperimentalRelay(owner:owner,current:owner,token:tokenURL,now:t0+0.12,enabled:true,
            authorizesAudioToken:{_,_ in true})
        if case .submitLocal(let admitted,_) = localAfter {
            XCTAssertEqual(admitted,tokenURL)
        } else {
            XCTFail("Expected .submitLocal for post-FILE_LOADED delivery, got \(localAfter)")
        }

        // (c) Exhausted precheck or reset/stale state discards cleanly without unpausing.
        var exhaustedState=SharedAudioStartupState()
        exhaustedState.beginAwaitingPrecheck(mediaURL:"http://127.0.0.1:54321/mpv-video/v.m4s",outerBudget:6.7)
        exhaustedState.loadStart=t0
        XCTAssertEqual(exhaustedState.deliverAudioPrecheckOutcome(
            primary:nil,deferred:nil,fallback:[],receipt:receipt,exhausted:true,now:t0+0.1),.recoverOrExhausted)
        XCTAssertFalse(exhaustedState.active)
        XCTAssertEqual(exhaustedState.deliverAudioPrecheckOutcome(
            primary:nil,deferred:audio1.absoluteString,fallback:[],receipt:receipt,exhausted:false,now:t0+0.2),.ignore)

        // (d) Overlapped precheck cancellation after FILE_LOADED clears awaitingPrecheck & active cleanly (never hangs waiting).
        var rejectedAfterFL=SharedAudioStartupState()
        rejectedAfterFL.beginAwaitingPrecheck(mediaURL:"http://127.0.0.1:54321/mpv-video/v.m4s",outerBudget:6.7)
        rejectedAfterFL.loadStart=t0
        _ = rejectedAfterFL.reduce(.fileLoaded(selected:false,now:t0+0.05))
        XCTAssertEqual(rejectedAfterFL.deliverAudioPrecheckOutcome(
            primary:nil,deferred:nil,fallback:[],receipt:nil,exhausted:true,now:t0+0.08),.recoverOrExhausted)
        XCTAssertFalse(rejectedAfterFL.active)
        XCTAssertFalse(rejectedAfterFL.awaitingPrecheck)
        XCTAssertEqual(rejectedAfterFL.reduce(.check(now:t0+0.1,mediaMatches:true,exactReady:false,selected:false)),.ignore)

        #if !os(macOS)
        // (e) SharedReferenceNativeQueuePermit serial-queue issuance contract used to avoid .recoverAudio vs nativeSubmission race.
        let permit=SharedReferenceNativeQueuePermit(ownerID:UUID(),generation:3,validate:{true})
        XCTAssertFalse(permit.wasIssued)
        XCTAssertFalse(permit.permitsIssued(generation:3))
        XCTAssertTrue(permit.claim(generation:3))
        XCTAssertTrue(permit.wasIssued)
        XCTAssertTrue(permit.permitsIssued(generation:3))
        XCTAssertFalse(permit.permitsIssued(generation:4))
        permit.retire()
        XCTAssertFalse(permit.wasIssued)
        XCTAssertFalse(permit.permitsIssued(generation:3))
        #endif
    }

    func testAudioPrecheckHedgeSchedulePolicyAndTightHedgeCancellation() async {
        let fastPrimary = URL(string: "https://upos-sz-mirrorhw.bilivideo.com/a1.m4s?deadline=4100000000")!
        let distinctBackup = URL(string: "https://upos-sz-mirrorcos.bilivideo.com/a2.m4s?deadline=4100000000")!
        let sameHostBackup = URL(string: "https://upos-sz-mirrorhw.bilivideo.com/a2.m4s?deadline=4100000000")!

        let fastHealth = PlaybackCDNRouteHealthSummary(
            host: "upos-sz-mirrorhw.bilivideo.com", trustedSamples: 5, recentFailures: 0, goodStartups: 5,
            slowStartups: 0, bufferingEvents: 0, recentBufferingEvents: 0, averageStartupMilliseconds: 65,
            score: 40, isDegraded: false, isTrustedCandidate: true)
        let slowHealth = PlaybackCDNRouteHealthSummary(
            host: "upos-sz-estgoss.bilivideo.com", trustedSamples: 2, recentFailures: 0, goodStartups: 0,
            slowStartups: 2, bufferingEvents: 0, recentBufferingEvents: 0, averageStartupMilliseconds: 340,
            score: 260, isDegraded: false, isTrustedCandidate: false)

        // Proven fast primary -> 110ms tight hedge; observed-slow or cold distinct-host -> 0ms immediate; cold same-host -> 110ms.
        XCTAssertEqual(
            MPVAudioStartupPrecheck.HedgeSchedulePolicy.hedgeDelayNanoseconds(
                primaryURL: fastPrimary, secondaryURL: distinctBackup, primaryHealth: fastHealth),
            MPVAudioStartupPrecheck.HedgeSchedulePolicy.fastPrimaryHedgeDelayNanoseconds)
        XCTAssertEqual(
            MPVAudioStartupPrecheck.HedgeSchedulePolicy.hedgeDelayNanoseconds(
                primaryURL: fastPrimary, secondaryURL: distinctBackup, primaryHealth: slowHealth),
            0)
        XCTAssertEqual(
            MPVAudioStartupPrecheck.HedgeSchedulePolicy.hedgeDelayNanoseconds(
                primaryURL: fastPrimary, secondaryURL: distinctBackup, primaryHealth: nil),
            0)
        XCTAssertEqual(
            MPVAudioStartupPrecheck.HedgeSchedulePolicy.hedgeDelayNanoseconds(
                primaryURL: fastPrimary, secondaryURL: sameHostBackup, primaryHealth: nil),
            MPVAudioStartupPrecheck.HedgeSchedulePolicy.fastPrimaryHedgeDelayNanoseconds)

        // Case 1: Fast primary wins before 110ms hedge fires -> secondary candidate is NEVER started (0 wasted request).
        let startedLock1 = NSLock()
        var startedURLs1: [URL] = []
        let outcome1 = await MPVAudioStartupPrecheck.run(
            runnableURLs: [fastPrimary, distinctBackup],
            knownFailedURLs: [],
            budgetSeconds: 0.65,
            firstByteEvidence: MPVAudioStartupPrecheck.FirstByteEvidence(),
            sameTrackBackupURLs: [fastPrimary, distinctBackup],
            preferDeferredPrimaryForOpenAudio: true,
            primaryHedgeDelayNanoseconds: MPVAudioStartupPrecheck.HedgeSchedulePolicy.fastPrimaryHedgeDelayNanoseconds,
            probe: { url in
                startedLock1.withLock { startedURLs1.append(url) }
                try? await Task.sleep(nanoseconds: 10_000_000)
                return .playable
            })
        XCTAssertEqual(outcome1.deferredInitialPrimary, fastPrimary.absoluteString)
        XCTAssertEqual(startedLock1.withLock { startedURLs1 }, [fastPrimary])

        // Case 2: Stalled primary triggers 110ms hedge -> secondary wins immediately and primary task is cancelled cleanly.
        let cancelFlagLock = NSLock()
        var primaryCancelled = false
        let primaryStartedAt = ContinuousClock.now
        var secondaryStartedDelayMs: Double?
        let outcome2 = await MPVAudioStartupPrecheck.run(
            runnableURLs: [fastPrimary, distinctBackup],
            knownFailedURLs: [],
            budgetSeconds: 0.65,
            firstByteEvidence: MPVAudioStartupPrecheck.FirstByteEvidence(),
            sameTrackBackupURLs: [fastPrimary, distinctBackup],
            preferDeferredPrimaryForOpenAudio: true,
            primaryHedgeDelayNanoseconds: MPVAudioStartupPrecheck.HedgeSchedulePolicy.fastPrimaryHedgeDelayNanoseconds,
            probe: { url in
                if url == fastPrimary {
                    do {
                        try await Task.sleep(nanoseconds: 600_000_000)
                    } catch {
                        cancelFlagLock.withLock { primaryCancelled = true }
                        return .unconfirmed
                    }
                    return .unconfirmed
                } else {
                    let d = ContinuousClock.now - primaryStartedAt
                    let ms = Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
                    cancelFlagLock.withLock { secondaryStartedDelayMs = ms }
                    try? await Task.sleep(nanoseconds: 15_000_000)
                    return .playable
                }
            })
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(outcome2.deferredInitialPrimary, distinctBackup.absoluteString)
        XCTAssertNil(outcome2.backupProbeLease, "Single-open win must immediately dispose lease & cancel losing tasks")
        XCTAssertTrue(cancelFlagLock.withLock { primaryCancelled }, "Losing primary probe must be cancelled immediately on secondary win")
        let observedHedgeMs = cancelFlagLock.withLock { secondaryStartedDelayMs } ?? 0
        XCTAssertGreaterThanOrEqual(observedHedgeMs, 80)
        XCTAssertLessThan(observedHedgeMs, 300)

        // Case 3: Primary failing fast releases secondary immediately without waiting out 110ms hedge delay.
        let failStart = ContinuousClock.now
        let outcome3 = await MPVAudioStartupPrecheck.run(
            runnableURLs: [fastPrimary, distinctBackup],
            knownFailedURLs: [],
            budgetSeconds: 0.65,
            firstByteEvidence: MPVAudioStartupPrecheck.FirstByteEvidence(),
            sameTrackBackupURLs: [fastPrimary, distinctBackup],
            preferDeferredPrimaryForOpenAudio: true,
            primaryHedgeDelayNanoseconds: 350_000_000,
            probe: { url in
                if url == fastPrimary {
                    return .httpFailure(host: "upos-sz-mirrorhw.bilivideo.com", statusCode: 404)
                }
                return .playable
            })
        let failElapsed = ContinuousClock.now - failStart
        let failElapsedMs = Double(failElapsed.components.seconds) * 1000 + Double(failElapsed.components.attoseconds) / 1e15
        XCTAssertEqual(outcome3.deferredInitialPrimary, distinctBackup.absoluteString)
        XCTAssertLessThan(failElapsedMs, 200, "Fast primary failure must release secondary immediately")
    }

    func testVideoRelayPrefersDistinctHostBackupTightensSlowPrimaryHedgeAndDemotesSlowMirrors() {
        let estgoss1=URL(string:"https://upos-sz-estgoss.bilivideo.com/v1.m4s?os=upos&a=1")!
        let estgoss2=URL(string:"https://upos-sz-estgoss.bilivideo.com/v1.m4s?os=upos&a=2")!
        let mirrorcos=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/v1.m4s?os=upos")!
        let mirrorhw=URL(string:"https://upos-sz-mirrorhw.bilivideo.com/v1.m4s?os=upos")!

        // Distinct-host backup wins over same-host duplicate URL (prevents hedging estgoss against estgoss or mirrorbd against mirrorbd).
        XCTAssertEqual(
            MPVStableVideoRangeRelay.preferredBackupURL(
                primaryURL: estgoss1,
                approvedURLs: [estgoss1, estgoss2, mirrorcos],
                isAutomaticSelection: true),
            mirrorcos)
        // Falls back to same-host alternate URL only when no distinct host exists.
        XCTAssertEqual(
            MPVStableVideoRangeRelay.preferredBackupURL(
                primaryURL: estgoss1,
                approvedURLs: [estgoss1, estgoss2],
                isAutomaticSelection: true),
            estgoss2)
        // Manual mode never selects an automatic backup.
        XCTAssertNil(
            MPVStableVideoRangeRelay.preferredBackupURL(
                primaryURL: estgoss1,
                approvedURLs: [estgoss1, mirrorcos],
                isAutomaticSelection: false))

        // Slow/degraded primary with distinct-host backup tightens hedge delay to 100ms; healthy primary stays 150ms.
        let scope=PlaybackCDNRouteHealthScope(networkClass:"wifi",protocolFamily:"automatic",networkGeneration:9)
        let now=Date()
        var model=PlaybackCDNRouteHealthModel()
        for i in 0..<3 {
            model.record(
                PlaybackCDNRouteHealthSample(
                    host:estgoss1.host!,networkClass:"wifi",recordedAt:now.addingTimeInterval(-Double(i+1)*10),
                    succeeded:true,isStartup:true,
                    slowStartup:450 >= MPVStableVideoRangeRelayPolicy.slowStartupPreflightMilliseconds,
                    buffered:false,startupMilliseconds:450),
                scope:scope,now:now)
            model.record(
                PlaybackCDNRouteHealthSample(
                    host:mirrorcos.host!,networkClass:"wifi",recordedAt:now.addingTimeInterval(-Double(i+1)*10),
                    succeeded:true,isStartup:true,
                    slowStartup:125 >= MPVStableVideoRangeRelayPolicy.slowStartupPreflightMilliseconds,
                    buffered:false,startupMilliseconds:125),
                scope:scope,now:now)
        }
        let lookup:(String,PlaybackCDNRouteHealthScope)->PlaybackCDNRouteHealthSummary={host,s in
            model.summary(host:host,scope:s,now:now)
        }
        XCTAssertTrue(model.summary(host:estgoss1.host!,scope:scope,now:now).isDegraded)
        XCTAssertFalse(model.summary(host:mirrorcos.host!,scope:scope,now:now).isDegraded)
        XCTAssertEqual(
            MPVStableVideoRangeRelay.startupHedgeDelayNanoseconds(
                primaryURL:estgoss1,backupURL:mirrorcos,scope:scope,healthSummary:lookup),
            MPVStableVideoRangeRelayPolicy.immediateSlowPrimaryHedgeDelayNanoseconds)
        XCTAssertEqual(
            MPVStableVideoRangeRelay.startupHedgeDelayNanoseconds(
                primaryURL:mirrorcos,backupURL:mirrorhw,scope:scope,healthSummary:lookup),
            MPVStableVideoRangeRelayPolicy.fastStablePrimaryHedgeDelayNanoseconds)
        XCTAssertEqual(
            MPVStableVideoRangeRelay.startupHedgeDelayNanoseconds(
                primaryURL:estgoss1,backupURL:estgoss2,scope:scope,healthSummary:lookup),
            MPVStableVideoRangeRelayPolicy.fastStablePrimaryHedgeDelayNanoseconds)
        XCTAssertEqual(
            MPVStableVideoRangeRelay.startupHedgeDelayNanoseconds(
                primaryURL:estgoss1,backupURL:estgoss1,scope:scope,healthSummary:lookup),
            MPVStableVideoRangeRelayPolicy.fastStablePrimaryHedgeDelayNanoseconds)

        // Route planner demotes degraded 450ms host below both trusted fast host (tier 0) and unproven mirror (tier 1).
        let plan=MPVDeclaredAutoRoutePlan.resolve(
            primary:estgoss1,backups:[mirrorhw,mirrorcos],
            requestedPreference:.automatic,scope:scope,healthSummary:lookup,
            isCellularNetwork:false,excludeBiliMCDN:true,now:now)
        XCTAssertEqual(plan.orderedURLs,[mirrorcos,mirrorhw,estgoss1])

        // Audio candidate planner diversifies distinct hosts across the leading clean band so duplicate-host
        // declarations [hostA_1, hostA_2, hostB, hostC] do not starve an independent mirror out of the 3 concurrent slots.
        let dupA1=URL(string:"https://upos-sz-mirrorbd.bilivideo.com/a1.m4s?os=upos&k=1")!
        let dupA2=URL(string:"https://upos-sz-mirrorbd.bilivideo.com/a1.m4s?os=upos&k=2")!
        let audioB=URL(string:"https://upos-sz-mirrorhw.bilivideo.com/a1.m4s?os=upos")!
        let audioC=URL(string:"https://upos-sz-mirroralib.bilivideo.com/a1.m4s?os=upos")!
        let audioStream=DASHStream(id:30280,url:dupA1,backupURLs:[dupA2,audioB,audioC],bandwidth:128_000,codecs:"mp4a.40.2")
        let audioPlan=MPVDeclaredAudioCandidatePlanner.plan(
            selectedStream:audioStream,selectedURL:dupA1,advertised:[audioStream],
            isAutomaticSelection:true,scope:scope,knownFailedHosts:[],
            preferredHealthyVideoHost:dupA1.host,
            healthSummary:{host,_ in .empty(host:host)},
            isCellularNetwork:false,excludeBiliMCDN:true,now:now)
        XCTAssertEqual(audioPlan.runnableURLs,[dupA1,audioB,audioC,dupA2])
    }

    func testSF20ProbeAnchorSkipsAlreadyHedgedTimedOutBackupAndPreservesHedgeTelemetry() async throws {
        // Policy thresholds tightened for 1177.
        XCTAssertEqual(MPVStableVideoRangeRelayPolicy.videoOpenRangeTrialMaxBudgetSeconds, 0.65)
        XCTAssertEqual(MPVStableVideoRangeRelayPolicy.slowStartupPreflightMilliseconds, 250)
        XCTAssertEqual(MPVStableVideoRangeRelayPolicy.slowPrimaryHedgeThresholdMilliseconds, 250)

        let primary = URL(string: "https://upos-sz-mirrorcos.bilivideo.com/v.m4s?deadline=4100000000")!
        let backup1 = URL(string: "https://upos-sz-mirrorhw.bilivideo.com/v.m4s?deadline=4100000000")!
        let backup2 = URL(string: "https://upos-sz-mirrorhwo1.bilivideo.com/v.m4s?deadline=4100000000")!
        let scope = PlaybackCDNRouteHealthScope(networkClass: "wifi", protocolFamily: "automatic", networkGeneration: 77)
        let now = Date()

        // Tiered hedge delay: cold cross-vendor = 40ms, slow-known (>=250ms) distinct host = 0ms, moderate (130-179ms) = 80ms.
        XCTAssertEqual(
            MPVStableVideoRangeRelay.startupHedgeDelayNanoseconds(
                primaryURL: primary, backupURL: backup1, scope: scope,
                healthSummary: { host, _ in .empty(host: host) }),
            MPVStableVideoRangeRelayPolicy.coldOrMediumCrossVendorHedgeDelayNanoseconds)
        var model = PlaybackCDNRouteHealthModel()
        for i in 0..<3 {
            model.record(
                PlaybackCDNRouteHealthSample(
                    host: primary.host!, networkClass: "wifi", recordedAt: now.addingTimeInterval(-Double(i + 1) * 10),
                    succeeded: true, isStartup: true, slowStartup: true, buffered: false, startupMilliseconds: 260),
                scope: scope, now: now)
            model.record(
                PlaybackCDNRouteHealthSample(
                    host: backup1.host!, networkClass: "wifi", recordedAt: now.addingTimeInterval(-Double(i + 1) * 10),
                    succeeded: true, isStartup: true, slowStartup: false, buffered: false, startupMilliseconds: 130),
                scope: scope, now: now)
        }
        let lookup: (String, PlaybackCDNRouteHealthScope) -> PlaybackCDNRouteHealthSummary = { h, s in
            model.summary(host: h, scope: s, now: now)
        }
        XCTAssertEqual(
            MPVStableVideoRangeRelay.startupHedgeDelayNanoseconds(
                primaryURL: primary, backupURL: backup1, scope: scope, healthSummary: lookup),
            MPVStableVideoRangeRelayPolicy.immediateSlowPrimaryHedgeDelayNanoseconds)
        XCTAssertEqual(
            MPVStableVideoRangeRelay.startupHedgeDelayNanoseconds(
                primaryURL: backup1, backupURL: backup2, scope: scope, healthSummary: lookup),
            MPVStableVideoRangeRelayPolicy.moderatePrimaryHedgeDelayNanoseconds)

        // nextSequentialBackupURL skips already-attempted hedged backup URL and prefers unattempted distinct host.
        XCTAssertNil(MPVStableVideoRangeRelay.nextSequentialBackupURL(
            primaryURL: primary, approvedURLs: [primary, backup1],
            attemptedURLs: [primary, backup1], isAutomaticSelection: true))
        XCTAssertEqual(MPVStableVideoRangeRelay.nextSequentialBackupURL(
            primaryURL: primary, approvedURLs: [primary, backup1, backup2],
            attemptedURLs: [primary, backup1], isAutomaticSelection: true), backup2)
        XCTAssertEqual(MPVStableVideoRangeRelay.nextSequentialBackupURL(
            primaryURL: primary, approvedURLs: [primary, backup1],
            attemptedURLs: [primary], isAutomaticSelection: true), backup1)

        // Preconnect guard skips unit tests, offline, low-data, and conservative mode.
        XCTAssertTrue(MPVRelaySharedSessionPool.shouldPreconnectObservedOrigins(
            isRunningUnitTests: false, networkUnavailable: false, isLowDataModeEnabled: false, prefersConservativePlayback: false))
        XCTAssertFalse(MPVRelaySharedSessionPool.shouldPreconnectObservedOrigins(
            isRunningUnitTests: true, networkUnavailable: false, isLowDataModeEnabled: false, prefersConservativePlayback: false))
        XCTAssertFalse(MPVRelaySharedSessionPool.shouldPreconnectObservedOrigins(
            isRunningUnitTests: false, networkUnavailable: true, isLowDataModeEnabled: false, prefersConservativePlayback: false))
        XCTAssertFalse(MPVRelaySharedSessionPool.shouldPreconnectObservedOrigins(
            isRunningUnitTests: false, networkUnavailable: false, isLowDataModeEnabled: true, prefersConservativePlayback: false))
        XCTAssertFalse(MPVRelaySharedSessionPool.shouldPreconnectObservedOrigins(
            isRunningUnitTests: false, networkUnavailable: false, isLowDataModeEnabled: false, prefersConservativePlayback: true))

        // Live SF-20 regression: when [primary, backup1] both hang past the 0.65s open-range trial,
        // probeAnchor MUST NOT serially re-probe backup1 again and MUST preserve hedgeDelay telemetry.
        let generation = await settledNetworkGeneration()
        let expiry = Date(timeIntervalSince1970: 4_100_000_000)
        let relayScope = MPVStableVideoRangeRelayScope(
            sessionID: "sf20-regression-\(UUID().uuidString)",
            accountScope: "test-account",
            representationID: "id=80;codecs=avc1;bw=2000000",
            approvedURLs: [primary, backup1],
            isAutomaticSelection: true)
        let requestCounts = OSAllocatedUnfairLock(initialState: [URL: Int]())
        struct CountingStallTransport: HLSRemoteRangeTransport {
            let counts: OSAllocatedUnfairLock<[URL: Int]>
            let fixture: VideoHandoffFixture
            func start(request: URLRequest) -> any HLSRemoteRangeTransportStream {
                if let url = request.url { counts.withLock { $0[url, default: 0] += 1 } }
                return fixture.start(request: request)
            }
            func startParked(request: URLRequest, maximumBytes: Int) -> (any HLSRemoteRangeTransportStream)? {
                if let url = request.url { counts.withLock { $0[url, default: 0] += 1 } }
                return fixture.startParked(request: request, maximumBytes: maximumBytes)
            }
        }
        let stallFixture = VideoHandoffFixture(payload: Data(repeating: 1, count: 4096), failure: .stallHeader)
        let auth = MPVVideoOpenRangeHandoff.Authorization(
            networkGeneration: generation, reusableUntil: expiry,
            isCurrent: { true }, isSecurityOwnerCurrent: { true })
        let relay = try MPVStableVideoRangeRelay(
            scope: relayScope,
            httpHeaders: [:],
            transport: CountingStallTransport(counts: requestCounts, fixture: stallFixture),
            experimentalVideoAuthorization: auth)
        defer { relay.stop() }
        do {
            _ = try await relay.start()
            XCTFail("Expected stalled [primary, backup1] open-range trial to fail without serial re-probe")
        } catch {
            // Expected timeout failure.
        }
        let observedCounts = requestCounts.withLock { $0 }
        XCTAssertEqual(observedCounts[primary], 1, "Primary must not be re-probed after open-range trial timeout")
        XCTAssertEqual(observedCounts[backup1], 1, "SF-20: already-hedged timed-out backup must NEVER be serially re-probed")
        let snap = relay.telemetrySnapshot
        XCTAssertTrue(
            snap.hedgeTelemetry.backupTriggerReason.hasPrefix("hedgeDelay"),
            "SF-20: hedgeTelemetry must preserve real hedgeDelay trigger, got \(snap.hedgeTelemetry.backupTriggerReason)")
        XCTAssertNotEqual(snap.hedgeTelemetry.backupTriggerReason, "sequentialAfterPrimaryFailure")
        XCTAssertEqual(snap.hedgeTelemetry.backupCancelReason, "budgetExpired")
    }

    func testVideoRelayReanchorsWhenAllCandidatesRotateETagWithIdenticalTotalLength() async throws {
        let payload = makeDeterministicPayload(length: 64 * 1024)
        let cdnA = URL(string: "https://upos-sz-mirrorcos.bilivideo.com/video-etag-a.m4s?deadline=4100000000")!
        let cdnB = URL(string: "https://upos-sz-mirrorcoso1.bilivideo.com/video-etag-a.m4s?deadline=4100000000")!
        let e1 = "\"edge-etag-v1\""
        let e2 = "\"edge-etag-v2\""
        let transport = ReanchorFixtureTransport { context in
            if context.rangeHeader == "bytes=0-0", context.ifRange == nil {
                return reanchorStrict206(context, payload: payload, etag: e1)
            }
            if context.ifRange == e1 {
                return ReanchorFixtureReply(
                    statusCode: 200, totalLength: payload.count, etag: e2, chunks: [payload])
            }
            return reanchorStrict206(context, payload: payload, etag: e2)
        }
        let relay = try MPVStableVideoRangeRelay(
            scope: MPVStableVideoRangeRelayScope(
                sessionID: "etag-rotate-\(UUID().uuidString)", accountScope: "fixture-account",
                representationID: "id=80;codecs=avc1;bw=2000000",
                approvedURLs: [cdnA, cdnB], isAutomaticSelection: true),
            httpHeaders: [:], transport: transport)
        defer { relay.stop() }
        let localURL = try await relay.start()

        let first = try await rawLocalGET(localURL, range: "bytes=0-65535")
        XCTAssertEqual(first.statusCode, 206)
        XCTAssertEqual(first.body, payload)
        XCTAssertEqual(relay.telemetrySnapshot.etagReanchors, 1)
        XCTAssertEqual(relay.telemetrySnapshot.httpErrorCount, 0)

        let observationsBeforeSecondGET = transport.observations.count
        let second = try await rawLocalGET(localURL, range: "bytes=0-65535")
        XCTAssertEqual(second.statusCode, 206)
        XCTAssertEqual(second.body, payload)
        let secondGETObservations = transport.observations.dropFirst(observationsBeforeSecondGET)
        XCTAssertEqual(secondGETObservations.count, 1)
        XCTAssertEqual(secondGETObservations.first?.url, cdnA)
        XCTAssertEqual(secondGETObservations.first?.ifRange, e2)
        XCTAssertEqual(relay.telemetrySnapshot.etagReanchors, 1)
    }

    func testVideoRelayAbortsPass1OnFirstActivePrimaryETagMismatchAndJumpsDirectlyToPass2() async throws {
        let payload = makeDeterministicPayload(length: 64 * 1024)
        let cdnA = URL(string: "https://upos-sz-mirrorcos.bilivideo.com/video-dv-p2-a.m4s?deadline=4100000000")!
        let cdnB = URL(string: "https://upos-sz-mirrorcoso1.bilivideo.com/video-dv-p2-b.m4s?deadline=4100000000")!
        let cdnC = URL(string: "https://upos-sz-mirrorhw.bilivideo.com/video-dv-p2-c.m4s?deadline=4100000000")!
        let e1 = "\"dv-etag-v1\""
        let e2 = "\"dv-etag-v2\""
        let transport = ReanchorFixtureTransport { context in
            // Initial probeAnchor: cdnA fails with 503 so cdnB anchors activeStrongETag = e1.
            if context.rangeHeader == "bytes=0-0", context.ifRange == nil {
                if context.url == cdnA {
                    return ReanchorFixtureReply(statusCode: 503, totalLength: payload.count, etag: e2)
                }
                return reanchorStrict206(context, payload: payload, etag: e1)
            }
            // Subsequent GET with stale If-Range == e1: cdnB rejects with HTTP 200 mismatch.
            if context.ifRange == e1 {
                return ReanchorFixtureReply(
                    statusCode: 200, totalLength: payload.count, etag: e2, chunks: [payload])
            }
            // Pass 2 unanchored request: succeeds immediately on cdnA with new strong ETag e2.
            return reanchorStrict206(context, payload: payload, etag: e2)
        }
        let relay = try MPVStableVideoRangeRelay(
            scope: MPVStableVideoRangeRelayScope(
                sessionID: "dv-etag-pass2-\(UUID().uuidString)", accountScope: "fixture-account",
                representationID: "id=126;codecs=dvh1;bw=8000000",
                approvedURLs: [cdnA, cdnB, cdnC], isAutomaticSelection: true),
            httpHeaders: [:], transport: transport)
        defer { relay.stop() }
        let localURL = try await relay.start()

        let observationsBeforeGET = transport.observations.count
        let response = try await rawLocalGET(localURL, range: "bytes=0-65535")
        XCTAssertEqual(response.statusCode, 206)
        XCTAssertEqual(response.body, payload)

        let getObservations = Array(transport.observations.dropFirst(observationsBeforeGET))
        let pass1Attempts = getObservations.filter { $0.ifRange == e1 }
        let pass2Attempts = getObservations.filter { $0.ifRange == nil }
        XCTAssertEqual(pass1Attempts.count, 1, "Pass 1 must abort immediately after active primary ETag mismatch")
        XCTAssertEqual(pass1Attempts.first?.url, cdnC)
        XCTAssertEqual(pass2Attempts.count, 1, "Pass 2 must reanchor in one request without probing remaining Pass 1 candidates")
        XCTAssertEqual(pass2Attempts.first?.url, cdnA)

        let telemetry = relay.telemetrySnapshot
        XCTAssertEqual(telemetry.validatorRejects, 1)
        XCTAssertEqual(telemetry.resumes, 0)
        XCTAssertEqual(telemetry.etagReanchors, 1)
    }

    func testVideoRelayReanchorDoesNotPinHeadersFromALegWithoutBody() async throws {
        let payload = makeDeterministicPayload(length: 64 * 1024)
        let cdnA = URL(string: "https://upos-sz-mirrorcos.bilivideo.com/video-empty-reanchor.m4s?deadline=4100000000")!
        let cdnB = URL(string: "https://upos-sz-mirrorcoso1.bilivideo.com/video-empty-reanchor.m4s?deadline=4100000000")!
        let e1 = "\"initial\""
        let e2 = "\"headers-only\""
        let e3 = "\"verified-body\""
        let transport = ReanchorFixtureTransport { context in
            if context.rangeHeader == "bytes=0-0" {
                return reanchorStrict206(context, payload: payload, etag: e1)
            }
            if let ifRange = context.ifRange, ifRange != e3 {
                return ReanchorFixtureReply(statusCode: 200, totalLength: payload.count, etag: e3)
            }
            if context.url == cdnA {
                return ReanchorFixtureReply(
                    statusCode: 206, totalLength: payload.count, etag: e2,
                    terminalError: URLError(.networkConnectionLost))
            }
            return reanchorStrict206(context, payload: payload, etag: e3)
        }
        let relay = try MPVStableVideoRangeRelay(
            scope: MPVStableVideoRangeRelayScope(
                sessionID: "etag-empty-reanchor-\(UUID().uuidString)", accountScope: "fixture-account",
                representationID: "id=80;codecs=avc1;bw=2000000",
                approvedURLs: [cdnA, cdnB], isAutomaticSelection: true),
            httpHeaders: [:], transport: transport)
        defer { relay.stop() }
        let localURL = try await relay.start()
        let first = try await rawLocalGET(localURL, range: "bytes=0-65535")
        XCTAssertEqual(first.statusCode, 206)
        XCTAssertEqual(first.body, payload)
        XCTAssertEqual(transport.observations.last?.url, cdnB)
        XCTAssertNil(transport.observations.last?.ifRange)
        XCTAssertEqual(relay.telemetrySnapshot.etagReanchors, 1)
        XCTAssertEqual(relay.telemetrySnapshot.httpErrorCount, 0)

        let second = try await rawLocalGET(localURL, range: "bytes=0-65535")
        XCTAssertEqual(second.statusCode, 206)
        XCTAssertEqual(second.body, payload)
        XCTAssertEqual(transport.observations.last?.ifRange, e3)
    }

    func testVideoRelayRecoversAfterMidStreamAbortBlacklistExhaustsAllCandidates() async throws {
        let payload = makeDeterministicPayload(length: 64 * 1024)
        let cdnA = URL(string: "https://upos-sz-mirrorcos.bilivideo.com/video-abort-a.m4s?deadline=4100000000")!
        let cdnB = URL(string: "https://upos-sz-mirrorcoso1.bilivideo.com/video-abort-a.m4s?deadline=4100000000")!
        let e1 = "\"edge-etag-v1\""
        let e2 = "\"edge-etag-v2\""
        let phase = OSAllocatedUnfairLock(initialState: 0)
        let transport = ReanchorFixtureTransport { context in
            if context.rangeHeader == "bytes=0-0", context.ifRange == nil {
                return reanchorStrict206(context, payload: payload, etag: e1)
            }
            if phase.withLock({ $0 }) == 0, context.url == cdnA, context.urlAttempt == 1 {
                return reanchorPartial206(
                    context, payload: payload, etag: e1, prefixLength: 32 * 1024,
                    terminalError: URLError(.timedOut))
            }
            if phase.withLock({ $0 }) == 1, context.url == cdnA {
                return ReanchorFixtureReply(statusCode: 503, totalLength: nil)
            }
            if context.ifRange == e1 {
                return ReanchorFixtureReply(
                    statusCode: 200, totalLength: payload.count, etag: e2, chunks: [payload])
            }
            return reanchorStrict206(context, payload: payload, etag: e2)
        }
        let relay = try MPVStableVideoRangeRelay(
            scope: MPVStableVideoRangeRelayScope(
                sessionID: "etag-abort-\(UUID().uuidString)", accountScope: "fixture-account",
                representationID: "id=80;codecs=avc1;bw=2000000",
                approvedURLs: [cdnA, cdnB], isAutomaticSelection: true),
            httpHeaders: [:], transport: transport)
        defer { relay.stop() }
        let localURL = try await relay.start()

        let aborted = try await rawLocalGET(localURL, range: "bytes=0-65535")
        XCTAssertEqual(aborted.statusCode, 206)
        XCTAssertEqual(aborted.body, Data(payload.prefix(32 * 1024)))
        XCTAssertEqual(relay.telemetrySnapshot.streamAbortCount, 1)

        let recovered = try await rawLocalGET(localURL, range: "bytes=0-65535")
        XCTAssertEqual(recovered.statusCode, 206)
        XCTAssertEqual(recovered.body, payload)
        XCTAssertEqual(relay.telemetrySnapshot.etagReanchors, 1)

        phase.withLock { $0 = 1 }
        let observationsBeforeThirdGET = transport.observations.count
        let fallback = try await rawLocalGET(localURL, range: "bytes=0-65535")
        XCTAssertEqual(fallback.statusCode, 206)
        XCTAssertEqual(fallback.body, payload)
        let thirdGETObservations = transport.observations.dropFirst(observationsBeforeThirdGET)
        XCTAssertEqual(thirdGETObservations.map(\.url), [cdnA, cdnB])
        XCTAssertEqual(thirdGETObservations.last?.ifRange, e2)
        XCTAssertEqual(relay.telemetrySnapshot.etagReanchors, 1)
    }

    func testVideoRelayFallsBackToETagDivergentMirrorOnPrimaryTransientFailure() async throws {
        let payload = makeDeterministicPayload(length: 64 * 1024)
        let cdnA = URL(string: "https://upos-sz-mirrorcos.bilivideo.com/video-fallback-a.m4s?deadline=4100000000")!
        let cdnB = URL(string: "https://upos-sz-mirrorcoso1.bilivideo.com/video-fallback-a.m4s?deadline=4100000000")!
        let e1 = "\"edge-etag-v1\""
        let e2 = "\"edge-etag-v2\""
        let phase = OSAllocatedUnfairLock(initialState: 0)
        let transport = ReanchorFixtureTransport { context in
            if context.rangeHeader == "bytes=0-0", context.ifRange == nil {
                return reanchorStrict206(context, payload: payload, etag: e1)
            }
            if phase.withLock({ $0 }) == 0 {
                if context.url == cdnA, context.urlAttempt == 1 {
                    return reanchorPartial206(
                        context, payload: payload, etag: e1, prefixLength: 32 * 1024,
                        terminalError: URLError(.timedOut))
                }
                if context.url == cdnA, context.urlAttempt == 2 {
                    return reanchorPartial206(
                        context, payload: payload, etag: e1, prefixLength: 1024,
                        terminalError: URLError(.timedOut))
                }
            } else if context.url == cdnA {
                return ReanchorFixtureReply(statusCode: 503, totalLength: nil)
            }
            if context.ifRange == e1 {
                return ReanchorFixtureReply(
                    statusCode: 200, totalLength: payload.count, etag: e2, chunks: [payload])
            }
            return reanchorStrict206(context, payload: payload, etag: e2)
        }
        let relay = try MPVStableVideoRangeRelay(
            scope: MPVStableVideoRangeRelayScope(
                sessionID: "etag-fallback-\(UUID().uuidString)", accountScope: "fixture-account",
                representationID: "id=80;codecs=avc1;bw=2000000",
                approvedURLs: [cdnA, cdnB], isAutomaticSelection: true),
            httpHeaders: [:], transport: transport)
        defer { relay.stop() }
        let localURL = try await relay.start()

        let setup = try await rawLocalGET(localURL, range: "bytes=0-65535")
        XCTAssertEqual(setup.statusCode, 206)
        XCTAssertEqual(relay.telemetrySnapshot.streamAbortCount, 1)

        phase.withLock { $0 = 1 }
        let observationsBeforeGET = transport.observations.count
        let recovered = try await rawLocalGET(localURL, range: "bytes=0-65535")
        XCTAssertEqual(recovered.statusCode, 206)
        XCTAssertEqual(recovered.body, payload)
        let getObservations = transport.observations.dropFirst(observationsBeforeGET)
        XCTAssertEqual(getObservations.map(\.url), [cdnA, cdnB])
        XCTAssertEqual(getObservations.first?.ifRange, e1)
        XCTAssertNil(getObservations.last?.ifRange)
        XCTAssertEqual(relay.telemetrySnapshot.etagReanchors, 1)
    }

    func testVideoRelayReanchorsToAbsentETagStrict206WhileForbiddingUnsafeMidStreamSplice() async throws {
        let payload = makeDeterministicPayload(length: 64 * 1024)
        let cdnA = URL(string: "https://upos-sz-mirrorcos.bilivideo.com/video-no-etag-a.m4s?deadline=4100000000")!
        let cdnB = URL(string: "https://upos-sz-mirrorcoso1.bilivideo.com/video-no-etag-a.m4s?deadline=4100000000")!
        let e1 = "\"edge-etag-v1\""
        let phase = OSAllocatedUnfairLock(initialState: 0)
        let transport = ReanchorFixtureTransport { context in
            if context.rangeHeader == "bytes=0-0", context.ifRange == nil {
                return reanchorStrict206(context, payload: payload, etag: e1)
            }
            if phase.withLock({ $0 }) == 1, context.url == cdnA {
                return reanchorPartial206(
                    context, payload: payload, etag: nil, prefixLength: 32 * 1024,
                    terminalError: URLError(.networkConnectionLost))
            }
            return reanchorStrict206(context, payload: payload, etag: nil)
        }
        let relay = try MPVStableVideoRangeRelay(
            scope: MPVStableVideoRangeRelayScope(
                sessionID: "etag-absent-\(UUID().uuidString)", accountScope: "fixture-account",
                representationID: "id=80;codecs=avc1;bw=2000000",
                approvedURLs: [cdnA, cdnB], isAutomaticSelection: true),
            httpHeaders: [:], transport: transport)
        defer { relay.stop() }
        let localURL = try await relay.start()

        let freshGET = try await rawLocalGET(localURL, range: "bytes=0-65535")
        XCTAssertEqual(freshGET.statusCode, 206)
        XCTAssertEqual(freshGET.body, payload)
        XCTAssertEqual(relay.telemetrySnapshot.etagReanchors, 1)

        phase.withLock { $0 = 1 }
        let observationsBeforeDrop = transport.observations.count
        let dropped = try await rawLocalGET(localURL, range: "bytes=0-65535")
        XCTAssertEqual(dropped.statusCode, 206)
        XCTAssertEqual(dropped.body, Data(payload.prefix(32 * 1024)))
        XCTAssertLessThan(dropped.body.count, payload.count)
        let dropObservations = transport.observations.dropFirst(observationsBeforeDrop)
        XCTAssertEqual(dropObservations.count, 1)
        XCTAssertEqual(dropObservations.first?.url, cdnA)
        XCTAssertNil(dropObservations.first?.ifRange)
        XCTAssertEqual(relay.telemetrySnapshot.etagReanchors, 1)
    }

    func testVideoRelayReturns409ConflictWhenAllCandidatesFailStructuralIdentityWithoutIfRange() async throws {
        for failure in ["totalLength", "status200", "gzip"] {
            let payload = makeDeterministicPayload(length: 64 * 1024)
            let cdnA = URL(string: "https://upos-sz-mirrorcos.bilivideo.com/video-structural-a.m4s?deadline=4100000000")!
            let cdnB = URL(string: "https://upos-sz-mirrorcoso1.bilivideo.com/video-structural-a.m4s?deadline=4100000000")!
            let e1 = "\"edge-etag-v1\""
            let transport = ReanchorFixtureTransport { context in
                if context.rangeHeader == "bytes=0-0", context.ifRange == nil {
                    return reanchorStrict206(context, payload: payload, etag: e1)
                }
                switch failure {
                case "totalLength":
                    return reanchorStrict206(
                        context, payload: payload, etag: nil, totalLength: payload.count + 1)
                case "status200":
                    return ReanchorFixtureReply(
                        statusCode: 200, totalLength: payload.count, chunks: [payload])
                default:
                    return reanchorStrict206(
                        context, payload: payload, etag: nil, contentEncoding: "gzip")
                }
            }
            do {
                let relay = try MPVStableVideoRangeRelay(
                    scope: MPVStableVideoRangeRelayScope(
                        sessionID: "etag-structural-\(failure)-\(UUID().uuidString)",
                        accountScope: "fixture-account",
                        representationID: "id=80;codecs=avc1;bw=2000000",
                        approvedURLs: [cdnA, cdnB], isAutomaticSelection: true),
                    httpHeaders: [:], transport: transport)
                defer { relay.stop() }
                let localURL = try await relay.start()

                let first = try await rawLocalGET(localURL, range: "bytes=0-65535")
                XCTAssertEqual(first.statusCode, 409, "structural failure \(failure) must return 409")
                let observationsAfterFirst = transport.observations.count
                let second = try await rawLocalGET(localURL, range: "bytes=0-65535")
                XCTAssertEqual(second.statusCode, 409, "cached structural failure \(failure) must stay 409")
                XCTAssertEqual(
                    transport.observations.count, observationsAfterFirst,
                    "second GET for \(failure) must not probe upstream again")
                XCTAssertEqual(relay.telemetrySnapshot.etagReanchors, 0)
                XCTAssertEqual(relay.telemetrySnapshot.httpErrorCount, 2)
            }
        }
    }

    func testSingleOpenAudioAdmitsPermittedPartnerRedirectAndResumesPostAcceptance() async throws {
        let url=URL(string:"https://upos-sz-mirrorhw.bilivideo.com/audio.m4s?deadline=4100000000")!
        let partnerURL=URL(string:"https://edge-01.yirujs.com/audio.m4s?deadline=4100000000")!
        let evilURL=URL(string:"https://evil.example/audio.m4s?deadline=4100000000")!
        let generation=await settledNetworkGeneration(),expiry=Date(timeIntervalSince1970:4100000000)
        let (owner,videoScope)=try audioOpenRangeOwner(generation:generation,expiry:expiry,source:url)
        let payload=Data(repeating:77,count:8192)
        let auth=MPVVideoOpenRangeHandoff.Authorization(networkGeneration:generation,reusableUntil:expiry,
            isCurrent:{true},isSecurityOwnerCurrent:{true})

        // Permitted partner redirect (observedNoRedirects == false) succeeds for single-open audio.
        let partnerFixture=VideoHandoffFixture(payload:payload,observedNoRedirects:false,customResponderURL:partnerURL)
        let partnerSlot=MPVVideoOpenRangeHandoff.AudioInitializationSlot(owner:owner,source:url)
        let prepared=await MPVVideoOpenRangeHandoff.prepareAudioInitialization(slot:partnerSlot,videoScope:videoScope,
            requiredBytes:1024,headers:[:],base:partnerFixture,authorization:auth,deadlineAt:CACurrentMediaTime()+1,enabled:true)
        guard case .ready(let proof)=prepared else{return XCTFail("expected permitted partner redirect to succeed")}
        let lease=try XCTUnwrap(proof.take(currentOwner:owner,deferredWinner:url,receipt:.init(admitted:[url])))

        // Unapproved external redirect (observedNoRedirects == false) is still rejected as foreignResponderURL.
        let evilFixture=VideoHandoffFixture(payload:payload,observedNoRedirects:false,customResponderURL:evilURL)
        let evilSlot=MPVVideoOpenRangeHandoff.AudioInitializationSlot(owner:owner,source:url)
        let evilRes=await MPVVideoOpenRangeHandoff.prepareAudioInitialization(slot:evilSlot,videoScope:videoScope,
            requiredBytes:1024,headers:[:],base:evilFixture,authorization:auth,deadlineAt:CACurrentMediaTime()+1,enabled:true)
        guard case .spentUnconfirmed(let evilReason)=evilRes else{return XCTFail("expected foreignResponderURL for unapproved host")}
        XCTAssertEqual(evilReason,"foreignResponderURL")

        // Post-acceptance mid-stream resume: leg 1 consumes parked lease, leg 2 opens cold range via base across permitted redirect.
        let consumed=OSAllocatedUnfairLock(initialState:false)
        let transport=MPVOpenAudioRequestTransport(lease:lease,base:partnerFixture,initial:true,
            ownsRequest:{true},permitsNewRequest:{true},
            usesInitialLease:{consumed.withLock{v in guard !v else{return false};v=true;return true}},
            allowPermittedRedirects:true)
        let req1=HLSRemoteRangeStreamer.makeRangeRequest(url:url,range:.init(start:0,endInclusive:8191),
            headers:[:],ifRangeStrongETag:"\"video-proof\"",forceIdentityEncoding:true,
            requestTimeoutInterval:MPVStableVideoRangeRelayPolicy.transportSafetyTimeoutSeconds)
        let resp1=try await transport.start(request:req1).response() as? HTTPURLResponse
        XCTAssertEqual(resp1?.url,partnerURL)
        let req2=HLSRemoteRangeStreamer.makeRangeRequest(url:url,range:.init(start:4096,endInclusive:8191),
            headers:[:],ifRangeStrongETag:"\"video-proof\"",forceIdentityEncoding:true,
            requestTimeoutInterval:MPVStableVideoRangeRelayPolicy.transportSafetyTimeoutSeconds)
        let resp2=try await transport.start(request:req2).response() as? HTTPURLResponse
        XCTAssertEqual(resp2?.url,partnerURL)
        XCTAssertEqual(partnerFixture.ranges,["bytes=0-","bytes=4096-8191"])

        // Dynamic stall timeout relaxes cleanly once accepted so 0.55s mid-playback pause does not abort at 0.40s.
        let accepted=OSAllocatedUnfairLock(initialState:false)
        let slowFixture=VideoHandoffFixture(payload:payload,beforeTailRead:{
            accepted.withLock{$0=true}
            Thread.sleep(forTimeInterval:0.55)
        })
        let sink=RecordingRangeSink()
        let dynamicStall:@Sendable ()->TimeInterval={accepted.withLock{$0} ? 1.6 : 0.40}
        let expectedBytes:Int64=Int64(payload.count)
        let dynamicPolicy=HLSRemoteIdentityPolicy(expectedTotalLength:expectedBytes,expectedStrongETag:"\"video-proof\"",
            maxResumes:0,stallTimeoutSeconds:0.40,
            dynamicStallTimeoutSeconds:dynamicStall,
            requestTimeoutSeconds:MPVStableVideoRangeRelayPolicy.transportSafetyTimeoutSeconds)
        let streamResult=try await HLSRemoteRangeStreamer.streamResilient(range:.init(start:0,endInclusive:expectedBytes-1),
            from:url,headers:[:],responseHeader:Data("H".utf8),sink:sink,cacheLimit:0,
            transport:slowFixture,stallCheckIntervalNanoseconds:50_000_000,identityPolicy:dynamicPolicy)
        XCTAssertEqual(streamResult.bytesReceived,payload.count)

        // Single-source post-acceptance transient resume survives a network generation tick and connection loss.
        final class SplitEpochFixture: HLSRemoteRangeTransport, @unchecked Sendable {
            let payload: Data
            let epoch: OSAllocatedUnfairLock<UInt64>
            let calls = OSAllocatedUnfairLock(initialState: 0)
            init(payload: Data, epoch: OSAllocatedUnfairLock<UInt64>) { self.payload = payload; self.epoch = epoch }
            private struct Leg: HLSRemoteRangeTransportStream {
                let header: HTTPURLResponse
                let chunks: AsyncThrowingStream<Data, Error>
                func response() async throws -> URLResponse { header }
                func cancel() {}
            }
            func start(request: URLRequest) -> any HLSRemoteRangeTransportStream {
                let call = calls.withLock { v in v += 1; return v }
                let reqRange = HTTPByteRange(httpHeaderValue: request.value(forHTTPHeaderField: "Range")) ?? .init(start: 0, endInclusive: Int64(payload.count - 1))
                let resp = HTTPURLResponse(url: request.url!, statusCode: 206, httpVersion: "HTTP/1.1", headerFields: [
                    "Content-Range": "bytes \(reqRange.start)-\(reqRange.endInclusive)/\(payload.count)",
                    "ETag": "\"video-proof\"",
                ])!
                let body = payload
                let ep = epoch
                let stream = AsyncThrowingStream<Data, Error> { cont in
                    if call == 1 {
                        let firstHalf = Int(reqRange.start)..<min(Int(reqRange.start) + 2048, body.count)
                        cont.yield(Data(body[firstHalf]))
                        ep.withLock { $0 += 1 }
                        cont.finish(throwing: URLError(.networkConnectionLost))
                    } else {
                        let rest = Int(reqRange.start)..<Int(reqRange.endInclusive + 1)
                        cont.yield(Data(body[rest]))
                        cont.finish()
                    }
                }
                return Leg(header: resp, chunks: stream)
            }
        }
        let netEpoch = OSAllocatedUnfairLock<UInt64>(initialState: 1)
        let splitFixture = SplitEpochFixture(payload: payload, epoch: netEpoch)
        let resumeSink = RecordingRangeSink()
        let singleResumePolicy = HLSRemoteIdentityPolicy(
            expectedTotalLength: expectedBytes,
            expectedStrongETag: "\"video-proof\"",
            maxResumes: 3,
            stallTimeoutSeconds: 1.6,
            allowSingleSourceTransientResume: true,
            requestTimeoutSeconds: MPVStableVideoRangeRelayPolicy.transportSafetyTimeoutSeconds,
            currentNetworkGeneration: { netEpoch.withLock { $0 } })
        let resumedResult = try await HLSRemoteRangeStreamer.streamResilient(
            range: .init(start: 0, endInclusive: expectedBytes - 1),
            from: url, headers: [:], responseHeader: Data("H".utf8), sink: resumeSink, cacheLimit: 0,
            transport: splitFixture, identityPolicy: singleResumePolicy)
        XCTAssertEqual(resumedResult.bytesReceived, payload.count)
        XCTAssertEqual(resumedResult.resumedCount, 1)
        XCTAssertEqual(splitFixture.calls.withLock { $0 }, 2)

        // Single-source post-acceptance transient error BEFORE first byte (e.g. seek right across network switch)
        // also retries within the resume budget.
        final class PreFirstByteDropFixture: HLSRemoteRangeTransport, @unchecked Sendable {
            let payload: Data
            let calls = OSAllocatedUnfairLock(initialState: 0)
            init(payload: Data) { self.payload = payload }
            private struct Leg: HLSRemoteRangeTransportStream {
                let failBeforeResponse: Bool
                let header: HTTPURLResponse
                let chunks: AsyncThrowingStream<Data, Error>
                func response() async throws -> URLResponse {
                    if failBeforeResponse { throw URLError(.networkConnectionLost) }
                    return header
                }
                func cancel() {}
            }
            func start(request: URLRequest) -> any HLSRemoteRangeTransportStream {
                let call = calls.withLock { v in v += 1; return v }
                let reqRange = HTTPByteRange(httpHeaderValue: request.value(forHTTPHeaderField: "Range")) ?? .init(start: 0, endInclusive: Int64(payload.count - 1))
                let resp = HTTPURLResponse(url: request.url!, statusCode: 206, httpVersion: "HTTP/1.1", headerFields: [
                    "Content-Range": "bytes \(reqRange.start)-\(reqRange.endInclusive)/\(payload.count)",
                    "ETag": "\"video-proof\"",
                ])!
                let body = payload
                let stream = AsyncThrowingStream<Data, Error> { cont in
                    let slice = Int(reqRange.start)..<Int(reqRange.endInclusive + 1)
                    cont.yield(Data(body[slice]))
                    cont.finish()
                }
                return Leg(failBeforeResponse: call == 1, header: resp, chunks: stream)
            }
        }
        let preDropFixture = PreFirstByteDropFixture(payload: payload)
        let preDropSink = RecordingRangeSink()
        let preDropResult = try await HLSRemoteRangeStreamer.streamResilient(
            range: .init(start: 0, endInclusive: expectedBytes - 1),
            from: url, headers: [:], responseHeader: Data("H".utf8), sink: preDropSink, cacheLimit: 0,
            transport: preDropFixture, identityPolicy: singleResumePolicy)
        XCTAssertEqual(preDropResult.bytesReceived, payload.count)
        XCTAssertEqual(preDropResult.resumedCount, 1)
        XCTAssertEqual(preDropFixture.calls.withLock { $0 }, 2)

        // Mid-stream drop followed by a pre-first-byte retry failure must still consume a 2nd resume within budget.
        final class DoubleDropFixture: HLSRemoteRangeTransport, @unchecked Sendable {
            let payload: Data
            let calls = OSAllocatedUnfairLock(initialState: 0)
            init(payload: Data) { self.payload = payload }
            private struct Leg: HLSRemoteRangeTransportStream {
                let failBeforeResponse: Bool
                let header: HTTPURLResponse
                let chunks: AsyncThrowingStream<Data, Error>
                func response() async throws -> URLResponse {
                    if failBeforeResponse { throw URLError(.timedOut) }
                    return header
                }
                func cancel() {}
            }
            func start(request: URLRequest) -> any HLSRemoteRangeTransportStream {
                let call = calls.withLock { v in v += 1; return v }
                let reqRange = HTTPByteRange(httpHeaderValue: request.value(forHTTPHeaderField: "Range")) ?? .init(start: 0, endInclusive: Int64(payload.count - 1))
                let resp = HTTPURLResponse(url: request.url!, statusCode: 206, httpVersion: "HTTP/1.1", headerFields: [
                    "Content-Range": "bytes \(reqRange.start)-\(reqRange.endInclusive)/\(payload.count)",
                    "ETag": "\"video-proof\"",
                ])!
                let body = payload
                let stream = AsyncThrowingStream<Data, Error> { cont in
                    if call == 1 {
                        let firstHalf = Int(reqRange.start)..<min(Int(reqRange.start) + 2048, body.count)
                        cont.yield(Data(body[firstHalf]))
                        cont.finish(throwing: URLError(.networkConnectionLost))
                    } else {
                        let rest = Int(reqRange.start)..<Int(reqRange.endInclusive + 1)
                        cont.yield(Data(body[rest]))
                        cont.finish()
                    }
                }
                return Leg(failBeforeResponse: call == 2, header: resp, chunks: stream)
            }
        }
        let doubleDropFixture = DoubleDropFixture(payload: payload)
        let doubleDropSink = RecordingRangeSink()
        let doubleDropResult = try await HLSRemoteRangeStreamer.streamResilient(
            range: .init(start: 0, endInclusive: expectedBytes - 1),
            from: url, headers: [:], responseHeader: Data("H".utf8), sink: doubleDropSink, cacheLimit: 0,
            transport: doubleDropFixture, identityPolicy: singleResumePolicy)
        XCTAssertEqual(doubleDropResult.bytesReceived, payload.count)
        XCTAssertEqual(doubleDropResult.resumedCount, 2)
        XCTAssertEqual(doubleDropFixture.calls.withLock { $0 }, 3)

        // Range validator must reject HTTP 200 when Content-Length does not match the requested range length.
        let oversized200 = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
            "Content-Length": "1048576",
        ])!
        XCTAssertThrowsError(try HLSRemoteRangeResponseValidator.validate(oversized200, requestedRange: .init(start: 0, endInclusive: 1023), url: url))
    }
    #endif

    func testDuplicateAcceptQualityDoesNotCrashPlayVariantsOrMerge() throws {
        let json = """
        {
          "quality": 80,
          "accept_quality": [80, 80, 64],
          "accept_description": ["1080P 高清", "1080P 重复", "720P 高清"],
          "dash": {
            "video": [{
              "id": 80,
              "baseUrl": "https://upos-sz-mirrorhw.bilivideo.com/v.m4s",
              "bandwidth": 2000000,
              "codecs": "avc1.640028",
              "codecid": 7,
              "width": 1920,
              "height": 1080
            }],
            "audio": [{
              "id": 30280,
              "baseUrl": "https://upos-sz-mirrorhw.bilivideo.com/a.m4s",
              "bandwidth": 128000,
              "codecs": "mp4a.40.2"
            }]
          }
        }
        """
        let data = try JSONDecoder().decode(PlayURLData.self, from: Data(json.utf8))
        let variants = data.playVariants(cdnPreference: .automatic)
        XCTAssertEqual(variants.first(where: { $0.quality == 80 })?.title, "1080P 高清")
        let merged = data.mergingPlayableStreams(from: data)
        XCTAssertEqual(merged.acceptQuality, [80, 64])
        XCTAssertEqual(merged.acceptDescription, ["1080P 高清", "720P 高清"])
    }

    func testVideoRedirectHostAvoidanceDemotesHostOnFirst302AndExpiresByTTL() {
        MPVVideoRedirectHostAvoidance.shared.reset()
        defer { MPVVideoRedirectHostAvoidance.shared.reset() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let scope = PlaybackCDNRouteHealthScope(networkClass: "wifi", protocolFamily: "automatic", networkGeneration: 42)
        let badMirror = URL(string: "https://upos-sz-mirroraliov.bilivideo.com/v6-test.m4s")!
        let goodMirror = URL(string: "https://upos-sz-mirrorhw.bilivideo.com/v6-test.m4s")!

        let before = MPVDeclaredAutoRoutePlan.resolve(
            primary: badMirror, backups: [goodMirror], scope: scope,
            healthSummary: { host, _ in .empty(host: host) }, excludeBiliMCDN: true, now: now)
        XCTAssertEqual(before.primaryURL, badMirror)

        MPVVideoRedirectHostAvoidance.shared.markAvoided(host: badMirror.host, scope: scope, ttl: 180, now: now)
        let demoted = MPVDeclaredAutoRoutePlan.resolve(
            primary: badMirror, backups: [goodMirror], scope: scope,
            healthSummary: { host, _ in .empty(host: host) }, excludeBiliMCDN: true, now: now.addingTimeInterval(30))
        XCTAssertEqual(demoted.primaryURL, goodMirror)
        XCTAssertEqual(demoted.orderedURLs, [goodMirror, badMirror])

        // Even when a stale CDN speed hint matches the redirect-demoted host,
        // hintPreference must never re-promote the avoided 302 host back to ordered[0].
        let hinted = MPVDeclaredAutoRoutePlan.resolve(
            primary: badMirror, backups: [goodMirror],
            hint: .init(preference: .aliov, isFresh: true, ageSeconds: 10, isVerifiedRealURL: true),
            scope: scope,
            healthSummary: { host, _ in .empty(host: host) }, excludeBiliMCDN: true, now: now.addingTimeInterval(30))
        XCTAssertEqual(hinted.primaryURL, goodMirror)
        XCTAssertEqual(hinted.orderedURLs, [goodMirror, badMirror])

        let expired = MPVDeclaredAutoRoutePlan.resolve(
            primary: badMirror, backups: [goodMirror], scope: scope,
            healthSummary: { host, _ in .empty(host: host) }, excludeBiliMCDN: true, now: now.addingTimeInterval(181))
        XCTAssertEqual(expired.primaryURL, badMirror)

        let nextGen = PlaybackCDNRouteHealthScope(networkClass: "wifi", protocolFamily: "automatic", networkGeneration: 43)
        let rotated = MPVDeclaredAutoRoutePlan.resolve(
            primary: badMirror, backups: [goodMirror], scope: nextGen,
            healthSummary: { host, _ in .empty(host: host) }, excludeBiliMCDN: true, now: now.addingTimeInterval(10))
        XCTAssertEqual(rotated.primaryURL, badMirror)
    }

    func testV6HandoffBufferCapsAndOpenAudioLeaseTTL() {
        XCTAssertEqual(MPVVideoOpenRangeHandoff.maximumInitialBytes, 1024 * 1024)
        XCTAssertEqual(HLSAudioTailHandoffExperiment.maximumParkedBytes, 512 * 1024)
    }

    func testStreamHandlerPreservesImmutableObservedNoRedirectsAfterCompletion() {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let url = URL(string: "https://upos-sz-mirrorhw.bilivideo.com/v7-test.m4s")!
        let task1 = session.dataTask(with: url)
        let handler1 = HLSRemoteRangeStreamHandler(task: task1)
        XCTAssertNil(handler1.observedNoRedirects)
        handler1.recordObservedNoRedirects(true)
        handler1.recordObservedNoRedirects(false)
        XCTAssertEqual(handler1.observedNoRedirects, true)

        let task2 = session.dataTask(with: url)
        let handler2 = HLSRemoteRangeStreamHandler(task: task2)
        handler2.recordObservedNoRedirects(false)
        handler2.recordObservedNoRedirects(true)
        XCTAssertEqual(handler2.observedNoRedirects, false)
    }

    func testVideoHandoffRequiresAffirmativeNoRedirectReceiptAndCurrentOfferOwner() async {
        let url=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/video.m4s?opaque=fixture")!
        let generation=await settledNetworkGeneration()
        let auth=MPVVideoOpenRangeHandoff.Authorization(networkGeneration:generation,reusableUntil:.distantFuture,isCurrent:{true})
        // Untracked transport (observedNoRedirects == nil) is always rejected.
        let untracked=VideoHandoffFixture(payload:Data(repeating:1,count:8192),observedNoRedirects:nil)
        let untrackedLease=await MPVVideoOpenRangeHandoff.prepare(url:url,headers:[:],base:untracked,authorization:auth,deadlineAt:CACurrentMediaTime()+1)
        XCTAssertNil(untrackedLease);XCTAssertEqual(untracked.ranges,["bytes=0-"]);XCTAssertEqual(untracked.cancels,1)
        // Redirected response to an unapproved host is rejected even when delegate tracked redirects.
        let evilRedirect=VideoHandoffFixture(payload:Data(repeating:1,count:8192),observedNoRedirects:false,
            customResponderURL:URL(string:"https://unapproved.invalid/video.m4s")!)
        let evilLease=await MPVVideoOpenRangeHandoff.prepare(url:url,headers:[:],base:evilRedirect,authorization:auth,deadlineAt:CACurrentMediaTime()+1)
        XCTAssertNil(evilLease);XCTAssertEqual(evilRedirect.ranges,["bytes=0-"]);XCTAssertEqual(evilRedirect.cancels,1)
        // Redirected response to a policy-approved Bilibili edge partner is admitted cleanly.
        let partnerRedirect=VideoHandoffFixture(payload:Data(repeating:1,count:8192),observedNoRedirects:false,
            customResponderURL:URL(string:"https://edge-01.yirujs.com/video.m4s?opaque=fixture")!)
        let partnerLease=await MPVVideoOpenRangeHandoff.prepare(url:url,headers:[:],base:partnerRedirect,authorization:auth,deadlineAt:CACurrentMediaTime()+1)
        XCTAssertNotNil(partnerLease);partnerLease?.cancelUnused()
        let offered=OSAllocatedUnfairLock(initialState:true)
        let fixture=VideoHandoffFixture(payload:Data(repeating:1,count:8192),beforeResponse:{offered.withLock{$0=false}})
        var lateAuth=MPVVideoOpenRangeHandoff.Authorization(networkGeneration:generation,reusableUntil:.distantFuture,isCurrent:{true})
        lateAuth.canOffer={offered.withLock{$0}}
        let late=await MPVVideoOpenRangeHandoff.prepare(url:url,headers:[:],base:fixture,authorization:lateAuth,deadlineAt:CACurrentMediaTime()+1)
        XCTAssertNil(late);XCTAssertEqual(fixture.ranges,["bytes=0-"]);XCTAssertEqual(fixture.cancels,1)
    }

    func testVideoTrialFailureRequiresAffirmativeDirectOriginReceipt() async {
        let url=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/video.m4s?opaque=fixture")!
        let generation=await settledNetworkGeneration()
        let auth=MPVVideoOpenRangeHandoff.Authorization(networkGeneration:generation,reusableUntil:.distantFuture,isCurrent:{true})
        for provenance in [Optional(true),Optional(false),nil] {
            for failure in [VideoHandoffFixture.Failure.forbidden,.unavailable,.negativeStatus,.transportError] {
                let fixture=VideoHandoffFixture(payload:Data(repeating:1,count:8192),failure:failure,observedNoRedirects:provenance)
                let count=OSAllocatedUnfairLock(initialState:0)
                let redirects=OSAllocatedUnfairLock(initialState:0)
                let lease=await MPVVideoOpenRangeHandoff.prepare(url:url,headers:[:],base:fixture,authorization:auth,
                    deadlineAt:CACurrentMediaTime()+1,onDisallowedRedirect:{_ in redirects.withLock{$0+=1}},
                    onFailure:{_,_ in count.withLock{$0+=1}})
                XCTAssertNil(lease);XCTAssertEqual(count.withLock{$0},provenance==true ? 1:0)
                XCTAssertEqual(redirects.withLock{$0},provenance==true && failure == .negativeStatus ? 1:0)
                XCTAssertEqual(fixture.ranges,["bytes=0-"]);XCTAssertEqual(fixture.cancels,1)
            }
        }
    }

    func testVideoClaimRevokedBeforeReleaseCannotDeliverOrStartAnotherLeg() async throws {
        let url=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/video.m4s?opaque=fixture")!
        let generation=await settledNetworkGeneration()
        let request=HLSRemoteRangeStreamer.makeRangeRequest(url:url,range:.init(start:0,endInclusive:8191),headers:[:],
            ifRangeStrongETag:"\"video-proof\"",forceIdentityEncoding:true,requestTimeoutInterval:MPVStableVideoRangeRelayPolicy.transportSafetyTimeoutSeconds)
        for retireClaim in [false,true] {
            let owner=OSAllocatedUnfairLock(initialState:true),claim=OSAllocatedUnfairLock(initialState:true)
            var auth=MPVVideoOpenRangeHandoff.Authorization(networkGeneration:generation,reusableUntil:.distantFuture,isCurrent:{owner.withLock{$0}})
            auth.claim={if retireClaim{claim.withLock{$0=false}}else{owner.withLock{$0=false}};return true}
            auth.claimIsCurrent={claim.withLock{$0}}
            let fixture=VideoHandoffFixture(payload:Data(repeating:1,count:8192))
            let prepared=await MPVVideoOpenRangeHandoff.prepare(url:url,headers:[:],base:fixture,authorization:auth,deadlineAt:CACurrentMediaTime()+1)
            let lease=try XCTUnwrap(prepared)
            let stream=lease.start(request:request)
            do {_ = try await stream.response();XCTFail("retired claim cannot expose response")}catch{XCTAssertTrue(error is CancellationError)}
            XCTAssertFalse(lease.didClaim);XCTAssertEqual(fixture.ranges,["bytes=0-"]);XCTAssertEqual(fixture.cancels,1)
        }
    }

    func testVideoClaimCrossingOnlyLeaseDeadlineFallsBackToCurrentExactRequest() async throws {
        let url=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/video.m4s?opaque=fixture")!
        let generation=await settledNetworkGeneration()
        let request=HLSRemoteRangeStreamer.makeRangeRequest(url:url,range:.init(start:0,endInclusive:8191),headers:[:],
            ifRangeStrongETag:"\"video-proof\"",forceIdentityEncoding:true,requestTimeoutInterval:MPVStableVideoRangeRelayPolicy.transportSafetyTimeoutSeconds)
        for crossingAtRelease in [false,true] {
            let clock=OSAllocatedUnfairLock(initialState:10.0)
            var auth=MPVVideoOpenRangeHandoff.Authorization(networkGeneration:generation,reusableUntil:.distantFuture,isCurrent:{true})
            auth.leaseClock={clock.withLock{$0}}
            auth.claim={if !crossingAtRelease{clock.withLock{$0=11.001}};return true}
            let fixture=VideoHandoffFixture(payload:Data(repeating:1,count:8192),
                beforeRelease:{if crossingAtRelease{clock.withLock{$0=11.001}}})
            let decisions=OSAllocatedUnfairLock(initialState:[Int64]())
            let prepared=await MPVVideoOpenRangeHandoff.prepare(url:url,headers:[:],base:fixture,authorization:auth,deadlineAt:CACurrentMediaTime()+1,
                onDecision:{value in decisions.withLock{$0.append(value)}})
            let lease=try XCTUnwrap(prepared)
            let stream=lease.start(request:request)
            let response=try await stream.response() as? HTTPURLResponse
            XCTAssertEqual(response?.statusCode,206);XCTAssertFalse(lease.didClaim)
            XCTAssertEqual(fixture.ranges,["bytes=0-","bytes=0-8191"])
            XCTAssertEqual(decisions.withLock{$0},[0,3]);stream.cancel()
        }
    }

    func testVideoUnclaimedFallbackNeverOpensRetiredOrSecurityRevokedOwner() async throws {
        let url=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/video.m4s?opaque=fixture")!
        let generation=await settledNetworkGeneration()
        let request=HLSRemoteRangeStreamer.makeRangeRequest(url:url,range:.init(start:0,endInclusive:8191),headers:[:],
            ifRangeStrongETag:"\"video-proof\"",forceIdentityEncoding:true,requestTimeoutInterval:MPVStableVideoRangeRelayPolicy.transportSafetyTimeoutSeconds)
        // Before claim mismatch/retirement, inside rejected claim, and after
        // unused offer cleanup. Current signed owner losing only path can fall back.
        for mode in 0..<6 {
            let owner=OSAllocatedUnfairLock(initialState:true),path=OSAllocatedUnfairLock(initialState:true)
            let available=OSAllocatedUnfairLock(initialState:true)
            var auth=MPVVideoOpenRangeHandoff.Authorization(networkGeneration:generation,reusableUntil:.distantFuture,
                isCurrent:{path.withLock{$0}},isSecurityOwnerCurrent:{owner.withLock{$0}})
            auth.canOffer={available.withLock{$0}}
            auth.claim={
                if mode==3 {owner.withLock{$0=false};return false}
                if mode==4 {available.withLock{$0=false};return false}
                return true
            }
            let fixture=VideoHandoffFixture(payload:Data(repeating:1,count:8192))
            let prepared=await MPVVideoOpenRangeHandoff.prepare(url:url,headers:[:],base:fixture,authorization:auth,deadlineAt:CACurrentMediaTime()+1)
            let lease=try XCTUnwrap(prepared)
            switch mode {
            case 0:path.withLock{$0=false}  // legitimate path-only fallback
            case 1:owner.withLock{$0=false}
            case 2:available.withLock{$0=false}
            case 5:lease.cancelUnused(reason:3);owner.withLock{$0=false}
            default:break
            }
            let stream=lease.start(request:request)
            if mode==0 {
                let response=try await stream.response() as? HTTPURLResponse
                XCTAssertEqual(response?.statusCode,206)
                XCTAssertEqual(fixture.ranges,["bytes=0-","bytes=0-8191"])
            } else {
                do {_ = try await stream.response();XCTFail("retired first delivery cannot start raw media")}catch{XCTAssertTrue(error is CancellationError)}
                XCTAssertEqual(fixture.ranges,["bytes=0-"])
            }
            XCTAssertFalse(lease.didClaim);stream.cancel()
        }
    }

    func testVideoHandoffRejectedClaimUsesOrdinaryColdPathOnlyForCurrentOwner() async throws {
        let url=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/video.m4s?opaque=fixture")!
        let generation=await settledNetworkGeneration()
        let request=HLSRemoteRangeStreamer.makeRangeRequest(url:url,range:.init(start:0,endInclusive:8191),headers:[:],
            ifRangeStrongETag:"\"video-proof\"",forceIdentityEncoding:true,requestTimeoutInterval:MPVStableVideoRangeRelayPolicy.transportSafetyTimeoutSeconds)
        for closed in [false,true] {
            let fixture=VideoHandoffFixture(payload:Data(repeating:1,count:8192))
            let alive=OSAllocatedUnfairLock(initialState:true)
            var auth=MPVVideoOpenRangeHandoff.Authorization(networkGeneration:generation,reusableUntil:.distantFuture,isCurrent:{true})
            // An inconclusive claim refusal is eligible for cold fallback only while the owner stays open.
            auth.claim={false};auth.relayAlive={alive.withLock{$0}}
            let prepared=await MPVVideoOpenRangeHandoff.prepare(url:url,headers:[:],base:fixture,authorization:auth,deadlineAt:CACurrentMediaTime()+1)
            let lease=try XCTUnwrap(prepared)
            alive.withLock{$0 = !closed}
            lease.start(request:request).cancel()
            XCTAssertFalse(lease.didClaim)
            XCTAssertEqual(fixture.ranges,closed ? ["bytes=0-"]:["bytes=0-","bytes=0-8191"])
        }
        let fixture=VideoHandoffFixture(payload:Data(repeating:1,count:8192))
        let auth=MPVVideoOpenRangeHandoff.Authorization(networkGeneration:generation,reusableUntil:.distantFuture,isCurrent:{true})
        let prepared=await MPVVideoOpenRangeHandoff.prepare(url:url,headers:[:],base:fixture,authorization:auth,deadlineAt:CACurrentMediaTime()+1)
        let lease=try XCTUnwrap(prepared)
        await Task {
            withUnsafeCurrentTask{$0?.cancel()}
            lease.start(request:request).cancel()
        }.value
        XCTAssertFalse(lease.didClaim);XCTAssertEqual(fixture.ranges,["bytes=0-"])
    }

    @MainActor func testSingleVideoHandoffRequiresInitialAttemptNotRetryOrStaleTap() throws {
        let now=CACurrentMediaTime()
        let ledger=StartupTapMeasurementLedger(clock:{now+1},eventSink:{_ in})
        let tap=try XCTUnwrap(ledger.begin(bvid:"fixture",cid:1,source:"fixture",at:now))
        _=ledger.claim(bvid:"fixture",cid:1,at:now+1)
        XCTAssertTrue(ledger.bind(tap,bvid:"fixture",cid:1))
        let first=try XCTUnwrap(ledger.beginAttempt(tap,bvid:"fixture"))
        XCTAssertTrue(ledger.isInitialAttempt(tap,attempt:first))
        let retry=try XCTUnwrap(ledger.beginAttempt(tap,bvid:"fixture"))
        XCTAssertFalse(ledger.isInitialAttempt(tap,attempt:first));XCTAssertFalse(ledger.isInitialAttempt(tap,attempt:retry))
        ledger.invalidate(tap,reason:"fixture")
        XCTAssertFalse(ledger.isInitialAttempt(tap,attempt:retry))
    }

    #if !os(macOS)
    func testMobileSingleVideoSeedRequiresExactTapCIDRepresentationURLRangeAndCurrentScope() async throws {
        let url=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/video.m4s?deadline=4100000000")!
        let generation=await settledNetworkGeneration()
        let representation=try JSONDecoder().decode(DASHStream.self,from:Data("""
            {"id":80,"baseUrl":"\(url.absoluteString)","codecs":"hvc1","bandwidth":2000000}
            """.utf8))
        let scope=PlaybackCDNRouteHealthScope(networkClass:"wifi",networkGeneration:generation)
        let owner=OSAllocatedUnfairLock(initialState:true),path=OSAllocatedUnfairLock(initialState:true),tap=UUID()
        let auth=MPVVideoOpenRangeHandoff.Authorization(networkGeneration:generation,reusableUntil:.distantFuture,
            isCurrent:{owner.withLock{$0} && path.withLock{$0}})
        let seed=MPVMobileVideoStartupAuthorizationSeed(bvid:"fixture",cid:1,tapID:tap,video:representation,
            selectedURL:url,dynamicRange:.hdr10,accountScope:"fixture",scope:scope,selection:.automatic,authorization:auth,isSecurityOwnerCurrent:{owner.withLock{$0}})
        func matches(bvid:String="fixture",cid:Int=1,tapID:UUID?=nil,includeVideo:Bool=true,
                     selectedURL:URL?=nil,dynamicRange:BiliVideoDynamicRange = .hdr10,
                     network:PlaybackCDNRouteHealthScope?=nil)->Bool {
            seed.matches(bvid:bvid,cid:cid,tapID:tapID ?? tap,video:includeVideo ? representation:nil,
                url:selectedURL ?? url,dynamicRange:dynamicRange,scope:network ?? scope)
        }
        XCTAssertTrue(matches());XCTAssertFalse(matches(bvid:"next"));XCTAssertFalse(matches(cid:2))
        XCTAssertFalse(matches(tapID:UUID()));XCTAssertFalse(matches(includeVideo:false))
        XCTAssertFalse(matches(selectedURL:URL(string:url.absoluteString+"2")!));XCTAssertFalse(matches(dynamicRange:.sdr))
        XCTAssertFalse(matches(network:.init(networkClass:"wifi",networkGeneration:generation+1)))
        let key=MPVChainFailedVideoURLMemory.Key.make(bvid:"fixture",cid:1,videoStream:representation,
            accountScope:"fixture",networkGeneration:generation)
        XCTAssertTrue(seed.matchesChain(key));XCTAssertTrue(seed.securityPermits(url,chain:key))
        for wrong in [
            MPVChainFailedVideoURLMemory.Key.make(bvid:"next",cid:1,videoStream:representation,accountScope:"fixture",networkGeneration:generation),
            .make(bvid:"fixture",cid:2,videoStream:representation,accountScope:"fixture",networkGeneration:generation),
            .make(bvid:"fixture",cid:1,videoStream:nil,accountScope:"fixture",networkGeneration:generation),
            .make(bvid:"fixture",cid:1,videoStream:representation,accountScope:"other",networkGeneration:generation),
            .make(bvid:"fixture",cid:1,videoStream:representation,accountScope:"fixture",networkGeneration:generation+1)] {
            XCTAssertFalse(seed.matchesChain(wrong));XCTAssertFalse(seed.securityPermits(url,chain:wrong))
        }
        XCTAssertFalse(seed.matchesChain(nil));XCTAssertFalse(seed.securityPermits(url,chain:nil))
        XCTAssertFalse(seed.securityPermits(url,chain:key,now:Date(timeIntervalSince1970:4100000000)))
        XCTAssertFalse(seed.securityPermits(URL(string:url.absoluteString+"&changed=1")!,chain:key))
        // Loss of optimization eligibility is not itself loss of current
        // signed security identity; ordinary declared fallback may continue.
        path.withLock{$0=false};XCTAssertFalse(matches());XCTAssertTrue(seed.securityPermits(url,chain:key))
        owner.withLock{$0=false};XCTAssertFalse(seed.securityPermits(url,chain:key))
    }
    #endif

    func testConfirmedVideoHandoffUsesOneOriginalUpstreamAndReplaysFirstChunkExactlyOnce() async throws {
        let url=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/video.m4s?opaque=fixture")!
        let payload=Data((0..<8192).map{UInt8($0%251)})
        let fixture=VideoHandoffFixture(payload:payload)
        let auth=MPVVideoOpenRangeHandoff.Authorization(networkGeneration:NetworkPathSnapshot.shared.networkGeneration,
            reusableUntil:.distantFuture,isCurrent:{true})
        let decisions=OSAllocatedUnfairLock(initialState:[Int64]())
        let prepared=await MPVVideoOpenRangeHandoff.prepare(url:url,headers:[:],base:fixture,authorization:auth,deadlineAt:CACurrentMediaTime()+1,
            onDecision:{decision in decisions.withLock{$0.append(decision)}})
        let lease=try XCTUnwrap(prepared)
        XCTAssertEqual(decisions.withLock{$0},[0])
        XCTAssertEqual(fixture.ranges,["bytes=0-"])
        let header=Data("fixture-header\r\n".utf8),sink=RecordingRangeSink()
        let result=try await HLSRemoteRangeStreamer.streamResilient(range:.init(start:0,endInclusive:Int64(payload.count-1)),
            from:url,headers:[:],responseHeader:header,sink:sink,cacheLimit:0,transport:lease,
            identityPolicy:.init(expectedTotalLength:Int64(payload.count),expectedStrongETag:"\"video-proof\"",requireStrongETagForResume:true,
                requireStrict206:true,requestTimeoutSeconds:MPVStableVideoRangeRelayPolicy.transportSafetyTimeoutSeconds))
        XCTAssertEqual(fixture.ranges,["bytes=0-"])
        XCTAssertTrue(lease.didClaim)
        XCTAssertEqual(decisions.withLock{$0},[0,1])
        XCTAssertEqual(sink.collectedData(),header+payload)
        XCTAssertEqual(result.bytesReceived,payload.count)
        // Subsequent native GET or seek opens a cold leg; there is no reusable token.
        let request=HLSRemoteRangeStreamer.makeRangeRequest(url:url,range:.init(start:2,endInclusive:3),headers:[:],
            ifRangeStrongETag:"\"video-proof\"",forceIdentityEncoding:true,requestTimeoutInterval:MPVStableVideoRangeRelayPolicy.transportSafetyTimeoutSeconds)
        lease.start(request:request).cancel()
        XCTAssertEqual(fixture.ranges,["bytes=0-","bytes=2-3"])
    }

    func testConfirmedVideoHandoffRefusesHeaderAndBodyIdentityFailures() async {
        let url=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/video.m4s?opaque=one")!
        let auth=MPVVideoOpenRangeHandoff.Authorization(networkGeneration:NetworkPathSnapshot.shared.networkGeneration,
            reusableUntil:.distantFuture,isCurrent:{true})
        let payload=Data(repeating:7,count:8192)
        for failure in [VideoHandoffFixture.Failure.foreignURL,.weakETag,.partialRange,.empty,.oversized,.negativeStatus] {
            let fixture=VideoHandoffFixture(payload:payload,failure:failure)
            let denied=OSAllocatedUnfairLock(initialState:0)
            let lease=await MPVVideoOpenRangeHandoff.prepare(url:url,headers:[:],base:fixture,authorization:auth,deadlineAt:CACurrentMediaTime()+1,
                onDisallowedRedirect:{_ in denied.withLock{$0+=1}})
            XCTAssertEqual(denied.withLock{$0},failure == .negativeStatus ? 1:0)
            XCTAssertNil(lease,"\(failure)")
            XCTAssertEqual(fixture.ranges,["bytes=0-"])
            XCTAssertEqual(fixture.cancels,1)
        }
    }

    func testParkedVideoCumulativeCapAndClaim() async throws {
        let task=URLSession.shared.dataTask(with:URL(string:"https://invalid.invalid/fixture")!)
        // No task resume or external connection. Delegate bytes are delivered deterministically by fixture.
        let handler=HLSRemoteRangeStreamHandler(task:task,maximumParkedBytes:256)
        handler.receive(data:Data(repeating:1,count:96))
        var iterator=handler.chunks.makeAsyncIterator()
        let first=try await iterator.next()
        XCTAssertEqual(first?.count,96)
        handler.receive(data:Data(repeating:2,count:161))
        XCTAssertFalse(handler.releaseParkedLimit())
        do{_ = try await iterator.next();XCTFail("overflow cannot expose buffered data")}catch{}
        let secondTask=URLSession.shared.dataTask(with:URL(string:"https://invalid.invalid/fixture2")!)
        let second=HLSRemoteRangeStreamHandler(task:secondTask,maximumParkedBytes:256)
        second.receive(data:Data(repeating:3,count:32))
        XCTAssertTrue(second.releaseParkedLimit())
        second.receive(data:Data(repeating:4,count:300))
        var consumer=second.chunks.makeAsyncIterator()
        let body=try await consumer.next()
        XCTAssertEqual(body?.count,332)
        second.cancelStream()
    }
    func testVideoTrialAuthoritativeHTTPFailureHasExactLegAndNoSecondProbe() async throws {
        let url=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/video.m4s?opaque=fixture")!
        let auth=MPVVideoOpenRangeHandoff.Authorization(networkGeneration:NetworkPathSnapshot.shared.networkGeneration,
            reusableUntil:.distantFuture,isCurrent:{true})
        for failure in [VideoHandoffFixture.Failure.forbidden,.unavailable,.negativeStatus] {
            let fixture=VideoHandoffFixture(payload:Data(repeating:1,count:8192),failure:failure)
            let traced=MPVRelayHealthTransport(upstream:fixture)
            let statuses=OSAllocatedUnfairLock(initialState:[Int]())
            let result=await MPVVideoOpenRangeHandoff.prepare(url:url,headers:[:],base:fixture,authorization:auth,deadlineAt:CACurrentMediaTime()+1,
                probeTransport:traced,onFailure:{error,_ in
                    let status=(error as? HLSBridgeRemoteFailure)?.statusCode ?? (error as? MPVStableVideoRangeRelay.HLSRemoteDisallowedRedirectError)?.statusCode
                    if let status{statuses.withLock{$0.append(status)}}
                })
            XCTAssertNil(result)
            XCTAssertEqual(statuses.withLock{$0},[failure == .forbidden ? 403:(failure == .unavailable ? 503:302)])
            XCTAssertEqual(traced.probeLeg(url:url,requiresDelivery:false)?.responderEvidence,.sameEndpoint)
            XCTAssertEqual(fixture.ranges,["bytes=0-"])
        }
    }

    func testLateFailedVideoHandoffCannotPublishFailureAfterOwnerRetires() async {
        let url=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/video.m4s?opaque=fixture")!
        for failure in [VideoHandoffFixture.Failure.forbidden,.unavailable,.negativeStatus] {
            let current=OSAllocatedUnfairLock(initialState:true)
            let auth=MPVVideoOpenRangeHandoff.Authorization(networkGeneration:NetworkPathSnapshot.shared.networkGeneration,
                reusableUntil:.distantFuture,isCurrent:{current.withLock{$0}})
            let fixture=VideoHandoffFixture(payload:Data(repeating:1,count:8192),failure:failure,
                beforeResponse:{current.withLock{$0=false}})
            let failures=OSAllocatedUnfairLock(initialState:0)
            let redirects=OSAllocatedUnfairLock(initialState:0)
            let lease=await MPVVideoOpenRangeHandoff.prepare(url:url,headers:[:],base:fixture,authorization:auth,
                deadlineAt:CACurrentMediaTime()+1,onDisallowedRedirect:{_ in redirects.withLock{$0+=1}},
                onFailure:{_,_ in failures.withLock{$0+=1}})
            XCTAssertNil(lease)
            XCTAssertEqual(failures.withLock{$0},0)
            XCTAssertEqual(redirects.withLock{$0},0)
            XCTAssertEqual(fixture.ranges,["bytes=0-"])
            XCTAssertEqual(fixture.cancels,1)
        }
    }

    private func settledNetworkGeneration(timeoutSeconds: Double = 1.0) async -> UInt64 {
        let snapshot = NetworkPathSnapshot.shared
        if snapshot.diagnosticPathStatus != "unknown" {
            return snapshot.networkGeneration
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let tokens = OSAllocatedUnfairLock<[NSObjectProtocol]>(initialState: [])
            let timeout = DispatchWorkItem {
                let toRemove = tokens.withLock { list in let copy = list; list.removeAll(); return copy }
                toRemove.forEach { NotificationCenter.default.removeObserver($0) }
                if resumed.withLock({ done in guard !done else { return false }; done = true; return true }) {
                    continuation.resume()
                }
            }
            let finishIfSettled: @Sendable () -> Void = {
                guard snapshot.diagnosticPathStatus != "unknown" else { return }
                timeout.cancel()
                let toRemove = tokens.withLock { list in let copy = list; list.removeAll(); return copy }
                toRemove.forEach { NotificationCenter.default.removeObserver($0) }
                if resumed.withLock({ done in guard !done else { return false }; done = true; return true }) {
                    continuation.resume()
                }
            }
            let names: [Notification.Name] = [.biliPlaybackNetworkClassDidChange, .biliPlaybackConnectivityDidChange]
            let registered = names.map { name in
                NotificationCenter.default.addObserver(forName: name, object: snapshot, queue: nil) { _ in
                    finishIfSettled()
                }
            }
            tokens.withLock { $0 = registered }
            if snapshot.diagnosticPathStatus != "unknown" {
                finishIfSettled()
                return
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeoutSeconds, execute: timeout)
        }
        return snapshot.networkGeneration
    }

    func testConfirmedVideoHandoffInvalidationAndPartialEOFNeverProveComplete() async throws {
        let url=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/video.m4s?opaque=fixture")!
        let current=OSAllocatedUnfairLock(initialState:true)
        let settledGeneration=await settledNetworkGeneration()
        let auth=MPVVideoOpenRangeHandoff.Authorization(networkGeneration:settledGeneration,
            reusableUntil:.distantFuture,isCurrent:{current.withLock{$0}},isSecurityOwnerCurrent:{true})
        let fixture=VideoHandoffFixture(payload:Data(repeating:9,count:8192))
        let prepared=await MPVVideoOpenRangeHandoff.prepare(url:url,headers:[:],base:fixture,authorization:auth,deadlineAt:CACurrentMediaTime()+1)
        let lease=try XCTUnwrap(prepared,"settledGen=\(settledGeneration) currentGen=\(NetworkPathSnapshot.shared.networkGeneration) pathStatus=\(NetworkPathSnapshot.shared.diagnosticPathStatus)")
        current.withLock{$0=false}
        let request=HLSRemoteRangeStreamer.makeRangeRequest(url:url,range:.init(start:0,endInclusive:8191),headers:[:],
            ifRangeStrongETag:"\"video-proof\"",forceIdentityEncoding:true,requestTimeoutInterval:MPVStableVideoRangeRelayPolicy.transportSafetyTimeoutSeconds)
        lease.start(request:request).cancel()
        XCTAssertEqual(fixture.ranges,["bytes=0-","bytes=0-8191"])
        XCTAssertEqual(fixture.cancels,2)
        current.withLock{$0=true}
        let partial=VideoHandoffFixture(payload:Data(repeating:1,count:8192),failure:.shortEOF)
        let admitted=await MPVVideoOpenRangeHandoff.prepare(url:url,headers:[:],base:partial,authorization:auth,deadlineAt:CACurrentMediaTime()+1)
        let short=try XCTUnwrap(admitted,"settledGen=\(settledGeneration) currentGen=\(NetworkPathSnapshot.shared.networkGeneration) pathStatus=\(NetworkPathSnapshot.shared.diagnosticPathStatus)")
        let sink=RecordingRangeSink()
        do {
            _ = try await HLSRemoteRangeStreamer.streamResilient(range:.init(start:0,endInclusive:8191),from:url,
                headers:[:],responseHeader:Data("HEAD".utf8),sink:sink,cacheLimit:0,transport:short,
                identityPolicy:.init(expectedTotalLength:8192,expectedStrongETag:"\"video-proof\"",requireStrongETagForResume:true,
                    requireStrict206:true,maxResumes:0,requestTimeoutSeconds:MPVStableVideoRangeRelayPolicy.transportSafetyTimeoutSeconds))
            XCTFail("partial EOF cannot become full success")
        }catch{}
        XCTAssertEqual(partial.ranges,["bytes=0-"])
        XCTAssertLessThan(sink.collectedData().count,8196)
    }

    func testEffectiveDeadlineScalesWithPlaybackRateAndZeroesDuringStartupOrSeek() {
        let startup = HLSPlaybackTransferSnapshot(
            bufferAheadSeconds: 12, playbackRate: 1.0, isSeeking: false, isStartupPending: true, updatedAt: 0)
        XCTAssertEqual(startup.effectiveDeadlineSeconds, 0)

        let seeking = HLSPlaybackTransferSnapshot(
            bufferAheadSeconds: 12, playbackRate: 1.0, isSeeking: true, isStartupPending: false, updatedAt: 0)
        XCTAssertEqual(seeking.effectiveDeadlineSeconds, 0)

        let normal1x = HLSPlaybackTransferSnapshot(
            bufferAheadSeconds: 10, playbackRate: 1.0, isSeeking: false, isStartupPending: false, updatedAt: 0)
        XCTAssertEqual(normal1x.effectiveDeadlineSeconds, 10.0, accuracy: 0.001)

        let fast2x = HLSPlaybackTransferSnapshot(
            bufferAheadSeconds: 10, playbackRate: 2.0, isSeeking: false, isStartupPending: false, updatedAt: 0)
        XCTAssertEqual(fast2x.effectiveDeadlineSeconds, 5.0, accuracy: 0.001)
    }

    func testSteadyStateHedgeStaysSilentWhenBufferIsHealthyAndActivatesOnSeekOrLowBuffer() {
        let meter = HLSTransferPaceMeter()
        let healthy = HLSPlaybackTransferSnapshot(
            bufferAheadSeconds: 18, playbackRate: 1.0, isSeeking: false, isStartupPending: false, updatedAt: 0)
        XCTAssertFalse(
            meter.shouldTriggerSteadyStateHedge(
                snapshot: healthy, sourceURLCount: 3, environment: wifiEnv, isAudio: false))
        XCTAssertFalse(
            meter.shouldTriggerSteadyStateHedge(
                snapshot: healthy, sourceURLCount: 3, environment: cellularEnv, isAudio: false))

        // 10 s buffered at 2x speed => 5 s effective deadline => stays silent on both Wi-Fi (<= 1.6 s) and cellular (<= 3.5 s).
        let fastRateTightBuffer = HLSPlaybackTransferSnapshot(
            bufferAheadSeconds: 10, playbackRate: 2.0, isSeeking: false, isStartupPending: false, updatedAt: 0)
        XCTAssertFalse(
            meter.shouldTriggerSteadyStateHedge(
                snapshot: fastRateTightBuffer, sourceURLCount: 2, environment: wifiEnv, isAudio: false))
        XCTAssertFalse(
            meter.shouldTriggerSteadyStateHedge(
                snapshot: fastRateTightBuffer, sourceURLCount: 2, environment: cellularEnv, isAudio: false))

        // 3.0 s buffered at 2x speed => 1.5 s effective deadline => activates Wi-Fi video hedge (<= 1.6 s).
        let wifiVideoTight = HLSPlaybackTransferSnapshot(
            bufferAheadSeconds: 3.0, playbackRate: 2.0, isSeeking: false, isStartupPending: false, updatedAt: 0)
        XCTAssertTrue(
            meter.shouldTriggerSteadyStateHedge(
                snapshot: wifiVideoTight, sourceURLCount: 2, environment: wifiEnv, isAudio: false))
        let wifiVideoJustAboveThreshold = HLSPlaybackTransferSnapshot(
            bufferAheadSeconds: 3.4, playbackRate: 2.0, isSeeking: false, isStartupPending: false, updatedAt: 0)
        XCTAssertFalse(
            meter.shouldTriggerSteadyStateHedge(
                snapshot: wifiVideoJustAboveThreshold, sourceURLCount: 2, environment: wifiEnv, isAudio: false))

        // Cellular triggers only when buffer gets genuinely tight (<= 3.5 s for video, <= 4.5 s for audio).
        let cellularTight = HLSPlaybackTransferSnapshot(
            bufferAheadSeconds: 3.0, playbackRate: 1.0, isSeeking: false, isStartupPending: false, updatedAt: 0)
        XCTAssertTrue(
            meter.shouldTriggerSteadyStateHedge(
                snapshot: cellularTight, sourceURLCount: 2, environment: cellularEnv, isAudio: false))

        // Audio enjoys a wider 2.2 s Wi-Fi protection window (vs 1.6 s for video) so video bursts don't cause audio silence.
        let audioWarning = HLSPlaybackTransferSnapshot(
            bufferAheadSeconds: 2.0, playbackRate: 1.0, isSeeking: false, isStartupPending: false, updatedAt: 0)
        XCTAssertTrue(
            meter.shouldTriggerSteadyStateHedge(
                snapshot: audioWarning, sourceURLCount: 2, environment: wifiEnv, isAudio: true))
        XCTAssertFalse(
            meter.shouldTriggerSteadyStateHedge(
                snapshot: audioWarning, sourceURLCount: 2, environment: wifiEnv, isAudio: false))
        let audioJustAboveThreshold = HLSPlaybackTransferSnapshot(
            bufferAheadSeconds: 2.3, playbackRate: 1.0, isSeeking: false, isStartupPending: false, updatedAt: 0)
        XCTAssertFalse(
            meter.shouldTriggerSteadyStateHedge(
                snapshot: audioJustAboveThreshold, sourceURLCount: 2, environment: wifiEnv, isAudio: true))

        // Seeking activates hedge on Wi-Fi and Cellular, but stays off on constrained or Low Power Mode.
        let seeking = HLSPlaybackTransferSnapshot(
            bufferAheadSeconds: 15, playbackRate: 1.0, isSeeking: true, isStartupPending: false, updatedAt: 0)
        XCTAssertTrue(
            meter.shouldTriggerSteadyStateHedge(
                snapshot: seeking, sourceURLCount: 2, environment: wifiEnv, isAudio: false))
        XCTAssertTrue(
            meter.shouldTriggerSteadyStateHedge(
                snapshot: seeking, sourceURLCount: 2, environment: cellularEnv, isAudio: false))
        XCTAssertFalse(
            meter.shouldTriggerSteadyStateHedge(
                snapshot: seeking, sourceURLCount: 2, environment: constrainedEnv, isAudio: false))
        XCTAssertFalse(
            meter.shouldTriggerSteadyStateHedge(
                snapshot: seeking, sourceURLCount: 2, environment: lowPowerWifiEnv, isAudio: false))
        XCTAssertFalse(
            meter.shouldTriggerSteadyStateHedge(
                snapshot: seeking, sourceURLCount: 1, environment: wifiEnv, isAudio: false))
    }

    func testTransferPaceMeterIgnoresShortTailsAdaptsHedgeDelayAndEvaluatesSlowdown() {
        let meter = HLSTransferPaceMeter()
        // Samples below 48 KiB must be ignored so short rescue tails don't skew throughput.
        meter.recordTransfer(bytes: 16 * 1024, elapsedMilliseconds: 900)
        XCTAssertEqual(meter.snapshot().sampleCount, 0)

        // Record a fast 512 KiB segment in 200 ms (~2.56 MB/s).
        meter.recordTransfer(bytes: 512 * 1024, elapsedMilliseconds: 200)
        XCTAssertEqual(meter.snapshot().sampleCount, 1)
        XCTAssertEqual(meter.snapshot().connectionBytesPerSecond, Double(512 * 1024) / 0.2, accuracy: 100)

        let startupSnap = HLSPlaybackTransferSnapshot.startupDefault
        let wifiAdaptive = meter.adaptiveHedgeDelayNanoseconds(
            baseDelayNanoseconds: 420_000_000, environment: wifiEnv, snapshot: startupSnap)
        // 1.5 * 200ms = 300ms, tighter than fixed 420ms!
        XCTAssertEqual(wifiAdaptive, 300_000_000)

        // Cellular respects its >= 520ms floor even when recent transfers were fast.
        let cellAdaptive = meter.adaptiveHedgeDelayNanoseconds(
            baseDelayNanoseconds: 520_000_000, environment: cellularEnv, snapshot: startupSnap)
        XCTAssertEqual(cellAdaptive, 520_000_000)

        // Healthy buffer (20s) must NOT trigger mid-stream slowdown switch if projected to finish in 6s.
        let healthySnap = HLSPlaybackTransferSnapshot(
            bufferAheadSeconds: 20, playbackRate: 1.0, isSeeking: false, isStartupPending: false, updatedAt: 0)
        XCTAssertFalse(
            meter.shouldSwitchForMidStreamSlowdown(
                receivedBytes: 256 * 1024, totalBytes: 2 * 1024 * 1024, elapsedSeconds: 1.0,
                snapshot: healthySnap, hasAlternateSource: true, environment: wifiEnv))

        // Tight buffer (3s) + slow 200 KB/s trickle (< 45% of 2.56 MB/s) projected to take ~9s => switch!
        let tightSnap = HLSPlaybackTransferSnapshot(
            bufferAheadSeconds: 3.0, playbackRate: 1.0, isSeeking: false, isStartupPending: false, updatedAt: 0)
        XCTAssertTrue(
            meter.shouldSwitchForMidStreamSlowdown(
                receivedBytes: 200 * 1024, totalBytes: 2 * 1024 * 1024, elapsedSeconds: 1.0,
                snapshot: tightSnap, hasAlternateSource: true, environment: wifiEnv))
        // Tiny remaining tail (< 64 KiB) never switches proactively.
        XCTAssertFalse(
            meter.shouldSwitchForMidStreamSlowdown(
                receivedBytes: 2 * 1024 * 1024 - 32 * 1024, totalBytes: 2 * 1024 * 1024, elapsedSeconds: 2.0,
                snapshot: tightSnap, hasAlternateSource: true, environment: wifiEnv))
    }

    func testPrioritySchedulerPreemptsPrefetchProtectsAudioLaneAndCleansUpCancelledWaiters() async throws {
        // Total 2, prefetch cap 1, reserved audio 1 => non-audio max 1 (strictly deterministic grant order!).
        let scheduler = HLSRequestPriorityScheduler(
            configuration: .init(maxTotalConcurrency: 2, maxPrefetchConcurrency: 1, reservedAudioSlots: 1))

        let releaseHold = AsyncGate()
        let video1Started = AsyncGate()

        // Saturate the single non-audio slot with an urgent video task.
        let v1 = Task {
            try await scheduler.withPermit(priority: .urgent, isAudio: false, deadlineSeconds: 5) {
                video1Started.open()
                await releaseHold.wait()
            }
        }
        await video1Started.wait()

        // Audio urgent task MUST still acquire immediately via reservedAudioSlots!
        let audioRan = OSAllocatedUnfairLock(initialState: false)
        try await scheduler.withPermit(priority: .urgent, isAudio: true, deadlineSeconds: 2) {
            audioRan.withLock { $0 = true }
        }
        XCTAssertTrue(audioRan.withLock { $0 })

        // Enqueue mixed-priority waiters while the single non-audio slot is held.
        let order = OSAllocatedUnfairLock(initialState: [String]())
        let prefetchTask = Task {
            try await scheduler.withPermit(priority: .prefetch, isAudio: false, deadlineSeconds: .infinity) {
                order.withLock { $0.append("prefetch") }
            }
        }
        try await Task.sleep(for: .milliseconds(25))
        let urgentLate = Task {
            try await scheduler.withPermit(priority: .urgent, isAudio: false, deadlineSeconds: 8) {
                order.withLock { $0.append("urgent-8s") }
            }
        }
        try await Task.sleep(for: .milliseconds(25))
        let urgentSoon = Task {
            try await scheduler.withPermit(priority: .urgent, isAudio: false, deadlineSeconds: 1) {
                order.withLock { $0.append("urgent-1s") }
            }
        }
        try await Task.sleep(for: .milliseconds(25))
        let cancelledTask = Task {
            try await scheduler.withPermit(priority: .prefetch, isAudio: false, deadlineSeconds: .infinity) {
                order.withLock { $0.append("cancelled") }
            }
        }
        try await Task.sleep(for: .milliseconds(25))
        cancelledTask.cancel()
        do {
            try await cancelledTask.value
            XCTFail("Expected cancelled waiter to throw CancellationError")
        } catch is CancellationError {
            // Expected
        }

        // Critical task preempts everything (uses the free total slot immediately!).
        try await scheduler.withPermit(priority: .critical, isAudio: false, deadlineSeconds: 0) {
            order.withLock { $0.append("critical") }
        }

        // Release the single video holder; remaining non-audio waiters drain strictly one-by-one in priority order.
        releaseHold.open()
        _ = try await (v1.value, urgentSoon.value, urgentLate.value, prefetchTask.value)

        let recordedOrder = order.withLock { $0 }
        XCTAssertEqual(recordedOrder, ["critical", "urgent-1s", "urgent-8s", "prefetch"])

        let metrics = scheduler.metricsSnapshot()
        XCTAssertEqual(metrics.activeTotal, 0)
        XCTAssertEqual(metrics.activePrefetch, 0)
        XCTAssertEqual(metrics.activeAudio, 0)
        XCTAssertEqual(metrics.queuedCount, 0)
    }

    func testStreamResilientResumesMidStreamTCPDropOntoAlternateCDNByteForByte() async throws {
        let totalLength = 192 * 1024
        let payload = makeDeterministicPayload(length: totalLength)
        let range = HTTPByteRange(start: 0, endInclusive: Int64(totalLength - 1))
        let cdnA = URL(string: "https://upos-sz-mirrorali.bilivideo.com/upgcxcode/seg.m4s")!
        let cdnB = URL(string: "https://upos-sz-mirrorhw.bilivideo.com/upgcxcode/seg.m4s")!

        let transport = ScriptedRangeTransport(fullPayload: payload) { request, attempt in
            let reqRange = Self.parseRequestRange(request)
            if attempt == 0 {
                XCTAssertEqual(request.url, cdnA)
                XCTAssertEqual(reqRange, range)
                // Send 80 KiB (two 32 KiB flushes + 16 KiB buffered prefix), then drop TCP connection!
                return .chunks(
                    [
                        Data(payload[0..<(32 * 1024)]),
                        Data(payload[(32 * 1024)..<(64 * 1024)]),
                        Data(payload[(64 * 1024)..<(80 * 1024)]),
                    ],
                    terminalError: URLError(.networkConnectionLost))
            } else {
                XCTAssertEqual(request.url, cdnB)
                XCTAssertEqual(reqRange.start, 80 * 1024)
                XCTAssertEqual(reqRange.endInclusive, Int64(totalLength - 1))
                return .chunks([Data(payload[(80 * 1024)..<totalLength])], terminalError: nil)
            }
        }

        let header = Data("HTTP/1.1 200 OK\r\nContent-Length: \(totalLength)\r\n\r\n".utf8)
        let sink = RecordingRangeSink()
        let meter = HLSTransferPaceMeter()

        let result = try await HLSRemoteRangeStreamer.streamResilient(
            range: range, from: cdnA, fallbackURLs: [cdnB], headers: [:], responseHeader: header,
            sink: sink, cacheLimit: 4 * 1024 * 1024, startupChunkSize: 32 * 1024,
            closesConnection: false, transferSnapshot: .startupDefault, environment: wifiEnv,
            paceMeter: meter, transport: transport, stallCheckIntervalNanoseconds: 25_000_000)

        XCTAssertEqual(result.resumedCount, 1)
        XCTAssertEqual(result.finalSourceURL, cdnB)
        XCTAssertEqual(result.stalledURLs, [cdnA])
        XCTAssertEqual(result.bytesReceived, totalLength)
        XCTAssertTrue(result.keptConnectionAlive)

        let written = sink.collectedData()
        XCTAssertEqual(written.prefix(header.count), header)
        XCTAssertEqual(Data(written.dropFirst(header.count)), payload)

        let cachedData = try XCTUnwrap(result.cachePayload?.loadData())
        XCTAssertEqual(cachedData, payload)
        result.cachePayload?.cleanup()
        XCTAssertEqual(transport.recordedRanges.count, 2)
    }

    /// Real TCP loopback and actual production URLSession transport, only
    /// original deterministic bytes. No URLProtocol global registration, no
    /// user/host tc, PF, Surge or NWPath changes; silence is injected server-side.
    func testStrictActualTransportPathSatisfiedBlackholeThenExplicitRangeRecovery() async throws {
        guard NetworkPathSnapshot.shared.networkUnavailable==false else{throw XCTSkip("Known satisfied host path required")}
        let epoch=NetworkPathSnapshot.shared.networkGeneration
        let payload=makeDeterministicPayload(length:128*1024)
        let fixture=try PathSatisfiedBlackholeRangeServer(payload:payload)
        defer{fixture.stop()}
        try await fixture.start()
        let primary=fixture.url("primary"),backup=fixture.url("backup")
        let range=HTTPByteRange(start:0,endInclusive:Int64(payload.count-1))
        let header=Data("HTTP/1.1 200 OK\r\nContent-Length: \(payload.count)\r\n\r\n".utf8)
        let policy=HLSRemoteIdentityPolicy(expectedTotalLength:Int64(payload.count),expectedStrongETag:PathSatisfiedBlackholeRangeServer.etag)
        let failedSink=RecordingRangeSink()
        let begin=CACurrentMediaTime()
        var terminal:HLSBridgeFailureReason?
        do {
            _=try await HLSRemoteRangeStreamer.streamResilient(range:range,from:primary,fallbackURLs:[backup],headers:[:],
                responseHeader:header,sink:failedSink,cacheLimit:0,environment:wifiEnv,identityPolicy:policy)
            XCTFail("A long verified-downstream blackhole must not count as a completed range")
        }catch{terminal=HLSBridgeRemoteFailure.reason(for:error)}
        let spent=CACurrentMediaTime()-begin
        XCTAssertEqual(terminal?.category,.timeout);XCTAssertNil(terminal?.statusCode)
        // Production strict per-leg and total downstream-silence budgets, no
        // reduced fixture-only limit. Generous outer bound for CI scheduling.
        XCTAssertLessThan(spent,8)
        XCTAssertTrue(failedSink.wasClosed)
        let held=fixture.snapshot()
        XCTAssertGreaterThanOrEqual(held.count,1)
        XCTAssertLessThanOrEqual(held.count,HLSMidStreamResumePolicy.maxMidStreamResumes+1)
        XCTAssertTrue(held.allSatisfy{["/primary","/backup"].contains($0.path)})
        XCTAssertEqual(held.first?.range,"bytes=0-\(payload.count-1)")
        let failedBody=Data(failedSink.collectedData().dropFirst(header.count))
        XCTAssertEqual(failedBody,Data(payload.prefix(PathSatisfiedBlackholeRangeServer.verifiedPrefix)))
        // A retry may only start beyond the actually written verified prefix.
        for leg in held.dropFirst(){XCTAssertEqual(leg.range,"bytes=\(failedBody.count)-\(payload.count-1)")}
        // Traffic returns without any NWPath change. No previous failed
        // request gets an unsolicited body; start one explicit fresh range.
        fixture.restore()
        let recoveredSink=RecordingRangeSink()
        let recovered=try await HLSRemoteRangeStreamer.streamResilient(range:range,from:primary,fallbackURLs:[backup],headers:[:],
            responseHeader:header,sink:recoveredSink,cacheLimit:0,environment:wifiEnv,identityPolicy:policy)
        XCTAssertEqual(recovered.bytesReceived,payload.count);XCTAssertEqual(recovered.resumedCount,0)
        XCTAssertEqual(Data(recoveredSink.collectedData().dropFirst(header.count)),payload)
        XCTAssertEqual(fixture.snapshot().count,held.count+1)
        XCTAssertEqual(fixture.snapshot().last?.range,held.first?.range)
        if NetworkPathSnapshot.shared.networkGeneration != epoch || NetworkPathSnapshot.shared.networkUnavailable != false {
            throw XCTSkip("Host path changed independently during isolated loopback run; not a path-satisfied observation")
        }
    }

    func testStreamResilientRescuesSilentMidStreamStallViaWatchdog() async throws {
        let totalLength = 128 * 1024
        let payload = makeDeterministicPayload(length: totalLength)
        let range = HTTPByteRange(start: 0, endInclusive: Int64(totalLength - 1))
        let cdnA = URL(string: "https://upos-sz-mirrorali.bilivideo.com/upgcxcode/stall.m4s")!
        let cdnB = URL(string: "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/stall.m4s")!

        let transport = ScriptedRangeTransport(fullPayload: payload) { request, attempt in
            let reqRange = Self.parseRequestRange(request)
            if attempt == 0 {
                XCTAssertEqual(request.url, cdnA)
                // Deliver 48 KiB then hang silently until cancelled by watchdog.
                return .stallAfter([Data(payload[0..<(48 * 1024)])])
            } else {
                XCTAssertEqual(request.url, cdnB)
                XCTAssertEqual(reqRange.start, 48 * 1024)
                return .chunks([Data(payload[(48 * 1024)..<totalLength])], terminalError: nil)
            }
        }

        let header = Data("HTTP/1.1 200 OK\r\nContent-Length: \(totalLength)\r\n\r\n".utf8)
        let sink = RecordingRangeSink()

        let result = try await HLSRemoteRangeStreamer.streamResilient(
            range: range, from: cdnA, fallbackURLs: [cdnB], headers: [:], responseHeader: header,
            sink: sink, cacheLimit: 4 * 1024 * 1024, startupChunkSize: 32 * 1024,
            closesConnection: false, transferSnapshot: .startupDefault, environment: wifiEnv,
            paceMeter: HLSTransferPaceMeter(), transport: transport,
            stallCheckIntervalNanoseconds: 20_000_000, stallTimeoutOverrideSeconds: 0.12)

        XCTAssertEqual(result.resumedCount, 1)
        XCTAssertEqual(result.finalSourceURL, cdnB)
        XCTAssertEqual(result.stalledURLs, [cdnA])
        XCTAssertEqual(Data(sink.collectedData().dropFirst(header.count)), payload)
        XCTAssertEqual(try result.cachePayload?.loadData(), payload)
        result.cachePayload?.cleanup()
    }

    func testStreamResilientResumesPrematureTruncatedEOFOnSingleSource() async throws {
        let totalLength = 128 * 1024
        let payload = makeDeterministicPayload(length: totalLength)
        let range = HTTPByteRange(start: 1024, endInclusive: Int64(1024 + totalLength - 1))
        let cdnA = URL(string: "https://upos-sz-mirrorali.bilivideo.com/upgcxcode/eof.m4s")!

        let transport = ScriptedRangeTransport(fullPayload: payload, baseOffset: 1024) { request, attempt in
            let reqRange = Self.parseRequestRange(request)
            XCTAssertEqual(request.url, cdnA)
            if attempt == 0 {
                XCTAssertEqual(reqRange, range)
                // Premature clean EOF after 64 KiB!
                return .chunks([Data(payload[0..<(64 * 1024)])], terminalError: nil)
            } else {
                XCTAssertEqual(reqRange.start, 1024 + 64 * 1024)
                XCTAssertEqual(reqRange.endInclusive, range.endInclusive)
                return .chunks([Data(payload[(64 * 1024)..<totalLength])], terminalError: nil)
            }
        }

        let header = Data("HTTP/1.1 200 OK\r\nContent-Length: \(totalLength)\r\n\r\n".utf8)
        let sink = RecordingRangeSink()
        let diagnostic = StartupLegRecorder()

        let result = try await HLSRemoteRangeStreamer.streamResilient(
            range: range, from: cdnA, fallbackURLs: [], headers: [:], responseHeader: header,
            sink: sink, cacheLimit: 4 * 1024 * 1024, startupChunkSize: 32 * 1024,
            closesConnection: false, transferSnapshot: .startupDefault, environment: wifiEnv,
            paceMeter: HLSTransferPaceMeter(), transport: transport, stallCheckIntervalNanoseconds: 25_000_000,
            onStartupLegObservation: { diagnostic.append($0) })

        XCTAssertEqual(result.resumedCount, 1)
        let terminals = diagnostic.observations.filter { $0.phase == .terminal }
        XCTAssertEqual(terminals.count, 2)
        XCTAssertEqual(terminals.first?.range, range)
        XCTAssertEqual(terminals.first?.receivedBytes, Int64(64 * 1024))
        XCTAssertEqual(terminals.first?.shortEOF, true)
        XCTAssertEqual(terminals.first?.cleanExactEOF, false)
        XCTAssertEqual(terminals.last?.cleanExactEOF, true)
        XCTAssertEqual(terminals.last?.shortEOF, false)
        XCTAssertTrue(terminals.allSatisfy { $0.headerValidatedMilliseconds != nil })
        XCTAssertEqual(result.finalSourceURL, cdnA)
        XCTAssertEqual(Data(sink.collectedData().dropFirst(header.count)), payload)
        XCTAssertEqual(try result.cachePayload?.loadData(), payload)
        result.cachePayload?.cleanup()
    }

    func testStartupLegObservationCapsThirdStrictRelayLegAndRejectsUnverifiedHeader() async throws {
        let totalLength = 96 * 1024
        let prefixLength = 32 * 1024
        let payload = makeDeterministicPayload(length: totalLength)
        let range = HTTPByteRange(start: 0, endInclusive: Int64(totalLength - 1))
        let cdnA = URL(string: "https://upos-sz-mirrorali.bilivideo.com/fixture.m4s")!
        let cdnB = URL(string: "https://upos-sz-mirrorhw.bilivideo.com/fixture.m4s")!
        // A responds with the wrong strong ETag (its body must never be read).
        // B has the correct identity but its body ends early. B retries the exact tail.
        let transport = ScriptedRangeTransport(fullPayload: payload,
            strongETags: ["\"wrong\"", "\"expected\"", "\"expected\""]) { request, attempt in
            switch attempt {
            case 0:
                XCTAssertEqual(request.url, cdnA)
                XCTAssertEqual(Self.parseRequestRange(request), range)
                return .chunks([payload], terminalError: nil)
            case 1:
                XCTAssertEqual(request.url, cdnB)
                XCTAssertEqual(Self.parseRequestRange(request), range)
                return .chunks([Data(payload.prefix(prefixLength))], terminalError: nil)
            default:
                XCTAssertEqual(attempt, 2)
                XCTAssertEqual(request.url, cdnB)
                XCTAssertEqual(Self.parseRequestRange(request),
                    HTTPByteRange(start: Int64(prefixLength), endInclusive: range.endInclusive))
                return .chunks([Data(payload.dropFirst(prefixLength))], terminalError: nil)
            }
        }
        let header = Data("HTTP/1.1 206 Partial Content\r\nContent-Length: \(totalLength)\r\n\r\n".utf8)
        let sink = RecordingRangeSink()
        let diagnostic = StartupLegRecorder()
        let rejectedPrimary = OSAllocatedUnfairLock(initialState: false)
        let identity = HLSRemoteIdentityPolicy(
            expectedTotalLength: Int64(totalLength), expectedStrongETag: "\"expected\"",
            isCandidateRejectedInEpoch: { url, _ in url == cdnA && rejectedPrimary.withLock { $0 } },
            onDeterministicIdentityFailure: { url, _, _ in
                if url == cdnA { rejectedPrimary.withLock { $0 = true } }
            })
        let result = try await HLSRemoteRangeStreamer.streamResilient(
            range: range, from: cdnA, fallbackURLs: [cdnB], headers: [:],
            responseHeader: header, sink: sink, cacheLimit: 0, closesConnection: true,
            transferSnapshot: .startupDefault, environment: wifiEnv,
            paceMeter: HLSTransferPaceMeter(), transport: transport,
            identityPolicy: identity,
            onStartupLegObservation: { diagnostic.append($0) })

        XCTAssertEqual(result.resumedCount, 2)
        XCTAssertEqual(result.finalSourceURL, cdnB)
        XCTAssertTrue(rejectedPrimary.withLock { $0 })
        XCTAssertEqual(transport.recordedRanges.count, 3)
        XCTAssertEqual(result.bytesReceived, totalLength)
        XCTAssertEqual(sink.collectedData(), header + payload)

        let observed = diagnostic.observations
        XCTAssertEqual(observed.map(\.legIndex), [1, 2, 2])
        XCTAssertEqual(observed.map(\.phase), [.terminal, .firstByte, .terminal])
        let rejected = try XCTUnwrap(observed.first)
        XCTAssertNil(rejected.headerValidatedMilliseconds)
        XCTAssertEqual(rejected.receivedBytes, 0)
        XCTAssertFalse(rejected.observedEOF)
        XCTAssertFalse(rejected.succeeded)
        XCTAssertFalse(rejected.cleanExactEOF)
        XCTAssertFalse(rejected.shortEOF)
        let shortBody = try XCTUnwrap(observed.last)
        XCTAssertNotNil(shortBody.headerValidatedMilliseconds)
        XCTAssertEqual(shortBody.receivedBytes, Int64(prefixLength))
        XCTAssertTrue(shortBody.shortEOF)
        XCTAssertFalse(shortBody.cleanExactEOF)
    }

    func testStreamResilientAbortsImmediatelyWhenLocalSinkDisconnects() async {
        let totalLength = 128 * 1024
        let payload = makeDeterministicPayload(length: totalLength)
        let range = HTTPByteRange(start: 0, endInclusive: Int64(totalLength - 1))
        let cdnA = URL(string: "https://upos-sz-mirrorali.bilivideo.com/upgcxcode/localclose.m4s")!
        let cdnB = URL(string: "https://upos-sz-mirrorhw.bilivideo.com/upgcxcode/localclose.m4s")!

        let transport = ScriptedRangeTransport(fullPayload: payload) { _, _ in
            .chunks(
                [
                    Data(payload[0..<(32 * 1024)]),
                    Data(payload[(32 * 1024)..<(64 * 1024)]),
                    Data(payload[(64 * 1024)..<totalLength]),
                ],
                terminalError: nil)
        }

        let header = Data("HTTP/1.1 200 OK\r\nContent-Length: \(totalLength)\r\n\r\n".utf8)
        let failingSink = RecordingRangeSink(failAfterWrites: 2)

        do {
            _ = try await HLSRemoteRangeStreamer.streamResilient(
                range: range, from: cdnA, fallbackURLs: [cdnB], headers: [:], responseHeader: header,
                sink: failingSink, cacheLimit: 4 * 1024 * 1024, startupChunkSize: 32 * 1024,
                closesConnection: false, transferSnapshot: .startupDefault, environment: wifiEnv,
                paceMeter: HLSTransferPaceMeter(), transport: transport, stallCheckIntervalNanoseconds: 25_000_000)
            XCTFail("Expected streamResilient to throw when local sink disconnects")
        } catch let streamError as HLSRangeStreamError {
            XCTAssertFalse(streamError.isRetryable)
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }

        // Must NOT waste any upstream resume request when the local AVPlayer connection closed.
        XCTAssertEqual(transport.recordedRanges.count, 1)
        XCTAssertTrue(failingSink.wasClosed)
    }

    func testParallelChunkPolicyStaysSingleStreamOnHealthyFastNetworkAndActivatesWhenThrottledOr4K() {
        let range2MB = HTTPByteRange(start: 0, endInclusive: 2 * 1024 * 1024 - 1)
        let range4MB = HTTPByteRange(start: 0, endInclusive: 4 * 1024 * 1024 - 1)
        let smallRange = HTTPByteRange(start: 0, endInclusive: 512 * 1024 - 1)

        let healthySnap = HLSPlaybackTransferSnapshot(
            bufferAheadSeconds: 18, playbackRate: 1.0, isSeeking: false, isStartupPending: false, updatedAt: 0)
        let startupSnap = HLSPlaybackTransferSnapshot.startupDefault
        let fastPace = HLSTransferPaceMeter.State(
            connectionBytesPerSecond: 12 * 1024 * 1024, recentTransferMilliseconds: 180, sampleCount: 5)
        let slowPace = HLSTransferPaceMeter.State(
            connectionBytesPerSecond: 1_100_000, recentTransferMilliseconds: 1200, sampleCount: 4)
        let cellularSlowPace = HLSTransferPaceMeter.State(
            connectionBytesPerSecond: 650_000, recentTransferMilliseconds: 1800, sampleCount: 4)

        // Audio and small ranges never split.
        XCTAssertNil(
            HLSParallelChunkPolicy.plan(
                range: range4MB, sourceURLCount: 3, trackBitrateBps: 12_000_000, paceState: slowPace,
                snapshot: startupSnap, environment: wifiEnv, isAudio: true))
        XCTAssertNil(
            HLSParallelChunkPolicy.plan(
                range: smallRange, sourceURLCount: 3, trackBitrateBps: 12_000_000, paceState: slowPace,
                snapshot: startupSnap, environment: wifiEnv, isAudio: false))

        // Fast domestic Wi-Fi stays single-stream (zero extra connection overhead).
        XCTAssertNil(
            HLSParallelChunkPolicy.plan(
                range: range4MB, sourceURLCount: 3, trackBitrateBps: 12_000_000, paceState: fastPace,
                snapshot: healthySnap, environment: wifiEnv, isAudio: false))

        // Throttled Wi-Fi activates 2-3 contiguous head-first pieces.
        let throttledPlan = HLSParallelChunkPolicy.plan(
            range: range2MB, sourceURLCount: 3, trackBitrateBps: 12_000_000, paceState: slowPace,
            snapshot: startupSnap, environment: wifiEnv, isAudio: false)
        XCTAssertNotNil(throttledPlan)
        if let plan = throttledPlan {
            XCTAssertEqual(plan.maxConcurrency, 3)
            XCTAssertEqual(plan.pieces.first?.length, HLSParallelChunkPolicy.urgentHeadPieceBytes)
            XCTAssertEqual(plan.pieces.first?.start, range2MB.start)
            XCTAssertEqual(plan.pieces.last?.endInclusive, range2MB.endInclusive)
            for idx in 1..<plan.pieces.count {
                XCTAssertEqual(plan.pieces[idx].start, plan.pieces[idx - 1].endInclusive + 1)
            }
        }

        // Large 4K segment on multi-CDN during startup activates even before pace is measured.
        let unmeasured4KPlan = HLSParallelChunkPolicy.plan(
            range: range4MB, sourceURLCount: 2, trackBitrateBps: 16_000_000, paceState: .init(),
            snapshot: startupSnap, environment: wifiEnv, isAudio: false)
        XCTAssertNotNil(unmeasured4KPlan)
        XCTAssertEqual(unmeasured4KPlan?.maxConcurrency, 2)

        // Cellular stays single-stream unless severely throttled below bitrate, then caps at 2.
        XCTAssertNil(
            HLSParallelChunkPolicy.plan(
                range: range4MB, sourceURLCount: 3, trackBitrateBps: 8_000_000, paceState: fastPace,
                snapshot: startupSnap, environment: cellularEnv, isAudio: false))
        let cellularPlan = HLSParallelChunkPolicy.plan(
            range: range2MB, sourceURLCount: 3, trackBitrateBps: 8_000_000, paceState: cellularSlowPace,
            snapshot: healthySnap, environment: cellularEnv, isAudio: false)
        XCTAssertEqual(cellularPlan?.maxConcurrency, 2)

        // Low power & constrained networks never split.
        XCTAssertNil(
            HLSParallelChunkPolicy.plan(
                range: range4MB, sourceURLCount: 3, trackBitrateBps: 12_000_000, paceState: slowPace,
                snapshot: startupSnap, environment: lowPowerWifiEnv, isAudio: false))
        XCTAssertNil(
            HLSParallelChunkPolicy.plan(
                range: range4MB, sourceURLCount: 3, trackBitrateBps: 12_000_000, paceState: slowPace,
                snapshot: startupSnap, environment: constrainedEnv, isAudio: false))
    }

    func testParallelRangePolicyExclusionRetriesAllowedAlternateWithoutStallPenalty() async throws {
        let payload=makeDeterministicPayload(length:1024)
        let range=HTTPByteRange(start:0,endInclusive:1023)
        let plan=HLSParallelChunkPlan(pieces:[range],maxConcurrency:1)
        let first=try XCTUnwrap(URL(string:"https://upos-sz-mirrorali.bilivideo.com/fixture"))
        let next=try XCTUnwrap(URL(string:"https://upos-sz-mirrorhw.bilivideo.com/fixture"))
        let transport=ScriptedRangeTransport(fullPayload:payload){request,attempt in
            if attempt==0 {
                XCTAssertEqual(request.url,first)
                return .chunks([],terminalError:HLSBridgeRemoteFailure.excludedMCDN(statusCode:302))
            }
            XCTAssertEqual(request.url,next)
            return .chunks([payload],terminalError:nil)
        }
        let sink=RecordingRangeSink(),header=Data("fixture-header".utf8)
        let result=try await HLSRemoteRangeStreamer.streamParallel(range:range,plan:plan,from:[first,next],headers:[:],responseHeader:header,
            sink:sink,cacheLimit:4096,closesConnection:false,transferSnapshot:.startupDefault,environment:wifiEnv,
            paceMeter:HLSTransferPaceMeter(),transport:transport,stallCheckIntervalNanoseconds:25_000_000)
        XCTAssertEqual(result.finalSourceURL,next)
        XCTAssertEqual(result.resumedCount,1)
        XCTAssertTrue(result.stalledURLs.isEmpty,"policy-denied redirect is not a host stall")
        XCTAssertEqual(Data(sink.collectedData().dropFirst(header.count)),payload)
        result.cachePayload?.cleanup()
    }

    func testStreamParallelDeliversOutOfOrderPiecesInExactOrderAndRetriesFailedPieceAcrossCDNs() async throws {
        let totalLength = 512 * 1024
        let payload = makeDeterministicPayload(length: totalLength)
        let range = HTTPByteRange(start: 0, endInclusive: Int64(totalLength - 1))
        let pieces: [HTTPByteRange] = [
            HTTPByteRange(start: 0, endInclusive: 128 * 1024 - 1),
            HTTPByteRange(start: 128 * 1024, endInclusive: 256 * 1024 - 1),
            HTTPByteRange(start: 256 * 1024, endInclusive: 384 * 1024 - 1),
            HTTPByteRange(start: 384 * 1024, endInclusive: 512 * 1024 - 1),
        ]
        let plan = HLSParallelChunkPlan(pieces: pieces, maxConcurrency: 3)
        let cdnA = URL(string: "https://upos-sz-mirrorali.bilivideo.com/upgcxcode/par.m4s")!
        let cdnB = URL(string: "https://upos-sz-mirrorhw.bilivideo.com/upgcxcode/par.m4s")!
        let piece3FailedOnce = OSAllocatedUnfairLock(initialState: false)

        let transport = ScriptedRangeTransport(fullPayload: payload) { request, _ in
            let reqRange = Self.parseRequestRange(request)
            let start = Int(reqRange.start)
            let endExclusive = Int(reqRange.endInclusive) + 1
            let slice = Data(payload[start..<endExclusive])

            // Piece 0 arrives slower than Pieces 1 & 2 to force out-of-order completion.
            if start == 0 {
                return .delayedChunks([slice], delayMilliseconds: 45, terminalError: nil)
            }
            // Piece 3 fails on first attempt (CDN B) and succeeds on retry (CDN A).
            if start == 384 * 1024 {
                let firstFailure = piece3FailedOnce.withLock { failed -> Bool in
                    if !failed {
                        failed = true
                        return true
                    }
                    return false
                }
                if firstFailure {
                    return .chunks([], terminalError: URLError(.networkConnectionLost))
                }
            }
            return .chunks([slice], terminalError: nil)
        }

        let header = Data("HTTP/1.1 200 OK\r\nContent-Length: \(totalLength)\r\n\r\n".utf8)
        let sink = RecordingRangeSink()

        let result = try await HLSRemoteRangeStreamer.streamParallel(
            range: range, plan: plan, from: [cdnA, cdnB], headers: [:], responseHeader: header,
            sink: sink, cacheLimit: 4 * 1024 * 1024, closesConnection: false,
            transferSnapshot: .startupDefault, environment: wifiEnv, paceMeter: HLSTransferPaceMeter(),
            transport: transport, stallCheckIntervalNanoseconds: 25_000_000)

        XCTAssertEqual(result.bytesReceived, totalLength)
        XCTAssertEqual(result.resumedCount, 1)
        XCTAssertEqual(result.stalledURLs.count, 1)
        XCTAssertTrue(result.keptConnectionAlive)

        let written = sink.collectedData()
        XCTAssertEqual(written.prefix(header.count), header)
        XCTAssertEqual(Data(written.dropFirst(header.count)), payload)
        XCTAssertEqual(try result.cachePayload?.loadData(), payload)
        result.cachePayload?.cleanup()
    }

    func testVideoOpenRangeHandoffPermitsFairThermalAndRejectsElevatedOrCritical() {
        let selection = SharedDeclaredPlaybackNetworkSelection(
            mode: "automatic", customHost: nil, protocolFamily: "http2", excludeBiliMCDN: true)
        let scope = PlaybackCDNRouteHealthScope(
            networkClass: "wifi", networkGeneration: NetworkPathSnapshot.shared.networkGeneration)
        let fairEnv = PlaybackEnvironment(
            networkClass: .wifi, isLowPowerModeEnabled: false,
            isThermallyConstrained: false, thermalPressure: .fair)
        let seriousEnv = PlaybackEnvironment(
            networkClass: .wifi, isLowPowerModeEnabled: false,
            isThermallyConstrained: true, thermalPressure: .elevated)
        let criticalEnv = PlaybackEnvironment(
            networkClass: .wifi, isLowPowerModeEnabled: false,
            isThermallyConstrained: true, thermalPressure: .critical)

        if !NetworkPathSnapshot.shared.usesCellular && NetworkPathSnapshot.shared.networkUnavailable != true {
            XCTAssertTrue(MPVVideoOpenRangeHandoff.permitsPath(scope: scope, selection: selection, environment: fairEnv))
        }
        XCTAssertFalse(MPVVideoOpenRangeHandoff.permitsPath(scope: scope, selection: selection, environment: seriousEnv))
        XCTAssertFalse(MPVVideoOpenRangeHandoff.permitsPath(scope: scope, selection: selection, environment: criticalEnv))
    }

    func testSharedAudioStartupStateAcceptsMobileExperimentalRelayOwner() throws {
        let expiry = Int(Date().timeIntervalSince1970) + 3600
        let rawAudio = URL(string: "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/audio-mobile-1145.m4s?deadline=\(expiry)")!
        let segBase = try JSONDecoder().decode(
            DASHSegmentBase.self,
            from: Data("{\"initialization\":\"0-999\",\"index_range\":\"1000-2000\"}".utf8))
        let stream = DASHStream(
            id: 30280,
            url: rawAudio,
            backupURLs: [],
            bandwidth: 192_000,
            codecs: "mp4a.40.2",
            codecid: nil,
            width: nil,
            height: nil,
            frameRate: nil,
            mimeType: "audio/mp4",
            segmentBase: segBase)
        let sourceScope = PlaybackSourceContextScope(accountScope: "mid:1", networkGeneration: 1)
        let relayScope = MPVStableVideoRangeRelayScope(
            sessionID: "BV1MobileTest-42", accountScope: "mid:1",
            representationID: MPVStableVideoRangeRelay.experimentalAudioRepresentationID(stream),
            approvedURLs: [rawAudio], isAutomaticSelection: true, routeSummary: nil)
        let owner = MPVAudioRelayBindingExperiment.Owner(
            attempt: .mobile(42), seekEpoch: 0, mediaBVID: "BV1MobileTest", cid: 12345,
            sourceScope: sourceScope, relayScope: relayScope, selectedAudio: stream,
            reusableUntil: Date().addingTimeInterval(3600))
        let receipt = SharedAudioAttemptReceipt(admitted: [rawAudio])
        var state = SharedAudioStartupState()
        state.begin(
            mediaURL: "http://127.0.0.1:50000/video.m4s", primary: nil,
            deferred: rawAudio.absoluteString, fallback: [], outerBudget: 6.7,
            isPrimary: true, receipt: receipt)
        let now = DispatchTime.now()
        state.loadStart = now
        state.markInitialLoadSubmitted()
        guard case .attachDeferred(let deferred) = state.reduce(.fileLoaded(selected: false, now: now)) else {
            return XCTFail("Expected attachDeferred")
        }
        XCTAssertEqual(deferred, rawAudio.absoluteString)
        let localToken = URL(string: "http://127.0.0.1:50000/mpv-audio/mobile-token.m4s")!
        let effect = state.beginExperimentalRelay(
            owner: owner, current: owner, token: localToken, now: now, enabled: true,
            authorizesAudioToken: { url, candidate in url == localToken && candidate == owner })
        guard case .submitLocal(let admittedToken, let cmdID) = effect else {
            return XCTFail("Expected submitLocal for mobile owner, got \(effect)")
        }
        XCTAssertEqual(admittedToken, localToken)
        XCTAssertGreaterThan(cmdID, 0)
    }

    func testPrecheckPreservesDeferredPrimaryForOpenAudioWhenPeerFinishedFirst() async {
        let first = URL(string: "https://upos-sz-mirrorali.bilivideo.com/upgcxcode/sf12-peer-a.m4s")!
        let second = URL(string: "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/sf12-peer-b.m4s")!
        let evidence = MPVAudioStartupPrecheck.FirstByteEvidence()
        let outcome = await MPVAudioStartupPrecheck.run(
            runnableURLs: [first, second],
            knownFailedURLs: [],
            firstByteEvidence: evidence,
            sameTrackBackupURLs: Set([first, second]),
            excludeBiliMCDN: true,
            preferDeferredPrimaryForOpenAudio: true,
            probe: { url in
                if url == first {
                    return .unconfirmed
                }
                try? await Task.sleep(for: .milliseconds(25))
                return .playable
            })
        XCTAssertEqual(outcome.deferredInitialPrimary, second.absoluteString)
        XCTAssertTrue(outcome.audioFiles.isEmpty)
        XCTAssertFalse(outcome.allConfirmedUnavailable)
    }

    private func makeDeterministicPayload(length: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: length)
        for index in 0..<length {
            bytes[index] = UInt8((index &* 31 &+ (index >> 8) &* 17) & 0xFF)
        }
        return Data(bytes)
    }

    private static func parseRequestRange(_ request: URLRequest) -> HTTPByteRange {
        let header = request.value(forHTTPHeaderField: "Range") ?? ""
        let raw = header.replacingOccurrences(of: "bytes=", with: "")
        return HTTPByteRange(rawValue: raw)!
    }

    private func rawLocalGET(_ url: URL, range: String) async throws -> RawLoopbackHTTPClient.Response {
        let client = try RawLoopbackHTTPClient(url: url)
        try await client.connect()
        defer { client.close() }
        return try await client.sendAndReceive(rangeHeader: range)
    }
}

private final class AsyncGate: @unchecked Sendable {
    private struct State {
        var opened = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }
    private let lock = OSAllocatedUnfairLock(initialState: State())

    func open() {
        let waiters = lock.withLock { state -> [CheckedContinuation<Void, Never>] in
            guard !state.opened else { return [] }
            state.opened = true
            let list = state.waiters
            state.waiters.removeAll()
            return list
        }
        waiters.forEach { $0.resume() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let immediate = lock.withLock { state -> Bool in
                if state.opened { return true }
                state.waiters.append(continuation)
                return false
            }
            if immediate { continuation.resume() }
        }
    }
}

/// A real read-only loopback Range server, strictly bound to 127.0.0.1
/// by the production endpoint policy. First blackholed request sends one
/// verified prefix, later attempts only valid 206 headers; restore affects
/// new requests only. No DNS, external traffic or host-network mutation.
nonisolated private final class PathSatisfiedBlackholeRangeServer:@unchecked Sendable {
    static let etag="\"blackhole-fixture-v1\""
    static let verifiedPrefix=8192
    struct Observation:Sendable {let path:String;let range:String}
    private let listener:NWListener
    private let payload:Data
    private let queue=DispatchQueue(label:"cc.bili.tests.path-satisfied-blackhole")
    private struct State {var healthy=false;var observations=[Observation]();var baseURL:URL?}
    private let state=OSAllocatedUnfairLock(initialState:State())
    private var connections:[NWConnection]=[] // serial queue only
    init(payload:Data)throws {
        self.payload=payload
        listener=try NWListener(using:HLSLoopbackEndpointPolicy.tcpListenerParameters(),on:.any)
    }
    func start()async throws {
        try await withCheckedThrowingContinuation{(continuation:CheckedContinuation<Void,Error>) in
            let completed=OSAllocatedUnfairLock(initialState:false)
            listener.stateUpdateHandler={[weak self] status in
                switch status {
                case .ready:
                    guard completed.withLock({value in if value{return false};value=true;return true}) else{return}
                    guard let self,let port=self.listener.port,let base=URL(string:"http://127.0.0.1:\(port.rawValue)") else{
                        continuation.resume(throwing:URLError(.cannotConnectToHost));return
                    }
                    self.state.withLock{$0.baseURL=base};continuation.resume()
                case .failed(let error):
                    if completed.withLock({value in if value{return false};value=true;return true}){continuation.resume(throwing:error)}
                default:break
                }
            }
            listener.newConnectionHandler={[weak self] connection in
                guard let self else{connection.cancel();return}
                self.connections.append(connection);connection.start(queue:self.queue)
                self.receive(connection,accumulated:Data())
            }
            listener.start(queue:queue)
        }
    }
    func url(_ path:String)->URL{state.withLock{$0.baseURL!}.appendingPathComponent(path)}
    func snapshot()->[Observation]{state.withLock{$0.observations}}
    func restore(){state.withLock{$0.healthy=true}}
    func stop(){queue.sync{listener.cancel();connections.forEach{$0.cancel()};connections.removeAll()}}
    private func receive(_ connection:NWConnection,accumulated:Data){
        connection.receive(minimumIncompleteLength:1,maximumLength:4096){[weak self,weak connection] data,_,complete,error in
            guard let self,let connection else{return}
            guard error==nil,!complete || data != nil else{connection.cancel();return}
            var accumulated=accumulated;accumulated.append(data ?? Data())
            guard accumulated.count<=16_384 else{connection.cancel();return}
            guard let end=accumulated.range(of:Data("\r\n\r\n".utf8)) else{self.receive(connection,accumulated:accumulated);return}
            guard let text=String(data:accumulated[..<end.lowerBound],encoding:.utf8) else{connection.cancel();return}
            let lines=text.components(separatedBy:"\r\n")
            let request=lines.first?.split(separator:" ") ?? []
            guard request.count>=2,request[0]=="GET",
                  let line=lines.first(where:{$0.lowercased().hasPrefix("range:")}),
                  let colon=line.firstIndex(of:":") else{connection.cancel();return}
            let range=String(line[line.index(after:colon)...]).trimmingCharacters(in:.whitespaces)
            guard range.hasPrefix("bytes="),let separator=range.firstIndex(of:"-"),
                  let start=Int(range[range.index(range.startIndex,offsetBy:6)..<separator]),
                  let endByte=Int(range[range.index(after:separator)...]),start>=0,endByte>=start,endByte<self.payload.count else{
                connection.cancel();return
            }
            let admission=self.state.withLock{v -> (healthy:Bool,first:Bool) in
                let first=v.observations.isEmpty;v.observations.append(.init(path:String(request[1]),range:range));return(v.healthy,first)
            }
            let headers="HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(start)-\(endByte)/\(self.payload.count)\r\nContent-Length: \(endByte-start+1)\r\nETag: \(Self.etag)\r\nContent-Type: application/octet-stream\r\nConnection: close\r\n\r\n"
            var response=Data(headers.utf8)
            if admission.healthy {response.append(self.payload[start...endByte])}
            else if admission.first {response.append(self.payload[start..<min(endByte+1,start+Self.verifiedPrefix)])}
            connection.send(content:response,completion:.contentProcessed{error in
                if admission.healthy || error != nil{connection.cancel()}
                // Blackholed connections stay silent; client's production watchdog cancels.
            })
        }
    }
}

private final class RecordingRangeSink: HLSRangeOutputSink, @unchecked Sendable {
    private struct State {
        var data = Data()
        var writes = 0
        var closed = false
    }
    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let failAfterWrites: Int?
    private let cancelAfterWrites:Int?
    private let failure:Error

    init(failAfterWrites:Int?=nil,cancelAfterWrites:Int?=nil,failure:Error=HLSRangeLocalConnectionFailure.brokenPipe) {
        self.failAfterWrites=failAfterWrites;self.cancelAfterWrites=cancelAfterWrites;self.failure=failure
    }

    func write(_ data: Data) async throws {
        let shouldFail = lock.withLock { state -> Bool in
            state.writes += 1
            if let limit = failAfterWrites, state.writes > limit { return true }
            state.data.append(data)
            return false
        }
        if shouldFail {throw failure}
        if let cancelAfterWrites,lock.withLock({$0.writes==cancelAfterWrites}) {withUnsafeCurrentTask{$0?.cancel()}}
    }

    func close() {
        lock.withLock { $0.closed = true }
    }

    func collectedData() -> Data { lock.withLock { $0.data } }
    var wasClosed: Bool { lock.withLock { $0.closed } }
}

private final class ThrowingRangeCache:HLSRangeCacheCollecting,@unchecked Sendable {
    private let state=OSAllocatedUnfairLock(initialState:(appends:0,cancelled:false))
    private let failFinish:Bool
    init(failFinish:Bool){self.failFinish=failFinish}
    func append(_ chunk:Data)throws {
        state.withLock{$0.appends+=1}
        if !failFinish {throw URLError(.networkConnectionLost)}
    }
    func finish()throws->VideoRangeStreamCachePayload? {throw URLError(.networkConnectionLost)}
    func cancel(){state.withLock{$0.cancelled=true}}
    var appendCount:Int{state.withLock{$0.appends}}
    var wasCancelled:Bool{state.withLock{$0.cancelled}}
}

private enum HLSRangeLocalConnectionFailure: Error { case brokenPipe }

private struct ReanchorFixtureReply: Sendable {
    let statusCode: Int
    let totalLength: Int?
    let etag: String?
    let contentEncoding: String?
    let chunks: [Data]
    let terminalError: Error?

    init(
        statusCode: Int = 206, totalLength: Int? = nil, etag: String? = nil,
        contentEncoding: String? = nil, chunks: [Data] = [], terminalError: Error? = nil
    ) {
        self.statusCode = statusCode
        self.totalLength = totalLength
        self.etag = etag
        self.contentEncoding = contentEncoding
        self.chunks = chunks
        self.terminalError = terminalError
    }
}

private struct ReanchorFixtureContext: Sendable {
    let url: URL
    let rangeHeader: String
    let range: HTTPByteRange
    let ifRange: String?
    let attempt: Int
    let urlAttempt: Int
}

private func reanchorStrict206(
    _ context: ReanchorFixtureContext, payload: Data, etag: String?,
    totalLength: Int? = nil, contentEncoding: String? = nil
) -> ReanchorFixtureReply {
    let total = totalLength ?? payload.count
    let lastByte = Int64(max(total - 1, 0))
    let start = max(0, min(context.range.start, lastByte))
    let requestedEnd = context.range.endInclusive == .max
        ? lastByte
        : min(context.range.endInclusive, lastByte)
    let end = max(start, requestedEnd)
    let bodyStart = Int(start)
    let bodyEnd = min(Int(end) + 1, payload.count)
    let body = bodyStart < bodyEnd ? Data(payload[bodyStart..<bodyEnd]) : Data()
    return ReanchorFixtureReply(
        statusCode: 206, totalLength: total, etag: etag,
        contentEncoding: contentEncoding, chunks: [body])
}

private func reanchorPartial206(
    _ context: ReanchorFixtureContext, payload: Data, etag: String?,
    prefixLength: Int, terminalError: Error
) -> ReanchorFixtureReply {
    let full = reanchorStrict206(context, payload: payload, etag: etag)
    let partial = Data((full.chunks.first ?? Data()).prefix(prefixLength))
    return ReanchorFixtureReply(
        statusCode: 206, totalLength: payload.count, etag: etag,
        chunks: [partial], terminalError: terminalError)
}

private final class ReanchorFixtureTransport: HLSRemoteRangeTransport, @unchecked Sendable {
    private struct State {
        var attempts = 0
        var perURLAttempts: [URL: Int] = [:]
        var observations: [ReanchorFixtureContext] = []
    }

    private final class Stream: HLSRemoteRangeTransportStream, @unchecked Sendable {
        let urlResponse: URLResponse
        let chunks: AsyncThrowingStream<Data, Error>
        private let continuation: AsyncThrowingStream<Data, Error>.Continuation
        private let cancelled = OSAllocatedUnfairLock(initialState: false)
        private var producerTask: Task<Void, Never>?

        init(response: URLResponse, pieces: [Data], terminalError: Error?) {
            self.urlResponse = response
            var continuation: AsyncThrowingStream<Data, Error>.Continuation?
            self.chunks = AsyncThrowingStream(Data.self) { continuation = $0 }
            self.continuation = continuation!
            self.producerTask = Task { [weak self] in
                guard let self else { return }
                for piece in pieces {
                    if self.isCancelled { return }
                    self.continuation.yield(piece)
                    try? await Task.sleep(for: .milliseconds(5))
                }
                if self.isCancelled { return }
                if let terminalError {
                    self.continuation.finish(throwing: terminalError)
                } else {
                    self.continuation.finish()
                }
            }
        }

        private var isCancelled: Bool { cancelled.withLock { $0 } }

        func response() async throws -> URLResponse {
            if isCancelled { throw URLError(.cancelled) }
            return urlResponse
        }

        func cancel() {
            let first = cancelled.withLock { state -> Bool in
                guard !state else { return false }
                state = true
                return true
            }
            guard first else { return }
            producerTask?.cancel()
            continuation.finish(throwing: URLError(.cancelled))
        }
    }

    private let handler: @Sendable (ReanchorFixtureContext) -> ReanchorFixtureReply
    private let state = OSAllocatedUnfairLock(initialState: State())

    var observations: [ReanchorFixtureContext] { state.withLock { $0.observations } }

    init(handler: @escaping @Sendable (ReanchorFixtureContext) -> ReanchorFixtureReply) {
        self.handler = handler
    }

    func start(request: URLRequest) -> any HLSRemoteRangeTransportStream {
        let url = request.url!
        let rangeHeader = request.value(forHTTPHeaderField: "Range") ?? "bytes=0-"
        let range = HTTPByteRange(httpHeaderValue: rangeHeader) ?? HTTPByteRange(start: 0, endInclusive: .max)
        let ifRange = request.value(forHTTPHeaderField: "If-Range")
        let context = state.withLock { state -> ReanchorFixtureContext in
            let urlAttempt = state.perURLAttempts[url, default: 0]
            state.perURLAttempts[url] = urlAttempt + 1
            let attempt = state.attempts
            state.attempts += 1
            let context = ReanchorFixtureContext(
                url: url, rangeHeader: rangeHeader, range: range, ifRange: ifRange,
                attempt: attempt, urlAttempt: urlAttempt)
            state.observations.append(context)
            return context
        }
        let reply = handler(context)
        var headers = ["Content-Type": "video/mp4", "Accept-Ranges": "bytes"]
        if let etag = reply.etag { headers["ETag"] = etag }
        if let contentEncoding = reply.contentEncoding { headers["Content-Encoding"] = contentEncoding }
        if reply.statusCode == 206 {
            let total = Int64(reply.totalLength ?? 0)
            let resolved = range.clamped(toLength: total) ?? range
            headers["Content-Range"] = "bytes \(resolved.start)-\(resolved.endInclusive)/\(total)"
            headers["Content-Length"] = "\(resolved.length)"
        } else if reply.statusCode == 200, let totalLength = reply.totalLength {
            headers["Content-Length"] = "\(totalLength)"
        } else {
            headers["Content-Length"] = "0"
        }
        let response = HTTPURLResponse(
            url: url, statusCode: reply.statusCode, httpVersion: "HTTP/1.1", headerFields: headers)!
        return Stream(response: response, pieces: reply.chunks, terminalError: reply.terminalError)
    }
}

private final class RawLoopbackHTTPClient: @unchecked Sendable {
    struct Response: Sendable {
        let statusCode: Int
        let headers: [String: String]
        let body: Data
    }

    private let connection: NWConnection
    private let path: String
    private let queue = DispatchQueue(label: "cc.bili.tests.raw-loopback-get")

    init(url: URL) throws {
        guard let port = url.port, let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            throw URLError(.badURL)
        }
        self.path = url.path.isEmpty ? "/" : url.path
        self.connection = NWConnection(host: .ipv4(.loopback), port: nwPort, using: .tcp)
    }

    func connect() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let lock = NSLock()
            var resumed = false
            connection.stateUpdateHandler = { state in
                lock.lock()
                defer { lock.unlock() }
                guard !resumed else { return }
                switch state {
                case .ready:
                    resumed = true
                    continuation.resume()
                case .failed(let error):
                    resumed = true
                    continuation.resume(throwing: error)
                case .cancelled:
                    resumed = true
                    continuation.resume(throwing: CancellationError())
                case .waiting(let error):
                    resumed = true
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }

    func close() {
        connection.cancel()
    }

    func sendAndReceive(rangeHeader: String) async throws -> Response {
        let request = "GET \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\nRange: \(rangeHeader)\r\nConnection: close\r\n\r\n"
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: Data(request.utf8), completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
        var raw = Data()
        while true {
            let (data, isComplete, error) = await receiveChunk()
            if let data, !data.isEmpty { raw.append(data) }
            if let error {
                if raw.isEmpty { throw error }
                break
            }
            if isComplete { break }
        }
        return try Self.parse(raw)
    }

    private func receiveChunk() async -> (Data?, Bool, NWError?) {
        await withCheckedContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, isComplete, error in
                continuation.resume(returning: (data, isComplete, error))
            }
        }
    }

    private static func parse(_ raw: Data) throws -> Response {
        let delimiter = Data("\r\n\r\n".utf8)
        guard let headerRange = raw.range(of: delimiter),
              let headerText = String(data: raw[..<headerRange.lowerBound], encoding: .utf8)
        else { throw URLError(.cannotParseResponse) }
        let lines = headerText.components(separatedBy: "\r\n")
        let statusParts = (lines.first ?? "").split(separator: " ")
        guard statusParts.count >= 2, let statusCode = Int(statusParts[1]) else {
            throw URLError(.cannotParseResponse)
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }
        return Response(
            statusCode: statusCode, headers: headers, body: Data(raw[headerRange.upperBound...]))
    }
}

private final class ScriptedRangeTransport: HLSRemoteRangeTransport, @unchecked Sendable {
    enum Behavior: Sendable {
        case chunks([Data], terminalError: Error?)
        case delayedChunks([Data], delayMilliseconds: Int, terminalError: Error?)
        case stallAfter([Data])
    }

    private final class ScriptedStream: HLSRemoteRangeTransportStream, @unchecked Sendable {
        let urlResponse: URLResponse
        let chunks: AsyncThrowingStream<Data, Error>
        private let continuation: AsyncThrowingStream<Data, Error>.Continuation
        private let cancelled = OSAllocatedUnfairLock(initialState: false)
        private var producerTask: Task<Void, Never>?

        init(response: URLResponse, behavior: Behavior) {
            self.urlResponse = response
            var cont: AsyncThrowingStream<Data, Error>.Continuation?
            self.chunks = AsyncThrowingStream(Data.self) { cont = $0 }
            self.continuation = cont!
            self.producerTask = Task { [weak self] in
                guard let self else { return }
                switch behavior {
                case .chunks(let pieces, let terminalError):
                    for piece in pieces {
                        if self.isCancelled { return }
                        self.continuation.yield(piece)
                        try? await Task.sleep(for: .milliseconds(5))
                    }
                    if self.isCancelled { return }
                    if let terminalError {
                        self.continuation.finish(throwing: terminalError)
                    } else {
                        self.continuation.finish()
                    }
                case .delayedChunks(let pieces, let delayMilliseconds, let terminalError):
                    try? await Task.sleep(for: .milliseconds(delayMilliseconds))
                    for piece in pieces {
                        if self.isCancelled { return }
                        self.continuation.yield(piece)
                        try? await Task.sleep(for: .milliseconds(5))
                    }
                    if self.isCancelled { return }
                    if let terminalError {
                        self.continuation.finish(throwing: terminalError)
                    } else {
                        self.continuation.finish()
                    }
                case .stallAfter(let pieces):
                    for piece in pieces {
                        if self.isCancelled { return }
                        self.continuation.yield(piece)
                        try? await Task.sleep(for: .milliseconds(5))
                    }
                    // Hang indefinitely until cancelled by watchdog!
                    while !self.isCancelled && !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(50))
                    }
                }
            }
        }

        private var isCancelled: Bool { cancelled.withLock { $0 } }

        func response() async throws -> URLResponse {
            if isCancelled { throw URLError(.cancelled) }
            return urlResponse
        }

        func cancel() {
            let first = cancelled.withLock { state -> Bool in
                guard !state else { return false }
                state = true
                return true
            }
            guard first else { return }
            producerTask?.cancel()
            continuation.finish(throwing: URLError(.cancelled))
        }
    }

    private let fullPayload: Data
    private let baseOffset: Int64
    private let strongETags: [String]
    private let handler: @Sendable (URLRequest, Int) -> Behavior
    private let stateLock = OSAllocatedUnfairLock(initialState: (attempts: 0, ranges: [String]()))

    var recordedRanges: [String] { stateLock.withLock { $0.ranges } }

    init(fullPayload: Data, baseOffset: Int64 = 0, strongETags: [String] = [], handler: @escaping @Sendable (URLRequest, Int) -> Behavior) {
        self.fullPayload = fullPayload
        self.baseOffset = baseOffset
        self.strongETags = strongETags
        self.handler = handler
    }

    func start(request: URLRequest) -> any HLSRemoteRangeTransportStream {
        let rangeHeader = request.value(forHTTPHeaderField: "Range") ?? ""
        let attempt = stateLock.withLock { state -> Int in
            let current = state.attempts
            state.attempts += 1
            state.ranges.append(rangeHeader)
            return current
        }
        let raw = rangeHeader.replacingOccurrences(of: "bytes=", with: "")
        let reqRange = HTTPByteRange(rawValue: raw) ?? HTTPByteRange(start: 0, endInclusive: 0)
        let total = baseOffset + Int64(fullPayload.count)
        var headers = ["Content-Range": "bytes \(reqRange.start)-\(reqRange.endInclusive)/\(total)"]
        if strongETags.indices.contains(attempt) { headers["ETag"] = strongETags[attempt] }
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 206,
            httpVersion: "HTTP/1.1",
            headerFields: headers)!
        return ScriptedStream(response: response, behavior: handler(request, attempt))
    }
}


// Observation is asynchronous and Sendable; the fixture does not retain media bodies.
private final class StartupLegRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [HLSRemoteRangeStreamer.StartupLegObservation] = []
    func append(_ value: HLSRemoteRangeStreamer.StartupLegObservation) {
        lock.lock(); defer { lock.unlock() }
        storage.append(value)
    }
    var observations: [HLSRemoteRangeStreamer.StartupLegObservation] {
        lock.lock(); defer { lock.unlock() }
        return storage
    }
}

private final class VideoHandoffFixture:HLSRemoteRangeTransport,@unchecked Sendable {
    enum Failure:Sendable,Equatable {case foreignURL,weakETag,absentETag,unquotedETag,gzipEncoding,partialRange,empty,oversized,negativeStatus,forbidden,unavailable,shortEOF,transportError,stallHeader,partialBodyAfterInitializer,audioCapExceeded}
    let payload:Data
    let failure:Failure?
    let observedNoRedirects:Bool?
    let customResponderURL:URL?
    let beforeResponse:@Sendable ()->Void
    let beforeRelease:@Sendable ()->Void
    let beforeTailRead:(@Sendable ()->Void)?
    let responseDelayNanoseconds:UInt64
    private let state=OSAllocatedUnfairLock(initialState:(ranges:[String](),cancels:0,parked:[Int]()))
    var ranges:[String]{state.withLock{$0.ranges}}
    var cancels:Int{state.withLock{$0.cancels}}
    var parkedLimits:[Int]{state.withLock{$0.parked}}
    init(payload:Data,failure:Failure?=nil,observedNoRedirects:Bool?=true,customResponderURL:URL?=nil,beforeResponse:@escaping @Sendable ()->Void={},
         beforeRelease:@escaping @Sendable ()->Void={},beforeTailRead:(@Sendable ()->Void)?=nil,responseDelayNanoseconds:UInt64=0){
        self.payload=payload;self.failure=failure;self.observedNoRedirects=observedNoRedirects;self.customResponderURL=customResponderURL
        self.beforeResponse=beforeResponse;self.beforeRelease=beforeRelease;self.beforeTailRead=beforeTailRead
        self.responseDelayNanoseconds=responseDelayNanoseconds
    }
    private struct Stream:HLSRemoteRangeTransportStream {
        let header:HTTPURLResponse
        let observedNoRedirects:Bool?
        let chunks:AsyncThrowingStream<Data,Error>
        let beforeResponse:@Sendable ()->Void
        let beforeRelease:@Sendable ()->Void
        let responseError:URLError?
        let headerGate:AsyncStream<Void>?
        let delayGate:AsyncStream<Bool>?
        let cancellation:@Sendable ()->Void
        func response() async throws -> URLResponse{
            beforeResponse()
            if let delayGate{
                var wait=delayGate.makeAsyncIterator()
                if await wait.next() != true { throw CancellationError() }
            }
            if let headerGate{var wait=headerGate.makeAsyncIterator();_=await wait.next();throw CancellationError()}
            if let responseError{throw responseError}
            return header
        }
        func releaseParkedLimit()->Bool{beforeRelease();return true}
        func cancel(){cancellation()}
    }
    func startParked(request:URLRequest,maximumBytes:Int)->(any HLSRemoteRangeTransportStream)? {
        state.withLock{$0.parked.append(maximumBytes)}
        return start(request:request)
    }
    func start(request:URLRequest)->any HLSRemoteRangeTransportStream {
        let range=request.value(forHTTPHeaderField:"Range") ?? ""
        state.withLock{$0.ranges.append(range)}
        let responseURL = failure == .foreignURL
            ? URL(string:"https://upos-sz-mirrorhw.bilivideo.com/foreign")!
            : (customResponderURL ?? request.url!)
        var headerFields:[String:String]=[
            "Content-Range":"bytes 0-\(failure == .partialRange ? payload.count-2:payload.count-1)/\(payload.count)",
            "Content-Length":"\(failure == .partialRange ? payload.count-1:payload.count)",
            "Location":"https://unapproved.invalid/fixture"]
        if failure == .gzipEncoding {
            headerFields["Content-Encoding"] = "gzip"
        }
        if failure != .absentETag {
            switch failure {
            case .weakETag: headerFields["ETag"] = "W/\"video-proof\""
            case .unquotedETag: headerFields["ETag"] = "unquoted-video-proof"
            default: headerFields["ETag"] = "\"video-proof\""
            }
        }
        let response=HTTPURLResponse(url:responseURL,
            statusCode:failure == .negativeStatus ? 302:(failure == .forbidden ? 403:(failure == .unavailable ? 503:206)),httpVersion:"HTTP/1.1",headerFields:headerFields)!
        let chunks:AsyncThrowingStream<Data,Error>
        if let beforeTailRead {
            let reads=OSAllocatedUnfairLock(initialState:0)
            chunks=AsyncThrowingStream(unfolding:{[payload] in
                let read=reads.withLock{value in value+=1;return value}
                switch read{
                case 1:return Data(payload.prefix(64))
                case 2:return Data(payload.dropFirst(64).prefix(960))
                case 3:
                    await Task.yield()
                    beforeTailRead()
                    return Data(payload.dropFirst(1024))
                default:return nil
                }
            })
        }else{chunks=AsyncThrowingStream<Data,Error>{cont in
            if failure == .oversized{cont.yield(Data(repeating:0,count:MPVVideoOpenRangeHandoff.maximumInitialBytes+1))}
            else if failure == .audioCapExceeded{cont.yield(Data(repeating:0,count:HLSAudioTailHandoffExperiment.maximumParkedBytes+1))}
            else if failure != .empty{
                cont.yield(Data(payload.prefix(64)))
                if failure == .partialBodyAfterInitializer {
                    cont.yield(Data(payload.dropFirst(64).prefix(2048-64)))
                }else if failure != .shortEOF{cont.yield(Data(payload.dropFirst(64)))}
            }
            cont.finish()
        }}
        let cancelled=OSAllocatedUnfairLock(initialState:false)
        let headerGate=AsyncStream<Void>.makeStream()
        let delayGate:(stream:AsyncStream<Bool>,continuation:AsyncStream<Bool>.Continuation)? =
            responseDelayNanoseconds > 0 ? AsyncStream<Bool>.makeStream() : nil
        let delayTask:Task<Void,Never>?
        if let delayGate {
            let delayNs = responseDelayNanoseconds
            delayTask = Task.detached {
                do {
                    try await Task.sleep(nanoseconds: delayNs)
                    delayGate.continuation.yield(true)
                    delayGate.continuation.finish()
                } catch {}
            }
        } else {
            delayTask = nil
        }
        return Stream(header:response,observedNoRedirects:observedNoRedirects,chunks:chunks,beforeResponse:beforeResponse,beforeRelease:beforeRelease,
            responseError:failure == .transportError ? URLError(.cannotConnectToHost):nil,
            headerGate:failure == .stallHeader ? headerGate.stream:nil,
            delayGate:delayGate?.stream,cancellation:{[state] in
            if cancelled.withLock({v in guard !v else{return false};v=true;return true}){
                state.withLock{$0.cancels+=1}
                delayTask?.cancel()
                delayGate?.continuation.yield(false)
                delayGate?.continuation.finish()
                headerGate.continuation.finish()
            }
        })
    }
}


#if DEBUG
private nonisolated final class ReferenceDASHAudioFixtureProtocol:URLProtocol,@unchecked Sendable {
    static let requests=OSAllocatedUnfairLock(initialState:[String]())
    override class func canInit(with request:URLRequest)->Bool{true}
    override class func canonicalRequest(for request:URLRequest)->URLRequest{request}
    override func startLoading(){
        guard let url=request.url else{return client?.urlProtocol(self,didFailWithError:URLError(.badURL)) ?? ()}
        let range=request.value(forHTTPHeaderField:"Range") ?? "-"
        Self.requests.withLock{$0.append("\(request.httpMethod ?? "-") \(range)")}
        let accepted=url.host=="upos-sz-mirrorbd.bilivideo.com" &&
            url.path=="/reference-fixture-audio.m4s" && range=="bytes=0-0"
        let response=HTTPURLResponse(url:url,statusCode:accepted ? 206:404,httpVersion:"HTTP/1.1",
            headerFields:accepted ? ["Content-Range":"bytes 0-0/8192","Content-Length":"1","ETag":"\"fixture-audio\"","Accept-Ranges":"bytes","Content-Encoding":"identity"]:["Content-Length":"0"])!
        client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed)
        if accepted{client?.urlProtocol(self,didLoad:Data([66]))}
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading(){}
}
#endif
