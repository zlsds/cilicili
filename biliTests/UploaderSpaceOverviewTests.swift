import SwiftUI
import UIKit
import XCTest

@testable import bili

final class UploaderSpaceOverviewTests: XCTestCase {
    func testRealSpaceMetadataAndPreviewRouting() throws {
        let overview = try decode(
            #"""
            {"card":{"mid":"123","name":"测试用户","fans":29,"attention":367,
            "level_info":{"current_level":6},"vip":{"status":1,"label":{"text":"年度大会员"}},
            "official_verify":{"type":0,"desc":"认证信息"},"space_tag":[{"type":"location","title":"广东"}]},
            "images":{"imgUrl":"https://example.com/day.jpg","night_imgurl":"https://example.com/night.jpg"},
            "tab2":[{"param":"home"},{"param":"archive"}],
            "archive":{"count":"3","item":[{"param":"88","title":"投稿","goto":"av"}]},
            "like_archive":{"count":296,"item":[{"param":"99","title":"点赞","author":"真正作者","goto":"av"}]},
            "coin_archive":{"count":2,"item":[]},
            "favourite2":{"count":84,"item":[{"id":9,"title":"默认收藏夹","count":221,"is_public":0}]},
            "season":{"count":5,"item":[{"param":"777","title":"追番","goto":"bangumi","is_pgc":1}]},
            "setting":{"fav_video":0,"likes_video":1,"coins_video":0,"bangumi":0}}
            """#)
        XCTAssertEqual(overview.profile.card?.mid, 123)
        XCTAssertEqual(overview.level, 6)
        XCTAssertEqual(overview.vipLabel, "年度大会员")
        XCTAssertEqual(overview.verification, "认证信息")
        XCTAssertEqual(overview.location, "广东")
        XCTAssertEqual(overview.availableTabIDs, ["home", "archive"])
        XCTAssertEqual(overview.archive?.items.first?.video(defaultMID: 123)?.aid, 88)
        XCTAssertEqual(overview.likes?.items.first?.video(defaultMID: 0)?.owner?.mid, 0)
        XCTAssertEqual(overview.likes?.items.first?.video(defaultMID: 0)?.owner?.name, "真正作者")
        XCTAssertEqual(overview.favorites?.items.first?.count, 221)
        XCTAssertEqual(overview.favorites?.items.first?.isPublic, true)
        XCTAssertEqual(overview.bangumi?.items.first?.seasonID, 777)
        XCTAssertNil(overview.bangumi?.items.first?.video(defaultMID: 123))
        XCTAssertEqual(overview.privacy?.favoritesVisible, false)
        XCTAssertEqual(overview.privacy?.likesVisible, true)
    }
    func testMissingPrivacyAndMalformedOptionalModuleDoNotHideOtherContent() throws {
        let overview = try decode(
            #"{"card":{"mid":123,"name":"公开用户"},"archive":"bad module","like_archive":{"item":[{"param":"99","goto":"av","title":"视频"}]}}"#
        )
        XCTAssertEqual(overview.profile.card?.name, "公开用户")
        XCTAssertNil(overview.archive)
        XCTAssertNil(overview.privacy)
        XCTAssertEqual(overview.likes?.items.count, 1)
        XCTAssertTrue(overview.hasPreviewContent)
        XCTAssertNil(overview.level)
    }
    func testUnknownCardTypesNeverBecomeVideoRoutes() throws {
        let overview = try decode(
            #"{"card":{"mid":1},"archive":{"item":[{"param":"7","goto":"article"},{"param":"8","goto":"live"},{"title":"缺少标识"}]},"season":{"item":[{"param":"0","goto":"bangumi"}]}}"#
        )
        XCTAssertTrue(overview.archive!.items.allSatisfy { $0.video(defaultMID: 1) == nil })
        XCTAssertNil(overview.bangumi?.items.first?.seasonID)
        XCTAssertFalse(overview.hasPreviewContent)
    }
    func testSeasonModuleAllowsMissingGotoAndInvalidVIPIsNotShown() throws {
        let overview = try decode(
            #"{"card":{"mid":1,"vip":{"status":0,"label":{"text":"已失效"}}},"season":{"item":[{"param":"777","title":"追番"}]}}"#
        )
        XCTAssertNil(overview.vipLabel)
        XCTAssertEqual(overview.bangumi?.items.first?.seasonID, 777)
        XCTAssertTrue(overview.hasPreviewContent)
    }
    func testMissingEmptyAndMalformedModulesRemainDistinct() throws {
        let missing = try decode(#"{"card":{"mid":1},"season":null}"#)
        XCTAssertFalse(missing.favoritesDecodingFailed)
        XCTAssertFalse(missing.bangumiDecodingFailed)
        XCTAssertNil(missing.favorites)
        let empty = try decode(#"{"card":{"mid":1},"favourite2":{"count":0,"item":[]},"season":{"count":0,"item":[]}}"#)
        XCTAssertEqual(empty.favorites?.items, [])
        XCTAssertFalse(empty.favoritesDecodingFailed)
        let malformed = try decode(#"{"card":{"mid":1},"favourite2":{"count":2},"season":"bad"}"#)
        XCTAssertTrue(malformed.favoritesDecodingFailed)
        XCTAssertTrue(malformed.bangumiDecodingFailed)
    }
    func testWebBangumiUsesSeasonIDAndDoesNotBecomeVideo() throws {
        let payload = try JSONDecoder.bili.decode(
            UploaderSpaceBangumiList.self,
            from: Data(#"{"total":5,"list":[{"season_id":777,"title":"追番","cover":"https://example.com/a.jpg"}]}"#.utf8)
        )
        XCTAssertEqual(payload.total, 5)
        XCTAssertEqual(payload.list.first?.seasonID, 777)
        XCTAssertNil(payload.list.first?.video(defaultMID: 1))
        XCTAssertThrowsError(
            try JSONDecoder.bili.decode(UploaderSpaceBangumiList.self, from: Data(#"{"total":5}"#.utf8)))
    }
    func testOwnFavoritePreviewPreservesCountAndKnownPrivacy() throws {
        let folders = try JSONDecoder.bili.decode(
            [FavoriteFolder].self,
            from: Data(#"[{"id":1,"title":"私密","attr":3,"media_count":12},{"id":2,"title":"未知"}]"#.utf8))
        let preview = UploaderSpaceFavoriteGroup(folders: folders)
        XCTAssertEqual(preview.count, 2)
        XCTAssertEqual(preview.items[0].count, 12)
        XCTAssertEqual(preview.items[0].isPublic, false)
        XCTAssertNil(preview.items[1].isPublic)
    }
    func testFavoriteNullListIsEmptyOnlyWithExplicitZeroCount() throws {
        let decoder = JSONDecoder.bili
        let empty = try decoder.decode(UploaderSpaceFavoriteList.self, from: Data(#"{"count":0,"list":null}"#.utf8))
        XCTAssertTrue(empty.list.isEmpty)
        for json in [#"{"list":null}"#, #"{"count":3,"list":null}"#, #"{"count":3,"list":[]}"#, #"{"count":0}"#] {
            XCTAssertThrowsError(try decoder.decode(UploaderSpaceFavoriteList.self, from: Data(json.utf8)))
        }
    }
    func testAPPFollowSentinelsAndFollowerDirectionAreNotFollowing() throws {
        for relation in [#"{"is_follow":-999,"is_followed":1}"#, #"{"is_followed":1}"#] {
            let overview = try decode(
                "{\"card\":{\"mid\":1,\"relation\":\(relation)},\"following\":367,\"relation\":-999}")
            XCTAssertNil(overview.profile.following)
        }
        let unfollowed = try decode(#"{"card":{"mid":1,"relation":{"is_follow":0,"is_followed":1}},"relation":0}"#)
        XCTAssertEqual(unfollowed.profile.following, false)
        let followed = try decode(#"{"card":{"mid":1,"relation":{"is_follow":1,"status":2}},"relation":2}"#)
        XCTAssertEqual(followed.profile.following, true)
        let blocked = try decode(#"{"card":{"mid":1,"relation":{"is_follow":1}},"relation":-1}"#)
        XCTAssertEqual(blocked.profile.following, false)
    }
    func testAPPFavoriteUsesMediaIDAndPrivacyFlagHasAPPSemantics() throws {
        let overview = try decode(
            #"{"card":{"mid":1},"favourite2":{"item":[{"id":7,"media_id":7001,"is_public":0},{"id":8,"media_id":8001,"is_public":1},{"id":9,"is_public":-999}]}}"#
        )
        XCTAssertEqual(overview.favorites?.items[0].folder.id, 7001)
        XCTAssertEqual(overview.favorites?.items[0].isPublic, true)
        XCTAssertEqual(overview.favorites?.items[1].isPublic, false)
        XCTAssertNil(overview.favorites?.items[2].isPublic)
    }
    @MainActor func testRetiredExperimentPreferenceIsRemovedWithoutChangingUserSettings() throws {
        for oldValue in [false, true] {
            let suite = "UploaderSpaceOverviewTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(oldValue, forKey: "cc.bili.experimental.personalSpaceEnhancement.v1")
            defaults.set(false, forKey: "cc.bili.appearance.followsSystemFontSize.v1")
            defaults.set("preserved", forKey: "unrelated.user.data")
            let store = LibraryStore(userDefaults: defaults)
            XCTAssertNil(defaults.object(forKey: "cc.bili.experimental.personalSpaceEnhancement.v1"))
            XCTAssertFalse(store.followsSystemFontSize)
            XCTAssertEqual(defaults.string(forKey: "unrelated.user.data"), "preserved")
        }
    }
    func testBottomToolbarSegmentedLayoutFitsAllCompactAndWideWidthsWithoutOverflow() {
        let widths: [CGFloat] = [0, 320, 375, 390, 393, 402, 414, 428, 430, 440, 669, 820]
        for width in widths {
            for sectionCount in [3, 5] {
                let layout = UploaderSpaceLayoutPolicy.bottomToolbarSegmentedLayout(
                    containerWidth: width, sectionCount: sectionCount)
                XCTAssertTrue(
                    UploaderSpaceLayoutPolicy.fitsInBottomToolbar(containerWidth: width, sectionCount: sectionCount),
                    "Bottom toolbar segmented picker must fit at width \(width) pt for \(sectionCount) sections")
                XCTAssertGreaterThan(layout.pickerWidth, 120)
                if width > 0 && width <= 440 {
                    let oldBrokenWidth = min(308, max(width - 88, 1))
                    XCTAssertLessThan(
                        layout.pickerWidth, oldBrokenWidth,
                        "Fixed width must stay strictly below legacy overflowing formula at \(width) pt")
                }
            }
        }

        // Frame-0 fallback (containerWidth == 0) must use compact 375 pt budget, never legacy 264 pt.
        let initialThree = UploaderSpaceLayoutPolicy.bottomToolbarSegmentedLayout(containerWidth: 0, sectionCount: 3)
        XCTAssertEqual(initialThree.pickerWidth, 216)
        XCTAssertTrue(initialThree.usesTrailingFlexibleSpacer)

        let initialFive = UploaderSpaceLayoutPolicy.bottomToolbarSegmentedLayout(containerWidth: 0, sectionCount: 5)
        XCTAssertEqual(initialFive.pickerWidth, 245)
        XCTAssertFalse(initialFive.usesTrailingFlexibleSpacer)

        // 3 sections stays balanced with trailing flexible spacer across all standard iPhones and iPads.
        for width in [CGFloat(375), 390, 393, 402, 414, 428, 430, 440] {
            let layout = UploaderSpaceLayoutPolicy.bottomToolbarSegmentedLayout(containerWidth: width, sectionCount: 3)
            XCTAssertEqual(layout.pickerWidth, 216, "Expected 216 pt for 3 sections at \(width) pt")
            XCTAssertTrue(layout.usesTrailingFlexibleSpacer)
        }
        XCTAssertEqual(
            UploaderSpaceLayoutPolicy.bottomToolbarSegmentedLayout(containerWidth: 820, sectionCount: 3).pickerWidth,
            240)

        // 5 sections drops trailing spacer on compact widths (375..414) to give each Chinese label room,
        // and re-enables symmetric trailing spacer on wider widths (428+).
        for width in [CGFloat(375), 390, 393, 402, 414] {
            let layout = UploaderSpaceLayoutPolicy.bottomToolbarSegmentedLayout(containerWidth: width, sectionCount: 5)
            XCTAssertFalse(layout.usesTrailingFlexibleSpacer, "5 sections should drop trailing spacer at \(width) pt")
            XCTAssertGreaterThanOrEqual(layout.pickerWidth, 245)
        }
        for width in [CGFloat(428), 430, 440, 669, 820] {
            let layout = UploaderSpaceLayoutPolicy.bottomToolbarSegmentedLayout(containerWidth: width, sectionCount: 5)
            XCTAssertTrue(layout.usesTrailingFlexibleSpacer, "5 sections should keep trailing spacer at \(width) pt")
            XCTAssertGreaterThanOrEqual(layout.pickerWidth, 276)
        }

        // Sheet principal picker width stays safely bounded.
        XCTAssertEqual(UploaderSpaceLayoutPolicy.sheetSegmentedPickerWidth(containerWidth: 0, sectionCount: 3), 220)
        XCTAssertEqual(UploaderSpaceLayoutPolicy.sheetSegmentedPickerWidth(containerWidth: 375, sectionCount: 5), 239)
        XCTAssertEqual(UploaderSpaceLayoutPolicy.sheetSegmentedPickerWidth(containerWidth: 430, sectionCount: 5), 244)
    }

    func testSeasonsSeriesAndCollectionArchivesDecodeAndDeduplicate() throws {
        let json = """
        {
          "items_lists": {
            "seasons_list": [
              {"meta": {"season_id": 101, "name": "快递里的中国", "description": "物流与县域观察", "cover": "//i0.hdslb.com/s1.jpg", "total": 28, "ptime": 1765000000}},
              {"meta": {"season_id": 101, "name": "重复合集", "total": 1}},
              {"meta": {"season_id": 0, "name": "无效ID"}}
            ],
            "series_list": [
              {"meta": {"series_id": 202, "name": "商业观察系列", "description": " ", "total": 16, "mtime": 1764000000}},
              {"meta": {"series_id": 203, "name": ""}}
            ]
          }
        }
        """
        let decoded = try JSONDecoder.bili.decode(UploaderSpaceSeasonsSeriesResponse.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.collections.count, 2)
        XCTAssertEqual(decoded.collections[0].kind, .season)
        XCTAssertEqual(decoded.collections[0].collectionID, 101)
        XCTAssertEqual(decoded.collections[0].name, "快递里的中国")
        XCTAssertEqual(decoded.collections[0].coverURL, "https://i0.hdslb.com/s1.jpg")
        XCTAssertEqual(decoded.collections[0].totalCount, 28)
        XCTAssertEqual(decoded.collections[1].kind, .series)
        XCTAssertEqual(decoded.collections[1].collectionID, 202)
        XCTAssertNil(decoded.collections[1].description)

        let archivesJSON = """
        {
          "archives": [
            {"aid": 501, "bvid": "BV1col501", "title": "合集第一集", "pic": "//i0.hdslb.com/a1.jpg", "duration": 900, "pubdate": 1765000100, "stat": {"view": 12000, "danmaku": 80}, "is_charging_arc": 1},
            {"aid": 502, "bvid": "", "title": "仅有AID"}
          ],
          "page": {"total": 40}
        }
        """
        let archives = try JSONDecoder.bili.decode(UploaderSpaceCollectionArchivesResponse.self, from: Data(archivesJSON.utf8))
        let pageResult = archives.asVideoPageResult(defaultMID: 321, authorName: "测试UP", page: 1, pageSize: 30)
        XCTAssertEqual(pageResult.totalCount, 40)
        XCTAssertTrue(pageResult.hasMore)
        XCTAssertEqual(pageResult.videos.count, 2)
        XCTAssertEqual(pageResult.videos[0].bvid, "BV1col501")
        XCTAssertTrue(pageResult.videos[0].isChargingExclusive)
        XCTAssertEqual(pageResult.videos[0].owner?.name, "测试UP")
        XCTAssertFalse(pageResult.videos[1].bvid.isEmpty)
    }

    func testSpaceOpusFeedDecodeAndArticleRouteConstruction() throws {
        let json = """
        {
          "has_more": true,
          "offset": "op_cursor_2",
          "items": [
            {
              "opus_id": "99887766",
              "title": "辽宁调研手记",
              "content": "一线访谈与数据整理",
              "cover": {"url": "//i0.hdslb.com/op1.jpg"},
              "pics": [{"url": "//i0.hdslb.com/op1.jpg"}, {"url": "//i0.hdslb.com/op2.jpg"}],
              "pub_time": "12月5日",
              "stat": {"like": 420, "comment": 35},
              "jump_url": "//www.bilibili.com/opus/99887766"
            },
            {"opus_id": "99887766", "title": "重复忽略"},
            {"opus_id": "", "title": "空ID忽略"}
          ]
        }
        """
        let response = try JSONDecoder.bili.decode(UploaderSpaceOpusFeedResponse.self, from: Data(json.utf8))
        let page = response.asPageResult()
        XCTAssertTrue(page.hasMore)
        XCTAssertEqual(page.nextOffset, "op_cursor_2")
        XCTAssertEqual(page.items.count, 1)
        let item = try XCTUnwrap(page.items.first)
        XCTAssertEqual(item.previewImageURLs.count, 2)
        let route = item.articleRoute(owner: VideoOwner(mid: 321, name: "老猫鱼不吃鱼", face: "//i0.hdslb.com/face.jpg"))
        XCTAssertEqual(route.source, .opus(id: "99887766"))
        XCTAssertEqual(route.title, "辽宁调研手记")
        XCTAssertEqual(route.authorMID, 321)
        XCTAssertEqual(route.initialLikeCount, 420)
        XCTAssertEqual(route.webURL?.absoluteString, "https://www.bilibili.com/opus/99887766")
    }

    private func decode(_ json: String) throws -> UploaderSpaceOverview {
        try JSONDecoder.bili.decode(UploaderSpaceOverview.self, from: Data(json.utf8))
    }
}
