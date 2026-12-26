import XCTest
@testable import CiliciliMac

final class MPVAudioReadinessObserverTests: XCTestCase {
    func testEachSupplementalEventOnlyWakesCurrentLoadedNonPendingGate() {
        XCTAssertEqual(MPVAudioReadinessObserver.allCases.map(\.name),
                       ["current-tracks/audio/selected", "current-tracks/audio/external-filename"])
        for active in [false,true] {
            for loaded in [false,true] {
                for pending in [false,true] {
                    let expected=active && loaded && !pending
                    for id in [UInt64(31),32] {
                        XCTAssertEqual(MPVAudioReadinessObserver.shouldWake(propertyID:id,active:active,
                            fileLoaded:loaded,attachPending:pending),expected)
                    }
                    XCTAssertEqual(MPVAudioReadinessObserver.shouldWake(propertyID:nil,audioReconfigured:true,
                        active:active,fileLoaded:loaded,attachPending:pending),expected)
                    // Ordinary timing/resize/progress events cannot wake this gate.
                    XCTAssertFalse(MPVAudioReadinessObserver.shouldWake(propertyID:2,active:active,
                        fileLoaded:loaded,attachPending:pending))
                }
            }
        }
    }
}
