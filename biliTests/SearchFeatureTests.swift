import XCTest

@testable import bili

@MainActor final class SearchFeatureTests: XCTestCase {
    func testArticleSearchScopeMetadata() {
        XCTAssertEqual(SearchScope.allCases, [.video, .bangumi, .movie, .article, .user])
        XCTAssertEqual(SearchScope.article.title, "专栏")
        XCTAssertEqual(SearchScope.article.systemImage, "doc.text")
        XCTAssertFalse(SearchScope.article.supportsOrder)
        XCTAssertTrue(SearchScope.video.supportsOrder)
        XCTAssertEqual(SearchSortOrder.comprehensive.title, "综合排序")
    }
    @MainActor func testRootPlaybackDemandFenceReopeningPriorVideoIsNewDemand() {
        let fence = RootPlaybackDemandFence()
        let now = Date()
        let idA = RootPlaybackDemandFence.Identity(bvid: "A", cid: nil, accountScope: "guest", quality: nil, cdnKey: "auto")
        let idB = RootPlaybackDemandFence.Identity(bvid: "B", cid: nil, accountScope: "guest", quality: nil, cdnKey: "auto")
        XCTAssertTrue(fence.begin(idA, now: now).isNew)
        XCTAssertTrue(fence.begin(idB, now: now.addingTimeInterval(0.1)).isNew)
        XCTAssertTrue(fence.begin(idA, now: now.addingTimeInterval(0.2)).isNew)
        fence.invalidate()
        XCTAssertTrue(fence.begin(idA, now: now.addingTimeInterval(0.3)).isNew)
    }

    func testRootPlaybackDemandFenceSuppressesImmediateDuplicates() {
        let fence = RootPlaybackDemandFence()
        let start = Date(timeIntervalSince1970: 1_000)
        let id = RootPlaybackDemandFence.Identity(bvid: "BV1", cid: nil, accountScope: "guest", quality: nil, cdnKey: "auto")
        XCTAssertTrue(fence.begin(id, now: start).isNew)
        XCTAssertFalse(fence.begin(id, now: start.addingTimeInterval(1)).isNew)
        XCTAssertTrue(fence.begin(id, now: start.addingTimeInterval(1.3)).isNew)
    }
    func testSearchControlsFollowNativeSearchFieldFocus() {
        let store = SearchBottomAccessoryStore()
        XCTAssertFalse(store.usesKeyboardControls)
        store.isSearchFocused = true
        XCTAssertTrue(store.usesKeyboardControls)
        store.isSearchFocused = false
        XCTAssertFalse(store.usesKeyboardControls)
    }
}
