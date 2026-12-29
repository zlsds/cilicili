import XCTest
@testable import CiliciliMac

final class ContentAccountPolicyTests: XCTestCase {
    @MainActor func testRestoredFeedDoesNotBecomeAnErrorOrDisablePagination() {
        let state=WindowState()
        let row=Movie(bvid:"BV17x411w7KC",title:"cached",pic:nil,owner:nil)
        state.listing=[row];state.canLoadMore=false
        state.applyBrowseFailure("fixture offline",restoredRecommendation:true)
        XCTAssertEqual(state.listing.map(\.bvid),[row.bvid])
        XCTAssertTrue(state.canLoadMore)
        XCTAssertNil(state.listIssue)
        state.applyBrowseFailure("explicit retry failed",restoredRecommendation:false)
        XCTAssertEqual(state.listIssue,"explicit retry failed")
    }

    func testSharedAccountLibraryPayloadsAndCursor() throws {
        let historyJSON = #"{"list":[{"title":"样本","history":{"bvid":"BV17x411w7KC","oid":1024,"cid":55,"business":"archive"},"duration":120,"progress":22,"view_at":1700000000}],"cursor":{"max":1024,"view_at":1700000000}}"#
        let data = try JSONDecoder.bili.decode(DynamicJSONValue.self, from: Data(historyJSON.utf8))
        let page = SharedAccountLibraryRequests.historyPage(payload: data, cursor: nil)
        XCTAssertEqual(page.entries.first?.bvid, "BV17x411w7KC")
        XCTAssertEqual(page.entries.first?.cid, 55)
        XCTAssertEqual(page.entries.first?.resumeTime, 22)
        XCTAssertEqual(page.nextHistoryCursor, AccountHistoryCursor(max: 1024, viewAt: 1700000000))
        XCTAssertTrue(page.hasMore)
        XCTAssertFalse(SharedAccountLibraryRequests.historyPage(payload: data, cursor: page.nextHistoryCursor).hasMore)
        XCTAssertEqual(SharedAccountLibraryRequests.historyQuery(cursor: page.nextHistoryCursor, pageSize: 20)["max"], "1024")
        let folderJSON = #"{"medias":[{"bvid":"BV17x411w7KC","title":"收藏","id":1024,"duration":120}]}"#
        let folder = try JSONDecoder.bili.decode(DynamicJSONValue.self, from: Data(folderJSON.utf8))
        XCTAssertEqual(folder.accountVideoEntries.first?.title, "收藏")
        XCTAssertEqual(SharedAccountLibraryRequests.folderQuery(folderID: 9, page: 2, pageSize: 20)["media_id"], "9")
        XCTAssertEqual(SharedAccountLibraryRequests.folderQuery(folderID: 9, page: 2, pageSize: 20)["pn"], "2")
    }

    @MainActor func testMacHistoryIncognitoBlocksExistingWriteLease() throws {
        let account = try makeTwoAccounts()
        let catalog = DesktopCatalog(account: account)
        let suite = "CiliciliMacTests.Privacy.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let history = MacLocalHistory(catalog: catalog, defaults: defaults)
        let scope = try XCTUnwrap(history.writeScope)
        let movie = Movie(bvid: "BV17x411w7KC", title: "样本", pic: nil, owner: nil)
        defaults.set(true, forKey: CiliPrivacyStorage.incognito)
        XCTAssertNil(history.writeScope)
        XCTAssertFalse(history.record(movie: movie, cid: 55, playbackID: UUID(), scope: scope))
        XCTAssertTrue(history.entries.isEmpty)
    }

    @MainActor func testV3HistoryUsesItsOriginalOwnerWhenRolesChange() throws {
        let account = try makeTwoAccounts()
        let catalog = DesktopCatalog(account: account)
        let suite = "CiliciliMacTests.History.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let history = MacLocalHistory(catalog: catalog, defaults: defaults)
        let movie = Movie(bvid: "BV17x411w7KC", title: "旧记录", pic: nil, owner: nil)
        let main = MacHistoryEntry(movie: movie, cid: 11, playbackID: UUID(), elapsed: 20, duration: 100)
        let playback = MacHistoryEntry(movie: movie, cid: 22, playbackID: UUID(), elapsed: 40, duration: 100)
        let guest = MacHistoryEntry(movie: movie, cid: 33, playbackID: UUID(), elapsed: 60, duration: 100)
        let playbackData = try JSONEncoder().encode([playback])
        let guestData = try JSONEncoder().encode([guest])
        defaults.set(try JSONEncoder().encode([main]), forKey: "mac.viewingHistory.v3.101")
        defaults.set(playbackData, forKey: "mac.viewingHistory.v3.202")
        defaults.set(guestData, forKey: "mac.viewingHistory.v3.guest")

        XCTAssertEqual(catalog.snapshot(.playback).accountMID, 202)
        XCTAssertEqual(history.entries, [main])
        let mainScope = try XCTUnwrap(history.writeScope)
        XCTAssertEqual(mainScope.credential.accountMID, 101)
        let playbackID = UUID()
        XCTAssertFalse(history.record(movie: movie, cid: 11, playbackID: playbackID,
                                      scope: catalog.requestScope(.historyRead)))
        XCTAssertTrue(history.record(movie: movie, cid: 11, playbackID: playbackID, scope: mainScope))
        XCTAssertFalse(history.saveProgress(bvid: movie.bvid, cid: 11, playbackID: main.playbackID,
                                            elapsed: 30, duration: 100, scope: mainScope))
        XCTAssertTrue(history.saveProgress(bvid: movie.bvid, cid: 11, playbackID: playbackID,
                                           elapsed: 35, duration: 100, scope: mainScope))
        let updatedMain = history.entries
        XCTAssertEqual(updatedMain.first?.elapsed, 35)
        XCTAssertEqual(defaults.data(forKey: "mac.viewingHistory.v3.202"), playbackData)

        try account.setHistoryAccountPolicy(.playback)
        XCTAssertEqual(history.entries, [playback])
        let playbackScope = try XCTUnwrap(history.writeScope)
        XCTAssertEqual(playbackScope.credential.accountMID, 202)
        XCTAssertFalse(history.record(movie: movie, cid: 11, playbackID: UUID(), scope: mainScope))

        try account.setHistoryAccountPolicy(.disabled)
        XCTAssertFalse(catalog.snapshot(.historyWrite).isPurposeEnabled)
        XCTAssertNil(history.writeScope)
        XCTAssertEqual(history.entries, updatedMain)
        XCTAssertFalse(history.saveProgress(bvid: movie.bvid, cid: 22, playbackID: playback.playbackID,
                                            elapsed: 55, duration: 100, scope: playbackScope))
        XCTAssertFalse(history.record(movie: movie, cid: 99, playbackID: UUID(), scope: playbackScope))
        XCTAssertEqual(defaults.data(forKey: "mac.viewingHistory.v3.202"), playbackData)
        XCTAssertEqual(defaults.data(forKey: "mac.viewingHistory.v3.guest"), guestData)

        try account.selectMainAccount(mid: 202)
        XCTAssertEqual(history.entries, [playback])
        XCTAssertNil(history.writeScope)
        try account.logout()
        XCTAssertEqual(history.entries, [guest])
        XCTAssertNil(history.writeScope)
    }

    @MainActor func testRecommendationSnapshotFollowsMainAndRejectsStaleAuth() throws {
        let account = try makeTwoAccounts()
        let suite="CiliciliMacTests.RecommendSource.\(UUID())"
        let defaults=try XCTUnwrap(UserDefaults(suiteName:suite))
        defer{defaults.removePersistentDomain(forName:suite)}
        defaults.set(HomeRecommendFeedSourcePreference.web.rawValue,forKey:HomeRecommendFeedSourcePreference.storageKey)
        let catalog = DesktopCatalog(account:account,recommendationDefaults:defaults)
        let first = catalog.snapshot(.main)
        let context = try XCTUnwrap(catalog.recommendationSnapshotContext(expectedAuth: first))
        XCTAssertEqual(context.accountIdentityKey, account.recommendCacheIdentityKey(guestModeEnabled: false))
        XCTAssertEqual(context.accountIdentityKey, "mid-101|login-web")
        XCTAssertEqual(context.recommendSource, .web)
        XCTAssertNil(catalog.recommendationSnapshotContext(expectedAuth: catalog.snapshot(.playback)))

        try account.selectMainAccount(mid: 202)
        XCTAssertNil(catalog.recommendationSnapshotContext(expectedAuth: first))
        XCTAssertEqual(catalog.recommendationSnapshotContext()?.accountIdentityKey, "mid-202|login-web")
        try account.logout()
        XCTAssertNil(catalog.recommendationSnapshotContext(expectedAuth: first))
        XCTAssertTrue(try XCTUnwrap(catalog.recommendationSnapshotContext()).accountIdentityKey.hasPrefix("anon-"))
        XCTAssertFalse(RecommendationSnapshotIdentity.mayPersist(guestModeEnabled: false, key: "auth-cookie|login-web"))
    }

    func testDynamicFollowingQueryRequiresAnAuthenticatedMID() {
        XCTAssertEqual(BiliContentEndpoint.dynamicFollowingsPath, "/x/relation/followings")
        XCTAssertEqual(BiliContentEndpoint.dynamicFollowingsQuery(isLoggedIn: true, accountMID: 202, page: 0),
                       ["vmid": "202", "pn": "1", "ps": "50", "order": "desc", "order_type": "attention"])
        XCTAssertEqual(BiliContentEndpoint.dynamicFollowingsQuery(isLoggedIn: true, accountMID: 202, page: 3)?["pn"], "3")
        XCTAssertNil(BiliContentEndpoint.dynamicFollowingsQuery(isLoggedIn: true, accountMID: nil, page: 1))
        XCTAssertNil(BiliContentEndpoint.dynamicFollowingsQuery(isLoggedIn: true, accountMID: 0, page: 1))
        XCTAssertNil(BiliContentEndpoint.dynamicFollowingsQuery(isLoggedIn: false, accountMID: 202, page: 1))
    }

    func testCommentChannelEligibility() {
        XCTAssertTrue(BiliCommentChannelPolicy.canUseGRPC(guestModeEnabled: true, hasAppAccessKey: false,
                                                          hasWebSessionCookie: true))
        XCTAssertTrue(BiliCommentChannelPolicy.canUseGRPC(guestModeEnabled: false, hasAppAccessKey: true,
                                                          hasWebSessionCookie: true))
        XCTAssertTrue(BiliCommentChannelPolicy.canUseGRPC(guestModeEnabled: false, hasAppAccessKey: false,
                                                          hasWebSessionCookie: false))
        XCTAssertFalse(BiliCommentChannelPolicy.canUseGRPC(guestModeEnabled: false, hasAppAccessKey: false,
                                                           hasWebSessionCookie: true))
    }

    func testCommentFallbackIsLimitedToTheFirstPage() throws {
        typealias Policy = BiliCommentChannelPolicy
        let first = Policy.Page.first
        XCTAssertEqual(first.channel(grpcEligible: true), .grpc)
        XCTAssertEqual(first.channel(grpcEligible: false), .web)
        XCTAssertTrue(first.webFallbackAllowed(after: .grpc))
        XCTAssertFalse(first.webFallbackAllowed(after: .web))

        let offset = " opaque offset "
        let grpc = try XCTUnwrap(Policy.Cursor(channel: .grpc, offset: offset))
        let web = try XCTUnwrap(Policy.Cursor(channel: .web, offset: offset))
        XCTAssertNotEqual(grpc, web)
        XCTAssertEqual(grpc.offset, offset)
        XCTAssertNil(Policy.Cursor(channel: .web, offset: " \n"))
        XCTAssertEqual(Policy.Page.continuation(grpc).channel(grpcEligible: true), .grpc)
        XCTAssertNil(Policy.Page.continuation(grpc).channel(grpcEligible: false))
        XCTAssertEqual(Policy.Page.continuation(web).channel(grpcEligible: true), .web)
        XCTAssertEqual(Policy.Page.continuation(web).channel(grpcEligible: false), .web)
        XCTAssertFalse(Policy.Page.continuation(grpc).webFallbackAllowed(after: .grpc))
        XCTAssertFalse(Policy.Page.continuation(web).webFallbackAllowed(after: .web))
    }

    @MainActor private func makeTwoAccounts() throws -> SessionStore {
        let account = SessionStore(keychain: .inMemoryOnly(service: "CiliciliMacTests.\(UUID())"))
        try account.saveLoginCookies(["SESSDATA": "fixture-a", "DedeUserID": "101"], credentialKind: .web)
        try account.saveLoginCookies(["SESSDATA": "fixture-b", "DedeUserID": "202"], credentialKind: .web)
        try account.selectMainAccount(mid: 101)
        try account.selectPlaybackAccount(mid: 202)
        return account
    }
}
