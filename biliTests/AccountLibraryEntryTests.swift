import XCTest

@testable import bili

@MainActor final class AccountLibraryEntryTests: XCTestCase {
    func testHistoryRefreshesWithOrWithoutCachedRows() {
        for empty in [true, false] {
            for state in [LoadingState.idle, .loaded, .failed("offline")] {
                XCTAssertTrue(
                    AccountLibraryKind.history.shouldAutoRefreshOnEntry(
                        state: state, isLoggedIn: true, itemsEmpty: empty))
            }
        }
    }

    func testSignedOutOrLoadingSkipsEntryRefresh() {
        for kind in [AccountLibraryKind.history, .favorites, .watchLater] {
            XCTAssertFalse(kind.shouldAutoRefreshOnEntry(state: .idle, isLoggedIn: false, itemsEmpty: true))
            XCTAssertFalse(kind.shouldAutoRefreshOnEntry(state: .loading, isLoggedIn: true, itemsEmpty: false))
            XCTAssertFalse(kind.shouldAutoRefreshOnEntry(state: .loading, isLoggedIn: true, itemsEmpty: true))
        }
    }

    func testManagedLibrariesOnlyReloadWhenIdleAndEmptyAfterSync() {
        for kind in [AccountLibraryKind.favorites, .watchLater] {
            XCTAssertTrue(kind.shouldAutoRefreshOnEntry(state: .idle, isLoggedIn: true, itemsEmpty: true))
            XCTAssertFalse(kind.shouldAutoRefreshOnEntry(state: .idle, isLoggedIn: true, itemsEmpty: false))
            XCTAssertFalse(kind.shouldAutoRefreshOnEntry(state: .loaded, isLoggedIn: true, itemsEmpty: true))
            XCTAssertFalse(kind.shouldAutoRefreshOnEntry(state: .failed("offline"), isLoggedIn: true, itemsEmpty: true))
        }
    }
}
