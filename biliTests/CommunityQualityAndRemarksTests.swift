import XCTest
@testable import bili

nonisolated private struct StubNestedReply: NestedReplySortable, Equatable {
    let id: Int64
    let likeCount: Int
    let ctime: Int64
}

final class CommunityQualityAndRemarksTests: XCTestCase {
    func testSortNestedRepliesHotBreaksTiesByCtimeDesc() {
        let replies = [
            StubNestedReply(id: 1, likeCount: 10, ctime: 100),
            StubNestedReply(id: 2, likeCount: 25, ctime: 150),
            StubNestedReply(id: 3, likeCount: 10, ctime: 300),
            StubNestedReply(id: 4, likeCount: 25, ctime: 200)
        ]

        let sorted = sortNestedReplies(replies, order: .hot)
        XCTAssertEqual(sorted.map(\.id), [4, 2, 3, 1])
    }

    func testSortNestedRepliesNewestAndOldest() {
        let replies = [
            StubNestedReply(id: 1, likeCount: 5, ctime: 300),
            StubNestedReply(id: 2, likeCount: 50, ctime: 100),
            StubNestedReply(id: 3, likeCount: 1, ctime: 200)
        ]

        XCTAssertEqual(sortNestedReplies(replies, order: .newest).map(\.id), [1, 3, 2])
        XCTAssertEqual(sortNestedReplies(replies, order: .oldest).map(\.id), [2, 3, 1])
    }

    func testCommentUpExemptionPolicy() {
        XCTAssertTrue(CommentUpExemptionPolicy.isExempt(isUpLiked: true, isUpReplied: false, isAuthorUP: false))
        XCTAssertTrue(CommentUpExemptionPolicy.isExempt(isUpLiked: false, isUpReplied: true, isAuthorUP: false))
        XCTAssertTrue(CommentUpExemptionPolicy.isExempt(isUpLiked: false, isUpReplied: false, isAuthorUP: true))
        XCTAssertFalse(CommentUpExemptionPolicy.isExempt(isUpLiked: false, isUpReplied: false, isAuthorUP: false))

        XCTAssertFalse(
            CommentUpExemptionPolicy.shouldFilter(
                isUpLiked: true,
                isUpReplied: false,
                isAuthorUP: false,
                matchesFilter: true
            )
        )
        XCTAssertTrue(
            CommentUpExemptionPolicy.shouldFilter(
                isUpLiked: false,
                isUpReplied: false,
                isAuthorUP: false,
                matchesFilter: true
            )
        )
    }

    func testFeedQualityFilterDisabledAllowsEverything() {
        let config = FeedQualityFilterConfig(isEnabled: false, hidesAdCards: true)
        let candidate = FeedQualityFilterCandidate(viewCount: 10_000, likeCount: 0, coinCount: 0, isAd: true)
        XCTAssertFalse(FeedQualityFilterEngine.shouldHide(candidate, config: config, followedMIDs: []))
    }

    func testFeedQualityFilterCardFlags() {
        let config = FeedQualityFilterConfig(
            isEnabled: true,
            minLikeToViewRatio: 0,
            minCoinToLikeRatio: 0,
            hidesAdCards: true,
            hidesLivePromoCards: true,
            hidesChargingExclusiveCards: true
        )

        XCTAssertTrue(
            FeedQualityFilterEngine.shouldHide(
                FeedQualityFilterCandidate(viewCount: 500, likeCount: 500, coinCount: 500, isAd: true),
                config: config,
                followedMIDs: []
            )
        )
        XCTAssertTrue(
            FeedQualityFilterEngine.shouldHide(
                FeedQualityFilterCandidate(viewCount: 500, likeCount: 500, coinCount: 500, isLivePromo: true),
                config: config,
                followedMIDs: []
            )
        )
        XCTAssertTrue(
            FeedQualityFilterEngine.shouldHide(
                FeedQualityFilterCandidate(viewCount: 500, likeCount: 500, coinCount: 500, isChargingExclusive: true),
                config: config,
                followedMIDs: []
            )
        )
    }

    func testFeedQualityFilterLowViewExemptionAndRatios() {
        let config = FeedQualityFilterConfig(
            isEnabled: true,
            minLikeToViewRatio: 0.02,
            minCoinToLikeRatio: 0.1,
            exemptsFollowedUPs: true,
            minViewsForRatioCheck: 1000
        )

        let freshVideo = FeedQualityFilterCandidate(viewCount: 999, likeCount: 0, coinCount: 0, uploaderMID: 42)
        XCTAssertFalse(FeedQualityFilterEngine.shouldHide(freshVideo, config: config, followedMIDs: []))

        let lowLikeRatio = FeedQualityFilterCandidate(viewCount: 1000, likeCount: 19, coinCount: 10, uploaderMID: 42)
        XCTAssertTrue(FeedQualityFilterEngine.shouldHide(lowLikeRatio, config: config, followedMIDs: []))

        let lowCoinRatio = FeedQualityFilterCandidate(viewCount: 1000, likeCount: 50, coinCount: 4, uploaderMID: 42)
        XCTAssertTrue(FeedQualityFilterEngine.shouldHide(lowCoinRatio, config: config, followedMIDs: []))

        let zeroLikeWithCoinRatio = FeedQualityFilterCandidate(viewCount: 1000, likeCount: 0, coinCount: 0, uploaderMID: 42)
        XCTAssertTrue(FeedQualityFilterEngine.shouldHide(zeroLikeWithCoinRatio, config: config, followedMIDs: []))

        let healthyVideo = FeedQualityFilterCandidate(viewCount: 1000, likeCount: 50, coinCount: 5, uploaderMID: 42)
        XCTAssertFalse(FeedQualityFilterEngine.shouldHide(healthyVideo, config: config, followedMIDs: []))
    }

    func testFeedQualityFilterFollowedUPWhitelist() {
        let config = FeedQualityFilterConfig(
            isEnabled: true,
            minLikeToViewRatio: 0.05,
            minCoinToLikeRatio: 0.2,
            exemptsFollowedUPs: true,
            minViewsForRatioCheck: 1000
        )
        let candidate = FeedQualityFilterCandidate(viewCount: 10_000, likeCount: 1, coinCount: 0, uploaderMID: 777)

        XCTAssertFalse(FeedQualityFilterEngine.shouldHide(candidate, config: config, followedMIDs: [777]))
        XCTAssertTrue(FeedQualityFilterEngine.shouldHide(candidate, config: config, followedMIDs: [888]))

        var nonExemptConfig = config
        nonExemptConfig.exemptsFollowedUPs = false
        XCTAssertTrue(FeedQualityFilterEngine.shouldHide(candidate, config: nonExemptConfig, followedMIDs: [777]))
    }

    @MainActor
    func testUploaderLocalRemarkStoreCRUDAndDisplayName() {
        let suiteName = "cc.bili.tests.remarks.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }

        let store = UploaderLocalRemarkStore(userDefaults: defaults)
        XCTAssertNil(store.remark(forMID: 123))
        XCTAssertEqual(store.displayName(forMID: 123, originalName: "Original"), "Original")

        store.setRemark("  Tech Reviewer  ", forMID: 123)
        XCTAssertEqual(store.remark(forMID: 123), "Tech Reviewer")
        XCTAssertEqual(store.displayName(forMID: 123, originalName: "Original"), "Original（Tech Reviewer）")

        store.replacesNicknameGlobally = true
        XCTAssertEqual(store.displayName(forMID: 123, originalName: "Original"), "Tech Reviewer")

        let reloaded = UploaderLocalRemarkStore(userDefaults: defaults)
        XCTAssertEqual(reloaded.remark(forMID: 123), "Tech Reviewer")
        XCTAssertTrue(reloaded.replacesNicknameGlobally)

        reloaded.setRemark("   \n  ", forMID: 123)
        XCTAssertNil(reloaded.remark(forMID: 123))
        XCTAssertEqual(reloaded.displayName(forMID: 123, originalName: "Original"), "Original")
    }

    @MainActor
    func testUploaderLocalRemarkStoreJSONExportImport() throws {
        let sourceSuite = "cc.bili.tests.remarks.export.\(UUID().uuidString)"
        let targetSuite = "cc.bili.tests.remarks.import.\(UUID().uuidString)"
        let sourceDefaults = UserDefaults(suiteName: sourceSuite)!
        let targetDefaults = UserDefaults(suiteName: targetSuite)!
        addTeardownBlock {
            sourceDefaults.removePersistentDomain(forName: sourceSuite)
            targetDefaults.removePersistentDomain(forName: targetSuite)
        }

        let exporter = UploaderLocalRemarkStore(userDefaults: sourceDefaults)
        exporter.setRemark("Alpha", forMID: 1)
        exporter.setRemark("Beta", forMID: 2)

        let data = try XCTUnwrap(exporter.exportJSON())

        let importer = UploaderLocalRemarkStore(userDefaults: targetDefaults)
        let count = try importer.importJSON(data)
        XCTAssertEqual(count, 2)
        XCTAssertEqual(importer.remark(forMID: 1), "Alpha")
        XCTAssertEqual(importer.remark(forMID: 2), "Beta")

        let sparseJSON = Data(#"{"3":"  Gamma  ","4":"   ","":"Ignored"}"#.utf8)
        let sparseCount = try importer.importJSON(sparseJSON)
        XCTAssertEqual(sparseCount, 1)
        XCTAssertEqual(importer.remark(forMID: 3), "Gamma")
        XCTAssertNil(importer.remark(forMID: 4))

        XCTAssertThrowsError(try importer.importJSON(Data("not-json".utf8)))
    }
}
