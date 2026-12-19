import XCTest

@testable import bili

final class MPVTemporaryRateEdgeTraceTests: XCTestCase {
    func testRestorationEventCorrelatesQueueAndSetterWithMonotonicTimes() {
        let edge = MPVTemporaryRateEdgeTrace(fromRate: 2, toRate: 1, enqueueTime: 10, cachePausedAtEnqueue: false)

        XCTAssertEqual(edge.message(setBeganAt: 10.05, setReturnedAt: 10.053, status: 0),
            "event=mpvTemporaryRateEdge fromRate=2.0 toRate=1.0 enqueueMonoMs=10000.000 "
            + "setBeginMonoMs=10050.000 setReturnMonoMs=10053.000 setStatus=0 cachePausedAtEnqueue=false")
    }

    func testFailedSetterRetainsItsStatusAndOnlyIncludesSafeFields() {
        let edge = MPVTemporaryRateEdgeTrace(fromRate: 1, toRate: 2, enqueueTime: 8, cachePausedAtEnqueue: true)

        XCTAssertEqual(edge.message(setBeganAt: 8.002, setReturnedAt: 8.004, status: -9),
            "event=mpvTemporaryRateEdge fromRate=1.0 toRate=2.0 enqueueMonoMs=8000.000 "
            + "setBeginMonoMs=8002.000 setReturnMonoMs=8004.000 setStatus=-9 cachePausedAtEnqueue=true")
    }
}
