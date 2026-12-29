import Foundation
import XCTest
@testable import CiliciliMac

final class MacCompatibleHedgeAdmissionTests:XCTestCase {
    func testPreparedProofRecheckedAtActualSurfaceAdmissionWithoutNewNativeOwner() throws {
        let current=UUID(),stale=UUID()
        var owner=MacNativeLaunchOwnership<String>()
        XCTAssertTrue(owner.begin(current))
        XCTAssertTrue(owner.prepare("held positive prefix",for:current))
        // Surface is absent at first preparation. It must not consume payload.
        XCTAssertNil(owner.take(for:current,surfaceReady:false))
        XCTAssertEqual(owner.preparedPayload(for:current),"held positive prefix")
        XCTAssertNil(owner.preparedPayload(for:stale))
        XCTAssertNil(owner.reprepare(for:stale))
        // Surface arrives after the one-second lease expired. The old result
        // is returned only by exact-owner reprepare, never native submitted.
        XCTAssertEqual(MacCompatibleHedgePreparedAdmission.decide(ownerMatches:true,manifestReusable:true,
            declared:true,proofFresh:false),.recheck)
        XCTAssertEqual(owner.reprepare(for:current),"held positive prefix")
        XCTAssertEqual(owner.attempt,current);XCTAssertNil(owner.submittedAttempt)
        XCTAssertNil(owner.take(for:current,surfaceReady:true))
        XCTAssertFalse(owner.begin(stale))
        XCTAssertTrue(owner.prepare("ordinary same-spec precheck",for:current))
        XCTAssertEqual(MacCompatibleHedgePreparedAdmission.decide(ownerMatches:true,manifestReusable:true,
            declared:true,proofFresh:nil),.submit)
        XCTAssertEqual(owner.take(for:current,surfaceReady:true),"ordinary same-spec precheck")
        XCTAssertNil(owner.reprepare(for:current));XCTAssertNil(owner.preparedPayload(for:current))
    }

    func testPreparedAdmissionRejectsWrongOwnerExpiredSignedManifestAndUndeclaredAddress() {
        typealias Policy=MacCompatibleHedgePreparedAdmission
        XCTAssertEqual(Policy.decide(ownerMatches:true,manifestReusable:true,declared:true,proofFresh:true),.submit)
        XCTAssertEqual(Policy.decide(ownerMatches:false,manifestReusable:true,declared:true,proofFresh:true),.discard)
        XCTAssertEqual(Policy.decide(ownerMatches:true,manifestReusable:false,declared:true,proofFresh:false),.discard)
        XCTAssertEqual(Policy.decide(ownerMatches:true,manifestReusable:true,declared:false,proofFresh:true),.discard)
    }

    @MainActor func testOrdinaryRecheckRetainsCommittedSignedPlanFenceThroughSurfaceWait() throws {
        let bytes=Data(#"""
        {"quality":116,"dash":{"video":[{"id":116,"baseUrl":"https://upos-sz-mirrorhw.bilivideo.com/v.m4s","bandwidth":2000000,"codecs":"avc1.640028","codecid":7,"width":1920,"height":1080,"frameRate":"60","mimeType":"video/mp4"}],
        "audio":[{"id":30216,"baseUrl":"https://upos-sz-mirrorcos.bilivideo.com/a.m4s","codecs":"mp4a.40.2","bandwidth":64000,"mimeType":"audio/mp4"}]}}
        """#.utf8)
        let data=try JSONDecoder.bili.decode(PlayURLData.self,from:bytes)
        let scope=PlaybackCDNRouteHealthScope(networkClass:"wifi",networkGeneration:7)
        let manifest=MacRenditionManifest(bvid:"BV1test12345",cid:42,data:data,expiresAt:.distantFuture,backup:false,cellular:false)
        var committed=try XCTUnwrap(MacDeclaredPlaybackPlan.resolve(data:data,scope:scope,credentialVersion:7,
            accountMID:1,codec:.init(codecOrder:[.h264]),preferredQuality:116,health:{host,_ in .empty(host:host)})).retaining(manifest)
        let audio=try XCTUnwrap(committed.audioCandidates.first)
        committed.audioCompatibilityFallbackStreamIDs=[audio:30216]
        let attempt=UUID()
        var owner=MacNativeLaunchOwnership<MacDeclaredPlaybackPlan>()
        XCTAssertTrue(owner.begin(attempt));XCTAssertTrue(owner.prepare(committed,for:attempt))
        let beforeRecheck=try XCTUnwrap(owner.reprepare(for:attempt))
        XCTAssertTrue(owner.prepare(beforeRecheck,for:attempt))
        XCTAssertNil(owner.take(for:attempt,surfaceReady:false))
        let captured=try XCTUnwrap(owner.preparedPayload(for:attempt))
        typealias Policy=MacCompatibleHedgePreparedAdmission
        func decision(_ active:MacDeclaredPlaybackPlan)->Policy.Decision {
            Policy.decide(ownerMatches:MacEarlyAudioRefreshOwnership.matchesPreparedPlan(captured,active,compatibility:true),
                manifestReusable:active.manualManifest.map{PlayURLMediaExpiration.isReusable(expirationDate:$0.expiresAt)}==true,
                declared:true,proofFresh:nil)
        }
        XCTAssertEqual(decision(committed),.submit)
        let expired=MacRenditionManifest(bvid:manifest.bvid,cid:manifest.cid,data:data,expiresAt:.distantPast,backup:false,cellular:false)
        XCTAssertEqual(decision(committed.retaining(expired)),.discard)
        let moved=MacRenditionManifest(bvid:manifest.bvid,cid:43,data:data,expiresAt:.distantFuture,backup:false,cellular:false)
        XCTAssertEqual(decision(committed.retaining(moved)),.discard)
        // A normal recheck can never trigger another recheck; stale owner or
        // missing declaration is terminal even with a positive ordinary probe.
        XCTAssertEqual(Policy.decide(ownerMatches:false,manifestReusable:true,declared:true,proofFresh:nil),.discard)
        XCTAssertEqual(Policy.decide(ownerMatches:true,manifestReusable:true,declared:false,proofFresh:nil),.discard)
        XCTAssertNil(owner.submittedAttempt)
    }

    func testSurfaceTimeoutCannotDropRetainedOrCommittedFenceOrStopSuccessor(){
        struct Prepared {let retained:Bool;let committed:Bool}
        var owner=MacNativeLaunchOwnership<Prepared>()
        let current=UUID(),successor=UUID()
        func disposition(_ id:UUID)->MacNativeLaunchOwnership<Prepared>.RestingPhase? {
            owner.surfaceTimeoutDisposition(for:id,requiresExactPreparationFence:{$0.retained || $0.committed})
        }
        XCTAssertTrue(owner.begin(current))
        XCTAssertNil(disposition(current)) // not yet prepared
        XCTAssertTrue(owner.prepare(.init(retained:true,committed:false),for:current))
        XCTAssertEqual(disposition(current),.terminal) // retained-only cannot resume, even if signed URL is valid now
        XCTAssertNil(disposition(successor))
        owner.reset(to:.idle)
        XCTAssertTrue(owner.begin(successor))
        XCTAssertTrue(owner.prepare(.init(retained:false,committed:true),for:successor))
        XCTAssertNil(disposition(current))
        XCTAssertEqual(disposition(successor),.terminal)
        owner.reset(to:.idle)
        XCTAssertTrue(owner.begin(current))
        XCTAssertTrue(owner.prepare(.init(retained:false,committed:false),for:current))
        XCTAssertEqual(disposition(current),.waitingForSurface) // unchanged ordinary path
        XCTAssertNotNil(owner.take(for:current,surfaceReady:true))
        XCTAssertNil(disposition(current))
    }

    func testCompatibilitySlotSpentAtOfferEvenIfCancelledOrNoSpareSlotAcrossNativeAttempts() {
        var spent=false,native=MacNativeLaunchOwnership<Int>()
        let first=UUID(),replacement=UUID()
        XCTAssertTrue(native.begin(first))
        // Reservation happens before the scheduler may discover no spare slot.
        XCTAssertTrue(MacAudioCompatibilityRecoveryBudget.reservePrecheck(&spent))
        XCTAssertTrue(spent)
        native.reset(to:.waitingForSurface)
        XCTAssertTrue(native.begin(replacement))
        // Same logical media, a new native attempt: never refund the offer.
        XCTAssertFalse(MacAudioCompatibilityRecoveryBudget.reservePrecheck(&spent))
        // The existing later native-pending compatible path shares this guard.
        XCTAssertFalse(MacAudioCompatibilityRecoveryBudget.reservePrecheck(&spent))
        // Only the existing explicit/new-media owner reset initializes false.
        native.reset(to:.idle);spent=false
        XCTAssertTrue(MacAudioCompatibilityRecoveryBudget.reservePrecheck(&spent))
    }
}
