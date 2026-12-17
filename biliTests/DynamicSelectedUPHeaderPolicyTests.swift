import UIKit
import XCTest

@testable import bili

final class DynamicSelectedUPHeaderPolicyTests: XCTestCase {
    func testPinsSelectedUPHeaderAboveScrollOnlyOnIPhoneWithActiveSelection() {
        XCTAssertTrue(
            DynamicSelectedUPHeaderPolicy.pinsHeaderAboveScrollContent(
                userInterfaceIdiom: .phone, hasSelectedUP: true))
        XCTAssertFalse(
            DynamicSelectedUPHeaderPolicy.showsInlineHeader(
                userInterfaceIdiom: .phone, hasSelectedUP: true))

        // Exiting UP filter on iPhone removes pinned header and restores original layout.
        XCTAssertFalse(
            DynamicSelectedUPHeaderPolicy.pinsHeaderAboveScrollContent(
                userInterfaceIdiom: .phone, hasSelectedUP: false))
        XCTAssertFalse(
            DynamicSelectedUPHeaderPolicy.showsInlineHeader(
                userInterfaceIdiom: .phone, hasSelectedUP: false))

        // iPad remains completely unchanged (never pins above scroll, keeps inline when selected).
        XCTAssertFalse(
            DynamicSelectedUPHeaderPolicy.pinsHeaderAboveScrollContent(
                userInterfaceIdiom: .pad, hasSelectedUP: true))
        XCTAssertTrue(
            DynamicSelectedUPHeaderPolicy.showsInlineHeader(
                userInterfaceIdiom: .pad, hasSelectedUP: true))
        XCTAssertFalse(
            DynamicSelectedUPHeaderPolicy.showsInlineHeader(
                userInterfaceIdiom: .pad, hasSelectedUP: false))
    }
}
