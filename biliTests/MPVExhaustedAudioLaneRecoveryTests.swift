import Foundation
import XCTest
@testable import bili

/// Synthetic declarations; no media, account, API or native handle.
final class MPVExhaustedAudioLaneRecoveryTests:XCTestCase {
    private let scope=PlaybackCDNRouteHealthScope(networkClass:"wifi",networkGeneration:987654321)
    private let network=SharedDeclaredPlaybackNetworkSelection.automatic
    private func audio(_ id:Int,_ rate:Int,_ urls:[String])throws->DASHStream {
        let json:[String:Any]=["id":id,"bandwidth":rate,"codecs":"mp4a.40.2","mime_type":"audio/mp4",
            "base_url":urls[0],"backup_url":Array(urls.dropFirst())]
        return try JSONDecoder().decode(DASHStream.self,from:JSONSerialization.data(withJSONObject:json))
    }
    private func video(_ url:String,frameRate:String="30",bandwidth:Int=1_500_000)throws->DASHStream {
        let json:[String:Any]=["id":80,"bandwidth":bandwidth,"codecs":"hev1.1.6.L153.B0","codecid":12,
            "width":1920,"height":1080,"frame_rate":frameRate,"mime_type":"video/mp4","base_url":url]
        return try JSONDecoder().decode(DASHStream.self,from:JSONSerialization.data(withJSONObject:json))
    }
    private func receipt(_ stream:DASHStream,redirect:Bool=true)->SharedAudioAttemptReceipt {
        let urls=[URL(string:stream.baseURL)!]+stream.backupPlayURLs
        return .init(admitted:urls,confirmed:Set(urls),redirects:redirect ? Set(urls):[])
    }
    private func variant(video:DASHStream,audio:DASHStream,range:BiliVideoDynamicRange = .sdr)->PlayVariant {
        .init(quality:80,title:"1080p",videoURL:URL(string:video.baseURL),audioURL:URL(string:audio.baseURL),
            videoStream:video,audioStream:audio,codec:"HEVC",resolution:"1920x1080",frameRate:video.frameRate,
            bandwidth:video.bandwidth,isHDR:range.isHDR,badge:nil,dynamicRangeOverride:range)
    }
    private func data(video:[DASHStream],audio:[DASHStream])->PlayURLData {
        .init(code:0,message:nil,durl:nil,dash:.init(duration:150,video:video,audio:audio),quality:80,
            acceptQuality:[80],acceptDescription:["1080p"],supportFormats:nil,lastPlayTime:nil,lastPlayCID:nil)
    }
    private func url(_ path:String)->String {"https://upos-sz-mirrorcoso1.bilivideo.com/upgcxcode/fixture/\(path)?sig=a%2Fb"}
    private func chain()throws->(DASHStream,DASHStream,DASHStream,DASHStream) {
        (try audio(30280,192000,[url("initial-hi")]),try audio(30280,192000,[url("fresh-hi")]),
         try audio(30216,64000,[url("low")]),try audio(30232,128000,[url("mid")]))
    }
    private func originScope(_ configured:PlaybackStreamSourcePreference = .app,
        mid:Int=123,cid:Int=7,network:UInt64=9)throws->MPVExhaustedAudioLaneRecovery.OriginScope {
        try XCTUnwrap(.init(bvid:"BVfixture",cid:cid,accountMID:mid,credentialVersion:1,
            networkGeneration:network,configured:configured,authenticated:true))
    }
    private func initialProof(_ scope:MPVExhaustedAudioLaneRecovery.OriginScope)->MPVExhaustedAudioLaneRecovery.ResponseOrigin {
        .init(scope:scope,profile:.piliPlusWBI,requestStartedAt:1)
    }
    private func freshProof(_ scope:MPVExhaustedAudioLaneRecovery.OriginScope,
        at:UInt64=100)->MPVExhaustedAudioLaneRecovery.ResponseOrigin {
        .init(scope:scope,profile:.standardWBI(scope.configured),requestStartedAt:at,transportUncoalesced:true)
    }
    private func reservation(configured:PlaybackStreamSourcePreference = .app)throws->MPVExhaustedAudioLaneRecovery.Reservation {
        let (initial,hi,lo,mid)=try chain()
        let origin=try originScope(configured)
        var state=MPVAudioCompatibilityHistory()
        state.noteInitialRefreshExhaustion(failed:initial,receipt:receipt(initial),origin:initialProof(origin),freshNotBefore:50)
        XCTAssertTrue(state.commit(failed:hi,replacement:lo,receipt:receipt(hi)))
        XCTAssertTrue(state.commit(failed:lo,replacement:mid,receipt:receipt(lo)))
        return try XCTUnwrap(state.reserveAlternateLane(failed:mid,receipt:receipt(mid),originScope:origin,freshOrigin:freshProof(origin),advertised:[hi,lo,mid],excludeBiliMCDN:true))
    }

    func testSingleReservationOnlyAfterExactInitialAndTwoCompatibilityRedirectReceipts()throws {
        let (initial,hi,lo,mid)=try chain()
        let origin=try originScope()
        var state=MPVAudioCompatibilityHistory()
        XCTAssertNil(state.reserveAlternateLane(failed:initial,receipt:receipt(initial),originScope:origin,freshOrigin:freshProof(origin),advertised:[hi,lo,mid],excludeBiliMCDN:true))
        state.noteInitialRefreshExhaustion(failed:initial,receipt:receipt(initial),origin:initialProof(origin),freshNotBefore:50)
        XCTAssertTrue(state.commit(failed:hi,replacement:lo,receipt:receipt(hi)))
        XCTAssertNil(state.reserveAlternateLane(failed:lo,receipt:receipt(lo),originScope:origin,freshOrigin:freshProof(origin),advertised:[hi,lo,mid],excludeBiliMCDN:true))
        XCTAssertTrue(state.commit(failed:lo,replacement:mid,receipt:receipt(lo)))
        var stale=receipt(mid);stale.invalidate()
        XCTAssertNil(state.reserveAlternateLane(failed:mid,receipt:stale,originScope:origin,freshOrigin:freshProof(origin),advertised:[hi,lo,mid],excludeBiliMCDN:true))
        XCTAssertNil(state.reserveAlternateLane(failed:mid,receipt:receipt(mid,redirect:false),originScope:origin,freshOrigin:freshProof(origin),advertised:[hi,lo,mid],excludeBiliMCDN:true))
        let fourth=try audio(30250,96000,[url("untried")])
        XCTAssertNil(state.reserveAlternateLane(failed:mid,receipt:receipt(mid),originScope:origin,freshOrigin:freshProof(origin),
            advertised:[hi,lo,mid,fourth],excludeBiliMCDN:true))
        let ticket=try XCTUnwrap(state.reserveAlternateLane(failed:mid,receipt:receipt(mid),originScope:origin,freshOrigin:freshProof(origin),advertised:[hi,lo,mid],excludeBiliMCDN:true))
        XCTAssertEqual(ticket.lane,.webWBI);XCTAssertEqual(ticket.lane.source,.web)
        XCTAssertEqual(ticket.lane.path,"/x/player/wbi/playurl")
        XCTAssertTrue(ticket.lane.requiresWBI)
        XCTAssertEqual(ticket.preferredAudio,MPVAudioCompatibilityPolicy.SpecKey(initial))
        XCTAssertEqual(ticket.failedURLs,Set([initial,hi,lo,mid].map{URL(string:$0.baseURL)!}))
        XCTAssertNil(state.reserveAlternateLane(failed:mid,receipt:receipt(mid),originScope:origin,freshOrigin:freshProof(origin),advertised:[hi,lo,mid],excludeBiliMCDN:true))
        let legacy=try reservation(configured:.web)
        XCTAssertEqual(legacy.lane,.configuredLegacy);XCTAssertFalse(legacy.lane.requiresWBI)
        XCTAssertEqual(legacy.lane.path,BiliContentEndpoint.playURLPath)
    }
    func testUnconfirmedNativeOrNonredirectChainCannotOpenNewLane()throws {
        let (initial,hi,lo,mid)=try chain()
        let origin=try originScope()
        var state=MPVAudioCompatibilityHistory()
        state.noteInitialRefreshExhaustion(failed:initial,receipt:receipt(initial,redirect:false),origin:initialProof(origin),freshNotBefore:50)
        XCTAssertTrue(state.commit(failed:hi,replacement:lo,receipt:receipt(hi)))
        XCTAssertTrue(state.commit(failed:lo,replacement:mid,receipt:receipt(lo)))
        XCTAssertNil(state.reserveAlternateLane(failed:mid,receipt:receipt(mid),originScope:origin,freshOrigin:freshProof(origin),advertised:[hi,lo,mid],excludeBiliMCDN:true))
        var partial=MPVAudioCompatibilityHistory()
        partial.noteInitialRefreshExhaustion(failed:initial,receipt:receipt(initial),origin:initialProof(origin),freshNotBefore:50)
        XCTAssertTrue(partial.commit(failed:hi,replacement:lo,receipt:receipt(hi,redirect:false)))
        XCTAssertTrue(partial.commit(failed:lo,replacement:mid,receipt:receipt(lo)))
        XCTAssertNil(partial.reserveAlternateLane(failed:mid,receipt:receipt(mid),originScope:origin,freshOrigin:freshProof(origin),advertised:[hi,lo,mid],excludeBiliMCDN:true))
    }
    func testActualResponseProvenanceRejectsAlreadyUsedUnknownAnonymousMergedOrStaleLane()throws {
        let context=try originScope()
        let fresh=freshProof(context)
        let initial=initialProof(context)
        func lane(_ initial:MPVExhaustedAudioLaneRecovery.ResponseOrigin?,_ fresh:MPVExhaustedAudioLaneRecovery.ResponseOrigin?) -> MPVExhaustedAudioLaneRecovery.Lane? {
            MPVExhaustedAudioLaneRecovery.provenDistinctLane(scope:context,initial:initial,fresh:fresh,freshNotBefore:50)
        }
        XCTAssertEqual(lane(initial,fresh),.webWBI)
        XCTAssertNil(lane(.init(scope:context,profile:.standardWBI(.web),requestStartedAt:1),fresh))
        XCTAssertNil(lane(initial,.init(scope:context,profile:.standardWBI(.web),requestStartedAt:100)))
        XCTAssertNil(lane(initial,.init(scope:context,profile:.piliPlusWBI,requestStartedAt:100)))
        XCTAssertNil(lane(initial,nil));XCTAssertNil(lane(nil,fresh))
        XCTAssertNil(lane(initial,freshProof(context,at:49)))
        // Lower read coalescer could join an older socket even when this
        // caller starts after the recovery reservation. Never stamp it fresh.
        XCTAssertNil(lane(initial,.init(scope:context,profile:.standardWBI(.app),
            requestStartedAt:100,transportUncoalesced:false)))
        XCTAssertNil(lane(initial,freshProof(try originScope(mid:456))))
        XCTAssertNil(lane(initial,freshProof(try originScope(cid:8))))
        XCTAssertNil(MPVExhaustedAudioLaneRecovery.OriginScope(bvid:"BVfixture",cid:7,accountMID:123,
            credentialVersion:1,networkGeneration:9,configured:.app,authenticated:false))
        let web=try originScope(.web)
        XCTAssertNil(MPVExhaustedAudioLaneRecovery.provenDistinctLane(scope:web,
            initial:.init(scope:web,profile:.legacy(.web),requestStartedAt:1),fresh:freshProof(web),freshNotBefore:50))
        XCTAssertEqual(MPVExhaustedAudioLaneRecovery.provenDistinctLane(scope:web,
            initial:initialProof(web),fresh:freshProof(web),freshNotBefore:50),.configuredLegacy)
        let (_,hi,_,_)=try chain(),v=try video(url("video"))
        var payload=data(video:[v],audio:[hi]);payload.audioRecoveryLaneOrigin=fresh
        XCTAssertEqual(payload.removingHistoryMetadata().audioRecoveryLaneOrigin,fresh)
        XCTAssertNil(payload.mergingPlayableStreams(from:payload).audioRecoveryLaneOrigin)
        XCTAssertNil(payload.withoutAudioRecoveryLaneOrigin().audioRecoveryLaneOrigin)
    }
    func testDistinctLaneNarrowingPreservesExactVideoAndOriginalAudioAndNeverReaddsFailedURLs()throws {
        let (_,hi,lo,mid)=try chain(),ticket=try reservation()
        let old=try video(url("old-video")),fresh=try video(url("new-video"))
        let freshURL=url("new-hi")
        let candidate=try audio(30280,192000,[hi.baseURL,freshURL,
            "https://a.mcdn.bilivideo.cn/audio.m4s","https://unknown.invalid/audio.m4s"])
        let alternate=try audio(30232,128000,[url("new-mid")])
        func select(_ payload:PlayURLData)->MPVExhaustedAudioLaneRecovery.Selection? {
            MPVExhaustedAudioLaneRecovery.selection(data:payload,previous:variant(video:old,audio:mid),reservation:ticket,
                scope:scope,knownFailedHosts:[],softDemotedHosts:[],preferredVideoHost:nil,prefersBackupAudioURL:false,
                isCellularNetwork:false,network:network)
        }
        let selected=try XCTUnwrap(select(data(video:[fresh],audio:[lo,alternate,candidate])))
        XCTAssertEqual(selected.audio.id,30280);XCTAssertEqual(selected.firstAudioURL.absoluteString,freshURL)
        XCTAssertEqual(selected.audio.baseURL,freshURL);XCTAssertTrue(selected.audio.backupPlayURLs.isEmpty)
        XCTAssertEqual(selected.data.dash?.audio,[selected.audio])
        XCTAssertEqual(selected.data.dash?.video?.first?.baseURL,fresh.baseURL)
        XCTAssertTrue(MPVExhaustedAudioLaneRecovery.preservesVideo(variant(video:fresh,audio:selected.audio),previous:variant(video:old,audio:mid)))
        XCTAssertFalse(MPVExhaustedAudioLaneRecovery.preservesVideo(variant(video:fresh,audio:selected.audio,range:.hdr10),previous:variant(video:old,audio:mid)))
        XCTAssertNil(select(data(video:[try video(url("wrong-fps"),frameRate:"60")],audio:[candidate])))
        XCTAssertNil(select(data(video:[try video(url("wrong-rate"),bandwidth:350000)],audio:[candidate])))
        XCTAssertNil(select(data(video:[fresh],audio:[hi,lo,mid])))
        XCTAssertEqual(select(data(video:[fresh],audio:[hi,alternate]))?.audio.id,30232)
    }

    @MainActor func testMobileOwnerRotationAndWrongCIDCannotConsumeOrCommitReservation()throws {
        let (initial,hi,lo,mid)=try chain(),v=try video(url("video"))
        let owner=MPVNoDeclaredCandidatesAttemptOwner()
        let key=owner.syncContext(bvid:"BVfixture",cid:7,quality:80,accountScope:"A",networkGeneration:9)
        let scope=PlaybackSourceContextScope(accountScope:"A",networkGeneration:9)
        guard case .allowRefresh(let token)=owner.consumeRefresh(for:key) else{return XCTFail("missing first owner")}
        let origin=try originScope()
        owner.noteInitialExhaustionOrigin(for:token,failed:initial,receipt:receipt(initial),origin:initialProof(origin))
        owner.finishRefresh(for:token)
        let fresh=freshProof(origin,at:DispatchTime.now().uptimeNanoseconds)
        let wide=variant(video:v,audio:hi),low=variant(video:v,audio:lo),last=variant(video:v,audio:mid)
        owner.markFreshExactAudio(for:key,scope:scope,variant:wide,initialPrevious:initial,initialReceipt:receipt(initial))
        XCTAssertTrue(owner.consumeAudioCompatibility(for:key,scope:scope,variant:wide,replacement:low,receipt:receipt(hi)))
        XCTAssertTrue(owner.consumeAudioCompatibility(for:key,scope:scope,variant:low,replacement:last,receipt:receipt(lo)))
        XCTAssertNil(owner.reserveAlternateExhaustedAudio(for:key,scope:.init(accountScope:"B",networkGeneration:9),variant:last,receipt:receipt(mid),originScope:origin,freshOrigin:fresh,advertised:[hi,lo,mid],excludeBiliMCDN:true))
        XCTAssertNil(owner.reserveAlternateExhaustedAudio(for:key,scope:scope,variant:last,receipt:receipt(mid),
            originScope:origin,freshOrigin:.init(scope:origin,profile:.standardWBI(.app),
                requestStartedAt:DispatchTime.now().uptimeNanoseconds,transportUncoalesced:false),
            advertised:[hi,lo,mid],excludeBiliMCDN:true))
        XCTAssertNotNil(owner.reserveAlternateExhaustedAudio(for:key,scope:scope,variant:last,receipt:receipt(mid),originScope:origin,freshOrigin:fresh,advertised:[hi,lo,mid],excludeBiliMCDN:true))
        XCTAssertTrue(owner.ownsAlternateExhaustedAudio(for:key,scope:scope,variant:last))
        _=owner.syncContext(bvid:"BVfixture",cid:8,quality:80,accountScope:"A",networkGeneration:9)
        XCTAssertFalse(owner.ownsAlternateExhaustedAudio(for:key,scope:scope,variant:last))
    }
}
