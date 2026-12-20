import XCTest

@testable import bili

final class AccountHistoryRouteTests: XCTestCase {
    func testPGCHistoryEntryKeepsEpisodeIdentityForUnifiedPlaybackPage() throws {
        let payload = try decodePayload(
            """
            {
              "list": [{
                "title": "测试番剧",
                "long_title": "第一集",
                "cover": "https://example.com/cover.jpg",
                "uri": "https://www.bilibili.com/bangumi/play/ep987654",
                "duration": 1440,
                "progress": 120,
                "view_at": 1720000000,
                "history": {
                  "business": "pgc",
                  "bvid": "BV1PGCTest01",
                  "oid": 123456,
                  "cid": 654321,
                  "epid": 987654
                }
              }]
            }
            """)
        let entry = try XCTUnwrap(payload.accountVideoEntries.first)
        XCTAssertEqual(entry.pgcEpisodeID, 987654)
        XCTAssertTrue(entry.videoItem.isPGCEpisode)
        XCTAssertEqual(entry.videoItem.pgcEpisodeID, 987654)
        XCTAssertEqual(entry.videoItem.historyCID, 654321)
        XCTAssertEqual(entry.videoItem.historyResumeTime, 120)
    }
    func testRegularHistoryEntryRemainsRegularVideo() throws {
        let payload = try decodePayload(
            """
            {
              "list": [{
                "title": "普通视频",
                "bvid": "BV1VideoTest1",
                "duration": 300,
                "progress": 30,
                "view_at": 1720000000,
                "history": {
                  "business": "archive",
                  "bvid": "BV1VideoTest1",
                  "oid": 123,
                  "cid": 456
                }
              }]
            }
            """)
        let entry = try XCTUnwrap(payload.accountVideoEntries.first)
        XCTAssertNil(entry.pgcSeasonID)
        XCTAssertNil(entry.pgcEpisodeID)
        XCTAssertFalse(entry.videoItem.isPGCEpisode)
    }
    func testPGCHistoryIgnoresZeroEpisodeIDAndUsesRouteEpisode() throws {
        let payload = try decodePayload(
            """
            {
              "list": [{
                "title": "测试番剧",
                "bvid": "BV1PGCTest02",
                "uri": "bilibili://pgc/season/ep/246810",
                "duration": 1200,
                "history": {
                  "business": "pgc",
                  "bvid": "BV1PGCTest02",
                  "cid": 13579,
                  "epid": 0
                }
              }]
            }
            """)
        let entry = try XCTUnwrap(payload.accountVideoEntries.first)
        XCTAssertEqual(entry.pgcEpisodeID, 246810)
        XCTAssertTrue(entry.videoItem.isPGCEpisode)
    }
    func testPGCHistoryUsesOIDAsEpisodeIDWhenTheAPIOmitsEPIDAndBVID() throws {
        let payload = try decodePayload(
            """
            {
              "list": [{
                "title": "测试番剧",
                "uri": "https://www.bilibili.com/bangumi/play/ss13579",
                "duration": 1200,
                "progress": 180,
                "history": {
                  "business": "pgc",
                  "oid": 246810,
                  "cid": 135790,
                  "epid": 0
                }
              }]
            }
            """)
        let entry = try XCTUnwrap(payload.accountVideoEntries.first)
        XCTAssertEqual(entry.pgcSeasonID, 13579)
        XCTAssertEqual(entry.pgcEpisodeID, 246810)
        XCTAssertEqual(entry.videoItem.bvid, "ep246810")
        XCTAssertTrue(entry.videoItem.isPGCEpisode)
        XCTAssertNil(entry.videoItem.aid)
    }
    func testArchiveDetailUsesCanonicalEpisodeRedirectWithoutLosingResumePosition() throws {
        let seed = try JSONDecoder().decode(VideoItem.self, from: Data(
            #"{"bvid":"BV1Fixture","title":"fixture","historyResumeTime":95,"historyCID":654}"#.utf8))
        let detail = try JSONDecoder().decode(VideoItem.self, from: Data(
            #"{"bvid":"BV1Fixture","title":"fixture","redirect_url":"https://www.bilibili.com/bangumi/play/ep123?t=20","season_id":456}"#.utf8))
        let merged = seed.mergingFilledValues(from: detail)
        XCTAssertEqual(merged.pgcEpisodeID, 123)
        XCTAssertEqual(merged.pgcSeasonID, 456)
        XCTAssertEqual(merged.historyCID, 654)
        XCTAssertEqual(merged.historyResumeTime, 95)
    }

    func testArchiveDetailDoesNotInventAnEpisodeFromUnrelatedURLsOrCollections() throws {
        for (route, collection) in [
            ("https://example.org/bangumi/play/ep123", false),
            ("https://www.bilibili.com/video/BV1Fixture?next=/bangumi/play/ep123", false),
            ("https://www.bilibili.com/bangumi/play/ss456", false),
            ("https://www.bilibili.com/bangumi/play/ep123x", false),
            ("https://www.bilibili.com/bangumi/play/ep123", true),
        ] {
            var fields: [String: Any] = ["bvid": "BV1Fixture", "title": "fixture", "redirect_url": route, "season_id": 456]
            if collection { fields["ugc_season"] = ["id": 456, "title": "collection", "sections": []] as [String: Any] }
            let item = try JSONDecoder().decode(VideoItem.self, from: JSONSerialization.data(withJSONObject: fields))
            XCTAssertFalse(item.isPGCEpisode, route)
        }
    }
    func testStoredEpisodeWinsWithoutBorrowingConflictingRedirectSeason() throws {
        let data = Data(#"{"bvid":"BV1Fixture","title":"fixture","pgcEpisodeID":55,"redirect_url":"https://www.bilibili.com/bangumi/play/ep123","season_id":456}"#.utf8)
        let item = try JSONDecoder().decode(VideoItem.self, from: data)
        XCTAssertEqual(item.pgcEpisodeID, 55)
        XCTAssertNil(item.pgcSeasonID)
    }
    func testVideoDetailRedirectURLRecoversPGCEpisodeIdentity() throws {
        let json = """
        {
          "bvid": "BV1PGCMuShenJi62",
          "aid": 1157500000,
          "cid": 3488000000,
          "title": "【独家】牧神记 第62集 都天王",
          "redirect_url": "https://www.bilibili.com/bangumi/play/ep1234567?from=search",
          "season_id": 48729
        }
        """
        let item = try JSONDecoder.bili.decode(VideoItem.self, from: Data(json.utf8))
        XCTAssertTrue(item.isPGCEpisode)
        XCTAssertEqual(item.pgcEpisodeID, 1234567)
        XCTAssertEqual(item.pgcSeasonID, 48729)
    }
    func testUGCCollectionTopLevelSeasonIDDoesNotFalseTriggerPGC() throws {
        let json = """
        {
          "bvid": "BV1ep1234567",
          "aid": 9001,
          "cid": 9002,
          "title": "普通合集视频",
          "season_id": 900,
          "ugc_season": {
            "id": 900,
            "title": "测试合集",
            "sections": []
          }
        }
        """
        let item = try JSONDecoder.bili.decode(VideoItem.self, from: Data(json.utf8))
        XCTAssertFalse(item.isPGCEpisode)
        XCTAssertNil(item.pgcEpisodeID)
        XCTAssertNil(item.pgcSeasonID)
        XCTAssertEqual(item.ugcSeason?.id, 900)
    }
    func testMergingFullDetailUpgradesArchiveHistoryVideoItemToPGCEpisode() throws {
        let historySeed = VideoItem(
            bvid: "BV1PGCMuShenJi62", aid: 1157500000, title: "【独家】牧神记 第62集 都天王",
            pic: nil, desc: nil, duration: 1248, pubdate: nil, owner: nil, stat: nil,
            cid: 3488000000, pages: nil, dimension: nil, historyResumeTime: 320, historyCID: 3488000000)
        XCTAssertFalse(historySeed.isPGCEpisode)
        let fullDetailJSON = """
        {
          "bvid": "BV1PGCMuShenJi62",
          "aid": 1157500000,
          "cid": 3488000000,
          "title": "【独家】牧神记 第62集 都天王",
          "redirect_url": "https://www.bilibili.com/bangumi/play/ep1234567",
          "season_id": 48729
        }
        """
        let fullDetail = try JSONDecoder.bili.decode(VideoItem.self, from: Data(fullDetailJSON.utf8))
        let merged = historySeed.mergingFilledValues(from: fullDetail)
        XCTAssertTrue(merged.isPGCEpisode)
        XCTAssertEqual(merged.pgcEpisodeID, 1234567)
        XCTAssertEqual(merged.pgcSeasonID, 48729)
        XCTAssertEqual(merged.historyResumeTime, 320)
        XCTAssertEqual(merged.historyCID, 3488000000)
    }
    func testArchiveHistoryWithPGCBadgeOrOfficialUploaderPrefersPGCPlaceholder() throws {
        let badgePayload = try decodePayload(
            """
            {
              "list": [{
                "title": "【独家】牧神记 第62集 都天王",
                "bvid": "BV1PGCMuShenJi62",
                "badge": "国创",
                "duration": 1248,
                "history": { "business": "archive", "bvid": "BV1PGCMuShenJi62", "oid": 11575, "cid": 3488 }
              }]
            }
            """)
        let badgeEntry = try XCTUnwrap(badgePayload.accountVideoEntries.first)
        XCTAssertTrue(badgeEntry.prefersPGCPlaceholder)
        XCTAssertFalse(badgeEntry.videoItem.isPGCEpisode)
        XCTAssertTrue(badgeEntry.videoItem.usesPGCPlaceholderPresentation)

        let ownerPayload = try decodePayload(
            """
            {
              "list": [{
                "title": "某番剧",
                "bvid": "BV1PGCOwnerOnly",
                "author_name": "哔哩哔哩番剧",
                "duration": 1440,
                "history": { "business": "archive", "bvid": "BV1PGCOwnerOnly", "oid": 999, "cid": 888 }
              }]
            }
            """)
        let ownerEntry = try XCTUnwrap(ownerPayload.accountVideoEntries.first)
        XCTAssertTrue(ownerEntry.prefersPGCPlaceholder)
        XCTAssertTrue(ownerEntry.videoItem.usesPGCPlaceholderPresentation)

        let regularDetail = VideoItem(
            bvid: "BV1PGCOwnerOnly", aid: 999, title: "普通投稿", pic: nil, desc: "简介",
            duration: 1440, pubdate: nil, owner: nil, stat: nil, cid: 888, pages: nil, dimension: nil)
        let merged = ownerEntry.videoItem.mergingFilledValues(from: regularDetail)
        XCTAssertFalse(merged.prefersPGCPlaceholder)
        XCTAssertFalse(merged.usesPGCPlaceholderPresentation)
    }
    @MainActor func testLibraryStoreEnrichesArchiveSeedVideoWithCachedPGCIdentity() {
        let suiteName = "AccountHistoryRouteTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = LibraryStore(userDefaults: defaults)
        store.recordPGCIdentity(bvid: "BV1PGCTest99", seasonID: 48729, episodeID: 1234567)

        let archiveSeed = VideoItem(
            bvid: "BV1PGCTest99", aid: 11575, title: "牧神记", pic: nil, desc: nil,
            duration: 1248, pubdate: nil, owner: nil, stat: nil, cid: 3488, pages: nil, dimension: nil)
        XCTAssertFalse(archiveSeed.isPGCEpisode)

        let enriched = store.enrichedVideoWithLocalPGCIdentity(archiveSeed)
        XCTAssertTrue(enriched.isPGCEpisode)
        XCTAssertEqual(enriched.pgcSeasonID, 48729)
        XCTAssertEqual(enriched.pgcEpisodeID, 1234567)
        XCTAssertTrue(enriched.usesPGCPlaceholderPresentation)
    }
    func testPGCEpisodeAndSeasonIDDecodeWithoutRedirectURL() throws {
        let json = #"{"bvid":"BV1NoRedirPGC","aid":42,"title":"番剧","ep_id":777888,"season_id":999000}"#
        let item = try JSONDecoder.bili.decode(VideoItem.self, from: Data(json.utf8))
        XCTAssertEqual(item.pgcEpisodeID, 777888)
        XCTAssertEqual(item.pgcSeasonID, 999000)
        XCTAssertTrue(item.isPGCEpisode)
    }
    private func decodePayload(_ json: String) throws -> DynamicJSONValue {
        try JSONDecoder().decode(DynamicJSONValue.self, from: Data(json.utf8))
    }
}
