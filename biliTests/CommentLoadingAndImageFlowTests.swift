import SwiftUI
import UIKit
import XCTest

@testable import bili

@MainActor final class CommentLoadingAndImageFlowTests: XCTestCase {
    // MARK: - 1. First-page comment cache & playback-start gating

    func testInitialCommentsPlaybackStartGatingMatrix() {
        // Explicit immediate load (iPad split pane / active comments tab) never waits.
        XCTAssertFalse(
            VideoDetailViewModel.shouldWaitForPlaybackStartBeforeInitialComments(
                waitForPlaybackStart: false,
                isAwaitingInitialManualPlayback: false,
                isAwaitingRelatedVideoReturnPlayback: false,
                shouldPreferConservativePlayback: true))
        XCTAssertFalse(
            VideoDetailViewModel.shouldWaitForPlaybackStartBeforeInitialComments(
                waitForPlaybackStart: false,
                isAwaitingInitialManualPlayback: false,
                isAwaitingRelatedVideoReturnPlayback: false,
                shouldPreferConservativePlayback: false))

        // Non-conservative network starts immediately even when waitForPlaybackStart == true.
        XCTAssertFalse(
            VideoDetailViewModel.shouldWaitForPlaybackStartBeforeInitialComments(
                waitForPlaybackStart: true,
                isAwaitingInitialManualPlayback: false,
                isAwaitingRelatedVideoReturnPlayback: false,
                shouldPreferConservativePlayback: false))

        // Conservative network defers until playback startup unless awaiting manual/return playback.
        XCTAssertTrue(
            VideoDetailViewModel.shouldWaitForPlaybackStartBeforeInitialComments(
                waitForPlaybackStart: true,
                isAwaitingInitialManualPlayback: false,
                isAwaitingRelatedVideoReturnPlayback: false,
                shouldPreferConservativePlayback: true))
        XCTAssertFalse(
            VideoDetailViewModel.shouldWaitForPlaybackStartBeforeInitialComments(
                waitForPlaybackStart: true,
                isAwaitingInitialManualPlayback: true,
                isAwaitingRelatedVideoReturnPlayback: false,
                shouldPreferConservativePlayback: true))
        XCTAssertFalse(
            VideoDetailViewModel.shouldWaitForPlaybackStartBeforeInitialComments(
                waitForPlaybackStart: true,
                isAwaitingInitialManualPlayback: false,
                isAwaitingRelatedVideoReturnPlayback: true,
                shouldPreferConservativePlayback: true))
    }

    func testBeginInitialCommentsLoadAppliesFreshFirstPageCacheSynchronously() throws {
        let aid = 987_654_321
        let sort: CommentSort = .hot
        let cachedPage = try JSONDecoder.bili.decode(
            CommentPage.self,
            from: Data(
                """
                {"replies":[{"rpid":424242,"like":7,"content":{"message":"frame-0 cached comment"}}],"top_replies":[],"cursor":{"next":"c2","is_end":false}}
                """.utf8))
        let dependencies = AppDependencies()
        let video = try JSONDecoder.bili.decode(
            VideoItem.self,
            from: Data(
                """
                {"aid":\(aid),"bvid":"BVCommentCacheFrame0","title":"Cache hit test","cid":1001}
                """.utf8))
        let viewModel = VideoDetailViewModel(
            seedVideo: video, api: dependencies.api, libraryStore: dependencies.libraryStore,
            sessionStore: dependencies.sessionStore, sponsorBlockService: dependencies.sponsorBlockService)
        viewModel.selectedCommentSort = sort
        BiliCommentFirstPageCache.shared.store(
            cachedPage, oid: String(aid), type: 1, sort: sort,
            accountIdentity: viewModel.commentFirstPageCacheAccountIdentity)
        defer { BiliCommentFirstPageCache.shared.invalidate(oid: String(aid), type: 1) }

        // Even with waitForPlaybackStart: true and no firstFrame release, cache hit applies synchronously on frame 0.
        viewModel.beginInitialCommentsLoadIfNeeded(waitForPlaybackStart: true)
        XCTAssertEqual(viewModel.comments.map(\.id), [424242])
        XCTAssertEqual(viewModel.commentState, .loaded)
        XCTAssertTrue(viewModel.didCompleteInitialCommentLoad)
        XCTAssertNil(viewModel.commentsLoadingTask)
    }

    // MARK: - 2. Comment image & avatar prefetch/display key unification + zero-flash ZoomyRemoteImage

    func testCommentSinglePhotoMultiPhotoAndAvatarPrefetchKeysMatchDisplay() throws {
        let rawPicture = "https://i0.hdslb.com/bfs/new_dyn/comment-photo.jpg"
        let rawAvatar = "https://i0.hdslb.com/bfs/face/comment-avatar.jpg"
        let comment = Comment(
            rpid: 1,
            member: CommentMember(mid: "1", uname: "Tester", avatar: rawAvatar),
            content: CommentContent(
                message: "with image",
                pictures: [DynamicImageItem(url: rawPicture, width: 1200, height: 800, size: 128)]))

        for conservative in [false, true] {
            let batch = VideoDetailCommentTablePrefetchPolicy.extractMedia(
                from: [comment], usesCompactImages: conservative)
            let expectedPicturePixelSize = DynamicImageThumbnailSizing.targetPixelSize(
                usesExpandedImage: false, usesCompactImages: conservative)
            let expectedPictureURL = try XCTUnwrap(
                CommentMediaThumbnailSizing.pictureThumbnailURL(
                    from: rawPicture, usesCompactImages: conservative))
            let prefetchedPicture = try XCTUnwrap(batch.pictureSources.first)

            // Prefetch URL, cache identity, and targetPixelSize match DynamicImageCell / CompactDynamicImageTile 100%.
            XCTAssertEqual(batch.pictureTargetPixelSize, expectedPicturePixelSize)
            XCTAssertEqual(prefetchedPicture.url, expectedPictureURL)
            XCTAssertEqual(
                prefetchedPicture.url.absoluteString.biliImageCacheIdentityURLString(),
                rawPicture.biliImageThumbnailURL(maxSide: expectedPicturePixelSize).biliImageCacheIdentityURLString())
            XCTAssertEqual(
                prefetchedPicture.url.absoluteString.biliImageCacheIdentityURLString(),
                expectedPictureURL.absoluteString.biliImageCacheIdentityURLString())

            // Avatar prefetch matches CommentAvatar(size: CommentRowMetrics.avatarSize) -> Int(34 * 3) = 102.
            let expectedAvatarPixelSize = Int(CommentRowMetrics.avatarSize * 3)
            let renderedAvatar = AvatarRemoteImageURLCache.resolve(
                urlString: rawAvatar, pixelSize: expectedAvatarPixelSize)
            let prefetchedAvatar = try XCTUnwrap(batch.avatarSources.first)
            XCTAssertEqual(batch.avatarTargetPixelSize, expectedAvatarPixelSize)
            XCTAssertEqual(batch.avatarTargetPixelSize, 102)
            XCTAssertEqual(prefetchedAvatar.url, renderedAvatar.thumbnailURL)
            XCTAssertEqual(
                prefetchedAvatar.url.absoluteString.biliImageCacheIdentityURLString(),
                renderedAvatar.thumbnailURL?.absoluteString.biliImageCacheIdentityURLString())
        }
    }

    func testZoomyRemoteImageSyncMemoryCacheFastPathReturnsPrefetchedImage() throws {
        let rawPicture = "https://i0.hdslb.com/bfs/new_dyn/zoomy-sync-\(UUID().uuidString).jpg"
        let targetPixelSize = CommentMediaThumbnailSizing.pictureTargetPixelSize(usesCompactImages: false)
        let thumbURL = try XCTUnwrap(
            CommentMediaThumbnailSizing.pictureThumbnailURL(from: rawPicture, usesCompactImages: false))
        let identity = thumbURL.absoluteString.biliImageCacheIdentityURLString()
        let effectivePixelSize = RemoteImageDecodeSizing.effectiveTargetPixelSize(
            targetPixelSize, scale: 1, policy: .standard, environment: PlaybackEnvironment.current)
        let cacheKey = "\(identity)#px=\(effectivePixelSize)"
        let sentinel = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { context in
            UIColor.systemPink.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
        RemoteImageDecodedMemoryStore.shared.store(
            sentinel, forCacheKey: cacheKey, identity: identity, sourcePixelSize: CGSize(width: 4, height: 4))

        let hit = ZoomyRemoteImage<EmptyView>.syncMemoryCachedImage(
            url: thumbURL, fallbackURL: URL(string: rawPicture), targetPixelSize: targetPixelSize)
        XCTAssertTrue(hit === sentinel)
    }

    // MARK: - 3. BiliEmoteText collapsed preservation & bounds-stable invalidation suppression

    func testBiliEmoteLabelUpdatePolicyPreservesCollapsedPreviewAndSkipsIdenticalBoundsInvalidation() {
        let fullText = NSAttributedString(string: "这是一条非常非常长的评论正文，包含多个表情，需要被折叠成预览文本")
        let collapsedText = NSAttributedString(string: "这是一条非常非常长的评论... 展开")

        // When expand action and width are active, collapsed preview is preserved instead of fullText.
        let resolvedCollapsed = BiliEmoteLabelUpdatePolicy.resolveDisplayText(
            sourceAttributedText: fullText,
            sourceKey: "full-key",
            hasExpandAction: true,
            lineLimit: 6,
            measuredWidth: 280,
            previewProvider: { width, limit in
                XCTAssertEqual(width, 280)
                XCTAssertEqual(limit, 6)
                return collapsedText
            },
            previewDisplayKeyProvider: { width, limit in "p|full-key|\(width)|\(limit)" })
        XCTAssertTrue(resolvedCollapsed.shouldApply)
        XCTAssertEqual(resolvedCollapsed.attributedText.string, collapsedText.string)
        XCTAssertEqual(resolvedCollapsed.displayKey, "p|full-key|280.0|6")

        // Before width is measured, do not clobber a potentially collapsed label with fullText.
        let resolvedUnknownWidth = BiliEmoteLabelUpdatePolicy.resolveDisplayText(
            sourceAttributedText: fullText,
            sourceKey: "full-key",
            hasExpandAction: true,
            lineLimit: 6,
            measuredWidth: nil,
            previewProvider: { _, _ in collapsedText },
            previewDisplayKeyProvider: { _, _ in "preview" })
        XCTAssertFalse(resolvedUnknownWidth.shouldApply)

        // Identical attachment bounds (placeholder -> loaded emote) skip invalidateIntrinsicContentSize().
        let placeholderAttachment = NSTextAttachment()
        placeholderAttachment.bounds = CGRect(x: 0, y: -4, width: 21, height: 21)
        let loadedAttachment = NSTextAttachment()
        loadedAttachment.bounds = CGRect(x: 0, y: -4, width: 21, height: 21)
        let biggerAttachment = NSTextAttachment()
        biggerAttachment.bounds = CGRect(x: 0, y: -4, width: 32, height: 32)

        let before = NSMutableAttributedString(string: "hi ")
        before.append(NSAttributedString(attachment: placeholderAttachment))
        let afterSame = NSMutableAttributedString(string: "hi ")
        afterSame.append(NSAttributedString(attachment: loadedAttachment))
        let afterBigger = NSMutableAttributedString(string: "hi ")
        afterBigger.append(NSAttributedString(attachment: biggerAttachment))

        XCTAssertTrue(BiliEmoteLabelUpdatePolicy.attachmentBoundsMatch(before, afterSame))
        XCTAssertFalse(BiliEmoteLabelUpdatePolicy.attachmentBoundsMatch(before, afterBigger))
        XCTAssertFalse(BiliEmoteLabelUpdatePolicy.attachmentBoundsMatch(before, nil))
    }

    // MARK: - 4. Off-MainActor gRPC comment decode, retry cap & TableView polish

    func testCommentsGrpcDecodeRunsOffMainThreadAndCapsInnerRetries() async throws {
        XCTAssertEqual(BiliAPIClient.commentsGrpcRetryPolicy.attempts, 1)

        var replyContent = BiliProtoWriter()
        replyContent.appendString(field: 1, value: "detached decode test")
        var reply = BiliProtoWriter()
        reply.appendVarint(field: 2, value: 888999)
        reply.appendMessage(field: 12, data: replyContent.data)
        var mainReply = BiliProtoWriter()
        mainReply.appendMessage(field: 2, data: reply.data)
        let framed = BiliListenerPlaylistCodec.frame(mainReply.data)

        let (decodedPage, ranOnMainThread) = try await BiliAPIClient.unframeAndDecodeGrpcPayload(framed) { payload in
            let page = try BiliReplyMainListCodec.decodePage(payload)
            return (page, Thread.isMainThread)
        }
        XCTAssertFalse(ranOnMainThread)
        XCTAssertEqual(decodedPage.replies?.map(\.id), [888999])
        XCTAssertEqual(decodedPage.replies?.first?.content?.message, "detached decode test")
    }

    func testTimestampDurationPolicyIgnoresIrrelevantDriftAndReloadsWhenAffected() {
        let plain = ["纯文本评论没有时间戳"]
        let withTimestamp = ["空降 02:30 谢谢"]

        XCTAssertFalse(
            VideoDetailCommentTimestampDurationPolicy.changeAffectsMessages(
                oldDuration: 180, newDuration: 185, messages: plain))
        XCTAssertFalse(
            VideoDetailCommentTimestampDurationPolicy.changeAffectsMessages(
                oldDuration: 180, newDuration: 185, messages: withTimestamp))
        XCTAssertTrue(
            VideoDetailCommentTimestampDurationPolicy.changeAffectsMessages(
                oldDuration: 140, newDuration: 180, messages: withTimestamp))
        XCTAssertTrue(
            VideoDetailCommentTimestampDurationPolicy.changeAffectsMessages(
                oldDuration: nil, newDuration: 180, messages: withTimestamp))
        XCTAssertFalse(
            VideoDetailCommentTimestampDurationPolicy.changeAffectsMessages(
                oldDuration: nil, newDuration: 180, messages: plain))
        XCTAssertEqual(VideoDetailCommentHeightSeedingPolicy.immediateSeedBudget, 5)
    }
}
