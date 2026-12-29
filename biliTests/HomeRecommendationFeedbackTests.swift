import XCTest

@testable import bili

@MainActor final class HomeRecommendationFeedbackTests: XCTestCase {
    func testLocalBlocksAndNamesPersist() {
        let suite = "HomeFeedbackTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = LibraryStore(userDefaults: defaults)
        store.blockHomeRecommendationUP(mid: 123, name: "测试 UP")
        store.blockHomeRecommendationUP(mid: 123)
        store.blockHomeRecommendationUP(mid: 0)
        XCTAssertEqual(store.blockedHomeRecommendationUPMIDs, [123])
        XCTAssertTrue(store.containsBlockedHomeRecommendationUP(mid: 123))
        let restored = LibraryStore(userDefaults: defaults)
        XCTAssertEqual(restored.blockedHomeRecommendationUPMIDs, [123])
        XCTAssertEqual(restored.blockedHomeRecommendationUPNames["123"], "测试 UP")
        XCTAssertTrue(restored.containsBlockedHomeRecommendationUP(mid: 123))
        restored.unblockHomeRecommendationUP(mid: 123)
        XCTAssertNil(LibraryStore(userDefaults: defaults).blockedHomeRecommendationUPNames["123"])
        XCTAssertFalse(LibraryStore(userDefaults: defaults).containsBlockedHomeRecommendationUP(mid: 123))
    }
    func testAvailabilityIsRecommendationOnly() {
        XCTAssertFalse(HomeRecommendationFeedbackPolicy.isAvailable(mode: .popular))
        XCTAssertTrue(HomeRecommendationFeedbackPolicy.isAvailable(mode: .recommend))
    }
    func testMIDFilterPreservesOrderAndUnknownOwners() throws {
        let videos = try [123, 456, 123, 789].enumerated().map {
            try HomeFeedbackTestData.video(id: $0.offset + 1, mid: $0.element)
        }
        XCTAssertEqual(
            HomeRecommendationFeedbackPolicy.filtered(videos, blockedMIDs: [123]).map(\.owner?.mid), [456, 789])
        let unknown = try JSONDecoder.bili.decode(
            VideoItem.self, from: Data(#"{"bvid":"unknown","title":"unknown"}"#.utf8))
        XCTAssertEqual(HomeRecommendationFeedbackPolicy.filtered([unknown], blockedMIDs: [123]), [unknown])
    }
    func testAPPReasonsParseWithoutInventingWebFeedback() throws {
        let video = try HomeFeedbackTestData.video()
        let metadata = try XCTUnwrap(video.recommendationFeedback)
        XCTAssertEqual(metadata.goto, "av")
        XCTAssertEqual(metadata.targetID, 1001)
        let dislike = metadata.reasons(for: .dislike)
        XCTAssertEqual(dislike.map(\.id), [7])
        XCTAssertEqual(dislike.first?.name, "不想看此类内容")
        XCTAssertEqual(dislike.first?.toast, "将减少此类推荐")
        XCTAssertEqual(metadata.reasons(for: .feedback).map(\.id), [8])
        let web = try JSONDecoder.bili.decode(
            RecommendFeedItem.self,
            from: Data(#"{"id":1001,"bvid":"BVweb","title":"Web","owner":{"mid":123,"name":"UP"}}"#.utf8))
        XCTAssertNil(web.asVideoItem()?.recommendationFeedback)
    }
    func testRecommendationFieldsRecoverFromZeroAndNormalizeKnownUnits() throws {
        let json = #"{"bvid":"BVfixture","id":0,"aid":0,"cid":0,"title":"sample","duration":0,"pubdate":0,"pub_date":"1700000000000","player_args":{"aid":42,"cid":77,"duration":"2:03"},"cover_right_text":"3:04","stat":{"view":"1.2万","like":"7","coin":"bad"}}"#
        let video = try XCTUnwrap(JSONDecoder.bili.decode(RecommendFeedItem.self, from: Data(json.utf8)).asVideoItem())
        XCTAssertEqual(video.aid, 42)
        XCTAssertEqual(video.cid, 77)
        XCTAssertEqual(video.duration, 123)
        XCTAssertEqual(video.pubdate, 1_700_000_000)
        XCTAssertEqual(video.stat?.view, 12_000)
        XCTAssertEqual(video.stat?.like, 7)
        XCTAssertNil(video.stat?.coin)
        XCTAssertFalse(video.needsRecommendMetadata)
        let fallback = #"{"bvid":"BVfixture","aid":42,"title":"sample","duration":"bad","player_args":{"duration":0},"cover_right_text":"1:00:30","pubdate":999999999999999999,"ctime":1700000000}"#
        let mapped = try XCTUnwrap(JSONDecoder.bili.decode(RecommendFeedItem.self, from: Data(fallback.utf8)).asVideoItem())
        XCTAssertEqual(mapped.duration, 3_630)
        XCTAssertEqual(mapped.pubdate, 1_700_000_000)
    }
    func testStrictColonAndNumericSearchDurationParsing() throws {
        for bad in ["1::02", "1:abc:2", "1:60", "1:60:00", "-1:12", "0:00", "9223372036854775807:00"] {
            XCTAssertNil(parseColonDurationSeconds(bad), bad)
        }
        XCTAssertEqual(parseColonDurationSeconds("61:05"), 3665)
        XCTAssertEqual(parseColonDurationSeconds("1:02:03"), 3723)
        let search = try JSONDecoder.bili.decode(SearchVideoItem.self, from: Data(#"{"bvid":"BVfixture","title":"sample","duration":"120"}"#.utf8))
        XCTAssertEqual(search.asVideoItem().duration, 120)
        let list = try JSONDecoder.bili.decode(RecommendFeedData.self, from: Data(#"{"item":[],"items":[{"bvid":"BVfixture","title":"sample"}]}"#.utf8))
        XCTAssertEqual(list.feedItems.count, 1)
    }
    func testStaticFillPreservesKnownCardAndRejectsIdentityConflict() throws {
        func video(_ json: String) throws -> VideoItem { try JSONDecoder.bili.decode(VideoItem.self, from: Data(json.utf8)) }
        let fresh = try video(#"{"bvid":"BVfixture","aid":42,"title":"fresh","stat":{"view":21},"duration":120}"#)
        let prior = try video(#"{"bvid":"BVfixture","aid":42,"title":"old","stat":{"view":3},"duration":180,"pubdate":1700000000,"cid":77,"dimension":{"width":1920,"height":1080}}"#)
        let filled = fresh.fillingMissingCatalogMetadata(from: prior)
        XCTAssertEqual(filled.title, "fresh")
        XCTAssertEqual(filled.stat?.view, 21)
        XCTAssertEqual(filled.duration, 120)
        XCTAssertEqual(filled.pubdate, 1_700_000_000)
        XCTAssertEqual(filled.cid, 77)
        XCTAssertEqual(filled.dimension?.width, 1920)
        let conflict = try video(#"{"bvid":"BVfixture","aid":99,"title":"other","duration":200,"pubdate":1700000000}"#)
        XCTAssertEqual(fresh.fillingMissingCatalogMetadata(from: conflict), fresh)
        let invalid = try video(#"{"bvid":"BVfixture","aid":42,"title":"detail","duration":0,"pubdate":0}"#)
        XCTAssertEqual(filled.mergingFilledValues(from: invalid).duration, 120)
        XCTAssertEqual(filled.mergingFilledValues(from: invalid).pubdate, 1_700_000_000)
    }
    func testCellCacheKeepsNewStartupIdentityWithoutChangingDisplay() throws {
        let first = try JSONDecoder.bili.decode(VideoItem.self, from: Data(#"{"bvid":"BVfixture","title":"same","duration":120,"pubdate":1700000000}"#.utf8))
        let second = try JSONDecoder.bili.decode(VideoItem.self, from: Data(#"{"bvid":"BVfixture","title":"same","duration":120,"pubdate":1700000000,"cid":77,"aid":42}"#.utf8))
        var cells = HomeFeedCellStore()
        let original = try XCTUnwrap(cells.update(with: [first]).first)
        let updated = try XCTUnwrap(cells.update(with: [second]).first)
        XCTAssertEqual(original.display, updated.display)
        XCTAssertEqual(updated.video.cid, 77)
        XCTAssertEqual(updated.video.aid, 42)
    }
    func testMetadataSurvivesHydrationSnapshotAndCellCacheUpdates() throws {
        let video = try HomeFeedbackTestData.video()
        let detail = try JSONDecoder.bili.decode(VideoItem.self, from: Data(#"{"bvid":"BV1","title":"详情"}"#.utf8))
        XCTAssertEqual(video.mergingFilledValues(from: detail).recommendationFeedback, video.recommendationFeedback)
        let cached = HomeFeedCachedVideo(video: video)
        let restored = try JSONDecoder.bili.decode(HomeFeedCachedVideo.self, from: JSONEncoder().encode(cached))
        XCTAssertEqual(restored.videoItem.recommendationFeedback, video.recommendationFeedback)
        let legacy = try JSONDecoder.bili.decode(
            HomeFeedCachedVideo.self, from: Data(#"{"bvid":"old","title":"旧缓存"}"#.utf8))
        XCTAssertNil(legacy.recommendationFeedback)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(cached)) as? [String: Any])
        object.removeValue(forKey: "recommendationFeedback")
        let without = try JSONDecoder.bili.decode(
            HomeFeedCachedVideo.self, from: JSONSerialization.data(withJSONObject: object)
        ).videoItem
        var cells = HomeFeedCellStore()
        _ = cells.update(with: [without])
        XCTAssertEqual(cells.update(with: [video]).first?.video.recommendationFeedback, video.recommendationFeedback)
    }
}

nonisolated enum HomeFeedbackTestData {
    static func video(id: Int = 1, mid: Int = 123) throws -> VideoItem {
        let json = """
            {"id":9999,"param":"\(1000 + id)","bvid":"BV\(id)","card_goto":"av","goto":"av","title":"推荐\(id)","owner":{"mid":\(mid),"name":"UP\(mid)"},
             "three_point_v2":[
               {"type":"dislike","reasons":[{"id":"7","name":"不想看此类内容","toast":"将减少此类推荐"},{"id":7,"name":"重复"},{"id":9},{"name":"无 ID"}]},
               {"type":"feedback","reasons":[{"id":8,"name":"看过了","toast":"已反馈"}]},
               {"type":"watch_later","title":"稍后再看"}]}
            """
        return try XCTUnwrap(JSONDecoder.bili.decode(RecommendFeedItem.self, from: Data(json.utf8)).asVideoItem())
    }
}
