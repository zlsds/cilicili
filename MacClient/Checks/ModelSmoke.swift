import Foundation
#if DEBUG
/// Local URLProtocol interception, never connects to DNS or remote service.
final class AccountFenceFixture:URLProtocol,@unchecked Sendable{
    private static let lock=NSLock()
    nonisolated(unsafe) private static var starts=0
    nonisolated(unsafe) private static var stops=0
    static func counts()->(Int,Int){lock.withLock{(starts,stops)}}
    override class func canInit(with request:URLRequest)->Bool{true}
    override class func canonicalRequest(for request:URLRequest)->URLRequest{request}
    override func startLoading(){
        Self.lock.lock();Self.starts+=1;Self.lock.unlock()
        // The test changes account while this first request is in flight.
        // No response callback until cancellation; no network at all.
    }
    override func stopLoading(){Self.lock.lock();Self.stops+=1;Self.lock.unlock()}
}
#endif
@main enum Smoke {
    @MainActor static func main() async {
        var count = 0
        func test(_ condition: @autoclosure () -> Bool, _ label:String) {
            if !condition() { fatalError(label) }; count += 1
        }
        var m=KeyMap()
        test(m.values.count == DesktopCommand.allCases.count,"coverage")
        test(Set(m.values.values.map(\.label)).count == m.values.count,"unique defaults")
        test(!m.set(BindingKey(","),for:.popular),"settings retained")
        test(!m.set(BindingKey("q"),for:.openFile),"quit retained")
        test(!m.set(BindingKey("v"),for:.history),"paste retained")
        test(!m.set(BindingKey("2"),for:.openFile),"collision rejected")
        test(!m.set(BindingKey("k"),for:.popular),"play collision")
        test(!m.set(BindingKey("∂"),for:.popular),"unavailable key")
        test(m.set(BindingKey("b",option:true,shift:true),for:.openFile),"record")
        test(KeyMap(data:m.data).values == m.values,"relaunch roundtrip")
        test(KeyMap(data:Data("corrupt".utf8)).values == KeyMap().values,"corrupt defaults")
        let oldBindings=try! JSONEncoder().encode(["popular":BindingKey("3"),"openFile":BindingKey("o")])
        let migrated=KeyMap(data:oldBindings)
        test(migrated.values[.popular]==BindingKey("3"),"existing user shortcut survives new command defaults")
        test(Set(migrated.values.values.map(\.label)).count==DesktopCommand.allCases.count,"new command defaults avoid previous bindings")
        let req=BiliContentEndpoint.recommendQuery(freshIndex:2,pageSize:20)
        test(req["fresh_idx"]=="2" && req["fresh_idx_1h"]=="2" && req["ps"]=="20","same recommendation query")
        test(BiliContentEndpoint.searchQuery(keyword:"测试&?",searchType:"video",page:2,order:nil)["keyword"]=="测试&?","same search query")
        let recommend=try! JSONDecoder.bili.decode(RecommendFeedData.self,from:Data(#"{"item":[{"bvid":"BV17x411w7KC","title":"Example","goto":"av","duration":60,"owner":{"mid":10,"name":"Creator"}}]}"#.utf8))
        test(recommend.feedItems.compactMap{$0.asVideoItem()}.first?.bvid=="BV17x411w7KC","shared iPad recommendation model")
        let oldMovie=try! JSONDecoder().decode(Movie.self,from:Data(#"{"bvid":"BV17x411w7KC","title":"Old","owner":{"name":"Creator"}}"#.utf8))
        test(oldMovie.title=="Old" && oldMovie.duration==nil,"old installed history still decodes")
        let dynamic=try! JSONDecoder.bili.decode(MacDynamicVideoPage.self,from:Data(#"{"has_more":true,"offset":"next","items":[{"modules":{"module_author":{"mid":10,"name":"Creator"},"module_dynamic":{"major":{"archive":{"bvid":"BV17x411w7KC","title":"Dynamic","duration_text":"1:02"}}}}}]}"#.utf8))
        test(dynamic.movies().first?.duration==62 && dynamic.hasMore==true && dynamic.offset=="next","read-only dynamic projection")
        let comments=try! JSONDecoder.bili.decode(MacCommentPage.self,from:Data(#"{"top_replies":[{"rpid":1,"content":{"message":"Pinned"}}],"replies":[{"rpid":1,"content":{"message":"Duplicate"}},{"rpid":2,"content":{"message":"Other"}}]}"#.utf8))
        test(comments.items.count==2 && comments.items.first?.content?.message=="Pinned","pinned comments remain deduplicated")
        var gate=PlaybackCDNProbeEpochGate()
        let ctx=gate.makeContext(contextKey:"A",networkGeneration:1)
        test(gate.accepts(ctx,currentContextKey:"A",currentNetworkGeneration:1),"same scope")
        test(!gate.accepts(ctx,currentContextKey:"B",currentNetworkGeneration:1),"foreign account")
        gate.noteNetworkContextChange()
        test(!gate.accepts(ctx,currentContextKey:"A",currentNetworkGeneration:1),"expired scope")
        test(PlaybackCDNRouteEndpoint.selected(url:URL(string:"https://example.com/media?signature=secret")).displayText == "example.com","log host not token")
        let v=Movie(bvid:"BV1H3Swz7ELg",title:"Test",pic:"",owner:.init(name:"Test"))
        test(DesktopCatalog.watchPage(v)?.host=="www.bilibili.com","public URL")
        test(DesktopCatalog.watchPage(Movie(bvid:"/external?q=x",title:"",pic:"",owner:.init(name:"")))==nil,"identifier gate")
        let validA = URL(string:"https://upos-sz-mirrorhwb.bilivideo.com/v?token=a")!
        let validB = URL(string:"https://upos-sz-mirrorcos.bilivideo.com/v?token=b")!
        let signedOther = URL(string:"https://other.example/v?token=c")!
        let authURL = URL(string:"https://user:pass@upos-sz-mirrorhwb.bilivideo.com/v")!
        test(BiliDeclaredMediaPolicy.candidates(primary:validA,backups:[validA,authURL,validB,signedOther]) == [validA,validB,signedOther],"declared routes exact and distinct")
        test(BiliDeclaredMediaPolicy.acceptsRelay(validA),"relay admission")
        test(!BiliDeclaredMediaPolicy.acceptsRelay(signedOther),"external direct-only")
        test(!BiliDeclaredMediaPolicy.acceptsRelay(authURL),"credential URL rejected")
        test(BiliDeclaredMediaPolicy.mediaHeaders(["Cookie":"secret","Authorization":"secret","User-Agent":"UA"])["Cookie"] == nil,"cookie excluded from audio media")
        test(BiliDeclaredMediaPolicy.mediaHeaders(["Authorization":"secret"])["Authorization"] == nil,"auth excluded from media")
        let response = try! JSONDecoder.bili.decode(BiliResponse<BiliPage<Int>>.self,from:Data(#"{"code":0,"result":{"list":[1,2]}}"#.utf8))
        test((try! response.unwrap()).list == [1,2],"shared API result envelope")
        let bad = try! JSONDecoder.bili.decode(BiliResponse<BiliPage<Int>>.self,from:Data(#"{"code":-412,"data":{"list":[1]}}"#.utf8))
        test((try? bad.unwrap()) == nil,"risk response not decoded as success")
        test(BiliSharedCrypto.md5Hex("abc") == "900150983cd24fb0d6963f7d28e17f72","shared signer MD5")
        test(BiliVideoID.avToBV(170001) == "BV17x411w7KC","canonical conversion")
        test(BiliVideoID.bvToAV("BV17x411w7KC") == 170001,"canonical reverse")
        let url = try! BiliContentEndpoint.resolvedURL(base:URL(string:"https://api.bilibili.com")!,path:BiliContentEndpoint.detailPath,query:["bvid":"BV17x411w7KC","z":"中文&?"])
        test(URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems?.last?.value == "中文&?","query escapes")
        test(BiliVideoQuality.title(for:116) == "1080P 高帧率","shared quality labels")
        let scoped=PlaybackCDNRouteHealthScope(networkClass:"synthetic-test",networkGeneration:999)
        let fixture=#"{"code":0,"data":{"quality":80,"accept_quality":[80,80],"accept_description":["1080P","duplicate"],"dash":{"video":[{"id":80,"baseUrl":"https://upos-sz-mirrorhwb.bilivideo.com/upgcxcode/v?sig=fakeA","backupUrl":["https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/v?sig=fakeB"],"codecs":"avc1.640028","bandwidth":1000000}],"audio":[{"id":30280,"baseUrl":"https://upos-sz-mirrorhwb.bilivideo.com/upgcxcode/a?sig=fakeC","backupUrl":["https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/a?sig=fakeD"],"codecs":"mp4a.40.2","bandwidth":120000}]}}}"#
        let payload=try! JSONDecoder.bili.decode(BiliResponse<PlayURLData>.self,from:Data(fixture.utf8)).unwrap()
        let plan=MacDeclaredPlaybackPlan.resolve(data:payload,scope:scoped,credentialVersion:7,accountMID:42,codec:.fallbackWithoutAV1,health:{host,_ in .empty(host:host)})
        test(plan?.videoCandidates.count==2,"declared video route count")
        test(plan?.audioCandidates.count==2,"declared AAC route count")
        test(plan?.variant.quality==80,"duplicate advertised q supported")
        test(plan?.credentialVersion==7 && plan?.accountMID==42,"scope binding")
        test(plan?.audioCandidates.first?.absoluteString.contains("sig=fakeC")==true,"selected audio pinned")
        test(plan?.videoCandidates.last?.absoluteString.contains("sig=fakeB")==true,"signed query unchanged")
        let foreign=URL(string:"https://upos-sz-mirrorhwb.bilivideo.com/upgcxcode/foreign?sig=x")!
        let audio=payload.dash?.audio?.first
        test(DASHAudioRecovery.tracks(selected:audio,selectedURL:foreign,advertised:payload.dash?.audio ?? []).isEmpty,"foreign audio rejected")
        let candidates=plan!.audioCandidates
        test(MPVAudioStartupPrecheck.classify(error:URLError(.secureConnectionFailed),host:"a") == .transportFailure(host:"a",reason:"urle=-1200"),"1095 TLS failure typed")
        test(MPVAudioStartupPrecheck.classify(error:URLError(.timedOut),host:"a") == .unconfirmed,"1095 timeout not confirmed dead")
        test(MPVAudioStartupPrecheck.classify(statusCode:206,count:1,host:"a") == .playable,"1095 real range sample playable")
        let precheck=await MPVAudioStartupPrecheck.run(runnableURLs:[candidates[1]],knownFailedURLs:[candidates[0]],probe:{_ in .playable})
        test(precheck.audioFiles==[candidates[1].absoluteString] && precheck.skippedDeadCount==1 && precheck.probedCount==1,"1095 known failed skipped actual shared planner")
        let unknown=await MPVAudioStartupPrecheck.run(runnableURLs:candidates,knownFailedURLs:[],probe:{_ in .unconfirmed})
        test(unknown.audioFiles.isEmpty && unknown.fallbackAudio==candidates.map(\.absoluteString) && !unknown.allConfirmedUnavailable,"1095 unknown routes remain fallback-only, not dead")
        let dead=await MPVAudioStartupPrecheck.run(runnableURLs:[],knownFailedURLs:candidates,probe:{_ in .playable})
        test(dead.allConfirmedUnavailable && dead.probedCount==0 && dead.audioFiles.isEmpty,"1095 confirmed exhausted without probe")
        test(MPVAudioRecoveryTiming.minimumPostFileLoadedGrace(hasBackup:true)==2.5 && MPVAudioRecoveryTiming.attachCommandTimeout==1.7,"shared bounded audio attach timing")
        let qs=BiliSharedPlayURLQuery.base(bvid:"BV17x411w7KC",cid:11,qn:126,tryLook:false)
        test(qs["fnval"]=="4048" && qs["try_look"]==nil && qs["cid"]=="11","shared DASH query")
#if DEBUG
        let account=SessionStore(keychain:.inMemory(service:"CiliSynthetic."+UUID().uuidString))
        let before=account.threadSafeCredentialSnapshot(for:.playback,multiAccountEnabled:true)
        test(!before.isLoggedIn,"fresh isolated account")
        try! account.saveLoginCookies(["SESSDATA":"synthetic-only","DedeUserID":"42","bili_jct":"synthetic"],credentialKind:.web)
        let after=account.threadSafeCredentialSnapshot(for:.playback,multiAccountEnabled:true)
        test(after.isLoggedIn && after.accountMID==42,"shared account login snapshot")
        test(after.version != before.version,"credential version changed")
        try! account.logout()
        let out=account.threadSafeCredentialSnapshot(for:.playback,multiAccountEnabled:true)
        test(!out.isLoggedIn && out.version != after.version,"logout invalidates scope")
#endif
        let risk=BiliAPIRiskControl()
        let fakeRequest=URLRequest(url:URL(string:"https://api.bilibili.com/x/player/wbi/playurl")!)
        let fakeResponse=HTTPURLResponse(url:fakeRequest.url!,statusCode:429,httpVersion:nil,headerFields:["Retry-After":"10"])!
        let epoch=await risk.currentEpoch
        await risk.recordHTTPResponse(fakeResponse,for:fakeRequest,expectedEpoch:epoch)
        let cooled=await risk.checkCooldown(for:fakeRequest)
        test(cooled.isCoolingDown,"429 cooldown")
        await risk.advanceSessionEpoch()
        let switched=await risk.checkCooldown(for:fakeRequest)
        test(!switched.isCoolingDown,"scope cooldown reset")
        let makeCookie:(String,String,String)->HTTPCookie = {name,value,host in
            HTTPCookie(properties:[.domain:host,.path:"/",.name:name,.value:value,.secure:"TRUE"])!
        }
        let mid=makeCookie("DedeUserID","42","passport.bilibili.com")
        let sess=makeCookie("SESSDATA","synthetic","passport.bilibili.com")
        test((try? DesktopQRValidation.confirmedCookies([mid,sess]))?["DedeUserID"]=="42","explicit QR account")
        test((try? DesktopQRValidation.confirmedCookies([sess]))==nil,"no old account fallback MID")
        test((try? DesktopQRValidation.confirmedCookies([mid]))==nil,"no old session fallback")
        test((try? DesktopQRValidation.confirmedCookies([mid,sess,makeCookie("DedeUserID","43",".bilibili.com")]))==nil,"conflicting MID rejected")
        test((try? DesktopQRValidation.confirmedCookies([mid,sess,sess]))==nil,"duplicate session rejected")
        test((try? DesktopQRValidation.confirmedCookies([mid,makeCookie("SESSDATA","synthetic","bilibili.com.example")]))==nil,"foreign domain credential rejected")
        test((try? DesktopQRValidation.confirmedCookies([makeCookie("DedeUserID","0","passport.bilibili.com"),sess]))==nil,"invalid MID")
        var entry=MacHistoryEntry(movie:v,cid:123,playbackID:UUID(),elapsed:nil,duration:nil)
        entry.updateResume(elapsed:20,duration:100)
        test(entry.cid==123 && entry.elapsed==20,"typed CID resume")
        let encoded=try! JSONEncoder().encode(entry)
        let decoded=try! JSONDecoder().decode(MacHistoryEntry.self,from:encoded)
        test(entry==decoded,"typed account-history record roundtrip")
        entry.updateResume(elapsed:98,duration:100)
        test(entry.elapsed==nil,"near-end clears resume")
#if DEBUG
        let synthetic=SessionStore(keychain:.inMemory(service:"CiliFence."+UUID().uuidString))
        try! synthetic.saveLoginCookies(["SESSDATA":"fixture-A","DedeUserID":"77"])
        let config=URLSessionConfiguration.ephemeral
        config.protocolClasses=[AccountFenceFixture.self]
        let catalog=DesktopCatalog(account:synthetic,configuration:config)
        let active=Task {try await catalog.popular()}
        for _ in 0..<100 where AccountFenceFixture.counts().0==0 {
            try? await Task.sleep(nanoseconds:10_000_000)
        }
        test(AccountFenceFixture.counts().0==1,"stub observed old account request")
        try! synthetic.logout()
        let result=await active.result
        if case .success=result{fatalError("stale request unexpectedly succeeded")}
        test(AccountFenceFixture.counts().0==1,"account switch did not launch stale followup")
        test(AccountFenceFixture.counts().1>=1,"in-flight old account request cancelled")
        let a=DesktopCredentialEpoch(.init(purpose:.main,credential:after,multiAccountEnabled:true,guestModeEnabled:false))
        let b=DesktopCredentialEpoch(.init(purpose:.playback,credential:after,multiAccountEnabled:true,guestModeEnabled:false))
        a.signingKeys=WBIKeys(imgKey:"fixtureA",subKey:"fixtureB")
        test(a.scope != b.scope && b.signingKeys==nil,"WBI cache isolated")
        // Verify expectedAuth prevents old video panel/stream requests firing after account switch
        let switchAccount=SessionStore(keychain:.inMemory(service:"CiliSwitchFence."+UUID().uuidString))
        try! switchAccount.saveLoginCookies(["SESSDATA":"fixture-A","DedeUserID":"101"])
        let switchConfig=URLSessionConfiguration.ephemeral
        switchConfig.protocolClasses=[AccountFenceFixture.self]
        let switchCatalog=DesktopCatalog(account:switchAccount,configuration:switchConfig)
        let capturedComments=switchCatalog.snapshot(.interaction)
        let capturedRelated=switchCatalog.snapshot(.main)
        let capturedPlayback=switchCatalog.snapshot(.playback)
        try! switchAccount.saveLoginCookies(["SESSDATA":"fixture-B","DedeUserID":"202"])
        try! switchAccount.selectPlaybackAccount(mid:202)
        try! switchAccount.selectInteractionAccount(mid:202)
        test(switchCatalog.snapshot(.interaction) != capturedComments && switchCatalog.snapshot(.main) != capturedRelated
            && switchCatalog.snapshot(.playback) != capturedPlayback,"account switch fixture changed each request scope")
        let startsBeforeSwitchCalls=AccountFenceFixture.counts().0
        var commentsRejected=false
        do{_ = try await switchCatalog.comments(aid:12345,hot:true,expectedAuth:capturedComments)}catch CatalogError.changedScope{commentsRejected=true}catch{}
        var relatedRejected=false
        do{_ = try await switchCatalog.related(v,expectedAuth:capturedRelated)}catch CatalogError.changedScope{relatedRejected=true}catch{}
        var streamRejected=false
        do{_ = try await switchCatalog.stream(v,selectedCID:123,expectedAuth:capturedPlayback)}catch CatalogError.changedScope{streamRejected=true}catch{}
        test(commentsRejected && relatedRejected && streamRejected,"expectedAuth rejects old video calls after account switch")
        test(AccountFenceFixture.counts().0==startsBeforeSwitchCalls,"account switch sends zero stale comments/related/stream requests")
#endif
        let bounded=CiliBenchmarkManifest(schemaVersion:1,sourceCommit:"fixture",machine:"mini",mode:.synthetic,slots:1,caseIDs:["a","b"])
        test(bounded.valid,"bounded benchmark plan")
        test(!CiliBenchmarkManifest(schemaVersion:1,sourceCommit:"fixture",machine:"mini",mode:.synthetic,slots:2,caseIDs:["a"]).valid,"one benchmark slot only")
        test(!CiliBenchmarkManifest(schemaVersion:1,sourceCommit:"fixture",machine:"mini",mode:.synthetic,slots:1,caseIDs:["a","a"]).valid,"unique benchmark cases")
        let syntheticMarker=CiliBenchmarkEvent(caseID:"a",representation:"q80",codec:"avc",videoHost:nil,audioHost:nil,elapsedMilliseconds:100,evidence:.engineMarker,outcome:"success")
        let fakeFrame=CiliBenchmarkEvent(caseID:"b",representation:"q80",codec:"avc",videoHost:nil,audioHost:nil,elapsedMilliseconds:220,evidence:.drawablePresentation,outcome:"success")
        test(syntheticMarker.measuredTTFF==nil,"engine marker not presented TTFF")
        let summary=CiliBenchmarkSummary(events:[syntheticMarker,fakeFrame])
        test(summary.successfulMeasuredFrames==1 && summary.p50Milliseconds==220,"percentiles only measured presentation")
        if let stream=payload.dash?.video?.first,let first=plan?.videoCandidates.first,let backup=plan?.videoCandidates.last{
            let relayScope=try! MPVStableVideoRangeRelayScope.resolveDeclaredVideo(stream:stream,selectedVideoURL:first,
                sessionID:"synthetic",accountScope:"fixture",cdnPreference:.automatic,usesAutomaticSelection:true,
                approvedDeclaredOrder:[first,backup]).get()
            test(relayScope.approvedURLs==[first,backup],"same production relay scope")
            let foreignResult=MPVStableVideoRangeRelayScope.resolveDeclaredVideo(stream:stream,
                selectedVideoURL:URL(string:"https://upos-sz-mirrorhwb.bilivideo.com/foreign")!,sessionID:"synthetic",
                cdnPreference:.automatic,usesAutomaticSelection:true)
            test((try? foreignResult.get())==nil,"relay scope rejects foreign representation")
            let confirmed=[first:MPVStableVideoRangeRelay.RelayStartCandidateEvidence(url:first,disposition:.confirmedUnplayable,reason:"fixture",statusCode:404)]
            test(MPVStableVideoRangeRelay.selectDirectFallbackURL(primaryURL:first,approvedURLs:relayScope.approvedURLs,
                evidence:confirmed)==backup,"1093 confirmed preflight skip")
            let unknown=[first:MPVStableVideoRangeRelay.RelayStartCandidateEvidence(url:first,disposition:.timedOut,reason:"fixture",statusCode:nil)]
            test(MPVStableVideoRangeRelay.selectDirectFallbackURL(primaryURL:first,approvedURLs:relayScope.approvedURLs,
                evidence:unknown)==first,"1093 timeout not authoritative")
            let both=[first:MPVStableVideoRangeRelay.RelayStartCandidateEvidence(url:first,disposition:.confirmedUnplayable,reason:"fixture",statusCode:404),backup:MPVStableVideoRangeRelay.RelayStartCandidateEvidence(url:backup,disposition:.confirmedUnplayable,reason:"fixture",statusCode:404)]
            test(MPVStableVideoRangeRelay.selectDirectFallbackURL(primaryURL:first,approvedURLs:relayScope.approvedURLs,evidence:both)==nil,"1093 all-confirmed avoids blind reconnect")
        }else{fatalError("missing synthetic relay inputs")}
#if DEBUG
        // Mac login Keychain backend contract checks (dummy fixtures only; no real user creds)
        let macFixtureService="cc.bili.desktop.LocalSession.v1.fixture."+UUID().uuidString
        let macLegacyKey="\(macFixtureService).Fallback.SESSDATA"
        UserDefaults.standard.set("should-never-be-read",forKey:macLegacyKey)
        defer{UserDefaults.standard.removeObject(forKey:macLegacyKey)}
        let macMem=NSMutableDictionary()
        var failDelete=false
        var lastSawDPFlag:Any?
        var lastSawSyncFlag:Any?
        var lastSawAccessible:Any?
        let macFixtureStore=KeychainStore.macLoginKeychainFixture(service:macFixtureService,operations:KeychainOperations(
            update:{q,a in
                lastSawDPFlag=q[kSecUseDataProtectionKeychain as String]
                lastSawSyncFlag=q[kSecAttrSynchronizable as String]
                lastSawAccessible=a[kSecAttrAccessible as String]
                let k=q[kSecAttrAccount as String] as! String
                guard macMem[k] != nil else{return errSecItemNotFound}
                macMem[k]=a[kSecValueData as String];return errSecSuccess
            },
            add:{q in
                lastSawDPFlag=q[kSecUseDataProtectionKeychain as String]
                lastSawSyncFlag=q[kSecAttrSynchronizable as String]
                lastSawAccessible=q[kSecAttrAccessible as String]
                macMem[q[kSecAttrAccount as String] as! String]=q[kSecValueData as String];return errSecSuccess
            },
            read:{q in
                lastSawDPFlag=q[kSecUseDataProtectionKeychain as String]
                lastSawSyncFlag=q[kSecAttrSynchronizable as String]
                let k=q[kSecAttrAccount as String] as! String
                guard let d=macMem[k] as? Data else{return(errSecItemNotFound,nil)}
                return(errSecSuccess,d)
            },
            delete:{q in
                lastSawDPFlag=q[kSecUseDataProtectionKeychain as String]
                lastSawSyncFlag=q[kSecAttrSynchronizable as String]
                if failDelete{return errSecAuthFailed}
                macMem.removeObject(forKey:q[kSecAttrAccount as String] as! String);return errSecSuccess
            }))
        test(macFixtureStore.isMacLoginKeychainBackend && macFixtureStore.requiresStrictDeleteVerification,"mac login backend flags set")
        test((try? macFixtureStore.read("SESSDATA"))==nil,"mac login backend ignores UserDefaults fallback")
        let macSession=SessionStore(keychain:macFixtureStore)
        try! macSession.saveLoginCookies(["SESSDATA":"dummy-mac-sess","DedeUserID":"777001"],credentialKind:.web)
        test((lastSawDPFlag as? Bool)==false,"mac login backend explicitly sets DP=false")
        test((lastSawSyncFlag as? Bool)==false,"mac login backend explicitly non-syncable")
        test(lastSawAccessible==nil,"mac login backend omits DP-only kSecAttrAccessible")
        test(UserDefaults.standard.string(forKey:macLegacyKey)=="should-never-be-read","mac login backend never touches UserDefaults fallback")
        // Cold restart against same backing store restores session
        let macRestarted=SessionStore(keychain:macFixtureStore)
        test(macRestarted.threadSafeCredentialSnapshot(for:.playback,multiAccountEnabled:true).accountMID==777001,"cold restart restores session")
        // Strict logout failure: must NOT clear RAM or fake logout, MUST set error and bump epoch
        failDelete=true
        let vBeforeFailedLogout=macRestarted.playbackAccountCredentialVersion
        var logoutThrew=false
        do{try macRestarted.logout()}catch{logoutThrew=true}
        test(logoutThrew,"strict logout throws when Keychain delete fails")
        test(macRestarted.credentialStorageError != nil,"strict logout exposes retryable error")
        test(macRestarted.threadSafeCredentialSnapshot(for:.playback,multiAccountEnabled:true).accountMID==777001,"strict logout retains state on delete failure")
        test(macRestarted.playbackAccountCredentialVersion != vBeforeFailedLogout,"strict logout bumps epoch to cancel active work")
        // Retry logout after delete succeeds: clears RAM, storage, and error
        failDelete=false
        try! macRestarted.logout()
        test(macRestarted.credentialStorageError==nil,"logout retry clears error")
        test(!macRestarted.threadSafeCredentialSnapshot(for:.playback,multiAccountEnabled:true).isLoggedIn,"logout retry clears snapshot")
        let afterLogoutRestart=SessionStore(keychain:macFixtureStore)
        test(!afterLogoutRestart.threadSafeCredentialSnapshot(for:.playback,multiAccountEnabled:true).isLoggedIn,"logout persists across restart")
        // Default iOS path unchanged check
        let iosSuite="CiliIOSUnchanged."+UUID().uuidString
        let iosDefaults=UserDefaults(suiteName:iosSuite)!
        defer{iosDefaults.removePersistentDomain(forName:iosSuite)}
        let iosSvc="CiliIOSUnchangedSvc."+UUID().uuidString
        iosDefaults.set("ios-legacy-ok",forKey:"\(iosSvc).Fallback.SESSDATA")
        let iosMem=NSMutableDictionary()
        let iosStore=KeychainStore(service:iosSvc,defaults:iosDefaults,operations:KeychainOperations(
            update:{q,a in let k=q[kSecAttrAccount as String] as! String;guard iosMem[k] != nil else{return errSecItemNotFound};iosMem[k]=a[kSecValueData as String];return errSecSuccess},
            add:{q in iosMem[q[kSecAttrAccount as String] as! String]=q[kSecValueData as String];return errSecSuccess},
            read:{q in let k=q[kSecAttrAccount as String] as! String;guard let d=iosMem[k] as? Data else{return(errSecItemNotFound,nil)};return(errSecSuccess,d)},
            delete:{q in iosMem.removeObject(forKey:q[kSecAttrAccount as String] as! String);return errSecSuccess}))
        test(!iosStore.isMacLoginKeychainBackend && !iosStore.requiresStrictDeleteVerification,"iOS default path flags unchanged")
        test((try? iosStore.read("SESSDATA"))=="ios-legacy-ok","iOS default legacy migration preserved")
#endif
        // Remount during audioGate: must preserve user pausedIntent rather than mpv's temporary pause=yes.
        test(MacMPVSnapshotPolicy.pausedValue(audioGate:true,pausedIntent:false,actualPause:true)==false,"audioGate remount preserves playing intent")
        test(MacMPVSnapshotPolicy.pausedValue(audioGate:true,pausedIntent:true,actualPause:false)==true,"audioGate remount preserves paused intent")
        test(MacMPVSnapshotPolicy.pausedValue(audioGate:false,pausedIntent:false,actualPause:true)==true,"post-gate remount reflects actual mpv pause")
        test(MacMPVSnapshotPolicy.pausedValue(audioGate:false,pausedIntent:false,actualPause:nil)==nil,"post-gate nil pause stays nil")
        print("\(count)/\(count) model assertions passed")
    }
}
