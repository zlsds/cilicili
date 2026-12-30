import Foundation
import XCTest
@testable import CiliciliMac

final class MacVideoDetailTests: XCTestCase {
    private let aid = 170001
    private let bvid = "BV17x411w7KC"

    @MainActor func testRelatedNavigationReturnsBThenAWithCIDProgressAndIntent() throws {
        let catalog = try makeCatalog(responses: [:])
        let auth = catalog.snapshot()
        let a = Movie(bvid:"BVFixtureA",title:"A",pic:nil,owner:nil)
        let b = Movie(bvid:"BVFixtureB",title:"B",pic:nil,owner:nil)
        let aID = UUID(), bID = UUID()
        var stack = MacRelatedReturnStack()
        stack.push(.init(mediaID:aID,movie:a,cid:101,seconds:29,wantsPlayback:true,rate:1.5,auth:auth))
        stack.push(.init(mediaID:bID,movie:b,cid:202,seconds:7,wantsPlayback:false,rate:1,auth:auth))
        stack.updatePosition(mediaID:aID,seconds:30)
        let returningB = try XCTUnwrap(stack.pop(auth:auth))
        XCTAssertEqual(returningB.movie.bvid,b.bvid)
        XCTAssertEqual(returningB.cid,202)
        XCTAssertEqual(returningB.seconds,7)
        XCTAssertFalse(returningB.wantsPlayback)
        stack.updatePosition(mediaID:bID,seconds:999) // retired callback cannot mutate A
        let returningA = try XCTUnwrap(stack.pop(auth:auth))
        XCTAssertEqual(returningA.movie.bvid,a.bvid)
        XCTAssertEqual(returningA.cid,101)
        XCTAssertEqual(returningA.seconds,30)
        XCTAssertTrue(returningA.wantsPlayback)
        XCTAssertEqual(returningA.rate,1.5)
        XCTAssertNil(stack.pop(auth:auth))
    }

    @MainActor func testRelatedNavigationAccountOrExplicitCloseClearsAllLogicalRoutes() throws {
        let catalog = try makeCatalog(responses: [:])
        let auth = catalog.snapshot()
        let entry = MacRelatedReturnStack.Entry(mediaID:UUID(),movie:Movie(bvid:"BVFixtureA",title:"A",pic:nil,owner:nil),
            cid:101,seconds:1,wantsPlayback:true,rate:1,auth:auth)
        let newAuth = BiliAccountCredentialSnapshot(accountMID:auth.accountMID,cookieHeader:auth.cookieHeader,
            anonymousCookieHeader:auth.anonymousCookieHeader,accessKey:auth.accessKey,credentialKind:auth.credentialKind,
            isLoggedIn:auth.isLoggedIn,csrfToken:auth.csrfToken,version:auth.version+1,isPurposeEnabled:auth.isPurposeEnabled)
        var stack = MacRelatedReturnStack()
        for _ in 0..<40 { stack.push(entry) }
        XCTAssertEqual(stack.entries.count,40)
        XCTAssertNil(stack.pop(auth:newAuth))
        XCTAssertTrue(stack.entries.isEmpty)
        stack.push(entry)
        stack.clear()
        XCTAssertNil(stack.pop(auth:auth))
    }

    @MainActor func testInteractionStateMapsServerValuesToButtonsAndCoinLimit() async throws {
        let catalog = try makeCatalog(responses: [
            "/x/web-interface/archive/relation": #"{"code":0,"data":{"like":1,"coin":1,"favorite":true,"attention":true}}"#
        ])
        let auth = catalog.snapshot(.interaction)
        let state = try await catalog.videoInteractionState(aid: aid, bvid: bvid, expectedAuth: auth)

        XCTAssertTrue(state.isLiked)
        XCTAssertTrue(state.isFavorited)
        XCTAssertEqual(state.coinCount, 1)
        XCTAssertEqual(MacVideoAction.like.appearance(for: state).symbol, "hand.thumbsup.fill")
        XCTAssertEqual(MacVideoAction.coin.appearance(for: state).title, "已投币")
        XCTAssertEqual(MacVideoAction.coin.appearance(for: state).symbol, BiliCoinSymbol.filled)
        XCTAssertEqual(MacVideoAction.coin.appearance(for: nil).symbol, BiliCoinSymbol.outline)
        XCTAssertFalse(MacVideoAction.coin.appearance(for: nil).symbol.contains("bitcoin"))
        XCTAssertEqual(MacVideoAction.favorite.appearance(for: state).symbol, "star.fill")
        XCTAssertFalse(MacVideoAction.like.appearance(for: nil).isSelected)
        XCTAssertEqual(MacVideoAction.availableCoinCounts(for: .init()), [1, 2])
        XCTAssertEqual(MacVideoAction.availableCoinCounts(for: state), [1])
        XCTAssertEqual(MacVideoAction.availableCoinCounts(for: .init(coinCount: 2)), [])
        XCTAssertEqual(InteractionURLProtocol.requests.first?.query, ["aid": String(aid), "bvid": bvid])
    }

    @MainActor func testIncompleteRelationFallsBackToAllThreeReadEndpoints() async throws {
        let catalog = try makeCatalog(responses: [
            "/x/web-interface/archive/relation": #"{"code":0,"data":{}}"#,
            "/x/web-interface/archive/has/like": #"{"code":0,"data":0}"#,
            "/x/web-interface/archive/coins": #"{"code":0,"data":{"multiply":"2"}}"#,
            "/x/v2/fav/video/favoured": #"{"code":0,"data":{"favoured":1}}"#
        ])
        let auth = catalog.snapshot(.interaction)
        let state = try await catalog.videoInteractionState(aid: aid, bvid: bvid, expectedAuth: auth)
        XCTAssertEqual(state, .init(isLiked: false, coinCount: 2, isFavorited: true))
        XCTAssertEqual(InteractionURLProtocol.requests.count, 4)
        XCTAssertTrue(InteractionURLProtocol.requests.allSatisfy { $0.method == "GET" && $0.usesFixtureAccount })
    }

    @MainActor func testConfirmedLikeCoinAndFavoriteUseMobileWebContracts() async throws {
        let catalog = try makeCatalog(responses: [
            "/x/web-interface/archive/like": #"{"code":0}"#,
            "/x/web-interface/coin/add": #"{"code":0,"data":{"like":true}}"#,
            "/x/v3/fav/folder/created/list-all":
                #"{"code":0,"data":{"list":[{"id":7,"title":"收藏一","fav_state":1},{"id":19,"title":"收藏二","fav_state":0}]}}"#,
            "/x/v3/fav/resource/deal": #"{"code":0,"data":null}"#
        ])
        let auth = catalog.snapshot(.interaction)
        try await catalog.setVideoLike(aid: aid, liked: true, expectedAuth: auth)
        try await catalog.setVideoLike(aid: aid, liked: false, expectedAuth: auth)
        let liked = try await catalog.addVideoCoin(aid: aid, count: 2, selectLike: true, expectedAuth: auth)
        XCTAssertEqual(liked, true)

        let folders = try await catalog.favoriteFolders(aid: aid, expectedAuth: auth)
        XCTAssertEqual(folders.map(\.isFavorited), [true, false])
        try await catalog.setVideoFavorite(aid: aid, added: [19], removed: [7], expectedAuth: auth)
        try await catalog.setVideoFavorite(aid: aid, added: [], removed: [], expectedAuth: auth)

        let requests = InteractionURLProtocol.requests
        XCTAssertEqual(requests.map(\.method), ["POST", "POST", "POST", "GET", "POST"])
        XCTAssertEqual(requests[0].form["like"], "1")
        XCTAssertEqual(requests[1].form["like"], "2")
        XCTAssertEqual(requests[2].form["multiply"], "2")
        XCTAssertEqual(requests[2].form["select_like"], "1")
        XCTAssertEqual(requests[3].query, ["up_mid": "31001", "type": "2", "rid": String(aid)])
        XCTAssertEqual(requests[4].form["add_media_ids"], "19")
        XCTAssertEqual(requests[4].form["del_media_ids"], "7")
        XCTAssertTrue(requests.allSatisfy { $0.usesFixtureAccount })
        XCTAssertTrue(requests.filter { $0.method == "POST" }.allSatisfy { $0.hasFixtureCSRF })
    }

    @MainActor func testCoinVerificationIsReportedWithoutReplay() async throws {
        let catalog = try makeCatalog(responses: [
            "/x/web-interface/coin/add": #"{"code":-401,"data":{"ga_data":{"decisions":["verify_captcha_level2"]}}}"#
        ])
        do {
            _ = try await catalog.addVideoCoin(aid: aid, count: 1, selectLike: false,
                expectedAuth: catalog.snapshot(.interaction))
            XCTFail("Expected the server's verification failure")
        } catch BiliAPIError.api(let code, let message) {
            XCTAssertEqual(code, -401)
            XCTAssertTrue(message?.contains("安全验证") == true)
        }
        XCTAssertEqual(InteractionURLProtocol.requests.count, 1)
    }

    @MainActor func testGuestMissingCSRFForeignScopeAndInvalidCoinCountFailBeforeSending() async throws {
        let guest = try makeCatalog(responses: [:], login: .guest)
        let guestAuth = guest.snapshot(.interaction)
        XCTAssertNotNil(MacDetailInteractionContext(aid: aid, bvid: bvid, auth: guestAuth).mutationIssue)
        do {
            try await guest.setVideoLike(aid: aid, liked: true, expectedAuth: guestAuth)
            XCTFail("Guest mutation must not proceed")
        } catch BiliAPIError.missingSESSDATA {}

        let noCSRF = try makeCatalog(responses: [:], login: .missingCSRF)
        do {
            try await noCSRF.setCommentLike(aid: aid, rpid: 31, liked: true,
                expectedAuth: noCSRF.snapshot(.interaction))
            XCTFail("Missing CSRF must block the action")
        } catch BiliAPIError.missingCSRF {}

        let catalog = try makeCatalog(responses: [:])
        let old = catalog.snapshot(.interaction)
        do {
            _ = try await catalog.addVideoCoin(aid: aid, count: 3, selectLike: false, expectedAuth: old)
            XCTFail("Invalid coin quantity must not proceed")
        } catch CatalogError.rejected {}

        try catalog.account.saveLoginCookies(["SESSDATA": "fixture-other", "bili_jct": "fixture-csrf",
            "DedeUserID": "31002"], credentialKind: .web)
        try catalog.account.selectInteractionAccount(mid: 31002)
        do {
            try await catalog.setVideoLike(aid: aid, liked: false, expectedAuth: old)
            XCTFail("Stale credential scope must not proceed")
        } catch CatalogError.changedScope {}
        XCTAssertTrue(InteractionURLProtocol.requests.isEmpty)
    }

    @MainActor func testCommentSortRefreshThreadAndMutationsUseTheSameAccount() async throws {
        let catalog = try makeCatalog(responses: [
            "/x/v2/reply/main": #"{"code":0,"data":{"replies":[{"rpid_str":"21","action":1,"like":4}],"cursor":{"pagination_reply":{"next_offset":"opaque +"}}}}"#,
            "/x/v2/reply/reply":
                #"{"code":0,"data":{"root":{"rpid":21,"rcount":25},"page":{"num":2,"size":20,"count":25},"replies":[{"rpid":33}]}}"#,
            "/x/v2/reply/action": #"{"code":0}"#,
            "/x/v2/reply/add": #"{"code":0,"data":{"reply":{"rpid":34}}}"#
        ])
        let auth = catalog.snapshot(.interaction)
        let hot = try await catalog.commentsPage(aid: aid, sort: .hot, expectedAuth: auth)
        let latest = try await catalog.commentsPage(aid: aid, sort: .time, expectedAuth: auth)
        _ = try await catalog.commentsPage(aid: aid, sort: .time, expectedAuth: auth)
        _ = try await catalog.commentsPage(aid: aid, sort: .time,
            cursor: try XCTUnwrap(latest.nextOffset), expectedAuth: auth)
        let thread = try await catalog.commentReplies(aid: aid, rootID: 21, page: 2, sort: .hot, expectedAuth: auth)
        XCTAssertEqual(thread.root?.id, 21)
        XCTAssertEqual(thread.replies?.map(\.id), [33])
        XCTAssertFalse(thread.hasMoreReplies(requestedPage: 2, mergedCount: 21, addedCount: 1))
        var comment = try XCTUnwrap(hot.items.first)
        XCTAssertTrue(comment.isLiked)
        try await catalog.setCommentLike(aid: aid, rpid: comment.id, liked: false, expectedAuth: auth)
        comment.confirmLike(false)
        XCTAssertFalse(comment.isLiked)
        XCTAssertEqual(comment.like, 3)
        try await catalog.addComment(aid: aid, message: "  回复 + &  ", rootID: 21, parentID: 33, expectedAuth: auth)
        try await catalog.addComment(aid: aid, message: "评论", rootID: nil, parentID: nil, expectedAuth: auth)

        let requests = InteractionURLProtocol.requests
        XCTAssertEqual(requests.prefix(4).map { $0.query["mode"] }, ["3", "2", "2", "2"])
        XCTAssertEqual(requests[1].query, requests[2].query, "Refreshing starts at page one without changing the sort")
        XCTAssertEqual(requests[3].query["pagination_str"], #"{"offset":"opaque +"}"#)
        XCTAssertEqual(requests[4].query["root"], "21")
        XCTAssertEqual(requests[4].query["pn"], "2")
        XCTAssertEqual(requests[5].form["action"], "0")
        XCTAssertEqual(requests[6].form["root"], "21")
        XCTAssertEqual(requests[6].form["parent"], "33")
        XCTAssertEqual(requests[6].form["message"], "回复 + &")
        XCTAssertNil(requests[7].form["root"])
        XCTAssertNil(requests[7].form["parent"])
        XCTAssertTrue(requests.allSatisfy { $0.usesFixtureAccount })
    }

    @MainActor func testSignedOutCanReadCommentsAndClosedResponseIsAnError() async throws {
        let guest = try makeCatalog(responses: [
            "/x/v2/reply/main": #"{"code":0,"data":{"control":{"input_disable":1},"replies":[]}}"#,
            "/x/v2/reply/reply": #"{"code":12002,"message":"评论区已关闭"}"#
        ], login: .guest)
        let auth = guest.snapshot(.interaction)
        let page = try await guest.commentsPage(aid: aid, sort: .hot, expectedAuth: auth)
        XCTAssertTrue(page.items.isEmpty)
        XCTAssertTrue(page.inputDisabled)
        do {
            _ = try await guest.commentReplies(aid: aid, rootID: 21, page: 1, sort: .hot, expectedAuth: auth)
            XCTFail("A closed thread must be distinguishable from an empty thread")
        } catch BiliAPIError.api(let code, let message) {
            XCTAssertEqual(code, 12002)
            XCTAssertEqual(message, "评论区已关闭")
        }
        XCTAssertTrue(InteractionURLProtocol.requests.allSatisfy { $0.method == "GET" && !$0.usesFixtureAccount })
    }

    func testHeadingDecodesFullAuthorMetadataAndOlderHistory() throws {
        let json = #"{"cid":123,"title":"标题","owner":{"mid":"31001","name":"作者","face":"https://i0.hdslb.com/avatar.png"},"stat":{"view":4321,"like":57}}"#
        let details = try JSONDecoder.bili.decode(DesktopCatalog.Details.self, from: Data(json.utf8))
        XCTAssertEqual(details.title, "标题")
        XCTAssertEqual(details.owner?.name, "作者")
        XCTAssertEqual(details.owner?.face, "https://i0.hdslb.com/avatar.png")
        XCTAssertEqual(details.stat?.view, 4321)
        let old = #"{"bvid":"BV17x411w7KC","title":"历史","owner":{"name":"作者"}}"#
        let movie = try JSONDecoder.bili.decode(Movie.self, from: Data(old.utf8))
        XCTAssertEqual(movie.owner?.name, "作者")
        XCTAssertNil(movie.owner?.face)
    }

    func testBackAndHeadingLiveInTheToolbarWithoutTakingPlayerHeight() throws {
        let size = CGSize(width: 1081, height: 680)
        let split = MacPlayerDetailGeometry.resolve(size: size, fullscreen: false, tab: .overview)
        XCTAssertTrue(split.split)
        XCTAssertEqual(split.back.origin, .zero)
        XCTAssertEqual(split.back.minX, split.player.minX)
        XCTAssertTrue(split.back.isEmpty)
        XCTAssertEqual(split.player.minY, 0)
        XCTAssertEqual(split.comments.minY, split.player.minY)
        let compact = MacPlayerDetailGeometry.resolve(size: CGSize(width: 620, height: 510),
            fullscreen: false, tab: .comments)
        XCTAssertFalse(compact.split)
        XCTAssertEqual(compact.back.minX, compact.player.minX)
        XCTAssertGreaterThan(compact.comments.minY, compact.player.maxY)
        let fullscreen = MacPlayerDetailGeometry.resolve(size: size, fullscreen: true, tab: .overview)
        XCTAssertTrue(fullscreen.back.isEmpty)
        XCTAssertEqual(fullscreen.player, CGRect(origin: .zero, size: size))

        let desktop = try source("Desktop.swift")
        let detail = try block(in: desktop, after: "var detail: some View", before: "private var detailTabs")
        XCTAssertFalse(detail.contains("ToolbarItemGroup(placement: .navigation)"))
        XCTAssertTrue(detail.contains("sharedBackgroundVisibility(.hidden)"))
        XCTAssertTrue(detail.contains("MacVideoDetailHeading("))
        XCTAssertTrue(detail.contains("Button(action: state.popOrClose)"))
    }

    func testCommentHeaderKeepsSortAndCircularRefreshTogetherAndRelatedHasOnlyRetry() throws {
        let comments = try source("MacVideoComments.swift")
        XCTAssertTrue(comments.contains("CommentHeaderBar("))
        XCTAssertTrue(comments.contains("MacRefreshButton(title: \"刷新评论\""))
        XCTAssertFalse(comments.contains(".sheet(item:"))
        XCTAssertFalse(comments.contains("加载更多"))
        XCTAssertTrue(comments.contains("CommentReplyTreeBuilder.buildVisibleNodes"))
        let desktop = try source("Desktop.swift")
        let related = try block(in: desktop, after: "private var relatedContent", before: "private func commentsPane")
        XCTAssertFalse(related.contains("刷新"))
        XCTAssertFalse(related.contains("arrow.clockwise"))
        XCTAssertFalse(related.contains("MacRefreshButton"))
        XCTAssertTrue(related.contains("Button(\"重试\")"))
    }

    func testPaginationWaitsForActualTailAndRequestsEachPageOnlyOnce() {
        var gate = SharedCommentPageGate<Int>()
        XCTAssertFalse(gate.requestIfVisible(false, token: 2, canLoad: true))
        XCTAssertFalse(gate.requestIfVisible(true, token: 2, canLoad: false))
        XCTAssertTrue(gate.requestIfVisible(true, token: 2, canLoad: true))
        XCTAssertFalse(gate.requestIfVisible(true, token: 2, canLoad: true))
        XCTAssertFalse(gate.requestIfVisible(false, token: 3, canLoad: true))
        XCTAssertTrue(gate.requestIfVisible(true, token: 3, canLoad: true))
        XCTAssertFalse(gate.requestIfVisible(true, token: 3, canLoad: true))
    }

    func testSharedPreviewAndThreadHandleRealEmbeddedPayloadAndMissingParent() throws {
        let bytes = Data(#"{"rpid":1,"rcount":4,"replies":[{"rpid":2,"parent":1},{"rpid":3,"parent":2},{"rpid":4,"parent":99}]}"#.utf8)
        let row = try JSONDecoder.bili.decode(MacCommentPreview.self, from: bytes)
        let display = CommentInlineReplyExpandPolicy.resolve(embeddedReplies: row.replies, visibleReplyCount: 4, threshold: 2)
        XCTAssertEqual(display.visibleReplies.map(\.id), [2, 3])
        XCTAssertTrue(display.showsReplyCountAction)
        let tree = CommentReplyTreeBuilder.buildVisibleNodes(replies: row.replies, rootID: 1)
        XCTAssertEqual(tree.first { $0.id == 3 }?.depth, 1)
        XCTAssertEqual(tree.first { $0.id == 99 }?.placeholderReason, .deleted)
        XCTAssertEqual(tree.first { $0.id == 4 }?.parentID, 99)
    }

    func testCommentOwnerMIDIsForwardedToAuthorAndReplyPreview() throws {
        let comments = try source("MacVideoComments.swift")
        XCTAssertTrue(comments.contains("var commentFeedOwnerMID: Int? { currentDetail?.owner?.mid ?? current?.owner?.mid }"))
        XCTAssertTrue(comments.contains("private var contentOwnerMID: Int? {\n        state.commentFeedOwnerMID\n    }"))
        XCTAssertTrue(comments.contains("CommentAuthorIdentity(contentOwnerMID: contentOwnerMID,"))
        XCTAssertTrue(comments.contains("ReplyPreviewRow(contentOwnerMID: contentOwnerMID,"))
        XCTAssertTrue(comments.contains("contentOwnerMID: contentOwnerMID,"))
    }

    func testComposeResetSupersedesPendingThreadPagination() {
        var gate = MacCommentThreadRequestGate()
        guard let page2 = gate.begin(reset: false) else { return XCTFail("Expected pagination request") }
        XCTAssertNil(gate.begin(reset: false))
        guard let refresh = gate.begin(reset: true) else { return XCTFail("Expected reset request to supersede pagination") }
        XCTAssertNotEqual(page2, refresh)
        XCTAssertFalse(gate.isCurrent(page2))
        XCTAssertTrue(gate.isCurrent(refresh))
        gate.finish(page2)
        XCTAssertTrue(gate.isLoading)
        XCTAssertTrue(gate.isCurrent(refresh))
        gate.finish(refresh)
        XCTAssertFalse(gate.isLoading)
        XCTAssertNotNil(gate.begin(reset: false))
    }

    func testSuccessfulDirectResolutionClearsRelatedAncestorsOnlyAtOpenBoundary() throws {
        let desktop = try source("Desktop.swift")
        let submission = try block(in:desktop,after:"private func resolvePlaybackSubmission(",before:"// Independent content lanes.")
        // All three success paths (episode, season, normal video) must reset immediately
        // before open. Invalid/unsupported/cancelled/error paths cannot clear the stack.
        let directClears = submission.components(separatedBy:"self.relatedReturnStack.clear()").dropFirst()
        XCTAssertEqual(directClears.count,3)
        for suffix in directClears {
            XCTAssertTrue(suffix.trimmingCharacters(in:.whitespacesAndNewlines).hasPrefix("self.open(movie,preferredCID:"))
        }
    }
    func testSearchSubmissionAcceptsOnlyVideoRoutes() {
        let bv = "BV1LuUyzREoJ"
        let expected = BiliSearchSubmission.video(bvid: bv, aid: nil, page: nil, cid: nil)
        let samples: [(String, BiliSearchSubmission)] = [
            (bv, expected), (" bv1LuUyzREoJ ", expected),
            ("https://www.bilibili.com/video/" + bv, expected),
            ("【测试视频】 https://www.bilibili.com/video/" + bv + "。", expected),
            ("哔哩哔哩分享 www.bilibili.com/video/" + bv + "】", expected),
            ("m.bilibili.com/video/" + bv + "?p=3", .video(bvid: bv, aid: nil, page: 3, cid: nil)),
            ("av12345", .video(bvid: nil, aid: 12345, page: nil, cid: nil)),
            ("https://www.bilibili.com/video/av12345?p=2&cid=543", .video(bvid: nil, aid: 12345, page: 2, cid: 543)),
            ("https://b23.tv/AbCdEf", .short(URL(string: "https://b23.tv/AbCdEf")!)),
            ("F1 车手", .keyword), ("BV1LuUyzREoJ 解析视频", .keyword),
            ("https://evilexample.com/video/" + bv, .keyword),
            ("https://www.bilibili.com.evil.example/video/" + bv, .keyword),
            ("https://www.bilibili.com/search?bvid=" + bv, .keyword),
            ("https://www.bilibili.com/video/invalid?bvid=" + bv, .keyword),
            ("av0", .keyword), ("av12345 字幕", .keyword), ("xwww.bilibili.com/video/" + bv, .keyword),
            ("https://www.bilibili.com:8080/video/" + bv, .keyword)
        ]
        for (input, expectation) in samples {
            XCTAssertEqual(BiliSearchSubmission.classify(input), expectation, "unexpected classification: \(input)")
        }
    }

    @MainActor func testResolvedSearchDetailReceiptIsExactSingleUseAndAvoidsSecondViewRequest() async throws {
        let catalog = try makeCatalog(responses: [
            "/x/web-interface/view": #"{"code":0,"data":{"bvid":"BV17x411w7KC","aid":170001,"title":"fixture","cid":111,"pages":[{"cid":111,"page":1,"part":"P1","duration":10},{"cid":222,"page":2,"part":"P2","duration":10}]}}"#
        ])
        let auth = catalog.snapshot()
        let (movie, selectedCID, rawReceipt) = try await catalog.resolveSearchVideo(bvid: bvid, aid: nil,
            page: 2, cid: 222, expectedAuth: auth)
        let receipt = try XCTUnwrap(rawReceipt)
        let key = catalog.startupSpeculationIdentity(movie)
        XCTAssertEqual(selectedCID, 222)
        let details = try XCTUnwrap(receipt.take(expectedKey: key, account: auth, selectedCID: 222))
        XCTAssertEqual(details.cid, 111)
        XCTAssertEqual(details.pages?.map(\.cid), [111, 222])
        XCTAssertNil(receipt.take(expectedKey: key, account: auth, selectedCID: 222))
        XCTAssertEqual(InteractionURLProtocol.requests.count, 1)

        let (_, _, wrongPart) = try await catalog.resolveSearchVideo(bvid: bvid, aid: nil,
            page: 2, cid: 222, expectedAuth: auth)
        let wrongPartReceipt = try XCTUnwrap(wrongPart)
        XCTAssertNil(wrongPartReceipt.take(expectedKey: key, account: auth, selectedCID: 111))
        XCTAssertNil(wrongPartReceipt.take(expectedKey: key, account: auth, selectedCID: 222))

        let (_, _, expired) = try await catalog.resolveSearchVideo(bvid: bvid, aid: nil,
            page: 2, cid: 222, expectedAuth: auth)
        XCTAssertNil(try XCTUnwrap(expired).take(expectedKey: key, account: auth, selectedCID: 222, now: .distantFuture))

        let (_, _, wrongAccount) = try await catalog.resolveSearchVideo(bvid: bvid, aid: nil,
            page: 2, cid: 222, expectedAuth: auth)
        let guest = try makeCatalog(responses: [:], login: .guest)
        XCTAssertNil(try XCTUnwrap(wrongAccount).take(expectedKey: key, account: guest.snapshot(), selectedCID: 222))
    }

    func testStartupSidecarGateManualAdmissionAndStaleRelease() {
        var gate = MacStartupSidecarGate()
        let a = UUID(), b = UUID()
        gate.begin(a)
        XCTAssertFalse(gate.permits(a, explicit: false))
        XCTAssertTrue(gate.permits(a, explicit: true))
        gate.begin(b)
        XCTAssertFalse(gate.release(a))
        XCTAssertFalse(gate.permits(b, explicit: false))
        XCTAssertTrue(gate.permits(b, explicit: true))
        XCTAssertTrue(gate.release(b))
        XCTAssertTrue(gate.permits(b, explicit: false))
        XCTAssertFalse(gate.release(b))
        gate.begin(a)
        gate.cancel()
        XCTAssertTrue(gate.permits(a, explicit: false))
        XCTAssertFalse(gate.release(a))
    }

    @MainActor func testMacVideoShotRequestAndModelFieldDecoding() async throws {
        let catalog = try makeCatalog(responses: [
            "/x/player/videoshot":
                #"{"code":0,"data":{"img_x_len":10,"img_y_len":10,"img_x_size":160,"img_y_size":90,"image":["//i0.hdslb.com/bfs/videoshot/mac1.jpg"],"index":[0,10,20,30]}}"#
        ])
        let auth = catalog.snapshot(BiliRequestAccountUse.commentWeb.purpose)
        let metadata = try await catalog.fetchVideoShot(
            bvid: bvid, cid: 555, auth: auth, scope: PlaybackCDNRouteHealthScope.current())
        XCTAssertTrue(metadata.isUsable)
        let tile = try XCTUnwrap(metadata.tile(for: 20))
        XCTAssertEqual(tile.sourceURL.absoluteString, "https://i0.hdslb.com/bfs/videoshot/mac1.jpg")
        XCTAssertEqual(tile.frameIndex, 1)
        XCTAssertEqual(
            SharedVideoShotSpriteCropper.cropRect(imageWidth: 1600, imageHeight: 900, tile: tile),
            CGRect(x: 160, y: 0, width: 160, height: 90))
        XCTAssertEqual(InteractionURLProtocol.requests.first?.query["bvid"], bvid)
        XCTAssertEqual(InteractionURLProtocol.requests.first?.query["cid"], "555")
        XCTAssertEqual(InteractionURLProtocol.requests.first?.query["index"], "1")

        let page = try JSONDecoder.bili.decode(
            VideoPage.self,
            from: Data(#"{"cid":555,"page":1,"part":"P1","first_frame":"//i0.hdslb.com/bfs/ff/p1.jpg"}"#.utf8))
        XCTAssertEqual(page.normalizedFirstFrameURL, "https://i0.hdslb.com/bfs/ff/p1.jpg")

        let vp = try JSONDecoder.bili.decode(
            VideoViewPoint.self,
            from: Data(#"{"type":2,"from":12,"to":40,"content":"高亮","imgUrl":"","img_url":"//i0.hdslb.com/bfs/vp/1.jpg"}"#.utf8))
        XCTAssertEqual(vp.imgURL, "https://i0.hdslb.com/bfs/vp/1.jpg")
        let chapter = VideoChapterTimeline.Chapter(start: vp.from, end: vp.to, title: vp.content, imgURL: vp.imgURL)
        XCTAssertEqual(
            PlayerChapterThumbnailResolution.resolve(chapter: chapter, hasVideoShotContext: true),
            .officialURL(URL(string: "https://i0.hdslb.com/bfs/vp/1.jpg")!))
    }

    @MainActor func testMacRightInspectorStateTransitionsAndCommentsTriggersReturnToComments() throws {
        var machine = MacRightInspectorStateMachine()
        XCTAssertEqual(machine.activePanel, .comments)
        XCTAssertEqual(
            MacRightInspectorStateMachine.availablePanels(hasChapters: true, hasEpisodes: true),
            [.comments, .chapters, .episodes])
        XCTAssertEqual(
            MacRightInspectorStateMachine.availablePanels(hasChapters: false, hasEpisodes: false),
            [.comments])

        machine.select(.chapters, hasChapters: true, hasEpisodes: true)
        XCTAssertEqual(machine.activePanel, .chapters)
        // Pressing Comments shortcut while on Chapters must return to Comments and keep comments open.
        XCTAssertTrue(machine.handleCommentsShortcut(isCurrentlyShowingComments: true))
        XCTAssertEqual(machine.activePanel, .comments)
        // Pressing Comments shortcut again while already showing Comments toggles it off.
        XCTAssertFalse(machine.handleCommentsShortcut(isCurrentlyShowingComments: true))
        XCTAssertTrue(machine.handleCommentsShortcut(isCurrentlyShowingComments: false))

        machine.select(.chapters, hasChapters: true, hasEpisodes: true)
        machine.toggle(.chapters, hasChapters: true, hasEpisodes: true)
        XCTAssertEqual(machine.activePanel, .comments)

        machine.select(.episodes, hasChapters: false, hasEpisodes: true)
        XCTAssertEqual(machine.activePanel, .episodes)
        machine.reconcile(hasChapters: false, hasEpisodes: false)
        XCTAssertEqual(machine.activePanel, .comments)

        machine.select(.chapters, hasChapters: true, hasEpisodes: true)
        machine.resetForNewVideo()
        XCTAssertEqual(machine.activePanel, .comments)

        // End-to-end WindowState check: setPanel(.comments) & perform(.comments) return inspector to .comments.
        let state = WindowState()
        state.rightInspector.select(.chapters, hasChapters: true, hasEpisodes: true)
        state.shelfPanel = .comments
        state.perform(.comments)
        XCTAssertEqual(state.rightInspector.activePanel, .comments)
        XCTAssertEqual(state.shelfPanel, .comments)

        state.rightInspector.select(.episodes, hasChapters: false, hasEpisodes: true)
        state.setPanel(.comments)
        XCTAssertEqual(state.rightInspector.activePanel, .comments)
    }

    @MainActor func testMacHoverPreviewCleanupAndScrubPrecedence() throws {
        let catalog = try makeCatalog(responses: [:])
        let store = MacVideoShotPreviewStore()
        store.updateHover(bvid: bvid, cid: 555, progress: 0.4, duration: 100, catalog: catalog)
        XCTAssertEqual(store.presentation?.mode, .hover)
        XCTAssertEqual(try XCTUnwrap(store.presentation?.currentTime), 40, accuracy: 0.01)

        // Hover ends cleanly even without a subsequent active event.
        store.endHover()
        XCTAssertNil(store.presentation)

        // Active scrub takes precedence over hover and is not cleared by endHover().
        store.beginScrub(bvid: bvid, cid: 555, progress: 0.6, duration: 100, catalog: catalog)
        XCTAssertEqual(store.presentation?.mode, .scrub)
        store.updateHover(bvid: bvid, cid: 555, progress: 0.2, duration: 100, catalog: catalog)
        XCTAssertEqual(store.presentation?.mode, .scrub)
        store.endHover()
        XCTAssertEqual(store.presentation?.mode, .scrub)
        store.endScrub()
        XCTAssertNil(store.presentation)

        // Verify hover cleanup hooks stay wired on disappear, fullscreen change, and chrome swap.
        let desktop = try source("Desktop.swift")
        XCTAssertTrue(desktop.contains(".onChange(of: activeControlsVisible)"))
        XCTAssertTrue(desktop.contains("state.videoShotPreview.endHover()"))
    }

    func testMacSeekPreviewClampingAndChapterTitleResolution() {
        let nonFullscreen = PlayerSeekPreviewLayoutGeometry.resolve(
            containerWidth: 640, progress: 0.0, isFullscreen: false, aspectRatio: 16.0 / 9.0,
            trackLeadingInset: 20, trackTrailingInset: 20, bottomClearance: 80, edgePadding: 10)
        XCTAssertEqual(nonFullscreen.previewSize, CGSize(width: 128, height: 72))
        XCTAssertGreaterThanOrEqual(nonFullscreen.centerX - nonFullscreen.cardWidth / 2, 10)

        let rightEdge = PlayerSeekPreviewLayoutGeometry.resolve(
            containerWidth: 640, progress: 1.0, isFullscreen: true, aspectRatio: 16.0 / 9.0,
            trackLeadingInset: 32, trackTrailingInset: 32, bottomClearance: 94, edgePadding: 18)
        XCTAssertEqual(rightEdge.previewSize, CGSize(width: 160, height: 90))
        XCTAssertLessThanOrEqual(rightEdge.centerX + rightEdge.cardWidth / 2, 640 - 18 + 0.01)
    }

    private enum Login { case guest, missingCSRF, full }

    @MainActor private func makeCatalog(responses: [String: String], login: Login = .full) throws -> DesktopCatalog {
        InteractionURLProtocol.install(responses)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [InteractionURLProtocol.self]
        let account = SessionStore(keychain: .inMemoryOnly(service: "MacVideoDetailTests.\(UUID())"))
        if login != .guest {
            var cookies = ["SESSDATA": "fixture-interaction", "DedeUserID": "31001"]
            if login == .full { cookies["bili_jct"] = "fixture-csrf" }
            try account.saveLoginCookies(cookies, credentialKind: .web)
        }
        return DesktopCatalog(account: account, configuration: configuration)
    }

    private func source(_ name: String) throws -> String {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: package.appending(path: "Sources/CiliciliMac/\(name)"), encoding: .utf8)
    }

    private func block(in source: String, after start: String, before end: String) throws -> Substring {
        let begin = try XCTUnwrap(source.range(of: start)?.upperBound)
        let finish = try XCTUnwrap(source[begin...].range(of: end)?.lowerBound)
        return source[begin..<finish]
    }
}

private final class InteractionURLProtocol: URLProtocol, @unchecked Sendable {
    struct Request {
        let method: String
        let query, form: [String: String]
        let usesFixtureAccount, hasFixtureCSRF: Bool
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var responses: [String: String] = [:]
    nonisolated(unsafe) private static var observed: [Request] = []

    static var requests: [Request] { lock.withLock { observed } }

    static func install(_ fixture: [String: String]) {
        lock.withLock { responses = fixture; observed = [] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        var formComponents = URLComponents()
        formComponents.percentEncodedQuery = formBody()
        let form = Self.fields(formComponents.queryItems)
        let event = Request(method: request.httpMethod ?? "", query: Self.fields(query), form: form,
            usesFixtureAccount: request.value(forHTTPHeaderField: "Cookie")?.contains("SESSDATA=fixture-interaction") == true,
            hasFixtureCSRF: form["csrf"] == "fixture-csrf")
        let payload = Self.lock.withLock {
            Self.observed.append(event)
            return Self.responses[url.path]
        }
        guard let payload, let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(payload.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    private func formBody() -> String? {
        if let data = request.httpBody { return String(decoding: data, as: UTF8.self) }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func fields(_ items: [URLQueryItem]?) -> [String: String] {
        Dictionary((items ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
    }
}
