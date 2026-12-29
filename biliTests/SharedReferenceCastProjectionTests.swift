import Foundation
import XCTest
#if os(iOS)
import AVFoundation
import QuartzCore
import os
#endif
#if os(macOS)
@testable import CiliciliMac
#else
@testable import bili
#endif

@MainActor final class SharedReferenceCastProjectionTests:XCTestCase {
    private func decode(_ json:String)throws->PlayURLData {
        try JSONDecoder.bili.decode(PlayURLData.self,from:Data(json.utf8))
    }
    private func originalPlan()throws->MacDeclaredPlaybackPlan {
        let data=try decode(#"{"quality":80,"accept_quality":[80],"dash":{"video":[{"id":80,"baseUrl":"https://upos-sz-mirrorcos.bilivideo.com/f.mp4?deadline=1999999999","bandwidth":2200000,"codecs":"avc1.640028","codecid":7,"width":1920,"height":1080,"frameRate":"30"}],"audio":[{"id":30280,"baseUrl":"https://upos-sz-mirrorcos.bilivideo.com/a.m4s?deadline=1999999999","bandwidth":128000,"codecs":"mp4a.40.2"}]}}"#)
        let expiry=Date().addingTimeInterval(120)
        return try XCTUnwrap(MacDeclaredPlaybackPlan.resolve(data:data,scope:.current(),credentialVersion:1,
            accountMID:41,codec:.auto,preferredQuality:80,networkSelection:.automatic))
            .retaining(.init(bvid:"BV17x411w7KC",cid:111,data:data,expiresAt:expiry,backup:false,cellular:false))
    }
    func testCastProjectionOnlyUsesExactCompleteDeclaredDURLAndRetainsOriginalDASH() throws {
        let original=try originalPlan(),expiry=Date().addingTimeInterval(120)
        let primary="https://upos-sz-mirrorcos.bilivideo.com/muxed.mp4?deadline=1999999999"
        let backup="https://upos-sz-mirrorbd.bilivideo.com/muxed.mp4?deadline=1999999999"
        let excluded="https://mcdn.bilivideo.cn/muxed.mp4?deadline=1999999999"
        let integrated=try decode("{\"quality\":80,\"accept_quality\":[80],\"durl\":[{\"url\":\"\(primary)\",\"backup_url\":[\"\(backup)\",\"\(excluded)\"]}]}")
        let cast=try XCTUnwrap(DesktopCatalog.declaredCastProjection(data:integrated,expiresAt:expiry,
            requestedQuality:80,original:original,requiresHeaderProxy:false))
        XCTAssertEqual(cast.quality,80)
        XCTAssertTrue([primary,backup].contains(cast.url.absoluteString))
        XCTAssertFalse(([cast.url]+cast.backups).contains{ $0.absoluteString==excluded })
        XCTAssertNil(cast.data.dash)
        XCTAssertNotNil(original.variant.audioStream)
        XCTAssertNotNil(original.manualManifest?.data.dash)
        XCTAssertNil(original.manualManifest?.data.durl)
        XCTAssertNil(DesktopCatalog.declaredCastProjection(data:integrated,expiresAt:.distantPast,
            requestedQuality:80,original:original,requiresHeaderProxy:false))
        XCTAssertNil(DesktopCatalog.declaredCastProjection(data:integrated,expiresAt:expiry,
            requestedQuality:32,original:original,requiresHeaderProxy:false))
        XCTAssertNil(DesktopCatalog.declaredCastProjection(data:try XCTUnwrap(original.manualManifest).data,
            expiresAt:expiry,requestedQuality:80,original:original,requiresHeaderProxy:false))
        let multipart=try decode("{\"quality\":80,\"durl\":[{\"url\":\"\(primary)\"},{\"url\":\"\(backup)\"}]}")
        XCTAssertNil(DesktopCatalog.declaredCastProjection(data:multipart,expiresAt:expiry,
            requestedQuality:80,original:original,requiresHeaderProxy:false))
        let blocked=try decode("{\"quality\":80,\"durl\":[{\"url\":\"\(excluded)\"}]}")
        XCTAssertNil(DesktopCatalog.declaredCastProjection(data:blocked,expiresAt:expiry,
            requestedQuality:80,original:original,requiresHeaderProxy:false))
    }
    func testSharedExactListenAudioChoicesPreserveVideoAndRejectUndeclaredOrExpired() throws {
        let data=try decode(#"{"quality":80,"accept_quality":[80],"dash":{"video":[{"id":80,"baseUrl":"https://upos-sz-mirrorcos.bilivideo.com/f.mp4?deadline=1999999999","bandwidth":2200000,"codecs":"avc1.640028","codecid":7,"width":1920,"height":1080,"frameRate":"30"}],"audio":[{"id":30280,"baseUrl":"https://upos-sz-mirrorcos.bilivideo.com/a.m4s?deadline=1999999999","bandwidth":128000,"codecs":"mp4a.40.2"},{"id":30216,"baseUrl":"https://upos-sz-mirrorbd.bilivideo.com/b.m4s?deadline=1999999999","bandwidth":64000,"codecs":"mp4a.40.2"}]}}"#)
        let expiry=Date().addingTimeInterval(120)
        let source=MacRenditionManifest(bvid:"BV17x411w7KC",cid:111,data:data,expiresAt:expiry,backup:false,cellular:false)
        let original=try XCTUnwrap(MacDeclaredPlaybackPlan.resolve(data:data,scope:.current(),credentialVersion:1,
            accountMID:41,codec:.auto,preferredQuality:80,networkSelection:.automatic)).retaining(source)
        let choices=DesktopCatalog.listenAudioOptions(plan:original)
        XCTAssertEqual(Set(choices.compactMap{$0.stream.id}),Set([30280,30216]))
        let wanted=try XCTUnwrap(choices.first{$0.stream.id==30216})
        let selected=try XCTUnwrap(DesktopCatalog.declaredManualListenAudioPlan(original:original,source:source,selected:wanted.stream))
        XCTAssertEqual(selected.variant.audioStream?.id,30216)
        XCTAssertEqual(selected.variant.videoStream,original.variant.videoStream)
        XCTAssertEqual(selected.variant.videoURL,original.variant.videoURL)
        XCTAssertEqual(selected.manualManifest?.data.dash?.audio?.count,2)
        XCTAssertTrue(selected.audioCandidates.allSatisfy{$0==wanted.url})
        let auto=try XCTUnwrap(DesktopCatalog.declaredManualListenAudioPlan(original:selected,source:source,selected:nil))
        XCTAssertEqual(auto.variant.audioStream?.id,original.variant.audioStream?.id)
        let wrong=MacRenditionManifest(bvid:source.bvid,cid:999,data:data,expiresAt:expiry,backup:false,cellular:false)
        XCTAssertNil(DesktopCatalog.declaredManualListenAudioPlan(original:original,source:wrong,selected:wanted.stream))
        let expired=MacRenditionManifest(bvid:source.bvid,cid:source.cid,data:data,expiresAt:.distantPast,backup:false,cellular:false)
        XCTAssertNil(DesktopCatalog.declaredManualListenAudioPlan(original:original,source:expired,selected:wanted.stream))
        let absent=try XCTUnwrap(originalPlan().variant.audioStream)
        // Change the exact advertised spec (not merely its preferred URL).
        let absentData=try decode(#"{"dash":{"audio":[{"id":30280,"baseUrl":"https://upos-sz-mirrorcos.bilivideo.com/a.m4s","bandwidth":99999,"codecs":"mp4a.40.2"}]}}"#)
        XCTAssertNil(DesktopCatalog.declaredManualListenAudioPlan(original:original,source:source,selected:try XCTUnwrap(absentData.dash?.audio?.first)))
        XCTAssertNotNil(absent.id)
    }
    #if os(iOS)
    private final class OwnerState { var current=true }
    func testExternalCastGrantExpiresAndRetiresWithActualOwner() {
        let owner=OwnerState()
        let permit=ReferenceCastPermit(expiresAt:Date().addingTimeInterval(120),ownerIsCurrent:{owner.current})
        XCTAssertTrue(permit.isCurrent())
        owner.current=false
        XCTAssertFalse(permit.isCurrent())
        let expired=ReferenceCastPermit(expiresAt:.distantPast,ownerIsCurrent:{true})
        XCTAssertFalse(expired.isCurrent())
    }
    #if DEBUG
    private func localStagingFixture() async throws -> PlayerStreamSource {
        // Original silent solid-color fixture. No remote request or user media.
        let url=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".mov")
        let writer=try AVAssetWriter(outputURL:url,fileType:.mov)
        let input=AVAssetWriterInput(mediaType:.video,outputSettings:[
            AVVideoCodecKey:AVVideoCodecType.h264,AVVideoWidthKey:160,AVVideoHeightKey:90])
        let adaptor=AVAssetWriterInputPixelBufferAdaptor(assetWriterInput:input,sourcePixelBufferAttributes:[
            kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32ARGB,
            kCVPixelBufferWidthKey as String:160,kCVPixelBufferHeightKey as String:90])
        writer.add(input)
        guard writer.startWriting() else{throw PlayerEngineError.unsupportedMedia}
        writer.startSession(atSourceTime:.zero)
        for index in 0..<24 {
            let deadline=CACurrentMediaTime()+2
            while !input.isReadyForMoreMediaData {
                guard CACurrentMediaTime()<deadline else{writer.cancelWriting();throw PlayerEngineError.unsupportedMedia}
                try await Task.sleep(for:.milliseconds(5))
            }
            var buffer:CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil,try XCTUnwrap(adaptor.pixelBufferPool),&buffer)
            let pixel=try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixel,[])
            if let bytes=CVPixelBufferGetBaseAddress(pixel){memset(bytes,0x80,CVPixelBufferGetDataSize(pixel))}
            CVPixelBufferUnlockBaseAddress(pixel,[])
            XCTAssertTrue(adaptor.append(pixel,withPresentationTime:CMTime(value:Int64(index),timescale:12)))
        }
        input.markAsFinished();await writer.finishWriting()
        XCTAssertEqual(writer.status,.completed)
        return PlayerStreamSource(metricsID:"reference-cast-staged-fixture",videoURL:url,audioURL:nil,
            videoStream:nil,audioStream:nil,alternateVideoRenditions:[],referer:"",httpHeaders:[:],
            title:"Synthetic silent cast stage",durationHint:2,isLiveStream:false,isLiveHLS:false,liveHLSFormat:nil,
            resumeTime:0,dynamicRange:.sdr,cdnPreference:.automatic)
    }
    func testReferenceCastActualStagedItemAndSeekPreservedAtCommit() async throws {
        let source=try await localStagingFixture()
        defer{if let url=source.videoURL{try? FileManager.default.removeItem(at:url)}}
        let activations=OSAllocatedUnfairLock(initialState:0)
        let audio=PlaybackAudioSession(usesBackgroundActivation:true,deactivate:{true},asyncActivate:{
            activations.withLockUnchecked{$0+=1};return true
        })
        let engine=AVPlayerHLSBridgeEngine(audioSession:audio),owner=OwnerState()
        defer{engine.discardStagedReferenceCastItem()}
        let permit=ReferenceCastPermit(expiresAt:Date().addingTimeInterval(120),ownerIsCurrent:{owner.current})
        XCTAssertFalse(engine.commitStagedReferenceCastItem(permit:permit,ownerID:UUID(),planGeneration:1))
        try await engine.debugStageReferenceCastFixture(source,permit:permit,ownerCurrent:{owner.current})
        let item=try XCTUnwrap(engine.debugCurrentPlayerItem)
        XCTAssertEqual(item.status,.readyToPlay)
        let different=ReferenceCastPermit(expiresAt:Date().addingTimeInterval(120),ownerIsCurrent:{true})
        XCTAssertFalse(engine.commitStagedReferenceCastItem(permit:different,ownerID:UUID(),planGeneration:1))
        try await engine.stageReferenceCastPosition(0.5,permit:permit,ownerCurrent:{owner.current})
        XCTAssertTrue(engine.commitStagedReferenceCastItem(permit:permit,ownerID:UUID(),planGeneration:1))
        XCTAssertTrue(item===engine.debugCurrentPlayerItem)
        XCTAssertEqual(activations.withLockUnchecked{$0},0)
        XCTAssertFalse(audio.isActiveForPlayback)
        // A detached candidate is not an active native owner until VM binding.
        XCTAssertNil(engine.currentReferenceCastPermit)
    }
    func testReferenceCastStagedItemRejectsRetiredPermitBeforeCommit() async throws {
        let source=try await localStagingFixture()
        defer{if let url=source.videoURL{try? FileManager.default.removeItem(at:url)}}
        let engine=AVPlayerHLSBridgeEngine(),owner=OwnerState()
        defer{engine.discardStagedReferenceCastItem()}
        let permit=ReferenceCastPermit(expiresAt:Date().addingTimeInterval(120),ownerIsCurrent:{owner.current})
        try await engine.debugStageReferenceCastFixture(source,permit:permit,ownerCurrent:{owner.current})
        XCTAssertEqual(engine.debugCurrentPlayerItem?.status,.readyToPlay)
        owner.current=false
        XCTAssertFalse(engine.commitStagedReferenceCastItem(permit:permit,ownerID:UUID(),planGeneration:1))
        XCTAssertNil(engine.currentReferenceCastPermit)
    }
    @MainActor private final class CastStageGate {
        var continuation:CheckedContinuation<Void,Never>?
        func wait() async {await withCheckedContinuation{continuation=$0}}
        func release(){let c=continuation;continuation=nil;c?.resume()}
    }
    func testReferenceCastHeldPrepareRetiresBeforeActualItemInstallAndAudioActivation() async throws {
        let source=try await localStagingFixture()
        defer{if let url=source.videoURL{try? FileManager.default.removeItem(at:url)}}
        let gate=CastStageGate(),owner=OwnerState(),activations=OSAllocatedUnfairLock(initialState:0)
        let audio=PlaybackAudioSession(usesBackgroundActivation:true,deactivate:{true},asyncActivate:{
            activations.withLockUnchecked{$0+=1};return true
        })
        let engine=AVPlayerHLSBridgeEngine(audioSession:audio)
        defer{gate.release();engine.discardStagedReferenceCastItem()}
        let permit=ReferenceCastPermit(expiresAt:Date().addingTimeInterval(120),ownerIsCurrent:{owner.current})
        engine.debugReferencePrepareBarrier={await gate.wait()}
        let task=Task {try await engine.debugStageReferenceCastFixture(source,permit:permit,ownerCurrent:{owner.current})}
        let deadline=CACurrentMediaTime()+2
        while gate.continuation==nil && CACurrentMediaTime()<deadline{try await Task.sleep(for:.milliseconds(10))}
        guard gate.continuation != nil else{task.cancel();XCTFail("actual staged prepare did not enter held boundary");return}
        XCTAssertNil(engine.debugCurrentPlayerItem)
        XCTAssertEqual(activations.withLockUnchecked{$0},0)
        owner.current=false;gate.release()
        do{try await task.value;XCTFail("retired permit installed native item")}catch{}
        XCTAssertNil(engine.debugCurrentPlayerItem)
        XCTAssertFalse(engine.commitStagedReferenceCastItem(permit:permit,ownerID:UUID(),planGeneration:1))
        XCTAssertEqual(activations.withLockUnchecked{$0},0)
        XCTAssertFalse(audio.isActiveForPlayback)
    }
    #endif
    #endif
}
