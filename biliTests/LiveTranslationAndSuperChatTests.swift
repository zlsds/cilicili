import XCTest
@testable import bili

final class LiveTranslationAndSuperChatTests: XCTestCase {
    func testParseStandardBracketFormats() {
        let cases: [(input: String, speaker: String?, text: String)] = [
            ("【大家好】", nil, "大家好"),
            ("〖晚上好〗", nil, "晚上好"),
            ("主播【今天吃什么】", "主播", "今天吃什么"),
            ("嘉宾〖明天见〗", "嘉宾", "明天见"),
            ("【主持人：欢迎来到直播间】", "主持人", "欢迎来到直播间"),
            ("【Guest: Hello everyone】", "Guest", "Hello everyone"),
            ("〖翻译君：测试内容〗", "翻译君", "测试内容"),
        ]

        for testCase in cases {
            let parsed = LiveTranslationSubtitleParser.parse(testCase.input)
            XCTAssertNotNil(parsed, "Expected match for: \(testCase.input)")
            XCTAssertEqual(parsed?.speaker, testCase.speaker)
            XCTAssertEqual(parsed?.text, testCase.text)
        }
    }

    func testRejectsEmptyPunctuationAndNonTranslations() {
        let rejected = [
            "",
            "   ",
            "普通弹幕",
            "666",
            "【】",
            "【   】",
            "〖〗",
            "【...】",
            "【。。。！？】",
            "【说话人：】",
            "【说话人：。。。】",
            "【未闭合括号",
        ]

        for raw in rejected {
            XCTAssertNil(LiveTranslationSubtitleParser.parse(raw), "Expected nil for: \(raw)")
        }
    }

    @MainActor
    func testStoreRingBufferCapAndControls() {
        let store = LiveTranslationSubtitleStore(maxEntries: 3)
        XCTAssertNil(store.appendIfTranslation(rawText: "普通弹幕"))

        for index in 1...5 {
            store.appendIfTranslation(rawText: "【第\(index)句】")
        }

        XCTAssertEqual(store.entries.count, 3)
        XCTAssertEqual(store.entries.map(\.text), ["第3句", "第4句", "第5句"])
        XCTAssertEqual(store.collapsedEntries.map(\.text), ["第4句", "第5句"])

        store.isEnabled = false
        XCTAssertNil(store.appendIfTranslation(rawText: "【禁用时不应写入】"))
        XCTAssertEqual(store.entries.count, 3)

        store.clear()
        XCTAssertTrue(store.entries.isEmpty)
    }

    func testDecodeSuperChatDeleteEventLossily() throws {
        let json = """
        {
          "cmd": "SUPER_CHAT_MESSAGE_DELETE",
          "data": {
            "ids": [1001, "1002", "invalid", 1004, null, true, 1003, { "nested": 1 }]
          }
        }
        """.data(using: .utf8)!

        let event = try JSONDecoder().decode(LiveSuperChatDeleteEvent.self, from: json)
        XCTAssertEqual(event.cmd, "SUPER_CHAT_MESSAGE_DELETE")
        XCTAssertEqual(event.ids, [1001, 1002, 1004, 1003])
    }

    func testDecodeSuperChatDeleteEventWithMissingIds() throws {
        let json = """
        {
          "cmd": "SUPER_CHAT_MESSAGE_DELETE",
          "data": {}
        }
        """.data(using: .utf8)!

        let event = try JSONDecoder().decode(LiveSuperChatDeleteEvent.self, from: json)
        XCTAssertTrue(event.ids.isEmpty)
    }

    func testSuperChatQueueInsertDeletePruneAndSort() {
        let now = Date(timeIntervalSince1970: 1_000)
        var queue = LiveSuperChatQueue()

        let expired = LiveSuperChatItem(id: 1, username: "A", message: "old", price: 100, expiresAt: now.addingTimeInterval(-1))
        let midPriceShort = LiveSuperChatItem(id: 2, username: "B", message: "mid1", price: 50, expiresAt: now.addingTimeInterval(30))
        let midPriceLong = LiveSuperChatItem(id: 3, username: "C", message: "mid2", price: 50, expiresAt: now.addingTimeInterval(90))
        let highPrice = LiveSuperChatItem(id: 4, username: "D", message: "high", price: 200, expiresAt: now.addingTimeInterval(15))
        let deleted = LiveSuperChatItem(id: 5, username: "E", message: "retracted", price: 500, expiresAt: now.addingTimeInterval(120))

        queue.insert(expired)
        queue.insert(midPriceShort)
        queue.insert(midPriceLong)
        queue.insert(highPrice)
        queue.insert(deleted)

        XCTAssertEqual(queue.applyDeletion(ids: [5, 999]), 1)
        XCTAssertEqual(queue.pruneExpired(now: now), 1)

        let active = queue.activeItems(now: now)
        XCTAssertEqual(active.map(\.id), [4, 3, 2])
    }
}
