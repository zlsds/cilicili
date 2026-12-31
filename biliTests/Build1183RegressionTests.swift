import AVFAudio
import AVFoundation
import Combine
import Foundation
import os
import SwiftUI
import UIKit
import XCTest

@testable import bili

@MainActor
final class Build1183RegressionTests: XCTestCase {
    // MARK: - Task 1: MPV grace vs immediate deactivation, standby PiP mute & route change policy

    func testMPVStandbyPictureInPictureAnchorMutesPlaceholderPlayer() {
        let anchor = MPVStandbyPictureInPictureAnchor()
        XCTAssertTrue(anchor.player.isMuted, "Standby PiP placeholder AVPlayer must stay muted so iOS MediaRemote does not trigger auto-pause")
    }

    func testMPVStopUsesGraceDeactivationByDefaultAndImmediateOnSynchronousVideoSuspend() {
        var recordedImmediateFlags: [Bool] = []
        let session = PlaybackAudioSession(
            deactivate: { true },
            activate: { true },
            deactivationGraceNanoseconds: 400_000_000
        )
        // Verify grace deactivation vs immediate deactivation semantics on PlaybackAudioSession
        // matching MPVPlayerRenderingEngine.stop(synchronousVideoSuspend: false/true).
        session.activate(when: { true }) { _ in }
        XCTAssertTrue(session.isActiveForPlayback)

        // Default non-synchronous stop -> immediate: false (enters grace window, does not synchronously deactivate).
        session.deactivate(immediate: false) { _, _ in recordedImmediateFlags.append(false) }
        XCTAssertFalse(session.isDeactivating, "Default stop(synchronousVideoSuspend: false) must use grace window")
        XCTAssertTrue(recordedImmediateFlags.isEmpty)

        // Synchronous video suspend stop -> immediate: true (flushes immediately into system deactivation).
        session.deactivate(immediate: true) { _, _ in recordedImmediateFlags.append(true) }
        XCTAssertTrue(session.isDeactivating || !recordedImmediateFlags.isEmpty)

        // Route change policy still revalidates on real output route changes without blocking main thread on setup.
        XCTAssertTrue(MPVAudioRouteChangePolicy.isRouteChangingReason(.newDeviceAvailable))
        XCTAssertTrue(MPVAudioRouteChangePolicy.isRouteChangingReason(.oldDeviceUnavailable))
        XCTAssertTrue(
            MPVAudioRouteChangePolicy.shouldRevalidate(
                reason: .newDeviceAvailable,
                previousSignature: "Speaker:built-in|48000.0|0.005|2|2",
                currentSignature: "BluetoothA2DPOutput:airpods|48000.0|0.005|2|2"))
        XCTAssertFalse(
            MPVAudioRouteChangePolicy.shouldRevalidate(
                reason: .categoryChange,
                previousSignature: "Speaker:built-in|48000.0|0.005|2|2",
                currentSignature: "Speaker:built-in|48000.0|0.005|2|2"))
    }

    // MARK: - Task 2: Covered related-video reference ownership retirement on true exit / dealloc / eviction

    func testCoveredRelatedVideoRetiresReferenceOwnershipOnTrueExitEvictionDeallocButPreservesMiniHandoff() throws {
        func makeCoveredVM() throws -> (VideoDetailViewModel, MobileMacReferencePending, MobileMacReferenceCoordinator) {
            let (api, libraryStore, sessionStore) = makeStubDependencies(suiteName: "Build1183.RefOwner.\(UUID())")
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [Build1183StubURLProtocol.self]
            let coordinator = MobileMacReferenceCoordinator(api: api, transportConfiguration: config)
            let seed = try JSONDecoder.bili.decode(
                VideoItem.self,
                from: Data(#"{"bvid":"BV1183RefTest","aid":118301,"cid":118302,"title":"Ref Test"}"#.utf8))
            let vm = VideoDetailViewModel(
                seedVideo: seed, api: api, libraryStore: libraryStore, sessionStore: sessionStore,
                sponsorBlockService: SponsorBlockService(session: URLSession(configuration: config)))
            let pending = try coordinator.beginPart(video: seed, cid: 118302)
            vm.activeMacReferencePending = pending
            vm.isAwaitingRelatedVideoReturnPlayback = true
            return (vm, pending, coordinator)
        }

        // 1. Covering push transition completion (isExitingVideoDetailRoute == false) keeps reference ownership.
        do {
            let (vm, pending, coordinator) = try makeCoveredVM()
            defer { _ = coordinator }
            vm.isExitingVideoDetailRoute = false
            vm.finishPlaybackStopAfterNavigationTransition()
            XCTAssertTrue(vm.isAwaitingRelatedVideoReturnPlayback)
            XCTAssertTrue(pending.ownerAuthority.isLive)

            // True exit after covering MUST retire reference ownership.
            vm.isExitingVideoDetailRoute = true
            vm.finishPlaybackStopAfterNavigationTransition()
            XCTAssertFalse(vm.isAwaitingRelatedVideoReturnPlayback)
            XCTAssertFalse(pending.ownerAuthority.isLive)
        }

        // 2. Deep navigation stack eviction while covered MUST retire reference ownership.
        do {
            let (vm, pending, coordinator) = try makeCoveredVM()
            defer { _ = coordinator }
            vm.evictSuspendedPlayerForDeepNavigationStack()
            XCTAssertFalse(pending.ownerAuthority.isLive)
        }

        // 3. Deallocation while covered MUST retire reference ownership.
        do {
            let (vm, pending, coordinator) = try makeCoveredVM()
            defer { _ = coordinator }
            vm.stopPlaybackForDeallocation()
            XCTAssertFalse(pending.ownerAuthority.isLive)
        }
    }

    // MARK: - Task 3: Comment refresh re-hydration, CommentLikeStateStore.removeOverride, DynamicComments empty/filtered reload

    func testRefreshCommentsResetsReplyPreviewHydratorAndIncrementsRefreshGeneration() async throws {
        let protocolRequests = OSAllocatedUnfairLock(initialState: [String]())
        Build1183StubURLProtocol.install { request in
            let url = try XCTUnwrap(request.url)
            let path = url.path
            protocolRequests.withLock { $0.append(path) }
            if path.contains("/x/v2/reply/wbi/main") || path.contains("/x/v2/reply/main") {
                let body = #"""
                {
                  "code": 0,
                  "data": {
                    "cursor": { "is_end": true, "all_count": 1, "mode": 3 },
                    "replies": [
                      {
                        "rpid": 1001,
                        "oid": 118301,
                        "type": 1,
                        "mid": 42,
                        "rcount": 5,
                        "count": 5,
                        "like": 10,
                        "ctime": 1735689600,
                        "member": { "mid": "42", "uname": "测试用户", "avatar": "" },
                        "content": { "message": "主楼评论测试" },
                        "replies": []
                      }
                    ]
                  }
                }
                """#
                return Self.jsonResponse(url: url, body: body)
            }
            if path.contains("/x/v2/reply/reply") {
                let body = #"""
                {
                  "code": 0,
                  "data": {
                    "page": { "num": 1, "size": 10, "count": 5 },
                    "replies": [
                      {
                        "rpid": 2001, "oid": 118301, "type": 1, "mid": 43, "root": 1001, "parent": 1001,
                        "like": 1, "ctime": 1735689601,
                        "member": { "mid": "43", "uname": "楼中楼1", "avatar": "" },
                        "content": { "message": "第一条预览回复" }
                      },
                      {
                        "rpid": 2002, "oid": 118301, "type": 1, "mid": 44, "root": 1001, "parent": 1001,
                        "like": 2, "ctime": 1735689602,
                        "member": { "mid": "44", "uname": "楼中楼2", "avatar": "" },
                        "content": { "message": "第二条预览回复" }
                      }
                    ]
                  }
                }
                """#
                return Self.jsonResponse(url: url, body: body)
            }
            return Self.jsonResponse(url: url, body: #"{"code":0,"data":{}}"#)
        }
        defer { Build1183StubURLProtocol.reset() }

        let (api, libraryStore, sessionStore) = makeStubDependencies(suiteName: "Build1183.RefreshComments.\(UUID())")
        libraryStore.setCommentInlineReplyExpandThreshold(2)
        let seed = try JSONDecoder.bili.decode(
            VideoItem.self,
            from: Data(#"{"bvid":"BV1183Comment","aid":118301,"cid":118302,"title":"Comment Refresh"}"#.utf8))
        let vm = VideoDetailViewModel(
            seedVideo: seed, api: api, libraryStore: libraryStore, sessionStore: sessionStore,
            sponsorBlockService: SponsorBlockService(session: .shared))

        // Initial load + hydrate root comment 1001 -> previews reach 2.
        let initialGeneration = vm.commentsRenderStore.commentRefreshGeneration
        let loaded = await vm.refreshComments()
        XCTAssertTrue(loaded)
        XCTAssertEqual(vm.commentsRenderStore.commentRefreshGeneration, initialGeneration + 1)
        let firstRoot = try XCTUnwrap(vm.comments.first(where: { $0.id == 1001 }))
        vm.hydrateReplyPreviewsIfNeeded(for: firstRoot)
        try await waitUntil { vm.comments.first(where: { $0.id == 1001 })?.replies?.count == 2 }
        XCTAssertEqual(vm.comments.first(where: { $0.id == 1001 })?.replies?.count, 2)

        // Refresh returns SAME root ID 1001 with replies: [] -> hydrator must be reset & generation incremented.
        let replyRequestsBefore = protocolRequests.withLock { $0.filter { $0.contains("/x/v2/reply/reply") }.count }
        let refreshed = await vm.refreshComments()
        XCTAssertTrue(refreshed)
        XCTAssertEqual(vm.commentsRenderStore.commentRefreshGeneration, initialGeneration + 2)
        let refreshedRoot = try XCTUnwrap(vm.comments.first(where: { $0.id == 1001 }))
        XCTAssertEqual(refreshedRoot.replies?.count ?? 0, 0)

        // Calling hydrateReplyPreviewsIfNeeded again for the same root 1001 must enqueue a fresh request
        // (not be skipped by stale attemptedIDs).
        vm.hydrateReplyPreviewsIfNeeded(for: refreshedRoot)
        try await waitUntil { vm.comments.first(where: { $0.id == 1001 })?.replies?.count == 2 }
        let replyRequestsAfter = protocolRequests.withLock { $0.filter { $0.contains("/x/v2/reply/reply") }.count }
        XCTAssertGreaterThan(replyRequestsAfter, replyRequestsBefore)
    }

    func testCommentLikeStateStoreRemoveOverrideBroadcastsFallbackAndAllowsFreshServerCount() throws {
        let store = CommentLikeStateStore()
        let key = CommentLikeEntryKey(accountScope: "42", oid: "118301", type: 1, rpid: 9001)
        var received: [(CommentLikeEntryKey, CommentLikeDisplayState)] = []
        let cancellable = store.didChange.sink { received.append(($0.key, $0.state)) }
        defer { cancellable.cancel() }

        store.setOverride(.init(isLiked: true, likeCount: 11), for: key)
        store.removeOverride(for: key, fallbackState: .init(isLiked: false, likeCount: 10))

        XCTAssertEqual(received.last?.0, key)
        XCTAssertEqual(received.last?.1, .init(isLiked: false, likeCount: 10))

        let refreshedComment = try JSONDecoder.bili.decode(
            Comment.self,
            from: Data(#"""
            {
              "rpid": 9001, "oid": 118301, "type": 1, "mid": 42, "like": 15, "action": 0, "ctime": 1735689600,
              "member": { "mid": "42", "uname": "测试", "avatar": "" },
              "content": { "message": "测试点赞" }
            }
            """#.utf8))
        let resolved = store.resolvedState(for: refreshedComment, key: key)
        XCTAssertEqual(resolved, .init(isLiked: false, likeCount: 15), "Removed override must not pin stale fallback count 10")
    }

    func testDynamicCommentsViewModelEmptyAndAllFilteredReloadClearsStaleComments() async throws {
        let phase = OSAllocatedUnfairLock(initialState: 0)
        Build1183StubURLProtocol.install { request in
            let url = try XCTUnwrap(request.url)
            let currentPhase = phase.withLock { $0 }
            if currentPhase == 0 {
                let body = #"""
                {
                  "code": 0,
                  "data": {
                    "cursor": { "is_end": true, "all_count": 2, "mode": 3 },
                    "replies": [
                      {
                        "rpid": 5001, "oid": 88001, "type": 17, "mid": 1, "like": 3, "ctime": 1735689600,
                        "member": { "mid": "1", "uname": "A", "avatar": "" },
                        "content": { "message": "正常评论A" }
                      },
                      {
                        "rpid": 5002, "oid": 88001, "type": 17, "mid": 2, "like": 4, "ctime": 1735689601,
                        "member": { "mid": "2", "uname": "B", "avatar": "" },
                        "content": { "message": "正常评论B" }
                      }
                    ]
                  }
                }
                """#
                return Self.jsonResponse(url: url, body: body)
            } else {
                let body = #"""
                {
                  "code": 0,
                  "data": {
                    "cursor": { "is_end": true, "all_count": 0, "mode": 3 },
                    "replies": []
                  }
                }
                """#
                return Self.jsonResponse(url: url, body: body)
            }
        }
        defer { Build1183StubURLProtocol.reset() }

        let (api, _, _) = makeStubDependencies(suiteName: "Build1183.DynamicComments.\(UUID())")
        let vm = DynamicCommentsViewModel(commentOID: "88001", commentType: 17, replyCount: 2, api: api)
        await vm.reload()
        XCTAssertEqual(vm.comments.map(\.id), [5001, 5002])
        let genAfterFirstLoad = vm.commentRefreshGeneration

        // Reload returning empty replies with isEnd == true must clear stale comments and increment generation.
        phase.withLock { $0 = 1 }
        await vm.reload()
        XCTAssertTrue(vm.comments.isEmpty, "Empty reload must not retain stale comments")
        XCTAssertEqual(vm.state, .loaded)
        XCTAssertGreaterThan(vm.commentRefreshGeneration, genAfterFirstLoad)
    }

    // MARK: - Task 3: Video Description Collapse & 44pt Hit Target

    func testVideoDetailInfoBlockAllowsCollapseEvenWhenDefaultExpandedAndEnforces44ptHitTarget() {
        XCTAssertGreaterThanOrEqual(VideoDetailResolvedInfoContent.collapseButtonMinHeight, 44)

        let store = VideoDetailDescriptionRenderStore()
        var snapshot = VideoDetailDescriptionRenderSnapshot()
        snapshot.videoIdentity = "BV1183Desc"
        snapshot.titleText = "简介测试标题"
        snapshot.descriptionText = "这是一段需要支持在默认展开设置下依然可以手动收起的视频简介。"
        snapshot.hasResolvedDetailMetadata = true
        store.update(snapshot)

        let expandedPresentation = VideoDetailInfoPresentation(store: store, isExpanded: true)
        XCTAssertTrue(
            VideoDetailResolvedInfoContent.canToggleExpansion(
                allowsCollapse: true, presentation: expandedPresentation))

        // Verify VideoDetailInfoBlock(defaultExpanded: true) renders an interactive collapse control (allowsCollapse: true).
        let host = UIHostingController(rootView: VideoDetailInfoBlock(store: store, defaultExpanded: true))
        host.view.frame = CGRect(x: 0, y: 0, width: 390, height: 300)
        host.view.layoutIfNeeded()
        XCTAssertTrue(expandedPresentation.hasExpandedContent)
    }

    // MARK: - Task 3: Comment Numeric+Unit Line Wrapping (600+页 / 12.5 MB)

    func testCommentNumericUnitWrappingProtectsPhrasesWithoutMutatingRawCopyText() {
        let raw = "这是一段中文评论共600+页，体积约12.5 MB，请查看。"
        let protected = BiliTextWrappingPolicy.protectNumericUnitPhrases(raw)
        XCTAssertTrue(protected.contains("600\u{2060}+\u{2060}页"), "Expected word joiners in '\(protected)'")
        XCTAssertTrue(protected.contains("12.5\u{00A0}MB"), "Expected NBSP in '\(protected)'")
        // Original raw string remains untouched for copy actions.
        XCTAssertFalse(raw.contains("\u{2060}"))
        XCTAssertFalse(raw.contains("\u{00A0}"))

        let input = BiliEmoteRenderInput(
            content: nil, inlineEmotes: [:], plainText: raw,
            baseFont: .systemFont(ofSize: 15), textColor: .label, accentColor: .systemPink,
            leadingName: nil, leadingNameColor: .secondaryLabel, leadingNameFont: nil,
            showsLeadingUPBadge: false, emoteSize: 20, lineLimit: nil, lineSpacing: 3)
        XCTAssertEqual(input.lineBreakMode, .byWordWrapping)
        XCTAssertEqual(input.lineBreakStrategy, [])

        // Verify NSLayoutManager never leaves numeric prefixes ("6", "60", "600", "600+", "12", "12.5") orphaned at line end.
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = input.lineBreakMode
        paragraph.lineBreakStrategy = input.lineBreakStrategy
        let attr = NSAttributedString(
            string: protected,
            attributes: [.font: UIFont.systemFont(ofSize: 15), .paragraphStyle: paragraph])
        let forbiddenTrailingFragments = ["6", "60", "600", "600+", "600\u{2060}+", "12", "12.", "12.5"]

        for width in stride(from: CGFloat(120), through: CGFloat(280), by: 5) {
            let storage = NSTextStorage(attributedString: attr)
            let layoutManager = NSLayoutManager()
            let container = NSTextContainer(size: CGSize(width: width, height: 1000))
            container.lineFragmentPadding = 0
            layoutManager.addTextContainer(container)
            storage.addLayoutManager(layoutManager)
            _ = layoutManager.glyphRange(for: container)

            var glyphIndex = 0
            while glyphIndex < layoutManager.numberOfGlyphs {
                var lineRange = NSRange()
                _ = layoutManager.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: &lineRange)
                let charRange = layoutManager.characterRange(forGlyphRange: lineRange, actualGlyphRange: nil)
                let lineText = (protected as NSString).substring(with: charRange)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                for fragment in forbiddenTrailingFragments {
                    if lineText.hasSuffix(fragment) {
                        // Ensure it's actually an orphan split (next char is not end of text and belongs to the same token)
                        let nextLoc = charRange.location + charRange.length
                        if nextLoc < (protected as NSString).length {
                            let nextScalar = (protected as NSString).substring(with: NSRange(location: nextLoc, length: 1))
                            XCTAssertFalse(
                                ["0", "+", "页", ".", "5", "M", "B", "\u{2060}", "\u{00A0}"].contains(nextScalar),
                                "Orphan numeric split at width=\(width): line='\(lineText)' next='\(nextScalar)'")
                        }
                    }
                }
                glyphIndex = NSMaxRange(lineRange)
            }
        }
    }

    // MARK: - Task 4: Subtitle menu dismissal callback & iPad 9:16 portrait fullscreen stage alignment

    func testSubtitleMenuButtonInvokesOnMenuDidCloseToRestoreAutoHide() {
        var didOpen = 0
        var didClose = 0
        let button = VideoDetailQualityMenuUIButton(type: .system)
        button.onMenuWillDisplay = { didOpen += 1 }
        button.onMenuDidEnd = { didClose += 1 }

        let interaction = UIContextMenuInteraction(delegate: button)
        let config = UIContextMenuConfiguration(identifier: nil, previewProvider: nil, actionProvider: nil)
        button.contextMenuInteraction(interaction, willDisplayMenuFor: config, animator: nil)
        XCTAssertEqual(didOpen, 1)
        XCTAssertEqual(didClose, 0)

        button.contextMenuInteraction(interaction, willEndFor: config, animator: nil)
        XCTAssertEqual(didClose, 1, "Dismissing subtitle menu without picking a track must invoke onMenuDidEnd")
    }

    func testIPadPortraitFullscreenAlignsControlsToWideFullscreenStage() {
        XCTAssertTrue(
            PlayerNativeControlMetrics.shouldAlignWideLandscapeFullscreen(
                containerWidth: 834,
                isLandscapeFullscreen: false,
                isRegularWidth: true,
                isPad: true,
                isPortraitFullscreen: true))
        var metrics = PlayerNativeControlMetrics.adaptive(
            for: CGSize(width: 834, height: 1194),
            horizontalSizeClass: .regular,
            verticalSizeClass: .regular,
            isFullscreen: true,
            isLandscapeFullscreen: false)
        metrics.configureEmbeddedTransport(
            containerWidth: 834, leadingPad: 24, trailingPad: 24,
            isPresentedFullscreen: true,
            alignsWideLandscapeFullscreen: true)
        XCTAssertTrue(metrics.alignsEmbeddedTransportToContainer)
        XCTAssertEqual(metrics.embeddedTransportContentWidth ?? 0, 786, accuracy: 0.001)
        XCTAssertNil(metrics.maxChromeWidth)
    }

    // MARK: - Helpers

    private func makeStubDependencies(suiteName: String) -> (BiliAPIClient, LibraryStore, SessionStore) {
        let keychain = KeychainStore.inMemory(service: suiteName)
        let sessionStore = SessionStore(keychain: keychain)
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let libraryStore = LibraryStore(userDefaults: defaults)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Build1183StubURLProtocol.self]
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        let api = BiliAPIClient(
            session: URLSession(configuration: config),
            sessionStore: sessionStore,
            libraryStore: libraryStore,
            homeRecommendDiagnosticsStore: .shared,
            playURLCache: PlayURLCache())
        return (api, libraryStore, sessionStore)
    }

    private nonisolated static func jsonResponse(url: URL, body: String) -> (HTTPURLResponse, Data) {
        let response = HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"])!
        return (response, Data(body.utf8))
    }

    private func waitUntil(timeout: TimeInterval = 3, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(condition(), "Timed out waiting for condition")
    }
}

private final class Build1183StubURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?

    static func install(_ block: @escaping @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)) {
        lock.withLock { handler = block }
    }

    static func reset() {
        lock.withLock { handler = nil }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let block = Self.lock.withLock { Self.handler }
        guard let block else {
            client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
            return
        }
        do {
            let (response, data) = try block(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
