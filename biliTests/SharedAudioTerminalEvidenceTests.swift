import Foundation
import XCTest
#if os(macOS)
@testable import CiliciliMac
#else
@testable import bili
#endif

final class SharedAudioTerminalEvidenceTests:XCTestCase {
    func testActualTimeoutIsDifferentFromCancelledOrUnverified() {
        typealias E=SharedAudioTerminalEvidence
        XCTAssertEqual(E.probeKind(status:nil,error:URLError(.timedOut),exactPrefix:false),.urlSessionTimeout)
        XCTAssertEqual(E.probeKind(status:nil,error:URLError(.cancelled),exactPrefix:false),.cancelled)
        XCTAssertEqual(E.probeKind(status:nil,error:URLError(.timedOut),exactPrefix:false,callerCancelled:true),.cancelled)
        XCTAssertEqual(E.probeKind(status:nil,error:nil,exactPrefix:false),.unverified)
        XCTAssertEqual(E.probeKind(status:nil,error:URLError(.cannotConnectToHost),exactPrefix:false),.temporaryConnection)
        XCTAssertEqual(E.probeKind(status:nil,error:URLError(.serverCertificateUntrusted),exactPrefix:false),.otherError)
    }
    func testHTTPDenialCannotBecomeTemporaryAndPrefixProofIsNotNativeProof() {
        typealias E=SharedAudioTerminalEvidence
        for status in [408,500,502,503,504] {
            XCTAssertEqual(E.probeKind(status:status,error:nil,exactPrefix:false),.temporaryHTTP)
        }
        for status in [403,404,416,429] {
            XCTAssertEqual(E.probeKind(status:status,error:nil,exactPrefix:false),.httpRejected)
        }
        XCTAssertEqual(E.probeKind(status:302,error:URLError(.unsupportedURL),exactPrefix:false,confirmedRedirectDenied:true),.policyDenied)
        XCTAssertEqual(E.probeKind(status:206,error:nil,exactPrefix:true),.prefixVerified)
        XCTAssertEqual(E.probeKind(status:206,error:nil,exactPrefix:false),.unverified)
        let u=URL(string:"https://signed.invalid/secret?signature=hidden")!
        let plan=E.ProbePlan(owner:.mobile(1),admitted:[u],networkEpoch:4)
        let fields=E.nativeFields(raw:u.absoluteString,admitted:[u],receiptCurrent:true,pendingCommand:true,
            abortRequested:true,reason:"timeout",selected:false,observedMatches:false,sampleRateValid:false,seekEpoch:0,networkEpoch:4,
            probePlan:plan,owner:.mobile(1))
        XCTAssertEqual(fields["nativeTransportEvidence"],"unobserved")
        XCTAssertEqual(fields["terminalReason"],"timeout")
        XCTAssertEqual(fields["pendingCommand"],"true")
        XCTAssertEqual(fields["abortRequested"],"true")
        XCTAssertFalse(fields.values.joined().contains("signed.invalid"))
        XCTAssertFalse(fields.values.joined().contains("hidden"))
    }
    func testStaleOwnerOrSeekCannotCorrelateExactCandidate() {
        typealias E=SharedAudioTerminalEvidence
        let a=URL(string:"https://a.invalid/one")!,b=URL(string:"https://b.invalid/two")!
        XCTAssertEqual(E.candidateOrdinal(b,admitted:[b,a]),1)
        XCTAssertNil(E.candidateOrdinal(URL(string:"https://c.invalid/three"),admitted:[a,b]))
        let plan=E.ProbePlan(owner:.mobile(1),admitted:[a,b],networkEpoch:1)
        func fields(current:Bool,epoch:UInt64,network:UInt64?,raw:String,owner:E.ProbePlan.Owner = .mobile(1),
                    token:E.ProbePlan?=nil,omitToken:Bool=false)->[String:String] {
            E.nativeFields(raw:raw,admitted:[a,b],receiptCurrent:current,pendingCommand:false,abortRequested:false,
                reason:"noSampleRate",selected:true,observedMatches:true,sampleRateValid:false,seekEpoch:epoch,networkEpoch:network,
                probePlan:omitToken ? nil:(token ?? plan),owner:owner)
        }
        for stale in [fields(current:false,epoch:0,network:1,raw:a.absoluteString),
                      fields(current:true,epoch:1,network:1,raw:a.absoluteString),
                      fields(current:true,epoch:0,network:nil,raw:a.absoluteString),
                      fields(current:true,epoch:0,network:2,raw:a.absoluteString),
                      fields(current:true,epoch:0,network:1,raw:a.absoluteString,owner:.mobile(2)),
                      fields(current:true,epoch:0,network:1,raw:a.absoluteString,omitToken:true),
                      fields(current:true,epoch:0,network:1,raw:"https://c.invalid/three")] {
            XCTAssertEqual(stale["audioTerminalCorrelation"],"unavailable")
            XCTAssertNil(stale["candidateOrdinal"])
        }
        let exact=fields(current:true,epoch:0,network:1,raw:a.absoluteString)
        XCTAssertEqual(exact["audioTerminalCorrelation"],"sameProbePlanCandidate")
        XCTAssertEqual(exact["terminalReason"],"noSampleRate")
        XCTAssertEqual(exact["nativeTransportEvidence"],"unobserved")
        XCTAssertEqual(exact["probePlanID"],plan.fields(for:a)["probePlanID"])
    }
    func testIdenticalOrdinalsAndOwnerAcrossTwoProbeRoundsCannotJoin() {
        typealias E=SharedAudioTerminalEvidence
        let u=URL(string:"https://a.invalid/only")!
        let owner=E.ProbePlan.Owner.desktop(UUID())
        let first=E.ProbePlan(owner:owner,admitted:[u],networkEpoch:8)
        let second=E.ProbePlan(owner:owner,admitted:[u],networkEpoch:8)
        XCTAssertEqual(first.fields(for:u)["candidateOrdinal"],second.fields(for:u)["candidateOrdinal"])
        XCTAssertNotEqual(first.fields(for:u)["probePlanID"],second.fields(for:u)["probePlanID"])
        let native=E.nativeFields(raw:u.absoluteString,admitted:[u],receiptCurrent:true,pendingCommand:true,
            abortRequested:false,reason:"timeout",selected:nil,observedMatches:nil,sampleRateValid:nil,
            seekEpoch:0,networkEpoch:8,probePlan:second,owner:owner)
        XCTAssertEqual(native["probePlanID"],second.fields(for:u)["probePlanID"])
        XCTAssertNotEqual(native["probePlanID"],first.fields(for:u)["probePlanID"])
        let firstEngine=E.ProbePlan(owner:.mobile(1),admitted:[u],networkEpoch:8)
        let replacementEngine=E.ProbePlan(owner:.mobile(1),admitted:[u],networkEpoch:8)
        XCTAssertNotEqual(firstEngine.id,replacementEngine.id)
        let altered=E.nativeFields(raw:u.absoluteString,admitted:[u,URL(string:"https://b.invalid/other")!],receiptCurrent:true,
            pendingCommand:true,abortRequested:false,reason:"timeout",selected:nil,observedMatches:nil,sampleRateValid:nil,
            seekEpoch:0,networkEpoch:8,probePlan:second,owner:owner)
        XCTAssertEqual(altered["audioTerminalCorrelation"],"unavailable")
        XCTAssertNil(altered["probePlanID"])
    }
    func testReceiptCarriesOnlyMatchingPlanAndKeepsOriginalEquality() {
        typealias E=SharedAudioTerminalEvidence
        let u=URL(string:"https://a.invalid/one")!,v=URL(string:"https://b.invalid/two")!
        let plan=E.ProbePlan(owner:.mobile(1),admitted:[u],networkEpoch:4)
        let other=E.ProbePlan(owner:.mobile(1),admitted:[u],networkEpoch:4)
        let plain=SharedAudioAttemptReceipt(admitted:[u])
        var receipt=SharedAudioAttemptReceipt(admitted:[u],diagnosticProbePlan:plan)
        XCTAssertEqual(receipt.diagnosticProbePlan?.id,plan.id)
        XCTAssertEqual(plain,receipt)
        XCTAssertEqual(receipt,SharedAudioAttemptReceipt(admitted:[u],diagnosticProbePlan:other))
        XCTAssertNil(SharedAudioAttemptReceipt(admitted:[v],diagnosticProbePlan:plan).diagnosticProbePlan)
        receipt.invalidate()
        XCTAssertNotEqual(plain,receipt)
        XCTAssertFalse(receipt.isValid)
    }

}
