import Foundation
import XCTest
import os
#if os(macOS)
@testable import CiliciliMac
#else
@testable import bili
#endif

private nonisolated final class FlightFixtureGate:@unchecked Sendable {
    private let lock=NSLock()
    private var opened=false
    private var continuation:CheckedContinuation<Void,Never>?
    var isWaiting:Bool{lock.withLock{continuation != nil}}
    func wait() async {
        await withCheckedContinuation{pending in
            let immediate=lock.withLock{if opened{return true};continuation=pending;return false}
            if immediate{pending.resume()}
        }
    }
    func release(){
        let pending=lock.withLock{opened=true;let old=continuation;continuation=nil;return old}
        pending?.resume()
    }
}

final class SharedPlaybackTransportFlightTests:XCTestCase {
    private struct FixtureTimeout:Error {}
    private func waitFor(_ predicate:@escaping @Sendable ()->Bool) async throws {
        for _ in 0..<300 {
            if predicate(){return}
            try await Task.sleep(for:.milliseconds(5))
        }
        throw FixtureTimeout()
    }
    func testRetainedConsumerCancelDoesNotRetireRealOwnerOrOtherConsumer() async throws {
        let gate=FlightFixtureGate();defer{gate.release()}
        let owner=Task<Int,Error>{await gate.wait();return 42}
        let flight=SharedPlaybackTransportFlight(task:owner)
        let first=Task{try await flight.retainedValue()},second=Task{try await flight.retainedValue()}
        defer{first.cancel();second.cancel()}
        try await waitFor{flight.authority.consumerCount==2 && gate.isWaiting}
        first.cancel()
        do{_=try await first.value;XCTFail("retired waiter must not receive success")}catch{XCTAssertTrue(error is CancellationError)}
        XCTAssertFalse(owner.isCancelled);XCTAssertTrue(flight.authority.permitsConsumption)
        XCTAssertEqual(flight.authority.consumerCount,1)
        gate.release();let received=try await second.value
        XCTAssertEqual(received,42);XCTAssertEqual(flight.authority.consumerCount,0)
    }
    func testLastRetainedConsumerExitDoesNotImplicitlyCancelTransport() async throws {
        let gate=FlightFixtureGate();defer{gate.release()}
        let owner=Task<Int,Error>{await gate.wait();return 7}
        let flight=SharedPlaybackTransportFlight(task:owner)
        let consumer=Task{try await flight.retainedValue()};defer{consumer.cancel()}
        try await waitFor{flight.authority.consumerCount==1 && gate.isWaiting}
        consumer.cancel()
        do{_=try await consumer.value;XCTFail("cancelled consumer unexpectedly completed")}catch{XCTAssertTrue(error is CancellationError)}
        XCTAssertEqual(flight.authority.consumerCount,0);XCTAssertFalse(owner.isCancelled)
        gate.release();let completed=try await owner.value;XCTAssertEqual(completed,7)
    }
    func testExplicitRetireFencesPublicationAndLateSuccessfulResult() async throws {
        let gate=FlightFixtureGate();defer{gate.release()}
        let owner=Task<Int,Error>{await gate.wait();return 99} // deliberately ignores cancellation
        let flight=SharedPlaybackTransportFlight(task:owner)
        let consumer=Task{try await flight.retainedValue()};defer{consumer.cancel()}
        try await waitFor{flight.authority.consumerCount==1 && gate.isWaiting}
        flight.retire()
        XCTAssertTrue(owner.isCancelled);XCTAssertFalse(flight.authority.permitsConsumption)
        var writes=0
        XCTAssertFalse(flight.authority.performPublication{writes+=1})
        gate.release()
        do{_=try await consumer.value;XCTFail("retired flight returned late result")}catch{XCTAssertTrue(error is CancellationError)}
        XCTAssertEqual(writes,0)
        do{_=try await flight.retainedValue();XCTFail("retired flight admitted a new consumer")}catch{XCTAssertTrue(error is CancellationError)}
    }
    func testNormalCompleteSealsPublicationButPreservesConsumersAndTypedServiceDenial() async throws {
        let gate=FlightFixtureGate();defer{gate.release()}
        let authority=SharedPlaybackFlightAuthority()
        let owner=Task<Int,Error>{await gate.wait();authority.complete();throw BiliAPIError.api(code:-352,message:"fixture")}
        let flight=SharedPlaybackTransportFlight(authority:authority,task:owner)
        let consumer=Task{try await flight.retainedValue()};defer{consumer.cancel()}
        try await waitFor{authority.consumerCount==1 && gate.isWaiting}
        gate.release()
        do{_=try await consumer.value;XCTFail("risk denial lost")}catch{
            guard let api=error as? BiliAPIError,case .api(code:-352,message:_)=api else{return XCTFail("risk denial reclassified")}
        }
        XCTAssertTrue(authority.permitsConsumption)
        XCTAssertFalse(authority.performPublication{XCTFail("completed owner republished")})
    }
    func testExclusiveMacCancellationRetiresTaskButDrainsItsActualCompletion() async throws {
        let gate=FlightFixtureGate();defer{gate.release()}
        let owner=Task<Int,Never>{await gate.wait();return 11}
        let flight=SharedPlaybackTransportFlight(task:owner)
        let returned=OSAllocatedUnfairLock(initialState:false)
        let consumer=Task{let value=await flight.exclusiveValue();returned.withLock{$0=true};return value}
        defer{consumer.cancel()}
        try await waitFor{flight.authority.consumerCount==1 && gate.isWaiting}
        consumer.cancel();try await waitFor{owner.isCancelled}
        XCTAssertFalse(flight.authority.permitsConsumption);XCTAssertFalse(returned.withLock{$0})
        gate.release();let drained=await consumer.value
        XCTAssertEqual(drained,11);XCTAssertTrue(returned.withLock{$0});XCTAssertEqual(flight.authority.consumerCount,0)
    }
}
