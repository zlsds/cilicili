import Foundation
import XCTest

@testable import bili

final class MineAccountRelationsTests: XCTestCase {
    func testFormattedCountCoversBoundaryValues() {
        XCTAssertEqual(MineAccountStatPolicy.formattedCount(nil), "-")
        XCTAssertEqual(MineAccountStatPolicy.formattedCount(0), "0")
        XCTAssertEqual(MineAccountStatPolicy.formattedCount(37), "37")
        XCTAssertEqual(MineAccountStatPolicy.formattedCount(283), "283")
        XCTAssertEqual(MineAccountStatPolicy.formattedCount(9_999), "9999")
        XCTAssertEqual(MineAccountStatPolicy.formattedCount(10_000), "1.0万")
        XCTAssertEqual(MineAccountStatPolicy.formattedCount(12_500), "1.2万")
        XCTAssertEqual(MineAccountStatPolicy.formattedCount(-5), "0")
    }

    func testDecodeNavStatSupportsNumericAndStringValues() throws {
        let numericJSON = Data(#"{"following":283,"follower":37,"dynamic_count":14}"#.utf8)
        let numeric = try JSONDecoder().decode(MineAccountNavStat.self, from: numericJSON)
        XCTAssertEqual(numeric.following, 283)
        XCTAssertEqual(numeric.follower, 37)
        XCTAssertEqual(numeric.dynamicCount, 14)

        let stringJSON = Data(#"{"following":"120","follower":"19","dynamic_count":"3"}"#.utf8)
        let stringDecoded = try JSONDecoder().decode(MineAccountNavStat.self, from: stringJSON)
        XCTAssertEqual(stringDecoded.following, 120)
        XCTAssertEqual(stringDecoded.follower, 19)
        XCTAssertEqual(stringDecoded.dynamicCount, 3)
    }

    func testDecodeRelationPageFiltersInvalidMIDsAndNormalizesFields() throws {
        let json = Data(
            #"""
            {
                "list": [
                    {
                        "mid": 1001,
                        "uname": "  Alice  ",
                        "face": "http://i0.hdslb.com/bfs/face/alice.jpg",
                        "sign": "Hello Bili",
                        "attribute": 6,
                        "mtime": 1700000000
                    },
                    {
                        "mid": 0,
                        "uname": "Invalid"
                    },
                    {
                        "mid": "1002",
                        "uname": "",
                        "face": "",
                        "sign": "",
                        "attribute": 2
                    }
                ],
                "total": "45"
            }
            """#.utf8)

        let page = try JSONDecoder().decode(MineAccountRelationPage.self, from: json)
        XCTAssertEqual(page.total, 45)
        XCTAssertEqual(page.list.count, 2)

        let alice = page.list[0]
        XCTAssertEqual(alice.mid, 1001)
        XCTAssertEqual(alice.displayName, "Alice")
        XCTAssertEqual(alice.normalizedFace, "https://i0.hdslb.com/bfs/face/alice.jpg")
        XCTAssertEqual(alice.sign, "Hello Bili")
        XCTAssertTrue(alice.isFollowing)
        XCTAssertTrue(alice.isMutualFollow)

        let second = page.list[1]
        XCTAssertEqual(second.mid, 1002)
        XCTAssertEqual(second.displayName, "UID 1002")
        XCTAssertNil(second.normalizedFace)
        XCTAssertTrue(second.isFollowing)
        XCTAssertFalse(second.isMutualFollow)
    }

    func testAppendingUniqueDeduplicatesByMIDAndPreservesOrder() {
        let first = [
            MineAccountRelationUser(mid: 1, uname: "One", face: nil),
            MineAccountRelationUser(mid: 2, uname: "Two", face: nil),
        ]
        let second = [
            MineAccountRelationUser(mid: 2, uname: "Two Dup", face: nil),
            MineAccountRelationUser(mid: 0, uname: "Invalid", face: nil),
            MineAccountRelationUser(mid: 3, uname: "Three", face: nil),
        ]

        let merged = MineAccountStatPolicy.appendingUnique(second, to: first)
        XCTAssertEqual(merged.map(\.mid), [1, 2, 3])
        XCTAssertEqual(merged.map(\.uname), ["One", "Two", "Three"])
    }

    func testPaginationHasMoreRespectsTotalAndEmptyPages() {
        let fullPage = (1...20).map { MineAccountRelationUser(mid: $0, uname: "U\($0)", face: nil) }
        XCTAssertTrue(MineAccountRelationPage(list: fullPage, total: 45).hasMore(loadedCount: 20, page: 1, pageSize: 20))
        XCTAssertTrue(MineAccountRelationPage(list: fullPage, total: 45).hasMore(loadedCount: 40, page: 2, pageSize: 20))
        XCTAssertFalse(MineAccountRelationPage(list: fullPage, total: 45).hasMore(loadedCount: 45, page: 3, pageSize: 20))
        XCTAssertFalse(MineAccountRelationPage(list: [], total: 45).hasMore(loadedCount: 20, page: 2, pageSize: 20))

        // Unknown total falls back to checking whether the page was full.
        XCTAssertTrue(MineAccountRelationPage(list: fullPage, total: nil).hasMore(loadedCount: 20, page: 1, pageSize: 20))
        let partialPage = Array(fullPage.prefix(5))
        XCTAssertFalse(MineAccountRelationPage(list: partialPage, total: nil).hasMore(loadedCount: 25, page: 2, pageSize: 20))
    }

    func testFilterMatchesNameSignAndMID() {
        let users = [
            MineAccountRelationUser(mid: 101, uname: "TechGuy", face: nil, sign: "SwiftUI tips"),
            MineAccountRelationUser(mid: 202, uname: "Gamer", face: nil, sign: "RPG walkthrough"),
        ]
        XCTAssertEqual(MineAccountStatPolicy.filtered(users, query: "  ").map(\.mid), [101, 202])
        XCTAssertEqual(MineAccountStatPolicy.filtered(users, query: "swift").map(\.mid), [101])
        XCTAssertEqual(MineAccountStatPolicy.filtered(users, query: "202").map(\.mid), [202])
        XCTAssertEqual(MineAccountStatPolicy.filtered(users, query: "gamer").map(\.mid), [202])
    }

    func testUpdatedAttributeHandlesMutualAndFollowBack() {
        XCTAssertEqual(MineAccountStatPolicy.updatedAttribute(0, isFollowing: true, isKnownFollower: true), 6)
        XCTAssertEqual(MineAccountStatPolicy.updatedAttribute(0, isFollowing: true, isKnownFollower: false), 2)
        XCTAssertEqual(MineAccountStatPolicy.updatedAttribute(6, isFollowing: true, isKnownFollower: false), 6)
        XCTAssertEqual(MineAccountStatPolicy.updatedAttribute(6, isFollowing: false, isKnownFollower: true), 0)
        XCTAssertEqual(MineAccountStatPolicy.updatedAttribute(2, isFollowing: false, isKnownFollower: false), 0)
    }

    func testRelationKindMetadataAndEndpoints() {
        XCTAssertEqual(MineAccountRelationKind.followers.title, "我的粉丝")
        XCTAssertEqual(MineAccountRelationKind.followers.statLabel, "粉丝")
        XCTAssertEqual(MineAccountRelationKind.followers.endpointPath, "/x/relation/followers")

        XCTAssertEqual(MineAccountRelationKind.followings.title, "我的关注")
        XCTAssertEqual(MineAccountRelationKind.followings.statLabel, "关注")
        XCTAssertEqual(MineAccountRelationKind.followings.endpointPath, "/x/relation/followings")
    }
}
