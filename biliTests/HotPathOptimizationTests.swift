import CoreGraphics
import Foundation
import QuartzCore
import UIKit
import XCTest

@testable import bili

final class HotPathOptimizationTests: XCTestCase {
    // MARK: - Area 1: Dynamic Feed Rich-Text

    @MainActor
    func testDynamicPreviewCacheReuseSharedOverflowAndInvalidation() throws {
        DynamicAttributedTextLabel.clearRenderCache()
        defer { DynamicAttributedTextLabel.clearRenderCache() }

        let longText = Array(repeating: "这是一段用来验证动态富文本预览缓存与跳过重复布局的长正文内容。", count: 14).joined()
        let longInput = DynamicAttributedTextInput.dynamicFeedBody(
            segments: [.text(longText)], emoteSize: 20, maxLines: 3)
        let rendered = longInput.render()
        XCTAssertTrue(rendered.missingImageURLs.isEmpty)

        let label = DynamicTextKitAttributedLabel()
        label.numberOfLines = 3
        label.expansionTint = .systemBlue
        label.onExpand = {}
        label.attributedText = rendered.attributedString
        label.overflowInputKey = longInput.cacheKey

        let firstSize = label.measuredSize(fittingWidth: 320)
        XCTAssertGreaterThan(firstSize.height, 0)
        XCTAssertEqual(label.debugPreviewComputeCount, 1)

        // Same width / inputs / tint / onExpand must skip InlineTextExpansion.preview completely.
        let secondSize = label.measuredSize(fittingWidth: 320)
        XCTAssertEqual(secondSize, firstSize)
        XCTAssertEqual(label.debugPreviewComputeCount, 1)

        let previewKey = DynamicAttributedTextInput.inlinePreviewCacheKey(
            inputKey: longInput.cacheKey, width: 320, maxLines: 3, tintKey: UIColor.systemBlue.rgbaCacheKey)
        XCTAssertEqual(InlineTextExpansion.cachedPreviewStatus(forKey: previewKey), true)

        // Shared overflow result must be populated directly by configureTextContainer without duplicate TextKit work.
        XCTAssertEqual(
            DynamicAttributedTextInput.cachedLineOverflow(forInputKey: longInput.cacheKey, width: 320, maxLines: 3),
            true)
        XCTAssertTrue(longInput.exceedsMaximumLineCount(fittingWidth: 320))

        // Width change invalidates.
        _ = label.measuredSize(fittingWidth: 260)
        XCTAssertEqual(label.debugPreviewComputeCount, 2)

        // numberOfLines change invalidates.
        label.numberOfLines = 2
        _ = label.measuredSize(fittingWidth: 260)
        XCTAssertEqual(label.debugPreviewComputeCount, 3)

        // expansionTint change invalidates.
        label.expansionTint = .systemPink
        _ = label.measuredSize(fittingWidth: 260)
        XCTAssertEqual(label.debugPreviewComputeCount, 4)

        // Disabling onExpand restores full text cleanly; re-enabling recomputes preview.
        label.onExpand = nil
        _ = label.measuredSize(fittingWidth: 260)
        XCTAssertEqual(label.accessibilityLabel, rendered.attributedString.string)
        label.onExpand = {}
        _ = label.measuredSize(fittingWidth: 260)
        XCTAssertEqual(label.debugPreviewComputeCount, 5)

        // Short text records false in both caches.
        let shortInput = DynamicAttributedTextInput.dynamicFeedBody(
            segments: [.text("短动态")], emoteSize: 20, maxLines: 3)
        let shortRendered = shortInput.render()
        label.numberOfLines = 3
        label.expansionTint = .systemBlue
        label.attributedText = shortRendered.attributedString
        label.overflowInputKey = shortInput.cacheKey
        _ = label.measuredSize(fittingWidth: 320)
        let shortPreviewKey = DynamicAttributedTextInput.inlinePreviewCacheKey(
            inputKey: shortInput.cacheKey, width: 320, maxLines: 3, tintKey: UIColor.systemBlue.rgbaCacheKey)
        XCTAssertEqual(InlineTextExpansion.cachedPreviewStatus(forKey: shortPreviewKey), false)
        XCTAssertEqual(
            DynamicAttributedTextInput.cachedLineOverflow(forInputKey: shortInput.cacheKey, width: 320, maxLines: 3),
            false)
    }

    func testDynamicLineOverflowLRURetainsHotEntryPast512() {
        DynamicAttributedTextInput.clearLineOverflowCache()
        defer { DynamicAttributedTextInput.clearLineOverflowCache() }

        DynamicAttributedTextInput.recordLineOverflow(true, forInputKey: "hot-0", width: 320, maxLines: 3)
        for i in 1...511 {
            DynamicAttributedTextInput.recordLineOverflow(false, forInputKey: "cold-\(i)", width: 320, maxLines: 3)
        }
        // Touch hot-0 so it moves to MRU before overflow evictions.
        XCTAssertEqual(
            DynamicAttributedTextInput.cachedLineOverflow(forInputKey: "hot-0", width: 320, maxLines: 3),
            true)

        for i in 512...525 {
            DynamicAttributedTextInput.recordLineOverflow(false, forInputKey: "cold-\(i)", width: 320, maxLines: 3)
        }

        XCTAssertEqual(
            DynamicAttributedTextInput.cachedLineOverflow(forInputKey: "hot-0", width: 320, maxLines: 3),
            true,
            "Hot entry must survive past 512 insertions under LRU")
        XCTAssertNil(
            DynamicAttributedTextInput.cachedLineOverflow(forInputKey: "cold-1", width: 320, maxLines: 3),
            "Oldest untouched cold entry must be evicted under LRU")
    }

    @MainActor
    func testBenchmarkDynamicPreviewCacheHitVsMiss() {
        DynamicAttributedTextLabel.clearRenderCache()
        defer { DynamicAttributedTextLabel.clearRenderCache() }

        let longText = Array(repeating: "动态正文基准测试文本包含中文与英文 Benchmark 内容。", count: 14).joined()
        let input = DynamicAttributedTextInput.dynamicFeedBody(
            segments: [.text(longText)], emoteSize: 20, maxLines: 3)
        let attributed = input.render().attributedString
        let tint = UIColor.systemBlue
        let previewKey = DynamicAttributedTextInput.inlinePreviewCacheKey(
            inputKey: input.cacheKey, width: 340, maxLines: 3, tintKey: tint.rgbaCacheKey)

        let uncachedOps = 30
        let t0 = CFAbsoluteTimeGetCurrent()
        for _ in 0..<uncachedOps {
            InlineTextExpansion.clearCache()
            _ = InlineTextExpansion.preview(attributed, width: 340, lineLimit: 3, tint: tint, cacheKey: nil)
        }
        let uncachedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000

        // Warm once, then benchmark cache hits + shared overflow lookup.
        _ = InlineTextExpansion.preview(attributed, width: 340, lineLimit: 3, tint: tint, cacheKey: previewKey)
        DynamicAttributedTextInput.recordLineOverflow(true, forInputKey: input.cacheKey, width: 340, maxLines: 3)
        let cachedOps = 2_000
        let t1 = CFAbsoluteTimeGetCurrent()
        var hits = 0
        for _ in 0..<cachedOps {
            if InlineTextExpansion.preview(attributed, width: 340, lineLimit: 3, tint: tint, cacheKey: previewKey) != nil {
                hits += 1
            }
            if input.exceedsMaximumLineCount(fittingWidth: 340) {
                hits += 1
            }
        }
        let cachedMs = (CFAbsoluteTimeGetCurrent() - t1) * 1000
        XCTAssertEqual(hits, cachedOps * 2)

        let uncachedPerOp = uncachedMs / Double(uncachedOps)
        let cachedPerOp = cachedMs / Double(cachedOps)
        let speedup = uncachedPerOp / max(cachedPerOp, 0.000_001)
        print(String(
            format: "[BENCH][DynamicRichText] uncached=%.3fms/op (%d ops, %.2fms) cached=%.5fms/op (%d ops, %.2fms) speedup=%.1fx",
            uncachedPerOp, uncachedOps, uncachedMs, cachedPerOp, cachedOps, cachedMs, speedup))
        XCTAssertGreaterThan(speedup, 10.0)
    }

    // MARK: - Area 2: Danmaku Hot Path

    func testDanmakuGlyphCacheKeyEqualityAndStringCompatibility() {
        let settings = DanmakuSettings.default
        let base = DanmakuItem(
            id: "d1", time: 1.0, mode: 1, fontSize: 25, color: 0xFFFFFF, colorful: 0, text: "前方高能",
            isSelfSent: false, mergedCount: 1)
        let baseZeroMerge = DanmakuItem(
            id: "d2", time: 2.0, mode: 1, fontSize: 25, color: 0xFFFFFF, colorful: 0, text: "前方高能",
            isSelfSent: false, mergedCount: 0)
        let keyA = DanmakuGlyphCacheKey(item: base, viewportWidth: 430, settings: settings, scale: 3)
        let keyB = DanmakuGlyphCacheKey(item: baseZeroMerge, viewportWidth: 430, settings: settings, scale: 3)
        XCTAssertEqual(keyA, keyB)
        XCTAssertEqual(keyA.hashValue, keyB.hashValue)
        XCTAssertEqual(
            keyA.stringRepresentation,
            DanmakuSynchronizedLayerView.cacheKey(for: base, viewportWidth: 430, settings: settings, scale: 3))

        // Different attributes produce distinct keys.
        XCTAssertNotEqual(keyA, DanmakuGlyphCacheKey(item: base, viewportWidth: 844, settings: settings, scale: 3))
        XCTAssertNotEqual(keyA, DanmakuGlyphCacheKey(item: base, viewportWidth: 430, settings: settings, scale: 2))
        XCTAssertNotEqual(
            keyA,
            DanmakuGlyphCacheKey(item: base.withMergedCount(3), viewportWidth: 430, settings: settings, scale: 3))
        let colored = DanmakuItem(id: "d3", time: 1.0, mode: 1, fontSize: 25, color: 0xFB7299, text: "前方高能")
        XCTAssertNotEqual(keyA, DanmakuGlyphCacheKey(item: colored, viewportWidth: 430, settings: settings, scale: 3))
        let selfSent = DanmakuItem(
            id: "d4", time: 1.0, mode: 1, fontSize: 25, color: 0xFFFFFF, text: "前方高能", isSelfSent: true)
        XCTAssertNotEqual(keyA, DanmakuGlyphCacheKey(item: selfSent, viewportWidth: 430, settings: settings, scale: 3))

        // Multiple emotes are order-independent and match exact string format.
        let emoteA = BiliInlineEmote(token: "[a]", url: "https://i0.hdslb.com/a.png")
        let emoteB = BiliInlineEmote(token: "[b]", url: "https://i0.hdslb.com/b.png")
        let itemSingle = DanmakuItem(
            id: "d5", time: 1.0, mode: 1, fontSize: 25, color: 0xFFFFFF, text: "hi [a]",
            inlineEmotes: ["[a]": emoteA])
        let singleKey = DanmakuGlyphCacheKey(item: itemSingle, viewportWidth: 430, settings: settings, scale: 3)
        XCTAssertTrue(singleKey.stringRepresentation.hasSuffix("|[a]=https://i0.hdslb.com/a.png"))

        let itemMulti = DanmakuItem(
            id: "d6", time: 1.0, mode: 1, fontSize: 25, color: 0xFFFFFF, text: "hi [b] [a]",
            inlineEmotes: ["[b]": emoteB, "[a]": emoteA])
        let multiKey = DanmakuGlyphCacheKey(item: itemMulti, viewportWidth: 430, settings: settings, scale: 3)
        XCTAssertTrue(
            multiKey.stringRepresentation.hasSuffix("|[a]=https://i0.hdslb.com/a.png,[b]=https://i0.hdslb.com/b.png"))
    }

    func testDanmakuRenderPolicyFontCacheAndUnicodeSupportsEdgeCases() {
        let item = DanmakuItem(id: "f1", time: 1.0, mode: 1, fontSize: 25, color: 0xFFFFFF, text: "弹幕")
        let f1 = DanmakuRenderPolicy.font(for: item, viewportWidth: 844, scale: 1.0, weight: .semibold)
        let f2 = DanmakuRenderPolicy.font(for: item, viewportWidth: 844, scale: 1.0, weight: .semibold)
        XCTAssertTrue(f1 === f2, "Expected cached UIFont instance reuse")

        let fNarrow = DanmakuRenderPolicy.font(for: item, viewportWidth: 430, scale: 1.0, weight: .semibold)
        XCTAssertNotEqual(f1.pointSize, fNarrow.pointSize)

        let settings = DanmakuSettings.default
        let cases: [(String, Bool)] = [
            ("", false),
            ("   ", false),
            ("\t\r\n\u{0B}\u{0C}", false),
            ("\u{3000}", false),
            ("   \u{3000}   ", false),
            ("  \u{00A0}  ", false),
            ("\u{2028}\u{2029}", false),
            ("\u{0085}", false),
            ("a", true),
            ("   a   ", true),
            ("前方高能", true),
            ("\u{3000}高能\u{3000}", true),
            ("\u{007F}", true),
        ]
        for (text, expected) in cases {
            let candidate = DanmakuItem(id: "u-\(text.hashValue)", time: 1.0, mode: 1, fontSize: 25, color: 0xFFFFFF, text: text)
            let reference = text.contains { !$0.isWhitespace && !$0.isNewline }
            XCTAssertEqual(expected, reference)
            XCTAssertEqual(DanmakuRenderPolicy.hasVisibleContent(text), expected, "Mismatch for \(text.debugDescription)")
            XCTAssertEqual(DanmakuRenderPolicy.supports(candidate, settings: settings), expected, "supports mismatch for \(text.debugDescription)")
        }
    }

    func testDanmakuRollingStartScheduleMatchesReference() {
        func referenceFirstAvailable(
            starts: [Double], requestedStart: Double, minimumInterval: Double, horizon: Double, latestAllowed: Double
        ) -> Double? {
            let sorted = starts.sorted()
            var candidate = requestedStart
            let tol = 0.000_001
            for existingStart in sorted {
                if candidate >= existingStart + minimumInterval - tol { continue }
                if candidate <= existingStart - minimumInterval + tol { break }
                candidate = existingStart + minimumInterval
            }
            return candidate <= horizon && candidate <= latestAllowed ? candidate : nil
        }

        // Build 200 shuffled starts (deterministic sequence).
        var initial: [Double] = []
        initial.reserveCapacity(200)
        for i in 0..<200 {
            let permuted = (i * 73) % 200
            initial.append(Double(permuted) * 0.03)
        }
        var schedule = DanmakuRollingStartSchedule()
        schedule.reset(with: initial)
        var reference = initial

        // Mix 50 out-of-order and in-order insertions (crossing mergeThreshold = 32).
        for step in 0..<50 {
            let requested = Double((step * 37) % 180) * 0.03
            let actual = schedule.firstAvailableStart(
                requestedStart: requested, minimumInterval: 0.04, horizon: 20.0, latestAllowedStart: requested + 3.0)
            let expected = referenceFirstAvailable(
                starts: reference, requestedStart: requested, minimumInterval: 0.04, horizon: 20.0,
                latestAllowed: requested + 3.0)
            XCTAssertEqual(actual ?? -1, expected ?? -1, accuracy: 1e-9)
            if let placed = actual {
                schedule.insert(placed)
                reference.append(placed)
            }
        }
    }

    @MainActor
    func testDanmakuSmartMaskVectorUsesLayerTransformWithoutPathCopy() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 465))
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        let view = DanmakuSynchronizedLayerView(frame: CGRect(x: 0, y: 0, width: 400, height: 465))
        window.rootViewController?.view.addSubview(view)
        defer {
            view.stop()
            window.isHidden = true
            window.rootViewController = nil
        }
        let viewBox = CGSize(width: 320, height: 180)
        let originalPath = CGPath(rect: CGRect(x: 20, y: 10, width: 100, height: 80), transform: nil)
        let frame = DanmakuMaskDecodedFrame(ptsMilliseconds: 1000, content: .vector(path: originalPath, viewBox: viewBox, isFullOpaque: false))

        // Letterbox alignment (16:9 inside portrait 400x465)
        let letterboxRect = CGRect(x: 0, y: 120, width: 400, height: 225)
        view.setClockMode(.standalone)
        view.apply(configuration: DanmakuOverlayConfiguration(
            items: [DanmakuItem(id: "m1", time: 1.0, mode: 1, fontSize: 25, color: 0xFFFFFF, text: "遮罩")],
            itemsRevision: 1, currentTime: 1.0, isPlaying: true, playbackRate: 1.0,
            isEnabled: true, hasPresentedPlayback: true, isLoadShedding: false, settings: .default,
            topInset: 0, bottomInset: 0, videoAspectRatio: 16.0 / 9.0, pictureFrameOverride: letterboxRect))
        view.debugApplySmartMaskFrameForTesting(frame)

        let maskHost = try XCTUnwrap(view.debugContainerLayerForMaskTest?.mask)
        let shape = try XCTUnwrap(maskHost.sublayers?.compactMap { $0 as? CAShapeLayer }.first)
        XCTAssertEqual(shape.path?.boundingBoxOfPath, originalPath.boundingBoxOfPath, "Mask shape must keep unscaled original CGPath bounds and scale via layer transform")
        XCTAssertEqual(shape.position, letterboxRect.origin)
        XCTAssertEqual(shape.bounds.size, viewBox)
        XCTAssertEqual(shape.transform.m11, letterboxRect.width / viewBox.width, accuracy: 1e-6)
        XCTAssertEqual(shape.transform.m22, letterboxRect.height / viewBox.height, accuracy: 1e-6)

        // Fullscreen alignment
        view.frame = CGRect(x: 0, y: 0, width: 844, height: 390)
        let fullscreenRect = CGRect(x: 0, y: 0, width: 844, height: 390)
        view.apply(configuration: DanmakuOverlayConfiguration(
            items: [], itemsRevision: 2, currentTime: 1.0, isPlaying: true, playbackRate: 1.0,
            isEnabled: true, hasPresentedPlayback: true, isLoadShedding: false, settings: .default,
            topInset: 0, bottomInset: 0, videoAspectRatio: 844.0 / 390.0, pictureFrameOverride: fullscreenRect))
        view.debugApplySmartMaskFrameForTesting(frame)

        XCTAssertEqual(shape.path?.boundingBoxOfPath, originalPath.boundingBoxOfPath)
        XCTAssertEqual(shape.position, fullscreenRect.origin)
        XCTAssertEqual(shape.transform.m11, fullscreenRect.width / viewBox.width, accuracy: 1e-6)
        XCTAssertEqual(shape.transform.m22, fullscreenRect.height / viewBox.height, accuracy: 1e-6)
    }

    func testBenchmarkDanmakuKeyLookupAndRollingLaneScheduling() {
        let settings = DanmakuSettings.default
        let items = (0..<100).map {
            DanmakuItem(id: "b-\($0)", time: Double($0) * 0.1, mode: 1, fontSize: 25, color: 0xFFFFFF, text: "前方高能\($0)")
        }
        var oldDict: [String: Int] = [:]
        var newDict: [DanmakuGlyphCacheKey: Int] = [:]
        for (i, item) in items.enumerated() {
            let sKey = DanmakuSynchronizedLayerView.cacheKey(for: item, viewportWidth: 844, settings: settings, scale: 3)
            oldDict[sKey] = i
            let vKey = DanmakuGlyphCacheKey(item: item, viewportWidth: 844, settings: settings, scale: 3)
            newDict[vKey] = i
        }

        let ops = 10_000
        let t0 = CFAbsoluteTimeGetCurrent()
        var oldHits = 0
        for i in 0..<ops {
            let item = items[i % items.count]
            let key = DanmakuSynchronizedLayerView.cacheKey(for: item, viewportWidth: 844, settings: settings, scale: 3)
            if oldDict[key] != nil { oldHits += 1 }
        }
        let oldKeyMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000

        let t1 = CFAbsoluteTimeGetCurrent()
        var newHits = 0
        for i in 0..<ops {
            let item = items[i % items.count]
            let key = DanmakuGlyphCacheKey(item: item, viewportWidth: 844, settings: settings, scale: 3)
            if newDict[key] != nil { newHits += 1 }
        }
        let newKeyMs = (CFAbsoluteTimeGetCurrent() - t1) * 1000
        XCTAssertEqual(oldHits, ops)
        XCTAssertEqual(newHits, ops)
        let keySpeedup = oldKeyMs / max(newKeyMs, 0.000_001)
        print(String(
            format: "[BENCH][DanmakuKeyLookup] ops=%d string=%.2fms valueKey=%.2fms speedup=%.1fx",
            ops, oldKeyMs, newKeyMs, keySpeedup))

        // Font cache throughput
        let tFont0 = CFAbsoluteTimeGetCurrent()
        var fontCount = 0
        for i in 0..<ops {
            let f = DanmakuRenderPolicy.font(for: items[i % items.count], viewportWidth: 844, scale: 1.0, weight: .semibold)
            if f.pointSize > 0 { fontCount += 1 }
        }
        let fontMs = (CFAbsoluteTimeGetCurrent() - tFont0) * 1000
        XCTAssertEqual(fontCount, ops)
        print(String(format: "[BENCH][DanmakuFontCache] ops=%d total=%.2fms", ops, fontMs))

        // Rolling start build benchmark (200 reverse-ordered entries: old O(N^2) insert vs new schedule)
        let reverseStarts = (0..<200).reversed().map { Double($0) * 0.05 }
        let rounds = 200
        let tRoll0 = CFAbsoluteTimeGetCurrent()
        for _ in 0..<rounds {
            var arr: [Double] = []
            arr.reserveCapacity(256)
            for s in reverseStarts {
                var low = 0
                var high = arr.count
                while low < high {
                    let mid = (low + high) / 2
                    if arr[mid] <= s { low = mid + 1 } else { high = mid }
                }
                arr.insert(s, at: low)
            }
            if arr.isEmpty { XCTFail() }
        }
        let oldRollMs = (CFAbsoluteTimeGetCurrent() - tRoll0) * 1000

        var schedule = DanmakuRollingStartSchedule()
        schedule.reserveCapacity(256)
        let tRoll1 = CFAbsoluteTimeGetCurrent()
        for _ in 0..<rounds {
            schedule.reset(with: reverseStarts)
            if schedule.firstAvailableStart(
                requestedStart: 5.0, minimumInterval: 0.02, horizon: 15.0, latestAllowedStart: 8.0) == nil
            {
                XCTFail()
            }
        }
        let newRollMs = (CFAbsoluteTimeGetCurrent() - tRoll1) * 1000
        let rollSpeedup = oldRollMs / max(newRollMs, 0.000_001)
        print(String(
            format: "[BENCH][DanmakuRollingLane] rounds=%d×200 oldInsert=%.2fms newSchedule=%.2fms speedup=%.1fx",
            rounds, oldRollMs, newRollMs, rollSpeedup))
    }

    // MARK: - Area 3: Comment Rich-Text & Keyword Filter

    func testBiliEmoteRenderInputCacheKeyZeroOneAndMultipleCollections() throws {
        let font = UIFont.systemFont(ofSize: 15)
        let singleRaw = CommentEmote(text: "[doge]", url: "https://i0.hdslb.com/doge.png", size: 2)
        let singleRaw2 = CommentEmote(text: "[cat]", url: "https://i0.hdslb.com/cat.png", size: 1)
        let singleInline = BiliInlineEmote(token: "[ok]", url: "https://i0.hdslb.com/ok.png", width: 24, height: 24, size: 1)
        let mentionA = try XCTUnwrap(BiliMention(text: "@Alpha", mid: 1, url: "https://space.bilibili.com/1"))
        let mentionB = try XCTUnwrap(BiliMention(text: "@Beta", mid: 2, url: "https://space.bilibili.com/2"))
        let topicA = CommentTopic(title: "话题A", link: "https://b23.tv/a", id: 1)
        let topicB = CommentTopic(title: "话题B", link: "https://b23.tv/b", id: 2)

        let oneContent = CommentContent(
            message: "test", emotes: ["[doge]": singleRaw], mentions: [mentionA], topics: ["话题A": topicA])
        let oneInput = BiliEmoteRenderInput(
            content: oneContent, inlineEmotes: ["[ok]": singleInline], baseFont: font,
            textColor: .label, accentColor: .systemPink, leadingName: nil, leadingNameColor: .secondaryLabel,
            leadingNameFont: nil, emoteSize: 20, lineLimit: 6, lineSpacing: 2)
        let oneKey = oneInput.cacheKey
        XCTAssertTrue(oneKey.contains("[doge]=https://i0.hdslb.com/doge.png:2"))
        XCTAssertTrue(oneKey.contains("[ok]=https://i0.hdslb.com/ok.png:24.0x24.0:1"))
        XCTAssertTrue(oneKey.contains("@Alpha=1:https://space.bilibili.com/1"))
        XCTAssertTrue(oneKey.contains("话题A=https://b23.tv/a"))

        let multiContent = CommentContent(
            message: "test",
            emotes: ["[doge]": singleRaw, "[cat]": singleRaw2],
            mentions: [mentionB, mentionA],
            topics: ["话题B": topicB, "话题A": topicA])
        let multiInput = BiliEmoteRenderInput(
            content: multiContent, inlineEmotes: [:], baseFont: font,
            textColor: .label, accentColor: .systemPink, leadingName: nil, leadingNameColor: .secondaryLabel,
            leadingNameFont: nil, emoteSize: 20, lineLimit: 6, lineSpacing: 2)
        let multiKey = multiInput.cacheKey
        XCTAssertTrue(multiKey.contains("[cat]=https://i0.hdslb.com/cat.png:1|[doge]=https://i0.hdslb.com/doge.png:2"))
        XCTAssertTrue(multiKey.contains("@Alpha=1:https://space.bilibili.com/1|@Beta=2:https://space.bilibili.com/2"))
        XCTAssertTrue(multiKey.contains("话题A=https://b23.tv/a|话题B=https://b23.tv/b"))
    }

    @MainActor
    func testDynamicFeedContentFilterUnicodeSemanticsAndBenchmark() throws {
        // Correctness tests for Unicode case / diacritic / width insensitivity.
        let matcher = DynamicKeywordMatcher(keywords: ["  ", "iOS", "abc", "123", "cafe", "resume", "抽奖", "广告", "iPhone评测", "618大促"])
        XCTAssertTrue(matcher.matches(in: "今天发布了 ios 27"))
        XCTAssertTrue(matcher.matches(in: "IOS 系统真不错"))
        XCTAssertTrue(matcher.matches(in: "全角 ＡＢＣ 测试"))
        XCTAssertTrue(matcher.matches(in: "全角数字 １２３"))
        XCTAssertTrue(matcher.matches(in: "喝一杯 café 很舒服"))
        XCTAssertTrue(matcher.matches(in: "请提交你的 résumé"))
        XCTAssertTrue(matcher.matches(in: "今天抽奖啦🎉"))
        XCTAssertTrue(matcher.matches(in: "注意！抽奖，快来"))
        XCTAssertTrue(matcher.matches(in: "最新 iphone评测 来了"))
        XCTAssertTrue(matcher.matches(in: "６１８大促开始了"))
        XCTAssertTrue(matcher.matches(in: "广\u{FE0F}告"))
        XCTAssertTrue(matcher.matches(in: "广\u{302A}告"))
        XCTAssertFalse(matcher.matches(in: "广\u{FEFF}告"))
        XCTAssertTrue(matcher.matches(in: "a\u{302A}bc"))
        XCTAssertTrue(matcher.matches(in: "a\u{FE0F}bc"))
        XCTAssertFalse(matcher.matches(in: "今天天气真好，出去散步吧"))
        XCTAssertFalse(matcher.matches(in: "纯普通中文动态内容没有任何匹配词"))

        // Forwarded original item matching via DynamicFeedContentFilter.
        let json = #"""
        [
          {"id_str":"keep","type":"DYNAMIC_TYPE_WORD","modules":{"module_dynamic":{"desc":{"text":"正常技术分享"}}}},
          {"id_str":"hit_ascii","type":"DYNAMIC_TYPE_WORD","modules":{"module_dynamic":{"desc":{"text":"新版 ＡＢＣ 测评"}}}},
          {"id_str":"hit_orig","type":"DYNAMIC_TYPE_FORWARD","orig":{"type":"DYNAMIC_TYPE_WORD","modules":{"module_dynamic":{"desc":{"text":"转发里的抽奖活动"}}}}}
        ]
        """#
        let sampleItems = try JSONDecoder.bili.decode([DynamicFeedItem].self, from: Data(json.utf8))
        let suite = "HotPathOptimizationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = LibraryStore(userDefaults: defaults)
        store.addBlockedDynamicKeyword("abc")
        store.addBlockedDynamicKeyword("抽奖")
        let filter = DynamicFeedContentFilter(libraryStore: store)
        XCTAssertEqual(filter.filtered(sampleItems).map(\.id), ["keep"])

        // 200 items x 30 keywords benchmark: naive per-item join + Foundation vs batched DynamicKeywordMatcher.
        let keywords = (0..<30).map { $0 % 2 == 0 ? "屏蔽词\($0)" : "blocked\($0)" }
        var jsonItems: [[String: Any]] = []
        jsonItems.reserveCapacity(200)
        for i in 0..<200 {
            let text = "这是第 \(i) 条动态内容，分享日常编程与数码体验 SwiftUI 和 UIKit 性能优化技巧，不含屏蔽关键字。"
            jsonItems.append([
                "id_str": "item-\(i)",
                "type": "DYNAMIC_TYPE_WORD",
                "modules": ["module_dynamic": ["desc": ["text": text], "major": ["archive": ["title": "视频标题 \(i)", "desc": "视频简介 \(i)"]]]],
            ])
        }
        let batchData = try JSONSerialization.data(withJSONObject: jsonItems)
        let batchItems = try JSONDecoder.bili.decode([DynamicFeedItem].self, from: batchData)

        let rounds = 10
        let t0 = CFAbsoluteTimeGetCurrent()
        var naiveKept = 0
        for _ in 0..<rounds {
            naiveKept = batchItems.filter { item in
                let normalized = keywords.compactMap(\.trimmedNil)
                let joined = [
                    item.displayText, item.archive?.title, item.archive?.desc,
                    item.original?.displayText, item.original?.archive?.title, item.original?.archive?.desc,
                ].compactMap { $0?.trimmedNil }.joined(separator: "\n")
                return !normalized.contains {
                    joined.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) != nil
                }
            }.count
        }
        let naiveMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000

        store.clearBlockedDynamicKeywords()
        for keyword in keywords {
            store.addBlockedDynamicKeyword(keyword)
        }
        let t1 = CFAbsoluteTimeGetCurrent()
        var fastKept = 0
        for _ in 0..<rounds {
            fastKept = filter.filtered(batchItems).count
        }
        let fastMs = (CFAbsoluteTimeGetCurrent() - t1) * 1000
        XCTAssertEqual(naiveKept, 200)
        XCTAssertEqual(fastKept, 200)
        let speedup = naiveMs / max(fastMs, 0.000_001)
        print(String(
            format: "[BENCH][KeywordFilter] rounds=%d (200x30) naive=%.2fms fast=%.2fms speedup=%.1fx",
            rounds, naiveMs, fastMs, speedup))
    }

    func testBiliCommentFilterPolicyRegexLRURetainsHotPatternPast128() {
        BiliCommentFilterPolicy.clearRegexCacheForTesting()
        defer { BiliCommentFilterPolicy.clearRegexCacheForTesting() }

        XCTAssertTrue(BiliCommentFilterPolicy.matchesBlockedKeywords(["/hot_keep_me/"], in: "HOT_KEEP_ME"))
        for i in 0..<127 {
            _ = BiliCommentFilterPolicy.matchesBlockedKeywords(["/cold_\(i)/"], in: "no match")
        }
        // Promote hot_keep_me to MRU before adding more cold patterns past 128.
        XCTAssertTrue(BiliCommentFilterPolicy.matchesBlockedKeywords(["/hot_keep_me/"], in: "hot_keep_me"))
        for i in 127..<140 {
            _ = BiliCommentFilterPolicy.matchesBlockedKeywords(["/cold_\(i)/"], in: "no match")
        }

        XCTAssertTrue(
            BiliCommentFilterPolicy.isRegexCachedForTesting(pattern: "hot_keep_me"),
            "Hot regex pattern must stay cached past 128 insertions under LRU")
        XCTAssertFalse(
            BiliCommentFilterPolicy.isRegexCachedForTesting(pattern: "cold_0"),
            "Oldest untouched cold regex must be evicted under LRU")

        // Invalid regex pattern should not crash and still falls back to literal match.
        XCTAssertTrue(BiliCommentFilterPolicy.matchesBlockedKeywords(["/[invalid/"], in: "contains /[invalid/ literally"))
    }
}
