import Foundation
import XCTest
#if os(macOS)
@testable import CiliciliMac
#else
@testable import bili
#endif

final class MPVAudioVerifiedPrefixProducerTests:XCTestCase {
    private typealias Probe=SharedBoundedPrefixProbe
    private let primary=URL(string:"https://upos-sz-mirrorbd.bilivideo.com/upgcxcode/fixture/audio.m4s")!
    private let backup=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/fixture/audio.m4s")!
    private let prefix=Data(repeating:0x41,count:1024)

    func testSharedNativeAudioCandidateAdmissionDistinguishesAbsentAndFailed() {
        typealias Plan = MPVDeclaredAudioCandidatePlanner.Plan
        let empty = Plan(runnableURLs: [], knownFailedURLs: [])
        XCTAssertFalse(empty.hasDeclaredCandidates)
        XCTAssertTrue(empty.runnableURLs.isEmpty && empty.knownFailedURLs.isEmpty)

        let failedOnly = Plan(runnableURLs: [], knownFailedURLs: [primary])
        XCTAssertTrue(failedOnly.hasDeclaredCandidates)
        XCTAssertTrue(failedOnly.runnableURLs.isEmpty && !failedOnly.knownFailedURLs.isEmpty)

        let runnableOnly = Plan(runnableURLs: [primary], knownFailedURLs: [])
        XCTAssertTrue(runnableOnly.hasDeclaredCandidates)
        XCTAssertFalse(runnableOnly.runnableURLs.isEmpty)

        let mixed = Plan(runnableURLs: [backup], knownFailedURLs: [primary])
        XCTAssertTrue(mixed.hasDeclaredCandidates)
        XCTAssertFalse(mixed.runnableURLs.isEmpty)
    }

    func testSharedNativeAudioPrefixScopeRequiresInitializerAndExactTrack() throws {
        let stream = try JSONDecoder().decode(DASHStream.self, from: Data("""
        {"id":30280,"baseUrl":"\(primary.absoluteString)","backupUrl":["\(backup.absoluteString)"],"bandwidth":128000,"codecs":"mp4a.40.2"}
        """.utf8))
        let unrelated = try XCTUnwrap(URL(string: "https://upos-sz-mirrorbd.bilivideo.com/upgcxcode/other/audio.m4s"))
        XCTAssertTrue(MPVAudioStartupPrecheck.sameTrackPrefixCandidates(selectedStream: nil, prefixBytes: 1024).isEmpty)
        XCTAssertTrue(MPVAudioStartupPrecheck.sameTrackPrefixCandidates(selectedStream: stream, prefixBytes: 1).isEmpty)
        let permittedTrack = MPVAudioStartupPrecheck.sameTrackPrefixCandidates(selectedStream: stream, prefixBytes: 1024)
        XCTAssertEqual(permittedTrack, Set([primary, backup]))
        XCTAssertFalse(permittedTrack.contains(unrelated))
    }

    private typealias Origin=HLSVerifiedStartupPrefix.MacWinnerOrigin
    private typealias Lease=HLSVerifiedStartupPrefix.MacWinnerLease
    private let expiry=Date().addingTimeInterval(120)
    private let mediaID=UUID()
    private let attempt=UUID()
    private let tapID=UUID()
    private func origin(accountMID:Int?=42,credential:Int=7,network:UInt64=3,seek:UInt64=0,
        media:UUID?=nil,native:UUID?=nil,tap:UUID?=nil,cid:Int=99)->Origin {
        let audio=try! JSONDecoder().decode(DASHStream.self,from:JSONSerialization.data(withJSONObject:[
            "id":30280,"baseUrl":primary.absoluteString,"backupUrl":[backup.absoluteString],
            "codecs":"mp4a.40.2","bandwidth":192000]))
        let video=try! JSONDecoder().decode(DASHStream.self,from:JSONSerialization.data(withJSONObject:[
            "id":80,"baseUrl":"https://upos-sz-mirrorbd.bilivideo.com/upgcxcode/fixture/video.m4s",
            "codecs":"hev1","bandwidth":4000000,"width":1920,"height":1080]))
        return .init(mediaID:media ?? mediaID,attempt:native ?? attempt,tapID:tap ?? tapID,
            accountMID:accountMID,credentialVersion:credential,
            network:.init(networkClass:"wifi",networkGeneration:network),networkSelection:.automatic,streamSource:.defaultValue,
            bvid:"fixture",cid:cid,seekEpoch:seek,reusableUntil:expiry,video:video,audio:audio)
    }
    private func videoScope(_ origin:Origin,session:String?=nil,rep:String="id=80;codecs=hev1;bw=4000000")
        ->MPVStableVideoRangeRelayScope {
        .init(sessionID:session ?? origin.attempt.uuidString,accountScope:origin.accountScope,
            representationID:rep,approvedURLs:[URL(string:origin.video.baseURL)!],isAutomaticSelection:true)
    }

    private func capture(url:URL?=nil,responseURL:URL?=nil,tag:String?="\"fixture-etag\"",body:Data?=nil,
        range:String="bytes 0-1023/8192",requestRange:String="bytes=0-1023",cookieHandling:Bool=false
    ) async throws -> (count:Int,payload:Probe.VerifiedPayload?) {
        let url=url ?? primary
        var request=MPVAudioStartupPrecheck.request(url:url,headers:[:],prefixBytes:prefix.count)
        request.httpShouldHandleCookies=cookieHandling
        request.setValue(requestRange,forHTTPHeaderField:"Range")
        var headers=["Content-Range":range,"Content-Length":"1024","Content-Encoding":"identity"]
        if let tag{headers["ETag"]=tag}
        let response=try XCTUnwrap(HTTPURLResponse(url:responseURL ?? url,statusCode:206,httpVersion:"HTTP/1.1",headerFields:headers))
        let data=body ?? prefix
        let bytes=AsyncStream<UInt8>{continuation in
            for byte in data{continuation.yield(byte)}
            continuation.finish()
        }
        return try await Probe.captureStrictPayload(bytes,request:request,response:response,limit:prefix.count)
    }

    func testOnlyStrictExactCompleteBodyMintsReusablePayload() async throws {
        let exact=try await capture()
        let payload=try XCTUnwrap(exact.payload)
        XCTAssertEqual(exact.count,prefix.count)
        XCTAssertEqual(payload.source,primary)
        XCTAssertEqual(payload.totalLength,8192)
        XCTAssertEqual(payload.strongETag,"\"fixture-etag\"")
        XCTAssertEqual(payload.bytes,prefix)
        for tag in [nil,"W/\"weak\""] as [String?] {
            let result=try await capture(tag:tag)
            XCTAssertEqual(result.count,prefix.count) // legacy precheck remains playable
            XCTAssertNil(result.payload)
        }
        let redirect=try await capture(responseURL:backup)
        XCTAssertEqual(redirect.count,prefix.count)
        XCTAssertNil(redirect.payload)
        let wrongRequest=try await capture(requestRange:"bytes=1-1024")
        XCTAssertNil(wrongRequest.payload)
        let cookies=try await capture(cookieHandling:true)
        XCTAssertNil(cookies.payload)
        for data in [Data(prefix.dropLast()),prefix+Data([0x41])] {
            let result=try await capture(body:data)
            XCTAssertEqual(result.count,0)
            XCTAssertNil(result.payload)
        }
    }

    func testActualPrecheckTransfersOnlyFrozenDeferredWinnerWithinCurrentScope() async throws {
        let source=origin(),scope=videoScope(source)
        let url=primary,backup=backup
        for current in [true,false] {
            let captured=try await capture()
            let payload=try XCTUnwrap(captured.payload)
            let evidence=MPVAudioStartupPrecheck.FirstByteEvidence(retainsVerifiedPrefix:true)
            let retain=try XCTUnwrap(evidence.retentionCallback(for:[url,backup]))
            let signal=AsyncStream<Void>.makeStream()
            let outcome=await MPVAudioStartupPrecheck.run(runnableURLs:[url,backup],knownFailedURLs:[],budgetSeconds:1,
                firstByteEvidence:evidence,sameTrackBackupURLs:[url,backup],scopeValidator:{current},
                excludeBiliMCDN:true,verifiedWinnerOrigin:source,probe:{candidate in
                    if candidate==backup {
                        signal.continuation.yield(());signal.continuation.finish()
                        try? await Task.sleep(for:.seconds(60))
                        return .unconfirmed
                    }
                    var iterator=signal.stream.makeAsyncIterator()
                    _=await iterator.next()
                    retain(payload)
                    return .playable
                })
            defer{outcome.backupProbeLease?.dispose()}
            XCTAssertEqual(outcome.deferredInitialPrimary,url.absoluteString)
            XCTAssertEqual(outcome.verifiedWinner != nil,current)
            if let lease=outcome.verifiedWinner {
                let receipt=SharedAudioAttemptReceipt(admitted:[url,backup])
                let bound=try XCTUnwrap(lease.bind(current:source,videoScope:scope,winner:url,receipt:receipt,currentNetworkGeneration:3))
                XCTAssertEqual(bound.owner.attempt,.desktop(source.attempt))
                XCTAssertEqual(bound.prefix.source,url)
                XCTAssertEqual(bound.prefix.byteCount,prefix.count)
                XCTAssertNil(lease.bind(current:source,videoScope:scope,winner:url,receipt:receipt,currentNetworkGeneration:3))
                lease.discard()
            }
            retain(payload) // late completion cannot refill the frozen slot
            XCTAssertNil(evidence.takeVerifiedPrefixResult(winner:url.absoluteString,scopeIsCurrent:true).payload)
        }
    }

    func testOwnerBoundLeaseRejectsStaleOwnersOrWrongRelayWithoutRebinding() async throws {
        let source=origin(),scope=videoScope(source)
        let captured=try await capture(),payload=try XCTUnwrap(captured.payload)
        let lease=Lease(origin:source,payload:payload)
        let receipt=SharedAudioAttemptReceipt(admitted:[primary,backup])
        for wrong in [origin(accountMID:43),origin(credential:8),origin(network:4),origin(seek:1),
                      origin(media:UUID()),origin(native:UUID()),origin(tap:UUID()),origin(cid:100)] {
            XCTAssertNil(lease.bind(current:wrong,videoScope:scope,winner:primary,receipt:receipt,currentNetworkGeneration:3))
        }
        XCTAssertNil(lease.bind(current:source,videoScope:scope,winner:primary,receipt:receipt,currentNetworkGeneration:4))
        XCTAssertNil(lease.bind(current:source,videoScope:videoScope(source,session:UUID().uuidString),winner:primary,
            receipt:receipt,currentNetworkGeneration:3))
        XCTAssertNil(lease.bind(current:source,videoScope:videoScope(source,rep:"wrong"),winner:primary,
            receipt:receipt,currentNetworkGeneration:3))
        XCTAssertNil(lease.bind(current:source,videoScope:scope,winner:backup,receipt:receipt,currentNetworkGeneration:3))
        let failed=SharedAudioAttemptReceipt(admitted:[primary,backup],confirmed:[primary],redirects:[primary])
        XCTAssertNil(lease.bind(current:source,videoScope:scope,winner:primary,receipt:failed,currentNetworkGeneration:3))
        var submitted=receipt;submitted.submitted(primary.absoluteString)
        XCTAssertNil(lease.bind(current:source,videoScope:scope,winner:primary,receipt:submitted,currentNetworkGeneration:3))
        XCTAssertNil(lease.bind(current:source,videoScope:scope,winner:primary,receipt:receipt,currentNetworkGeneration:3,now:expiry))
        XCTAssertNotNil(lease.bind(current:source,videoScope:scope,winner:primary,receipt:receipt,currentNetworkGeneration:3))
        lease.expireUnused(now:ContinuousClock.now.advanced(by:.seconds(2)))
        XCTAssertTrue(lease.isLive) // already bound accepted body unaffected
        lease.discard()
        XCTAssertFalse(lease.isLive)
    }

    func testPreReadySeekOrTapCancellationDiscardsPendingProofAndReplacementCannotClaimIt() async throws {
        let source=origin(),scope=videoScope(source),replacement=origin(tap:UUID())
        let captured=try await capture(),payload=try XCTUnwrap(captured.payload)
        let receipt=SharedAudioAttemptReceipt(admitted:[primary,backup])
        let pending=Lease(origin:source,payload:payload)
        // Same native/media attempt and declared URL still cannot consume a
        // previous tap's bounded proof. This is the live-origin comparison.
        XCTAssertNil(pending.bind(current:replacement,videoScope:scope,winner:primary,
            receipt:receipt,currentNetworkGeneration:3))
        // The host calls this same invalidation when seekAbsolute invalidates
        // its startup tap, even if native isn't ready to perform that seek.
        pending.discard()
        XCTAssertFalse(pending.isLive)
        XCTAssertNil(pending.bind(current:source,videoScope:scope,winner:primary,
            receipt:receipt,currentNetworkGeneration:3))
        XCTAssertNil(pending.bind(current:replacement,videoScope:scope,winner:primary,
            receipt:receipt,currentNetworkGeneration:3))
    }

    func testUnusedProofExpiresAndInvalidationClearsRetainedPayload() async throws {
        let source=origin(),scope=videoScope(source)
        let captured=try await capture(),payload=try XCTUnwrap(captured.payload)
        let receipt=SharedAudioAttemptReceipt(admitted:[primary,backup])
        let expired=Lease(origin:source,payload:payload)
        expired.expireUnused(now:payload.verifiedAt.advanced(by:.seconds(2)))
        XCTAssertNil(expired.bind(current:source,videoScope:scope,winner:primary,receipt:receipt,currentNetworkGeneration:3))
        let invalid=Lease(origin:source,payload:payload)
        invalid.discard()
        XCTAssertNil(invalid.bind(current:source,videoScope:scope,winner:primary,receipt:receipt,currentNetworkGeneration:3))
        XCTAssertFalse(invalid.isLive)
    }

    func testMismatchedWinnerOrUnconfirmedBodyCannotTransfer() async throws {
        let captured=try await capture()
        let payload=try XCTUnwrap(captured.payload)
        let evidence=MPVAudioStartupPrecheck.FirstByteEvidence(retainsVerifiedPrefix:true)
        let retain=try XCTUnwrap(evidence.retentionCallback(for:[primary]))
        retain(payload)
        evidence.observe(primary,disposition:.playable)
        XCTAssertNil(evidence.takeVerifiedPrefixResult(winner:backup.absoluteString,scopeIsCurrent:true).payload)
        let unconfirmed=MPVAudioStartupPrecheck.FirstByteEvidence(retainsVerifiedPrefix:true)
        let capture=try XCTUnwrap(unconfirmed.retentionCallback(for:[primary]))
        capture(payload)
        unconfirmed.observe(primary,disposition:.unconfirmed)
        XCTAssertNil(unconfirmed.takeVerifiedPrefixResult(winner:primary.absoluteString,scopeIsCurrent:true).payload)
        XCTAssertNil(MPVAudioStartupPrecheck.FirstByteEvidence().retentionCallback(for:[primary]))
    }
}
