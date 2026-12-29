import Foundation
import XCTest
@testable import CiliciliMac

final class MacAudioProofObservationTests:XCTestCase {
    func testMonotonicProofObservationIsBoundedAndDoesNotInventMissingStages(){
        var observation=MacAudioProofObservation(attempt:UUID(),startedAt:10)
        var first=observation.fields(nativeGateAt:10.125)
        XCTAssertEqual(first["c1ObservationPhase"] as? String,"awaitingWinner")
        XCTAssertEqual(first["c1OriginToNativeGateMs"] as? Double,125)
        XCTAssertNil(first["c1OriginToPrecheckObservedMs"])
        XCTAssertNil(first["c1OriginToTailResultMs"])
        observation.phase = .tailReturned
        observation.winnerAt=10.0625
        observation.boundAt=10.0625
        observation.tailAt=10.125
        observation.winnerDisposition = .verifiedWinner
        observation.prepareDisposition = .tailNotPrepared
        first=observation.fields(nativeGateAt:10.25)
        XCTAssertEqual(first["c1ProofProducerDisposition"] as? String,"verifiedWinner")
        XCTAssertEqual(first["c1PrepareDisposition"] as? String,"tailNotPrepared")
        XCTAssertEqual(first["c1OriginToBoundMs"] as? Double,62.5)
        XCTAssertEqual(first["c1OriginToTailResultMs"] as? Double,125)
        observation.tailAt=9
        XCTAssertNil(observation.fields(nativeGateAt:.nan)["c1OriginToTailResultMs"])
        XCTAssertNil(observation.fields(nativeGateAt:.nan)["c1OriginToNativeGateMs"])
    }

    func testSuccessful206WithoutStrongETagOrExactResponderIsNotReusableProof() throws{
        let requested=URL(string:"https://upos-sz-mirrorcos.bilivideo.com/fixture.m4s")!
        let different=URL(string:"https://upos-sz-mirrorhw.bilivideo.com/fixture.m4s")!
        let weak=try XCTUnwrap(HTTPURLResponse(url:different,statusCode:206,httpVersion:"HTTP/1.1",
            headerFields:["Content-Range":"bytes 0-1/4","Content-Length":"2","ETag":"W/\"fixture\""]))
        let detail=MacAudioCandidateDiagnostics.ProbeDetail.response(weak,requestedURL:requested,bytes:2,prefix:2,
            elapsedMs:10,observesWinnerProof:true)
        XCTAssertEqual(detail.validPrefixHeaders,true)
        XCTAssertEqual(detail.proofStrongETag,false)
        XCTAssertEqual(detail.proofExactResponder,false)
        XCTAssertEqual(detail.payload["proofStrongETag"] as? Bool,false)
        XCTAssertEqual(detail.payload["proofExactResponder"] as? Bool,false)
        let normal=MacAudioCandidateDiagnostics.ProbeDetail.response(weak,requestedURL:requested,bytes:2,prefix:2,elapsedMs:10)
        XCTAssertNil(normal.payload["proofStrongETag"])
        XCTAssertNil(normal.payload["proofExactResponder"])
        let strong=try XCTUnwrap(HTTPURLResponse(url:requested,statusCode:206,httpVersion:"HTTP/1.1",
            headerFields:["Content-Range":"bytes 0-1/4","Content-Length":"2","ETag":"\"fixture\""]))
        let positive=MacAudioCandidateDiagnostics.ProbeDetail.response(strong,requestedURL:requested,bytes:2,prefix:2,
            elapsedMs:10,observesWinnerProof:true)
        XCTAssertEqual(positive.proofStrongETag,true)
        XCTAssertEqual(positive.proofExactResponder,true)
    }

    func testPrefixTakeReasonDoesNotProduceProofOrRefillAfterFreeze(){
        let missing=MPVAudioStartupPrecheck.FirstByteEvidence(retainsVerifiedPrefix:true)
        let empty=missing.takeVerifiedPrefixResult(winner:"fixture",scopeIsCurrent:true)
        XCTAssertNil(empty.payload);XCTAssertEqual(empty.disposition,.noRetainedPayload)
        let stale=MPVAudioStartupPrecheck.FirstByteEvidence(retainsVerifiedPrefix:true)
        let denied=stale.takeVerifiedPrefixResult(winner:"fixture",scopeIsCurrent:false)
        XCTAssertNil(denied.payload);XCTAssertEqual(denied.disposition,.scopeOrSelectionRejected)
    }
}
