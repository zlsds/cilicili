import CoreGraphics
import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers
import XCTest

@testable import bili

final class DanmakuAndCommentMediaPolishTests: XCTestCase {
    // MARK: - DanmakuPlanCarryPolicy

    func testPlanCarryPolicyKeepsMatchingOrphansInFlightAndRecyclesOthers() {
        let candidates = [
            DanmakuPlanCarryCandidate(itemID: "kept", startTime: 8.0, endTime: 14.0, matchesNextPlan: true),
            DanmakuPlanCarryCandidate(itemID: "orphan-flight", startTime: 9.0, endTime: 13.0, matchesNextPlan: false),
            DanmakuPlanCarryCandidate(itemID: "pre-flight", startTime: 9.8, endTime: 15.0, matchesNextPlan: false),
            DanmakuPlanCarryCandidate(itemID: "expired", startTime: 2.0, endTime: 9.5, matchesNextPlan: false),
        ]

        let actions = DanmakuPlanCarryPolicy.actions(for: candidates, at: 10.0)
        XCTAssertEqual(
            actions,
            [
                .keepActive(itemID: "kept"),
                .orphanUntilEnd(itemID: "orphan-flight", endTime: 13.0),
                .recycle(itemID: "pre-flight"),
                .recycle(itemID: "expired"),
            ])
    }

    func testPlanCarryPolicyRecyclesUnmatchedWhenPlaybackTimeNotFinite() {
        let candidate = DanmakuPlanCarryCandidate(
            itemID: "unmatched", startTime: 1.0, endTime: 10.0, matchesNextPlan: false)
        XCTAssertEqual(DanmakuPlanCarryPolicy.actions(for: [candidate], at: .nan), [.recycle(itemID: "unmatched")])
        XCTAssertEqual(DanmakuPlanCarryPolicy.actions(for: [candidate], at: .infinity), [.recycle(itemID: "unmatched")])
    }

    // MARK: - DanmakuAdmitPolicy

    func testAdmitPolicyProtectsAlreadyVisibleItemsUnderDensityCap() {
        let candidateIDs = ["old-1", "old-2", "old-3", "stale-new", "fresh-new", "upcoming-new"]
        let startTimes: [String: Double] = [
            "old-1": 5.0,
            "old-2": 6.0,
            "old-3": 7.0,
            "stale-new": 9.0,     // older than now - 0.35 (would pop in mid-flight)
            "fresh-new": 9.8,     // within 0.35s of now
            "upcoming-new": 10.2,
        ]
        let alreadyVisible: Set<String> = ["old-1", "old-2", "old-3"]

        let admitted = DanmakuAdmitPolicy.admittedIDs(
            candidateIDs: candidateIDs,
            candidateStartTimes: startTimes,
            alreadyVisibleIDs: alreadyVisible,
            cap: 4,
            now: 10.0,
            fresh: false)

        XCTAssertEqual(admitted, ["old-1", "old-2", "old-3", "fresh-new"])
    }

    func testAdmitPolicyFreshPassPrefersNewestActiveThenUpcoming() {
        let candidateIDs = ["a", "b", "c", "d", "future-1", "future-2"]
        let startTimes: [String: Double] = [
            "a": 1.0, "b": 2.0, "c": 3.0, "d": 4.0, "future-1": 5.5, "future-2": 6.0,
        ]

        let admitted = DanmakuAdmitPolicy.admittedIDs(
            candidateIDs: candidateIDs,
            candidateStartTimes: startTimes,
            alreadyVisibleIDs: [],
            cap: 3,
            now: 5.0,
            fresh: true)

        XCTAssertEqual(admitted, ["b", "c", "d"])

        let admittedWithRoom = DanmakuAdmitPolicy.admittedIDs(
            candidateIDs: candidateIDs,
            candidateStartTimes: startTimes,
            alreadyVisibleIDs: [],
            cap: 5,
            now: 5.0,
            fresh: true)

        XCTAssertEqual(admittedWithRoom, ["a", "b", "c", "d", "future-1"])
    }

    func testAdmitPolicyCanAdmitNewItemProtectsSelfSentAndVisibleItems() {
        XCTAssertTrue(
            DanmakuAdmitPolicy.canAdmitNewItem(
                itemID: "self", itemStartTime: 10.0, isSelfSent: true, alreadyVisibleIDs: [],
                activeCount: 100, cap: 20, now: 10.0, isFreshPass: false))
        XCTAssertTrue(
            DanmakuAdmitPolicy.canAdmitNewItem(
                itemID: "visible", itemStartTime: 8.0, isSelfSent: false, alreadyVisibleIDs: ["visible"],
                activeCount: 25, cap: 20, now: 10.0, isFreshPass: false))
        XCTAssertFalse(
            DanmakuAdmitPolicy.canAdmitNewItem(
                itemID: "new-blocked", itemStartTime: 10.0, isSelfSent: false, alreadyVisibleIDs: [],
                activeCount: 20, cap: 20, now: 10.0, isFreshPass: false))
        XCTAssertTrue(
            DanmakuAdmitPolicy.canAdmitNewItem(
                itemID: "new-allowed-in-grace", itemStartTime: 8.0, isSelfSent: false, alreadyVisibleIDs: [],
                activeCount: 10, cap: 20, now: 10.0, isFreshPass: false, lateGraceSeconds: 3.0))
        XCTAssertFalse(
            DanmakuAdmitPolicy.canAdmitNewItem(
                itemID: "too-late", itemStartTime: 6.5, isSelfSent: false, alreadyVisibleIDs: [],
                activeCount: 10, cap: 20, now: 10.0, isFreshPass: false, lateGraceSeconds: 3.0))
    }

    // MARK: - Unified DanmakuSharedTextGlyphCache Bounds & Oversized Clamp

    func testUnifiedGlyphCacheBudgetAndOversizedClamp() {
        XCTAssertEqual(DanmakuSharedTextGlyphCache.maxTotalCostBytes, 40 * 1024 * 1024)
        XCTAssertEqual(DanmakuSharedTextGlyphCache.maxCountLimit, 640)

        // Normal danmaku glyph fits well under caps
        XCTAssertTrue(DanmakuSharedTextGlyphCache.shouldCache(pixelWidth: 600, pixelHeight: 96, byteCost: 230_400))
        // Zero / negative dimensions rejected
        XCTAssertFalse(DanmakuSharedTextGlyphCache.shouldCache(pixelWidth: 0, pixelHeight: 96, byteCost: 100))
        XCTAssertFalse(DanmakuSharedTextGlyphCache.shouldCache(pixelWidth: 100, pixelHeight: 100, byteCost: 0))
        // Oversized pixel area rejected (4096 x 512 = 2,097,152 > 1,048,576)
        XCTAssertFalse(DanmakuSharedTextGlyphCache.shouldCache(pixelWidth: 4096, pixelHeight: 512, byteCost: 1_000_000))
        // Oversized byte cost rejected (> 4 MB)
        XCTAssertFalse(
            DanmakuSharedTextGlyphCache.shouldCache(pixelWidth: 800, pixelHeight: 800, byteCost: 5 * 1024 * 1024))
    }

    // MARK: - StreamingAnimatedImageDecoder & AnimatedImageFrameTiming

    func testAnimatedImageFrameTimingNormalizesGIFAndWebPDelays() {
        XCTAssertEqual(AnimatedImageFrameTiming.normalizedDelay(rawSeconds: nil), 0.1, accuracy: 0.0001)
        XCTAssertEqual(AnimatedImageFrameTiming.normalizedDelay(rawSeconds: .nan), 0.1, accuracy: 0.0001)
        XCTAssertEqual(AnimatedImageFrameTiming.normalizedDelay(rawSeconds: .infinity), 0.1, accuracy: 0.0001)
        XCTAssertEqual(AnimatedImageFrameTiming.normalizedDelay(rawSeconds: 0.0), 0.1, accuracy: 0.0001)
        XCTAssertEqual(AnimatedImageFrameTiming.normalizedDelay(rawSeconds: 0.005), 0.1, accuracy: 0.0001)
        XCTAssertEqual(AnimatedImageFrameTiming.normalizedDelay(rawSeconds: 0.04), 0.04, accuracy: 0.0001)
        XCTAssertEqual(AnimatedImageFrameTiming.normalizedDelay(rawSeconds: 120.0), 60.0, accuracy: 0.0001)

        let gifProps: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFUnclampedDelayTime: 0.08,
                kCGImagePropertyGIFDelayTime: 0.12,
            ]
        ]
        XCTAssertEqual(AnimatedImageFrameTiming.normalizedDelay(from: gifProps), 0.08, accuracy: 0.0001)

        let webpProps: [CFString: Any] = [
            kCGImagePropertyWebPDictionary: [
                kCGImagePropertyWebPDelayTime: 0.06
            ]
        ]
        XCTAssertEqual(AnimatedImageFrameTiming.normalizedDelay(from: webpProps), 0.06, accuracy: 0.0001)

        XCTAssertEqual(AnimatedImageFrameTiming.targetMaxPixelSize(frameCount: 1, requestedMaxPixelSize: 10_000), 8_192)
        XCTAssertEqual(AnimatedImageFrameTiming.targetMaxPixelSize(frameCount: 10, requestedMaxPixelSize: 4_000), 1_600)
        XCTAssertEqual(AnimatedImageFrameTiming.targetMaxPixelSize(frameCount: 10, requestedMaxPixelSize: 900), 900)
    }

    func testStreamingAnimatedImageDecoderDecodesSingleFramesOnDemand() async throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("cilicili-stream-test-\(UUID().uuidString).gif")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        guard let destination = CGImageDestinationCreateWithURL(
            tempURL as CFURL, UTType.gif.identifier as CFString, 2, nil)
        else {
            XCTFail("Failed to create GIF destination")
            return
        }
        let fileProperties: [CFString: Any] = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]]
        CGImageDestinationSetProperties(destination, fileProperties as CFDictionary)

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16), format: format)
        for (color, delay) in [(UIColor.red, 0.05), (UIColor.blue, 0.09)] {
            let img = renderer.image { ctx in
                color.setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
            }
            guard let cg = img.cgImage else { continue }
            let frameProps: [CFString: Any] = [
                kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFUnclampedDelayTime: delay]
            ]
            CGImageDestinationAddImage(destination, cg, frameProps as CFDictionary)
        }
        XCTAssertTrue(CGImageDestinationFinalize(destination))

        let decoder = StreamingAnimatedImageDecoder(fileURL: tempURL, maxPixelSize: 128)
        let count = await decoder.frameCount()
        XCTAssertEqual(count, 2)

        let frame0 = await decoder.decodeFrame(at: 0)
        XCTAssertEqual(frame0?.count, 2)
        XCTAssertEqual(frame0?.image.width, 16)
        XCTAssertEqual(frame0?.delay ?? 0, 0.05, accuracy: 0.01)

        let frame1 = await decoder.decodeFrame(at: 1)
        XCTAssertEqual(frame1?.count, 2)
        XCTAssertEqual(frame1?.delay ?? 0, 0.09, accuracy: 0.01)

        let outOfRange = await decoder.decodeFrame(at: 2)
        XCTAssertNil(outOfRange)
    }

    // MARK: - ZoomyViewerDismissGesturePolicy (Leading-Edge)

    func testLeadingEdgeDismissPolicyOnlyAcceptsRightwardPullFromEdge() {
        XCTAssertTrue(
            ZoomyViewerDismissGesturePolicy.isLeadingEdgeDismissPull(CGSize(width: 60, height: 10), startX: 18))
        XCTAssertFalse(
            ZoomyViewerDismissGesturePolicy.isLeadingEdgeDismissPull(CGSize(width: 60, height: 10), startX: 120))
        XCTAssertFalse(
            ZoomyViewerDismissGesturePolicy.isLeadingEdgeDismissPull(CGSize(width: -60, height: 10), startX: 10))
        XCTAssertFalse(
            ZoomyViewerDismissGesturePolicy.isLeadingEdgeDismissPull(CGSize(width: 20, height: 60), startX: 10))

        XCTAssertTrue(ZoomyViewerDismissGesturePolicy.shouldDismissFromLeadingEdge(translationX: 120, velocityX: 0))
        XCTAssertTrue(ZoomyViewerDismissGesturePolicy.shouldDismissFromLeadingEdge(translationX: 60, velocityX: 900))
        XCTAssertFalse(ZoomyViewerDismissGesturePolicy.shouldDismissFromLeadingEdge(translationX: 40, velocityX: 200))
    }

    // MARK: - CommentPanelDismissPolicy

    func testCommentPanelDismissPolicyPullDownAndRightSwipe() {
        // Pull down only begins when scroll view is at top
        XCTAssertTrue(CommentPanelDismissPolicy.canBeginPullDown(isScrollAtTop: true, translation: CGSize(width: 8, height: 40)))
        XCTAssertFalse(CommentPanelDismissPolicy.canBeginPullDown(isScrollAtTop: false, translation: CGSize(width: 8, height: 40)))
        XCTAssertFalse(CommentPanelDismissPolicy.canBeginPullDown(isScrollAtTop: true, translation: CGSize(width: 40, height: 20)))

        XCTAssertTrue(CommentPanelDismissPolicy.shouldDismissPullDown(translationY: 120, velocityY: 0))
        XCTAssertTrue(CommentPanelDismissPolicy.shouldDismissPullDown(translationY: 50, velocityY: 950))
        XCTAssertFalse(CommentPanelDismissPolicy.shouldDismissPullDown(translationY: 40, velocityY: 200))

        // Right swipe only begins from leading edge
        XCTAssertTrue(CommentPanelDismissPolicy.canBeginRightSwipe(startX: 16, translation: CGSize(width: 40, height: 6)))
        XCTAssertFalse(CommentPanelDismissPolicy.canBeginRightSwipe(startX: 80, translation: CGSize(width: 40, height: 6)))
        XCTAssertFalse(CommentPanelDismissPolicy.canBeginRightSwipe(startX: 16, translation: CGSize(width: -40, height: 6)))

        XCTAssertTrue(CommentPanelDismissPolicy.shouldDismissRightSwipe(translationX: 110, velocityX: 0))
        XCTAssertTrue(CommentPanelDismissPolicy.shouldDismissRightSwipe(translationX: 50, velocityX: 900))
        XCTAssertFalse(CommentPanelDismissPolicy.shouldDismissRightSwipe(translationX: 40, velocityX: 200))
    }

    // MARK: - BiliEmoteTextRenderPathPolicy

    func testBiliEmoteTextRenderPathPolicySelectsPlainSwiftUITextOnlyForPureProse() {
        func check(
            _ text: String,
            hasContentEmotes: Bool = false,
            hasContentMentions: Bool = false,
            hasContentTopics: Bool = false,
            hasContentVote: Bool = false,
            hasInlineEmotes: Bool = false,
            hasLeadingName: Bool = false,
            showsLeadingUPBadge: Bool = false,
            hasOnEmoteTap: Bool = false,
            hasOnNonLinkTap: Bool = false,
            hasOnExpand: Bool = false,
            hasTimestampJumpContext: Bool = false
        ) -> Bool {
            BiliEmoteTextRenderPathPolicy.canUsePlainSwiftUIText(
                text: text,
                hasContentEmotes: hasContentEmotes,
                hasContentMentions: hasContentMentions,
                hasContentTopics: hasContentTopics,
                hasContentVote: hasContentVote,
                hasInlineEmotes: hasInlineEmotes,
                hasLeadingName: hasLeadingName,
                showsLeadingUPBadge: showsLeadingUPBadge,
                hasOnEmoteTap: hasOnEmoteTap,
                hasOnNonLinkTap: hasOnNonLinkTap,
                hasOnExpand: hasOnExpand,
                hasTimestampJumpContext: hasTimestampJumpContext)
        }

        // Pure prose takes the fast SwiftUI Text path
        XCTAssertTrue(check("这个视频剪辑得真不错，节奏很舒服！"))
        XCTAssertTrue(check("   "))
        // Plain timestamp text with NO jump context stays on fast path
        XCTAssertTrue(check("今天 12:30 吃午饭", hasTimestampJumpContext: false))

        // Timestamps WITH jump context fall back to rich label
        XCTAssertFalse(check("空降 02:15 开始高能", hasTimestampJumpContext: true))

        // Interactive tokens fall back immediately
        XCTAssertFalse(check("看看 @某位UP主 怎么说"))
        XCTAssertFalse(check("参加 #夏日打卡# 活动"))
        XCTAssertFalse(check("网址 https://example.com/a"))
        XCTAssertFalse(check("打开 www.bilibili.com"))
        XCTAssertFalse(check("去看 BV1xx411c7mD"))
        XCTAssertFalse(check("旧稿 av170001"))
        XCTAssertFalse(check("专栏 cv12345"))
        XCTAssertFalse(check("{vote:123}"))

        // Rich metadata or callbacks fall back immediately
        XCTAssertFalse(check("纯文字", hasContentEmotes: true))
        XCTAssertFalse(check("纯文字", hasContentMentions: true))
        XCTAssertFalse(check("纯文字", hasContentTopics: true))
        XCTAssertFalse(check("纯文字", hasContentVote: true))
        XCTAssertFalse(check("纯文字", hasInlineEmotes: true))
        XCTAssertFalse(check("纯文字", hasLeadingName: true))
        XCTAssertFalse(check("纯文字", showsLeadingUPBadge: true))
        XCTAssertFalse(check("纯文字", hasOnEmoteTap: true))
        XCTAssertFalse(check("纯文字", hasOnNonLinkTap: true))
        XCTAssertFalse(check("纯文字", hasOnExpand: true))
    }
}
