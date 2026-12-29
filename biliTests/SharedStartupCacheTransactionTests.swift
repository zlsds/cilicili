import Foundation
import XCTest
#if os(macOS)
@testable import CiliciliMac
#else
@testable import bili
#endif

/// The exact same tests execute in the actual Mac and iOS modules.
final class SharedStartupCacheTransactionTests: XCTestCase {
    private typealias Broker = SharedStartupRequestBroker<String, Int, Int, Never, Void>
    private let t = Date(timeIntervalSince1970: 1_000)

    func testPendingPublicationAndBothOpenAdaptersPreserveExactReceipt() throws {
        var mobile = Broker(), desktop = Broker()
        let owner = UUID(), expiry = t.addingTimeInterval(600)
        let entry = Broker.Ready(ownerID: owner, value: 80, date: t, expiresAt: expiry, retentionClass: .unopenedPrediction)
        mobile.start(key: "quality", owner: owner, task: Task { 80 }, demand: false, beganAt: t)
        let replacement = UUID()
        mobile.start(key: "quality", owner: replacement, task: Task { 80 }, demand: true, beganAt: t)
        XCTAssertFalse(mobile.publish(entry, for: "quality", owner: owner, now: t, aliases: ["base"]))
        XCTAssertNil(mobile.ready(for: "base"))
        XCTAssertEqual(mobile.pending(for: "quality")?.ownerID, replacement)
        mobile.start(key: "quality", owner: owner, task: Task { 80 }, demand: false, beganAt: t)
        XCTAssertTrue(mobile.publish(entry, for: "quality", owner: owner, now: t, aliases: ["base", "quality"]))
        XCTAssertNil(mobile.pending(for: "quality"))
        let receipt = try XCTUnwrap(mobile.ready(for: "quality")?.receipt(key: "quality"))
        XCTAssertEqual(mobile.ready(for: "base")?.ownerID, owner)
        XCTAssertTrue(mobile.markReadyOpened(receipt, now: t.addingTimeInterval(5), aliasMatches: { ["quality", "base"].contains($0) }))
        for key in ["quality", "base"] {
            let opened = try XCTUnwrap(mobile.ready(for: key))
            XCTAssertEqual(opened.date, t)
            XCTAssertEqual(opened.expiresAt, expiry)
            XCTAssertEqual(opened.retentionClass, .openedStartup)
            XCTAssertEqual(opened.ownerID, owner)
        }
        XCTAssertNotNil(mobile.reopenReady(receipt, now: t.addingTimeInterval(6)))
        // Mac consumes its package, then commits the same immutable response.
        desktop.start(key: "default", owner: owner, task: Task { 80 }, demand: false, beganAt: t)
        XCTAssertTrue(desktop.publish(entry, for: "default", owner: owner, now: t))
        guard case .ready(let claimed) = desktop.claim("default", now: t.addingTimeInterval(5)) else { return XCTFail("real ready claim") }
        XCTAssertNil(desktop.ready(for: "default"))
        XCTAssertTrue(desktop.commitOpened(claimed, for: ["default"], now: t.addingTimeInterval(5)))
        let reopened = try XCTUnwrap(desktop.reopenReady(claimed.receipt(key: "default"), now: t.addingTimeInterval(6)))
        XCTAssertEqual(reopened.date, t); XCTAssertEqual(reopened.expiresAt, expiry)
        XCTAssertEqual(reopened.retentionClass, .openedStartup)
    }

    func testSupersededPreAssignmentBorrowDoesNotRemoveCommittedOpenedReady() throws {
        var broker=Broker()
        let owner=UUID(),expiry=t.addingTimeInterval(600),order=SharedStartupCacheWriteOrder.next()
        let original=Broker.Ready(ownerID:owner,value:80,date:t,expiresAt:expiry,
            retentionClass:.openedStartup,openedAt:t,admissionOrder:order)
        XCTAssertTrue(broker.commitOpened(original,for:["default"],now:t))
        let speculativeOwner=UUID()
        broker.start(key:"default",owner:speculativeOwner,task:Task{64},demand:false,beganAt:t)
        // Old pending route receives this actual immutable package, then is
        // superseded without UI assignment/commit. No pending owner remains;
        // the already committed response stays unchanged for the next demand.
        guard case .ready(let old)=broker.claim("default",now:t.addingTimeInterval(1))
        else{return XCTFail("opened ready should be admitted")}
        XCTAssertNil(broker.pending(for:"default"))
        XCTAssertFalse(broker.owns("default",owner:speculativeOwner))
        guard case .ready(let next)=broker.claimMatchingReadyPart("default",now:t.addingTimeInterval(2),matches:{$0==80})
        else{return XCTFail("next owner must borrow the same ready package")}
        XCTAssertEqual(next.ownerID,old.ownerID)
        XCTAssertEqual(next.admissionOrder,order)
        XCTAssertEqual(next.date,t);XCTAssertEqual(next.expiresAt,expiry);XCTAssertEqual(next.openedAt,t)
        guard case .miss=broker.claimMatchingReadyPart("default",now:t.addingTimeInterval(2),matches:{$0==112})
        else{return XCTFail("wrong part must not borrow")}
        XCTAssertEqual(broker.ready(for:"default")?.ownerID,owner)
        XCTAssertTrue(broker.commitOpened(next,for:["default"],now:t.addingTimeInterval(3)))
        XCTAssertEqual(broker.ready(for:"default")?.date,t)
        XCTAssertEqual(broker.ready(for:"default")?.expiresAt,expiry)
        XCTAssertEqual(broker.ready(for:"default")?.openedAt,t.addingTimeInterval(3))
        guard case .miss=broker.claim("default",now:expiry)
        else{return XCTFail("borrow cannot extend original signed expiry")}
        XCTAssertNil(broker.ready(for:"default"))
    }

    private actor CompletionGate {
        private var result: Int?
        private var waiter: CheckedContinuation<Int, Never>?
        func wait() async -> Int {
            if let result { return result }
            return await withCheckedContinuation { waiter = $0 }
        }
        func release(_ value: Int) {
            result = value; waiter?.resume(returning: value); waiter = nil
        }
    }

    func testLaterAdmittedQualityCompletingFirstKeepsBaseAndOlderExactSurvives() async throws {
        var broker = Broker()
        let firstGate = CompletionGate(), secondGate = CompletionGate()
        let olderOwner = UUID(), newerOwner = UUID(), expiry = t.addingTimeInterval(600)
        let first = Task { await firstGate.wait() }, second = Task { await secondGate.wait() }
        broker.start(key: "q80", owner: olderOwner, task: first, demand: false, beganAt: t)
        broker.start(key: "q112", owner: newerOwner, task: second, demand: false, beganAt: t)
        let earlierOrder = try XCTUnwrap(broker.pending(for: "q80")?.admissionOrder)
        let laterOrder = try XCTUnwrap(broker.pending(for: "q112")?.admissionOrder)
        XCTAssertLessThan(earlierOrder, laterOrder)
        // Real pending owners complete in the reverse order from their admissions.
        await secondGate.release(112)
        let newer = Broker.Ready(ownerID: newerOwner, value: await second.value, date: t.addingTimeInterval(2), expiresAt: expiry)
        XCTAssertTrue(broker.publish(newer, for: "q112", owner: newerOwner, now: t.addingTimeInterval(2), aliases: ["base"]))
        await firstGate.release(80)
        let older = Broker.Ready(ownerID: olderOwner, value: await first.value, date: t.addingTimeInterval(3), expiresAt: expiry)
        XCTAssertTrue(broker.publish(older, for: "q80", owner: olderOwner, now: t.addingTimeInterval(3), aliases: ["base"]))
        XCTAssertNil(broker.pending(for: "q80")); XCTAssertNil(broker.pending(for: "q112"))
        XCTAssertEqual(broker.ready(for: "base")?.ownerID, newerOwner)
        XCTAssertEqual(broker.ready(for: "base")?.admissionOrder, laterOrder)
        let oldExact = try XCTUnwrap(broker.ready(for: "q80"))
        XCTAssertEqual(oldExact.admissionOrder, earlierOrder)
        XCTAssertEqual(oldExact.value, 80)
        XCTAssertEqual(broker.ready(for: "q112")?.value, 112)
        XCTAssertFalse(broker.commitOpened(oldExact, for: ["base"], now: t.addingTimeInterval(4)))
        let renewed = Broker.Ready(ownerID: newerOwner, value: 112, date: newer.date, expiresAt: expiry.addingTimeInterval(1), admissionOrder: laterOrder)
        XCTAssertFalse(broker.storeFreshReady(renewed, for: ["brand-new-alias"], now: t.addingTimeInterval(4)))
        XCTAssertNil(broker.ready(for: "brand-new-alias"))
        XCTAssertEqual(broker.ready(for: "base")?.expiresAt, expiry)
    }

    func testDetachedPendingCommitAndDelayedForegroundPublicationCannotOverwriteNewerOwner() throws {
        var broker = Broker()
        let detachedOwner = UUID(), newerOwner = UUID(), expiry = t.addingTimeInterval(600)
        broker.start(key: "same", owner: detachedOwner, task: Task { 80 }, demand: false, beganAt: t)
        guard case .pending(let claimed) = broker.claim("same", now: t) else { return XCTFail("pending claim") }
        let foregroundOrder = SharedStartupCacheWriteOrder.next()
        broker.start(key: "same", owner: newerOwner, task: Task { 112 }, demand: false, beganAt: t)
        let newer = Broker.Ready(ownerID: newerOwner, value: 112, date: t.addingTimeInterval(1), expiresAt: expiry)
        XCTAssertTrue(broker.publish(newer, for: "same", owner: newerOwner, now: t.addingTimeInterval(1)))
        let detached = Broker.Ready(ownerID: detachedOwner, value: 80, date: t.addingTimeInterval(2), expiresAt: expiry, admissionOrder: claimed.admissionOrder)
        XCTAssertFalse(broker.commitOpened(detached, for: ["same"], now: t.addingTimeInterval(2)))
        let foreground = Broker.Ready(value: 80, date: t.addingTimeInterval(3), expiresAt: expiry, admissionOrder: foregroundOrder)
        XCTAssertFalse(broker.commitOpened(foreground, for: ["same"], now: t.addingTimeInterval(3)))
        XCTAssertEqual(broker.ready(for: "same")?.ownerID, newerOwner)
        let latest = Broker.Ready(value: 116, date: t.addingTimeInterval(4), expiresAt: expiry, admissionOrder: SharedStartupCacheWriteOrder.next())
        XCTAssertTrue(broker.commitOpened(latest, for: ["same"], now: t.addingTimeInterval(4)))
        XCTAssertEqual(broker.ready(for: "same")?.value, 116)
    }

    func testScopeRetirementRejectsLatePendingPublicationAndPreservesNewOrder() {
        var broker = Broker()
        let priorOwner = UUID(), currentOwner = UUID(), expiry = t.addingTimeInterval(600)
        broker.start(key: "q", owner: priorOwner, task: Task { 80 }, demand: false, beganAt: t)
        broker.cancelAllPending(); broker.clearReady()
        broker.start(key: "q", owner: currentOwner, task: Task { 112 }, demand: true, beganAt: t)
        let older = Broker.Ready(ownerID: priorOwner, value: 80, date: t.addingTimeInterval(2), expiresAt: expiry)
        XCTAssertFalse(broker.publish(older, for: "q", owner: priorOwner, now: t.addingTimeInterval(2), aliases: ["base"]))
        XCTAssertEqual(broker.pending(for: "q")?.ownerID, currentOwner)
        XCTAssertNil(broker.ready(for: "base"))
        let current = Broker.Ready(ownerID: currentOwner, value: 112, date: t.addingTimeInterval(3), expiresAt: expiry)
        XCTAssertTrue(broker.publish(current, for: "q", owner: currentOwner, now: t.addingTimeInterval(3), aliases: ["base"]))
        XCTAssertEqual(broker.ready(for: "base")?.ownerID, currentOwner)
    }

    func testCommonFreshnessExpiryAndOtherBudget() {
        var broker = Broker()
        let prediction = Broker.Ready(value: 80, date: t, expiresAt: t.addingTimeInterval(600), retentionClass: .unopenedPrediction)
        XCTAssertTrue(broker.storeFreshReady(prediction, for: ["prediction"], now: t))
        XCTAssertNotNil(broker.freshReady(for: "prediction", now: t.addingTimeInterval(90)))
        XCTAssertNil(broker.freshReady(for: "prediction", now: t.addingTimeInterval(90.01)))
        XCTAssertNil(broker.reopenReady(prediction.receipt(key: "prediction"), now: t.addingTimeInterval(91)))
        XCTAssertFalse(broker.commitOpened(prediction, for: ["prediction"], now: t.addingTimeInterval(91)))
        let other = Broker.Ready(value: 80, date: t, expiresAt: t.addingTimeInterval(600))
        XCTAssertTrue(broker.storeFreshReady(other, for: ["other"], now: t, otherTTL: 720))
        XCTAssertNotNil(broker.freshReady(for: "other", now: t.addingTimeInterval(91), otherTTL: 720))
        XCTAssertNil(broker.freshReady(for: "other", now: t.addingTimeInterval(91), otherTTL: 90))
        XCTAssertNil(broker.freshReady(for: "other", now: t.addingTimeInterval(585), otherTTL: 720))
        XCTAssertNil(broker.freshReady(for: "other", now: t.addingTimeInterval(-1), otherTTL: 720))
        XCTAssertFalse(broker.markReadyOpened(other.receipt(key: "other"), now: t.addingTimeInterval(91), aliasMatches: { _ in true }))
    }

    func testSharedForegroundDeadlineCompletedNilIsNotTimeout() async throws {
        let task = Task<Int?, Never> { nil }
        let completion = try await PendingTaskDeadline.result(of: task, within: 1_000_000_000)
        guard case .some(.success(let payload)) = completion else { return XCTFail("completed nil was mistaken for timeout") }
        XCTAssertNil(payload)
    }
    func testSharedForegroundDeadlineTimeoutDoesNotCancelForeignTask() async throws {
        let gate = CompletionGate()
        let task = Task<Int, Never> { await gate.wait() }
        let start = Date()
        let completion = try await PendingTaskDeadline.result(of: task, within: 20_000_000)
        XCTAssertNil(completion)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.8)
        XCTAssertFalse(task.isCancelled)
        await gate.release(112)
        let retained = try await PendingTaskDeadline.result(of: task, within: 1_000_000_000)
        XCTAssertEqual(retained?.get(),112)
    }
    func testSharedForegroundDeadlineConsumerCancellationPreservesForeignTask() async throws {
        let gate = CompletionGate()
        let task = Task<Int, Never> { await gate.wait() }
        let consumer = Task { try await PendingTaskDeadline.result(of:task,within:1_000_000_000) }
        consumer.cancel()
        do {
            _ = try await consumer.value
            XCTFail("consumer cancellation must not be reported as deadline")
        } catch is CancellationError {}
        XCTAssertFalse(task.isCancelled)
        await gate.release(80)
        let retained = await task.value
        XCTAssertEqual(retained,80)
    }
    func testSharedForegroundDeadlineTraceMissingIntervalsDoNotBecomeZero() {
        var timing = SharedForegroundPlayURLTiming(startedAt:1.0)
        timing.scopeBegin=1.1;timing.scopeEnd=1.2
        timing.requestBegin=1.3;timing.requestAdmitted=1.31;timing.resultAt=1.5
        let fields=timing.fields(readyAt:1.6)
        XCTAssertTrue(fields.contains("scopeMs=100.0"))
        XCTAssertTrue(fields.contains("pendingMs=unknown"))
        XCTAssertTrue(fields.contains("requestAdmissionMs=10.0"))
        XCTAssertTrue(fields.contains("requestMs=200.0"))
        XCTAssertTrue(fields.contains("resultToReadyMs=100.0"))
    }

    func testCommitCannotPromoteUnrelatedAliasAndClaimWrongPartLeavesOwner() {
        var broker = Broker()
        let entry = Broker.Ready(value: 80, date: t, expiresAt: t.addingTimeInterval(600))
        XCTAssertTrue(broker.storeFreshReady(entry, for: ["base", "different-scope"], now: t))
        XCTAssertFalse(broker.markReadyOpened(entry.receipt(key: "base"), now: t, aliasMatches: { $0 == "base" }))
        XCTAssertEqual(broker.ready(for: "base")?.retentionClass, .other)
        guard case .miss = broker.claimMatchingReadyPart("base", now: t, matches: { $0 == 112 }) else { return XCTFail("wrong part must not claim") }
        XCTAssertEqual(broker.ready(for: "base")?.ownerID, entry.ownerID)
    }
}
