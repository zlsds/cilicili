import Foundation
import XCTest
#if os(macOS)
@testable import CiliciliMac
#else
@testable import bili
#endif

final class LiveHLSSteadyBufferPolicyTests:XCTestCase {
    private func env(_ network:PlaybackEnvironment.NetworkClass = .wifi,
                     lowPower:Bool=false,thermal:Bool=false,lowData:Bool=false)->PlaybackEnvironment {
        .init(networkClass:network,isLowPowerModeEnabled:lowPower,isThermallyConstrained:thermal,
            thermalPressure:thermal ? .elevated:.nominal,isLowDataModeEnabled:lowData)
    }
    private func target(_ e: PlaybackEnvironment, live: Bool = true, firstFrame: Bool = true,
                        itemReady: Bool = true, startup: Bool = false, standby: Bool = false,
                        base: Double? = nil, span: Double? = nil) -> Double {
        LiveHLSSteadyBufferPolicy.target(base: base ?? e.preferredForwardBufferDuration,
            isLiveHLS: live, hasPresentedFirstFrame: firstFrame, isCurrentItemReady: itemReady,
            isStartupFastStartActive: startup, isStandbyPrewarm: standby,
            environment: e, seekableWindowSpan: span)
    }
    func testOnlyHealthyWifiLiveSteadyRaisesTarget() {
        let e=env()
        XCTAssertEqual(e.startupForwardBufferDuration,0.06,accuracy:0.001)
        XCTAssertEqual(target(e),3)
        XCTAssertEqual(target(e,live:false),1.15,accuracy:0.001)
        XCTAssertEqual(target(e,firstFrame:false),1.15,accuracy:0.001)
        XCTAssertEqual(target(e,startup:true,base:e.startupForwardBufferDuration),0.06,accuracy:0.001)
        XCTAssertEqual(target(e,base:1.35),3)
    }
    func testCellularUnknownConstrainedAndResourceLimitsUnchanged() {
        for e in [env(.cellular),env(.unknown),env(.constrained),env(lowPower:true),env(thermal:true),env(lowData:true)] {
            XCTAssertEqual(target(e),e.preferredForwardBufferDuration,accuracy:0.001)
            XCTAssertEqual(target(e,base:e.separatedTrackForwardBufferDuration),e.separatedTrackForwardBufferDuration,accuracy:0.001)
        }
    }
    func testWindowClampsOnlyIncreaseAndNeverLowersExistingTarget() {
        let e=env()
        XCTAssertEqual(target(e,span:2.2),2.2,accuracy:0.001)
        XCTAssertEqual(target(e,span:0.5),1.15,accuracy:0.001)
        XCTAssertEqual(target(e,base:4,span:2.2),4)
        for span in [Double.nan,Double.infinity,0,-1] {XCTAssertEqual(target(e,span:span),3)}
        XCTAssertEqual(target(e,span:6),3)
    }
    func testLiveEdgeNearCurrentIsNotZeroWindowAndUnknownIsNotCap() {
        typealias P=LiveHLSSteadyBufferPolicy
        XCTAssertEqual(P.trustworthyWindowSpan(start:7,end:9,current:9),2)
        XCTAssertEqual(target(env(),span:P.trustworthyWindowSpan(start:7,end:9,current:9)),2)
        XCTAssertNil(P.trustworthyWindowSpan(start:0,end:0,current:0))
        XCTAssertNil(P.trustworthyWindowSpan(start:0,end:2,current:3))
        XCTAssertNil(P.trustworthyWindowSpan(start:.nan,end:4,current:1))
        XCTAssertNil(P.trustworthyWindowSpan(start:0,end:.infinity,current:1))
        XCTAssertEqual(target(env(),span:nil),3)
    }

    func testLiveEnvironmentChangesRestoreUnmodifiedBaseAndCanReadmit() {
        let wifi = env()
        let sequence = [wifi, env(.cellular), wifi, env(lowData: true), wifi,
                        env(lowPower: true), wifi, env(thermal: true), wifi, env(.unknown), wifi]
        let expected: [Double] = [3, 0.45, 3, 0.55, 3, 0.55, 3, 0.55, 3, 0.9, 3]
        for (environment, expectedTarget) in zip(sequence, expected) {
            XCTAssertTrue(LiveHLSSteadyBufferPolicy.canUpdate(isLiveHLS: true, hasPresentedFirstFrame: true,
                isCurrentItemReady: true, isStartupFastStartActive: false, isStandbyPrewarm: false))
            XCTAssertEqual(target(environment), expectedTarget, accuracy: 0.001)
        }
    }
    func testCurrentReadyItemAndExactPresentedFrameAreBothRequired() {
        let wifi = env()
        XCTAssertEqual(target(wifi, itemReady: false, span: nil), 1.15, accuracy: 0.001)
        XCTAssertEqual(target(wifi, itemReady: false, span: 6), 1.15, accuracy: 0.001)
        XCTAssertEqual(target(wifi, firstFrame: false), 1.15, accuracy: 0.001)
        XCTAssertEqual(target(wifi, standby: true, base: 2), 2, accuracy: 0.001)
        XCTAssertFalse(LiveHLSSteadyBufferPolicy.canUpdate(isLiveHLS: true, hasPresentedFirstFrame: false,
            isCurrentItemReady: true, isStartupFastStartActive: false, isStandbyPrewarm: false))
        XCTAssertFalse(LiveHLSSteadyBufferPolicy.canUpdate(isLiveHLS: true, hasPresentedFirstFrame: true,
            isCurrentItemReady: false, isStartupFastStartActive: false, isStandbyPrewarm: false))
        XCTAssertFalse(LiveHLSSteadyBufferPolicy.canUpdate(isLiveHLS: false, hasPresentedFirstFrame: true,
            isCurrentItemReady: true, isStartupFastStartActive: false, isStandbyPrewarm: false))
        XCTAssertFalse(LiveHLSSteadyBufferPolicy.canUpdate(isLiveHLS: true, hasPresentedFirstFrame: true,
            isCurrentItemReady: true, isStartupFastStartActive: false, isStandbyPrewarm: true))
        XCTAssertFalse(LiveHLSSteadyBufferPolicy.canUpdate(isLiveHLS: true, hasPresentedFirstFrame: true,
            isCurrentItemReady: true, isStartupFastStartActive: true, isStandbyPrewarm: false))
    }

    func testFrameBeforeReadyStillAdmitsOnlyTheSameItemOnLaterReadiness() {
        let wifi = env()
        let actualFrameItem = UUID(), replacement = UUID()
        let presented = actualFrameItem
        func update(current: UUID, ready: Bool, span: Double? = nil,
                    environment: PlaybackEnvironment) -> Double {
            target(environment,firstFrame: presented == current,itemReady:ready,span:span)
        }
        // Real frame is accepted for identity before the AV item reports ready.
        // Readiness still fences the applied preference, independent of identity.
        XCTAssertEqual(update(current:actualFrameItem,ready:false,environment:wifi),1.15,accuracy:0.001)
        XCTAssertEqual(update(current:actualFrameItem,ready:true,span:0.7,environment:wifi),1.15,accuracy:0.001)
        XCTAssertEqual(update(current:actualFrameItem,ready:true,span:2,environment:wifi),2,accuracy:0.001)
        XCTAssertEqual(update(current:actualFrameItem,ready:true,span:6,environment:wifi),3,accuracy:0.001)
        // Old frame proof does not grant an otherwise ready replacement item.
        XCTAssertEqual(update(current:replacement,ready:true,span:6,environment:wifi),1.15,accuracy:0.001)
        // Environment changes may revoke the increment for the original item.
        XCTAssertEqual(update(current:actualFrameItem,ready:true,span:6,environment:env(.cellular)),0.45,accuracy:0.001)
    }
}
