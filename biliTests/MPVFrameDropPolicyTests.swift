import XCTest

@testable import bili

final class MPVFrameDropPolicyTests: XCTestCase {
    func testOnlyHighSpeedEnablesDecoderDrops() {
        for rate in [0.75, 1, 1.25, 1.5] {
            XCTAssertEqual(MPVFrameDropPolicy.mode(for: rate, speedStatus: 0), "vo")
        }
        for rate in [2.0, 3.0] {
            XCTAssertEqual(MPVFrameDropPolicy.mode(for: rate, speedStatus: 0), "decoder+vo")
        }
    }

    func testBoostLockRejectedRestoreReloadAndReturnToNormal() {
        let commands: [(Double, Int32)] = [(2, 0), (3, 0), (3, 0), (2, -12), (3, 0), (2, 0), (1, 0)]
        XCTAssertEqual(commands.map { MPVFrameDropPolicy.mode(for: $0.0, speedStatus: $0.1) },
                       ["decoder+vo", "decoder+vo", "decoder+vo", nil, "decoder+vo", "decoder+vo", "vo"])
    }
}
