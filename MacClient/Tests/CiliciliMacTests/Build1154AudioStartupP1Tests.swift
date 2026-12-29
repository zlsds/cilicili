import Foundation
import XCTest
@testable import CiliciliMac

final class Build1154AudioStartupP1Tests: XCTestCase {
    func testClearAbortIntentRetiresUnacceptedExperimentalRelayToConstrainedRawFallback() throws {
        let primaryRaw = "https://upos-sz-mirrorcos.bilivideo.com/mac-audio-primary.m4s"
        let backupRaw = "https://upos-sz-mirrorali.bilivideo.com/mac-audio-backup.m4s"
        let primaryURL = try XCTUnwrap(URL(string: primaryRaw))
        let backupURL = try XCTUnwrap(URL(string: backupRaw))
        let json = """
        {"id":30280,"baseUrl":"\(primaryRaw)","backupUrl":["\(backupRaw)"],"bandwidth":128000,"codecs":"mp4a.40.2"}
        """
        let stream = try JSONDecoder().decode(DASHStream.self, from: Data(json.utf8))
        let tokenURL = try XCTUnwrap(URL(string: "http://127.0.0.1:42002/mpv-audio/token-mac"))
        let owner = MPVAudioRelayBindingExperiment.Owner(
            attempt: .mobile(11),
            seekEpoch: 0,
            mediaBVID: "BV1mac",
            cid: 2026,
            sourceScope: PlaybackSourceContextScope(accountScope: "acct-mac", networkGeneration: 1),
            relayScope: MPVStableVideoRangeRelayScope(
                sessionID: "BV1mac-11",
                accountScope: "acct-mac",
                representationID: "audio-30280",
                approvedURLs: [primaryURL],
                isAutomaticSelection: true),
            selectedAudio: stream,
            reusableUntil: Date().addingTimeInterval(600))
        let receipt = SharedAudioAttemptReceipt(admitted: [primaryURL, backupURL])

        var state = SharedAudioStartupState()
        let loadTime = DispatchTime(uptimeNanoseconds: 30_000_000_000)
        state.begin(
            mediaURL: "http://127.0.0.1:42002/video",
            primary: nil,
            deferred: primaryRaw,
            fallback: [backupRaw],
            outerBudget: 6.7,
            isPrimary: true,
            receipt: receipt)
        state.loadStart = loadTime
        XCTAssertEqual(state.reduce(.fileLoaded(selected: false, now: loadTime + 0.1)), .attachDeferred(primaryRaw))

        let submitEffect = state.beginExperimentalRelay(
            owner: owner,
            current: owner,
            token: tokenURL,
            now: loadTime + 0.1,
            enabled: true,
            authorizesAudioToken: { url, current in url == tokenURL && current == owner })
        guard case .submitLocal(_, let cmdID) = submitEffect else {
            return XCTFail("Expected .submitLocal, got \(submitEffect)")
        }
        XCTAssertEqual(
            state.reduceExperimentalRelay(.submit(status: 0), id: cmdID, now: loadTime + 0.11, current: owner, mediaMatches: true),
            .wait)
        XCTAssertTrue(state.hasInFlightExperimentalRelay)
        XCTAssertTrue(state.hasUnacceptedExperimentalRelayActivity)

        let seekA = SharedPendingLocalAudioSeek(generation: 11, seekEpoch: 1, target: 15.0, keyframesOnly: true)
        let seekB = SharedPendingLocalAudioSeek(generation: 11, seekEpoch: 2, target: 30.0, keyframesOnly: false)
        XCTAssertNotEqual(seekA, seekB)

        // Never discard clearAbortIntent(): unaccepted relay retires cleanly to constrained raw fallback.
        XCTAssertEqual(state.clearAbortIntent(), .rebuildInconclusive)
        let hardDeadline = try XCTUnwrap(state.experimentalOriginalDeadline)
        let fallback = try XCTUnwrap(state.experimentalRawFallbackPlan(now: loadTime + 1.2))
        XCTAssertEqual(fallback.primaryRawURL, primaryRaw)
        XCTAssertEqual(fallback.fallbackRawURLs, [backupRaw])
        XCTAssertEqual(fallback.deadline, hardDeadline)
        XCTAssertNil(state.experimentalRawFallbackPlan(now: hardDeadline))

        // Refusing to retire the prior native handle must fail closed without mutating state.
        XCTAssertFalse(
            state.beginConstrainedExperimentalRawFallback(
                mediaURL: "http://127.0.0.1:42002/video",
                plan: fallback,
                retiredPriorHandle: false,
                now: loadTime + 1.2))
        XCTAssertTrue(state.hasInFlightExperimentalRelay)

        // After actual prior handle destruction, constrained raw fallback arms cleanly.
        XCTAssertTrue(
            state.beginConstrainedExperimentalRawFallback(
                mediaURL: "http://127.0.0.1:42002/video",
                plan: fallback,
                retiredPriorHandle: true,
                now: loadTime + 1.2))
        XCTAssertEqual(state.experimentalOriginalDeadline, hardDeadline)
        XCTAssertNil(state.experimentalRelayCommandID)
        XCTAssertEqual(state.reduce(.fileLoaded(selected: false, now: loadTime + 1.3)), .attachDeferred(primaryRaw))
        XCTAssertEqual(
            state.beginExperimentalRelay(
                owner: owner, current: owner, token: tokenURL, now: loadTime + 1.3, enabled: true,
                authorizesAudioToken: { _, _ in true }),
            .ignore)
    }
}
