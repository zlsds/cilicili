import AVFoundation
import Foundation
import XCTest
import os

@testable import bili

@MainActor final class PlaybackAudioSessionTests: XCTestCase {
    func testDeactivationLeavesMainActorFreeAndActivationWaitsForIt() async throws {
        let held = HeldAudioDeactivation()
        defer { held.release() }
        var activationCount = 0
        var completed = false
        let session = PlaybackAudioSession(
            deactivate: { held.run() },
            activate: {
                activationCount += 1
                return true
            })
        session.deactivate { duration, succeeded in
            XCTAssertGreaterThanOrEqual(duration, 0)
            XCTAssertTrue(succeeded)
            completed = true
        }
        try await wait { held.started }
        XCTAssertFalse(held.ranOnMainThread)
        session.activate(when: { true }) { _ in }
        await Task.yield()
        XCTAssertFalse(completed)
        XCTAssertEqual(activationCount, 0)
        held.release()
        try await wait { completed && activationCount == 1 }
        XCTAssertFalse(session.isDeactivating)
    }
    func testNewPauseInvalidatesPendingPlayWithoutQueuingAnotherOldDeactivation() async throws {
        let held = HeldAudioDeactivation()
        defer { held.release() }
        var wantsPlayback = true
        var activationCount = 0
        let session = PlaybackAudioSession(
            deactivate: { held.run() },
            activate: {
                activationCount += 1
                return true
            })
        session.deactivate { _, _ in }
        try await wait { held.started }
        session.activate(when: { wantsPlayback }) { _ in XCTFail("Paused playback cannot resume") }
        wantsPlayback = false
        session.deactivate { _, _ in XCTFail("An in-flight deactivation must be coalesced") }
        held.release()
        try await wait { !session.isDeactivating }
        // Drain the pending activation task as well.
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(activationCount, 0)
        XCTAssertEqual(held.callCount, 1)
    }
    func testHandoffActivatesOnlyTheNewOwnerAfterOldDeactivationFinishes() async throws {
        let held = HeldAudioDeactivation()
        defer { held.release() }
        var owner = "old"
        var activationCount = 0
        var newOwnerReady = false
        let session = PlaybackAudioSession(
            deactivate: { held.run() },
            activate: {
                activationCount += 1
                return true
            })
        session.deactivate { _, _ in }
        try await wait { held.started }
        session.activate(when: { owner == "old" }) { _ in XCTFail("Old player cannot activate") }
        owner = "new"
        session.activate(when: { owner == "new" }) { _ in newOwnerReady = true }
        held.release()
        try await wait { newOwnerReady }
        XCTAssertEqual(activationCount, 1)
    }
    func testFailedDeactivationDoesNotLeaveActivationBlocked() async throws {
        var deactivationSucceeded: Bool?
        var activated = false
        let session = PlaybackAudioSession(deactivate: { false }, activate: { true })
        session.deactivate { _, succeeded in deactivationSucceeded = succeeded }
        session.activate(when: { true }) { succeeded in activated = succeeded }
        try await wait { activated }
        XCTAssertEqual(deactivationSucceeded, false)
        XCTAssertFalse(session.isDeactivating)
    }
    func testActiveSessionSkipsRedundantActivationUntilInvalidatedOrForced() async throws {
        var activationCount = 0
        let session = PlaybackAudioSession(
            deactivate: { true },
            activate: {
                activationCount += 1
                return true
            })
        var firstSucceeded = false
        session.activate(when: { true }) { firstSucceeded = $0 }
        XCTAssertTrue(firstSucceeded)
        XCTAssertEqual(activationCount, 1)
        var secondSucceeded = false
        session.activate(when: { true }) { secondSucceeded = $0 }
        XCTAssertTrue(secondSucceeded)
        XCTAssertEqual(activationCount, 1, "Already-active session must skip redundant activation")
        session.activate(force: true, when: { true }) { _ in }
        XCTAssertEqual(activationCount, 2, "Forced activation must re-run")
        session.invalidateActiveState()
        session.activate(when: { true }) { _ in }
        XCTAssertEqual(activationCount, 3, "Invalidated session must re-activate")
        var deactivated = false
        session.deactivate { _, _ in deactivated = true }
        try await wait { deactivated }
        session.activate(when: { true }) { _ in }
        XCTAssertEqual(activationCount, 4, "Deactivated session must re-activate")
    }
    func testBackgroundActivationLeavesMainThread() async throws {
        final class ThreadFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var _ranOnMainThread = true
            var ranOnMainThread: Bool {
                get { lock.withLock { _ranOnMainThread } }
                set { lock.withLock { _ranOnMainThread = newValue } }
            }
        }
        let flag = ThreadFlag()
        let session = PlaybackAudioSession(
            usesBackgroundActivation: true, deactivate: { true },
            asyncActivate: {
                flag.ranOnMainThread = Thread.isMainThread
                return true
            })
        var completed = false
        session.activate(when: { true }) { succeeded in
            XCTAssertTrue(succeeded)
            completed = true
        }
        try await wait { completed }
        XCTAssertFalse(flag.ranOnMainThread)
    }
    func testGraceDeactivationClearsIsActiveForPlaybackSoQuickResumeCancelsDeactivation() async throws {
        let deactivateCount = OSAllocatedUnfairLock(initialState: 0)
        let session = PlaybackAudioSession(
            deactivate: {
                deactivateCount.withLock { $0 += 1 }
                return true
            },
            activate: { true },
            deactivationGraceNanoseconds: 250_000_000)
        var activated = false
        session.activate(when: { true }) { activated = $0 }
        XCTAssertTrue(activated)
        XCTAssertTrue(session.isActiveForPlayback)

        session.deactivate(immediate: false) { _, _ in }
        // While grace deactivation is pending, isActiveForPlayback must be false so
        // configureAudioSession() calls activate() and cancels the queued deactivation.
        XCTAssertFalse(session.isActiveForPlayback)

        var resumed = false
        session.activate(when: { true }) { resumed = $0 }
        XCTAssertTrue(resumed)
        XCTAssertTrue(session.isActiveForPlayback)

        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(deactivateCount.withLock { $0 }, 0)
        XCTAssertTrue(session.isActiveForPlayback)
    }

    func testBenignHeadsetRouteChangesDoNotInvalidateSession() {
        for reason in [AVAudioSession.RouteChangeReason.newDeviceAvailable,.categoryChange,.routeConfigurationChange] {
            XCTAssertNil(PlaybackAudioSessionEventDecoder.decodeRouteChange(userInfo:[
                AVAudioSessionRouteChangeReasonKey:NSNumber(value:reason.rawValue)
            ]))
        }
        XCTAssertEqual(PlaybackAudioSessionEventDecoder.decodeRouteChange(userInfo:[
            AVAudioSessionRouteChangeReasonKey:NSNumber(value:AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue)
        ]),.outputLost)
    }

    #if DEBUG
    func testAppInactiveDuringOwnedDeactivationDoesNotInvalidateQueuedCurrentPlay() async throws {
        let held = HeldAudioDeactivation()
        defer { held.release() }
        var count = 0
        var outcome: PlaybackAudioActivationOutcome?
        let session = PlaybackAudioSession(deactivate: { held.run() }, activate: { count += 1; return true })
        session.deactivate { _,_ in }
        try await wait { held.started }
        let admittedEpoch = session.activationEpoch
        session.activateDetailed(when: { true }) { outcome = $0 }
        session.debugHandleSessionSignalForTest(.appInactive)
        XCTAssertEqual(session.activationEpoch, admittedEpoch)
        held.release()
        try await wait { outcome != nil }
        XCTAssertEqual(outcome, .active)
        XCTAssertEqual(count, 1)
        XCTAssertTrue(session.isActiveForPlayback)
    }

    func testTrueInterruptionOrOutputLossDuringOwnedDeactivationNeverPermitsRetry() async throws {
        for (signal, reason) in [(PlaybackAudioSessionSignal.systemInterruption, PlaybackAudioActivationInvalidation.systemInterruption),
            (.outputLost,.outputLost), (.unknownInactive,.unknownInactive)] {
            let held = HeldAudioDeactivation()
            defer { held.release() }
            var count = 0
            var outcome: PlaybackAudioActivationOutcome?
            let session = PlaybackAudioSession(deactivate: { held.run() }, activate: { count += 1; return true })
            session.deactivate { _,_ in }
            try await wait { held.started }
            let epoch = session.activationEpoch
            session.activateDetailed(when: { true }) { outcome = $0 }
            session.debugHandleSessionSignalForTest(signal)
            session.debugHandleSessionSignalForTest(.appInactive)
            held.release()
            try await wait { outcome != nil }
            XCTAssertEqual(outcome, .staleExternal(reason))
            XCTAssertFalse(outcome?.allowsSingleRetry(mayRetry:true,originalEpoch:epoch,currentEpoch:session.activationEpoch) == true)
            XCTAssertEqual(count, 0)
            XCTAssertFalse(session.isActiveForPlayback)
        }
    }

    func testLateUnownedAppInactiveRemainsUnsafeAndExplicitPauseWins() async throws {
        let held = HeldAudioDeactivation()
        defer { held.release() }
        var intent = true
        var outcome: PlaybackAudioActivationOutcome?
        let session = PlaybackAudioSession(usesBackgroundActivation:true,deactivate:{ true },asyncActivate:{ held.run() })
        session.activateDetailed(when:{ intent }) { outcome = $0 }
        try await wait { held.started }
        let epoch = session.activationEpoch
        session.debugHandleSessionSignalForTest(.appInactive)
        held.release()
        try await wait { outcome != nil }
        XCTAssertEqual(outcome, .staleExternal(.unownedAppInactive))
        XCTAssertFalse(outcome?.allowsSingleRetry(mayRetry:true,originalEpoch:epoch,currentEpoch:session.activationEpoch) == true)
        XCTAssertFalse(session.isActiveForPlayback)

        let second = HeldAudioDeactivation()
        defer { second.release() }
        let other = PlaybackAudioSession(usesBackgroundActivation:true,deactivate:{ true },asyncActivate:{ second.run() })
        intent = true
        other.activateDetailed(when:{ intent }) { _ in XCTFail("Explicitly paused owner cannot commit or retry") }
        try await wait { second.started }
        intent = false
        second.release()
        var newOwnerOutcome: PlaybackAudioActivationOutcome?
        other.activateDetailed(when:{ true }) { newOwnerOutcome = $0 }
        second.release()
        try await wait { newOwnerOutcome != nil }
        XCTAssertEqual(newOwnerOutcome, .active)
        XCTAssertEqual(second.callCount, 2)
    }

    func testOnlyOwnedEpochCancellationAllowsBoundedRetry() async throws {
        let held = HeldAudioDeactivation()
        defer { held.release() }
        var outcome: PlaybackAudioActivationOutcome?
        let session = PlaybackAudioSession(usesBackgroundActivation:true,deactivate:{ true },asyncActivate:{ held.run() })
        let epoch = session.activationEpoch
        session.activateDetailed(when:{ true }) { outcome = $0 }
        try await wait { held.started }
        session.deactivate { _,_ in }
        held.release()
        try await wait { outcome != nil }
        XCTAssertEqual(outcome, .staleOwnedDeactivation)
        XCTAssertTrue(outcome?.allowsSingleRetry(mayRetry:true,originalEpoch:epoch,currentEpoch:session.activationEpoch) == true)
        XCTAssertFalse(outcome?.allowsSingleRetry(mayRetry:false,originalEpoch:epoch,currentEpoch:session.activationEpoch) == true)
        XCTAssertFalse(PlaybackAudioActivationOutcome.systemFailure.allowsSingleRetry(mayRetry:true,originalEpoch:epoch,currentEpoch:session.activationEpoch))
        XCTAssertFalse(session.isActiveForPlayback)
    }

    func testPrewarmDuringGraceDeactivationCancelsDeactivationAndReusesActiveSession() async throws {
        var activateCount = 0
        var deactivateCount = 0
        let session = PlaybackAudioSession(
            usesBackgroundActivation: true,
            deactivate: {
                deactivateCount += 1
                return true
            },
            asyncActivate: {
                activateCount += 1
                return true
            },
            deactivationGraceNanoseconds: 400_000_000
        )
        var initialActivated = false
        session.activate(when: { true }) { initialActivated = $0 }
        try await wait { initialActivated }
        XCTAssertTrue(session.isActiveForPlayback)
        XCTAssertEqual(activateCount, 1)

        // Start 400ms grace deactivation; isActiveForPlayback becomes false while grace task is pending.
        session.deactivate(immediate: false) { _, _ in }
        XCTAssertFalse(session.isActiveForPlayback)
        XCTAssertFalse(session.isDeactivating)

        // Calling prewarmIfNeeded during the grace window must immediately cancel deactivation and reuse session.
        session.prewarmIfNeeded(when: { true })
        try await wait { session.isActiveForPlayback }
        XCTAssertTrue(session.isActiveForPlayback)
        XCTAssertEqual(deactivateCount, 0)
        XCTAssertEqual(activateCount, 1, "Grace reuse must avoid redundant system activation")
    }

    func testPrewarmDuringInFlightDeactivationQueuesActivationAndRespectsStaleOwner() async throws {
        let heldDeactivation = HeldAudioDeactivation()
        defer { heldDeactivation.release() }
        let activateCount = OSAllocatedUnfairLock(initialState: 0)
        let session = PlaybackAudioSession(
            usesBackgroundActivation: true,
            deactivate: { heldDeactivation.run() },
            asyncActivate: {
                activateCount.withLock { $0 += 1 }
                return true
            },
            deactivationGraceNanoseconds: 0
        )
        session.deactivate(immediate: true) { _, _ in }
        try await wait { heldDeactivation.started }
        XCTAssertTrue(session.isDeactivating)

        // Prewarm while deactivation is in-flight queues reactivation after deactivation drains.
        session.prewarmIfNeeded(when: { true })
        heldDeactivation.release()
        try await wait { session.isActiveForPlayback }
        XCTAssertTrue(session.isActiveForPlayback)
        XCTAssertEqual(activateCount.withLock { $0 }, 1)

        // Now verify stale owner (isCurrent() == false) never mis-activates after deactivation drains.
        let heldSecond = HeldAudioDeactivation()
        defer { heldSecond.release() }
        let staleCount = OSAllocatedUnfairLock(initialState: 0)
        let staleSession = PlaybackAudioSession(
            usesBackgroundActivation: true,
            deactivate: { heldSecond.run() },
            asyncActivate: {
                staleCount.withLock { $0 += 1 }
                return true
            },
            deactivationGraceNanoseconds: 0
        )
        staleSession.deactivate(immediate: true) { _, _ in }
        try await wait { heldSecond.started }
        var stillCurrent = true
        staleSession.prewarmIfNeeded(when: { stillCurrent })
        stillCurrent = false
        heldSecond.release()
        try await wait { !staleSession.isDeactivating }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertFalse(staleSession.isActiveForPlayback)
        XCTAssertEqual(staleCount.withLock { $0 }, 0)
    }
    #endif

    private func wait(_ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(3)
        while !predicate(), Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(predicate(), "Audio-session operation did not complete")
    }
}

/// Only the worker waits; tests can keep issuing main-actor pause/play commands.
final class HeldAudioDeactivation: @unchecked Sendable {
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private var calls = 0
    private var onMain = false
    var callCount: Int { lock.withLock { calls } }
    var started: Bool { callCount > 0 }
    var ranOnMainThread: Bool { lock.withLock { onMain } }
    func run() -> Bool {
        lock.withLock {
            calls += 1
            onMain = Thread.isMainThread
        }
        return gate.wait(timeout: .now() + 5) == .success
    }
    func release() { gate.signal() }
}
