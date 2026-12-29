import AVFoundation
import Foundation
import SwiftUI
import UIKit
import XCTest

@testable import bili

final class VideoDanmakuSendingTests: XCTestCase {
    func testDanmakuPostRequestFormFieldsStandardAndVIPColorful() {
        let standard = DanmakuPostRequest(
            cid: 123_456, bvid: "BV1xx411c7mD", message: "前方高能", progressMilliseconds: 42_500, mode: .top,
            fontSize: .small, colorRGB: 0xFF_AA_02, isVIPColorful: false)
        let standardFields = standard.formFields(csrf: "csrf_token_abc", rndMicroseconds: 1_764_220_000_123_456)
        XCTAssertEqual(standardFields["type"], "1")
        XCTAssertEqual(standardFields["oid"], "123456")
        XCTAssertEqual(standardFields["bvid"], "BV1xx411c7mD")
        XCTAssertEqual(standardFields["msg"], "前方高能")
        XCTAssertEqual(standardFields["progress"], "42500")
        XCTAssertEqual(standardFields["mode"], "5")
        XCTAssertEqual(standardFields["fontsize"], "18")
        XCTAssertEqual(standardFields["color"], String(0xFF_AA_02))
        XCTAssertEqual(standardFields["pool"], "0")
        XCTAssertEqual(standardFields["rnd"], "1764220000123456")
        XCTAssertEqual(standardFields["csrf"], "csrf_token_abc")
        XCTAssertNil(standardFields["colorful"])
        XCTAssertNil(standardFields["checkbox_type"])
        let vipColorful = DanmakuPostRequest(
            cid: 123_456, bvid: "BV1xx411c7mD", message: "大会员彩色弹幕", progressMilliseconds: 1_000, mode: .scroll,
            fontSize: .standard, colorRGB: 0xFE_03_02, isVIPColorful: true)
        let vipFields = vipColorful.formFields(csrf: "csrf_token_abc", rndMicroseconds: 1_764_220_000_999_999)
        XCTAssertEqual(vipFields["color"], "16777215")
        XCTAssertEqual(vipFields["colorful"], "60001")
    }
    func testDanmakuPostErrorMessagesMapKnownBilibiliCodes() {
        XCTAssertTrue(BiliAPIClient.danmakuPostErrorMessage(code: -101, fallback: "").contains("登录"))
        XCTAssertTrue(BiliAPIClient.danmakuPostErrorMessage(code: 36_702, fallback: "").contains("100"))
        XCTAssertTrue(BiliAPIClient.danmakuPostErrorMessage(code: 36_703, fallback: "").contains("频繁"))
        XCTAssertTrue(BiliAPIClient.danmakuPostErrorMessage(code: 36_704, fallback: "").contains("禁止"))
        XCTAssertEqual(BiliAPIClient.danmakuPostErrorMessage(code: 99_999, fallback: "自定义错误"), "自定义错误")
    }
    func testDanmakuSegmentProtobufParserExtractsClosedByOwnerState() throws {
        // DmSegMobileReply: field 2 (varint state = 1) => tag (2 << 3) | 0 = 0x10, value 0x01
        let closedData = Data([0x10, 0x01])
        let closedResult = try DanmakuSegmentProtobufParser(cid: 100, segmentIndex: 1).parseResult(data: closedData)
        XCTAssertTrue(closedResult.isClosedByOwner)
        XCTAssertEqual(closedResult.state, 1)
        XCTAssertTrue(closedResult.items.isEmpty)
        // state = 0
        let openData = Data([0x10, 0x00])
        let openResult = try DanmakuSegmentProtobufParser(cid: 100, segmentIndex: 1).parseResult(data: openData)
        XCTAssertFalse(openResult.isClosedByOwner)
        XCTAssertEqual(openResult.state, 0)
    }
    func testNavUserInfoDecodesVIPStatus() throws {
        let vipJSON = Data(#"{"isLogin":true,"mid":42,"uname":"测试号","vipStatus":1}"#.utf8)
        let vipUser = try JSONDecoder().decode(NavUserInfo.self, from: vipJSON)
        XCTAssertTrue(vipUser.isVIP)
        let normalJSON = Data(#"{"isLogin":true,"mid":43,"uname":"普通号","vipStatus":0}"#.utf8)
        let normalUser = try JSONDecoder().decode(NavUserInfo.self, from: normalJSON)
        XCTAssertFalse(normalUser.isVIP)
    }
    @MainActor func testLibraryStorePersistsDanmakuSendStylePreference() {
        let suiteName = "cc.bili.tests.danmakuSendStyle.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = LibraryStore(userDefaults: defaults)
        XCTAssertEqual(store.danmakuSendStyle, .default)
        let custom = DanmakuSendStylePreference(
            mode: .bottom, fontSize: .small, colorRGB: 0x01_98_99, isVIPColorful: true)
        store.setDanmakuSendStyle(custom)
        XCTAssertEqual(store.danmakuSendStyle, custom)
        let reloaded = LibraryStore(userDefaults: defaults)
        XCTAssertEqual(reloaded.danmakuSendStyle, custom)
    }
    @MainActor func testSynchronizedLayerAdmitsSelfSentDanmakuEvenAtCapacityAndDistinguishesCache() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 440, height: 248))
        let view = DanmakuSynchronizedLayerView(frame: window.bounds)
        window.addSubview(view)
        window.makeKeyAndVisible()
        let player = AVPlayer(playerItem: AVPlayerItem(url: URL(string: "https://example.com/test.mp4")!))
        view.attachPlaybackPlayer(player)
        var settings = DanmakuSettings.default
        settings.danmakuKit.allowsDanmakuOverlap = false
        settings.danmakuKit.maxVisibleCount = DanmakuKitRenderSettings.minimumVisibleCount
        let crowd: [DanmakuItem] = (0..<25).map { index in
            DanmakuItem(
                id: "crowd-\(index)", time: 5.0 + Double(index) * 0.02, mode: 1, fontSize: 25, color: 0xFF_FF_FF,
                text: "普通弹幕 \(index)")
        }
        view.apply(
            configuration: DanmakuOverlayConfiguration(
                items: crowd, itemsRevision: 1, currentTime: 5.0, isPlaying: true, playbackRate: 1.0, isEnabled: true,
                hasPresentedPlayback: true, isLoadShedding: false, settings: settings, topInset: 0, bottomInset: 0))
        view.debugScheduleForTesting(at: 5.5)
        let activeBefore = view.activeDanmakuCount
        XCTAssertGreaterThan(activeBefore, 0)
        let selfItem = DanmakuItem(
            id: "self-1", time: 5.5, mode: 1, fontSize: 25, color: 0xFF_FF_FF, text: "普通弹幕 0", isSelfSent: true)
        view.apply(
            configuration: DanmakuOverlayConfiguration(
                items: crowd + [selfItem], itemsRevision: 2, currentTime: 5.5, isPlaying: true, playbackRate: 1.0,
                isEnabled: true, hasPresentedPlayback: true, isLoadShedding: false, settings: settings, topInset: 0,
                bottomInset: 0))
        view.debugScheduleForTesting(at: 5.5)
        XCTAssertNotNil(
            view.debugActiveBulletContents(for: "self-1"),
            "Self-sent danmaku must be admitted immediately even when lanes/capacity are saturated")
        XCTAssertTrue(view.debugIsTextCached(for: selfItem, settings: settings))
        let plainDuplicate = DanmakuItem(
            id: "plain-dup", time: 5.5, mode: 1, fontSize: 25, color: 0xFF_FF_FF, text: "同文案自发与普通区分测试",
            isSelfSent: false)
        let selfDuplicate = DanmakuItem(
            id: "self-dup", time: 5.5, mode: 1, fontSize: 25, color: 0xFF_FF_FF, text: "同文案自发与普通区分测试", isSelfSent: true)
        view.apply(
            configuration: DanmakuOverlayConfiguration(
                items: crowd + [selfItem, selfDuplicate], itemsRevision: 3, currentTime: 5.5, isPlaying: true,
                playbackRate: 1.0, isEnabled: true, hasPresentedPlayback: true, isLoadShedding: false,
                settings: settings, topInset: 0, bottomInset: 0))
        view.debugScheduleForTesting(at: 5.5)
        XCTAssertTrue(view.debugIsTextCached(for: selfDuplicate, settings: settings))
        XCTAssertFalse(
            view.debugIsTextCached(for: plainDuplicate, settings: settings),
            "Self-sent danmaku bitmap cache key must be isolated from plain danmaku of identical text")
        view.stop()
    }
    @MainActor func testDanmakuComposeCustomSymbolLoadsAsSymbolImage() {
        let symbolConfig = UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
        let image = UIImage(named: "DanmakuCompose", in: .main, with: symbolConfig)
        XCTAssertNotNil(image, "DanmakuCompose custom symbol must be compiled into app asset catalog")
        XCTAssertTrue(image?.isSymbolImage == true, "DanmakuCompose must load as an SF Symbol template")
        XCTAssertGreaterThan(image?.size.width ?? 0, 10)
        XCTAssertGreaterThan(image?.size.height ?? 0, 10)
    }
    @MainActor func testDanmakuToggleCustomSymbolsLoadAsSymbolImages() {
        let symbolConfig = UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
        for name in ["DanmakuOn", "DanmakuOff"] {
            let image = UIImage(named: name, in: .main, with: symbolConfig)
            XCTAssertNotNil(image, "\(name) custom symbol must be compiled into app asset catalog")
            XCTAssertTrue(image?.isSymbolImage == true, "\(name) must load as an SF Symbol template")
            XCTAssertGreaterThan(image?.size.width ?? 0, 10)
            XCTAssertGreaterThan(image?.size.height ?? 0, 10)
        }
    }
    @MainActor func testDanmakuComposerTextViewAutoGrowsAndClampsByOrientationMaxLines() {
        let textView = DanmakuComposerTextView(frame: CGRect(x: 0, y: 0, width: 220, height: 38))
        textView.placeholderLabel.text = "发条弹幕见证当下……"
        textView.text = ""
        textView.updatePlaceholderVisibility()
        XCTAssertFalse(textView.placeholderLabel.isHidden)
        let emptyMetrics = textView.measuredFittingHeight(forWidth: 220, maxLines: 4)
        XCTAssertGreaterThanOrEqual(emptyMetrics.height, 38)
        XCTAssertLessThanOrEqual(emptyMetrics.height, 44)
        XCTAssertFalse(emptyMetrics.exceedsLimit)
        textView.text = "这是一条足够长会自动软折行到两行或三行的点播测试弹幕文案"
        textView.updatePlaceholderVisibility()
        XCTAssertTrue(textView.placeholderLabel.isHidden)
        let multiMetrics = textView.measuredFittingHeight(forWidth: 220, maxLines: 4)
        XCTAssertGreaterThan(multiMetrics.height, emptyMetrics.height + 12)
        XCTAssertFalse(multiMetrics.exceedsLimit)
        // 100 字长弹幕：竖屏 4 行封顶开启滚动，横屏 2 行封顶且高度显著小于竖屏 4 行上限
        textView.text = String(repeating: "弹幕折行测试", count: 16)
        let portraitMax = textView.measuredFittingHeight(forWidth: 220, maxLines: 4)
        let landscapeMax = textView.measuredFittingHeight(forWidth: 220, maxLines: 2)
        XCTAssertTrue(portraitMax.exceedsLimit)
        XCTAssertTrue(landscapeMax.exceedsLimit)
        XCTAssertGreaterThan(portraitMax.height, landscapeMax.height + 20)
        textView.syncScrollEnabled(forWidth: 220, maxLines: 2)
        XCTAssertTrue(textView.isScrollEnabled)
        textView.text = "短弹幕"
        textView.syncScrollEnabled(forWidth: 220, maxLines: 4)
        XCTAssertFalse(textView.isScrollEnabled)
    }
    @MainActor func testDanmakuAutoGrowingTextViewReturnSubmitsAndPasteSanitizesAt100Chars() {
        var text = "已有"
        var focused = true
        var submitCount = 0
        let representable = DanmakuAutoGrowingTextView(
            text: Binding(get: { text }, set: { text = $0 }),
            isFocused: Binding(get: { focused }, set: { focused = $0 }), placeholder: "发条弹幕见证当下……", maxLines: 4,
            maxLength: DanmakuSendStylePreference.maxMessageLength, isEditable: true, onSubmit: { submitCount += 1 })
        let coordinator = representable.makeCoordinator()
        let textView = DanmakuComposerTextView(frame: CGRect(x: 0, y: 0, width: 220, height: 38))
        textView.delegate = coordinator
        textView.text = text
        // 1. 回车键直接触发发送，不插入换行
        let allowReturn = coordinator.textView(
            textView, shouldChangeTextIn: NSRange(location: (text as NSString).length, length: 0), replacementText: "\n"
        )
        XCTAssertFalse(allowReturn)
        XCTAssertEqual(submitCount, 1)
        XCTAssertEqual(textView.text, "已有")
        // 2. 粘贴含换行且超出 100 字的文本：拍平换行并精准截断到 100 字
        let pasted = "第一行\n第二行\r\n" + String(repeating: "甲", count: 120)
        let allowPaste = coordinator.textView(
            textView, shouldChangeTextIn: NSRange(location: (text as NSString).length, length: 0),
            replacementText: pasted)
        XCTAssertFalse(allowPaste)
        XCTAssertEqual(text.count, 100)
        XCTAssertFalse(text.contains("\n"))
        XCTAssertFalse(text.contains("\r"))
        XCTAssertTrue(text.hasPrefix("已有第一行 第二行 "))
    }
    @MainActor func testSplitDanmakuComposerQueuedOpenCloseAndReopenFencesOldSession() async throws {
        let overlay = VideoDetailSplitColumnOverlayController()
        overlay.isSplitColumnMode = true
        let coordinator = VideoDetailDanmakuComposerPresenter.Coordinator()
        let presenter = UIViewController()
        let sample = VideoDetailDanmakuComposerTarget(
            cid: 123, bvid: "BVTest", progressMilliseconds: 500, wasPlayingBeforeOpen: false)
        var target: VideoDetailDanmakuComposerTarget?
        var dismissCount = 0
        var style = DanmakuSendStylePreference.default
        func update() {
            coordinator.update(
                target: target, colorScheme: .dark, liquidGlassStylePreference: .current,
                style: Binding(get: { style }, set: { style = $0 }), initialDraft: "",
                isVIPAccount: false, isLoggedIn: true, horizontalPadding: 14,
                onDraftChange: { _ in }, onSubmit: { _, _ in },
                onDismiss: { _, _ in dismissCount += 1 }, presenter: presenter,
                targetBinding: Binding(get: { target }, set: { target = $0 }),
                splitColumnOverlay: overlay)
        }
        func drainMainQueue() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        defer { coordinator.dismantle() }
        target = sample
        update()
        target = nil
        update()
        await drainMainQueue()
        XCTAssertNil(overlay.inlineComposer, "queued presentation after close must not resurrect toolbar blocker")
        XCTAssertEqual(dismissCount, 1)

        target = sample
        update()
        await drainMainQueue()
        let old = try XCTUnwrap(overlay.inlineComposer)
        target = nil
        update()
        target = sample
        update()
        await drainMainQueue()
        let reopened = try XCTUnwrap(overlay.inlineComposer)
        XCTAssertNotEqual(old.targetID, reopened.targetID, "same target can be a different presentation session")
        old.onDismiss()
        XCTAssertEqual(target, sample, "old close callback must not close newer session")

        // Other modal comment owners must retain independent toolbar ownership.
        let commentOwner = NSObject()
        overlay.setModalCommentComposerActive(true, ownerID: ObjectIdentifier(commentOwner))
        reopened.onDismiss()
        XCTAssertNil(target)
        update()
        await drainMainQueue()
        XCTAssertNil(overlay.inlineComposer)
        XCTAssertTrue(overlay.hasActiveModalCommentComposer)
        overlay.setModalCommentComposerActive(false, ownerID: ObjectIdentifier(commentOwner))
        XCTAssertFalse(overlay.hasActiveOverlay)
        XCTAssertEqual(dismissCount, 3)
    }

    @MainActor func testSplitDanmakuComposerPendingPresentationCannotOutliveDismantle() async {
        let overlay = VideoDetailSplitColumnOverlayController()
        overlay.isSplitColumnMode = true
        let coordinator = VideoDetailDanmakuComposerPresenter.Coordinator()
        let target = VideoDetailDanmakuComposerTarget(
            cid: 123, bvid: "BVTest", progressMilliseconds: 500, wasPlayingBeforeOpen: false)
        coordinator.update(
            target: target, colorScheme: .dark, liquidGlassStylePreference: .current,
            style: .constant(.default), initialDraft: "", isVIPAccount: false, isLoggedIn: true,
            horizontalPadding: 14, onDraftChange: { _ in }, onSubmit: { _, _ in }, onDismiss: { _, _ in },
            presenter: UIViewController(), targetBinding: .constant(target), splitColumnOverlay: overlay)
        coordinator.dismantle()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertNil(overlay.inlineComposer)
    }

    @MainActor func testComposerDelayedDismissalTransfersResumeOnlyToSamePlaybackOwner() async throws {
        let playerOwner = NSObject()
        let anotherPlayer = NSObject()
        let initial = VideoDetailDanmakuComposerTarget(
            cid: 123, bvid: "BVTest", progressMilliseconds: 500, wasPlayingBeforeOpen: true,
            playbackOwnerID: ObjectIdentifier(playerOwner), navigationGeneration: 7)
        var replacement = initial
        replacement.wasPlayingBeforeOpen = false
        // The player has already been paused by the first composer.
        let otherScopes: [VideoDetailDanmakuComposerTarget] = [
            .init(cid: 456, bvid: "BVTest", progressMilliseconds: 500, wasPlayingBeforeOpen: false,
                playbackOwnerID: ObjectIdentifier(playerOwner), navigationGeneration: 7),
            .init(cid: 123, bvid: "BVOther", progressMilliseconds: 500, wasPlayingBeforeOpen: false,
                playbackOwnerID: ObjectIdentifier(playerOwner), navigationGeneration: 7),
            .init(cid: 123, bvid: "BVTest", progressMilliseconds: 500, wasPlayingBeforeOpen: false,
                playbackOwnerID: ObjectIdentifier(anotherPlayer), navigationGeneration: 7),
            .init(cid: 123, bvid: "BVTest", progressMilliseconds: 500, wasPlayingBeforeOpen: false,
                playbackOwnerID: ObjectIdentifier(playerOwner), navigationGeneration: 8),
        ]
        for (index, next) in ([replacement] + otherScopes).enumerated() {
            var completions: [() -> Void] = []
            let coordinator = VideoDetailDanmakuComposerPresenter.Coordinator(
                deliverDismissal: { completions.append($0) })
            let overlay = VideoDetailSplitColumnOverlayController()
            overlay.isSplitColumnMode = true
            let presenter = UIViewController()
            var target: VideoDetailDanmakuComposerTarget? = initial
            var dismissed: [VideoDetailDanmakuComposerTarget] = []
            func update() {
                coordinator.update(
                    target: target, colorScheme: .dark, liquidGlassStylePreference: .current,
                    style: .constant(.default), initialDraft: "", isVIPAccount: false, isLoggedIn: true,
                    horizontalPadding: 14, onDraftChange: { _ in }, onSubmit: { _, _ in },
                    onDismiss: { target, _ in dismissed.append(target) }, presenter: presenter,
                    targetBinding: Binding(get: { target }, set: { target = $0 }), splitColumnOverlay: overlay)
            }
            defer { coordinator.dismantle() }
            update()
            target = nil
            update()
            update() // unrelated SwiftUI update must not replace the pending close session
            XCTAssertEqual(completions.count, 1)
            target = next
            update()
            // An old UIKit presentation delegate may arrive after this replacement.
            coordinator.presentationControllerDidDismiss(
                UIPresentationController(presentedViewController: UIViewController(), presenting: presenter))
            XCTAssertEqual(target, next)
            completions.removeFirst()()
            XCTAssertTrue(dismissed.isEmpty, "old close must not resume during replacement")

            target = nil
            update()
            XCTAssertEqual(completions.count, 1)
            completions.removeFirst()()
            XCTAssertEqual(dismissed.count, 1)
            let result = try XCTUnwrap(dismissed.first)
            XCTAssertEqual(result.wasPlayingBeforeOpen, index == 0,
                "resume must transfer only to same BVID/CID/player/navigation owner")
        }
    }

}
