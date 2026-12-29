import Foundation
import QuartzCore
import XCTest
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

    private func run(knownCID:Bool) async throws {
        let namespace="cc.bili.tests.mac-reference.\(UUID().uuidString)"
        let defaults=try XCTUnwrap(UserDefaults(suiteName:namespace))
        defer{defaults.removePersistentDomain(forName:namespace)}
        defaults.set(80,forKey:SharedPlaybackQualityPreference.preferredKey)
        defaults.set(80,forKey:SharedPlaybackQualityPreference.cellularKey)
        defaults.set(VideoCodecPreference.forceH264.rawValue,forKey:VideoCodecPreference.storageKey)
        let configuration=URLSessionConfiguration.ephemeral
        configuration.protocolClasses=[MacReferenceHTTPFixture.self]
        MacReferenceHTTPFixture.reset(holdsViewForWBI:knownCID)
        #if os(macOS)
        let account=SessionStore(keychain:.inMemoryOnly(service:namespace))
        try account.saveLoginCookies(["DedeUserID":"310011","SESSDATA":"fixture","bili_jct":"fixture-csrf"],credentialKind:.web)
        let authority=SharedReferenceCatalogAuthority(defaults:defaults,accountPolicy:{
            .init(multiAccountEnabled:true,guestModeEnabled:false,privacyGeneration:0)
        })
        let catalog=DesktopCatalog(account:account,configuration:configuration,referenceAuthority:authority)
        #else
        let library=LibraryStore(userDefaults:defaults)
        library.setVideoCodecPreference(.forceH264)
        library.setPreferredVideoQuality(80)
        library.setPlaybackEnginePreference(.mpv)
        library.setVideoDetailAutoplayEnabled(true)
        let account=SessionStore(keychain:.inMemory(service:namespace))
        try account.saveLoginCookies(["DedeUserID":"310011","SESSDATA":"fixture","bili_jct":"fixture-csrf"])
        let oldConfiguration=URLSessionConfiguration.ephemeral
        oldConfiguration.protocolClasses=[MacReferenceLegacyTrap.self]
        MacReferenceLegacyTrap.reset()
        let api=BiliAPIClient(session:URLSession(configuration:oldConfiguration),sessionStore:account,
            libraryStore:library,homeRecommendDiagnosticsStore:.shared)
        let coordinator=MobileMacReferenceCoordinator(api:api,transportConfiguration:configuration)
        api.macReferenceCoordinator=coordinator
        let previousFlag=UserDefaults.standard.object(forKey:MacReferencePlaybackMode.enabledKey)
        UserDefaults.standard.set(true,forKey:MacReferencePlaybackMode.enabledKey)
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
        XCTAssertTrue(auth.isLoggedIn)
        MacPersistedWBIKeyStore.save(keys:.init(imgKey:"0123456789abcdef0123456789abcdef",
            subKey:"abcdef0123456789abcdef0123456789"),storedAt:Date(),
            accountScopeKey:MacPersistedWBIKeyStore.accountScopeKey(isLoggedIn:auth.isLoggedIn,accountMID:auth.accountMID),
            userDefaults:defaults)

        func openLink(explicit:Bool) async throws -> Outcome {
            #if os(macOS)
            let owner=UUID()
            let scope=SharedForegroundLinkScope(accountMID:try XCTUnwrap(auth.accountMID),credentialVersion:auth.version,
                networkGeneration:NetworkPathSnapshot.shared.networkGeneration,configured:.stored(in:defaults),requestedQuality:80)
            let demand=DesktopCatalog.ReferenceConfirmedDemand(ownerID:owner,bvid:Self.bvid,aid:nil,page:nil,
                cid:explicit ? Self.cid:nil,confirmedAt:CACurrentMediaTime(),issuedAt:DispatchTime.now().uptimeNanoseconds,
                scope:scope,ownerIsCurrent:{true})
            let (movie,cid,receipt)=try await catalog.resolveSearchVideo(bvid:Self.bvid,aid:nil,page:nil,
                cid:explicit ? Self.cid:nil,expectedAuth:auth)
            let box=TraceBox()
            let (plan,_,actualCID,commit)=try await catalog.stream(movie,selectedCID:cid,
                entryIntent:cid == nil ? .newOpen:.manualPage,expectedAuth:auth,resolvedSearchReceipt:receipt,
                referenceOwnerID:owner,referenceDemand:demand,onReferenceReady:{box.trace=$0})
            XCTAssertEqual(actualCID,Self.cid)
            return .init(plan:plan,trace:try XCTUnwrap(box.trace),commit:{catalog.commitOpenedStartup(commit,movie:movie,cid:actualCID)})
            #else
            let destination=await AppLinkRouter.playbackDestination(for:.video(bvid:Self.bvid,aid:nil,
                page:nil,cid:explicit ? Self.cid:nil),sourceURL:nil,api:api)
            guard case .videoPart(let route)=destination else {
                XCTFail("actual AppLink reference route did not return a verified part")
                throw CatalogError.rejected
            }
            let receipt=try XCTUnwrap(route.macReferenceReceipt)
            XCTAssertEqual(route.selectedCID,Self.cid)
            let plan=try XCTUnwrap(receipt.take(bvid:Self.bvid,cid:Self.cid))
            XCTAssertNil(receipt.take(bvid:Self.bvid,cid:Self.cid),"receipt must be one-shot")
            XCTAssertTrue(receipt.referenceColdStartupAuthorized)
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
        let cold=try XCTUnwrap(result.trace.coldStartupProof)
        XCTAssertEqual(cold.ownerID,result.trace.ownerID)
        XCTAssertEqual(cold.bvid,Self.bvid)
        XCTAssertEqual(cold.cid,Self.cid)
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
        #endif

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
        result.commit()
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
        #if os(iOS)
        XCTAssertEqual(MacReferenceLegacyTrap.requestCount,0)
        #endif
    }

    func testKnownExplicitPartStartsActualWBIWhileAuthoritativeViewHeldThenReadyClaim() async throws {
        try await run(knownCID:true)
    }
    func testUnknownPartUsesAuthoritativeViewBeforeActualWBIThenReadyClaim() async throws {
        try await run(knownCID:false)
    }
    private final class TraceBox {var trace:DesktopCatalog.ReferenceTrace?}
}

private final class MacReferenceHTTPFixture:URLProtocol,@unchecked Sendable {
    private static let lock=NSLock()
    nonisolated(unsafe) private static var eventLog:[String]=[]
    nonisolated(unsafe) private static var hold=false
    nonisolated(unsafe) private static var fence=DispatchSemaphore(value:0)
    static func reset(holdsViewForWBI:Bool) {
        lock.lock();defer{lock.unlock()}
        eventLog=[];hold=holdsViewForWBI;fence=DispatchSemaphore(value:0)
    }
    static func events()->[String]{lock.lock();defer{lock.unlock()};return eventLog}
    private static func record(_ event:String){lock.lock();defer{lock.unlock()};eventLog.append(event)}
    private static func viewWait()->DispatchSemaphore?{lock.lock();defer{lock.unlock()};return hold ? fence:nil}
    private static func signalWBI(){lock.lock();defer{lock.unlock()};fence.signal()}
    override class func canInit(with request:URLRequest)->Bool{true}
    override class func canonicalRequest(for request:URLRequest)->URLRequest{request}
    override func startLoading(){
        let path=request.url?.path ?? ""
        if path=="/x/web-interface/view" {
            Self.record("viewStart")
            let wait=Self.viewWait()
            DispatchQueue.global().async{[self] in
                if let wait{_ = wait.wait(timeout:.now()+3)}
                Self.record("viewBody")
                respond(#"{"code":0,"data":{"bvid":"BV17x411w7KC","aid":170001,"title":"fixture","cid":111,"pages":[{"cid":111,"page":1,"part":"P1","duration":10}]}}"#)
            }
        }else if path.contains("/wbi/playurl") {
            Self.record("wbiStart");Self.signalWBI()
            respond(#"{"code":0,"data":{"quality":80,"accept_quality":[80],"dash":{"video":[{"id":80,"baseUrl":"https://upos-sz-mirrorcos.bilivideo.com/v.m4s?deadline=1999999999","bandwidth":2200000,"codecs":"avc1.640028","codecid":7,"width":1920,"height":1080,"frameRate":"30"}],"audio":[{"id":30280,"baseUrl":"https://upos-sz-mirrorcos.bilivideo.com/a.m4s?deadline=1999999999","bandwidth":128000,"codecs":"mp4a.40.2"}]}}}"#)
        }else{
            Self.record("unexpected:"+path)
            respond(#"{"code":-404,"message":"unexpected fixture request"}"#)
        }
    }
    private func respond(_ body:String){
        guard let url=request.url,let response=HTTPURLResponse(url:url,statusCode:200,httpVersion:"HTTP/1.1",
            headerFields:["Content-Type":"application/json"]) else{return}
        client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed)
        client?.urlProtocol(self,didLoad:Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading(){}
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
