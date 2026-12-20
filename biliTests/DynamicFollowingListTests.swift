import Foundation
import SwiftUI
import UIKit
import XCTest

@testable import bili

@MainActor final class DynamicFollowingListTests: XCTestCase {
    func testPaginationDeduplicatesAcrossPagesPreservingOrderAndFiltersInvalidMIDs() throws {
        var engine = DynamicFollowingPaginationEngine(
            accountIdentityKey: "dynamicFeed|mid-1001|credential-1|enabled-true",
            isLoggedIn: true,
            pageSize: 3,
            maxPages: 10)

        XCTAssertFalse(engine.hasLoadedInitialPage)
        XCTAssertFalse(engine.hasMore)
        XCTAssertNil(engine.makeNextPageToken(), "loadMore token must not be issued before initial page loads")

        let page1Token = try XCTUnwrap(engine.beginRefresh()).pageToken
        XCTAssertEqual(page1Token.page, 1)
        let outcome1 = engine.applyPage(
            token: page1Token,
            rawItems: [
                DynamicFollowingRawItem(mid: 0, name: "无效0", face: nil),
                DynamicFollowingRawItem(mid: -5, name: "无效负", face: nil),
                DynamicFollowingRawItem(mid: 101, name: "UP甲", face: "https://i0.hdslb.com/101.jpg"),
                DynamicFollowingRawItem(mid: 102, name: "UP乙", face: nil),
                DynamicFollowingRawItem(mid: 101, name: "UP甲重复", face: nil),
            ],
            total: 5)
        XCTAssertEqual(outcome1, .applied(addedCount: 2, hasMore: true, stopReason: nil))
        XCTAssertEqual(engine.entries.map(\.mid), [101, 102])
        XCTAssertEqual(engine.entries.map(\.name), ["UP甲", "UP乙"])
        XCTAssertEqual(engine.nextPage, 2)
        XCTAssertTrue(engine.hasMore)

        // Page 2 reaches 2 * pageSize (6) >= total (5), but actual unique count is only 4 < 5: must keep paging.
        let page2Token = try XCTUnwrap(engine.makeNextPageToken())
        XCTAssertEqual(page2Token.page, 2)
        let outcome2 = engine.applyPage(
            token: page2Token,
            rawItems: [
                DynamicFollowingRawItem(mid: 102, name: "UP乙重复", face: nil),
                DynamicFollowingRawItem(mid: 103, name: "UP丙", face: nil),
                DynamicFollowingRawItem(mid: 104, name: "UP丁", face: nil),
            ],
            total: 5)
        XCTAssertEqual(outcome2, .applied(addedCount: 2, hasMore: true, stopReason: nil))
        XCTAssertEqual(engine.entries.map(\.mid), [101, 102, 103, 104])
        XCTAssertTrue(engine.hasMore)

        // Page 3 brings actual deduplicated count to 5 == total: now stops with .reachedTotal.
        let page3Token = try XCTUnwrap(engine.makeNextPageToken())
        XCTAssertEqual(page3Token.page, 3)
        let outcome3 = engine.applyPage(
            token: page3Token,
            rawItems: [DynamicFollowingRawItem(mid: 105, name: "UP戊", face: nil)],
            total: 5)
        XCTAssertEqual(outcome3, .applied(addedCount: 1, hasMore: false, stopReason: .reachedTotal))
        XCTAssertEqual(engine.entries.map(\.mid), [101, 102, 103, 104, 105])
        XCTAssertFalse(engine.hasMore)
        XCTAssertFalse(engine.isIncompleteTermination)
        XCTAssertNil(engine.makeNextPageToken())
    }

    func testPaginationAntiStallStopsOnEmptyNoNewUniqueTotalShortPageAndMaxPages() throws {
        // 1. Empty page stops immediately even if total > 0, and marks incomplete termination.
        var emptyEngine = DynamicFollowingPaginationEngine(
            accountIdentityKey: "acct-1", isLoggedIn: true, pageSize: 50, maxPages: 10)
        let t1 = try XCTUnwrap(emptyEngine.beginRefresh()).pageToken
        XCTAssertEqual(
            emptyEngine.applyPage(token: t1, rawItems: [], total: 100),
            .applied(addedCount: 0, hasMore: false, stopReason: .emptyPage))
        XCTAssertFalse(emptyEngine.hasMore)
        XCTAssertTrue(emptyEngine.isIncompleteTermination)
        XCTAssertEqual(
            DynamicFollowingCountDisplayPolicy.headerTitle(
                loadedCount: emptyEngine.entries.count,
                totalReported: emptyEngine.totalReported,
                hasMore: emptyEngine.hasMore,
                isIncompleteTermination: emptyEngine.isIncompleteTermination),
            "关注")

        // 2. All-duplicate page (0 new unique items) stops immediately to prevent stall.
        var dupEngine = DynamicFollowingPaginationEngine(
            accountIdentityKey: "acct-1", isLoggedIn: true, pageSize: 2, maxPages: 10)
        let d1 = try XCTUnwrap(dupEngine.beginRefresh()).pageToken
        _ = dupEngine.applyPage(
            token: d1,
            rawItems: [
                DynamicFollowingRawItem(mid: 1, name: "A", face: nil),
                DynamicFollowingRawItem(mid: 2, name: "B", face: nil),
            ],
            total: 10)
        XCTAssertTrue(dupEngine.hasMore)
        let d2 = try XCTUnwrap(dupEngine.makeNextPageToken())
        XCTAssertEqual(
            dupEngine.applyPage(
                token: d2,
                rawItems: [
                    DynamicFollowingRawItem(mid: 1, name: "A", face: nil),
                    DynamicFollowingRawItem(mid: 2, name: "B", face: nil),
                ],
                total: 10),
            .applied(addedCount: 0, hasMore: false, stopReason: .noNewUniqueItems))
        XCTAssertFalse(dupEngine.hasMore)
        XCTAssertTrue(dupEngine.isIncompleteTermination)
        XCTAssertEqual(
            DynamicFollowingCountDisplayPolicy.headerTitle(
                loadedCount: dupEngine.entries.count,
                totalReported: dupEngine.totalReported,
                hasMore: dupEngine.hasMore,
                isIncompleteTermination: dupEngine.isIncompleteTermination),
            "关注（2）")
        XCTAssertEqual(
            DynamicFollowingCountDisplayPolicy.completionFooterText(
                loadedCount: dupEngine.entries.count,
                isIncompleteTermination: dupEngine.isIncompleteTermination),
            "已加载 2 位关注")

        // 3. Unknown total (0) stops when page returns fewer than pageSize items.
        var noTotalEngine = DynamicFollowingPaginationEngine(
            accountIdentityKey: "acct-1", isLoggedIn: true, pageSize: 3, maxPages: 10)
        let n1 = try XCTUnwrap(noTotalEngine.beginRefresh()).pageToken
        XCTAssertEqual(
            noTotalEngine.applyPage(
                token: n1,
                rawItems: [
                    DynamicFollowingRawItem(mid: 1, name: "A", face: nil),
                    DynamicFollowingRawItem(mid: 2, name: "B", face: nil),
                ],
                total: 0),
            .applied(addedCount: 2, hasMore: false, stopReason: .shortPageWithoutTotal))
        XCTAssertFalse(noTotalEngine.hasMore)
        XCTAssertFalse(noTotalEngine.isIncompleteTermination)
        XCTAssertEqual(
            DynamicFollowingCountDisplayPolicy.completionFooterText(
                loadedCount: noTotalEngine.entries.count,
                isIncompleteTermination: noTotalEngine.isIncompleteTermination),
            "已加载全部 2 位关注")

        // 4. Hard maxPages bound terminates runaway pagination and marks incomplete termination.
        var capEngine = DynamicFollowingPaginationEngine(
            accountIdentityKey: "acct-1", isLoggedIn: true, pageSize: 1, maxPages: 2)
        let c1 = try XCTUnwrap(capEngine.beginRefresh()).pageToken
        XCTAssertEqual(
            capEngine.applyPage(
                token: c1, rawItems: [DynamicFollowingRawItem(mid: 1, name: "A", face: nil)], total: 999),
            .applied(addedCount: 1, hasMore: true, stopReason: nil))
        let c2 = try XCTUnwrap(capEngine.makeNextPageToken())
        XCTAssertEqual(
            capEngine.applyPage(
                token: c2, rawItems: [DynamicFollowingRawItem(mid: 2, name: "B", face: nil)], total: 999),
            .applied(addedCount: 1, hasMore: false, stopReason: .reachedMaxPages))
        XCTAssertFalse(capEngine.hasMore)
        XCTAssertTrue(capEngine.isIncompleteTermination)
        XCTAssertEqual(
            DynamicFollowingCountDisplayPolicy.headerTitle(
                loadedCount: capEngine.entries.count,
                totalReported: capEngine.totalReported,
                hasMore: capEngine.hasMore,
                isIncompleteTermination: capEngine.isIncompleteTermination),
            "关注（2）")
        XCTAssertEqual(
            DynamicFollowingCountDisplayPolicy.completionFooterText(
                loadedCount: capEngine.entries.count,
                isIncompleteTermination: capEngine.isIncompleteTermination),
            "已加载 2 位关注")
    }

    func testStrictPinkUnreadDotRulesMergeOnlyConfirmedPortalTrueAcrossPages() throws {
        var engine = DynamicFollowingPaginationEngine(
            accountIdentityKey: "acct-1", isLoggedIn: true, pageSize: 2, maxPages: 10)
        let tokens = try XCTUnwrap(engine.beginRefresh())

        // Page 1 arrives BEFORE portal: unknown unread state must NOT draw dots.
        _ = engine.applyPage(
            token: tokens.pageToken,
            rawItems: [
                DynamicFollowingRawItem(mid: 10, name: "已更新", face: nil),
                DynamicFollowingRawItem(mid: 20, name: "未更新", face: nil),
            ],
            total: 4)
        XCTAssertEqual(engine.entries.map(\.hasUnreadUpdate), [false, false])

        // Portal arrives: only mid 10 and mid 30 have has_update == true; mid 20 is false; mid 40 is nil; mid 999 not in followings.
        XCTAssertTrue(
            engine.applyPortal(
                token: tokens.portalToken,
                portalItems: [
                    DynamicFollowingPortalUnreadItem(mid: 10, hasUpdate: true),
                    DynamicFollowingPortalUnreadItem(mid: 20, hasUpdate: false),
                    DynamicFollowingPortalUnreadItem(mid: 30, hasUpdate: true),
                    DynamicFollowingPortalUnreadItem(mid: 40, hasUpdate: nil),
                    DynamicFollowingPortalUnreadItem(mid: 999, hasUpdate: true),
                    DynamicFollowingPortalUnreadItem(mid: 0, hasUpdate: true),
                ]))
        // Order & membership preserved; 999 is not injected.
        XCTAssertEqual(engine.entries.map(\.mid), [10, 20])
        XCTAssertEqual(engine.entries.map(\.hasUnreadUpdate), [true, false])

        // Page 2 arrives AFTER portal: mid 30 (portal true) moves stably to unread group tail; mid 40 (nil) & mid 50 (absent) stay non-unread.
        let p2 = try XCTUnwrap(engine.makeNextPageToken())
        _ = engine.applyPage(
            token: p2,
            rawItems: [
                DynamicFollowingRawItem(mid: 30, name: "第二页有更新", face: nil),
                DynamicFollowingRawItem(mid: 40, name: "未知状态", face: nil),
                DynamicFollowingRawItem(mid: 50, name: "超出portal名单", face: nil),
            ],
            total: 5)
        XCTAssertEqual(engine.entries.map(\.mid), [10, 30, 20, 40, 50])
        XCTAssertEqual(engine.entries.map(\.hasUnreadUpdate), [true, true, false, false, false])

        // Refresh where portal arrives BEFORE page 1: fresh snapshot replaces old unread set and pins mid 20 first.
        let refreshTokens = try XCTUnwrap(engine.beginRefresh())
        XCTAssertTrue(
            engine.applyPortal(
                token: refreshTokens.portalToken,
                portalItems: [DynamicFollowingPortalUnreadItem(mid: 20, hasUpdate: true)]))
        _ = engine.applyPage(
            token: refreshTokens.pageToken,
            rawItems: [
                DynamicFollowingRawItem(mid: 10, name: "已更新", face: nil),
                DynamicFollowingRawItem(mid: 20, name: "刚更新", face: nil),
            ],
            total: 2)
        XCTAssertEqual(engine.entries.map(\.mid), [20, 10])
        XCTAssertEqual(engine.entries.map(\.hasUnreadUpdate), [true, false])
    }

    func testStaleGenerationAccountAndSelectionTokensAreRejected() throws {
        var engine = DynamicFollowingPaginationEngine(
            accountIdentityKey: "acct-A", isLoggedIn: true, pageSize: 2, maxPages: 10)
        let firstTokens = try XCTUnwrap(engine.beginRefresh())
        _ = engine.applyPage(
            token: firstTokens.pageToken,
            rawItems: [
                DynamicFollowingRawItem(mid: 1, name: "A1", face: nil),
                DynamicFollowingRawItem(mid: 2, name: "A2", face: nil),
            ],
            total: 6)
        let stalePage2Token = try XCTUnwrap(engine.makeNextPageToken())

        // Switch account to B: clears entries and invalidates all A tokens.
        engine.resetForAccount(accountIdentityKey: "acct-B", isLoggedIn: true)
        XCTAssertTrue(engine.entries.isEmpty)
        XCTAssertEqual(
            engine.applyPage(
                token: stalePage2Token,
                rawItems: [DynamicFollowingRawItem(mid: 3, name: "A3", face: nil)],
                total: 6),
            .ignoredStale)
        XCTAssertFalse(
            engine.applyPortal(
                token: firstTokens.portalToken,
                portalItems: [DynamicFollowingPortalUnreadItem(mid: 1, hasUpdate: true)]))
        XCTAssertTrue(engine.entries.isEmpty)

        // Rapid UP selection guard rejects old UP and old account tokens.
        var selection = DynamicFeedSelectionCoordinatorState(accountIdentityKey: "acct-A")
        let upA = try XCTUnwrap(selection.select(.uploader(mid: 101)))
        let upB = try XCTUnwrap(selection.select(.uploader(mid: 102)))
        XCTAssertFalse(selection.accepts(upA))
        XCTAssertTrue(selection.accepts(upB))
        let backAll = try XCTUnwrap(selection.select(.all))
        XCTAssertFalse(selection.accepts(upB))
        XCTAssertTrue(selection.accepts(backAll))
        _ = selection.resetForAccount(accountIdentityKey: "acct-B")
        XCTAssertFalse(selection.accepts(backAll))
    }

    func testLayoutPolicySeparatesPhoneHorizontalBarAndPadLeftSidebar() {
        XCTAssertFalse(
            DynamicFollowingRailLayoutPolicy.usesSidebar(
                containerWidth: 393, horizontalSizeClass: .compact, userInterfaceIdiom: .phone))
        XCTAssertFalse(
            DynamicFollowingRailLayoutPolicy.usesSidebar(
                containerWidth: 852, horizontalSizeClass: .regular, userInterfaceIdiom: .phone))
        XCTAssertFalse(
            DynamicFollowingRailLayoutPolicy.usesSidebar(
                containerWidth: 420, horizontalSizeClass: .compact, userInterfaceIdiom: .pad))
        XCTAssertTrue(
            DynamicFollowingRailLayoutPolicy.usesSidebar(
                containerWidth: 820, horizontalSizeClass: .regular, userInterfaceIdiom: .pad))

        let padSize = CGSize(width: 1024, height: 768)
        let sidebarWidth = DynamicFollowingRailLayoutPolicy.sidebarWidth(isAccessibilitySize: false)
        let feedSize = DynamicFollowingRailLayoutPolicy.feedContainerSize(
            totalSize: padSize, usesSidebar: true, sidebarWidth: sidebarWidth)
        XCTAssertEqual(feedSize.width, 1024 - sidebarWidth - 1, accuracy: 0.01)
        XCTAssertEqual(feedSize.height, 768, accuracy: 0.01)

        let lightPink = DynamicFollowingRailLayoutPolicy.unreadDotUIColor().resolvedColor(
            with: UITraitCollection(userInterfaceStyle: .light))
        XCTAssertEqual(lightPink, AppThemeTintColor.staticUIColor(hex: DynamicFollowingRailLayoutPolicy.unreadPinkHex))
    }

    func testStorePaginatesMergesPortalUnreadRetriesFailedPageAndClearsOnLogout() async throws {
        await BiliAPIResponseMemoryCache.shared.clear()
        let recorder = DynamicFollowingRequestRecorder()
        let attemptCounter = DynamicFollowingAttemptCounter()
        DynamicFollowingMockURLProtocol.install { request in
            recorder.record(request)
            let path = request.url?.path ?? ""
            let query = Self.queryValues(for: request)
            if path == "/x/polymer/web-dynamic/v1/portal" {
                let body =
                    #"{"code":0,"data":{"up_list":{"items":[{"mid":101,"uname":"UP1","has_update":true},{"mid":102,"uname":"UP2","has_update":false},{"mid":201,"uname":"UP3","has_update":true}]}}}"#
                return Self.response(for: request, body: body)
            }
            if path == "/x/relation/followings" {
                if query["pn"] == "1" {
                    let body =
                        #"{"code":0,"data":{"list":[{"mid":101,"uname":"UP1","face":"https://i0.hdslb.com/1.jpg"},{"mid":102,"uname":"UP2"}],"total":4}}"#
                    return Self.response(for: request, body: body)
                }
                let page2Attempt = attemptCounter.next()
                if page2Attempt == 1 {
                    return Self.response(for: request, body: #"{"code":-500,"message":"temporary error"}"#)
                }
                let body =
                    #"{"code":0,"data":{"list":[{"mid":102,"uname":"UP2"},{"mid":201,"uname":"UP3"},{"mid":202,"uname":"UP4"}],"total":4}}"#
                return Self.response(for: request, body: body)
            }
            return Self.response(for: request, body: #"{"code":0,"data":{"items":[],"has_more":false}}"#)
        }
        defer { DynamicFollowingMockURLProtocol.reset() }

        let (api, session, store) = try makeDependencies(cookieHeader: "SESSDATA=test-session; DedeUserID=1001")
        let followingStore = DynamicFollowingListStore(api: api, libraryStore: store, sessionStore: session)

        await followingStore.loadInitialIfNeeded()
        await followingStore.waitForPendingTasks()

        XCTAssertEqual(followingStore.entries.map(\.mid), [101, 102])
        XCTAssertEqual(followingStore.entries.map(\.hasUnreadUpdate), [true, false])
        XCTAssertTrue(followingStore.hasLoadedInitialPage)
        XCTAssertTrue(followingStore.hasMore)
        XCTAssertEqual(followingStore.totalCount, 4)

        // First page-2 attempt fails; nextPageToLoad stays at 2 so retry hits page 2 again.
        await followingStore.loadMore()
        XCTAssertNotNil(followingStore.loadMoreErrorMessage)
        XCTAssertEqual(followingStore.nextPageToLoad, 2)
        XCTAssertTrue(followingStore.hasMore)

        // Retry page 2 succeeds, deduplicates 102, reaches actual total (4), merges portal unread onto 201 and places it at unread tail.
        await followingStore.loadMore(bypassCache: true)
        XCTAssertNil(followingStore.loadMoreErrorMessage)
        XCTAssertEqual(followingStore.entries.map(\.mid), [101, 201, 102, 202])
        XCTAssertEqual(followingStore.entries.map(\.hasUnreadUpdate), [true, true, false, false])
        XCTAssertFalse(followingStore.hasMore)
        XCTAssertFalse(followingStore.isIncompleteTermination)
        XCTAssertEqual(followingStore.lastStopReason, .reachedTotal)

        // Only 1 portal call and 3 followings calls (pn=1, failed pn=2, retry pn=2); zero per-UP calls.
        XCTAssertEqual(recorder.requests.filter { $0.url?.path == "/x/polymer/web-dynamic/v1/portal" }.count, 1)
        let followingRequests = recorder.requests.filter { $0.url?.path == "/x/relation/followings" }
        XCTAssertEqual(followingRequests.count, 3)
        XCTAssertEqual(followingRequests.map { Self.queryValues(for: $0)["ps"] }, ["50", "50", "50"])
        XCTAssertEqual(followingRequests.map { Self.queryValues(for: $0)["vmid"] }, ["1001", "1001", "1001"])

        // Logout clears followings immediately.
        try session.logout()
        followingStore.reconfigure(api: api, libraryStore: store, sessionStore: session)
        XCTAssertTrue(followingStore.entries.isEmpty)
        XCTAssertFalse(followingStore.hasLoadedInitialPage)
        XCTAssertFalse(followingStore.hasMore)
        XCTAssertFalse(followingStore.isIncompleteTermination)
        XCTAssertEqual(followingStore.totalCount, 0)
    }

    func testLoadMoreBeforeInitialLoadDoesNotRacePage1AndPreservesInitialPortalUnreadDots() async throws {
        await BiliAPIResponseMemoryCache.shared.clear()
        let recorder = DynamicFollowingRequestRecorder()
        DynamicFollowingMockURLProtocol.install { request in
            recorder.record(request)
            let path = request.url?.path ?? ""
            if path == "/x/polymer/web-dynamic/v1/portal" {
                let body =
                    #"{"code":0,"data":{"up_list":{"items":[{"mid":101,"uname":"UP1","has_update":true},{"mid":102,"uname":"UP2","has_update":false}]}}}"#
                return Self.response(for: request, body: body)
            }
            if path == "/x/relation/followings" {
                let body =
                    #"{"code":0,"data":{"list":[{"mid":101,"uname":"UP1"},{"mid":102,"uname":"UP2"}],"total":2}}"#
                return Self.response(for: request, body: body)
            }
            return Self.response(for: request, body: #"{"code":0,"data":{"items":[],"has_more":false}}"#)
        }
        defer { DynamicFollowingMockURLProtocol.reset() }

        let (api, session, store) = try makeDependencies(cookieHeader: "SESSDATA=test-session; DedeUserID=1001")
        let followingStore = DynamicFollowingListStore(api: api, libraryStore: store, sessionStore: session)

        // First-frame guard: before initial page loads, hasMore must be false and loadMore must not race page 1.
        XCTAssertFalse(followingStore.hasLoadedInitialPage)
        XCTAssertFalse(followingStore.hasMore)
        await followingStore.loadMore()
        followingStore.loadMoreIfNeeded(currentMID: 101)
        XCTAssertTrue(recorder.requests.isEmpty, "loadMore before initial load must not trigger page 1 fetch")
        XCTAssertFalse(followingStore.hasLoadedInitialPage)

        // Subsequent loadInitialIfNeeded must call page 1 and portal exactly once each and retain initial unread dots.
        await followingStore.loadInitialIfNeeded()
        await followingStore.waitForPendingTasks()

        let followingRequests = recorder.requests.filter { $0.url?.path == "/x/relation/followings" }
        let portalRequests = recorder.requests.filter { $0.url?.path == "/x/polymer/web-dynamic/v1/portal" }
        XCTAssertEqual(followingRequests.count, 1)
        XCTAssertEqual(Self.queryValues(for: try XCTUnwrap(followingRequests.first))["pn"], "1")
        XCTAssertEqual(portalRequests.count, 1)
        XCTAssertTrue(followingStore.hasLoadedInitialPage)
        XCTAssertEqual(followingStore.entries.map(\.mid), [101, 102])
        XCTAssertEqual(followingStore.entries.map(\.hasUnreadUpdate), [true, false])
    }

    func testStalledPaginationBeforeTotalReportsIncompleteCountWithoutClaimingAll() async throws {
        await BiliAPIResponseMemoryCache.shared.clear()
        DynamicFollowingMockURLProtocol.install { request in
            let path = request.url?.path ?? ""
            let query = Self.queryValues(for: request)
            if path == "/x/polymer/web-dynamic/v1/portal" {
                return Self.response(for: request, body: #"{"code":0,"data":{"up_list":{"items":[]}}}"#)
            }
            if path == "/x/relation/followings" {
                switch query["pn"] {
                case "1":
                    return Self.response(
                        for: request,
                        body: #"{"code":0,"data":{"list":[{"mid":101,"uname":"UP1"},{"mid":102,"uname":"UP2"}],"total":52}}"#)
                case "2":
                    return Self.response(
                        for: request,
                        body: #"{"code":0,"data":{"list":[{"mid":102,"uname":"UP2"},{"mid":201,"uname":"UP3"},{"mid":202,"uname":"UP4"}],"total":52}}"#)
                default:
                    return Self.response(
                        for: request,
                        body: #"{"code":0,"data":{"list":[],"total":52}}"#)
                }
            }
            return Self.response(for: request, body: #"{"code":0,"data":{"items":[],"has_more":false}}"#)
        }
        defer { DynamicFollowingMockURLProtocol.reset() }

        let (api, session, store) = try makeDependencies(cookieHeader: "SESSDATA=test-session; DedeUserID=1001")
        let followingStore = DynamicFollowingListStore(api: api, libraryStore: store, sessionStore: session)

        await followingStore.loadInitialIfNeeded()
        await followingStore.waitForPendingTasks()
        XCTAssertTrue(followingStore.hasMore)

        // Page 2 has 2 * 50 = 100 >= 52, but actual unique entries is only 4 < 52: must NOT falsely claim .reachedTotal.
        await followingStore.loadMore()
        XCTAssertEqual(followingStore.entries.map(\.mid), [101, 102, 201, 202])
        XCTAssertTrue(followingStore.hasMore)
        XCTAssertNil(followingStore.lastStopReason)

        // Page 3 returns empty page: stops cleanly as incomplete termination without claiming all 52.
        await followingStore.loadMore()
        XCTAssertFalse(followingStore.hasMore)
        XCTAssertEqual(followingStore.lastStopReason, .emptyPage)
        XCTAssertTrue(followingStore.isIncompleteTermination)
        XCTAssertEqual(
            DynamicFollowingCountDisplayPolicy.headerTitle(
                loadedCount: followingStore.entries.count,
                totalReported: followingStore.totalCount,
                hasMore: followingStore.hasMore,
                isIncompleteTermination: followingStore.isIncompleteTermination),
            "关注（4）")
        XCTAssertEqual(
            DynamicFollowingCountDisplayPolicy.completionFooterText(
                loadedCount: followingStore.entries.count,
                isIncompleteTermination: followingStore.isIncompleteTermination),
            "已加载 4 位关注")
    }

    func testRapidUPSwitchingCancelsInFlightFeedRequestAndPreventsStaleOverwrite() async throws {
        await BiliAPIResponseMemoryCache.shared.clear()
        await DynamicAuthorFirstPagePrefetchCache.shared.clearAll()
        let upAStarted = expectation(description: "UP A request started")
        let releaseUPA = DispatchSemaphore(value: 0)
        DynamicFollowingMockURLProtocol.install { request in
            let query = Self.queryValues(for: request)
            if query["host_mid"] == "101" {
                upAStarted.fulfill()
                _ = releaseUPA.wait(timeout: .now() + 5)
                let body =
                    #"{"code":0,"data":{"items":[{"id_str":"dyn-a","type":"DYNAMIC_TYPE_WORD","modules":{"module_dynamic":{"desc":{"text":"UP A 迟到动态"}}}}],"has_more":false}}"#
                return Self.response(for: request, body: body)
            }
            if query["host_mid"] == "102" {
                let body =
                    #"{"code":0,"data":{"items":[{"id_str":"dyn-b","type":"DYNAMIC_TYPE_WORD","modules":{"module_dynamic":{"desc":{"text":"UP B 当前动态"}}}}],"has_more":false}}"#
                return Self.response(for: request, body: body)
            }
            return Self.response(for: request, body: #"{"code":0,"data":{"items":[],"has_more":false}}"#)
        }
        defer {
            releaseUPA.signal()
            DynamicFollowingMockURLProtocol.reset()
        }

        let (api, session, store) = try makeDependencies(cookieHeader: "SESSDATA=test-session; DedeUserID=1001")
        let holder = DynamicViewModelHolder(api: api, libraryStore: store, sessionStore: session)

        holder.selectFeed(.up, hostMID: 101, api: api, libraryStore: store, sessionStore: session)
        let modelA = try XCTUnwrap(holder.viewModel)
        let loadATask = Task { await modelA.loadInitial() }
        await fulfillment(of: [upAStarted], timeout: 5)

        // Rapidly switch to UP B before UP A finishes.
        holder.selectFeed(.up, hostMID: 102, api: api, libraryStore: store, sessionStore: session)
        let modelB = try XCTUnwrap(holder.viewModel)
        XCTAssertEqual(modelB.query, DynamicFeedQuery(kind: .up, hostMID: 102))

        // Release UP A's delayed network response and load UP B.
        releaseUPA.signal()
        await loadATask.value
        await modelB.loadInitial()

        XCTAssertTrue(modelA.items.isEmpty, "Cancelled/stale UP A response must not populate UP A")
        XCTAssertEqual(modelA.state, .idle)
        XCTAssertEqual(modelB.items.map(\.id), ["dyn-b"])
        XCTAssertTrue(holder.viewModel === modelB)
    }

    func testAccountSwitchClearsFollowingsAndDropsDelayedResponseFromPreviousAccount() async throws {
        await BiliAPIResponseMemoryCache.shared.clear()
        let accountAStarted = expectation(description: "Account A followings started")
        let releaseAccountA = DispatchSemaphore(value: 0)
        DynamicFollowingMockURLProtocol.install { request in
            let path = request.url?.path ?? ""
            let query = Self.queryValues(for: request)
            if path == "/x/polymer/web-dynamic/v1/portal" {
                return Self.response(for: request, body: #"{"code":0,"data":{"up_list":{"items":[]}}}"#)
            }
            if path == "/x/relation/followings", query["vmid"] == "1001" {
                accountAStarted.fulfill()
                _ = releaseAccountA.wait(timeout: .now() + 5)
                return Self.response(
                    for: request,
                    body: #"{"code":0,"data":{"list":[{"mid":111,"uname":"旧账号关注"}],"total":1}}"#)
            }
            if path == "/x/relation/followings", query["vmid"] == "2002" {
                return Self.response(
                    for: request,
                    body: #"{"code":0,"data":{"list":[{"mid":222,"uname":"新账号关注"}],"total":1}}"#)
            }
            return Self.response(for: request, body: #"{"code":0,"data":{"items":[],"has_more":false}}"#)
        }
        defer {
            releaseAccountA.signal()
            DynamicFollowingMockURLProtocol.reset()
        }

        let (api, session, store) = try makeDependencies(cookieHeader: "SESSDATA=session-a; DedeUserID=1001")
        let holder = DynamicViewModelHolder(api: api, libraryStore: store, sessionStore: session)
        let followingStore = try XCTUnwrap(holder.followingListStore)

        let loadATask = Task { await followingStore.loadInitialIfNeeded() }
        await fulfillment(of: [accountAStarted], timeout: 5)

        // Switch main account to 2002 and reconfigure holder before account A finishes.
        try session.saveLoginCookies(["SESSDATA": "session-b", "DedeUserID": "2002"], credentialKind: .web)
        holder.reconfigure(api: api, libraryStore: store, sessionStore: session)
        XCTAssertTrue(followingStore.entries.isEmpty)
        XCTAssertEqual(holder.selectionState.currentTarget, .all)

        releaseAccountA.signal()
        await loadATask.value

        XCTAssertTrue(followingStore.entries.isEmpty, "Delayed account A response must be discarded")
        await followingStore.loadInitialIfNeeded()
        await followingStore.waitForPendingTasks()
        XCTAssertEqual(followingStore.entries.map(\.mid), [222])
    }

    func testUnreadFirstStableOrderingPreservesWithinGroupOrderAndPlacesPage2UnreadAtUnreadTail() throws {
        var engine = DynamicFollowingPaginationEngine(
            accountIdentityKey: "acct-1", isLoggedIn: true, pageSize: 4, maxPages: 10)
        let tokens = try XCTUnwrap(engine.beginRefresh())
        _ = engine.applyPage(
            token: tokens.pageToken,
            rawItems: [
                DynamicFollowingRawItem(mid: 10, name: "UP10", face: nil),
                DynamicFollowingRawItem(mid: 20, name: "UP20", face: nil),
                DynamicFollowingRawItem(mid: 30, name: "UP30", face: nil),
                DynamicFollowingRawItem(mid: 40, name: "UP40", face: nil),
            ],
            total: 7)
        XCTAssertTrue(
            engine.applyPortal(
                token: tokens.portalToken,
                portalItems: [
                    DynamicFollowingPortalUnreadItem(mid: 40, hasUpdate: true),
                    DynamicFollowingPortalUnreadItem(mid: 20, hasUpdate: true),
                    DynamicFollowingPortalUnreadItem(mid: 60, hasUpdate: true),
                ]))
        // Unread group keeps original following order [20, 40], followed by non-unread [10, 30].
        XCTAssertEqual(engine.entries.map(\.mid), [20, 40, 10, 30])
        XCTAssertEqual(engine.entries.map(\.hasUnreadUpdate), [true, true, false, false])

        // Page 2 brings unread 60 and non-unread 50, 70 -> 60 joins tail of unread group.
        let p2 = try XCTUnwrap(engine.makeNextPageToken())
        _ = engine.applyPage(
            token: p2,
            rawItems: [
                DynamicFollowingRawItem(mid: 50, name: "UP50", face: nil),
                DynamicFollowingRawItem(mid: 60, name: "UP60", face: nil),
                DynamicFollowingRawItem(mid: 70, name: "UP70", face: nil),
            ],
            total: 7)
        XCTAssertEqual(engine.entries.map(\.mid), [20, 40, 60, 10, 30, 50, 70])
        XCTAssertEqual(engine.entries.map(\.hasUnreadUpdate), [true, true, true, false, false, false, false])
    }

    func testRefreshReplacesPortalUnreadSnapshotWithoutUnionAndReordersBackToCanonicalOrder() async throws {
        await BiliAPIResponseMemoryCache.shared.clear()
        let portalPhase = DynamicFollowingAttemptCounter()
        DynamicFollowingMockURLProtocol.install { request in
            let path = request.url?.path ?? ""
            if path == "/x/relation/followings" {
                let body =
                    #"{"code":0,"data":{"list":[{"mid":10,"uname":"UP10"},{"mid":20,"uname":"UP20"},{"mid":30,"uname":"UP30"},{"mid":40,"uname":"UP40"}],"total":4}}"#
                return Self.response(for: request, body: body)
            }
            if path == "/x/polymer/web-dynamic/v1/portal" {
                switch portalPhase.next() {
                case 1:
                    // Initial: 20 and 40 are unread.
                    return Self.response(
                        for: request,
                        body:
                            #"{"code":0,"data":{"up_list":{"items":[{"mid":20,"uname":"UP20","has_update":true},{"mid":40,"uname":"UP40","has_update":true}]}}}"#)
                case 2:
                    // Refresh 1: 20 becomes false, 40 disappears from portal, 10 becomes true (strict replacement, no union).
                    return Self.response(
                        for: request,
                        body:
                            #"{"code":0,"data":{"up_list":{"items":[{"mid":10,"uname":"UP10","has_update":true},{"mid":20,"uname":"UP20","has_update":false}]}}}"#)
                default:
                    // Refresh 2: empty portal up_list -> all dots cleared and full canonical order restored.
                    return Self.response(for: request, body: #"{"code":0,"data":{"up_list":{"items":[]}}}"#)
                }
            }
            return Self.response(for: request, body: #"{"code":0,"data":{"items":[],"has_more":false}}"#)
        }
        defer { DynamicFollowingMockURLProtocol.reset() }

        let (api, session, store) = try makeDependencies(cookieHeader: "SESSDATA=test-session; DedeUserID=1001")
        let followingStore = DynamicFollowingListStore(api: api, libraryStore: store, sessionStore: session)

        await followingStore.loadInitialIfNeeded()
        await followingStore.waitForPendingTasks()
        XCTAssertEqual(followingStore.entries.map(\.mid), [20, 40, 10, 30])
        XCTAssertEqual(followingStore.entries.map(\.hasUnreadUpdate), [true, true, false, false])

        // Refresh 1 replaces old set {20, 40} with {10}; 20 and 40 return to canonical following order.
        await followingStore.refresh()
        XCTAssertEqual(followingStore.entries.map(\.mid), [10, 20, 30, 40])
        XCTAssertEqual(followingStore.entries.map(\.hasUnreadUpdate), [true, false, false, false])

        // Refresh 2 replaces with empty unread snapshot.
        await followingStore.refresh()
        XCTAssertEqual(followingStore.entries.map(\.mid), [10, 20, 30, 40])
        XCTAssertEqual(followingStore.entries.map(\.hasUnreadUpdate), [false, false, false, false])
    }

    func testRefreshPreservesLastSuccessfulUnreadSnapshotWhenPortalFails() async throws {
        await BiliAPIResponseMemoryCache.shared.clear()
        let portalPhase = DynamicFollowingAttemptCounter()
        DynamicFollowingMockURLProtocol.install { request in
            let path = request.url?.path ?? ""
            if path == "/x/relation/followings" {
                let body =
                    #"{"code":0,"data":{"list":[{"mid":10,"uname":"UP10"},{"mid":20,"uname":"UP20"},{"mid":30,"uname":"UP30"}],"total":3}}"#
                return Self.response(for: request, body: body)
            }
            if path == "/x/polymer/web-dynamic/v1/portal" {
                if portalPhase.next() == 1 {
                    return Self.response(
                        for: request,
                        body: #"{"code":0,"data":{"up_list":{"items":[{"mid":30,"uname":"UP30","has_update":true}]}}}"#)
                }
                return Self.response(for: request, body: #"{"code":-500,"message":"portal temporarily unavailable"}"#)
            }
            return Self.response(for: request, body: #"{"code":0,"data":{"items":[],"has_more":false}}"#)
        }
        defer { DynamicFollowingMockURLProtocol.reset() }

        let (api, session, store) = try makeDependencies(cookieHeader: "SESSDATA=test-session; DedeUserID=1001")
        let followingStore = DynamicFollowingListStore(api: api, libraryStore: store, sessionStore: session)

        await followingStore.loadInitialIfNeeded()
        await followingStore.waitForPendingTasks()
        XCTAssertEqual(followingStore.entries.map(\.mid), [30, 10, 20])
        XCTAssertEqual(followingStore.entries.map(\.hasUnreadUpdate), [true, false, false])

        // Refresh: page 1 succeeds, portal fails -> last successful unread snapshot & ordering for same account must be preserved.
        await followingStore.refresh()
        XCTAssertEqual(followingStore.entries.map(\.mid), [30, 10, 20])
        XCTAssertEqual(followingStore.entries.map(\.hasUnreadUpdate), [true, false, false])

        // Logout clears preserved snapshot immediately.
        try session.logout()
        followingStore.reconfigure(api: api, libraryStore: store, sessionStore: session)
        XCTAssertTrue(followingStore.entries.isEmpty)
    }

    func testPullRefreshWhileFilteringSingleUPPreservesSelectedUPAndUpdatesUnreadOrdering() async throws {
        await BiliAPIResponseMemoryCache.shared.clear()
        let recorder = DynamicFollowingRequestRecorder()
        let portalPhase = DynamicFollowingAttemptCounter()
        let feedPhase = DynamicFollowingAttemptCounter()
        DynamicFollowingMockURLProtocol.install { request in
            recorder.record(request)
            let path = request.url?.path ?? ""
            let query = Self.queryValues(for: request)
            if path == "/x/relation/followings" {
                let body =
                    #"{"code":0,"data":{"list":[{"mid":101,"uname":"UP101"},{"mid":102,"uname":"UP102"},{"mid":103,"uname":"UP103"}],"total":3}}"#
                return Self.response(for: request, body: body)
            }
            if path == "/x/polymer/web-dynamic/v1/portal" {
                if portalPhase.next() == 1 {
                    return Self.response(
                        for: request,
                        body: #"{"code":0,"data":{"up_list":{"items":[{"mid":102,"uname":"UP102","has_update":true}]}}}"#)
                }
                return Self.response(
                    for: request,
                    body:
                        #"{"code":0,"data":{"up_list":{"items":[{"mid":102,"uname":"UP102","has_update":false},{"mid":103,"uname":"UP103","has_update":true}]}}}"#)
            }
            if path == "/x/polymer/web-dynamic/v1/feed/all", query["host_mid"] == "102" {
                let id = feedPhase.next() == 1 ? "dyn-102-v1" : "dyn-102-v2"
                let body =
                    "{\"code\":0,\"data\":{\"items\":[{\"id_str\":\"\(id)\",\"type\":\"DYNAMIC_TYPE_WORD\",\"modules\":{\"module_dynamic\":{\"desc\":{\"text\":\"UP102动态\"}}}}],\"has_more\":false}}"
                return Self.response(for: request, body: body)
            }
            return Self.response(for: request, body: #"{"code":0,"data":{"items":[],"has_more":false}}"#)
        }
        defer { DynamicFollowingMockURLProtocol.reset() }

        let (api, session, store) = try makeDependencies(cookieHeader: "SESSDATA=test-session; DedeUserID=1001")
        let holder = DynamicViewModelHolder(api: api, libraryStore: store, sessionStore: session)
        let followingStore = try XCTUnwrap(holder.followingListStore)

        // Initial load and filter by UP 102.
        await followingStore.loadInitialIfNeeded()
        await followingStore.waitForPendingTasks()
        XCTAssertEqual(followingStore.entries.map(\.mid), [102, 101, 103])
        XCTAssertEqual(followingStore.entries.map(\.hasUnreadUpdate), [true, false, false])

        holder.selectFeed(.up, hostMID: 102, api: api, libraryStore: store, sessionStore: session)
        let upModel = try XCTUnwrap(holder.viewModel)
        await upModel.loadInitial()
        XCTAssertEqual(upModel.items.map(\.id), ["dyn-102-v1"])

        // Pull-to-refresh via the production DynamicFeedScrollContent entry point.
        await DynamicFeedScrollContent.performPullRefresh(viewModel: upModel, followingListStore: followingStore)

        // Selected UP filter state is preserved while both UP 102 feed and portal unread order update.
        XCTAssertTrue(holder.viewModel === upModel)
        XCTAssertEqual(holder.viewModel?.query, DynamicFeedQuery(kind: .up, hostMID: 102))
        XCTAssertEqual(holder.selectionState.currentTarget, .uploader(mid: 102))
        XCTAssertEqual(upModel.items.map(\.id), ["dyn-102-v2"])
        XCTAssertEqual(followingStore.entries.map(\.mid), [103, 101, 102])
        XCTAssertEqual(followingStore.entries.map(\.hasUnreadUpdate), [true, false, false])

        let feedRequests = recorder.requests.filter { $0.url?.path == "/x/polymer/web-dynamic/v1/feed/all" }
        XCTAssertEqual(feedRequests.count, 2)
        XCTAssertEqual(feedRequests.map { Self.queryValues(for: $0)["host_mid"] }, ["102", "102"])
        XCTAssertEqual(recorder.requests.filter { $0.url?.path == "/x/polymer/web-dynamic/v1/portal" }.count, 2)
    }

    func testTapClearsUnreadDotImmediatelyWithoutReorderingUntilNextPullRefreshAndPaginationPreservesPosition() throws {
        var engine = DynamicFollowingPaginationEngine(
            accountIdentityKey: "acct-1", isLoggedIn: true, pageSize: 4, maxPages: 10)
        let tokens = try XCTUnwrap(engine.beginRefresh())
        _ = engine.applyPage(
            token: tokens.pageToken,
            rawItems: [
                DynamicFollowingRawItem(mid: 10, name: "UP10", face: nil),
                DynamicFollowingRawItem(mid: 20, name: "UP20", face: nil),
                DynamicFollowingRawItem(mid: 30, name: "UP30", face: nil),
                DynamicFollowingRawItem(mid: 40, name: "UP40", face: nil),
            ],
            total: 7)
        XCTAssertTrue(
            engine.applyPortal(
                token: tokens.portalToken,
                portalItems: [
                    DynamicFollowingPortalUnreadItem(mid: 20, hasUpdate: true),
                    DynamicFollowingPortalUnreadItem(mid: 40, hasUpdate: true),
                    DynamicFollowingPortalUnreadItem(mid: 60, hasUpdate: true),
                ]))
        XCTAssertEqual(engine.entries.map(\.mid), [20, 40, 10, 30])
        XCTAssertEqual(engine.entries.map(\.hasUnreadUpdate), [true, true, false, false])

        // Tapping unread UP 20 clears its red dot immediately while preserving order [20, 40, 10, 30].
        XCTAssertTrue(engine.acknowledgeUnreadOnTap(mid: 20))
        XCTAssertEqual(engine.entries.map(\.mid), [20, 40, 10, 30])
        XCTAssertEqual(engine.entries.map(\.hasUnreadUpdate), [false, true, false, false])
        // Repeated tap on already-cleared UP 20 or read UP 10 is a no-op and does not suppress UP 10.
        XCTAssertFalse(engine.acknowledgeUnreadOnTap(mid: 20))
        XCTAssertFalse(engine.acknowledgeUnreadOnTap(mid: 10))
        XCTAssertNil(engine.locallyAcknowledgedUnread[10])

        // Pagination (page 2) BEFORE pull-to-refresh must keep UP 20 in place (no mid-scroll jump)
        // while placing page 2's unread UP 60 into the unread group and preserving all users.
        let p2 = try XCTUnwrap(engine.makeNextPageToken())
        _ = engine.applyPage(
            token: p2,
            rawItems: [
                DynamicFollowingRawItem(mid: 50, name: "UP50", face: nil),
                DynamicFollowingRawItem(mid: 60, name: "UP60", face: nil),
                DynamicFollowingRawItem(mid: 70, name: "UP70", face: nil),
            ],
            total: 7)
        XCTAssertEqual(engine.entries.map(\.mid), [20, 40, 60, 10, 30, 50, 70])
        XCTAssertEqual(engine.entries.map(\.hasUnreadUpdate), [false, true, true, false, false, false, false])

        // Explicit refresh where server portal still returns stale has_update=true for UP 20:
        // UP 20 must NOT bounce back to unread and now reorders back to its canonical following position.
        let refresh = try XCTUnwrap(engine.beginRefresh())
        _ = engine.applyPage(
            token: refresh.pageToken,
            rawItems: [
                DynamicFollowingRawItem(mid: 10, name: "UP10", face: nil),
                DynamicFollowingRawItem(mid: 20, name: "UP20", face: nil),
                DynamicFollowingRawItem(mid: 30, name: "UP30", face: nil),
                DynamicFollowingRawItem(mid: 40, name: "UP40", face: nil),
            ],
            total: 4)
        XCTAssertTrue(
            engine.applyPortal(
                token: refresh.portalToken,
                portalItems: [
                    DynamicFollowingPortalUnreadItem(mid: 20, hasUpdate: true),
                    DynamicFollowingPortalUnreadItem(mid: 40, hasUpdate: true),
                ]))
        XCTAssertEqual(engine.entries.map(\.mid), [40, 10, 20, 30])
        XCTAssertEqual(engine.entries.map(\.hasUnreadUpdate), [true, false, false, false])
    }

    func testNewerDynamicIDRevivesTappedUploaderUnreadDotOnRefreshAndAccountSwitchResetsAcknowledgements() async throws {
        await BiliAPIResponseMemoryCache.shared.clear()
        let recorder = DynamicFollowingRequestRecorder()
        let allFeedPhase = DynamicFollowingAttemptCounter()
        DynamicFollowingMockURLProtocol.install { request in
            recorder.record(request)
            let path = request.url?.path ?? ""
            let query = Self.queryValues(for: request)
            if path == "/x/relation/followings" {
                let body =
                    #"{"code":0,"data":{"list":[{"mid":10,"uname":"UP10"},{"mid":20,"uname":"UP20"},{"mid":30,"uname":"UP30"}],"total":3}}"#
                return Self.response(for: request, body: body)
            }
            if path == "/x/polymer/web-dynamic/v1/portal" {
                // Server keeps has_update=true for UP 20 across refreshes (no mark-read write request).
                return Self.response(
                    for: request,
                    body:
                        #"{"code":0,"data":{"up_list":{"items":[{"mid":20,"uname":"UP20","has_update":true},{"mid":30,"uname":"UP30","has_update":true}]}}}"#)
            }
            if path == "/x/polymer/web-dynamic/v1/feed/all", query["host_mid"] == "20" {
                // Includes older pinned post (100) before newest post (500) to verify max numeric id_str selection.
                let body =
                    #"{"code":0,"data":{"items":[{"id_str":"100","type":"DYNAMIC_TYPE_WORD","modules":{"module_author":{"mid":20,"pub_ts":1700000100},"module_dynamic":{"desc":{"text":"置顶旧动态100"}}}},{"id_str":"500","type":"DYNAMIC_TYPE_WORD","modules":{"module_author":{"mid":20,"pub_ts":1700000500},"module_dynamic":{"desc":{"text":"UP20最新动态500"}}}}],"has_more":false}}"#
                return Self.response(for: request, body: body)
            }
            if path == "/x/polymer/web-dynamic/v1/feed/all" {
                switch allFeedPhase.next() {
                case 1:
                    // Refresh 1: still only post 500 for UP 20 -> stale portal must not revive dot.
                    return Self.response(
                        for: request,
                        body:
                            #"{"code":0,"data":{"items":[{"id_str":"500","type":"DYNAMIC_TYPE_WORD","modules":{"module_author":{"mid":20,"pub_ts":1700000500},"module_dynamic":{"desc":{"text":"UP20动态500"}}}}],"has_more":false}}"#)
                default:
                    // Refresh 2: UP 20 published genuinely newer post 600 -> dot revives and re-pins to top.
                    return Self.response(
                        for: request,
                        body:
                            #"{"code":0,"data":{"items":[{"id_str":"600","type":"DYNAMIC_TYPE_WORD","modules":{"module_author":{"mid":20,"pub_ts":1700000600},"module_dynamic":{"desc":{"text":"UP20新动态600"}}}}],"has_more":false}}"#)
                }
            }
            return Self.response(for: request, body: #"{"code":0,"data":{"items":[],"has_more":false}}"#)
        }
        defer { DynamicFollowingMockURLProtocol.reset() }

        let (api, session, store) = try makeDependencies(cookieHeader: "SESSDATA=acct-a; DedeUserID=1001")
        let holder = DynamicViewModelHolder(api: api, libraryStore: store, sessionStore: session)
        let followingStore = try XCTUnwrap(holder.followingListStore)
        let allModel = try XCTUnwrap(holder.viewModel)

        await followingStore.loadInitialIfNeeded()
        await followingStore.waitForPendingTasks()
        XCTAssertEqual(followingStore.entries.map(\.mid), [20, 30, 10])
        XCTAssertEqual(followingStore.entries.map(\.hasUnreadUpdate), [true, true, false])

        // Tapping UP 20 via selectFeed immediately clears dot while keeping order [20, 30, 10].
        holder.selectFeed(.up, hostMID: 20, api: api, libraryStore: store, sessionStore: session)
        XCTAssertEqual(followingStore.entries.map(\.mid), [20, 30, 10])
        XCTAssertEqual(followingStore.entries.map(\.hasUnreadUpdate), [false, true, false])

        let up20Model = try XCTUnwrap(holder.viewModel)
        await up20Model.loadInitial()
        XCTAssertEqual(up20Model.items.map(\.idStr), ["100", "500"])
        followingStore.observeDynamicItems(up20Model.items, forHostMID: 20, reordersIfUnreadChanged: false)
        // Still no reorder before pull-to-refresh.
        XCTAssertEqual(followingStore.entries.map(\.mid), [20, 30, 10])
        XCTAssertEqual(followingStore.entries.map(\.hasUnreadUpdate), [false, true, false])

        // Return to All Dynamics and pull-to-refresh (Refresh 1): no newer post -> UP 20 stays read & reorders down.
        holder.selectFeed(.all, hostMID: nil, api: api, libraryStore: store, sessionStore: session)
        await DynamicFeedScrollContent.performPullRefresh(viewModel: allModel, followingListStore: followingStore)
        XCTAssertEqual(allModel.items.map(\.idStr), ["500"])
        XCTAssertEqual(followingStore.entries.map(\.mid), [30, 10, 20])
        XCTAssertEqual(followingStore.entries.map(\.hasUnreadUpdate), [true, false, false])

        // Pull-to-refresh again (Refresh 2): UP 20 published post 600 > 500 -> red dot returns and UP 20 re-pins.
        await DynamicFeedScrollContent.performPullRefresh(viewModel: allModel, followingListStore: followingStore)
        XCTAssertEqual(allModel.items.map(\.idStr), ["600"])
        XCTAssertEqual(followingStore.entries.map(\.mid), [20, 30, 10])
        XCTAssertEqual(followingStore.entries.map(\.hasUnreadUpdate), [true, true, false])

        // Confirm zero server write requests (all HTTP methods are GET).
        XCTAssertTrue(recorder.requests.allSatisfy { ($0.httpMethod ?? "GET") == "GET" })

        // Account switch isolates acknowledgements: tapping UP 20 under account A never leaks to account B.
        followingStore.markUploaderReadOnTap(mid: 20)
        XCTAssertEqual(followingStore.entries.map(\.hasUnreadUpdate), [false, true, false])
        try session.saveLoginCookies(["SESSDATA": "acct-b", "DedeUserID": "2002"], credentialKind: .web)
        followingStore.reconfigure(api: api, libraryStore: store, sessionStore: session)
        await followingStore.loadInitialIfNeeded()
        await followingStore.waitForPendingTasks()
        XCTAssertEqual(followingStore.entries.map(\.mid), [20, 30, 10])
        XCTAssertEqual(followingStore.entries.map(\.hasUnreadUpdate), [true, true, false])
    }

    func testStaleAllFeedMarker100AndPersonalFirstPage101DoesNotRelightSameRead() {
        var engine = DynamicFollowingPaginationEngine()
        engine.resetForAccount(accountIdentityKey: "acct-p1a", isLoggedIn: true)
        let tokens = engine.beginRefresh()!
        _ = engine.applyPage(
            token: tokens.pageToken,
            rawItems: [
                DynamicFollowingRawItem(mid: 10, name: "Read10", face: nil),
                DynamicFollowingRawItem(mid: 20, name: "Unread20", face: nil),
                DynamicFollowingRawItem(mid: 30, name: "Unread30", face: nil),
            ],
            total: 3,
            currentAccountIdentityKey: "acct-p1a")
        _ = engine.applyPortal(
            token: tokens.portalToken,
            portalItems: [
                DynamicFollowingPortalUnreadItem(mid: 20, hasUpdate: true),
                DynamicFollowingPortalUnreadItem(mid: 30, hasUpdate: true),
            ],
            currentAccountIdentityKey: "acct-p1a")

        // All-feed initially observed older card ID=100 for UP 20.
        _ = engine.observeEventMarkers(
            [20: DynamicFollowingUnreadEventMarker(dynamicID: "100", pubTS: 100)],
            currentlyViewingMID: nil,
            reordersIfUnreadChanged: false)

        // User taps UP 20 -> dot clears in place, waiting to seal against UP 20's personal first page.
        XCTAssertTrue(engine.acknowledgeUnreadOnTap(mid: 20))
        XCTAssertEqual(engine.entries.map(\.mid), [20, 30, 10])
        XCTAssertEqual(engine.entries.map(\.hasUnreadUpdate), [false, true, false])

        // Even if a non-refresh all-feed observation delivers 101 before personal page completes,
        // it must NOT re-light the same read cycle.
        XCTAssertFalse(
            engine.observeEventMarkers(
                [20: DynamicFollowingUnreadEventMarker(dynamicID: "101", pubTS: 101)],
                currentlyViewingMID: nil,
                reordersIfUnreadChanged: false,
                isExplicitRefresh: false))
        XCTAssertEqual(engine.entries.map(\.hasUnreadUpdate), [false, true, false])

        // UP 20 personal first page returns 101 -> seals baseline to 101 and stays read.
        XCTAssertFalse(
            engine.observeEventMarkers(
                [20: DynamicFollowingUnreadEventMarker(dynamicID: "101", pubTS: 101)],
                currentlyViewingMID: 20,
                reordersIfUnreadChanged: false,
                isExplicitRefresh: false))
        XCTAssertEqual(engine.entries.map(\.hasUnreadUpdate), [false, true, false])

        // Returning to all-feed seeing 101 (even on explicit pull-refresh) keeps UP 20 read.
        let r1 = engine.beginRefresh()!
        _ = engine.applyPortal(
            token: r1.portalToken,
            portalItems: [
                DynamicFollowingPortalUnreadItem(mid: 20, hasUpdate: true),
                DynamicFollowingPortalUnreadItem(mid: 30, hasUpdate: true),
            ],
            currentAccountIdentityKey: "acct-p1a")
        _ = engine.observeEventMarkers(
            [20: DynamicFollowingUnreadEventMarker(dynamicID: "101", pubTS: 101)],
            currentlyViewingMID: nil,
            reordersIfUnreadChanged: true,
            isExplicitRefresh: true)
        XCTAssertEqual(engine.entries.map(\.mid), [30, 10, 20])
        XCTAssertEqual(engine.entries.map(\.hasUnreadUpdate), [true, false, false])

        // Genuinely newer post 102 > 101 revives UP 20's red dot and re-pins it to top on refresh.
        let r2 = engine.beginRefresh()!
        _ = engine.applyPortal(
            token: r2.portalToken,
            portalItems: [
                DynamicFollowingPortalUnreadItem(mid: 20, hasUpdate: true),
                DynamicFollowingPortalUnreadItem(mid: 30, hasUpdate: true),
            ],
            currentAccountIdentityKey: "acct-p1a")
        XCTAssertTrue(
            engine.observeEventMarkers(
                [20: DynamicFollowingUnreadEventMarker(dynamicID: "102", pubTS: 102)],
                currentlyViewingMID: nil,
                reordersIfUnreadChanged: true,
                isExplicitRefresh: true))
        XCTAssertEqual(engine.entries.map(\.mid), [20, 30, 10])
        XCTAssertEqual(engine.entries.map(\.hasUnreadUpdate), [true, true, false])
    }

    @MainActor
    func testCoordinatedPullRefreshPortalFirstCompletionOrderDoesNotLoseFinalReorder() async throws {
        await BiliAPIResponseMemoryCache.shared.clear()
        let feedPhase = DynamicFollowingAttemptCounter()
        DynamicFollowingMockURLProtocol.install { request in
            let path = request.url?.path ?? ""
            if path == "/x/relation/followings" {
                return Self.response(
                    for: request,
                    body:
                        #"{"code":0,"data":{"list":[{"mid":10,"uname":"Read10"},{"mid":20,"uname":"Unread20"},{"mid":30,"uname":"Unread30"}],"total":3}}"#)
            }
            if path == "/x/polymer/web-dynamic/v1/portal" {
                return Self.response(
                    for: request,
                    body:
                        #"{"code":0,"data":{"up_list":{"items":[{"mid":20,"uname":"Unread20","has_update":true},{"mid":30,"uname":"Unread30","has_update":true}]}}}"#)
            }
            if path == "/x/polymer/web-dynamic/v1/feed/all" {
                switch feedPhase.next() {
                case 1, 2:
                    return Self.response(
                        for: request,
                        body:
                            #"{"code":0,"data":{"items":[{"id_str":"500","type":"DYNAMIC_TYPE_WORD","modules":{"module_author":{"mid":20,"pub_ts":500},"module_dynamic":{"desc":{"text":"UP20动态500"}}}}],"has_more":false}}"#)
                default:
                    return Self.response(
                        for: request,
                        body:
                            #"{"code":0,"data":{"items":[{"id_str":"600","type":"DYNAMIC_TYPE_WORD","modules":{"module_author":{"mid":20,"pub_ts":600},"module_dynamic":{"desc":{"text":"UP20新动态600"}}}}],"has_more":false}}"#)
                }
            }
            return Self.response(for: request, body: #"{"code":0,"data":{"items":[],"has_more":false}}"#)
        }
        defer { DynamicFollowingMockURLProtocol.reset() }

        let (api, session, store) = try makeDependencies(cookieHeader: "SESSDATA=acct-p1b; DedeUserID=3003")
        let holder = DynamicViewModelHolder(api: api, libraryStore: store, sessionStore: session)
        let followingStore = try XCTUnwrap(holder.followingListStore)
        let allModel = try XCTUnwrap(holder.viewModel)

        await followingStore.loadInitialIfNeeded()
        await followingStore.waitForPendingTasks()
        followingStore.markUploaderReadOnTap(mid: 20)
        // Seal UP 20 baseline at 500 via personal first screen, then pull-refresh so UP 20 moves down to read group.
        await allModel.loadInitial()
        XCTAssertEqual(allModel.items.map(\.idStr), ["500"])
        followingStore.observeDynamicItems(allModel.items, forHostMID: 20, reordersIfUnreadChanged: false)
        await DynamicFeedScrollContent.performPullRefresh(viewModel: allModel, followingListStore: followingStore)
        XCTAssertEqual(followingStore.entries.map(\.mid), [30, 10, 20])
        XCTAssertEqual(followingStore.entries.map(\.hasUnreadUpdate), [true, false, false])

        // Exact Astra NO-GO completion order:
        // 1) Followings page + portal finish FIRST (UP 20 still acknowledged at 500 -> stays in read section [30, 10, 20]).
        // 2) Feed refresh finishes SECOND with 600 > 500, and SwiftUI .onChange(itemsRevision) fires with
        //    reordersIfUnreadChanged: false, isExplicitRefresh: false. Non-explicit observation must ONLY record
        //    marker baseline without clearing the tap ack or leaving a lit dot at the bottom.
        // 3) Single explicit refresh merge revives UP 20 AND stably reorders it to top [20, 30, 10].
        await followingStore.refresh()
        XCTAssertEqual(followingStore.entries.map(\.mid), [30, 10, 20])
        XCTAssertEqual(followingStore.entries.map(\.hasUnreadUpdate), [true, false, false])

        await allModel.refresh()
        XCTAssertEqual(allModel.items.map(\.idStr), ["600"])
        // Simulate unguarded .onChange(itemsRevision) firing right after feed refresh before final refresh merge:
        followingStore.observeDynamicItems(
            allModel.items, forHostMID: nil, reordersIfUnreadChanged: false, isExplicitRefresh: false)
        XCTAssertEqual(followingStore.entries.map(\.mid), [30, 10, 20])
        XCTAssertEqual(
            followingStore.entries.map(\.hasUnreadUpdate), [true, false, false],
            "Non-explicit observation must only record baseline and never clear tap ack prematurely")

        // Final explicit refresh merge revives UP 20 and stably partitions unread ahead of read.
        followingStore.observeDynamicItems(
            allModel.items, forHostMID: nil, reordersIfUnreadChanged: true, isExplicitRefresh: true)
        XCTAssertEqual(followingStore.entries.map(\.mid), [20, 30, 10])
        XCTAssertEqual(followingStore.entries.map(\.hasUnreadUpdate), [true, true, false])
    }

    private func makeDependencies(cookieHeader: String) throws -> (BiliAPIClient, SessionStore, LibraryStore) {
        let suite = "DynamicFollowingListTests.\(UUID().uuidString)"
        let keychain = KeychainStore.inMemory(service: suite)
        let cookieValues = cookieHeader.split(separator: ";").reduce(into: [String: String]()) { values, item in
            let parts = item.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { return }
            values[String(parts[0]).trimmingCharacters(in: .whitespaces)] = String(parts[1]).trimmingCharacters(
                in: .whitespaces)
        }
        try keychain.save(cookieHeader, for: "LOGIN_COOKIE_HEADER")
        try keychain.save(cookieValues["SESSDATA"] ?? "", for: "SESSDATA")
        try keychain.save(LoginCredentialKind.web.rawValue, for: "LOGIN_CREDENTIAL_KIND")
        let session = SessionStore(keychain: keychain)
        if cookieValues["DedeUserID"] != nil {
            try session.saveLoginCookies(cookieValues, credentialKind: .web)
        }
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let store = LibraryStore(userDefaults: defaults)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DynamicFollowingMockURLProtocol.self]
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        let urlSession = URLSession(configuration: config)
        let api = BiliAPIClient(
            session: urlSession, sessionStore: session, libraryStore: store,
            homeRecommendDiagnosticsStore: .shared)
        return (api, session, store)
    }

    private nonisolated static func queryValues(for request: URLRequest) -> [String: String] {
        guard let url = request.url, let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return [:]
        }
        return (components.queryItems ?? []).reduce(into: [String: String]()) { result, item in
            result[item.name] = item.value ?? ""
        }
    }

    private nonisolated static func response(for request: URLRequest, body: String) -> (HTTPURLResponse, Data) {
        let http = HTTPURLResponse(
            url: request.url ?? URL(string: "https://api.bilibili.com")!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"])!
        return (http, Data(body.utf8))
    }
}

private final class DynamicFollowingRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [URLRequest] = []
    var requests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
    func record(_ request: URLRequest) {
        lock.lock()
        storage.append(request)
        lock.unlock()
    }
}

private final class DynamicFollowingAttemptCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }
}

private final class DynamicFollowingMockURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    private static let state = HandlerState()
    static func install(_ handler: @escaping Handler) { state.install(handler) }
    static func reset() { state.reset() }
    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "api.bilibili.com"
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let result = try Self.state.currentHandler()(request)
            client?.urlProtocol(self, didReceive: result.0, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: result.1)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
    override func stopLoading() {}

    private final class HandlerState: @unchecked Sendable {
        private let lock = NSLock()
        private var handler: Handler?
        func install(_ handler: @escaping Handler) {
            lock.lock()
            self.handler = handler
            lock.unlock()
        }
        func reset() {
            lock.lock()
            handler = nil
            lock.unlock()
        }
        func currentHandler() throws -> Handler {
            lock.lock()
            let current = handler
            lock.unlock()
            guard let current else { throw URLError(.badServerResponse) }
            return current
        }
    }
}
