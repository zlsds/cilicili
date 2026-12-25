import XCTest
@testable import CiliciliMac
final class ShortcutTests:XCTestCase {
    func testDefaultsAndRejects() {
        var m=KeyMap(); XCTAssertEqual(m.values.count,DesktopCommand.allCases.count)
        XCTAssertFalse(m.set(BindingKey(","),for:.openFile))
        XCTAssertFalse(m.set(BindingKey("q"),for:.openFile))
        XCTAssertFalse(m.set(BindingKey("2"),for:.openFile))
        XCTAssertTrue(m.set(BindingKey("b",option:true),for:.openFile))
        XCTAssertEqual(KeyMap(data:m.data).values,m.values)
    }
}
