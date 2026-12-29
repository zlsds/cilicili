import Foundation
import UIKit
import XCTest

@testable import bili

@MainActor final class MPVNativeOwnership1153Tests: XCTestCase {
    func testFinalNativeSubmitRejectsSystemRevocationDuringSpeedRepair() throws {
        for immediate in [false, true] {
            let system = PlaybackAudioSession(deactivate: { true }, activate: { true })
            system.activate(when: { true }) { XCTAssertTrue($0) }
            let auth = MPVNativeUnpauseAuthorization()
            auth.update(system.playbackPermit, immediate: immediate, generation: 19)
            let ticket = try XCTUnwrap(auth.ticket(generation: 19, immediate: immediate))
            // Model the exact interval where synchronous speed repair can block.
            system.invalidateActiveState()
            var submissions = 0
            if immediate {
                XCTAssertNil(auth.submitImmediate(ticket) { submissions += 1; return 0 })
            } else if auth.isCurrent(ticket) {
                submissions += 1
            }
            XCTAssertEqual(submissions, 0)
        }
    }

    func testFinalNativeSubmitRejectsOwnerRevocationAndRegrantDuringSpeedRepair() throws {
        let system = PlaybackAudioSession(deactivate: { true }, activate: { true })
        system.activate(when: { true }) { XCTAssertTrue($0) }
        let auth = MPVNativeUnpauseAuthorization()
        let permit = try XCTUnwrap(system.playbackPermit)
        for immediate in [false, true] {
            auth.update(permit, immediate: immediate, generation: 19)
            let stale = try XCTUnwrap(auth.ticket(generation: 19, immediate: immediate))
            // Same media/generation and same system permit, but a new playback intent.
            auth.update(nil, immediate: false, generation: 19)
            auth.update(permit, immediate: immediate, generation: 19)
            let current = try XCTUnwrap(auth.ticket(generation: 19, immediate: immediate))
            var submissions = 0
            if immediate {
                XCTAssertNil(auth.submitImmediate(stale) { submissions += 1; return 0 })
                XCTAssertEqual(submissions, 0)
                XCTAssertEqual(auth.submitImmediate(current) { submissions += 1; return 0 }, 0)
                XCTAssertEqual(submissions, 1)
                XCTAssertNil(auth.submitImmediate(current) { submissions += 1; return 0 })
                XCTAssertEqual(submissions, 1)
            } else {
                XCTAssertFalse(auth.isCurrent(stale))
                XCTAssertTrue(auth.isCurrent(current))
            }
        }
    }

    func testConfirmedPriorTerminalCannotEndReplacementBeforeOrAfterStart() {
        var epoch = MPVPlaylistLoadEpochState()
        epoch.beginLoad(generation: 1, expectedPath: "A")
        XCTAssertTrue(epoch.confirmExpectedEntryID(playlistCount: 1, firstEntryID: 7))
        XCTAssertTrue(epoch.handleStartFile(playlistEntryID: 7))
        epoch.beginLoad(generation: 2, expectedPath: "B", priorEntryIDHint: 7)
        XCTAssertTrue(epoch.isPriorTerminalEvent(playlistEntryID: 7))
        XCTAssertFalse(epoch.isPriorTerminalEvent(playlistEntryID: 8)) // B failed before START_FILE
        XCTAssertFalse(epoch.isPriorTerminalEvent(playlistEntryID: 0)) // missing identity
        XCTAssertTrue(epoch.confirmExpectedEntryID(playlistCount: 1, firstEntryID: 8))
        XCTAssertFalse(epoch.isPriorTerminalEvent(playlistEntryID: 8))
        XCTAssertTrue(epoch.handleStartFile(playlistEntryID: 8))
        XCTAssertTrue(epoch.handleFileLoaded(observedPath: "B", playlistCount: 1, playingEntryID: 8))
        XCTAssertTrue(epoch.isPriorTerminalEvent(playlistEntryID: 7))
        XCTAssertTrue(epoch.matchesLiveSingleEntry(playlistCount: 1, playingEntryID: 8))
        XCTAssertFalse(epoch.isPriorTerminalEvent(playlistEntryID: 8))
        XCTAssertTrue(epoch.handleEndFile(playlistEntryID: 8))
    }

    func testUnconfirmedCurrentStartIsNotPriorTerminalEvidence() {
        var epoch = MPVPlaylistLoadEpochState()
        epoch.beginLoad(generation: 2, expectedPath: "B", priorEntryIDHint: 7)
        XCTAssertFalse(epoch.handleStartFile(playlistEntryID: 8))
        XCTAssertFalse(epoch.isPriorTerminalEvent(playlistEntryID: 8))
        XCTAssertTrue(epoch.isPriorTerminalEvent(playlistEntryID: 7))
    }

    func testNativeGrantIsRevokedAndNewActivationGrantsDifferentPermit() throws {
        let session = PlaybackAudioSession(deactivate: { true }, activate: { true })
        session.activate(when: { true }) { XCTAssertTrue($0) }
        let first = try XCTUnwrap(session.playbackPermit)
        session.invalidateActiveState()
        XCTAssertFalse(first.isValid)
        XCTAssertNil(session.playbackPermit)
        session.activate(when: { true }) { XCTAssertTrue($0) }
        XCTAssertTrue(try XCTUnwrap(session.playbackPermit).isValid)
        XCTAssertFalse(first.isValid)
    }

    func testSynchronousInvalidationInsideActivationRejectsStaleSuccess() {
        var invalidate: (() -> Void)?
        let session = PlaybackAudioSession(deactivate: { true }, activate: { invalidate?(); return true })
        invalidate = { [weak session] in session?.invalidateActiveState() }
        var result: Bool?
        session.activate(when: { true }) { result = $0 }
        XCTAssertEqual(result, false)
        XCTAssertNil(session.playbackPermit)
    }

    func testInFlightAndQueuedRequestDoNotSurviveSystemInvalidation() async throws {
        // Gate only the worker. The main actor delivers invalidation before the worker returns success.
        let held = HeldAudioDeactivation()
        defer { held.release() }
        let session = PlaybackAudioSession(usesBackgroundActivation: true, deactivate: { true },
            asyncActivate: { held.run() })
        var results: [Bool] = []
        session.activate(when: { true }) { results.append($0) }
        try await waitUntil { held.started }
        session.activate(when: { true }) { results.append($0) }
        session.invalidateActiveState()
        held.release()
        try await waitUntil { results.count == 2 }
        XCTAssertEqual(results, [false, false])
        XCTAssertEqual(held.callCount, 1)
        XCTAssertNil(session.playbackPermit)
    }

    func testSupersededOwnerCannotPublishItsActivation() async throws {
        let held = HeldAudioDeactivation()
        defer { held.release() }
        let session = PlaybackAudioSession(usesBackgroundActivation: true, deactivate: { true },
            asyncActivate: { held.run() })
        var current = true
        session.activate(when: { current }) { _ in XCTFail("Superseded owner was called") }
        try await waitUntil { held.started }
        current = false
        var newReady = false
        session.activate(when: { true }) { newReady = $0 }
        held.release()
        try await waitUntil { held.callCount == 2 }
        XCTAssertNil(session.playbackPermit)
        held.release()
        try await waitUntil { newReady }
        XCTAssertNotNil(session.playbackPermit)
    }

    func testEngineSynchronousRejectionIsNotPlayingAndEligibleRetrySucceeds() async throws {
        var attempts = 0
        let session = PlaybackAudioSession(deactivate: { true }, activate: {
            attempts += 1
            return attempts == 2
        })
        let engine = MPVPlayerRenderingEngine(audioSession: session)
        let owner = PlayerStateViewModel(videoURL: nil, audioURL: nil, title: "1153 fixture",
            referer: "", engine: engine)
        ActivePlaybackCoordinator.shared.activate(owner)
        defer { ActivePlaybackCoordinator.shared.deactivate(owner) }
        let surface = UIView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        engine.attachSurface(surface)
        engine.debugConfigurePresentationPlaybackState(wantsPlayback: false, isMPVPaused: true)
        var states: [PlayerEnginePlaybackState] = []
        engine.onPlaybackStateChange = { states.append($0) }
        engine.play()
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(states.last, .buffering)
        engine.debugTriggerStartMPVPlaybackNow() // Simulate FILE_LOADED during failure/backoff.
        engine.debugTriggerRuntimeEvents([.pause(false), .coreIdle(false)]) // stale property notification
        XCTAssertFalse(states.contains(.playing))
        try await waitUntil { states.last == .playing }
        XCTAssertEqual(attempts, 2)
        XCTAssertTrue(session.isActiveForPlayback)
    }

    func testEngineAsynchronousRejectionDoesNotStartNativePlayback() async throws {
        let held = HeldAudioDeactivation()
        defer { held.release() }
        let session = PlaybackAudioSession(usesBackgroundActivation: true, deactivate: { true },
            asyncActivate: { _ = held.run(); return false })
        let engine = MPVPlayerRenderingEngine(audioSession: session)
        let owner = PlayerStateViewModel(videoURL: nil, audioURL: nil, title: "1153 async fixture",
            referer: "", engine: engine)
        ActivePlaybackCoordinator.shared.activate(owner)
        defer { ActivePlaybackCoordinator.shared.deactivate(owner) }
        let surface = UIView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        engine.attachSurface(surface)
        engine.debugConfigurePresentationPlaybackState(wantsPlayback: false, isMPVPaused: true)
        var states: [PlayerEnginePlaybackState] = []
        engine.onPlaybackStateChange = { states.append($0) }
        engine.play()
        try await waitUntil { held.started }
        held.release()
        try await waitUntil { held.callCount == 2 } // Original failure delivered, eligible retry entered.
        XCTAssertFalse(states.contains(.playing))
        XCTAssertNil(session.playbackPermit)
        engine.pauseForNavigation()
        held.release()
        XCTAssertEqual(states.last, .paused)
    }

    func testNoOwnerDoesNotAttemptActivationOrReportFailure() {
        var attempted = false
        let session = PlaybackAudioSession(deactivate: { true }, activate: { attempted = true; return false })
        let engine = MPVPlayerRenderingEngine(audioSession: session)
        engine.debugConfigurePresentationPlaybackState(wantsPlayback: false)
        var changed = false
        engine.onPlaybackStateChange = { _ in changed = true }
        engine.play()
        XCTAssertFalse(attempted)
        XCTAssertFalse(changed)
    }

    private func waitUntil(_ done: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !done(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(done())
    }
}
