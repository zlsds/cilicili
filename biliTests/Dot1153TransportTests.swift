import Foundation
import QuartzCore
import XCTest
import os
@testable import bili

nonisolated private final class Dot1153Parked: HLSRemoteRangeTransport, HLSRemoteRangeTransportStream, @unchecked Sendable {
    let url = URL(string: "https://upos-sz-mirrorcos.bilivideo.com/fixture.m4s")!
    let body = AsyncThrowingStream<Data, Error>.makeStream()
    let enteredBody = XCTestExpectation(description: "validated headers; waiting for first byte")
    let cancels = OSAllocatedUnfairLock(initialState: 0)
    let etag: String
    init(etag: String = "\"fixture\"") { self.etag = etag }
    func start(request: URLRequest) -> any HLSRemoteRangeTransportStream { self }
    func startParked(request: URLRequest, maximumBytes: Int) -> (any HLSRemoteRangeTransportStream)? { self }
    var observedNoRedirects: Bool? { true }
    func response() async throws -> URLResponse {
        HTTPURLResponse(url: url, statusCode: 206, httpVersion: "HTTP/1.1", headerFields: [
            "Content-Range": "bytes 0-3/4", "Content-Length": "4", "ETag": etag])!
    }
    var chunks: AsyncThrowingStream<Data, Error> {
        enteredBody.fulfill()
        return body.stream
    }
    func cancel() {
        cancels.withLock { $0 += 1 }
        body.continuation.finish(throwing: CancellationError())
    }
    func prepare(_ gate: MPVOpenRangeHedgeGate) async -> MPVVideoOpenRangeHandoff? {
        let auth = MPVVideoOpenRangeHandoff.Authorization(networkGeneration: NetworkPathSnapshot.shared.networkGeneration,
            reusableUntil: .distantFuture, isCurrent: { true })
        return await MPVVideoOpenRangeHandoff.prepare(url: url, headers: [:], base: self, authorization: auth,
            deadlineAt: CACurrentMediaTime() + 5, hedgeGate: gate)
    }
}

final class Dot1153TransportTests: XCTestCase {
    func testLazySwapAndDelayedOrStaleNotificationsOnlyRetireOlderTasksOnce() async throws {
        let epoch = OSAllocatedUnfairLock(initialState: UInt64(7))
        let pool = MPVRelaySharedSessionPool(networkGeneration: { epoch.withLock { $0 } })
        let calls = OSAllocatedUnfairLock(initialState: [ObjectIdentifier: [Bool]]())
        let onComplete: @Sendable (URLSessionTask, Bool) -> Void = { task, success in
            calls.withLock { $0[ObjectIdentifier(task), default: []].append(success) }
        }
        let request = URLRequest(url: URL(string: "https://example.invalid/never-resumed")!)
        let old = pool.createTask(request: request, onComplete: onComplete)
        epoch.withLock { $0 = 8 }
        let fresh = pool.createTask(request: request, onComplete: onComplete) // lazy swap before the notification
        defer { fresh.task.cancel(); old.task.cancel() }
        pool.invalidateForNetworkTransition()
        epoch.withLock { $0 = 7 } // models an earlier caller arriving after a newer rotation
        pool.invalidateForNetworkTransition()
        XCTAssertNil(pool.observedNoRedirects(task: old.task))
        XCTAssertEqual(pool.observedNoRedirects(task: fresh.task), true)
        XCTAssertEqual(calls.withLock { $0[ObjectIdentifier(old.task)] }, [false])
        XCTAssertNil(calls.withLock { $0[ObjectIdentifier(fresh.task)] })
        guard pool.observedNoRedirects(task: old.task) == nil else { return }
        do {
            _ = try await old.handler.response()
            XCTFail("retired handler yielded a response")
        } catch { XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost) }
        // Late delegate completion cannot double-notify the previous owner.
        pool.urlSession(.shared, task: old.task, didCompleteWithError: URLError(.cancelled))
        XCTAssertEqual(calls.withLock { $0[ObjectIdentifier(old.task)] }, [false])
        let reply = HTTPURLResponse(url: request.url!, statusCode: 206, httpVersion: nil, headerFields: nil)!
        pool.urlSession(.shared, dataTask: fresh.task, didReceive: reply) { _ in }
        pool.urlSession(.shared, task: fresh.task, didCompleteWithError: nil)
        let accepted = try await fresh.handler.response()
        XCTAssertEqual((accepted as? HTTPURLResponse)?.statusCode, 206)
        XCTAssertEqual(calls.withLock { $0[ObjectIdentifier(fresh.task)] }, [true])
    }

    func testStrict206WithoutBodyStillAdmitsExactlyOneBackup() async {
        let gate = MPVOpenRangeHedgeGate(), stream = Dot1153Parked()
        let primary = Task { await stream.prepare(gate) }
        await fulfillment(of: [stream.enteredBody], timeout: 2)
        let first = await gate.waitForBackupWithReason(after: {}).shouldStartBackup // controlled 150 ms timer event
        let second = await gate.waitForBackupWithReason(after: {}).shouldStartBackup
        XCTAssertTrue(first)
        XCTAssertFalse(second)
        primary.cancel()
        let result = await primary.value
        XCTAssertNil(result)
        XCTAssertEqual(stream.cancels.withLock { $0 }, 1)
    }

    func testValidatedBodySuppressesUnnecessaryBackup() async throws {
        let gate = MPVOpenRangeHedgeGate(), stream = Dot1153Parked()
        stream.body.continuation.yield(Data([1, 2]))
        let result = await stream.prepare(gate)
        let lease = try XCTUnwrap(result)
        let start = await gate.waitForBackupWithReason(after: {}).shouldStartBackup
        XCTAssertFalse(start)
        lease.cancelUnused()
        XCTAssertEqual(stream.cancels.withLock { $0 }, 1)
    }

    func testDefinitiveFailureDoesNotWaitForHedgeTimer() async {
        let gate = MPVOpenRangeHedgeGate(), stream = Dot1153Parked(etag: "W/\"weak\"")
        let timerStarted = XCTestExpectation(description: "backup waiter installed")
        let timerReturned = OSAllocatedUnfairLock(initialState: false)
        let backup = Task { await gate.waitForBackupWithReason {
            timerStarted.fulfill()
            try await Task.sleep(for: .seconds(2))
            timerReturned.withLock { $0 = true }
        }.shouldStartBackup }
        await fulfillment(of: [timerStarted], timeout: 1)
        let result = await stream.prepare(gate)
        XCTAssertNil(result)
        let start = await backup.value
        XCTAssertTrue(start)
        XCTAssertFalse(timerReturned.withLock { $0 })
        let again = await gate.waitForBackupWithReason(after: {}).shouldStartBackup
        XCTAssertFalse(again)
    }

    func testCancellingWaiterDoesNotStartBackup() async {
        let gate = MPVOpenRangeHedgeGate()
        let installed = XCTestExpectation(description: "backup waiter installed")
        let waiter = Task { await gate.waitForBackupWithReason {
            installed.fulfill()
            try await Task.sleep(for: .seconds(2))
        }.shouldStartBackup }
        await fulfillment(of: [installed], timeout: 1)
        waiter.cancel()
        gate.primaryAttemptEnded()
        let start = await waiter.value
        XCTAssertFalse(start)
    }
}
