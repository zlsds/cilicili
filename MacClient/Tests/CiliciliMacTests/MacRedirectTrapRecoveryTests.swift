import XCTest
@testable import CiliciliMac

final class MacRedirectTrapRecoveryTests: XCTestCase {
    func testEarlyTerminalAudioFirstNeverInfersZeroBytesFromMissingObservation() {
        typealias P=MacEarlyTerminalAudioFirstPolicy
        XCTAssertTrue(P.provesZeroByteDenied302(delegateStatus:302,detailStatus:302,observedDenied:true,bytes:0))
        XCTAssertFalse(P.provesZeroByteDenied302(delegateStatus:302,detailStatus:302,observedDenied:true,bytes:nil))
        XCTAssertFalse(P.provesZeroByteDenied302(delegateStatus:nil,detailStatus:302,observedDenied:true,bytes:0))
        XCTAssertFalse(P.provesZeroByteDenied302(delegateStatus:302,detailStatus:302,observedDenied:false,bytes:0))
        XCTAssertFalse(P.provesZeroByteDenied302(delegateStatus:307,detailStatus:307,observedDenied:true,bytes:0))
        XCTAssertFalse(P.provesZeroByteDenied302(delegateStatus:302,detailStatus:302,observedDenied:true,bytes:1))
    }
    func testEarlyTerminalAudioFirstRequiresEveryActual302AndUnsubmittedCurrentOwner() throws {
        let data=try JSONDecoder.bili.decode(PlayURLData.self,from:Data(#"""
        {"quality":80,"dash":{"video":[],"audio":[{"id":30280,"baseUrl":"https://upos-sz-mirrorhw.bilivideo.com/audio.m4s?sig=a","backupUrl":["https://upos-sz-mirrorhwo1.bilivideo.com/audio.m4s?sig=b"],"codecs":"mp4a.40.2","bandwidth":192000,"mimeType":"audio/mp4"}]}}
        """#.utf8))
        let stream=try XCTUnwrap(data.dash?.audio?.first)
        let urls=[try XCTUnwrap(URL(string:stream.baseURL))]+stream.backupPlayURLs
        let all=Set(urls),full=SharedAudioAttemptReceipt(admitted:urls,confirmed:all,redirects:all)
        let owner=UUID(),successor=UUID()
        var launch=MacNativeLaunchOwnership<Int>();XCTAssertTrue(launch.begin(owner))
        func admits(_ receipt:SharedAudioAttemptReceipt?=nil,denied:Set<URL>?=nil,allUnavailable:Bool=true,
            ownerID:UUID?=nil,join:Bool=false,current:Bool=true,budget:Bool=true,now:Double=1)->Bool {
            MacEarlyTerminalAudioFirstPolicy.allows(receipt:receipt ?? full,stream:stream,runnable:urls,
                denied302:denied ?? all,allUnavailable:allUnavailable,ownerPreparing:launch.ownsPreparation(ownerID ?? owner),
                ordinaryJoinStarted:join,exactContext:current,refreshBudgetAvailable:budget,now:now,deadline:2.5)
        }
        XCTAssertTrue(admits())
        XCTAssertFalse(admits(denied:[urls[0]])) // partial redirect or non302
        let partial=SharedAudioAttemptReceipt(admitted:urls,confirmed:[urls[0]],redirects:[urls[0]],unconfirmed:[urls[1]])
        XCTAssertFalse(admits(partial))
        let timeout=SharedAudioAttemptReceipt(admitted:urls,confirmed:all,redirects:[])
        XCTAssertFalse(admits(timeout))
        XCTAssertFalse(admits(allUnavailable:false))
        XCTAssertFalse(admits(current:false));XCTAssertFalse(admits(join:true));XCTAssertFalse(admits(budget:false))
        XCTAssertFalse(admits(now:2.5));XCTAssertFalse(admits(now:.infinity));XCTAssertFalse(admits(ownerID:successor))
        var invalid=full;invalid.invalidate();XCTAssertFalse(admits(invalid))
        var submitted=full;submitted.submitted(urls[0].absoluteString);XCTAssertFalse(admits(submitted))
        XCTAssertTrue(launch.prepare(1,for:owner));XCTAssertFalse(admits())
        XCTAssertEqual(launch.take(for:owner,surfaceReady:true),1);XCTAssertFalse(admits())
        launch.reset(to:.idle);XCTAssertTrue(launch.begin(successor));XCTAssertFalse(admits())
    }

    @MainActor func testPreparedCompatiblePlanTransferRequiresExactSignedOrderAndFreshManifest() throws {
        let bytes=Data(#"""
        {"quality":80,"dash":{"video":[{"id":80,"baseUrl":"https://upos-sz-mirrorhw.bilivideo.com/video.m4s?sig=v","bandwidth":2000000,"codecs":"avc1.640028","codecid":7,"width":1920,"height":1080,"frameRate":"30","mimeType":"video/mp4"}],
        "audio":[{"id":30280,"baseUrl":"https://upos-sz-mirrorhw.bilivideo.com/high.m4s?sig=h","codecs":"mp4a.40.2","bandwidth":192000,"mimeType":"audio/mp4"},
        {"id":30232,"baseUrl":"https://upos-sz-mirrorcos.bilivideo.com/low.m4s?sig=a","backupUrl":["https://upos-sz-mirrorhw.bilivideo.com/low.m4s?sig=b"],"codecs":"mp4a.40.2","bandwidth":128000,"mimeType":"audio/mp4"}]}}
        """#.utf8)
        let data=try JSONDecoder.bili.decode(PlayURLData.self,from:bytes)
        let scope=PlaybackCDNRouteHealthScope(networkClass:"wifi",networkGeneration:7)
        let manifest=MacRenditionManifest(bvid:"BV1test12345",cid:42,data:data,expiresAt:.distantFuture,backup:false,cellular:false)
        let base=try XCTUnwrap(MacDeclaredPlaybackPlan.resolve(data:data,scope:scope,credentialVersion:7,accountMID:1,
            codec:VideoCodecPreference(codecOrder:[.h264]),preferredQuality:80,health:{host,_ in .empty(host:host)})).retaining(manifest)
        let stream=try XCTUnwrap(data.dash?.audio?.first{ $0.id==30232 })
        let urls=[try XCTUnwrap(URL(string:stream.baseURL))]+stream.backupPlayURLs
        let old=try XCTUnwrap(base.replacingRecoveryAudio(stream:stream,candidates:.init(runnableURLs:urls,knownFailedURLs:[]),excluded:[],compatibility:true))
        let shuffled=try XCTUnwrap(base.replacingRecoveryAudio(stream:stream,candidates:.init(runnableURLs:Array(urls.reversed()),knownFailedURLs:[]),excluded:[],compatibility:true))
        typealias Policy=MacEarlyAudioRefreshOwnership
        XCTAssertTrue(Policy.matchesPreparedPlan(old,old,compatibility:true))
        XCTAssertFalse(Policy.matchesPreparedPlan(old,old))
        XCTAssertFalse(Policy.matchesPreparedPlan(old,shuffled,compatibility:true))
        let expired=MacRenditionManifest(bvid:manifest.bvid,cid:manifest.cid,data:data,expiresAt:.distantPast,backup:false,cellular:false)
        XCTAssertFalse(Policy.matchesPreparedPlan(old.retaining(expired),old.retaining(expired),compatibility:true))
    }

    @MainActor func testRealDeclaredPlanPreservesOriginalAudioAndStopsAfterAvailableCodecs() throws {
        let bytes = Data(#"""
        {"quality":116,"dash":{"video":[
          {"id":116,"baseUrl":"https://upos-sz-mirrorhw.bilivideo.com/upgcxcode/a.m4s","backupUrl":["https://xy116x196x134x48xy.mcdn.bilivideo.cn/upgcxcode/a.m4s"],"bandwidth":2000000,"codecs":"hev1.1.6.L120.90","codecid":12,"width":1920,"height":1080,"frameRate":"60","mimeType":"video/mp4"},
          {"id":116,"baseUrl":"https://upos-sz-mirrorcoso1.bilivideo.com/upgcxcode/b.m4s","backupUrl":["https://cn-zz-ct-fixture.bilivideo.com/upgcxcode/b.m4s?sig=synthetic%2Btoken"],"bandwidth":1800000,"codecs":"av01.0.08M.08","codecid":13,"width":1920,"height":1080,"frameRate":"60","mimeType":"video/mp4"}
        ],"audio":[{"id":30280,"baseUrl":"https://upos-sz-mirrorzos.bilivideo.com/upgcxcode/c.m4s","codecs":"mp4a.40.2","bandwidth":128000,"mimeType":"audio/mp4"}]}}
        """#.utf8)
        guard PlaybackCodecPolicy.canDecodeAV1 else { throw XCTSkip("Host has no AV1 hardware decoder.") }
        let data = try JSONDecoder.bili.decode(PlayURLData.self, from: bytes)
        let scope = PlaybackCDNRouteHealthScope(networkClass: "wifi", networkGeneration: 7)
        let codec = VideoCodecPreference(codecOrder: [.hevc, .av1])
        let manifest = MacRenditionManifest(bvid: "BV1test12345", cid: 42, data: data,
            expiresAt: .distantFuture, backup: false, cellular: false)
        let plan = try XCTUnwrap(MacDeclaredPlaybackPlan.resolve(data: data, scope: scope, credentialVersion: 7,
            accountMID: 1, codec: codec, preferredQuality: 116, health: { host,_ in .empty(host: host) }))
            .retaining(manifest)
        let clean = try XCTUnwrap(plan.sameQualityCleanRedirectAlternative(
            health: { host,_ in .empty(host: host) }, currentScope: scope, currentCodec: codec, isAutomaticSelection: true))
        XCTAssertEqual(plan.variant.quality, clean.variant.quality)
        XCTAssertEqual(plan.variant.audioURL, clean.variant.audioURL)
        XCTAssertEqual(plan.audioCandidates, clean.audioCandidates)
        XCTAssertEqual(plan.knownFailedAudioCandidates, clean.knownFailedAudioCandidates)
        XCTAssertEqual(clean.variant.videoStream?.videoCodecFamily, .av1)
        XCTAssertEqual(clean.videoCandidates.first?.host, "upos-sz-mirrorcoso1.bilivideo.com")
        XCTAssertEqual(clean.redirectTrapContext?.consumedAlternates,1)
        XCTAssertEqual(clean.manualManifest?.bvid, "BV1test12345")
        XCTAssertEqual(clean.manualManifest?.cid, 42)
        XCTAssertEqual(clean.manualManifest?.data.dash?.video?.count, manifest.data.dash?.video?.count)
        let exactKey = try XCTUnwrap(MacRenditionKey(clean.variant))
        let exactPlan = try XCTUnwrap(MacDeclaredPlaybackPlan.resolve(data: try XCTUnwrap(manifest.exactData(for: exactKey)),
            scope: scope, credentialVersion: 7, accountMID: 1, codec: .init(codecOrder: [exactKey.codec]),
            preferredQuality: exactKey.quality, exactRendition: exactKey, health: { host,_ in .empty(host: host) }))
        XCTAssertNil(exactPlan.redirectTrapContext)
        XCTAssertNil(clean.sameQualityCleanRedirectAlternative(currentScope: scope, currentCodec: codec, isAutomaticSelection: true))
        XCTAssertNil(plan.sameQualityCleanRedirectAlternative(currentScope: scope, currentCodec: codec, isAutomaticSelection: false))
        XCTAssertNil(plan.sameQualityCleanRedirectAlternative(currentScope: .init(networkClass: "wifi", networkGeneration: 8),
            currentCodec: codec, isAutomaticSelection: true))
        XCTAssertNil(plan.sameQualityCleanRedirectAlternative(now: Date().addingTimeInterval(40),
            currentScope: scope, currentCodec: codec, isAutomaticSelection: true))
        let regional=PlaybackCDNRegionalPreference.configuration(regions:"zz",carrier:"ct")!
        let policy=SharedDeclaredPlaybackNetworkSelection(mode:PlaybackCDNPreference.automatic.rawValue,
            customHost:nil,protocolFamily:"automatic",regionalPreference:regional)
        let regionalPlan = try XCTUnwrap(MacDeclaredPlaybackPlan.resolve(data:data,scope:scope,credentialVersion:7,
            accountMID:1,codec:codec,preferredQuality:116,
            networkSelection:policy,health:{host,_ in .empty(host:host)}))
        let regionalAlternative=try XCTUnwrap(regionalPlan.sameQualityCleanRedirectAlternative(
            health:{host,_ in .empty(host:host)},currentScope:scope,currentCodec:codec,isAutomaticSelection:true))
        let signedRegional=try XCTUnwrap(URL(string:"https://cn-zz-ct-fixture.bilivideo.com/upgcxcode/b.m4s?sig=synthetic%2Btoken"))
        XCTAssertEqual(regionalAlternative.variant.videoURL,signedRegional)
        XCTAssertEqual(regionalAlternative.videoCandidates.first,signedRegional)
        XCTAssertEqual(regionalAlternative.variant.audioURL,regionalPlan.variant.audioURL)
        let afterExactFailure=try XCTUnwrap(regionalPlan.sameQualityCleanRedirectAlternative(
            health:{host,_ in .empty(host:host)},excludingFailedURLs:[signedRegional],
            currentScope:scope,currentCodec:codec,isAutomaticSelection:true))
        XCTAssertEqual(afterExactFailure.variant.videoURL?.host,"upos-sz-mirrorcoso1.bilivideo.com")
    }

    @MainActor func testTwoMonotonicAlternatesPreserveAudioAndRejectExactFailedURLs() throws {
        let bytes=Data(#"""
        {"quality":116,"dash":{"video":[
          {"id":116,"baseUrl":"https://upos-sz-mirrorhw.bilivideo.com/a.m4s","bandwidth":2000000,"codecs":"hev1.1.6.L120.90","codecid":12,"width":1920,"height":1080,"frameRate":"60","mimeType":"video/mp4"},
          {"id":116,"baseUrl":"https://upos-sz-mirrorhw.bilivideo.com/b.m4s","backupUrl":["https://upos-sz-mirrorhwb.bilivideo.com/b.m4s"],"bandwidth":1800000,"codecs":"av01.0.08M.08","codecid":13,"width":1920,"height":1080,"frameRate":"60","mimeType":"video/mp4"},
          {"id":116,"baseUrl":"https://upos-sz-mirrorcoso1.bilivideo.com/c.m4s","bandwidth":2100000,"codecs":"avc1.64002A","codecid":7,"width":1920,"height":1080,"frameRate":"60","mimeType":"video/mp4"}
        ],"audio":[{"id":30280,"baseUrl":"https://upos-sz-mirrorzos.bilivideo.com/d.m4s","codecs":"mp4a.40.2","bandwidth":128000,"mimeType":"audio/mp4"}]}}
        """#.utf8)
        guard PlaybackCodecPolicy.canDecodeAV1 else { throw XCTSkip("Host has no AV1 hardware decoder.") }
        let data=try JSONDecoder.bili.decode(PlayURLData.self,from:bytes)
        let scope=PlaybackCDNRouteHealthScope(networkClass:"wifi",networkGeneration:7)
        let codec=VideoCodecPreference(codecOrder:[.hevc,.av1,.h264])
        let health:(String,PlaybackCDNRouteHealthScope)->PlaybackCDNRouteHealthSummary={host,_ in .empty(host:host)}
        let plan=try XCTUnwrap(MacDeclaredPlaybackPlan.resolve(data:data,scope:scope,credentialVersion:7,accountMID:1,codec:codec,preferredQuality:116,health:health))
        let rejected=try XCTUnwrap(URL(string:"https://upos-sz-mirrorhw.bilivideo.com/b.m4s"))
        let first=try XCTUnwrap(plan.sameQualityCleanRedirectAlternative(health:health,excludingFailedURLs:[rejected],currentScope:scope,currentCodec:codec,isAutomaticSelection:true))
        XCTAssertEqual(first.variant.videoStream?.videoCodecFamily,.av1)
        XCTAssertEqual(first.videoCandidates.first?.host,"upos-sz-mirrorhwb.bilivideo.com")
        XCTAssertFalse(first.videoCandidates.contains(rejected))
        let second=try XCTUnwrap(first.sameQualityCleanRedirectAlternative(health:health,excludingFailedURLs:[rejected],currentScope:scope,currentCodec:codec,isAutomaticSelection:true))
        XCTAssertEqual(second.variant.videoStream?.videoCodecFamily,.h264)
        XCTAssertEqual(second.variant.quality,plan.variant.quality)
        XCTAssertEqual(second.variant.audioStream,plan.variant.audioStream)
        XCTAssertEqual(second.audioCandidates,plan.audioCandidates)
        XCTAssertNil(second.redirectTrapContext)
        XCTAssertNil(second.sameQualityCleanRedirectAlternative(health:health,currentScope:scope,currentCodec:codec,isAutomaticSelection:true))
    }

    func testOnlyOrdinaryTransportCanRetainAuthenticatedCandidate() {
        for code in [URLError.Code.timedOut,.cannotFindHost,.dnsLookupFailed,.cannotConnectToHost,.networkConnectionLost,.notConnectedToInternet] {
            XCTAssertTrue(SharedFullPlayURLFallbackTransaction.permitsRetainingAuthenticatedCandidate(after:URLError(code)))
        }
        for code in [URLError.Code.cancelled,.secureConnectionFailed,.serverCertificateUntrusted,.badURL,.unsupportedURL,.httpTooManyRedirects] {
            XCTAssertFalse(SharedFullPlayURLFallbackTransaction.permitsRetainingAuthenticatedCandidate(after:URLError(code)))
        }
        XCTAssertFalse(SharedFullPlayURLFallbackTransaction.permitsRetainingAuthenticatedCandidate(after:CatalogError.changedScope))
        XCTAssertFalse(SharedFullPlayURLFallbackTransaction.permitsRetainingAuthenticatedCandidate(after:BiliAPIError.api(code:-412,message:nil)))
        XCTAssertFalse(SharedFullPlayURLFallbackTransaction.permitsRetainingAuthenticatedCandidate(after:CancellationError()))
    }
}
