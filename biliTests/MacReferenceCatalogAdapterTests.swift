import Foundation
import QuartzCore
import XCTest
#if os(iOS) && !DEBUG
import Security
#endif
#if os(iOS)
import AVFoundation
import CoreVideo
import os
#endif
#if os(macOS)
@testable import CiliciliMac
#else
@testable import bili
#endif

/// Same physical fixture in both native targets. Only transport and the
/// platform's entry adapter differ; the Catalog executor is NOT injected.
@MainActor final class MacReferenceCatalogAdapterTests:XCTestCase {
    private static let bvid="BV17x411w7KC"
    private static let cid=111
    private struct Outcome {
        let plan:MacDeclaredPlaybackPlan
        let trace:DesktopCatalog.ReferenceTrace
        let commit:()->Void
        var authority:SharedReferenceOwnerAuthority?=nil
    }

    private enum CoveredReturnCase { case retired, live, offline }
    private enum PendingCase:Equatable {case dropUnclaimed,supersedeHeld,retryFailure}
    private enum OrdinaryMode:Equatable {case paused,guestRecommendation,guest,manualBase,avPlayerPaused}
    private enum AdvertisedAVFixture:Equatable {case autoCodec,forcedHEVC,progressive}
    private func run(knownCID:Bool,pendingCase:PendingCase?=nil,additionalRoutes:Bool=false,
        ordinaryMode:OrdinaryMode?=nil,declaredRefreshFixture:Bool=false,retireExplicitView:Bool=false,verifySpeculativeAdapter:Bool=false,verifyExplicitReady:Bool=false,advertisedAVFixture:AdvertisedAVFixture?=nil,deferredReconnectFixture:Bool=false,verifyProgressiveRelay:Bool=false,verifyNativeProgressive:Bool=false,verifyHistoryMini:Bool=false,historySystemMini:Bool=false,verifyConfirmedReadyProof:Bool=false,readyRequestedQuality:Int=80,coveredReturn:CoveredReturnCase?=nil) async throws {
        let namespace="cc.bili.tests.mac-reference.\(UUID().uuidString)"
        let defaults=try XCTUnwrap(UserDefaults(suiteName:namespace))
        defer{defaults.removePersistentDomain(forName:namespace)}
        // These transport fixtures are cold-from-start, with history
        // deliberately disabled in their isolated suite. Actual history
        // coordination and late native seek have their own shared fixtures.
        defaults.set(!verifyHistoryMini,forKey:CiliPrivacyStorage.incognito)
        defaults.set(readyRequestedQuality,forKey:SharedPlaybackQualityPreference.preferredKey)
        defaults.set(readyRequestedQuality,forKey:SharedPlaybackQualityPreference.cellularKey)
        let fixtureCodec:VideoCodecPreference = if let advertisedAVFixture {
            advertisedAVFixture == .forcedHEVC ? .forceHEVC : .fallbackWithoutAV1
        }else{.forceH264}
        if advertisedAVFixture != nil,!PlaybackCodecPolicy.canDecodeHEVC{throw XCTSkip("Actual HEVC decode unavailable on this test host")}
        defaults.set(fixtureCodec.rawValue,forKey:VideoCodecPreference.storageKey)
        let configuration=URLSessionConfiguration.ephemeral
        configuration.protocolClasses=[MacReferenceHTTPFixture.self]
        MacReferenceHTTPFixture.reset(holdsViewForWBI:knownCID,advertisedAVFixture:advertisedAVFixture != nil,
            includesProgressive:advertisedAVFixture == .progressive)
        #if os(macOS)
        let account=SessionStore(keychain:.inMemoryOnly(service:namespace))
        try account.saveLoginCookies(["DedeUserID":"310011","SESSDATA":"fixture","bili_jct":"fixture-csrf"],credentialKind:.web)
        let authority=SharedReferenceCatalogAuthority(defaults:defaults,accountPolicy:{
            .init(multiAccountEnabled:true,guestModeEnabled:false,privacyGeneration:0)
        })
        let catalog=DesktopCatalog(account:account,configuration:configuration,historyDefaults:defaults,referenceAuthority:authority)
        #else
        let library=LibraryStore(userDefaults:defaults)
        library.setVideoCodecPreference(fixtureCodec)
        library.setPreferredVideoQuality(readyRequestedQuality)
        library.setPlaybackEnginePreference(ordinaryMode == .avPlayerPaused ? .avPlayer:.mpv)
        library.setVideoDetailAutoplayEnabled(ordinaryMode != .paused && ordinaryMode != .manualBase && ordinaryMode != .avPlayerPaused)
        if ordinaryMode == .manualBase{library.setPlaybackCDNPreference(.baseURL)}
        if ordinaryMode == .guestRecommendation{library.setGuestModeEnabled(true)}
        #if DEBUG
        let account=SessionStore(keychain:.inMemory(service:namespace))
        #else
        // Optimized fixtures use the existing production injection initializer,
        // never a real keychain item or a DEBUG-only helper.
        var items:[String:Data]=[:]
        let operations=KeychainOperations(
            update:{query,attributes in
                guard let key=query[kSecAttrAccount as String] as? String,
                      items[key] != nil else{return errSecItemNotFound}
                items[key]=attributes[kSecValueData as String] as? Data
                return errSecSuccess
            },
            add:{query in
                guard let key=query[kSecAttrAccount as String] as? String else{return errSecParam}
                items[key]=query[kSecValueData as String] as? Data
                return errSecSuccess
            },
            read:{query in
                guard let key=query[kSecAttrAccount as String] as? String,
                      let data=items[key] else{return(errSecItemNotFound,nil)}
                return(errSecSuccess,data)
            },
            delete:{query in
                guard let key=query[kSecAttrAccount as String] as? String else{return errSecParam}
                items[key]=nil;return errSecSuccess
            })
        let account=SessionStore(keychain:KeychainStore(service:namespace,defaults:defaults,operations:operations))
        #endif
        if ordinaryMode != .guest {
            try account.saveLoginCookies(["DedeUserID":"310011","SESSDATA":"fixture","bili_jct":"fixture-csrf"])
        }
        let oldConfiguration=URLSessionConfiguration.ephemeral
        oldConfiguration.protocolClasses=[MacReferenceLegacyTrap.self]
        MacReferenceLegacyTrap.reset()
        let api=BiliAPIClient(session:URLSession(configuration:oldConfiguration),sessionStore:account,
            libraryStore:library,homeRecommendDiagnosticsStore:.shared)
        let coordinator=MobileMacReferenceCoordinator(api:api,transportConfiguration:configuration)
        api.macReferenceCoordinator=coordinator
        let previousFlag=UserDefaults.standard.object(forKey:MacReferencePlaybackMode.enabledKey)
        #if DEBUG
        UserDefaults.standard.set(true,forKey:MacReferencePlaybackMode.enabledKey)
        #else
        // A normal optimized build must admit the real reference owner even
        // with the former opt-in flag explicitly false.
        UserDefaults.standard.set(false,forKey:MacReferencePlaybackMode.enabledKey)
        #endif
        XCTAssertTrue(MacReferencePlaybackMode.isEnabled)
        defer{
            if let previousFlag{UserDefaults.standard.set(previousFlag,forKey:MacReferencePlaybackMode.enabledKey)}
            else{UserDefaults.standard.removeObject(forKey:MacReferencePlaybackMode.enabledKey)}
        }
        let catalog=coordinator.catalog
        let oldSeed=VideoItem(bvid:Self.bvid,aid:170001,title:"fixture",pic:nil,desc:nil,duration:nil,pubdate:nil,owner:nil,stat:nil,cid:Self.cid,pages:nil,dimension:nil)
        let oldAdmission=await VideoPreloadCenter.shared.preloadSpeculativeStartup(oldSeed,api:api,
            preferredQuality:80,cdnPreference:library.effectivePlaybackCDNPreference,intent:.visibleCandidate,
            expectedAccountScope:PlaybackAccountScopeIdentity.make(libraryStore:library,sessionStore:account),source:"referenceFixture")
        XCTAssertEqual(oldAdmission,.declined)
        XCTAssertEqual(MacReferenceLegacyTrap.requestCount,0)
        #endif
        let auth=catalog.snapshot()
        XCTAssertEqual(auth.isLoggedIn,ordinaryMode != .guest)
        MacPersistedWBIKeyStore.save(keys:.init(imgKey:"0123456789abcdef0123456789abcdef",
            subKey:"abcdef0123456789abcdef0123456789"),storedAt:Date(),
            accountScopeKey:MacPersistedWBIKeyStore.accountScopeKey(isLoggedIn:auth.isLoggedIn,accountMID:auth.accountMID),
            userDefaults:defaults)

        #if os(iOS)
        if let coveredReturn {
            let pending = try coordinator.beginPart(video: oldSeed, cid: Self.cid)
            let receipt = try await pending.resolve()
            let plan = try XCTUnwrap(receipt.take(bvid: Self.bvid, cid: Self.cid))
            let context = try XCTUnwrap(ReferencePlaybackContext(
                receipt: receipt, plan: plan, securityOwner: receipt.makeNativeSecurityOwner(api: api)))
            var options = VideoDetailPlaybackOptions.performanceTest
            options.macReferenceReceipt = receipt
            let vm = VideoDetailViewModel(seedVideo: receipt.video, api: api, libraryStore: library,
                sessionStore: account, sponsorBlockService: SponsorBlockService(session: .init(configuration: configuration)),
                playbackOptions: options)
            defer { vm.stopPlaybackForDeallocation() }
            let offline = coveredReturn == .offline
            let variant = offline
                ? PlayVariant(quality: 80, title: "Fixture", videoURL: URL(fileURLWithPath: "/fixture.mp4"),
                    audioURL: nil, videoStream: nil, audioStream: nil, codec: nil, resolution: nil,
                    frameRate: nil, bandwidth: nil, isHDR: false, badge: nil)
                : plan.variant
            let engine = PlayerLifecycleEngineSpy(isPlaying: true)
            engine.snapshotTime = 20.71
            let player = PlayerStateViewModel(videoURL: variant.videoURL, audioURL: variant.audioURL,
                title: "Fixture", referer: "", engine: engine)
            XCTAssertTrue(context.bind(ownerID: player.referencePlaybackOwnerID))
            player.referencePlaybackContext = context
            player.setPlaybackRate(.x20)
            vm.stablePlayerViewModel = player
            vm.selectedPlayVariant = variant
            vm.markRelatedVideoNavigation()
            vm.stopPlaybackForNavigation()
            vm.finishPlaybackStopAfterNavigationTransition()
            XCTAssertEqual(vm.pendingNavigationResumeTime, 20.71)
            XCTAssertTrue(vm.shouldResumePlaybackAfterCancelledNavigation)
            XCTAssertEqual(engine.stopCallCount, 0)
            XCTAssertTrue(context.owns(ownerID: player.referencePlaybackOwnerID))

            if coveredReturn != .live { receipt.referenceOwnerAuthority.retire() }
            XCTAssertEqual(context.owns(ownerID: player.referencePlaybackOwnerID), coveredReturn == .live)
            let eventsBeforeReturn = MacReferenceHTTPFixture.events()
            await vm.resumePlaybackAfterCoveredNavigationIfNeeded()

            if coveredReturn == .retired {
                XCTAssertEqual(engine.stopCallCount, 1)
                XCTAssertFalse(vm.stablePlayerViewModel === player)
                let replacement = try XCTUnwrap(vm.macReferenceReceipt)
                XCTAssertNotEqual(replacement.id, receipt.id)
                XCTAssertEqual(replacement.entryIntent, .evictedReturn)
                XCTAssertEqual(replacement.initialResumeTarget, 20.71)
                XCTAssertTrue(replacement.initialWantsPlayback)
                XCTAssertEqual(vm.stablePlayerViewModel?.playbackRate, .x20)
            } else {
                XCTAssertTrue(vm.stablePlayerViewModel === player)
                XCTAssertEqual(engine.stopCallCount, 0)
                XCTAssertEqual(MacReferenceHTTPFixture.events(), eventsBeforeReturn)
            }
            return
        }
        #endif

        if verifySpeculativeAdapter {
            guard catalog.allowsOrdinaryStartupSpeculation(activePlaybackBandwidthConstrained:false,isFocusedOtherPlayback:false)
            else{throw XCTSkip("Actual fixture host environment blocks ordinary speculative metadata admission")}
            MacReferenceHTTPFixture.reset(holdsViewForWBI:false,progressiveOnly:verifyProgressiveRelay)
            let seed=VideoItem(bvid:Self.bvid,aid:170001,title:"fixture",pic:nil,desc:nil,duration:nil,
                pubdate:nil,owner:nil,stat:nil,cid:Self.cid,pages:nil,dimension:nil)
            let movie=Movie(seed),key=catalog.startupSpeculationIdentity(movie)
            XCTAssertNil(catalog.speculativePlanReceipt(for:movie,expectedCID:Self.cid))
            let viewportOwner=UUID()
            #if os(iOS)
            let accountScope=PlaybackAccountScopeIdentity.make(libraryStore:library,sessionStore:account)
            let outcome=coordinator.preloadSpeculative(seed,preferredQuality:library.effectivePreferredVideoQuality,
                cdnPreference:library.effectivePlaybackCDNPreference,expectedAccountScope:accountScope,
                intent:.visibleCandidate,source:"homeFixture",owner:viewportOwner,sequential:true)
            #else
            let outcome=catalog.prewarmStartup(movie,intent:.visibleCandidate,source:"homeFixture",sequential:true)
            #endif
            XCTAssertEqual(outcome,.admitted)
            let producer=try XCTUnwrap(catalog.startupSpeculationProducerID(for:key))
            catalog.cancelExactStartupSpeculation(key:key,ownerID:UUID())
            XCTAssertEqual(catalog.startupSpeculationProducerID(for:key),producer)
            #if os(iOS)
            coordinator.cancelSpeculative(ownedBy:UUID())
            let ready=await coordinator.awaitSpeculativeReady(seed,owner:viewportOwner,expectedAccountScope:accountScope,
                preferredQuality:library.effectivePreferredVideoQuality,cdnPreference:library.effectivePlaybackCDNPreference)
            #else
            let ready=await catalog.awaitVisibleStartupReady(movie,identity:key)
            #endif
            XCTAssertTrue(ready)
            XCTAssertTrue(catalog.visibleStartupCoverage().ready.contains(Self.bvid))
            let events=MacReferenceHTTPFixture.events()
            XCTAssertEqual(events.filter{$0=="viewStart"}.count,1)
            XCTAssertEqual(events.filter{$0=="wbiStart"}.count,1)
            let speculative=try XCTUnwrap(catalog.speculativePlanReceipt(for:movie,expectedCID:Self.cid))
            XCTAssertEqual(speculative.producerID,producer)
            XCTAssertGreaterThan(speculative.producerOrder,0)
            XCTAssertEqual(speculative.key,key)
            XCTAssertEqual(speculative.cid,Self.cid)
            XCTAssertEqual(speculative.plan.manualManifest?.cid,Self.cid)
            XCTAssertNil(speculative.plan.confirmedColdAudioCapability)
            XCTAssertTrue(catalog.isCurrentSpeculativeReceipt(speculative))
            let secondPeek=try XCTUnwrap(catalog.speculativePlanReceipt(for:movie))
            XCTAssertTrue(speculative.matchesExactSpeculativeReceipt(secondPeek))
            XCTAssertNil(catalog.speculativePlanReceipt(for:movie,expectedCID:Self.cid+1))
            XCTAssertFalse(catalog.isCurrentSpeculativeReceipt(speculative,now:speculative.completedDate.addingTimeInterval(StartupSpeculationPolicy.readyTTL+1)))
            XCTAssertTrue(catalog.visibleStartupCoverage().ready.contains(Self.bvid),"Speculative receipt never consumes READY")
            XCTAssertEqual(MacReferenceHTTPFixture.events(),events,"Receipt peeks issue no media/API work")
            var progressiveLease:SharedSpeculativeProgressiveRelayLease?
            let previewAuthority=SharedReferenceOwnerAuthority(id:viewportOwner)
            let fixtureForegroundAuthority=SharedReferenceOwnerAuthority(id:UUID())
            var heldLocalRange:Task<(Data,URLResponse),Error>?
            #if os(iOS)
            var nativeStandby:PlayerStateViewModel?,nativeSource:PlayerStreamSource?
            var nativeAV:AVPlayerHLSBridgeEngine?
            let nativeActivations=OSAllocatedUnfairLock(initialState:0)
            defer{nativeStandby?.stop(reason:.navigation)}
            #endif
            defer{heldLocalRange?.cancel();progressiveLease?.retire()}
            if verifyProgressiveRelay {
                XCTAssertTrue(SharedReferenceDASHPreparation.isSingleProgressive(speculative.plan))
                let strictScope=try XCTUnwrap(MPVStableVideoRangeRelayScope.resolveDeclaredProgressive(
                    plan:speculative.plan,sessionID:UUID().uuidString))
                let declared=try XCTUnwrap(speculative.plan.variant.videoURL)
                XCTAssertEqual(strictScope.approvedURLs,[declared])
                XCTAssertFalse(strictScope.isAutomaticSelection)
                XCTAssertNil(MPVStableVideoRangeRelayScope.resolveDeclaredProgressive(plan:speculative.plan,
                    sessionID:UUID().uuidString,now:speculative.expiresAt.addingTimeInterval(1)))
                let pool=MPVRelaySharedSessionPool(sessionConfiguration:{
                    let configuration=URLSessionConfiguration.ephemeral
                    configuration.protocolClasses=[ProgressiveStandbyRangeFixture.self]
                    return configuration
                })
                // Weak ETag cannot create a local item or consume the metadata READY.
                ProgressiveStandbyRangeFixture.reset(weakETag:true)
                do {
                    _ = try await catalog.prepareSpeculativeProgressiveRelay(speculative,
                        viewportOwnerID:viewportOwner,ownerIsCurrent:{previewAuthority.isLive},
                        previewSecurityOwner:{previewAuthority.isLive},sessionPool:pool)
                    XCTFail("Weak validator must not create progressive standby")
                }catch{}
                XCTAssertTrue(catalog.isCurrentSpeculativeReceipt(speculative))
                XCTAssertEqual(ProgressiveStandbyRangeFixture.ranges(),["bytes=0-0"])
                // Revoke exact preview after the fixture body was emitted and
                // before URLProtocol emits terminal success. No stale strict
                // receipt may escape even if the underlying HTTP succeeded.
                let retiredBeforeTerminal=SharedReferenceOwnerAuthority(id:viewportOwner)
                ProgressiveStandbyRangeFixture.reset(weakETag:false,beforeTerminal:{retiredBeforeTerminal.retire()})
                do{
                    _=try await catalog.prepareSpeculativeProgressiveRelay(speculative,viewportOwnerID:viewportOwner,
                        ownerIsCurrent:{retiredBeforeTerminal.isLive},previewSecurityOwner:{retiredBeforeTerminal.isLive},
                        sessionPool:pool)
                    XCTFail("Retired before terminal cannot return a strict prepared receipt")
                }catch{}
                XCTAssertTrue(catalog.isCurrentSpeculativeReceipt(speculative))
                XCTAssertEqual(ProgressiveStandbyRangeFixture.ranges(),["bytes=0-0"])
                // The replacement closure must never resurrect the previous
                // speculative owner even when the ready metadata is identical.
                let oldPreview=SharedReferenceOwnerAuthority(id:viewportOwner)
                ProgressiveStandbyRangeFixture.reset(weakETag:false)
                let stale=try await catalog.prepareSpeculativeProgressiveRelay(speculative,viewportOwnerID:viewportOwner,
                    ownerIsCurrent:{oldPreview.isLive},previewSecurityOwner:{oldPreview.isLive},sessionPool:pool)
                oldPreview.retire()
                do{
                    _=try await catalog.prepareSpeculativeProgressiveRelay(speculative,viewportOwnerID:viewportOwner,
                        ownerIsCurrent:{previewAuthority.isLive},previewSecurityOwner:{previewAuthority.isLive},sessionPool:pool)
                    XCTFail("Replacement closure resurrected old preview")
                }catch{}
                XCTAssertFalse(stale.isAlive)
                XCTAssertEqual(ProgressiveStandbyRangeFixture.ranges(),["bytes=0-0"])
                var nativeViewport=viewportOwner
                #if os(iOS)
                if verifyNativeProgressive {
                    let media=try await Self.makeNativeProgressiveFixture()
                    let variant=speculative.plan.variant
                    let base=PlayerStreamSource(metricsID:Self.bvid,videoURL:variant.videoURL,audioURL:nil,
                        videoStream:nil,audioStream:nil,alternateVideoRenditions:[],referer:"https://www.bilibili.com/",
                        httpHeaders:[:],title:"native fixture",durationHint:1,isLiveStream:false,isLiveHLS:false,
                        liveHLSFormat:nil,resumeTime:0,dynamicRange:variant.dynamicRange,cdnPreference:.automatic)
                    let source=try XCTUnwrap(ReferencePlaybackContext.speculativeAVSource(plan:speculative.plan,base:base))
                    let av=AVPlayerHLSBridgeEngine(audioSession:PlaybackAudioSession(deactivate:{true},activate:{
                        nativeActivations.withLockUnchecked{$0+=1};return true
                    }))
                    let vm=PlayerStateViewModel(videoURL:source.videoURL,audioURL:nil,title:source.title,
                        referer:source.referer,durationHint:source.durationHint,dynamicRange:source.dynamicRange,
                        cdnPreference:source.cdnPreference,requestedCDNPreference:source.requestedCDNPreference,
                        metricsID:source.metricsID,httpHeaders:source.httpHeaders,engine:av,
                        prefersBackupAudioURL:source.prefersBackupAudioURL)
                    nativeStandby=vm;nativeAV=av;nativeSource=source;nativeViewport=vm.referencePlaybackOwnerID
                    ProgressiveStandbyRangeFixture.reset(weakETag:false,media:media)
                }else{ProgressiveStandbyRangeFixture.reset(weakETag:false)}
                #else
                ProgressiveStandbyRangeFixture.reset(weakETag:false)
                #endif
                let lease=try await catalog.prepareSpeculativeProgressiveRelay(speculative,
                    viewportOwnerID:nativeViewport,ownerIsCurrent:{previewAuthority.isLive},
                    previewSecurityOwner:{previewAuthority.isLive},sessionPool:pool)
                progressiveLease=lease
                let local=try XCTUnwrap(lease.localURL)
                XCTAssertEqual(ProgressiveStandbyRangeFixture.ranges(),["bytes=0-0"])
                XCTAssertEqual(lease.signedURL,declared)
                XCTAssertEqual(local.host,"127.0.0.1")
                XCTAssertFalse(lease.markNativeReady(localURL:declared))
                XCTAssertFalse(lease.reserveForConfirmedTransfer())
                #if os(iOS)
                if verifyNativeProgressive {
                    let vm=try XCTUnwrap(nativeStandby)
                    XCTAssertTrue(vm.prepareForReferenceStandbyPrewarm(receipt:speculative,
                        ownerCurrent:{previewAuthority.isLive},securityOwner:{previewAuthority.isLive},catalog:catalog))
                    let deadline=CACurrentMediaTime()+4.5
                    var reserved=false
                    while CACurrentMediaTime()<deadline && !vm.isStandbyPrewarmFailed {
                        if vm.reserveReferenceStandbyForConfirmedTransfer(){reserved=true;break}
                        try await Task.sleep(for:.milliseconds(20))
                    }
                    XCTAssertTrue(reserved,"Actual native AV item must become ready, paused and idle before transfer")
                    guard reserved else{throw URLError(.cannotDecodeContentData)}
                    XCTAssertTrue(lease.isAlive);XCTAssertEqual(nativeActivations.withLockUnchecked{$0},0)
                    XCTAssertFalse(lease.isPromoted)
                    previewAuthority.retire()
                }
                #endif
                if !verifyNativeProgressive{
                // Native readiness is a fixture signal here. The actual relay
                // listener, strict upstream GET, and subsequent local GET are real.
                XCTAssertTrue(lease.markNativeReady(localURL:local))
                XCTAssertTrue(lease.reserveForConfirmedTransfer())
                previewAuthority.retire()
                var request=URLRequest(url:local,timeoutInterval:3)
                request.setValue("bytes=10-10",forHTTPHeaderField:"Range")
                let localSession=URLSession(configuration:.ephemeral)
                heldLocalRange=Task {try await localSession.data(for:request)}
                try await Task.sleep(for:.milliseconds(40))
                XCTAssertEqual(ProgressiveStandbyRangeFixture.ranges(),["bytes=0-0"],
                    "Local request during hold cannot launch a new upstream task")
                }
            }
            #if os(iOS)
            let confirmed=try coordinator.beginCard(video:seed)
            let receipt=try await confirmed.resolve()
            XCTAssertEqual(receipt.trace.cacheDisposition,"ready")
            XCTAssertNil(receipt.trace.coldStartupProof)
            if ordinaryMode != nil {
                XCTAssertNil(receipt.trace.readyStartupProof,"Paused/AV/history fixtures cannot mint playing MPV READY authority")
                XCTAssertFalse(receipt.referenceReadyStartupAuthorized)
            }
            if verifyConfirmedReadyProof {
                XCTAssertNotNil(receipt.trace.readyStartupProof)
                XCTAssertFalse(receipt.referenceReadyStartupAuthorized,"Unconsumed route is not native startup authority")
            }
            XCTAssertFalse(receipt.matchesSpeculativeStandby(speculative),"Unconsumed route cannot take a native preview")
            let plan=try XCTUnwrap(receipt.take(bvid:Self.bvid,cid:Self.cid))
            let trace=receipt.trace,owner=receipt.id
            if verifyConfirmedReadyProof {
                XCTAssertFalse(receipt.referenceReadyStartupAuthorized,"Initial history must commit exact zero")
            }
            XCTAssertFalse(receipt.matchesSpeculativeStandby(speculative),"Actual initial history decision must commit before any native preview promotion")
            if ordinaryMode == .avPlayerPaused {
                receipt.commitAssignedPlan()
                receipt.historyCoordinator.prepare(movie:receipt.movie,cid:receipt.cid,details:receipt.details,
                    plan:plan,catalog:catalog,mediaID:receipt.id,localElapsed:{nil},
                    ownerCurrent:{receipt.isCurrentScope()},nativeSubmitted:{receipt.initialHistorySourceCommitted},
                    applyInitial:{receipt.setAutomaticInitialResumeTarget($0)})
                XCTAssertEqual(receipt.commitInitialResumeTarget(),0)
                XCTAssertTrue(receipt.matchesSpeculativeStandby(speculative),"Actual captured AV engine may use same READY producer after zero resume commit")
            }else{
                if verifyConfirmedReadyProof {receipt.commitAssignedPlan()}
                let resume=receipt.commitInitialResumeTarget()
                if verifyConfirmedReadyProof {
                    XCTAssertEqual(resume,0)
                    XCTAssertTrue(receipt.referenceReadyStartupAuthorized)
                    XCTAssertFalse(receipt.referenceColdStartupAuthorized)
                }
                XCTAssertFalse(receipt.matchesSpeculativeStandby(speculative),"MPV must not adopt speculative AV item")
            }
            let foregroundProgressiveSecurity=receipt.makeNativeSecurityOwner(api:api)
            #if DEBUG
            if verifyHistoryMini {
                // Real consumed shared READY owner, exact authenticated history
                // source, neither a stale route nor a synthetic native grant.
                receipt.commitAssignedPlan()
                let inApp=InAppMiniPlayerCoordinator.shared,system=SystemMiniPlayerCoordinator.shared
                inApp.resetForTesting();system.resetForTesting()
                defer{inApp.resetForTesting();system.resetForTesting()}
                let engine=PlayerLifecycleEngineSpy(isPlaying:true)
                engine.supportsPictureInPicture=true
                let player=PlayerStateViewModel(videoURL:plan.variant.videoURL,audioURL:plan.variant.audioURL,
                    videoStream:plan.variant.videoStream,audioStream:plan.variant.audioStream,
                    title:"history old",referer:"https://www.bilibili.com/",metricsID:Self.bvid,engine:engine)
                let context=try XCTUnwrap(ReferencePlaybackContext(receipt:receipt,plan:plan,securityOwner:foregroundProgressiveSecurity))
                XCTAssertTrue(context.bind(ownerID:player.referencePlaybackOwnerID));player.referencePlaybackContext=context
                let retained=SystemMiniPlayerCoordinator.RetainedSession(video:seed,selectedCID:Self.cid,
                    playVariants:[plan.variant],selectedPlayVariant:plan.variant,currentPlayURLData:plan.manualManifest?.data,
                    isDanmakuEnabled:true,hasResolvedDetailMetadata:true,stablePlayerIdentity:Self.bvid,
                    playerViewModel:player,recordsPlaybackHistory:true,api:api,libraryStore:library)
                let sourceRequest=try XCTUnwrap(api.cloudHistoryReadRequest())
                let stale=CloudHistoryReadRequest(identity:sourceRequest.identity,cookieHeader:"fixture-stale")
                var lateOldFailure:(@MainActor()->Void)?
                if historySystemMini {
                    system.supportsPictureInPicture={true}
                    system.onAttachStagingSurface={_,_,_,_ in}
                    system.onDetachStagingSurface={_,_ in}
                    system.onStartPictureInPicture={_,failure in lateOldFailure=failure}
                    player.markAsHybridMiniPlayerHandoffTarget()
                    ActivePlaybackCoordinator.shared.activate(player);player.play()
                    XCTAssertTrue(system.beginMiniPlayer(with:retained))
                }else{XCTAssertTrue(inApp.begin(with:retained))}
                XCTAssertNotNil(retained.currentReferenceContext)
                XCTAssertThrowsError(try SystemMiniPlayerCoordinator.beginReferenceHistorySuccessor(coordinator:coordinator,
                    video:seed,cid:Self.cid,target:37,sourceRequest:stale))
                XCTAssertTrue(context.owns(ownerID:player.referencePlaybackOwnerID))
                XCTAssertFalse(player.isTerminated)
                XCTAssertTrue((historySystemMini ? system.activeSession:inApp.activeSession)?.playerViewModel===player)
                let next=try SystemMiniPlayerCoordinator.beginReferenceHistorySuccessor(coordinator:coordinator,
                    video:seed,cid:Self.cid,target:37,sourceRequest:sourceRequest)
                XCTAssertNil(inApp.activeSession);XCTAssertNil(system.activeSession)
                XCTAssertTrue(player.isTerminated);XCTAssertEqual(engine.stopCallCount,1)
                XCTAssertFalse(context.owns(ownerID:player.referencePlaybackOwnerID))
                XCTAssertFalse(receipt.referenceOwnerAuthority.isLive)
                let successor=try await next.resolve()
                XCTAssertEqual(successor.cid,Self.cid);XCTAssertEqual(successor.entryIntent,.historyContinuation)
                XCTAssertEqual(successor.initialResumeTarget,37)
                XCTAssertNotNil(successor.take(bvid:Self.bvid,cid:Self.cid))
                XCTAssertEqual(successor.commitInitialResumeTarget(),37)
                XCTAssertTrue(successor.referenceOwnerAuthority.isLive)
                // Late old PiP failure callback must not stop a newer
                // actual system-retained presentation.
                if historySystemMini {
                    let replacementEngine=PlayerLifecycleEngineSpy(isPlaying:true)
                    replacementEngine.supportsPictureInPicture=true
                    let replacement=PlayerStateViewModel(videoURL:plan.variant.videoURL,audioURL:plan.variant.audioURL,
                        title:"history replacement",referer:"https://www.bilibili.com/",metricsID:Self.bvid,engine:replacementEngine)
                    replacement.markAsHybridMiniPlayerHandoffTarget()
                    ActivePlaybackCoordinator.shared.activate(replacement);replacement.play()
                    let newRetained=SystemMiniPlayerCoordinator.RetainedSession(video:seed,selectedCID:Self.cid,
                        playVariants:[],selectedPlayVariant:nil,currentPlayURLData:nil,isDanmakuEnabled:true,hasResolvedDetailMetadata:true,
                        stablePlayerIdentity:Self.bvid,playerViewModel:replacement,recordsPlaybackHistory:false,api:api,libraryStore:library)
                    let oldFailure=lateOldFailure
                    XCTAssertTrue(system.beginMiniPlayer(with:newRetained))
                    oldFailure?()
                    XCTAssertTrue(system.activeSession?.playerViewModel===replacement)
                    XCTAssertFalse(replacement.isTerminated)
                }
                XCTAssertEqual(MacReferenceLegacyTrap.requestCount,0,"Retired reference history cannot fall through legacy writer")
                successor.retire()
                return
            }
            #endif
            // This is a genuine confirmed owner. A delayed old related row
            // presenting an obsolete media identity must not inherit its
            // focused-preload permission, even with the same account/scope.
            let staleNeighbor=VideoItem(bvid:"BV1Q541167Qg",aid:nil,title:"stale row",pic:nil,desc:nil,duration:nil,
                pubdate:nil,owner:nil,stat:nil,cid:333,pages:nil,dimension:nil)
            XCTAssertEqual(coordinator.preloadSpeculative(staleNeighbor,preferredQuality:library.effectivePreferredVideoQuality,
                cdnPreference:library.effectivePlaybackCDNPreference,expectedAccountScope:accountScope,
                intent:.visibleCandidate,source:"relatedRow",sequential:true,
                expectedActiveMediaID:UUID(),expectedActiveScope:catalog.referenceStartupScopeIdentity()),.declined)
            XCTAssertEqual(coordinator.preloadSpeculative(staleNeighbor,preferredQuality:library.effectivePreferredVideoQuality,
                cdnPreference:library.effectivePlaybackCDNPreference,expectedAccountScope:accountScope,
                intent:.visibleCandidate,source:"relatedRow",sequential:true),.declined)
            XCTAssertEqual(MacReferenceLegacyTrap.requestCount,0)
            #else
            let box=TraceBox(),owner=fixtureForegroundAuthority.id
            let foregroundProgressiveSecurity=catalog.makeSpeculativeSecurityOwner(speculative).map{security in
                { @Sendable in fixtureForegroundAuthority.isLive && security() }
            } ?? {false}
            let demand=DesktopCatalog.ReferenceConfirmedDemand(ownerID:owner,bvid:movie.bvid,aid:movie.aid,page:nil,cid:nil,
                confirmedAt:CACurrentMediaTime(),issuedAt:DispatchTime.now().uptimeNanoseconds,
                scope:verifyConfirmedReadyProof ? catalog.referenceReadyForegroundScope(for:key):nil,
                startupScope:key.scope,ownerIsCurrent:{fixtureForegroundAuthority.isLive})
            let (plan,_,cid,readyCommit)=try await catalog.stream(movie,expectedAuth:auth,referenceOwnerID:owner,
                referenceDemand:demand,onReferenceReady:{box.trace=$0})
            XCTAssertEqual(cid,Self.cid);XCTAssertEqual(box.trace?.cacheDisposition,"ready")
            let trace=try XCTUnwrap(box.trace)
            #endif
            XCTAssertEqual(trace.producerOwnerID,producer)
            XCTAssertEqual(trace.producerOrder,speculative.producerOrder)
            XCTAssertFalse(catalog.isCurrentSpeculativeReceipt(speculative),"Unopened READY was actually claimed; old speculative authority is gone")
            XCTAssertTrue(catalog.matchesForegroundSpeculativeReceipt(speculative,plan:plan,trace:trace,ownerID:owner))
            XCTAssertFalse(catalog.matchesForegroundSpeculativeReceipt(speculative,plan:plan,trace:trace,ownerID:UUID()))
            if verifyConfirmedReadyProof {
                let proof=try XCTUnwrap(trace.readyStartupProof)
                XCTAssertTrue(proof===plan.confirmedReadyStartupProof)
                XCTAssertEqual(proof.ownerID,owner)
                XCTAssertEqual(proof.producerID,producer)
                XCTAssertEqual(proof.producerOrder,speculative.producerOrder)
                XCTAssertEqual(proof.key,key)
                XCTAssertEqual(proof.cid,Self.cid)
                XCTAssertEqual(proof.completedDate,speculative.completedDate)
                XCTAssertEqual(proof.expiresAt,speculative.expiresAt)
                XCTAssertEqual(trace.requestedQuality,readyRequestedQuality)
                XCTAssertEqual(trace.selectedQuality,80)
                XCTAssertEqual(plan.variant.quality,80,"READY authority must not change selected quality")
                if readyRequestedQuality>80 {
                    XCTAssertTrue(plan.manualManifest?.data.verifiedStartupFallback?.isCIDBound==true)
                    XCTAssertTrue(DesktopCatalog.ReferenceReadyStartupProof.hasExactAcceptedQualityWitness(plan:plan,key:key))
                    let old=try XCTUnwrap(plan.manualManifest)
                    var unprovenData=old.data
                    unprovenData.verifiedStartupFallback=nil
                    var unproven=plan
                    unproven.manualManifest = .init(bvid:old.bvid,cid:old.cid,data:unprovenData,
                        expiresAt:old.expiresAt,backup:old.backup,cellular:old.cellular)
                    XCTAssertFalse(DesktopCatalog.ReferenceReadyStartupProof.hasExactAcceptedQualityWitness(plan:unproven,key:key))
                    XCTAssertFalse(proof.matches(ownerID:owner,plan:unproven))
                }
                XCTAssertNil(trace.coldStartupProof)
                XCTAssertNil(plan.confirmedColdAudioCapability)
                XCTAssertTrue(proof.matches(ownerID:owner,plan:plan))
                XCTAssertFalse(proof.matches(ownerID:UUID(),plan:plan),"Copy or same-key later consumer is not this owner")
                XCTAssertFalse(proof.matches(ownerID:owner,plan:speculative.plan),"Original speculative plan is not foreground authority")
                XCTAssertFalse(proof.matches(ownerID:owner,plan:plan,now:proof.completedDate.addingTimeInterval(StartupSpeculationPolicy.readyTTL+1)))
                var changed=plan
                let manifest=try XCTUnwrap(plan.manualManifest)
                changed.manualManifest = .init(bvid:manifest.bvid,cid:manifest.cid+1,data:manifest.data,
                    expiresAt:manifest.expiresAt,backup:manifest.backup,cellular:manifest.cellular)
                XCTAssertFalse(proof.matches(ownerID:owner,plan:changed))
                #if os(iOS)
                let attempt=MPVDirectVideoOpenReceipt.Attempt.mobile(1)
                let otherAttempt=MPVDirectVideoOpenReceipt.Attempt.mobile(2)
                #else
                let attempt=MPVDirectVideoOpenReceipt.Attempt.desktop(UUID())
                let otherAttempt=MPVDirectVideoOpenReceipt.Attempt.desktop(UUID())
                #endif
                let round=SharedReferenceDASHPreparation(plan:plan,mediaID:owner,attempt:UUID(),nativeAttempt:attempt)
                let physicalProducer=round.producerID
                XCTAssertFalse(proof.permitsPreparation(ownerID:owner,plan:plan,attempt:attempt,producerID:physicalProducer))
                XCTAssertFalse(proof.claimPreparation(ownerID:UUID(),plan:plan,attempt:attempt,producerID:physicalProducer))
                XCTAssertTrue(proof.claimPreparation(ownerID:owner,plan:plan,attempt:attempt,producerID:physicalProducer))
                XCTAssertFalse(proof.claimPreparation(ownerID:owner,plan:plan,attempt:attempt,producerID:physicalProducer))
                XCTAssertFalse(proof.claimPreparation(ownerID:owner,plan:plan,attempt:otherAttempt,producerID:UUID()))
                XCTAssertTrue(proof.permitsPreparation(ownerID:owner,plan:plan,attempt:attempt,producerID:physicalProducer))
                XCTAssertFalse(proof.permitsPreparation(ownerID:owner,plan:plan,attempt:attempt,producerID:UUID()))
                XCTAssertFalse(proof.permitsPreparation(ownerID:owner,plan:plan,attempt:otherAttempt))
                let live=try XCTUnwrap(catalog.makeConfirmedReadyStartupSecurityOwner(proof,ownerID:owner,plan:plan,attempt:attempt))
                XCTAssertTrue(live())
                // Real lower authorization has separate startup admission
                // and ongoing security. Dropping the optional READY token
                // must not kill an already admitted ordinary media owner.
                let lifetime=SharedReferenceOwnerAuthority(id:UUID())
                let startup=SharedReferenceOwnerAuthority(id:UUID())
                let audioAuthorization=SharedForegroundAudioAuthorization(securityOwner:{lifetime.isLive},
                    startupAdmission:{startup.isLive && live()})
                XCTAssertTrue(audioAuthorization.permitsLocalStartup())
                XCTAssertTrue(audioAuthorization.permitsRawFallback())
                let preferred=try XCTUnwrap(plan.videoCandidates.first)
                let sessionID:String
                switch attempt {
                case .desktop(let id):sessionID=id.uuidString
                case .mobile(let gen):sessionID="\(Self.bvid)-\(gen)"
                }
                let resolved=SharedReferenceDASHPreparation.resolveScope(plan:plan,preferred:preferred,sessionID:sessionID,excluded:[])
                let parked:MPVVideoOpenRangeHandoff.Authorization?
                if case .success(let scope)=resolved,
                   MPVVideoOpenRangeHandoff.enabled,MPVVideoOpenRangeHandoff.permitsPath(scope:plan.scope,selection:plan.networkSelection) {
                    parked=try XCTUnwrap(SharedReferenceDASHPreparation.videoAuthorization(plan:plan,
                        relayScope:scope,preferred:preferred,foregroundProof:true,securityOwner:{lifetime.isLive},
                        startupAdmission:{startup.isLive && live()}))
                    XCTAssertTrue(parked?.permits(preferred)==true)
                    XCTAssertTrue(parked?.securityPermits(preferred)==true)
                }else{parked=nil}
                startup.retire()
                XCTAssertFalse(audioAuthorization.permitsLocalStartup())
                XCTAssertTrue(audioAuthorization.permitsRawFallback())
                if let parked {
                    XCTAssertFalse(parked.permits(preferred))
                    XCTAssertTrue(parked.securityPermits(preferred))
                }
                lifetime.retire()
                XCTAssertFalse(audioAuthorization.permitsRawFallback())
                if let parked {XCTAssertFalse(parked.securityPermits(preferred))}
                #if os(iOS)
                receipt.commitAssignedPlan()
                #else
                catalog.commitOpenedStartup(readyCommit,movie:movie,cid:Self.cid)
                #endif
                XCTAssertEqual(MacReferenceHTTPFixture.events(),events,"No additional metadata request for confirmed READY authorization")
                // Once committed, the same raw response may be used by the
                // ordinary opened cache, never replay this unopened proof.
                #if os(iOS)
                let later=try await coordinator.beginCard(video:seed).resolve()
                XCTAssertNil(later.trace.readyStartupProof)
                XCTAssertFalse(later.referenceReadyStartupAuthorized)
                XCTAssertEqual(later.trace.cacheDisposition,"ready")
                #else
                let laterOwner=UUID(),box=TraceBox()
                let laterDemand=DesktopCatalog.ReferenceConfirmedDemand(ownerID:laterOwner,bvid:movie.bvid,aid:movie.aid,page:nil,cid:nil,
                    confirmedAt:CACurrentMediaTime(),issuedAt:DispatchTime.now().uptimeNanoseconds,
                    scope:catalog.referenceReadyForegroundScope(for:key),startupScope:key.scope,ownerIsCurrent:{true})
                let (later,_,_,_)=try await catalog.stream(movie,expectedAuth:auth,
                    referenceOwnerID:laterOwner,referenceDemand:laterDemand,onReferenceReady:{box.trace=$0})
                XCTAssertNil(later.confirmedReadyStartupProof)
                XCTAssertNil(box.trace?.readyStartupProof)
                XCTAssertEqual(box.trace?.cacheDisposition,"ready")
                #endif
                XCTAssertEqual(MacReferenceHTTPFixture.events(),events)
                defaults.set(64,forKey:SharedPlaybackQualityPreference.preferredKey)
                defaults.set(64,forKey:SharedPlaybackQualityPreference.cellularKey)
                XCTAssertFalse(live(),"Complete captured startup key changes retire optional READY admission")
                proof.retirePreparation(ownerID:UUID(),attempt:attempt,producerID:physicalProducer)
                XCTAssertTrue(proof.permitsPreparation(ownerID:owner,plan:plan,attempt:attempt,producerID:physicalProducer))
                proof.retirePreparation(ownerID:owner,attempt:attempt,producerID:physicalProducer)
                XCTAssertFalse(proof.matches(ownerID:owner,plan:plan))
                XCTAssertFalse(proof.claimPreparation(ownerID:owner,plan:plan,attempt:attempt,producerID:physicalProducer))
                return
            }
            if let progressiveLease {
                let previous=try XCTUnwrap(progressiveLease.localURL)
                #if os(iOS)
                if verifyNativeProgressive {
                    let vm=try XCTUnwrap(nativeStandby),av=try XCTUnwrap(nativeAV),source=try XCTUnwrap(nativeSource)
                    XCTAssertEqual(receipt.commitInitialResumeTarget(),0)
                    let context=try XCTUnwrap(ReferencePlaybackContext(receipt:receipt,plan:plan,securityOwner:foregroundProgressiveSecurity))
                    XCTAssertTrue(context.bind(ownerID:vm.referencePlaybackOwnerID))
                    XCTAssertTrue(vm.bindReferenceStandbyNativeItem(context:context,receipt:speculative,
                        expectedSource:source,ownerID:vm.referencePlaybackOwnerID))
                    let native=try XCTUnwrap(av.currentReferenceNativeItem)
                    XCTAssertTrue(vm.promoteReferenceStandby(shouldAutoplay:false,playbackRate:.x10))
                    XCTAssertEqual(av.currentReferenceNativeItem,native,"Native promotion must reuse the actual item")
                    XCTAssertFalse(vm.promoteReferenceStandby(shouldAutoplay:false,playbackRate:.x10))
                    XCTAssertTrue(progressiveLease.isPromoted);XCTAssertEqual(progressiveLease.localURL,previous)
                    XCTAssertEqual(nativeActivations.withLockUnchecked{$0},0)
                    vm.stop(reason:.navigation);XCTAssertFalse(progressiveLease.isAlive)
                }
                #endif
                if !verifyNativeProgressive {
                XCTAssertTrue(catalog.promoteSpeculativeProgressiveRelay(progressiveLease,plan:plan,trace:trace,
                    ownerID:owner,securityOwner:foregroundProgressiveSecurity))
                XCTAssertTrue(progressiveLease.isPromoted)
                XCTAssertEqual(progressiveLease.localURL,previous)
                let range=try XCTUnwrap(heldLocalRange)
                let (data,response)=try await range.value
                XCTAssertEqual((response as? HTTPURLResponse)?.statusCode,206)
                XCTAssertEqual(data,Data([10]))
                XCTAssertEqual(ProgressiveStandbyRangeFixture.ranges(),["bytes=0-0","bytes=10-10"])
                XCTAssertFalse(catalog.promoteSpeculativeProgressiveRelay(progressiveLease,plan:plan,trace:trace,
                    ownerID:owner,securityOwner:foregroundProgressiveSecurity),"exact one-shot transfer")
                }
            }
            var mismatched=plan
            let manifest=try XCTUnwrap(plan.manualManifest)
            mismatched.manualManifest = .init(bvid:manifest.bvid,cid:manifest.cid,data:manifest.data,
                expiresAt:manifest.expiresAt.addingTimeInterval(1),backup:manifest.backup,cellular:manifest.cellular)
            XCTAssertFalse(catalog.matchesForegroundSpeculativeReceipt(speculative,plan:mismatched,trace:trace,ownerID:owner),"Same representation with different signed manifest cannot transfer native item")
            #if os(iOS)
            library.setPreferredVideoQuality(64)
            XCTAssertFalse(receipt.matchesSpeculativeStandby(speculative),"Real quality/owner scope change invalidates native preview")
            #else
            defaults.set(64,forKey:SharedPlaybackQualityPreference.preferredKey)
            #endif
            XCTAssertFalse(catalog.matchesForegroundSpeculativeReceipt(speculative,plan:plan,trace:trace,ownerID:owner),"Changed full startup scope cannot promote old media")
            XCTAssertEqual(MacReferenceHTTPFixture.events(),events,"Actual shared speculation is the only HTTP producer")
            return
        }

        if retireExplicitView {
            // Actual /view transport (no explicit CID = no provisional WBI).
            // Retire the typed owner while the HTTP body is held, not a fake
            // Task timer; no late metadata receipt or extra request may escape.
            MacReferenceHTTPFixture.reset(holdsViewForWBI:false,holdsFirstViewManually:true)
            let owner=SharedReferenceOwnerAuthority(id:UUID())
            let work=Task{@MainActor in
                try await catalog.resolveSearchVideo(bvid:Self.bvid,aid:nil,page:1,cid:nil,
                    expectedAuth:auth,permitsExplicitRawOverlap:false,referenceOwner:owner,
                    referenceConfirmedAt:CACurrentMediaTime())
            }
            defer{MacReferenceHTTPFixture.releaseHeldView();work.cancel()}
            try await waitForFixtureEvent("viewStart")
            owner.retire()
            MacReferenceHTTPFixture.releaseHeldView()
            do{_=try await work.value;XCTFail("retired actual /view owner published")}
            catch CatalogError.changedScope{}catch is CancellationError{}
            let events=MacReferenceHTTPFixture.events()
            XCTAssertEqual(events.filter{$0=="viewStart"}.count,1)
            XCTAssertEqual(events.filter{$0=="wbiStart"}.count,0)
            #if os(iOS)
            XCTAssertEqual(MacReferenceLegacyTrap.requestCount,0)
            #endif
            return
        }

        #if os(iOS)
        if ordinaryMode == .avPlayerPaused {
            // This is the actual shared Catalog + actual initial VideoDetail
            // player adapter, not an injected engine or a pure selector. Keep
            // autoplay off so no test media requests escape URLProtocol.
            let pending=try coordinator.beginCard(video:oldSeed)
            let receipt=try await pending.resolve()
            XCTAssertEqual(receipt.enginePreference,.avPlayer)
            XCTAssertTrue(receipt.isCurrent())
            XCTAssertFalse(receipt.referenceColdPrepareAuthorized)
            XCTAssertNil(receipt.earlyDASHReservation)
            let vm=VideoDetailViewModel(seedVideo:receipt.video,api:api,libraryStore:library,sessionStore:account,
                sponsorBlockService:.shared,playbackOptions:.init(recordsPlaybackHistory:false,resumesPlaybackHistory:false,
                    usesStartupCaches:false,initialSelectedPageCID:receipt.cid,macReferenceReceipt:receipt))
            await vm.load()
            vm.cancelBackgroundTasks()
            let player=try XCTUnwrap(vm.stablePlayerViewModel)
            defer {player.stop(reason:.navigation)}
            XCTAssertFalse(player.isUsingMPVEngine)
            XCTAssertNotNil(player.danmakuSyncPlayer,"Actual system AV engine, not an MPV adapter or injected spy")
            XCTAssertFalse(player.wantsAutoplay)
            let context=try XCTUnwrap(player.referencePlaybackContext)
            XCTAssertTrue(context.receipt===receipt)
            XCTAssertTrue(context.owns(ownerID:player.referencePlaybackOwnerID))
            XCTAssertEqual(context.currentPlan.variant,receipt.plan.variant)
            let v=context.currentPlan.variant
            let base=PlayerStreamSource(metricsID:Self.bvid,videoURL:v.videoURL,audioURL:v.audioURL,
                videoStream:v.videoStream,audioStream:v.audioStream,alternateVideoRenditions:[],
                referer:"https://www.bilibili.com/",httpHeaders:[:],title:"fixture",durationHint:120,
                isLiveStream:false,isLiveHLS:false,liveHLSFormat:nil,resumeTime:0,dynamicRange:v.dynamicRange,
                cdnPreference:context.currentPlan.networkSelection.preference)
            let exactAV=try XCTUnwrap(context.sourceForAVTransition(base:base,position:0,mode:.video))
            XCTAssertTrue(context.currentPlan.videoCandidates.contains(try XCTUnwrap(exactAV.videoURL)))
            XCTAssertTrue(context.currentPlan.audioCandidates.contains(try XCTUnwrap(exactAV.audioURL)))
            XCTAssertTrue(exactAV.alternateVideoRenditions.isEmpty)
            XCTAssertEqual(exactAV.advertisedAudio.count,1)
            if let advertisedAVFixture {
                XCTAssertEqual(v.videoStream?.videoCodecFamily,.hevc)
                XCTAssertFalse(AVPlayerHLSBridgeEngine.canPrepareStreamSource(exactAV),"Selected HEVC deliberately lacks index")
                let events=MacReferenceHTTPFixture.events(),owner=player.referencePlaybackOwnerID
                let result=context.advertisedAVFallback(ownerID:owner,base:base)
                if advertisedAVFixture == .forcedHEVC {
                    XCTAssertNil(result,"Forced HEVC cannot silently select advertised H264")
                    XCTAssertEqual(context.currentPlan.variant,v)
                }else{
                    let next=try XCTUnwrap(result)
                    XCTAssertEqual(next.variant.quality,v.quality)
                    XCTAssertEqual(next.manualManifest?.cid,Self.cid)
                    XCTAssertEqual(next.manualManifest?.bvid,Self.bvid)
                    XCTAssertTrue(context.canPrepareRecoveredAVTransition(next,base:base,position:0))
                    if advertisedAVFixture == .progressive {
                        XCTAssertTrue(SharedReferenceDASHPreparation.isSingleProgressive(next))
                        XCTAssertEqual(next.variant.videoURL?.lastPathComponent,"v80.mp4")
                        XCTAssertNil(next.variant.audioStream)
                    }else{
                        XCTAssertEqual(next.variant.videoStream?.videoCodecFamily,.h264)
                        XCTAssertTrue(MPVAudioCompatibilityPolicy.sameSpec(try XCTUnwrap(next.variant.audioStream),try XCTUnwrap(v.audioStream)))
                    }
                    XCTAssertNil(context.advertisedAVFallback(ownerID:UUID(),base:base))
                    let old=context.currentPlan
                    XCTAssertNil(context.commitAdvertisedAVFallback(next,expected:old,ownerID:UUID(),base:base,apply:{_ in XCTFail("foreign owner applied");return true}))
                    let committed=try XCTUnwrap(context.commitAdvertisedAVFallback(next,expected:old,ownerID:owner,base:base,apply:{_ in true}))
                    XCTAssertEqual(committed.videoURL,next.variant.videoURL)
                    XCTAssertEqual(context.currentPlan.variant,next.variant)
                    XCTAssertNil(context.advertisedAVFallback(ownerID:owner,base:base),"Exactly one compatibility attempt")
                    XCTAssertTrue(context.owns(ownerID:owner))
                }
                XCTAssertEqual(MacReferenceHTTPFixture.events(),events,"Advertised fallback must never launch a new PlayURL")
                XCTAssertEqual(events.filter{$0=="viewStart"}.count,1)
                XCTAssertEqual(events.filter{$0=="wbiStart"}.count,1)
                XCTAssertEqual(MacReferenceLegacyTrap.requestCount,0)
                return
            }
            XCTAssertEqual(player.canTransitionReferenceListen(to:.video,position:0),
                AVPlayerHLSBridgeEngine.canPrepareStreamSource(exactAV))
            XCTAssertFalse(player.canTransitionReferenceListen(to:.video,position:-1))
            XCTAssertEqual(player.canPrepareReferenceManualAVPlan(context.currentPlan,position:0),
                AVPlayerHLSBridgeEngine.canPrepareStreamSource(exactAV))
            // The same actual declared video/audio identity can still omit a
            // SegmentBase required by AV. Catalog ownership alone is not a
            // reason to pause or transfer the old presentation.
            let original=context.currentPlan
            let manifest=try XCTUnwrap(original.manualManifest),video=try XCTUnwrap(v.videoStream)
            let noIndex=DASHStream(id:video.id,url:try XCTUnwrap(URL(string:video.baseURL)),
                backupURLs:video.backupPlayURLs,bandwidth:video.bandwidth,codecs:video.codecs,codecid:video.codecid,
                width:video.width,height:video.height,frameRate:video.frameRate,mimeType:video.mimeType,segmentBase:nil)
            let incomplete=try XCTUnwrap(MacRenditionManifest.withDeclaredVideo([noIndex],in:manifest.data))
            let candidate=try XCTUnwrap(MacDeclaredPlaybackPlan.resolve(data:incomplete,scope:original.scope,
                credentialVersion:original.credentialVersion,accountMID:original.accountMID,codec:.forceH264,
                preferredQuality:v.quality,requiresHardwareDecode:original.requiresHardwareDecode,
                prefersBackupAudioURL:manifest.backup,isCellularNetwork:manifest.cellular,
                networkSelection:original.networkSelection,streamSource:original.streamSource))
                .retaining(.init(bvid:manifest.bvid,cid:manifest.cid,data:incomplete,expiresAt:manifest.expiresAt,
                    backup:manifest.backup,cellular:manifest.cellular))
            XCTAssertTrue(context.canAdoptRecoveredPlan(candidate))
            XCTAssertFalse(player.canPrepareReferenceManualAVPlan(candidate,position:0))
            XCTAssertTrue(context.owns(ownerID:player.referencePlaybackOwnerID))
            XCTAssertEqual(context.currentPlan.variant,original.variant)
            let events=MacReferenceHTTPFixture.events()
            XCTAssertEqual(events.filter{$0=="viewStart"}.count,1)
            XCTAssertEqual(events.filter{$0=="wbiStart"}.count,1)
            XCTAssertEqual(MacReferenceLegacyTrap.requestCount,0)
            let nativeSecurity=receipt.makeNativeSecurityOwner(api:api)
            XCTAssertTrue(nativeSecurity())
            library.setPlaybackEnginePreference(.mpv)
            XCTAssertFalse(nativeSecurity(),"Changing selected decoder before a queued native request must retire its captured scope")
            XCTAssertFalse(context.owns(ownerID:player.referencePlaybackOwnerID))
            XCTAssertEqual(MacReferenceHTTPFixture.events(),events)
            return
        }
        if let pendingCase {
            // Unknown seed CID guarantees /view authority must arrive before
            // WBI. Hold actual URLProtocol /view, not a synthetic Task timer.
            MacReferenceHTTPFixture.reset(holdsViewForWBI:false,holdsFirstViewManually:pendingCase != .retryFailure,
                failsFirstView:pendingCase == .retryFailure)
            let seed=VideoItem(bvid:Self.bvid,aid:170001,title:"fixture",pic:nil,desc:nil,duration:nil,
                pubdate:nil,owner:nil,stat:nil,cid:nil,pages:nil,dimension:nil)
            var old:MobileMacReferencePending?=try coordinator.beginCard(video:seed)
            let oldID=try XCTUnwrap(old?.id),authority=try XCTUnwrap(old?.ownerAuthority)
            try await waitForFixtureEvent("viewStart")
            XCTAssertEqual(MacReferenceHTTPFixture.events().filter{$0=="wbiStart"}.count,0)
            switch pendingCase {
            case .retryFailure:
                do{_ = try await XCTUnwrap(old).resolve();XCTFail("fixture view failure unexpectedly resolved")}
                catch let error as URLError{XCTAssertEqual(error.code,.timedOut)}
                XCTAssertFalse(coordinator.owns(oldID))
                XCTAssertFalse(authority.isLive)
                XCTAssertEqual(MacReferenceHTTPFixture.events().filter{$0=="wbiStart"}.count,0)
                MacReferenceHTTPFixture.reset(holdsViewForWBI:false)
                let decision=SharedPlaybackEntryDecision.resolve(requestedEntry:.recovery,explicitResume:false,preferredCID:nil,
                    previousBVID:Self.bvid,nextBVID:Self.bvid,previousWantsPlayback:false,autoplay:true,playbackIntentOverride:nil)
                let retry=try XCTUnwrap(old).readmitAfterFailure(decision:decision,target:nil)
                XCTAssertNotEqual(retry.id,oldID);XCTAssertFalse(retry.initialWantsPlayback)
                let recovered=try await retry.resolve()
                XCTAssertEqual(recovered.entryIntent,.recovery);XCTAssertEqual(recovered.id,retry.id)
                XCTAssertNotNil(recovered.take(bvid:Self.bvid,cid:Self.cid))
                XCTAssertFalse(recovered.referenceColdStartupAuthorized)
                XCTAssertEqual(MacReferenceHTTPFixture.events().filter{$0=="viewStart"}.count,1)
                XCTAssertEqual(MacReferenceHTTPFixture.events().filter{$0=="wbiStart"}.count,1)
            case .dropUnclaimed:
                weak var weakOld=old
                old=nil
                XCTAssertNil(weakOld)
                XCTAssertFalse(authority.isLive)
                try await waitForFixtureEvent("viewStopped")
                XCTAssertFalse(coordinator.owns(oldID))
                XCTAssertEqual(MacReferenceHTTPFixture.events().filter{$0=="wbiStart"}.count,0)
                XCTAssertEqual(MacReferenceHTTPFixture.events().filter{$0=="viewBody"}.count,0)
            case .supersedeHeld:
                let latest=try coordinator.beginCard(video:seed)
                XCTAssertNotEqual(latest.id,oldID)
                XCTAssertFalse(authority.isLive)
                do{
                    _=try await XCTUnwrap(old).resolve()
                    XCTFail("held superseded owner unexpectedly resolved")
                }catch CatalogError.changedScope{}
                let current=try await latest.resolve()
                try await waitForFixtureEvent("viewStopped")
                XCTAssertEqual(current.id,latest.id)
                XCTAssertNotNil(current.take(bvid:Self.bvid,cid:Self.cid))
                XCTAssertTrue(current.referenceColdStartupAuthorized)
                XCTAssertEqual(current.trace.coldStartupProof?.ownerID,latest.id)
                XCTAssertEqual(MacReferenceHTTPFixture.events().filter{$0=="viewStart"}.count,2)
                XCTAssertEqual(MacReferenceHTTPFixture.events().filter{$0=="viewBody"}.count,1)
                XCTAssertEqual(MacReferenceHTTPFixture.events().filter{$0=="wbiStart"}.count,1)
            }
            XCTAssertEqual(MacReferenceLegacyTrap.requestCount,0)
            return
        }
        #endif

        func openLink(explicit:Bool) async throws -> Outcome {
            #if os(macOS)
            let owner=UUID()
            let scope=SharedForegroundLinkScope(accountMID:try XCTUnwrap(auth.accountMID),credentialVersion:auth.version,
                networkGeneration:NetworkPathSnapshot.shared.networkGeneration,configured:.stored(in:defaults),requestedQuality:80)
            let demand=DesktopCatalog.ReferenceConfirmedDemand(ownerID:owner,bvid:Self.bvid,aid:nil,page:nil,
                cid:explicit ? Self.cid:nil,confirmedAt:CACurrentMediaTime(),issuedAt:DispatchTime.now().uptimeNanoseconds,
                scope:scope,startupScope:catalog.referenceStartupScopeIdentity().scope,ownerIsCurrent:{true})
            let (movie,cid,receipt)=try await catalog.resolveSearchVideo(bvid:Self.bvid,aid:nil,page:nil,
                cid:explicit ? Self.cid:nil,expectedAuth:auth)
            let box=TraceBox()
            let (plan,_,actualCID,commit)=try await catalog.stream(movie,selectedCID:cid,
                entryIntent:cid == nil ? .newOpen:.manualPage,expectedAuth:auth,resolvedSearchReceipt:receipt,
                referenceOwnerID:owner,referenceDemand:demand,onReferenceReady:{box.trace=$0})
            XCTAssertEqual(actualCID,Self.cid)
            return .init(plan:plan,trace:try XCTUnwrap(box.trace),commit:{catalog.commitOpenedStartup(commit,movie:movie,cid:actualCID)})
            #else
            if explicit {MacReferenceHTTPFixture.reset(holdsViewForWBI:false,holdsFirstViewManually:true)}
            let destination=await AppLinkRouter.playbackDestination(for:.video(bvid:Self.bvid,aid:nil,
                page:nil,cid:explicit ? Self.cid:nil),sourceURL:nil,api:api)
            guard case .referencePending(let seed,let pending,_)=destination else {
                XCTFail("actual AppLink must return the owned pending route before detail completes")
                throw CatalogError.rejected
            }
            XCTAssertNil(seed.cid);XCTAssertNil(seed.aid)
            XCTAssertEqual(pending.requestedCID,explicit ? Self.cid:nil)
            XCTAssertTrue(coordinator.owns(pending.id))
            let obsolete=Task{@MainActor in
                await AppLinkRouter.playbackDestination(for:.video(bvid:"BV1Q541167Qg",aid:nil,page:nil,cid:222),sourceURL:nil,api:api)
            }
            obsolete.cancel()
            guard case .playbackUnavailable=await obsolete.value else{XCTFail("cancelled route admitted");throw CatalogError.rejected}
            XCTAssertTrue(coordinator.owns(pending.id))
            if explicit {
                defer {MacReferenceHTTPFixture.releaseHeldView()}
                try await waitForFixtureEvent("viewStart")
                try await waitForFixtureEvent("wbiStart")
                XCTAssertFalse(MacReferenceHTTPFixture.events().contains("viewBody"))
                XCTAssertEqual(MacReferenceHTTPFixture.events().filter{$0=="wbiStart"}.count,1)
            }
            let receipt=try await pending.resolve()
            XCTAssertEqual(receipt.id,pending.id)
            if #available(iOS 26.0,*) {XCTAssertLessThanOrEqual(receipt.driverEnteredAt,pending.returnedAt)}
            XCTAssertGreaterThanOrEqual(receipt.searchReturnedAt,receipt.driverEnteredAt)
            XCTAssertGreaterThanOrEqual(receipt.streamRequestedAt,receipt.searchReturnedAt)
            XCTAssertNil(receipt.earlyDASHReservation,"Catalog HTTP fixtures do not own real signed media transport")
            XCTAssertEqual(receipt.cid,Self.cid)
            let plan=try XCTUnwrap(receipt.take(bvid:Self.bvid,cid:Self.cid))
            XCTAssertNil(receipt.take(bvid:Self.bvid,cid:Self.cid),"receipt must be one-shot")
            XCTAssertEqual(receipt.referenceColdStartupAuthorized,ordinaryMode==nil)
            XCTAssertEqual(receipt.initialWantsPlayback,ordinaryMode != .paused && ordinaryMode != .manualBase)
            if ordinaryMode == .manualBase {
                XCTAssertEqual(plan.networkSelection.preference,.baseURL)
                XCTAssertFalse(plan.networkSelection.isAutomatic)
                XCTAssertEqual(plan.videoCandidates.count,1)
            }
            XCTAssertEqual(receipt.referenceStartupOwnerID,receipt.id)
            return .init(plan:plan,trace:receipt.trace,commit:{receipt.commitAssignedPlan()},authority:receipt.referenceOwnerAuthority)
            #endif
        }
        let result=try await openLink(explicit:knownCID)
        XCTAssertEqual(result.trace.cid,Self.cid)
        XCTAssertEqual(result.trace.requestedQuality,80)
        XCTAssertEqual(result.trace.selectedQuality,80)
        XCTAssertEqual(result.trace.origin,.wbi)
        XCTAssertEqual(result.trace.cacheDisposition,"miss")
        XCTAssertNotNil(result.trace.ownerID)
        // Actual callback clock survives the result's authoritative owner.
        let viewStart=try XCTUnwrap(result.trace.networkClock.viewNetworkStartAt)
        let viewEnd=try XCTUnwrap(result.trace.networkClock.viewNetworkEndAt)
        let wbiStart=try XCTUnwrap(result.trace.networkClock.wbiNetworkStartAt)
        let wbiEnd=try XCTUnwrap(result.trace.networkClock.wbiNetworkEndAt)
        XCTAssertLessThanOrEqual(viewStart,viewEnd)
        XCTAssertLessThanOrEqual(wbiStart,wbiEnd)
        XCTAssertLessThanOrEqual(max(viewEnd,wbiEnd),result.trace.readyAt)
        if knownCID{XCTAssertLessThanOrEqual(wbiStart,viewEnd)}
        if ordinaryMode == nil {
            let cold=try XCTUnwrap(result.trace.coldStartupProof)
            XCTAssertEqual(Optional(cold.ownerID),result.trace.ownerID)
            XCTAssertEqual(cold.bvid,Self.bvid)
            XCTAssertEqual(cold.cid,Self.cid)
        }else{
            XCTAssertNil(result.trace.coldStartupProof,"ordinary playback is not an authenticated playing cold grant")
        }
        XCTAssertEqual(result.plan.manualManifest?.cid,Self.cid)
        XCTAssertNotNil(result.plan.variant.videoStream)
        XCTAssertNotNil(result.plan.variant.audioStream)

        let events=MacReferenceHTTPFixture.events()
        let view=try XCTUnwrap(events.firstIndex(of:"viewBody"))
        let wbi=try XCTUnwrap(events.firstIndex(of:"wbiStart"))
        XCTAssertEqual(events.filter{$0=="wbiStart"}.count,1,"exactly one raw WBI request")
        XCTAssertEqual(events.filter{$0=="viewStart"}.count,1,"exactly one authoritative detail")
        if knownCID{XCTAssertLessThan(wbi,view)}
        else{XCTAssertLessThan(view,wbi)}
        #if os(iOS)
        XCTAssertEqual(MacReferenceLegacyTrap.requestCount,0,"actual old mobile transport must not run")
        if let ordinaryMode {
            XCTAssertEqual(events.contains("wbiFixtureAuthenticated"),ordinaryMode != .guest,
                "guest-recommendation preference must never strip actual playback login")
            return
        }
        #endif

        if deferredReconnectFixture {
            let recoveryMovie=Movie(bvid:Self.bvid,title:"fixture",pic:nil,owner:nil,startupCID:Self.cid)
            let manifest=try XCTUnwrap(result.plan.manualManifest)
            let oldScope=PlaybackCDNRouteHealthScope(networkClass:result.plan.scope.networkClass,
                protocolFamily:result.plan.scope.protocolFamily,networkGeneration:result.plan.scope.networkGeneration &+ 1)
            let oldEpoch=try XCTUnwrap(MacDeclaredPlaybackPlan.resolve(data:manifest.data,scope:oldScope,
                credentialVersion:result.plan.credentialVersion,accountMID:result.plan.accountMID,codec:.forceH264,
                preferredQuality:80,requiresHardwareDecode:result.plan.requiresHardwareDecode,prefersBackupAudioURL:manifest.backup,
                isCellularNetwork:manifest.cellular,exactRendition:MacRenditionKey(result.plan.variant),
                networkSelection:result.plan.networkSelection,streamSource:result.plan.streamSource))
                .retaining(.init(bvid:manifest.bvid,cid:manifest.cid,data:manifest.data,expiresAt:.distantPast,
                    backup:manifest.backup,cellular:manifest.cellular))
            XCTAssertFalse(catalog.isCurrentSelection(oldEpoch),"Old network epoch cannot authorize ordinary native submission")
            XCTAssertTrue(catalog.permitsReconnect(oldEpoch,identity:catalog.referenceReconnectIdentity()),"Same account & policy, only old path and expired declaration")
            let network=ReferenceReconnectNetworkFixture(true)
            let owner=SharedReferenceDASHRecoveryOwner(mediaID:UUID(),movie:recoveryMovie,cid:Self.cid,catalog:catalog,
                reconnectNetworkUnavailable:{network.value})
            func reason(_ category:HLSBridgeRemoteFailureCategory,status:Int?=nil)->HLSBridgeFailureReason {
                .init(layer:.avPlayerItem,category:category,statusCode:status,urlHost:nil,rangeDescription:nil,underlyingDescription:"fixture actual terminal")
            }
            func reserve(_ owner:SharedReferenceDASHRecoveryOwner,_ reason:HLSBridgeFailureReason,actual:Bool=true,current:Bool=true)
                ->SharedReferenceDASHRecoveryOwner.DeferredReconnect? {
                owner.deferTerminalReconnect(plan:oldEpoch,reason:reason,position:17.25,wantsPlayback:true,
                    ownerCurrent:current,actualNativeTerminal:actual)
            }
            for rejected in [HLSBridgeRemoteFailureCategory.authDenied,.rateLimited,.urlExpired,.cancelled,.codecUnsupported,
                             .hardwareDecodeRejected,.decoderFailed,.unknown,.externalAudioExhausted] {
                XCTAssertNil(reserve(owner,reason(rejected)))
            }
            XCTAssertNil(reserve(owner,reason(.network,status:403)))
            XCTAssertNil(reserve(owner,reason(.network),actual:false))
            XCTAssertNil(reserve(owner,reason(.timeout),current:false))
            network.set(false);XCTAssertNil(reserve(owner,reason(.network)))
            network.set(nil);XCTAssertNil(reserve(owner,reason(.network)))
            network.set(true)
            let ticket=try XCTUnwrap(reserve(owner,reason(.network)))
            XCTAssertEqual(reserve(owner,reason(.timeout))?.id,ticket.id)
            XCTAssertFalse(owner.declaredRefreshUsed);XCTAssertEqual(owner.refreshAttempts,0)
            // Simulated arbitrarily late connectivity checks, with the old
            // manifest already expired. No timer, URL reuse or HTTP work.
            for _ in 0..<20{XCTAssertFalse(owner.takeDeferredReconnect(ticket,ownerCurrent:true))}
            network.set(nil);XCTAssertFalse(owner.takeDeferredReconnect(ticket,ownerCurrent:true))
            XCTAssertEqual(MacReferenceHTTPFixture.events(),events)
            let updated=try XCTUnwrap(owner.retargetDeferredReconnect(ticket,position:42.25,wantsPlayback:false,ownerCurrent:true))
            XCTAssertEqual(updated.id,ticket.id);XCTAssertEqual(updated.position,42.25);XCTAssertFalse(updated.wantsPlayback)
            network.set(false);XCTAssertFalse(owner.takeDeferredReconnect(updated,ownerCurrent:false))
            XCTAssertTrue(owner.takeDeferredReconnect(updated,ownerCurrent:true));XCTAssertFalse(owner.takeDeferredReconnect(updated,ownerCurrent:true))
            XCTAssertTrue(owner.declaredRefreshUsed);XCTAssertEqual(owner.refreshAttempts,0)
            let refreshed=try await owner.resolveDeferredReconnect(updated,ownerCurrent:{true})
            XCTAssertEqual(refreshed.action,"deferredTerminalReconnect")
            XCTAssertTrue(catalog.isCurrentSelection(refreshed.plan));XCTAssertNotEqual(refreshed.plan.scope,oldScope)
            XCTAssertEqual(MacRenditionKey(refreshed.plan.variant),MacRenditionKey(oldEpoch.variant))
            XCTAssertTrue(MPVAudioCompatibilityPolicy.sameSpec(try XCTUnwrap(refreshed.plan.variant.audioStream),try XCTUnwrap(oldEpoch.variant.audioStream)))
            XCTAssertTrue(refreshed.plan.manualManifest.map{PlayURLMediaExpiration.isReusable(expirationDate:$0.expiresAt)}==true)
            XCTAssertFalse(owner.consumeReconnectResult(updated,plan:refreshed.plan,ownerCurrent:false))
            network.set(true);XCTAssertFalse(owner.consumeReconnectResult(updated,plan:refreshed.plan,ownerCurrent:true))
            network.set(false)
            XCTAssertTrue(owner.consumeReconnectResult(updated,plan:refreshed.plan,ownerCurrent:true))
            XCTAssertFalse(owner.consumeReconnectResult(updated,plan:refreshed.plan,ownerCurrent:true))
            XCTAssertEqual(MacReferenceHTTPFixture.events().filter{$0=="wbiStart"}.count,events.filter{$0=="wbiStart"}.count+1)
            // Cancel exactly the common ticket while real WBI HTTP is held.
            // The external owner remains true, to prove the common predicate
            // blocks any fallback/retry independent of caller cancellation.
            network.set(true)
            let held=SharedReferenceDASHRecoveryOwner(mediaID:UUID(),movie:recoveryMovie,cid:Self.cid,catalog:catalog,
                reconnectNetworkUnavailable:{network.value})
            let h=try XCTUnwrap(reserve(held,reason(.network)))
            network.set(false);XCTAssertTrue(held.takeDeferredReconnect(h,ownerCurrent:true))
            MacReferenceHTTPFixture.reset(holdsViewForWBI:false,holdsFirstWBIManually:true)
            let request=Task{@MainActor in try await held.resolveDeferredReconnect(h,ownerCurrent:{true})}
            do{try await waitForFixtureEvent("wbiHeld")}catch{MacReferenceHTTPFixture.releaseHeldView();request.cancel();throw error}
            held.cancelDeferredReconnect(h.id);MacReferenceHTTPFixture.releaseHeldView()
            do{_=try await request.value;XCTFail("Cancelled common ticket cannot deliver a declaration")}catch{}
            XCTAssertTrue(held.declaredRefreshUsed,"A consumed cancelled slot is never refunded")
            XCTAssertEqual(MacReferenceHTTPFixture.events().filter{$0=="wbiStart"}.count,1)
            XCTAssertFalse(MacReferenceHTTPFixture.events().contains(where:{$0.hasPrefix("unexpected:")}),"No next provider after exact ticket cancellation")
            let before=MacReferenceHTTPFixture.events()
            // Canceled (navigation/explicit action) and changed account leases
            // cannot acquire a fresh URL or inherit the old owner's budget.
            network.set(true)
            let cancelled=SharedReferenceDASHRecoveryOwner(mediaID:UUID(),movie:recoveryMovie,cid:Self.cid,catalog:catalog,
                reconnectNetworkUnavailable:{network.value})
            let c=try XCTUnwrap(reserve(cancelled,reason(.timeout)))
            cancelled.cancelDeferredReconnect(c.id);network.set(false)
            XCTAssertFalse(cancelled.takeDeferredReconnect(c,ownerCurrent:true));XCTAssertFalse(cancelled.declaredRefreshUsed)
            network.set(true)
            let changed=SharedReferenceDASHRecoveryOwner(mediaID:UUID(),movie:recoveryMovie,cid:Self.cid,catalog:catalog,
                reconnectNetworkUnavailable:{network.value})
            let a=try XCTUnwrap(reserve(changed,reason(.terminalStall)))
            #if os(macOS)
            try account.saveLoginCookies(["DedeUserID":"310012","SESSDATA":"fixture2","bili_jct":"fixture-csrf2"],credentialKind:.web)
            #else
            try account.saveLoginCookies(["DedeUserID":"310012","SESSDATA":"fixture2","bili_jct":"fixture-csrf2"])
            #endif
            // Login makes the new account main, but this fixture has explicitly
            // enabled multi-account routing. Playback remains the original role
            // until the real shared SessionStore role selection changes it.
            XCTAssertEqual(catalog.snapshot().accountMID,310011)
            XCTAssertEqual(catalog.snapshot(),auth)
            try account.selectPlaybackAccount(mid:310012)
            XCTAssertEqual(catalog.snapshot().accountMID,310012)
            XCTAssertNotEqual(catalog.snapshot(),auth)
            XCTAssertNotEqual(catalog.snapshot().version,auth.version)
            network.set(false)
            XCTAssertFalse(changed.takeDeferredReconnect(a,ownerCurrent:true));XCTAssertFalse(changed.declaredRefreshUsed)
            XCTAssertEqual(MacReferenceHTTPFixture.events(),before)
            #if os(iOS)
            XCTAssertEqual(MacReferenceLegacyTrap.requestCount,0)
            #endif
            return
        }
        if declaredRefreshFixture {
            let recoveryMovie=Movie(bvid:Self.bvid,title:"fixture",pic:nil,owner:nil,startupCID:Self.cid)
            let owner=SharedReferenceDASHRecoveryOwner(mediaID:UUID(),movie:recoveryMovie,cid:Self.cid,catalog:catalog)
            func reason(_ category:HLSBridgeRemoteFailureCategory)->HLSBridgeFailureReason {
                .init(layer:.avPlayerItem,category:category,statusCode:nil,urlHost:nil,rangeDescription:nil,underlyingDescription:"fixture actual terminal")
            }
            for rejected in [HLSBridgeRemoteFailureCategory.authDenied,.rateLimited,.cancelled,.codecUnsupported,.decoderFailed,.unknown,.externalAudioExhausted] {
                XCTAssertNil(owner.reserveDeclaredRefresh(plan:result.plan,trigger:.terminal(reason(rejected)),ownerCurrent:true,actualNativeTerminal:true))
            }
            XCTAssertNil(owner.reserveDeclaredRefresh(plan:result.plan,trigger:.expiredSignedManifest,ownerCurrent:true,actualNativeTerminal:false))
            XCTAssertNil(owner.reserveDeclaredRefresh(plan:result.plan,trigger:.terminal(reason(.timeout)),ownerCurrent:true,actualNativeTerminal:false))
            XCTAssertNil(owner.reserveDeclaredRefresh(plan:result.plan,trigger:.terminal(reason(.timeout)),ownerCurrent:false,actualNativeTerminal:true))
            XCTAssertEqual(MacReferenceHTTPFixture.events(),events)
            let real=try XCTUnwrap(owner.reserveDeclaredRefresh(plan:result.plan,trigger:.terminal(reason(.timeout)),ownerCurrent:true,actualNativeTerminal:true))
            XCTAssertNil(owner.reserveDeclaredRefresh(plan:result.plan,trigger:.terminal(reason(.timeout)),ownerCurrent:true,actualNativeTerminal:true))
            let fresh=try await owner.resolveDeclaredRefresh(real,ownerCurrent:{true})
            XCTAssertEqual(fresh.action,"refreshExactDeclaration");XCTAssertNil(fresh.retainedVideo)
            XCTAssertEqual(MacRenditionKey(fresh.plan.variant),MacRenditionKey(result.plan.variant))
            XCTAssertTrue(MPVAudioCompatibilityPolicy.sameSpec(try XCTUnwrap(fresh.plan.variant.audioStream),try XCTUnwrap(result.plan.variant.audioStream)))
            XCTAssertEqual(fresh.plan.manualManifest?.cid,Self.cid)
            XCTAssertTrue(owner.declaredRefreshUsed);XCTAssertEqual(owner.refreshAttempts,0);XCTAssertEqual(owner.compatibilityHistory.attempts,0)
            XCTAssertNil(owner.reserve(plan:fresh.plan,receipt:.init(admitted:fresh.plan.audioCandidates),source:"native",preferredVideoHost:nil,ownerCurrent:true,editingSeek:false),"General refresh consumes the same one actual fresh request slot, not audio proof")
            XCTAssertEqual(MacReferenceHTTPFixture.events().filter{$0=="wbiStart"}.count,2)
            XCTAssertEqual(MacReferenceHTTPFixture.events().filter{$0=="viewStart"}.count,1)
            let rejectedOwner=SharedReferenceDASHRecoveryOwner(mediaID:UUID(),movie:recoveryMovie,cid:Self.cid,catalog:catalog)
            var expired=result.plan;let manifest=try XCTUnwrap(result.plan.manualManifest)
            expired.manualManifest=MacRenditionManifest(bvid:manifest.bvid,cid:manifest.cid,data:manifest.data,
                expiresAt:Date().addingTimeInterval(-10),backup:manifest.backup,cellular:manifest.cellular)
            let cancelledOwner=SharedReferenceDASHRecoveryOwner(mediaID:UUID(),movie:recoveryMovie,cid:Self.cid,catalog:catalog)
            let cancelled=try XCTUnwrap(cancelledOwner.reserveDeclaredRefresh(plan:expired,trigger:.expiredSignedManifest,ownerCurrent:true,actualNativeTerminal:false))
            let beforeCancelled=MacReferenceHTTPFixture.events()
            do{_=try await cancelledOwner.resolveDeclaredRefresh(cancelled,ownerCurrent:{false});XCTFail("Retired PiP owner must not fetch a declaration")}
            catch CatalogError.changedScope{}
            XCTAssertEqual(MacReferenceHTTPFixture.events(),beforeCancelled)
            XCTAssertNil(cancelledOwner.reserveDeclaredRefresh(plan:expired,trigger:.expiredSignedManifest,ownerCurrent:true,actualNativeTerminal:false),"No second fresh request after cancelled exact slot")
            let exp=try XCTUnwrap(rejectedOwner.reserveDeclaredRefresh(plan:expired,trigger:.expiredSignedManifest,ownerCurrent:true,actualNativeTerminal:false))
            MacReferenceHTTPFixture.reset(holdsViewForWBI:false,omitSelectedAudio:true)
            do{_=try await rejectedOwner.resolveDeclaredRefresh(exp,ownerCurrent:{true});XCTFail("Fresh manifest lacking exact selected audio may not downgrade")}
            catch CatalogError.unsupported{}
            XCTAssertEqual(MacReferenceHTTPFixture.events().filter{$0=="wbiStart"}.count,1,"Once spent, no alternate codec or audio request")
            XCTAssertEqual(rejectedOwner.refreshAttempts,0);XCTAssertEqual(rejectedOwner.compatibilityHistory.attempts,0)
            XCTAssertNil(rejectedOwner.reserveDeclaredRefresh(plan:expired,trigger:.expiredSignedManifest,ownerCurrent:true,actualNativeTerminal:false))
            #if os(iOS)
            XCTAssertEqual(MacReferenceLegacyTrap.requestCount,0)
            #endif
            return
        }

        // The real shared fresh-recovery executor may never issue a new
        // request once the transport/UI attempt owner has been retired.
        let recoveryMovie=Movie(bvid:Self.bvid,title:"fixture",pic:nil,owner:nil,startupCID:Self.cid)
        do {
            _=try await catalog.freshAudioRecoveryPlan(movie:recoveryMovie,cid:Self.cid,original:result.plan,
                excludedAudioURLs:[],cdnConfiguration:result.plan.networkSelection,entryIntent:.recovery,
                audioHasConfirmedExhaustion:true,ownerIsCurrent:{false})
            XCTFail("retired owner unexpectedly got a fresh recovery plan")
        }catch CatalogError.changedScope {}
        XCTAssertEqual(MacReferenceHTTPFixture.events(),events,"retired owner must not issue fresh HTTP")
        // Same physical Mac exact-advertised manual options + executor.
        // A second real declared representation is in the fixture payload.
        let manifest=try XCTUnwrap(result.plan.manualManifest)
        let options=manifest.optionVariants(plan:result.plan)
        XCTAssertEqual(manifest.options(plan:result.plan),options.map(\.key))
        let lower=try XCTUnwrap(options.first(where:{$0.key.quality==64}))
        let switched=try await catalog.exactManualPlan(movie:recoveryMovie,cid:Self.cid,original:result.plan,
            requested:lower.key,ownerIsCurrent:{true})
        XCTAssertEqual(switched.variant.quality,64)
        XCTAssertEqual(MacRenditionKey(switched.variant),lower.key)
        XCTAssertEqual(switched.manualManifest?.cid,Self.cid)
        XCTAssertEqual(MacReferenceHTTPFixture.events(),events,"retained advertised manual switch must not fetch again")
        do{
            _=try await catalog.exactManualPlan(movie:recoveryMovie,cid:Self.cid,original:result.plan,
                requested:lower.key,ownerIsCurrent:{false})
            XCTFail("retired owner obtained a manual plan")
        }catch CatalogError.changedScope{}
        result.commit()
        if verifyExplicitReady {
            let baseline=MacReferenceHTTPFixture.events()
            let (movie,selected,receipt)=try await catalog.resolveSearchVideo(bvid:Self.bvid,aid:nil,page:nil,
                cid:Self.cid,expectedAuth:auth)
            XCTAssertEqual(selected,Self.cid)
            let box=TraceBox()
            let (plan,_,actualCID,_)=try await catalog.stream(movie,selectedCID:selected,entryIntent:.manualPage,
                expectedAuth:auth,resolvedSearchReceipt:try XCTUnwrap(receipt),onReferenceReady:{box.trace=$0})
            XCTAssertEqual(actualCID,Self.cid);XCTAssertEqual(plan.variant.quality,80)
            XCTAssertEqual(box.trace?.cacheDisposition,"ready")
            XCTAssertEqual(box.trace?.producerOrder,result.trace.producerOrder)
            XCTAssertNil(box.trace?.coldStartupProof)
            let after=Array(MacReferenceHTTPFixture.events().dropFirst(baseline.count))
            XCTAssertEqual(after,["viewStart","viewBody"],"Exact READY link revalidates metadata but must never fetch redundant WBI")
            return
        }
        // A normal card on iOS uses the same Mac default-entry cache claim,
        // not an old mobile foreground owner; its warm evidence is identical.
        #if os(macOS)
        let retained=try await openLink(explicit:false)
        #else
        let seed=VideoItem(bvid:Self.bvid,aid:170001,title:"fixture",pic:nil,desc:nil,duration:nil,pubdate:nil,owner:nil,stat:nil,cid:Self.cid,pages:nil,dimension:nil)
        // Actual ordinary card adapter mints a pending owner synchronously
        // and window navigation can begin before it is awaited. Superseding
        // it before VM consumption cannot publish or consume the ready cache.
        let oldPending=try coordinator.beginCard(video:seed)
        XCTAssertFalse(try XCTUnwrap(result.authority).isLive)
        // Task.immediate can finish the stale route's actual READY lookup
        // synchronously before its pending receipt is consumed. Already
        // committed immutable package must still remain reusable.
        XCTAssertTrue(catalog.visibleStartupCoverage().ready.contains(Self.bvid))
        let currentPending=try coordinator.beginCard(video:seed)
        XCTAssertNotEqual(oldPending.id,currentPending.id)
        do{
            _=try await oldPending.resolve()
            XCTFail("superseded pending owner unexpectedly resolved")
        }catch CatalogError.changedScope{}
        let received=try await currentPending.resolve()
        XCTAssertEqual(received.id,currentPending.id)
        do{
            _=try await currentPending.resolve()
            XCTFail("a pending route may have only one consumer")
        }catch CatalogError.changedScope{}
        let retained=Outcome(plan:try XCTUnwrap(received.take(bvid:Self.bvid,cid:Self.cid)),
            trace:received.trace,commit:{received.commitAssignedPlan()},authority:received.referenceOwnerAuthority)
        XCTAssertFalse(received.referenceColdStartupAuthorized,"warm result cannot receive cold authority")
        #endif
        XCTAssertEqual(retained.trace.cacheDisposition,"ready")
        XCTAssertNil(retained.trace.coldStartupProof)
        XCTAssertEqual(retained.trace.producerOrder,result.trace.producerOrder)
        XCTAssertEqual(retained.plan.variant.quality,result.plan.variant.quality)
        XCTAssertEqual(MacReferenceHTTPFixture.events(),events,"ready claim must issue no new HTTP")
        if additionalRoutes {
            MacReferenceHTTPFixture.reset(holdsViewForWBI:false)
            #if os(macOS)
            let seed=Movie(bvid:Self.bvid,title:"fixture",pic:nil,owner:nil,aid:170001,startupCID:Self.cid)
            let (partPlan,partDetails,partCID,_)=try await catalog.stream(seed,selectedCID:222,entryIntent:.manualPage,expectedAuth:auth)
            XCTAssertEqual(partCID,222)
            XCTAssertEqual(partPlan.manualManifest?.cid,222)
            XCTAssertTrue(partDetails.pages?.contains(where:{$0.cid==222})==true)
            #else
            let partSeed=try JSONDecoder.bili.decode(VideoItem.self,from:Data(#"{"bvid":"BV17x411w7KC","aid":170001,"title":"fixture","cid":111,"pages":[{"cid":111,"page":1,"part":"P1","duration":120},{"cid":222,"page":2,"part":"P2","duration":120}]}"#.utf8))
            let decision=SharedPlaybackEntryDecision.resolve(requestedEntry:nil,explicitResume:false,preferredCID:222,
                previousBVID:Self.bvid,nextBVID:Self.bvid,previousWantsPlayback:false,autoplay:true,playbackIntentOverride:nil)
            let partPending=try coordinator.beginPart(video:partSeed,cid:222,entryDecision:decision)
            XCTAssertFalse(partPending.initialWantsPlayback,"paused same-video part must not mint a playing demand")
            let part=try await partPending.resolve()
            XCTAssertFalse(part.initialWantsPlayback)
            XCTAssertEqual(part.cid,222)
            XCTAssertEqual(part.entryIntent,.manualPage)
            XCTAssertNotNil(part.take(bvid:Self.bvid,cid:222))
            XCTAssertFalse(part.referenceColdStartupAuthorized)
            #endif
            let partEvents=MacReferenceHTTPFixture.events()
            XCTAssertEqual(partEvents.filter{$0=="viewStart"}.count,1)
            XCTAssertEqual(partEvents.filter{$0=="wbiStart"}.count,1)

            #if os(macOS)
            MacReferenceHTTPFixture.reset(holdsViewForWBI:false)
            let (movie,selected,receipt)=try await catalog.resolveSearchVideo(bvid:Self.bvid,aid:nil,page:nil,cid:222,
                expectedAuth:auth,permitsExplicitRawOverlap:false)
            let (resumePlan,_,resumeCID,_)=try await catalog.stream(movie,selectedCID:selected,entryIntent:.historyContinuation,
                expectedAuth:auth,resolvedSearchReceipt:receipt)
            XCTAssertEqual(resumeCID,222)
            XCTAssertEqual(resumePlan.manualManifest?.cid,222)
            XCTAssertEqual(SharedReferenceHistoryCoordinator.explicitResumeTime(entryIntent:.historyContinuation,
                readsHistory:true,preferredCID:selected,actualCID:resumeCID,accountResume:28,savedCID:nil,savedElapsed:nil,recoverySeconds:nil),28)
            let resumeEvents=MacReferenceHTTPFixture.events()
            XCTAssertEqual(resumeEvents.filter{$0=="wbiStart"}.count,1)
            XCTAssertEqual(resumeEvents.filter{$0=="viewStart"}.count,1,"one already-verified /view receipt is enough")
            XCTAssertLessThan(try XCTUnwrap(resumeEvents.firstIndex(of:"viewBody")),
                try XCTUnwrap(resumeEvents.firstIndex(of:"wbiStart")),"permitsExplicitRawOverlap:false forbids early raw WBI")
            #else
            MacReferenceHTTPFixture.reset(holdsViewForWBI:true)
            let url=try XCTUnwrap(URL(string:"https://www.bilibili.com/video/\(Self.bvid)?cid=222&t=28"))
            let resumed=await AppLinkRouter.playbackDestination(for:.video(bvid:Self.bvid,aid:nil,page:nil,cid:222),sourceURL:url,api:api)
            guard case .referencePending(let resumedSeed,let resumedPending,_)=resumed else{throw CatalogError.rejected}
            XCTAssertNil(resumedSeed.cid)
            XCTAssertEqual(resumedPending.requestedCID,222)
            let resumedReceipt=try await resumedPending.resolve()
            XCTAssertEqual(resumedReceipt.cid,222)
            XCTAssertEqual(resumedReceipt.entryIntent,.historyContinuation)
            XCTAssertEqual(resumedReceipt.initialResumeTarget,28)
            XCTAssertNotNil(resumedReceipt.take(bvid:Self.bvid,cid:222))
            XCTAssertFalse(resumedReceipt.referenceColdStartupAuthorized)
            let resumeEvents=MacReferenceHTTPFixture.events()
            XCTAssertEqual(resumeEvents.filter{$0=="wbiStart"}.count,1)
            XCTAssertEqual(resumeEvents.filter{$0=="viewStart"}.count,1,"one already-verified /view receipt is enough")
            XCTAssertLessThan(try XCTUnwrap(resumeEvents.firstIndex(of:"wbiStart")),
                try XCTUnwrap(resumeEvents.firstIndex(of:"viewBody")),
                "explicit CID on history continuation overlaps /view + WBI in parallel")
            #endif

            MacReferenceHTTPFixture.reset(holdsViewForWBI:false)
            #if os(macOS)
            let (pgcMovie,pgcCID)=try await catalog.resolveSearchPGC(route:.init(episodeID:901,seasonID:nil,title:"fixture",cover:nil),expectedAuth:auth)
            let (pgcPlan,pgcDetails,actualPGCCID,_)=try await catalog.stream(pgcMovie,selectedCID:pgcCID,entryIntent:.manualPage,expectedAuth:auth)
            XCTAssertEqual(pgcMovie.pgcEpisodeID,901)
            XCTAssertEqual(actualPGCCID,333)
            XCTAssertEqual(pgcPlan.manualManifest?.cid,333)
            XCTAssertEqual(pgcDetails.pgcEpisodes.first?.pgcEpisodeID,901)
            #else
            let pgc=await AppLinkRouter.playbackDestination(for:.pgcEpisode(901),sourceURL:nil,api:api)
            guard case .videoPart(let pgcRoute)=pgc else{throw CatalogError.rejected}
            let pgcReceipt=try XCTUnwrap(pgcRoute.macReferenceReceipt)
            XCTAssertEqual(pgcReceipt.movie.pgcEpisodeID,901)
            XCTAssertEqual(pgcReceipt.video.pgcEpisodeID,901)
            XCTAssertEqual(pgcReceipt.cid,333)
            XCTAssertEqual(pgcReceipt.trace.origin,.pgc)
            XCTAssertNotNil(pgcReceipt.take(bvid:pgcReceipt.video.bvid,cid:333))
            XCTAssertFalse(pgcReceipt.referenceColdStartupAuthorized)
            #endif
            let pgcEvents=MacReferenceHTTPFixture.events()
            XCTAssertEqual(pgcEvents.filter{$0=="pgcSeasonStart"}.count,1)
            XCTAssertEqual(pgcEvents.filter{$0=="pgcPlayStart"}.count,1)
            XCTAssertEqual(pgcEvents.filter{$0=="wbiStart"}.count,0)
            #if os(iOS)
            XCTAssertEqual(MacReferenceLegacyTrap.requestCount,0)
            #endif
            return
        }
        #if os(iOS)
        // Real VM actions must reject not-yet-migrated manual pathways
        // before altering the selected representation/part or issuing old HTTP.
        let vm=VideoDetailViewModel(seedVideo:received.video,api:api,libraryStore:library,sessionStore:account,
            sponsorBlockService:.shared,playbackOptions:.init(recordsPlaybackHistory:false,resumesPlaybackHistory:false,
                usesStartupCaches:false,initialSelectedPageCID:received.cid,macReferenceReceipt:received))
        XCTAssertTrue(vm.isMacReferenceRoute)
        vm.selectPlayVariant(retained.plan.variant)
        XCTAssertNil(vm.selectedPlayVariant)
        XCTAssertNotNil(vm.transientFeedbackToast)
        vm.selectPage(VideoPage(cid:999,page:9,part:"invalid",duration:10,dimension:nil))
        XCTAssertEqual(vm.selectedCID,Self.cid)
        vm.setVideoListenModeEnabled(true)
        XCTAssertEqual(vm.playbackContentMode,.video)
        let next=VideoItem(bvid:"BV1Q541167Qg",aid:nil,title:"other",pic:nil,desc:nil,duration:nil,pubdate:nil,
            owner:nil,stat:nil,cid:nil,pages:nil,dimension:nil)
        MacReferenceHTTPFixture.reset(holdsViewForWBI:false,holdsFirstViewManually:true)
        vm.selectRelatedVideoInPlace(next)
        // Same target from ended overlay must not create another owner.
        vm.performEndedOverlayCandidate(PlayerEndedOverlayCandidate(id:"other",title:"other",target:.relatedVideo(next)))
        XCTAssertEqual(vm.detail.bvid,next.bvid)
        try await waitForFixtureEvent("viewStart")
        XCTAssertEqual(MacReferenceLegacyTrap.requestCount,0)
        vm.isPlaybackInvalidatedForNavigation=true
        try await waitForFixtureEvent("viewStopped")
        XCTAssertEqual(MacReferenceHTTPFixture.events().filter{$0=="viewStart"}.count,1)
        XCTAssertEqual(MacReferenceHTTPFixture.events().filter{$0=="wbiStart"}.count,0)
        XCTAssertEqual(MacReferenceLegacyTrap.requestCount,0)
        // Actual related VM above retired its own receipt. Acquire a distinct
        // real ready owner; never revive a retired authority. No new HTTP
        // relative to the immediately preceding held-view cancellation.
        let platformEvents=MacReferenceHTTPFixture.events()
        let platformPending = try coordinator.beginCard(video: seed)
        let platformReceived = try await platformPending.resolve()
        let plan = try XCTUnwrap(platformReceived.take(bvid: Self.bvid, cid: Self.cid))
        XCTAssertEqual(platformReceived.trace.cacheDisposition, "ready")
        XCTAssertEqual(MacReferenceHTTPFixture.events(), platformEvents)
        let authority = platformReceived.referenceOwnerAuthority
        let settings = library.threadSafeRequestSettings()
        let securityOwner: @Sendable () -> Bool = {
            guard authority.isLive else { return false }
            let current = library.threadSafeRequestSettings()
            guard !current.guestModeEnabled, current.multiAccountEnabled == settings.multiAccountEnabled,
                  current.playbackStreamSourcePreference == settings.playbackStreamSourcePreference else { return false }
            let credential = account.requestAccountScope(for: .playback, multiAccountEnabled: current.multiAccountEnabled,
                guestModeEnabled: current.guestModeEnabled).credential
            return credential.isLoggedIn && credential.isPurposeEnabled && credential.accountMID == plan.accountMID
                && credential.version == plan.credentialVersion
        }
        let context = try XCTUnwrap(ReferencePlaybackContext(receipt: platformReceived, plan: plan, securityOwner: securityOwner))
        let variant = plan.variant
        let base = PlayerStreamSource(metricsID: Self.bvid, videoURL: variant.videoURL, audioURL: variant.audioURL,
            videoStream: variant.videoStream, audioStream: variant.audioStream, alternateVideoRenditions: [],
            referer: "https://www.bilibili.com/", httpHeaders: [:], title: "fixture", durationHint: 120,
            isLiveStream: false, isLiveHLS: false, liveHLSFormat: nil, resumeTime: 0,
            dynamicRange: variant.dynamicRange, cdnPreference: .automatic)
        let avEngine = AVPlayerHLSBridgeEngine(audioSession: PlaybackAudioSession(deactivate: { true }, activate: { true }))
        let oldPlayer = PlayerStateViewModel(videoURL: variant.videoURL, audioURL: variant.audioURL,
            videoStream: variant.videoStream, audioStream: variant.audioStream, title: "fixture", referer: base.referer,
            metricsID: Self.bvid, engine: avEngine)
        let newPlayer = PlayerStateViewModel(videoURL: variant.videoURL, audioURL: variant.audioURL,
            videoStream: variant.videoStream, audioStream: variant.audioStream, title: "fixture", referer: base.referer,
            metricsID: Self.bvid, engine: PlayerLifecycleEngineSpy(isPlaying: false))
        defer { oldPlayer.stop(reason: .navigation); newPlayer.stop(reason: .navigation) }
        let oldID = oldPlayer.referencePlaybackOwnerID, newID = newPlayer.referencePlaybackOwnerID
        XCTAssertTrue(context.bind(ownerID: oldID))
        oldPlayer.referencePlaybackContext = context
        XCTAssertFalse(context.bind(ownerID: newID))
        let queued=try XCTUnwrap(context.issueNativeQueuePermit(ownerID:oldID,generation:41,plan:plan,validate:securityOwner))
        XCTAssertTrue(queued.permitsPending(generation:41))
        XCTAssertFalse(queued.claim(generation:42))
        XCTAssertFalse(context.ownsNativeSubmission(ownerID:oldID,attempt:.mobile(41)),"enqueue is not an actual native submission")
        let resumed = try XCTUnwrap(context.sourceForPlatformTransition(base: base, position: 17.5, mode: .video))
        XCTAssertEqual(resumed.resumeTime, 17.5)
        XCTAssertEqual(resumed.videoURL, variant.videoURL)
        XCTAssertEqual(resumed.audioURL, variant.audioURL)
        XCTAssertEqual(resumed.videoStream, variant.videoStream)
        XCTAssertEqual(resumed.audioStream, variant.audioStream)
        let av = try XCTUnwrap(context.sourceForAVTransition(base: base, position: 17.5, mode: .video))
        XCTAssertEqual(av.resumeTime, 17.5)
        XCTAssertTrue(av.alternateVideoRenditions.isEmpty)
        XCTAssertEqual(av.advertisedAudio.count, 1)
        XCTAssertTrue(plan.videoCandidates.contains(try XCTUnwrap(av.videoURL)))
        XCTAssertTrue(plan.audioCandidates.contains(try XCTUnwrap(av.audioURL)))
        let platformCapability=AVPlayerHLSBridgeEngine.canPrepareStreamSource(av)
        XCTAssertEqual(context.canOfferAVTransition(base:base),platformCapability)
        XCTAssertEqual(context.canPrepareRecoveredAVTransition(plan,base:base,position:17.5),platformCapability)
        XCTAssertEqual(MacReferenceHTTPFixture.events(),platformEvents,"A standby capability query must not spend a fresh request")
        let listen = try XCTUnwrap(context.sourceForAVTransition(base: base, position: 17.5, mode: .audioOnly))
        XCTAssertNil(listen.videoURL)
        XCTAssertNil(listen.videoStream)
        XCTAssertEqual(listen.audioStream, av.audioStream)
        XCTAssertEqual(listen.resumeTime, 17.5)
        // The actual old presentation's preflight must be side-effect free in
        // either direction, and reject invalid position/owner before transfer.
        XCTAssertTrue(oldPlayer.canTransitionReferenceListen(to:.audioOnly,position:17.5))
        XCTAssertTrue(oldPlayer.canTransitionReferenceListen(to:.video,position:17.5))
        XCTAssertFalse(oldPlayer.canTransitionReferenceListen(to:.audioOnly,position:.nan))
        XCTAssertFalse(oldPlayer.canTransitionReferenceListen(to:.video,position:-1))
        XCTAssertTrue(context.owns(ownerID:oldID))
        XCTAssertFalse(newPlayer.canTransitionReferenceListen(to:.audioOnly,position:17.5))
        XCTAssertEqual(MacReferenceHTTPFixture.events(),platformEvents)
        let declaration=try XCTUnwrap(plan.manualManifest)
        let expired=plan.retaining(.init(bvid:declaration.bvid,cid:declaration.cid,data:declaration.data,
            expiresAt:.distantPast,backup:declaration.backup,cellular:declaration.cellular))
        XCTAssertFalse(context.canAdoptRecoveredPlan(expired))
        XCTAssertTrue(context.owns(ownerID:oldID))
        #if DEBUG
            // Same native AV engine and prepare generation remain alive. Hold
            // its actual async prepare path, swap only the shared presentation
            // lease, then deliver a genuine thrown fixture error.
            let gate = ReferencePlatformFailureGate()
            avEngine.debugReferencePrepareBarrier = {
                try Task.checkCancellation()
                await gate.wait()
                try Task.checkCancellation()
                throw PlayerEngineError.unsupportedMedia
            }
            let pending = Task { @MainActor in try await avEngine.prepare(source: av) }
            for _ in 0..<100 where !gate.entered { try await Task.sleep(nanoseconds: 1_000_000) }
            guard gate.entered else {
                pending.cancel()
                _ = try? await pending.value
                XCTFail("reference AV prepare did not reach held failure boundary")
                return
            }
        #endif
        XCTAssertTrue(context.transfer(from: oldID, to: newID))
        XCTAssertFalse(queued.claim(generation:41),"held native dispatch cannot open after owner transfer")
        XCTAssertFalse(context.ownsNativeSubmission(ownerID:oldID,attempt:.mobile(41)))
        newPlayer.referencePlaybackContext = context
        XCTAssertFalse(oldPlayer.canTransitionReferenceListen(to:.audioOnly,position:17.5))
        XCTAssertFalse(oldPlayer.canTransitionReferenceListen(to:.video,position:17.5))
        XCTAssertTrue(newPlayer.canTransitionReferenceListen(to:.video,position:17.5))
        let currentQueue=try XCTUnwrap(context.issueNativeQueuePermit(ownerID:newID,generation:42,plan:plan,validate:securityOwner))
        XCTAssertTrue(currentQueue.claim(generation:42))
        context.markNativeQueueIssued(currentQueue)
        XCTAssertTrue(context.ownsNativeSubmission(ownerID:newID,attempt:.mobile(42)))
        XCTAssertFalse(currentQueue.claim(generation:42),"same native grant cannot be submitted twice")
        context.beginNativePreparation(ownerID:newID)
        XCTAssertFalse(currentQueue.wasIssued)
        XCTAssertFalse(context.ownsNativeSubmission(ownerID:newID,attempt:.mobile(42)))
        let privacyQueued=try XCTUnwrap(context.issueNativeQueuePermit(ownerID:newID,generation:43,plan:plan,validate:securityOwner))
        #if DEBUG
            gate.release()
            do { try await pending.value; XCTFail("retired AV prepare returned success") }
            catch is CancellationError { }
            catch { XCTFail("retired AV failure escaped as a current failure: \(error)") }
            XCTAssertNil(avEngine.lastFailureReason, "old AV item failure must not mutate the retired engine's error state")
            avEngine.debugReferencePrepareBarrier = nil
        #endif
        oldPlayer.stop(reason: .replacedByAnotherPlayer)
        XCTAssertFalse(context.owns(ownerID: oldID))
        XCTAssertTrue(context.owns(ownerID: newID), "actual old VM stop must not revoke the transferred lease")
        // A real privacy/account scope change invalidates the exact signed plan,
        // including already transferred presentation capability.
        library.setGuestModeEnabled(true)
        XCTAssertFalse(privacyQueued.claim(generation:43),"real account setting change before actual command retires security")
        XCTAssertFalse(securityOwner())
        XCTAssertFalse(context.owns(ownerID: newID))
        XCTAssertNil(context.sourceForAVTransition(base: base, position: 17.5, mode: .video))
        XCTAssertFalse(context.canOfferAVTransition(base:base),"Retired credential cannot advertise standby admission")
        XCTAssertFalse(context.canPrepareRecoveredAVTransition(plan,base:base,position:17.5))
        XCTAssertFalse(newPlayer.canTransitionReferenceListen(to:.audioOnly,position:17.5))
        XCTAssertFalse(newPlayer.canTransitionReferenceListen(to:.video,position:17.5))
        newPlayer.stop(reason: .navigation)
        XCTAssertFalse(context.owns(ownerID: newID))
        XCTAssertNil(context.sourceForPlatformTransition(base: base, position: 17.5, mode: .video))
        XCTAssertNil(context.sourceForAVTransition(base: base, position: 17.5, mode: .video))
        XCTAssertEqual(MacReferenceHTTPFixture.events(),platformEvents,"surface/decoder transitions must not re-fetch PlayURL")
        XCTAssertEqual(MacReferenceLegacyTrap.requestCount,0)
        #endif
    }

    #if os(iOS)
    func testCoveredReferenceReturnRebuildsRetiredOwnerAtSavedPositionAndIntent() async throws {
        try await run(knownCID: false, coveredReturn: .retired)
    }

    func testCoveredReferenceReturnKeepsLiveOwnerAndOfflinePlayerWithoutReload() async throws {
        try await run(knownCID: false, coveredReturn: .live)
        try await run(knownCID: false, coveredReturn: .offline)
    }
    #endif

    func testSharedStartupDetailSidecarGateRejectsStaleOwnerRelease() {
        let old=UUID(),current=UUID()
        var gate=MacStartupSidecarGate()
        gate.begin(old);gate.begin(current)
        XCTAssertFalse(gate.release(old));XCTAssertFalse(gate.permits(current,explicit:false))
        XCTAssertTrue(gate.permits(current,explicit:true))
        XCTAssertTrue(gate.release(current));XCTAssertFalse(gate.release(current))
        XCTAssertTrue(gate.permits(current,explicit:false))
        XCTAssertEqual(MacStartupSidecarGate.deadlineNanoseconds,1_200_000_000)
    }
    func testSharedMacEntryIntentAndRateRetentionPolicy() {
        func resolve(_ entry:PlaybackLoadEntryIntent?=nil,resume:Bool=false,cid:Int?=nil,
            previous:String?="A",next:String="A",playing:Bool=false,autoplay:Bool=true,override:Bool?=nil)->SharedPlaybackEntryDecision {
            SharedPlaybackEntryDecision.resolve(requestedEntry:entry,explicitResume:resume,preferredCID:cid,
                previousBVID:previous,nextBVID:next,previousWantsPlayback:playing,autoplay:autoplay,playbackIntentOverride:override)
        }
        XCTAssertEqual(resolve(cid:222),.init(entry:.manualPage,readsHistory:false,wantsPlayback:false,retainsRate:false))
        XCTAssertEqual(resolve(cid:222,next:"B"),.init(entry:.manualPage,readsHistory:false,wantsPlayback:true,retainsRate:false))
        XCTAssertEqual(resolve(resume:true,cid:222),.init(entry:.historyContinuation,readsHistory:true,wantsPlayback:true,retainsRate:false))
        XCTAssertEqual(resolve(.recovery,cid:222),.init(entry:.recovery,readsHistory:false,wantsPlayback:false,retainsRate:true))
        XCTAssertEqual(resolve(next:"B",override:false),.init(entry:.newOpen,readsHistory:false,wantsPlayback:false,retainsRate:true))
    }
    func testActualDeclaredTerminalAndExpiredManifestRefreshSharesOneExactRequestWithoutAudioDowngrade() async throws {
        try await run(knownCID:false,declaredRefreshFixture:true)
    }
    func testSharedDeferredTerminalReconnectRefreshesExactScopeOnlyAfterKnownOnline() async throws {
        try await run(knownCID:false,deferredReconnectFixture:true)
    }
    func testActualSharedSpeculationProducerServesConfirmedWithoutSecondHTTP() async throws {
        try await run(knownCID:false,verifySpeculativeAdapter:true)
    }
    func testActualConfirmedUnopenedReadyClaimBindsOnlyOnePreparationWithoutNewHTTP() async throws {
        try await run(knownCID:false,verifySpeculativeAdapter:true,verifyConfirmedReadyProof:true)
    }
    func testActualVerifiedUnavailableReadyPreservesSelectedLowerSpecAndRejectsMissingProof() async throws {
        try await run(knownCID:false,verifySpeculativeAdapter:true,verifyConfirmedReadyProof:true,readyRequestedQuality:112)
    }
    #if os(iOS)
    func testActualAVStandbyOwnershipRequiresForegroundTakeAndCommittedZeroResume() async throws {
        try await run(knownCID:false,ordinaryMode:.avPlayerPaused,verifySpeculativeAdapter:true)
    }
    #endif
    func testActualProgressiveStandbyRelayStrictIdentityAndHeldClaim() async throws {
        try await run(knownCID:false,ordinaryMode:.avPlayerPaused,verifySpeculativeAdapter:true,verifyProgressiveRelay:true)
    }
    #if os(iOS)
    func testActualProgressiveStandbyNativeItemTransfersWithoutNewPlayURLOrAudioFocus() async throws {
        try await run(knownCID:false,ordinaryMode:.avPlayerPaused,verifySpeculativeAdapter:true,
            verifyProgressiveRelay:true,verifyNativeProgressive:true)
    }
    /// Tiny original black-frame silent MP4 (no external media or network).
    private static func makeNativeProgressiveFixture() async throws -> Data {
        let url=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("mp4")
        defer{try? FileManager.default.removeItem(at:url)}
        let writer=try AVAssetWriter(outputURL:url,fileType:.mp4)
        writer.shouldOptimizeForNetworkUse=true
        let input=AVAssetWriterInput(mediaType:.video,outputSettings:[
            AVVideoCodecKey:AVVideoCodecType.h264,AVVideoWidthKey:64,AVVideoHeightKey:64])
        let adaptor=AVAssetWriterInputPixelBufferAdaptor(assetWriterInput:input,sourcePixelBufferAttributes:[
            kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String:64,kCVPixelBufferHeightKey as String:64])
        guard writer.canAdd(input) else{throw URLError(.cannotDecodeContentData)}
        writer.add(input)
        guard writer.startWriting() else{throw writer.error ?? URLError(.cannotDecodeContentData)}
        writer.startSession(atSourceTime:.zero)
        for frame in 0..<12 {
            let deadline=CACurrentMediaTime()+2
            while !input.isReadyForMoreMediaData && CACurrentMediaTime()<deadline {try await Task.sleep(for:.milliseconds(5))}
            var pixel:CVPixelBuffer?
            guard let pool=adaptor.pixelBufferPool,
                  CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault,pool,&pixel)==kCVReturnSuccess,
                  let pixel,input.isReadyForMoreMediaData else{throw URLError(.cannotDecodeContentData)}
            CVPixelBufferLockBaseAddress(pixel,[])
            if let bytes=CVPixelBufferGetBaseAddress(pixel){memset(bytes,0,CVPixelBufferGetDataSize(pixel))}
            CVPixelBufferUnlockBaseAddress(pixel,[])
            guard adaptor.append(pixel,withPresentationTime:CMTime(value:Int64(frame),timescale:12)) else{
                throw writer.error ?? URLError(.cannotDecodeContentData)
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else{throw writer.error ?? URLError(.cannotDecodeContentData)}
        return try Data(contentsOf:url)
    }
    #endif
    #if DEBUG && os(iOS)
    func testVerifiedInAppMiniHistorySuccessorValidatesBeforeRetirementAndKeepsExactResume() async throws {
        try await run(knownCID:false,ordinaryMode:.paused,verifySpeculativeAdapter:true,verifyHistoryMini:true)
    }
    func testVerifiedSystemMiniHistorySuccessorIgnoresLateOldFailure() async throws {
        try await run(knownCID:false,ordinaryMode:.paused,verifySpeculativeAdapter:true,verifyHistoryMini:true,historySystemMini:true)
    }
    #endif
    func testRetiredActualExplicitViewOwnerCannotPublishOrOpenWBI() async throws {
        try await run(knownCID:false,retireExplicitView:true)
    }
    func testKnownExplicitPartStartsActualWBIWhileAuthoritativeViewHeldThenReadyClaim() async throws {
        try await run(knownCID:true)
    }
    func testExactCommittedReadyExplicitLinkDoesNotStartRedundantWBI() async throws {
        try await run(knownCID:false,verifyExplicitReady:true)
    }
    func testUnknownPartUsesAuthoritativeViewBeforeActualWBIThenReadyClaim() async throws {
        try await run(knownCID:false)
    }
    func testSharedActualPartExplicitResumeAndPGCProviders() async throws {
        try await run(knownCID:true,additionalRoutes:true)
    }
    #if os(iOS)
    func testActualInitialAVPlayerPreferenceUsesSameSharedCatalogAndPresentationOwner() async throws {
        try await run(knownCID:false,ordinaryMode:.avPlayerPaused)
    }
    func testActualAVAdvertisedSameQualityHEVCToH264Fallback() async throws {
        try await run(knownCID:false,ordinaryMode:.avPlayerPaused,advertisedAVFixture:.autoCodec)
    }
    func testActualAVAdvertisedFallbackRespectsForcedHEVC() async throws {
        try await run(knownCID:false,ordinaryMode:.avPlayerPaused,advertisedAVFixture:.forcedHEVC)
    }
    func testActualAVAdvertisedSingleDURLFallbackBeforeCodec() async throws {
        try await run(knownCID:false,ordinaryMode:.avPlayerPaused,advertisedAVFixture:.progressive)
    }
    func testManualBaseURLUsesActualSharedCatalogWithoutAutomaticGrant() async throws {
        try await run(knownCID:false,ordinaryMode:.manualBase)
    }
    func testPausedOrdinaryOpenStillUsesSharedCatalogWithoutColdGrant() async throws {
        try await run(knownCID:false,ordinaryMode:.paused)
    }
    func testGuestRecommendationKeepsActualAuthenticatedPlaybackWithoutColdGrant() async throws {
        try await run(knownCID:false,ordinaryMode:.guestRecommendation)
    }
    func testGuestOrdinaryOpenUsesSharedCatalogWithoutAuthenticatedColdGrant() async throws {
        try await run(knownCID:false,ordinaryMode:.guest)
    }
    func testActualFailedPendingReadmitsNewRecoveryOwnerWithoutOldTransportOrDuplicateHTTP() async throws {
        try await run(knownCID:false,pendingCase:.retryFailure)
    }
    func testDropUnclaimedPendingCancelsActualHeldViewWithoutWBI() async throws {
        try await run(knownCID:false,pendingCase:.dropUnclaimed)
    }
    func testSupersedeActualHeldViewCannotPublishOldOwnerOrStartOldWBI() async throws {
        try await run(knownCID:false,pendingCase:.supersedeHeld)
    }
    #endif

    func testOffMainMissStartupCompletesViewWBIAndPlanWhileMainActorBlocked() async throws {
        let namespace="cc.bili.tests.offmain-miss.\(UUID().uuidString)"
        let defaults=try XCTUnwrap(UserDefaults(suiteName:namespace))
        defer{defaults.removePersistentDomain(forName:namespace)}
        defaults.set(true,forKey:CiliPrivacyStorage.incognito)
        defaults.set(80,forKey:SharedPlaybackQualityPreference.preferredKey)
        defaults.set(80,forKey:SharedPlaybackQualityPreference.cellularKey)
        defaults.set(VideoCodecPreference.forceH264.rawValue,forKey:VideoCodecPreference.storageKey)
        let configuration=URLSessionConfiguration.ephemeral
        configuration.protocolClasses=[MacReferenceHTTPFixture.self]
        MacReferenceHTTPFixture.reset(holdsViewForWBI:false)
        #if os(macOS)
        let account=SessionStore(keychain:.inMemoryOnly(service:namespace))
        #else
        let account=SessionStore(keychain:.inMemory(service:namespace))
        #endif
        try account.saveLoginCookies(["DedeUserID":"310011","SESSDATA":"fixture","bili_jct":"fixture-csrf"],credentialKind:.web)
        let auth=account.requestAccountScope(for:.playback,multiAccountEnabled:true,guestModeEnabled:false).credential
        let wbiKeys=WBIKeys(imgKey:"0123456789abcdef0123456789abcdef",subKey:"fedcba9876543210fedcba9876543210")
        MacPersistedWBIKeyStore.save(
            keys:wbiKeys,storedAt:Date(),
            accountScopeKey:MacPersistedWBIKeyStore.accountScopeKey(isLoggedIn:auth.isLoggedIn,accountMID:auth.accountMID),
            userDefaults:defaults)
        let authority=SharedReferenceCatalogAuthority(defaults:defaults,accountPolicy:{
            .init(multiAccountEnabled:true,guestModeEnabled:false,privacyGeneration:0)
        })
        let catalog=DesktopCatalog(account:account,configuration:configuration,historyDefaults:defaults,referenceAuthority:authority)
        let owner=UUID(),ownerAuthority=SharedReferenceOwnerAuthority(id:owner)
        let scope=SharedForegroundLinkScope(accountMID:try XCTUnwrap(auth.accountMID),credentialVersion:auth.version,
            networkGeneration:NetworkPathSnapshot.shared.networkGeneration,configured:.stored(in:defaults),requestedQuality:80)
        let coldDemand=DesktopCatalog.OffMainColdDemandContext(
            ownerID:owner,bvid:Self.bvid,aid:nil,page:nil,cid:Self.cid,
            confirmedAt:CACurrentMediaTime(),issuedAt:DispatchTime.now().uptimeNanoseconds,
            scope:scope,startupScope:catalog.referenceStartupScopeIdentity().scope,
            wantsPlayback:true,coldScopeIsCurrent:{ownerAuthority.isLive})
        let prep=try XCTUnwrap(try catalog.prepareOffMainMissStartup(
            bvid:Self.bvid,aid:nil,page:nil,cid:Self.cid,seed:nil,
            requestedEntry:nil,entryDecision:nil,requestedResume:nil,wantsPlayback:true,
            expectedAuth:auth,ownerAuthority:ownerAuthority,coldDemand:coldDemand,
            extraOwnerCurrent:{ownerAuthority.isLive}))

        let readySem=DispatchSemaphore(value:0)
        let boxLock=NSLock()
        var callbackRanOffMain=false
        var callbackCID=0
        var callbackHasColdProof=false
        let offMainTask=Task.detached(priority:.userInitiated) {
            try await DesktopCatalog.executeOffMainMissStartup(prep) { plan,coldProof,_,actualCID,_,_ in
                boxLock.withLock {
                    callbackRanOffMain = !Thread.isMainThread
                    callbackCID = actualCID
                    callbackHasColdProof = coldProof?.ownerID == owner && !plan.videoCandidates.isEmpty && !plan.audioCandidates.isEmpty
                }
                readySem.signal()
            }
        }
        // Deliberately block @MainActor until /view decode + WBI + MacDeclaredPlaybackPlan complete off-main!
        XCTAssertEqual(readySem.wait(timeout:.now()+3),.success,
            "Off-main MISS pipeline must finish /view + WBI + MacDeclaredPlaybackPlan while @MainActor is blocked")
        let result=try await offMainTask.value
        guard case .ready(let completed)=result else {
            XCTFail("Expected .ready from off-main MISS pipeline")
            return
        }
        XCTAssertTrue(boxLock.withLock{callbackRanOffMain})
        XCTAssertEqual(boxLock.withLock{callbackCID},Self.cid)
        XCTAssertTrue(boxLock.withLock{callbackHasColdProof})
        let (plan,_,actualCID,_,trace)=try catalog.finalizeOffMainMissStartup(completed,auth:auth,key:prep.key,referenceOwnerID:owner)
        XCTAssertEqual(actualCID,Self.cid)
        XCTAssertEqual(trace.cacheDisposition,"miss")
        XCTAssertEqual(trace.coldStartupProof?.ownerID,owner)
        XCTAssertFalse(plan.videoCandidates.isEmpty)
        let events=MacReferenceHTTPFixture.events()
        XCTAssertEqual(events.filter{$0=="viewStart"}.count,1)
        XCTAssertEqual(events.filter{$0=="wbiStart"}.count,1)
    }

    func testOffMainMissStartupAcceptsVerifiedUnavailableMax80When112PreferredWithoutFallback() async throws {
        let namespace="cc.bili.tests.offmain-miss-max80.\(UUID().uuidString)"
        let defaults=try XCTUnwrap(UserDefaults(suiteName:namespace))
        defer{defaults.removePersistentDomain(forName:namespace)}
        defaults.set(true,forKey:CiliPrivacyStorage.incognito)
        defaults.set(112,forKey:SharedPlaybackQualityPreference.preferredKey)
        defaults.set(112,forKey:SharedPlaybackQualityPreference.cellularKey)
        defaults.set(VideoCodecPreference.forceH264.rawValue,forKey:VideoCodecPreference.storageKey)
        let configuration=URLSessionConfiguration.ephemeral
        configuration.protocolClasses=[MacReferenceHTTPFixture.self]
        // Standard fixture advertises accept_quality:[80,64] (no 112 stream exists on this video).
        MacReferenceHTTPFixture.reset(holdsViewForWBI:false)
        #if os(macOS)
        let account=SessionStore(keychain:.inMemoryOnly(service:namespace))
        #else
        let account=SessionStore(keychain:.inMemory(service:namespace))
        #endif
        try account.saveLoginCookies(["DedeUserID":"310011","SESSDATA":"fixture","bili_jct":"fixture-csrf"],credentialKind:.web)
        let auth=account.requestAccountScope(for:.playback,multiAccountEnabled:true,guestModeEnabled:false).credential
        let wbiKeys=WBIKeys(imgKey:"0123456789abcdef0123456789abcdef",subKey:"fedcba9876543210fedcba9876543210")
        MacPersistedWBIKeyStore.save(
            keys:wbiKeys,storedAt:Date(),
            accountScopeKey:MacPersistedWBIKeyStore.accountScopeKey(isLoggedIn:auth.isLoggedIn,accountMID:auth.accountMID),
            userDefaults:defaults)
        let authority=SharedReferenceCatalogAuthority(defaults:defaults,accountPolicy:{
            .init(multiAccountEnabled:true,guestModeEnabled:false,privacyGeneration:0)
        })
        let catalog=DesktopCatalog(account:account,configuration:configuration,historyDefaults:defaults,referenceAuthority:authority)
        let owner=UUID(),ownerAuthority=SharedReferenceOwnerAuthority(id:owner)
        let scope=SharedForegroundLinkScope(accountMID:try XCTUnwrap(auth.accountMID),credentialVersion:auth.version,
            networkGeneration:NetworkPathSnapshot.shared.networkGeneration,configured:.stored(in:defaults),requestedQuality:112)
        let coldDemand=DesktopCatalog.OffMainColdDemandContext(
            ownerID:owner,bvid:Self.bvid,aid:nil,page:nil,cid:Self.cid,
            confirmedAt:CACurrentMediaTime(),issuedAt:DispatchTime.now().uptimeNanoseconds,
            scope:scope,startupScope:catalog.referenceStartupScopeIdentity().scope,
            wantsPlayback:true,coldScopeIsCurrent:{ownerAuthority.isLive})
        let prep=try XCTUnwrap(try catalog.prepareOffMainMissStartup(
            bvid:Self.bvid,aid:nil,page:nil,cid:Self.cid,seed:nil,
            requestedEntry:nil,entryDecision:nil,requestedResume:nil,wantsPlayback:true,
            expectedAuth:auth,ownerAuthority:ownerAuthority,coldDemand:coldDemand,
            extraOwnerCurrent:{ownerAuthority.isLive}))

        let readySem=DispatchSemaphore(value:0)
        let boxLock=NSLock()
        let expectedCID=Self.cid
        var callbackRanOffMain=false
        var callbackQuality=0
        var callbackHasColdProof=false
        let offMainTask=Task.detached(priority:.userInitiated) {
            try await DesktopCatalog.executeOffMainMissStartup(prep) { plan,coldProof,_,actualCID,_,_ in
                boxLock.withLock {
                    callbackRanOffMain = !Thread.isMainThread
                    callbackQuality = plan.variant.quality
                    callbackHasColdProof = actualCID == expectedCID && coldProof?.ownerID == owner
                }
                readySem.signal()
            }
        }
        XCTAssertEqual(readySem.wait(timeout:.now()+3),.success,
            "Off-main MISS pipeline must stay on the fast path for verified-unavailable 80p-max videos when 112 is preferred")
        let result=try await offMainTask.value
        guard case .ready(let completed)=result else {
            XCTFail("Expected .ready (not .fallbackToMainActorStream) when video legitimately maxes out at 80")
            return
        }
        XCTAssertTrue(boxLock.withLock{callbackRanOffMain})
        XCTAssertEqual(boxLock.withLock{callbackQuality},80)
        XCTAssertTrue(boxLock.withLock{callbackHasColdProof})
        XCTAssertEqual(completed.plan.variant.quality,80)
        let proof=try XCTUnwrap(completed.plan.manualManifest?.data.verifiedStartupFallback)
        XCTAssertEqual(proof.requestedQuality,112)
        XCTAssertEqual(proof.selectedQuality,80)
        let (plan,_,actualCID,commit,trace)=try catalog.finalizeOffMainMissStartup(completed,auth:auth,key:prep.key,referenceOwnerID:owner)
        XCTAssertEqual(actualCID,Self.cid)
        XCTAssertEqual(plan.variant.quality,80)
        XCTAssertNotNil(commit,"Verified unavailable fallback must retain cacheable StartupCacheCommit")
        XCTAssertEqual(trace.requestedQuality,112)
        XCTAssertEqual(trace.selectedQuality,80)
        XCTAssertEqual(trace.coldStartupProof?.ownerID,owner)
        let events=MacReferenceHTTPFixture.events()
        XCTAssertEqual(events.filter{$0=="viewStart"}.count,1)
        XCTAssertEqual(events.filter{$0=="wbiStart"}.count,1)
    }

    func testOffMainMissFallbackReusesCompletedWBIInMainActorStreamWithoutDuplicateInitialRequest() async throws {
        let namespace="cc.bili.tests.offmain-miss-fallback-reuse.\(UUID().uuidString)"
        let defaults=try XCTUnwrap(UserDefaults(suiteName:namespace))
        defer{defaults.removePersistentDomain(forName:namespace)}
        defaults.set(true,forKey:CiliPrivacyStorage.incognito)
        defaults.set(112,forKey:SharedPlaybackQualityPreference.preferredKey)
        defaults.set(112,forKey:SharedPlaybackQualityPreference.cellularKey)
        defaults.set(VideoCodecPreference.forceH264.rawValue,forKey:VideoCodecPreference.storageKey)
        let configuration=URLSessionConfiguration.ephemeral
        configuration.protocolClasses=[MacReferenceHTTPFixture.self]
        // Advertise 112 in accept_quality, but omit 112 from initial qn=112 response so genuine rescue IS required.
        // On rescue qn=80, return playable 112 stream so @MainActor stream() completes via rescue.
        let missing112Payload = #"{"quality":80,"accept_quality":[112,80,64],"dash":{"video":[{"id":80,"baseUrl":"https://upos-sz-mirrorcos.bilivideo.com/v80.m4s?deadline=1999999999","bandwidth":2200000,"codecs":"avc1.640028","codecid":7,"width":1920,"height":1080,"frameRate":"30"}],"audio":[{"id":30280,"baseUrl":"https://upos-sz-mirrorcos.bilivideo.com/a.m4s?deadline=1999999999","bandwidth":128000,"codecs":"mp4a.40.2"}]}}"#
        let rescued112Payload = #"{"quality":112,"accept_quality":[112,80,64],"dash":{"video":[{"id":112,"baseUrl":"https://upos-sz-mirrorcos.bilivideo.com/v112.m4s?deadline=1999999999","bandwidth":4200000,"codecs":"avc1.640028","codecid":7,"width":1920,"height":1080,"frameRate":"30"},{"id":80,"baseUrl":"https://upos-sz-mirrorcos.bilivideo.com/v80.m4s?deadline=1999999999","bandwidth":2200000,"codecs":"avc1.640028","codecid":7,"width":1920,"height":1080,"frameRate":"30"}],"audio":[{"id":30280,"baseUrl":"https://upos-sz-mirrorcos.bilivideo.com/a.m4s?deadline=1999999999","bandwidth":128000,"codecs":"mp4a.40.2"}]}}"#
        MacReferenceHTTPFixture.reset(holdsViewForWBI:false,wbiPlayDataProvider:{ qn in
            qn == 80 ? rescued112Payload : missing112Payload
        })
        #if os(macOS)
        let account=SessionStore(keychain:.inMemoryOnly(service:namespace))
        #else
        let account=SessionStore(keychain:.inMemory(service:namespace))
        #endif
        try account.saveLoginCookies(["DedeUserID":"310011","SESSDATA":"fixture","bili_jct":"fixture-csrf"],credentialKind:.web)
        let auth=account.requestAccountScope(for:.playback,multiAccountEnabled:true,guestModeEnabled:false).credential
        let wbiKeys=WBIKeys(imgKey:"0123456789abcdef0123456789abcdef",subKey:"fedcba9876543210fedcba9876543210")
        MacPersistedWBIKeyStore.save(
            keys:wbiKeys,storedAt:Date(),
            accountScopeKey:MacPersistedWBIKeyStore.accountScopeKey(isLoggedIn:auth.isLoggedIn,accountMID:auth.accountMID),
            userDefaults:defaults)
        let authority=SharedReferenceCatalogAuthority(defaults:defaults,accountPolicy:{
            .init(multiAccountEnabled:true,guestModeEnabled:false,privacyGeneration:0)
        })
        let catalog=DesktopCatalog(account:account,configuration:configuration,historyDefaults:defaults,referenceAuthority:authority)
        let owner=UUID(),ownerAuthority=SharedReferenceOwnerAuthority(id:owner)
        let scope=SharedForegroundLinkScope(accountMID:try XCTUnwrap(auth.accountMID),credentialVersion:auth.version,
            networkGeneration:NetworkPathSnapshot.shared.networkGeneration,configured:.stored(in:defaults),requestedQuality:112)
        let coldDemand=DesktopCatalog.OffMainColdDemandContext(
            ownerID:owner,bvid:Self.bvid,aid:nil,page:nil,cid:Self.cid,
            confirmedAt:CACurrentMediaTime(),issuedAt:DispatchTime.now().uptimeNanoseconds,
            scope:scope,startupScope:catalog.referenceStartupScopeIdentity().scope,
            wantsPlayback:true,coldScopeIsCurrent:{ownerAuthority.isLive})
        let prep=try XCTUnwrap(try catalog.prepareOffMainMissStartup(
            bvid:Self.bvid,aid:nil,page:nil,cid:Self.cid,seed:nil,
            requestedEntry:nil,entryDecision:nil,requestedResume:nil,wantsPlayback:true,
            expectedAuth:auth,ownerAuthority:ownerAuthority,coldDemand:coldDemand,
            extraOwnerCurrent:{ownerAuthority.isLive}))

        let coldReadyLock=NSLock()
        var coldReadyCalled=false
        let result=try await DesktopCatalog.executeOffMainMissStartup(prep) { _,_,_,_,_,_ in
            coldReadyLock.withLock{coldReadyCalled=true}
        }
        guard case .fallbackToMainActorStream(let fb)=result else {
            XCTFail("Expected .fallbackToMainActorStream when advertised 112 is missing from WBI")
            return
        }
        XCTAssertFalse(coldReadyLock.withLock{coldReadyCalled})
        let details:DesktopCatalog.Details=try XCTUnwrap(fb.details)
        XCTAssertNotNil(fb.completedWBI,"Fallback must carry the already-completed WBI result")
        XCTAssertEqual(MacReferenceHTTPFixture.wbiQueryQualities(),[112])

        let receipt=DesktopCatalog.ResolvedSearchDetailReceipt(
            details:details,key:prep.key,account:auth,requestedCID:fb.selectedCID,
            expiresAt:Date().addingTimeInterval(20),preflightReservation:nil,
            completedOffMainWBI:fb.completedWBI,viewNetworkWindow:fb.viewNetworkWindow)
        let (plan,_,actualCID,_)=try await catalog.stream(
            fb.movie,selectedCID:fb.selectedCID,entryIntent:.newOpen,
            expectedAuth:auth,resolvedSearchReceipt:receipt)
        XCTAssertEqual(actualCID,Self.cid)
        XCTAssertEqual(plan.variant.quality,112)
        let events=MacReferenceHTTPFixture.events()
        XCTAssertEqual(events.filter{$0=="viewStart"}.count,1,"Fallback handoff must reuse /view without re-fetching")
        // Initial qn=112 from off-main must be reused (count == 1), followed only by the legitimate qn=80 rescue!
        let queries=MacReferenceHTTPFixture.wbiQueryQualities()
        XCTAssertEqual(queries,[112,80],"@MainActor stream() must reuse completed off-main qn=112 without firing a duplicate qn=112 request")
    }

    @MainActor func testSingleProgressiveDURLSkipsDASHExecuteAndSubmitsDirectly() throws {
        #if os(iOS)
        // Guard contract: iOS MPVPlayerRenderingEngine must not enter SharedReferenceDASHPreparation.execute()
        // for integrated single-DURL progressive plans (which have no DASH relay or audio task).
        XCTAssertFalse(
            MPVPlayerRenderingEngine.shouldExecuteReferenceDASHRound(
                hasReferenceRound: true,
                isReferenceProgressive: true))
        XCTAssertTrue(
            MPVPlayerRenderingEngine.shouldExecuteReferenceDASHRound(
                hasReferenceRound: true,
                isReferenceProgressive: false))
        XCTAssertFalse(
            MPVPlayerRenderingEngine.shouldExecuteReferenceDASHRound(
                hasReferenceRound: false,
                isReferenceProgressive: false))
        #endif

        let progressiveURL = URL(string: "https://upos-sz-estgoss.bilivideo.com/upgcxcode/11/22/44566581144/44566581144-1-112.mp4?deadline=4100000000")!
        let json = """
        {
          "quality": 112,
          "accept_quality": [112, 80, 64],
          "durl": [
            {
              "order": 1,
              "length": 60000,
              "size": 1048576,
              "url": "\(progressiveURL.absoluteString)"
            }
          ]
        }
        """
        let data = try JSONDecoder.bili.decode(PlayURLData.self, from: Data(json.utf8))
        let scope = PlaybackCDNRouteHealthScope(networkClass: "wifi", protocolFamily: "automatic", networkGeneration: 1)
        let expiry = Date(timeIntervalSince1970: 4_100_000_000)
        let resolved = try XCTUnwrap(
            MacDeclaredPlaybackPlan.resolve(
                data: data,
                scope: scope,
                credentialVersion: 1,
                accountMID: 310011,
                codec: .forceH264,
                preferredQuality: 112,
                isCellularNetwork: false))
        let plan = resolved.retaining(
            MacRenditionManifest(
                bvid: "BV1J2UvzBEFH",
                cid: 44_566_581_144,
                data: data,
                expiresAt: expiry,
                backup: false,
                cellular: false))
        XCTAssertTrue(SharedReferenceDASHPreparation.isSingleProgressive(plan))
        XCTAssertNil(plan.variant.videoStream)
        XCTAssertNil(plan.variant.audioStream)
        XCTAssertFalse(plan.expectsExternalAudio)
        XCTAssertTrue(plan.audioCandidates.isEmpty)

        let round = SharedReferenceDASHPreparation(
            plan: plan,
            mediaID: UUID(),
            attempt: UUID(),
            nativeAttempt: .mobile(1))
        guard case .submit(let selection) = round.prepareProgressive(video: progressiveURL, ownerCurrent: true) else {
            return XCTFail("Expected .submit for single-DURL progressive direct preparation")
        }
        XCTAssertEqual(selection.video, progressiveURL)
        XCTAssertTrue(selection.audioFiles.isEmpty)
        XCTAssertNil(selection.fallbackAudio)
        XCTAssertNil(selection.deferredInitialPrimary)
        XCTAssertNil(round.relay)
        XCTAssertNil(round.audioTask)
        XCTAssertNil(round.videoTask)

        // Native submit grant must succeed cleanly with actualRelay == nil and be single-use.
        XCTAssertTrue(round.take(selection: selection, ownerCurrent: true, actualRelay: nil))
        XCTAssertFalse(round.take(selection: selection, ownerCurrent: true, actualRelay: nil))
    }

    #if os(iOS) && DEBUG
    private final class OffMainStubRangeStream:HLSRemoteRangeTransportStream,@unchecked Sendable {
        let httpResponse:HTTPURLResponse
        let chunks:AsyncThrowingStream<Data,Error>
        init(url:URL){
            httpResponse=HTTPURLResponse(url:url,statusCode:206,httpVersion:"HTTP/1.1",headerFields:[
                "Content-Range":"bytes 0-0/8192","Content-Length":"1","ETag":"\"offmain-stub\"","Accept-Ranges":"bytes"
            ])!
            chunks=AsyncThrowingStream{ c in c.yield(Data([65])); c.finish() }
        }
        func response() async throws -> URLResponse { httpResponse }
        func cancel() {}
    }
    private final class OffMainStubRangeTransport:HLSRemoteRangeTransport,@unchecked Sendable {
        private let lock=NSLock()
        private var ranges:[String]=[]
        var recordedRanges:[String]{lock.withLock{ranges}}
        func reset(){lock.withLock{ranges=[]}}
        func start(request:URLRequest)->any HLSRemoteRangeTransportStream {
            let range=request.value(forHTTPHeaderField:"Range") ?? "-"
            lock.withLock{ranges.append(range)}
            return OffMainStubRangeStream(url:request.url ?? URL(string:"https://upos-sz-mirrorcos.bilivideo.com/v.m4s")!)
        }
    }

    func testMobileCoordinatorOffMainMissLaunchesEarlyDASHWhileMainActorBlockedAndRespectsFence() async throws {
        let namespace="cc.bili.tests.mobile-offmain.\(UUID().uuidString)"
        let defaults=try XCTUnwrap(UserDefaults(suiteName:namespace))
        defer{defaults.removePersistentDomain(forName:namespace)}
        defaults.set(true,forKey:CiliPrivacyStorage.incognito)
        defaults.set(80,forKey:SharedPlaybackQualityPreference.preferredKey)
        defaults.set(80,forKey:SharedPlaybackQualityPreference.cellularKey)
        defaults.set(VideoCodecPreference.forceH264.rawValue,forKey:VideoCodecPreference.storageKey)
        let library=LibraryStore(userDefaults:defaults)
        library.setVideoCodecPreference(.forceH264)
        library.setPreferredVideoQuality(80)
        library.setPlaybackEnginePreference(.mpv)
        library.setVideoDetailAutoplayEnabled(true)
        let account=SessionStore(keychain:.inMemory(service:namespace))
        try account.saveLoginCookies(["DedeUserID":"310011","SESSDATA":"fixture","bili_jct":"fixture-csrf"],credentialKind:.web)
        let auth=account.requestAccountScope(for:.playback,multiAccountEnabled:true,guestModeEnabled:false).credential
        MacPersistedWBIKeyStore.save(
            keys:WBIKeys(imgKey:"0123456789abcdef0123456789abcdef",subKey:"fedcba9876543210fedcba9876543210"),
            storedAt:Date(),
            accountScopeKey:MacPersistedWBIKeyStore.accountScopeKey(isLoggedIn:auth.isLoggedIn,accountMID:auth.accountMID),
            userDefaults:defaults)

        let fixtureConfig=URLSessionConfiguration.ephemeral
        fixtureConfig.protocolClasses=[MacReferenceHTTPFixture.self]
        let oldConfiguration=URLSessionConfiguration.ephemeral
        oldConfiguration.protocolClasses=[MacReferenceLegacyTrap.self]
        MacReferenceLegacyTrap.reset()
        let api=BiliAPIClient(session:URLSession(configuration:oldConfiguration),sessionStore:account,
            libraryStore:library,homeRecommendDiagnosticsStore:.shared)
        let coordinator=MobileMacReferenceCoordinator(api:api,transportConfiguration:fixtureConfig)
        api.macReferenceCoordinator=coordinator
        let resignNotification=Notification.Name("test-mobile-offmain-resign-\(UUID())")
        let stubTransport=OffMainStubRangeTransport()
        coordinator.debugAllowsEarlyDASHReservationOverride=true
        coordinator.debugForegroundRetirementNotificationOverride=resignNotification
        coordinator.debugEarlyDASHConfigureSession={ config in
            config.protocolClasses=[ProgressiveStandbyRangeFixture.self]
        }

        // 1) beginLink explicit CID: off-main MISS finishes AND launches EarlyDASHReservation while @MainActor is blocked!
        MacReferenceHTTPFixture.reset(holdsViewForWBI:false)
        stubTransport.reset()
        let launchedSem=DispatchSemaphore(value:0)
        let relayCreatedCount=OSAllocatedUnfairLock(initialState:0)
        coordinator.debugEarlyDASHRelayFactory={ scope,auth in
            relayCreatedCount.withLock{$0+=1}
            return try MPVStableVideoRangeRelay(scope:scope,httpHeaders:[:],transport:stubTransport,metricsID:Self.bvid,
                experimentalVideoAuthorization:auth)
        }
        coordinator.debugOnOffMainEarlyDASHLaunched={ _ in
            launchedSem.signal()
        }
        let pending=try coordinator.beginLink(bvid:Self.bvid,aid:nil,page:nil,cid:Self.cid,sourceURL:nil)
        // Block @MainActor BEFORE resolve() to simulate heavy SwiftUI detail mount.
        XCTAssertEqual(launchedSem.wait(timeout:.now()+3),.success,
            "EarlyDASHReservation must launch off @MainActor while @MainActor is blocked")
        XCTAssertEqual(relayCreatedCount.withLock{$0},1)
        let receipt=try await pending.resolve()
        defer{receipt.retire()}
        XCTAssertNotNil(receipt.earlyDASHReservation,"Receipt must adopt the already-running off-main EarlyDASHReservation")
        XCTAssertEqual(relayCreatedCount.withLock{$0},1,"Adopting off-main reservation must not create a second relay")
        XCTAssertTrue(receipt.referenceColdPrepareAuthorized)
        receipt.retire()

        // 2) Transient willResignActive BEFORE EarlyDASH launch suppresses EarlyDASHReservation cleanly while ordinary playback still resolves.
        MacReferenceHTTPFixture.reset(holdsViewForWBI:false,holdsFirstViewManually:true)
        stubTransport.reset()
        relayCreatedCount.withLock{$0=0}
        let launchedDuringInactive=OSAllocatedUnfairLock(initialState:false)
        coordinator.debugOnOffMainEarlyDASHLaunched={ _ in launchedDuringInactive.withLock{$0=true} }
        let pendingInactive=try coordinator.beginLink(bvid:Self.bvid,aid:nil,page:nil,cid:Self.cid,sourceURL:nil)
        try await waitForFixtureEvent("viewStart")
        NotificationCenter.default.post(name:resignNotification,object:nil)
        MacReferenceHTTPFixture.releaseHeldView()
        let receiptInactive=try await pendingInactive.resolve()
        defer{receiptInactive.retire()}
        XCTAssertFalse(launchedDuringInactive.withLock{$0},"willResignActive before launch must suppress off-main EarlyDASHReservation")
        XCTAssertEqual(relayCreatedCount.withLock{$0},0)
        XCTAssertNil(receiptInactive.earlyDASHReservation)
        receiptInactive.retire()

        // 3) Retirement after off-main EarlyDASHReservation already started (before @MainActor resolve) retires cleanly and throws changedScope.
        MacReferenceHTTPFixture.reset(holdsViewForWBI:false)
        stubTransport.reset()
        let launchedBeforeRetireSem=DispatchSemaphore(value:0)
        coordinator.debugOnOffMainEarlyDASHLaunched={ _ in launchedBeforeRetireSem.signal() }
        let pendingRetire=try coordinator.beginLink(bvid:Self.bvid,aid:nil,page:nil,cid:Self.cid,sourceURL:nil)
        XCTAssertEqual(launchedBeforeRetireSem.wait(timeout:.now()+3),.success)
        pendingRetire.retire()
        do {
            _ = try await pendingRetire.resolve()
            XCTFail("Retired pending owner must not resolve")
        } catch CatalogError.changedScope {}
        XCTAssertFalse(coordinator.owns(pendingRetire.id))

        // 4) Account scope change while /view is in flight suppresses EarlyDASHReservation and rejects stale owner.
        MacReferenceHTTPFixture.reset(holdsViewForWBI:false,holdsFirstViewManually:true)
        stubTransport.reset()
        relayCreatedCount.withLock{$0=0}
        let launchedAfterAccountSwitch=OSAllocatedUnfairLock(initialState:false)
        coordinator.debugOnOffMainEarlyDASHLaunched={ _ in launchedAfterAccountSwitch.withLock{$0=true} }
        let pendingAccountSwitch=try coordinator.beginLink(bvid:Self.bvid,aid:nil,page:nil,cid:Self.cid,sourceURL:nil)
        try await waitForFixtureEvent("viewStart")
        try account.logout()
        MacReferenceHTTPFixture.releaseHeldView()
        do {
            _ = try await pendingAccountSwitch.resolve()
            XCTFail("Account scope change must reject stale off-main owner")
        } catch CatalogError.changedScope {}
        XCTAssertFalse(launchedAfterAccountSwitch.withLock{$0})
        XCTAssertEqual(relayCreatedCount.withLock{$0},0)
    }

    func testOffMainMissDirectResolveAndResumeAutoHistoryTransportAuthorization() async throws {
        let namespace="cc.bili.tests.mobile-1180-resume.\(UUID().uuidString)"
        let defaults=try XCTUnwrap(UserDefaults(suiteName:namespace))
        defer{defaults.removePersistentDomain(forName:namespace)}
        defaults.set(false,forKey:CiliPrivacyStorage.incognito)
        defaults.set(80,forKey:SharedPlaybackQualityPreference.preferredKey)
        defaults.set(80,forKey:SharedPlaybackQualityPreference.cellularKey)
        defaults.set(VideoCodecPreference.forceH264.rawValue,forKey:VideoCodecPreference.storageKey)
        let library=LibraryStore(userDefaults:defaults)
        library.setVideoCodecPreference(.forceH264)
        library.setPreferredVideoQuality(80)
        library.setPlaybackEnginePreference(.mpv)
        library.setVideoDetailAutoplayEnabled(true)
        let account=SessionStore(keychain:.inMemory(service:namespace))
        try account.saveLoginCookies(["DedeUserID":"310011","SESSDATA":"fixture","bili_jct":"fixture-csrf"],credentialKind:.web)
        let auth=account.requestAccountScope(for:.playback,multiAccountEnabled:true,guestModeEnabled:false).credential
        MacPersistedWBIKeyStore.save(
            keys:WBIKeys(imgKey:"0123456789abcdef0123456789abcdef",subKey:"fedcba9876543210fedcba9876543210"),
            storedAt:Date(),
            accountScopeKey:MacPersistedWBIKeyStore.accountScopeKey(isLoggedIn:auth.isLoggedIn,accountMID:auth.accountMID),
            userDefaults:defaults)

        let fixtureConfig=URLSessionConfiguration.ephemeral
        fixtureConfig.protocolClasses=[MacReferenceHTTPFixture.self]
        let oldConfiguration=URLSessionConfiguration.ephemeral
        oldConfiguration.protocolClasses=[MacReferenceLegacyTrap.self]
        MacReferenceLegacyTrap.reset()
        let api=BiliAPIClient(session:URLSession(configuration:oldConfiguration),sessionStore:account,
            libraryStore:library,homeRecommendDiagnosticsStore:.shared)
        let coordinator=MobileMacReferenceCoordinator(api:api,transportConfiguration:fixtureConfig)
        api.macReferenceCoordinator=coordinator
        let stubTransport=OffMainStubRangeTransport()
        let relayCreatedCount=OSAllocatedUnfairLock(initialState:0)
        coordinator.debugAllowsEarlyDASHReservationOverride=true
        coordinator.debugEarlyDASHConfigureSession={ config in
            config.protocolClasses=[ProgressiveStandbyRangeFixture.self]
        }
        coordinator.debugEarlyDASHRelayFactory={ scope,auth in
            relayCreatedCount.withLock{$0+=1}
            return try MPVStableVideoRangeRelay(scope:scope,httpHeaders:[:],transport:stubTransport,metricsID:Self.bvid,
                experimentalVideoAuthorization:auth)
        }

        // 1) Logged-in card tap (`incognito == false`, `hasAutomaticResumeAdmission == true`) MUST use
        //    direct off-main MISS resolution (zero wrapper Task) AND launch/adopt EarlyDASHReservation!
        MacReferenceHTTPFixture.reset(holdsViewForWBI:false)
        stubTransport.reset()
        relayCreatedCount.withLock{$0=0}
        let cardSeed=VideoItem(bvid:Self.bvid,aid:170001,title:"fixture",pic:nil,desc:nil,duration:180,pubdate:nil,owner:nil,stat:nil,cid:Self.cid,pages:nil,dimension:nil)
        let cardPending=try coordinator.beginCard(video:cardSeed)
        XCTAssertTrue(cardPending.usesDirectOffMainResolution,"Off-main MISS must resolve directly on @MainActor without wrapper Task")
        let cardReceipt=try await cardPending.resolve()
        defer{cardReceipt.retire()}
        XCTAssertTrue(cardReceipt.historyCoordinator.hasAutomaticResumeAdmission,"Logged-in card tap must have automatic history admission")
        XCTAssertNotNil(cardReceipt.earlyDASHReservation,"Logged-in card tap must launch and adopt EarlyDASHReservation")
        XCTAssertEqual(relayCreatedCount.withLock{$0},1)
        if let pre=cardReceipt.offMainPreReturnAt, let resumed=cardReceipt.mainResumedAfterOffMainAt {
            XCTAssertGreaterThanOrEqual(resumed, pre)
        }
        // Single-consumer invariant preserved on direct resolve.
        do {
            _ = try await cardPending.resolve()
            XCTFail("Second resolve on direct pending must throw changedScope")
        } catch CatalogError.changedScope {}
        // Delayed commit: automatic resume applied before commit updates pending target;
        // transport optimization stays authorized while cold-start health proof becomes false!
        XCTAssertNotNil(cardReceipt.take(bvid:Self.bvid,cid:Self.cid))
        XCTAssertFalse(cardReceipt.initialHistorySourceCommitted)
        cardReceipt.setAutomaticInitialResumeTarget(45)
        XCTAssertEqual(cardReceipt.pendingInitialResumeTarget(),45)
        XCTAssertFalse(cardReceipt.initialHistorySourceCommitted)
        XCTAssertEqual(cardReceipt.commitInitialResumeTarget(),45)
        XCTAssertTrue(cardReceipt.initialHistorySourceCommitted)
        XCTAssertTrue(cardReceipt.referenceTransportOptimizationAuthorized,"Resume > 0 must authorize transport optimizations")
        XCTAssertFalse(cardReceipt.referenceColdStartupAuthorized,"Resume > 0 must NEVER authorize cold-start health proof")
        cardReceipt.commitAssignedPlan()
        cardReceipt.retire()

        // 2) READY cache hit stays on the existing non-direct Task path.
        let readyPending=try coordinator.beginCard(video:cardSeed)
        XCTAssertFalse(readyPending.usesDirectOffMainResolution,"READY cache hit must keep existing Task path")
        let readyReceipt=try await readyPending.resolve()
        XCTAssertEqual(readyReceipt.trace.cacheDisposition,"ready")
        XCTAssertNotNil(readyReceipt.take(bvid:Self.bvid,cid:Self.cid))
        XCTAssertTrue(readyReceipt.referenceTransportOptimizationAuthorized)
        readyReceipt.retire()

        // 3) Explicit resume link (`?cid=222&t=28`, `.historyContinuation`) uses off-main MISS direct resolve
        //    and EarlyDASHReservation with parallel /view + WBI overlap while keeping `referenceColdStartupAuthorized == false`.
        let linkCoordinator=MobileMacReferenceCoordinator(api:api,transportConfiguration:fixtureConfig)
        linkCoordinator.debugAllowsEarlyDASHReservationOverride=true
        linkCoordinator.debugEarlyDASHConfigureSession={ config in config.protocolClasses=[ProgressiveStandbyRangeFixture.self] }
        linkCoordinator.debugEarlyDASHRelayFactory={ scope,auth in
            relayCreatedCount.withLock{$0+=1}
            return try MPVStableVideoRangeRelay(scope:scope,httpHeaders:[:],transport:stubTransport,metricsID:Self.bvid,
                experimentalVideoAuthorization:auth)
        }
        MacReferenceHTTPFixture.reset(holdsViewForWBI:true)
        relayCreatedCount.withLock{$0=0}
        let resumeURL=try XCTUnwrap(URL(string:"https://www.bilibili.com/video/\(Self.bvid)?cid=222&t=28"))
        let resumePending=try linkCoordinator.beginLink(bvid:Self.bvid,aid:nil,page:nil,cid:222,sourceURL:resumeURL)
        XCTAssertTrue(resumePending.usesDirectOffMainResolution)
        let resumeReceipt=try await resumePending.resolve()
        defer{resumeReceipt.retire()}
        XCTAssertEqual(resumeReceipt.entryIntent,.historyContinuation)
        XCTAssertEqual(resumeReceipt.initialResumeTarget,28)
        XCTAssertNotNil(resumeReceipt.earlyDASHReservation,"Resume .historyContinuation must adopt EarlyDASHReservation")
        XCTAssertNotNil(resumeReceipt.take(bvid:Self.bvid,cid:222))
        XCTAssertTrue(resumeReceipt.referenceTransportOptimizationAuthorized)
        XCTAssertFalse(resumeReceipt.referenceColdStartupAuthorized)
        XCTAssertFalse(resumeReceipt.referenceReadyStartupAuthorized)
        let resumeEvents=MacReferenceHTTPFixture.events()
        XCTAssertEqual(resumeEvents.filter{$0=="viewStart"}.count,1)
        XCTAssertEqual(resumeEvents.filter{$0=="wbiStart"}.count,1)
        XCTAssertLessThan(try XCTUnwrap(resumeEvents.firstIndex(of:"wbiStart")),
            try XCTUnwrap(resumeEvents.firstIndex(of:"viewBody")),
            "explicit-CID history continuation permits parallel /view + WBI overlap")
        resumeReceipt.retire()

        // 3b) Unseeded resume link (`?t=28` without `cid`) MUST keep /view -> WBI strictly serial.
        let unseededLinkCoordinator=MobileMacReferenceCoordinator(api:api,transportConfiguration:fixtureConfig)
        unseededLinkCoordinator.debugAllowsEarlyDASHReservationOverride=true
        unseededLinkCoordinator.debugEarlyDASHConfigureSession={ config in config.protocolClasses=[ProgressiveStandbyRangeFixture.self] }
        unseededLinkCoordinator.debugEarlyDASHRelayFactory={ scope,auth in
            relayCreatedCount.withLock{$0+=1}
            return try MPVStableVideoRangeRelay(scope:scope,httpHeaders:[:],transport:stubTransport,metricsID:Self.bvid,
                experimentalVideoAuthorization:auth)
        }
        MacReferenceHTTPFixture.reset(holdsViewForWBI:false)
        relayCreatedCount.withLock{$0=0}
        let unseededResumeURL=try XCTUnwrap(URL(string:"https://www.bilibili.com/video/\(Self.bvid)?t=28"))
        let unseededResumePending=try unseededLinkCoordinator.beginLink(bvid:Self.bvid,aid:nil,page:nil,cid:nil,sourceURL:unseededResumeURL)
        let unseededResumeReceipt=try await unseededResumePending.resolve()
        defer{unseededResumeReceipt.retire()}
        XCTAssertEqual(unseededResumeReceipt.entryIntent,.historyContinuation)
        XCTAssertEqual(unseededResumeReceipt.initialResumeTarget,28)
        XCTAssertFalse(unseededResumeReceipt.referenceColdStartupAuthorized)
        let unseededResumeEvents=MacReferenceHTTPFixture.events()
        XCTAssertLessThan(try XCTUnwrap(unseededResumeEvents.firstIndex(of:"viewBody")),
            try XCTUnwrap(unseededResumeEvents.firstIndex(of:"wbiStart")),
            "unseeded history continuation without explicit CID must keep /view -> WBI strictly serial")
        unseededResumeReceipt.retire()

        // 4) `beginHistory` (`sourceHistoryRequest != nil`, `resume > 0`, seeded `.historyContinuation`)
        //    uses off-main MISS + EarlyDASHReservation with `referenceTransportOptimizationAuthorized == true`,
        //    `referenceColdStartupAuthorized == false`, and parallel /view + WBI overlap when CID is seeded.
        MacReferenceHTTPFixture.reset(holdsViewForWBI:true)
        relayCreatedCount.withLock{$0=0}
        let historyReq=try XCTUnwrap(api.cloudHistoryReadRequest())
        let historyPending=try linkCoordinator.beginHistory(video:cardSeed,cid:Self.cid,target:64,sourceRequest:historyReq)
        XCTAssertTrue(historyPending.usesDirectOffMainResolution)
        let historyReceipt=try await historyPending.resolve()
        defer{historyReceipt.retire()}
        XCTAssertEqual(historyReceipt.entryIntent,.historyContinuation)
        XCTAssertEqual(historyReceipt.initialResumeTarget,64)
        XCTAssertNotNil(historyReceipt.earlyDASHReservation)
        XCTAssertNotNil(historyReceipt.take(bvid:Self.bvid,cid:Self.cid))
        XCTAssertTrue(historyReceipt.referenceTransportOptimizationAuthorized)
        XCTAssertFalse(historyReceipt.referenceColdStartupAuthorized)
        let historyEvents=MacReferenceHTTPFixture.events()
        XCTAssertEqual(historyEvents.filter{$0=="viewStart"}.count,1)
        XCTAssertEqual(historyEvents.filter{$0=="wbiStart"}.count,1)
        XCTAssertLessThan(try XCTUnwrap(historyEvents.firstIndex(of:"wbiStart")),
            try XCTUnwrap(historyEvents.firstIndex(of:"viewBody")),
            "seeded history continuation overlaps /view + WBI in parallel")
        historyReceipt.retire()

        // 4b) Changing history privacy/incognito mid-/view fails off-main `beginHistory` closed immediately
        //     (`CatalogError.changedScope`, `relayCreatedCount == 0`) even when seeded WBI overlapped /view.
        MacReferenceHTTPFixture.reset(holdsViewForWBI:false,holdsFirstViewManually:true)
        relayCreatedCount.withLock{$0=0}
        let historyReq2=try XCTUnwrap(api.cloudHistoryReadRequest())
        let historyPrivacyPending=try linkCoordinator.beginHistory(video:cardSeed,cid:Self.cid,target:64,sourceRequest:historyReq2)
        try await waitForFixtureEvent("viewStart")
        defaults.set(true,forKey:CiliPrivacyStorage.incognito)
        MacReferenceHTTPFixture.releaseHeldView()
        do {
            _ = try await historyPrivacyPending.resolve()
            XCTFail("History identity/privacy change mid-flight must fail off-main beginHistory closed")
        } catch CatalogError.changedScope {}
        XCTAssertEqual(relayCreatedCount.withLock{$0},0,"Off-main history privacy change must suppress EarlyDASHReservation")
        defaults.set(false,forKey:CiliPrivacyStorage.incognito)

        // 4c) Unseeded `.historyContinuation` (`?t=28`, `cid: nil`) mid-/view scope change fails closed BEFORE issuing WBI.
        MacReferenceHTTPFixture.reset(holdsViewForWBI:false,holdsFirstViewManually:true)
        relayCreatedCount.withLock{$0=0}
        let unseededScopePending=try unseededLinkCoordinator.beginLink(bvid:Self.bvid,aid:nil,page:nil,cid:nil,sourceURL:unseededResumeURL)
        try await waitForFixtureEvent("viewStart")
        defaults.set(PlaybackCDNPreference.cos.rawValue,forKey:SharedDeclaredPlaybackNetworkSelection.storageKey)
        MacReferenceHTTPFixture.releaseHeldView()
        do {
            _ = try await unseededScopePending.resolve()
            XCTFail("Unseeded history continuation scope change mid-flight must fail closed")
        } catch CatalogError.changedScope {}
        XCTAssertEqual(relayCreatedCount.withLock{$0},0,"Unseeded history scope change must suppress EarlyDASHReservation")
        XCTAssertEqual(MacReferenceHTTPFixture.events().filter{$0=="wbiStart"}.count,0,
            "Unseeded history continuation scope change must fail before issuing WBI")
        defaults.set(PlaybackCDNPreference.automatic.rawValue,forKey:SharedDeclaredPlaybackNetworkSelection.storageKey)

        // 5) `StartupTapMeasurementLedger.markResumeStartPositionCohort` records `resumeStartPosition`
        //    without polluting `coldStartPosition`.
        var capturedEvents:[[String:String]]=[]
        let ledger=StartupTapMeasurementLedger(clock:{ CACurrentMediaTime() },eventSink:{ capturedEvents.append($0) })
        let owner=UUID()
        _ = try XCTUnwrap(ledger.begin(bvid:Self.bvid,cid:Self.cid,source:"testResumeCohort",ownerID:owner))
        let claimed=try XCTUnwrap(ledger.claim(bvid:Self.bvid,cid:Self.cid,ownerID:owner))
        XCTAssertTrue(ledger.bind(claimed,bvid:Self.bvid,cid:Self.cid))
        ledger.recordPosition(0,for:claimed,owner:owner,cid:Self.cid)
        let attempt=try XCTUnwrap(ledger.beginAttempt(claimed,bvid:Self.bvid))
        let resumeToken=try XCTUnwrap(ledger.markResumeStartPositionCohort(claimed,attempt:attempt,targetSeconds:52))
        XCTAssertEqual(resumeToken.target,52)
        ledger.stage(claimed,attempt:attempt,name:"prepareMs",at:claimed.at + 0.01)
        ledger.recordResumeFrame(resumeToken,source:.mpvEngine,at:claimed.at + 0.5)
        let snap=try XCTUnwrap(ledger.snapshot(ownerID:owner,tapID:claimed.id,bvid:Self.bvid,cid:Self.cid,attemptID:attempt))
        XCTAssertEqual(snap.initialTargetSeconds,52)
        XCTAssertEqual(snap.totalEvidenceKind,.resumeUnqualifiedFrame)
        XCTAssertNil(snap.qualifiedDrawableMs)
        let resumeEvent=try XCTUnwrap(capturedEvents.last(where:{ $0["phase"] == "resumeUnqualifiedFrame" }))
        XCTAssertEqual(resumeEvent["cohort"],"resumeStartPosition")
        XCTAssertEqual(resumeEvent["resumeCohort"],"resumeStartPosition")
        ledger.clearSnapshot(ownerID:owner)
    }
    #endif
    private func waitForFixtureEvent(_ event:String) async throws {
        for _ in 0..<300 {
            if MacReferenceHTTPFixture.events().contains(event){return}
            try await Task.sleep(nanoseconds:10_000_000)
        }
        XCTFail("missing actual URLProtocol event: \(event)")
        throw URLError(.timedOut)
    }
    private final class TraceBox {var trace:DesktopCatalog.ReferenceTrace?}
    nonisolated private final class ReferenceReconnectNetworkFixture:@unchecked Sendable {
        private let lock=NSLock()
        private var stored:Bool?
        init(_ value:Bool?){stored=value}
        var value:Bool?{lock.withLock{stored}}
        func set(_ value:Bool?){lock.withLock{stored=value}}
    }
    #if os(iOS) && DEBUG
    @MainActor private final class ReferencePlatformFailureGate {
        private(set) var entered = false
        private var continuation: CheckedContinuation<Void, Never>?
        func wait() async {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                entered = true
            }
        }
        func release() {
            continuation?.resume()
            continuation = nil
        }
    }
    #endif
}

private final class MacReferenceHTTPFixture:URLProtocol,@unchecked Sendable {
    private static let lock=NSLock()
    nonisolated(unsafe) private static var eventLog:[String]=[]
    nonisolated(unsafe) private static var hold=false
    nonisolated(unsafe) private static var holdFirstManually=false
    nonisolated(unsafe) private static var holdFirstWBIManually=false
    nonisolated(unsafe) private static var failFirstView=false
    nonisolated(unsafe) private static var omitAudio=false
    nonisolated(unsafe) private static var advertisedAVFixture=false
    nonisolated(unsafe) private static var fixtureProgressive=false
    nonisolated(unsafe) private static var progressiveOnly=false
    nonisolated(unsafe) private static var wbiPlayDataProvider:(@Sendable (Int?)->String)?=nil
    nonisolated(unsafe) private static var wbiQueries:[Int]=[]
    nonisolated(unsafe) private static var fence=DispatchSemaphore(value:0)
    private let cancellationLock=NSLock()
    private var stopped=false
    private var manualHeldView=false
    private var manualHeldWBI=false
    static func reset(holdsViewForWBI:Bool,holdsFirstViewManually:Bool=false,omitSelectedAudio:Bool=false,failsFirstView:Bool=false,advertisedAVFixture:Bool=false,includesProgressive:Bool=false,holdsFirstWBIManually:Bool=false,progressiveOnly:Bool=false,wbiPlayDataProvider:(@Sendable (Int?)->String)?=nil) {
        lock.lock();defer{lock.unlock()}
        eventLog=[];wbiQueries=[];hold=holdsViewForWBI;holdFirstManually=holdsFirstViewManually;holdFirstWBIManually=holdsFirstWBIManually;omitAudio=omitSelectedAudio
        failFirstView=failsFirstView;self.advertisedAVFixture=advertisedAVFixture;fixtureProgressive=includesProgressive;self.progressiveOnly=progressiveOnly;self.wbiPlayDataProvider=wbiPlayDataProvider;fence=DispatchSemaphore(value:0)
    }
    static func wbiQueryQualities()->[Int]{lock.lock();defer{lock.unlock()};return wbiQueries}
    private static func currentPlayData(qn:Int?=nil)->String {
        let customProvider=lock.withLock{wbiPlayDataProvider}
        if let customProvider { return customProvider(qn) }
        return lock.withLock{
            if progressiveOnly {
                return #"{"quality":80,"accept_quality":[80],"durl":[{"url":"https://upos-sz-mirrorcos.bilivideo.com/v80.mp4?deadline=1999999999","length":1000,"size":4096}]}"#
            }
            if advertisedAVFixture {
                let dash=Self.avFallbackPlayData
                return fixtureProgressive ? dash.replacingOccurrences(of:#""quality":80,"#,with:#""quality":80,"durl":[{"url":"https://upos-sz-mirrorcos.bilivideo.com/v80.mp4?deadline=1999999999"}],"#):dash
            }
            return omitAudio ? playData.replacingOccurrences(of:"\"id\":30280",with:"\"id\":30216"):playData
        }
    }
    static func events()->[String]{lock.lock();defer{lock.unlock()};return eventLog}
    private static func record(_ event:String){lock.lock();defer{lock.unlock()};eventLog.append(event)}
    private static func viewWait()->(gate:DispatchSemaphore,manual:Bool)?{
        lock.lock();defer{lock.unlock()}
        if holdFirstManually{holdFirstManually=false;return (fence,true)}
        return hold ? (fence,false):nil
    }
    private static func signalWBI(){lock.lock();defer{lock.unlock()};if hold{fence.signal()}}
    static func releaseHeldView(){lock.lock();defer{lock.unlock()};fence.signal()}
    private static func releaseCanceledView(){releaseHeldView()}
    private var isStopped:Bool{cancellationLock.withLock{stopped}}
    override class func canInit(with request:URLRequest)->Bool{true}
    override class func canonicalRequest(for request:URLRequest)->URLRequest{request}
    override func startLoading(){
        let path=request.url?.path ?? ""
        if path=="/x/web-interface/view" {
            let wait=Self.viewWait()
            cancellationLock.withLock{manualHeldView=wait?.manual==true}
            Self.record("viewStart")
            let fails=Self.lock.withLock{let value=Self.failFirstView;Self.failFirstView=false;return value}
            if fails{client?.urlProtocol(self,didFailWithError:URLError(.timedOut));return}
            DispatchQueue.global().async{[self] in
                if let wait{_ = wait.gate.wait(timeout:.now()+3)}
                guard !isStopped else{return}
                Self.record("viewBody")
                respond(#"{"code":0,"data":{"bvid":"BV17x411w7KC","aid":170001,"title":"fixture","cid":111,"pages":[{"cid":111,"page":1,"part":"P1","duration":120},{"cid":222,"page":2,"part":"P2","duration":120}]}}"#)
            }
        }else if path.contains("/wbi/playurl") {
            let requestedQN=request.url.flatMap{URLComponents(url:$0,resolvingAgainstBaseURL:false)?.queryItems?.first(where:{$0.name=="qn"})?.value}.flatMap(Int.init)
            if let requestedQN { Self.lock.withLock{Self.wbiQueries.append(requestedQN)} }
            Self.record("wbiStart")
            if request.value(forHTTPHeaderField:"Cookie")?.contains("SESSDATA=fixture")==true {
                Self.record("wbiFixtureAuthenticated")
            }
            Self.signalWBI()
            let held=Self.lock.withLock{() -> DispatchSemaphore? in
                guard Self.holdFirstWBIManually else{return nil}
                Self.holdFirstWBIManually=false;return Self.fence
            }
            if let held {
                cancellationLock.withLock{manualHeldWBI=true}
                Self.record("wbiHeld")
                DispatchQueue.global().async{[self] in
                    _=held.wait(timeout:.now()+3)
                    guard !isStopped else{return}
                    // Unusable successful response would ordinarily enter
                    // another provider; exact cancelled ticket must fence it.
                    respond(#"{"code":0,"data":{"quality":80}}"#)
                }
            }else{respond("{\"code\":0,\"data\":"+Self.currentPlayData(qn:requestedQN)+"}")}
        }else if path=="/pgc/view/web/season" {
            Self.record("pgcSeasonStart")
            respond(#"{"code":0,"result":{"season_id":900,"title":"fixture","episodes":[{"id":901,"ep_id":901,"aid":170002,"bvid":"BV1Q541167Qg","cid":333,"title":"P1","duration":120000}]}}"#)
        }else if path=="/pgc/player/web/v2/playurl" {
            Self.record("pgcPlayStart")
            respond("{\"code\":0,\"result\":{\"video_info\":"+Self.playData+"}}")
        }else{
            Self.record("unexpected:"+path)
            respond(#"{"code":-404,"message":"unexpected fixture request"}"#)
        }
    }
    private static let avFallbackPlayData = #"{"quality":80,"accept_quality":[80,64],"dash":{"video":[{"id":80,"baseUrl":"https://upos-sz-mirrorcos.bilivideo.com/v80-hevc.m4s?deadline=1999999999","bandwidth":2200000,"codecs":"hev1.1.6.L120.90","codecid":12,"width":1920,"height":1080,"frameRate":"30"},{"id":80,"baseUrl":"https://upos-sz-mirrorcos.bilivideo.com/v80-avc.m4s?deadline=1999999999","bandwidth":2100000,"codecs":"avc1.640028","codecid":7,"width":1920,"height":1080,"frameRate":"30","SegmentBase":{"Initialization":"0-100","indexRange":"101-300"}}],"audio":[{"id":30280,"baseUrl":"https://upos-sz-mirrorcos.bilivideo.com/a80.m4s?deadline=1999999999","bandwidth":128000,"codecs":"mp4a.40.2","SegmentBase":{"Initialization":"0-100","indexRange":"101-300"}}]}}"#
    private static let playData = #"{"quality":80,"accept_quality":[80,64],"dash":{"video":[{"id":80,"baseUrl":"https://upos-sz-mirrorcos.bilivideo.com/v.m4s?deadline=1999999999","bandwidth":2200000,"codecs":"avc1.640028","codecid":7,"width":1920,"height":1080,"frameRate":"30"},{"id":64,"baseUrl":"https://upos-sz-mirrorcos.bilivideo.com/v64.m4s?deadline=1999999999","bandwidth":1100000,"codecs":"avc1.640028","codecid":7,"width":1280,"height":720,"frameRate":"30"}],"audio":[{"id":30280,"baseUrl":"https://upos-sz-mirrorcos.bilivideo.com/a.m4s?deadline=1999999999","bandwidth":128000,"codecs":"mp4a.40.2"}]}}"#
    private func respond(_ body:String){
        guard let url=request.url,let response=HTTPURLResponse(url:url,statusCode:200,httpVersion:"HTTP/1.1",
            headerFields:["Content-Type":"application/json"]) else{return}
        client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed)
        client?.urlProtocol(self,didLoad:Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading(){
        let wasManual=cancellationLock.withLock {() -> String? in
            let manual = !stopped ? (manualHeldView ? "viewStopped" : (manualHeldWBI ? "wbiStopped":nil)):nil
            stopped=true
            return manual
        }
        if let wasManual {
            Self.record(wasManual)
            Self.releaseCanceledView()
        }
    }
}

#if os(iOS)
private final class MacReferenceLegacyTrap:URLProtocol,@unchecked Sendable {
    private static let lock=NSLock()
    nonisolated(unsafe) private static var count=0
    static func reset(){lock.lock();count=0;lock.unlock()}
    static var requestCount:Int {lock.lock();defer{lock.unlock()};return count}
    override class func canInit(with request:URLRequest)->Bool{true}
    override class func canonicalRequest(for request:URLRequest)->URLRequest{request}
    override func startLoading(){
        Self.lock.lock();Self.count+=1;Self.lock.unlock()
        client?.urlProtocol(self,didFailWithError:URLError(.unsupportedURL))
    }
    override func stopLoading(){}
}
#endif


// Only the test-injected session can reach this synthetic byte object. No
// registered/global protocol and no external media request.
private final class ProgressiveStandbyRangeFixture:URLProtocol,@unchecked Sendable {
    private static let lock=NSLock()
    nonisolated(unsafe) private static var captured:[String]=[]
    nonisolated(unsafe) private static var weakETag=false
    nonisolated(unsafe) private static var beforeTerminal:(@Sendable()->Void)?
    nonisolated(unsafe) private static var media:Data?
    static func reset(weakETag:Bool,beforeTerminal:(@Sendable()->Void)?=nil,media:Data?=nil){
        lock.withLock{captured=[];self.weakETag=weakETag;self.beforeTerminal=beforeTerminal;self.media=media}
    }
    static func ranges()->[String]{lock.withLock{captured}}
    override class func canInit(with request:URLRequest)->Bool{true}
    override class func canonicalRequest(for request:URLRequest)->URLRequest{request}
    override func startLoading(){
        let range=request.value(forHTTPHeaderField:"Range") ?? "-"
        let (weak,media)=Self.lock.withLock{Self.captured.append(range);return(Self.weakETag,Self.media)}
        guard let url=request.url,url.host=="upos-sz-mirrorcos.bilivideo.com",url.path=="/v80.mp4" else{
            client?.urlProtocol(self,didFailWithError:URLError(.badURL));return
        }
        if let media {
            let parts=range.dropFirst("bytes=".count).split(separator:"-",omittingEmptySubsequences:false)
            guard range.hasPrefix("bytes="),parts.count==2,let start=Int(parts[0]),start>=0,start<media.count else {
                client?.urlProtocol(self,didFailWithError:URLError(.badURL));return
            }
            let end=min(Int(parts[1]) ?? media.count-1,media.count-1)
            guard end>=start else{client?.urlProtocol(self,didFailWithError:URLError(.badURL));return}
            let bytes=media.subdata(in:start..<(end+1))
            let response=HTTPURLResponse(url:url,statusCode:206,httpVersion:"HTTP/1.1",headerFields:[
                "Content-Range":"bytes \(start)-\(end)/\(media.count)","Content-Length":String(bytes.count),
                "ETag":"\"standby\"","Accept-Ranges":"bytes","Content-Type":"video/mp4"])!
            client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed)
            client?.urlProtocol(self,didLoad:bytes)
            client?.urlProtocolDidFinishLoading(self);return
        }
        guard ["bytes=0-0","bytes=10-10"].contains(range) else{
            client?.urlProtocol(self,didFailWithError:URLError(.badURL));return
        }
        let offset=range=="bytes=0-0" ? 0:10
        let response=HTTPURLResponse(url:url,statusCode:206,httpVersion:"HTTP/1.1",headerFields:[
            "Content-Range":"bytes \(offset)-\(offset)/4096","Content-Length":"1",
            "ETag":weak ? "W/\"standby\"":"\"standby\"","Accept-Ranges":"bytes","Content-Type":"video/mp4"])!
        client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed)
        client?.urlProtocol(self,didLoad:Data([UInt8(offset)]))
        Self.lock.withLock{Self.beforeTerminal}?()
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading(){}
}
