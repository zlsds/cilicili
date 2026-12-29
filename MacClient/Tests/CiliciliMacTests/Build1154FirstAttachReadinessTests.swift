import Foundation
import XCTest
@testable import CiliciliMac

final class Build1154FirstAttachReadinessTests: XCTestCase {
    func testFirstRawAttachRetryDecisionOmitsOptionalReadinessAndPreservesACKAndVerifiedReady() throws {
        let primaryRaw = "https://upos-sz-mirrorcos.bilivideo.com/first-attach-primary.m4s"
        let backupRaw = "https://upos-sz-mirrorali.bilivideo.com/first-attach-backup.m4s"
        let primaryURL = try XCTUnwrap(URL(string: primaryRaw))
        let backupURL = try XCTUnwrap(URL(string: backupRaw))
        let declared = [primaryURL, backupURL]
        let receipt = SharedAudioAttemptReceipt(admitted: declared)

        var state = SharedAudioStartupState()
        let t0 = DispatchTime(uptimeNanoseconds: 50_000_000_000)
        state.begin(
            mediaURL: "http://127.0.0.1:42002/video",
            primary: nil,
            deferred: nil,
            fallback: [primaryRaw, backupRaw],
            outerBudget: 6.7,
            isPrimary: false,
            receipt: receipt)
        state.loadStart = t0

        guard case .armDeadline = state.reduce(.fileLoaded(selected: false, now: t0 + 0.05)) else {
            return XCTFail("Expected .armDeadline on first raw attach fileLoaded")
        }

        // First raw attach emits .retry(url: nil, reason: "noTrack"): no candidate failed yet.
        let firstEffect = state.reduce(.check(now: t0 + 0.06, mediaMatches: true, exactReady: false, selected: false))
        guard case .retry(let firstFailed, let firstReason) = firstEffect else {
            return XCTFail("Expected .retry on first raw attach check, got \(firstEffect)")
        }
        XCTAssertNil(firstFailed)
        XCTAssertEqual(firstReason, "noTrack")
        XCTAssertEqual(state.attemptReceipt?.exactFailedURLs, [])
        XCTAssertEqual(state.attemptReceipt?.nativeSubmittedURLs, [])
        XCTAssertNil(state.attemptReceipt?.decodedURL)

        // With readiness: failed == nil ? nil : h, first-attach retryDecision keeps phase/round/roundMs
        // and omits all optional readiness fields (never fabricated false/0/NSNull).
        let firstEvidence = MacNativeAudioEvidence(
            phase: .retryDecision,
            audioRound: 1,
            candidateIndex: MacNativeAudioEvidence.index(of: firstFailed, in: declared),
            commandID: nil,
            rc: nil,
            abortRequested: nil,
            roundMs: 12.5,
            commandMs: nil,
            selected: nil,
            exactFilename: nil,
            selectedReceiptCandidateIndex: nil,
            sampleRate: nil)
        let firstPayload = firstEvidence.payload
        XCTAssertEqual(firstPayload["phase"] as? String, "retryDecision")
        XCTAssertEqual(firstPayload["audioRound"] as? Int, 1)
        XCTAssertEqual(firstPayload["roundMs"] as? Double, 12.5)
        XCTAssertNil(firstPayload["candidateIndex"])
        XCTAssertNil(firstPayload["audioSelected"])
        XCTAssertNil(firstPayload["exactFilenameMatch"])
        XCTAssertNil(firstPayload["selectedReceiptCandidateIndex"])
        XCTAssertNil(firstPayload["decodedSampleRate"])
        XCTAssertNotNil(MacImmutableDiagSnapshot.capture(firstPayload))

        // Commit first raw attach, verify later positive ACK and verifiedReady proof stay unchanged.
        state.commitBackup(remaining: [backupRaw], nextID: 1, attachedURL: primaryRaw, command: 1)
        XCTAssertEqual(state.attemptReceipt?.nativeSubmittedURLs, [primaryURL])
        let ackEffect = state.reduce(.commandReply(
            id: 1, status: 0, now: t0 + 0.25, verifiedBackup: nil, policy: .preserveRecordedReason))
        guard case .receipt(failedURL: nil, reason: nil, disposeLease: false, deadline: _) = ackEffect else {
            return XCTFail("Expected positive ACK .receipt(failedURL: nil), got \(ackEffect)")
        }

        let readyEffect = state.reduce(.check(now: t0 + 0.30, mediaMatches: true, exactReady: true, selected: true))
        XCTAssertEqual(readyEffect, .ready(url: primaryRaw, primary: false))
        XCTAssertEqual(state.attemptReceipt?.decodedURL, primaryURL)
        XCTAssertEqual(state.attemptReceipt?.exactFailedURLs, [])

        let verifiedEvidence = MacNativeAudioEvidence(
            phase: .verifiedReady,
            audioRound: 1,
            candidateIndex: MacNativeAudioEvidence.index(of: primaryRaw, in: declared),
            commandID: nil,
            rc: nil,
            abortRequested: nil,
            roundMs: 300.0,
            commandMs: nil,
            selected: true,
            exactFilename: true,
            selectedReceiptCandidateIndex: MacNativeAudioEvidence.selectedReceiptIndex(
                of: primaryRaw, in: declared, selected: true, receipt: state.attemptReceipt),
            sampleRate: 48000)
        let verifiedPayload = verifiedEvidence.payload
        XCTAssertEqual(verifiedPayload["phase"] as? String, "verifiedReady")
        XCTAssertEqual(verifiedPayload["audioRound"] as? Int, 1)
        XCTAssertEqual(verifiedPayload["candidateIndex"] as? Int, 0)
        XCTAssertEqual(verifiedPayload["audioSelected"] as? Bool, true)
        XCTAssertEqual(verifiedPayload["exactFilenameMatch"] as? Bool, true)
        XCTAssertEqual(verifiedPayload["selectedReceiptCandidateIndex"] as? Int, 0)
        XCTAssertEqual(verifiedPayload["decodedSampleRate"] as? Double, 48000)
        XCTAssertNotNil(MacImmutableDiagSnapshot.capture(verifiedPayload))
    }

    func testFailedCandidateRetryDecisionKeepsActualReadinessFields() throws {
        let primaryRaw = "https://upos-sz-mirrorcos.bilivideo.com/failed-candidate-primary.m4s"
        let backupRaw = "https://upos-sz-mirrorali.bilivideo.com/failed-candidate-backup.m4s"
        let primaryURL = try XCTUnwrap(URL(string: primaryRaw))
        let backupURL = try XCTUnwrap(URL(string: backupRaw))
        let declared = [primaryURL, backupURL]
        let receipt = SharedAudioAttemptReceipt(admitted: declared)

        var state = SharedAudioStartupState()
        let t0 = DispatchTime(uptimeNanoseconds: 60_000_000_000)
        state.begin(
            mediaURL: "http://127.0.0.1:42002/video",
            primary: nil,
            deferred: nil,
            fallback: [primaryRaw, backupRaw],
            outerBudget: 6.7,
            isPrimary: false,
            receipt: receipt)
        state.loadStart = t0
        _ = state.reduce(.fileLoaded(selected: false, now: t0 + 0.05))
        _ = state.reduce(.check(now: t0 + 0.06, mediaMatches: true, exactReady: false, selected: false))

        state.commitBackup(remaining: [backupRaw], nextID: 1, attachedURL: primaryRaw, command: 1)
        _ = state.reduce(.commandReply(
            id: 1, status: 0, now: t0 + 0.10, verifiedBackup: nil, policy: .preserveRecordedReason))

        // Verification expires without readiness -> failed candidate URL is non-nil.
        let retryEffect = state.reduce(.check(
            now: t0 + 0.10 + MPVAudioRecoveryTiming.backupVerification + 0.05,
            mediaMatches: true,
            exactReady: false,
            selected: true))
        guard case .retry(let failed, let reason) = retryEffect else {
            return XCTFail("Expected failed-candidate .retry, got \(retryEffect)")
        }
        XCTAssertEqual(failed, primaryRaw)
        XCTAssertEqual(reason, "noSampleRate")
        XCTAssertEqual(state.attemptReceipt?.exactFailedURLs, [primaryURL])

        let failedRetryEvidence = MacNativeAudioEvidence(
            phase: .retryDecision,
            audioRound: 1,
            candidateIndex: MacNativeAudioEvidence.index(of: failed, in: declared),
            commandID: nil,
            rc: nil,
            abortRequested: nil,
            roundMs: 950.0,
            commandMs: nil,
            selected: true,
            exactFilename: false,
            selectedReceiptCandidateIndex: MacNativeAudioEvidence.selectedReceiptIndex(
                of: failed, in: declared, selected: true, receipt: state.attemptReceipt),
            sampleRate: 0)
        let payload = failedRetryEvidence.payload
        XCTAssertEqual(payload["phase"] as? String, "retryDecision")
        XCTAssertEqual(payload["audioRound"] as? Int, 1)
        XCTAssertEqual(payload["candidateIndex"] as? Int, 0)
        XCTAssertEqual(payload["audioSelected"] as? Bool, true)
        XCTAssertEqual(payload["exactFilenameMatch"] as? Bool, false)
        XCTAssertEqual(payload["selectedReceiptCandidateIndex"] as? Int, 0)
        XCTAssertEqual(payload["decodedSampleRate"] as? Double, 0)
        XCTAssertNotNil(MacImmutableDiagSnapshot.capture(payload))
    }
}
