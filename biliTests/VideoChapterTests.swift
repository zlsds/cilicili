import Foundation
import QuartzCore
import SwiftUI
import UIKit
import XCTest

@testable import bili

final class VideoChapterTests: XCTestCase {
    @MainActor func testOfficialTimelineMatchesActualPlayerDurationAndBoundary() throws {
        let payload = try JSONDecoder().decode(VideoPlayerSubtitlePayload.self, from: Data(#"""
            {"view_points":[
                {"type":2,"from":0,"to":117,"content":"开头"},
                {"type":"2","from":"117","to":"257","content":"分段章节的效果"},
                {"type":2,"from":257,"to":326,"content":"为什么要使用分段章节"},
                {"type":2,"from":326,"to":458,"content":"使用分段章节的要求和限制"},
                {"type":2,"from":458,"to":633,"content":"如何为你的视频添加分段章节"},
                {"type":2,"from":633,"to":670,"content":"结尾"}
            ]}
            """#.utf8))
        let store = VideoChapterStore()
        store.replace(with: try XCTUnwrap(payload.viewPoints), forCID: 36)
        let timeline = try XCTUnwrap(store.timeline(forCID: 36, duration: 669.482))
        XCTAssertEqual(timeline.chapters.count, 6)
        XCTAssertEqual(timeline.stops.count, 5)
        XCTAssertEqual(timeline.current(at: 116.999)?.title, "开头")
        XCTAssertEqual(timeline.current(at: 117)?.title, "分段章节的效果")
        let last = try XCTUnwrap(timeline.current(at: 669.482))
        XCTAssertEqual(last.title, "结尾")
        XCTAssertEqual(last.end, 669.482)
        XCTAssertEqual(try XCTUnwrap(timeline.progress(for: last)), 633 / 669.482, accuracy: 0.000001)
        XCTAssertEqual(timeline.progress(for: timeline.chapters[0]), 0)
    }

    @MainActor func testInvalidMarkersDoNotCreateChaptersOrPoisonAdjacentPayload() throws {
        let payload = try JSONDecoder().decode(VideoPlayerSubtitlePayload.self, from: Data(#"""
            {"view_points":[null,42,{"from":0,"to":20,"content":"旧标记"},
                {"type":1,"from":0,"to":20,"content":"高能"},
                {"type":2,"to":5,"content":"缺少起点"},
                {"type":2,"from":"nan","to":6,"content":"无效"},
                {"type":2,"from":-1,"to":10,"content":"无效"},
                {"type":2,"from":1,"to":10,"content":" "},
                {"type":2,"from":8,"to":8,"content":"空区间"},
                {"type":2,"from":28,"to":45,"content":" 后半段 "},
                {"type":2,"from":5,"to":30,"content":"前半段"},
                {"type":2,"from":5,"to":35,"content":"重复"},
                {"type":2,"from":60,"to":125,"content":"视频之外"}
            ]}
            """#.utf8))
        let store = VideoChapterStore()
        store.replace(with: try XCTUnwrap(payload.viewPoints), forCID: 4)
        let timeline = try XCTUnwrap(store.timeline(forCID: 4, duration: 60))
        XCTAssertEqual(timeline.chapters.map(\.title), ["前半段", "后半段"])
        XCTAssertNil(timeline.current(at: 4))
        XCTAssertEqual(timeline.chapters.first?.end, 28)
        XCTAssertEqual(timeline.current(at: 28)?.title, "后半段")
        XCTAssertNil(timeline.current(at: 46))
    }

    @MainActor func testCIDSwitchAndNoMetadataCannotUseEarlierChapter() throws {
        let store = VideoChapterStore()
        let labels = [VideoViewPoint(from: 0, to: 5, content: "章节", type: 2)]
        store.replace(with: labels, forCID: 1)
        XCTAssertNil(store.timeline(forCID: 2, duration: 5))
        XCTAssertNil(store.timeline(forCID: nil, duration: 5))
        XCTAssertNil(store.timeline(forCID: 1, duration: nil))
        XCTAssertNil(store.timeline(forCID: 1, duration: .nan))
        XCTAssertNil(store.timeline(forCID: 1, duration: .infinity))
        XCTAssertNil(store.timeline(forCID: 1, duration: 0))
        store.reset()
        XCTAssertNil(store.timeline(forCID: 1, duration: 5))
        store.replace(with: [], forCID: 2)
        XCTAssertNil(store.timeline(forCID: 2, duration: 5))
        store.replace(with: [VideoViewPoint(from: 0, to: 5, content: "兼容原有跳过逻辑")], forCID: 2)
        XCTAssertNil(store.timeline(forCID: 2, duration: 5))
    }

    @MainActor func testSlowFirstPartCannotFinishNewLoadAfterSwitchingBack() throws {
        let store = VideoDetailSubtitleStore()
        let original = try XCTUnwrap(store.beginTrackLoad(forCID: 1))
        XCTAssertNil(store.beginTrackLoad(forCID: 1), "Duplicate work for the selected part is suppressed.")
        store.invalidateTrackLoad()
        let otherPart = try XCTUnwrap(store.beginTrackLoad(forCID: 2))
        store.invalidateTrackLoad()
        let current = try XCTUnwrap(store.beginTrackLoad(forCID: 1))

        store.finishTrackLoad(original)
        store.finishTrackLoad(otherPart)
        XCTAssertTrue(store.isLoadingTracks)
        XCTAssertFalse(store.ownsTrackLoad(original))
        XCTAssertTrue(store.ownsTrackLoad(current))
        store.finishTrackLoad(current)
        XCTAssertFalse(store.isLoadingTracks)
    }

    @MainActor func testChapterClearanceOnlyMovesVisibleControlsCaptions() {
        let normal = VideoDetailPlayerSurfaceSubtitleLayer.resolvedBottomPadding(
            controlsVisible: true, isFullscreen: false, contentBottomInset: 0)
        let raised = VideoDetailPlayerSurfaceSubtitleLayer.resolvedBottomPadding(
            controlsVisible: true, isFullscreen: false, contentBottomInset: 0,
            extraControlsClearance: VideoChapterButton.subtitleClearance)
        XCTAssertEqual(raised - normal, VideoChapterButton.subtitleClearance)
        let hidden = VideoDetailPlayerSurfaceSubtitleLayer.resolvedBottomPadding(
            controlsVisible: false, isFullscreen: false, contentBottomInset: 0)
        XCTAssertEqual(VideoDetailPlayerSurfaceSubtitleLayer.resolvedBottomPadding(
            controlsVisible: false, isFullscreen: false, contentBottomInset: 0,
            extraControlsClearance: VideoChapterButton.subtitleClearance), hidden)
    }

    func testLandscapeSplitFitsEntireDrawableAndKeepsPanelOutsideIt() throws {
        let size = CGSize(width: 852, height: 393)
        let insets = UIEdgeInsets(top: 0, left: 50, bottom: 21, right: 50)
        let split = try XCTUnwrap(VideoChapterSplitLayout.resolve(size: size, safeArea: insets))
        XCTAssertEqual(split.playerWidth + split.panelWidth, size.width, accuracy: 0.01)
        XCTAssertLessThanOrEqual(split.videoFrame.maxX, split.playerWidth + 0.001)
        XCTAssertGreaterThanOrEqual(split.videoFrame.minX, insets.left)
        XCTAssertLessThanOrEqual(split.videoFrame.maxY, size.height - insets.bottom - 132 + 0.001)
        XCTAssertEqual(split.videoFrame.width / split.videoFrame.height, size.width / size.height, accuracy: 0.001)

        // CALayer scales about its center. Transform the centered source raster, then restore parent coordinates.
        let source = CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height)
        let mapped = source.applying(split.presentationTransform).offsetBy(dx: size.width / 2, dy: size.height / 2)
        XCTAssertEqual(mapped.minX, split.videoFrame.minX, accuracy: 0.001)
        XCTAssertEqual(mapped.minY, split.videoFrame.minY, accuracy: 0.001)
        XCTAssertEqual(mapped.width, split.videoFrame.width, accuracy: 0.001)
        XCTAssertEqual(mapped.height, split.videoFrame.height, accuracy: 0.001)
        XCTAssertFalse(split.containsPanelPoint(CGPoint(x: split.playerWidth - 1, y: 10)))
        XCTAssertTrue(split.containsPanelPoint(CGPoint(x: split.playerWidth, y: 10)))
        XCTAssertTrue(split.matchesCanvas(size))
        XCTAssertFalse(split.matchesCanvas(CGSize(width: split.playerWidth, height: size.height)))
        XCTAssertNil(VideoChapterSplitLayout.resolve(
            size: CGSize(width: size.height, height: size.width), safeArea: .zero))
    }

    @MainActor func testLandscapeSplitLayerPresentationNeverChangesRendererBoundsOrPosition() throws {
        let size = CGSize(width: 852, height: 393)
        let split = try XCTUnwrap(VideoChapterSplitLayout.resolve(size: size, safeArea: .zero))
        let video = CALayer()
        let snapshot = CALayer()
        let bounds = CGRect(origin: .zero, size: size)
        let position = CGPoint(x: size.width / 2, y: size.height / 2)
        for layer in [video, snapshot] {
            layer.bounds = bounds
            layer.position = position
            layer.contentsScale = 3
        }
        VideoChapterSplitLayout.applyPresentation(split, to: [video, snapshot])
        XCTAssertEqual(video.affineTransform(), split.presentationTransform)
        XCTAssertEqual(snapshot.affineTransform(), split.presentationTransform)
        for layer in [video, snapshot] {
            XCTAssertEqual(layer.bounds, bounds)
            XCTAssertEqual(layer.position, position)
            XCTAssertEqual(layer.contentsScale, 3)
        }
        VideoChapterSplitLayout.applyPresentation(nil, to: [video, snapshot])
        XCTAssertEqual(video.affineTransform(), .identity)
        XCTAssertEqual(snapshot.affineTransform(), .identity)
        XCTAssertEqual(video.bounds, bounds)
        XCTAssertEqual(snapshot.bounds, bounds)
    }

    @MainActor func testChapterPresentationIdentityCannotCarryAcrossRotationPartOrClock() {
        let original = PlayerPlaybackClock()
        let replacement = PlayerPlaybackClock()
        let active = VideoChapterPresentationIdentity(cid: 1, clock: ObjectIdentifier(original), isLandscape: true)
        XCTAssertNotEqual(active, .init(cid: 1, clock: ObjectIdentifier(original), isLandscape: false))
        XCTAssertNotEqual(active, .init(cid: 2, clock: ObjectIdentifier(original), isLandscape: true))
        XCTAssertNotEqual(active, .init(cid: 1, clock: ObjectIdentifier(replacement), isLandscape: true))
    }

    func testInlineChapterEntryAndPanelShareMinimumHeightAndPresentationRules() {
        XCTAssertFalse(VideoChapterInlinePanelPolicy.allowsPresentation(
            height: 110, usesFullscreenLayout: false, isRotating: false, hasSheet: false))
        XCTAssertTrue(VideoChapterInlinePanelPolicy.allowsPresentation(
            height: 132, usesFullscreenLayout: false, isRotating: false, hasSheet: false))
        XCTAssertFalse(VideoChapterInlinePanelPolicy.allowsPresentation(
            height: 240, usesFullscreenLayout: true, isRotating: false, hasSheet: false))
        XCTAssertFalse(VideoChapterInlinePanelPolicy.allowsPresentation(
            height: 240, usesFullscreenLayout: false, isRotating: true, hasSheet: false))
        XCTAssertFalse(VideoChapterInlinePanelPolicy.allowsPresentation(
            height: 240, usesFullscreenLayout: false, isRotating: false, hasSheet: true))
    }

    @MainActor func testSurfaceSingleTapClosesOpenChapterPaneWithoutTogglingControls() {
        var paneCloses = 0
        var toggles = 0
        let toggle = { toggles += 1 }
        BiliPlayerSurfaceGestureLayerHost<Color>.routeSurfaceSingleTap(
            overrideAction: { paneCloses += 1 }, toggleControls: toggle)
        XCTAssertEqual(paneCloses, 1)
        XCTAssertEqual(toggles, 0)
        BiliPlayerSurfaceGestureLayerHost<Color>.routeSurfaceSingleTap(
            overrideAction: nil, toggleControls: toggle)
        XCTAssertEqual(paneCloses, 1)
        XCTAssertEqual(toggles, 1)
    }

    @MainActor func testChapterTransitionAnimatesOnlyPictureLayersAndRemovesItsOwnAnimation() throws {
        let size = CGSize(width: 852, height: 393)
        let split = try XCTUnwrap(VideoChapterSplitLayout.resolve(size: size, safeArea: .zero))
        let video = CALayer()
        let snapshot = CALayer()
        let danmaku = CALayer()
        let bounds = CGRect(origin: .zero, size: size)
        let position = CGPoint(x: size.width / 2, y: size.height / 2)
        for layer in [video, snapshot, danmaku] {
            layer.bounds = bounds
            layer.position = position
        }
        let unrelated = CABasicAnimation(keyPath: "opacity")
        unrelated.duration = 5
        snapshot.add(unrelated, forKey: "unrelated")

        VideoChapterSplitLayout.applyPresentation(split, to: [video, snapshot], timing: .open)
        let key = VideoChapterPanelMotion.Timing.layerKey
        for layer in [video, snapshot] {
            let animation = try XCTUnwrap(layer.animation(forKey: key) as? CABasicAnimation)
            XCTAssertEqual(animation.keyPath, "transform")
            XCTAssertEqual(animation.duration, VideoChapterPanelMotion.Timing.open.duration)
            let start = try XCTUnwrap(animation.fromValue as? NSValue)
            let end = try XCTUnwrap(animation.toValue as? NSValue)
            XCTAssertTrue(CATransform3DEqualToTransform(start.caTransform3DValue, CATransform3DIdentity))
            XCTAssertTrue(CATransform3DEqualToTransform(
                end.caTransform3DValue, CATransform3DMakeAffineTransform(split.presentationTransform)))
            XCTAssertEqual(layer.affineTransform(), split.presentationTransform)
            XCTAssertEqual(layer.bounds, bounds)
            XCTAssertEqual(layer.position, position)
        }
        XCTAssertNil(danmaku.animation(forKey: key))
        XCTAssertEqual(danmaku.affineTransform(), .identity)

        VideoChapterSplitLayout.applyPresentation(nil, to: [video, snapshot])
        for layer in [video, snapshot] {
            XCTAssertNil(layer.animation(forKey: key))
            XCTAssertEqual(layer.affineTransform(), .identity)
        }
        XCTAssertNotNil(snapshot.animation(forKey: "unrelated"))
    }

    @MainActor func testChapterClipRevealsTheExpandingPictureWhileControlsKeepTheirSplitWidth() throws {
        let canvas = CGRect(x: 0, y: 0, width: 852, height: 393)
        let split = try XCTUnwrap(VideoChapterSplitLayout.resolve(size: canvas.size, safeArea: .zero))
        let controlsWidth = split.playerWidth
        var clip = VideoChapterPictureClip(width: controlsWidth)
        XCTAssertEqual(clip.path(in: canvas).boundingRect.width, controlsWidth)
        clip.animatableData = (controlsWidth + canvas.width) / 2
        XCTAssertGreaterThan(clip.path(in: canvas).boundingRect.width, controlsWidth)
        clip.animatableData = canvas.width
        XCTAssertEqual(clip.path(in: canvas).boundingRect, canvas)
        XCTAssertEqual(split.playerWidth, controlsWidth)
    }

    func testChapterSidebarTravelDoesNotOvertakeTheInterpolatingPicture() throws {
        // With a shared easing curve, these linear values represent every possible eased fraction.
        for size in [CGSize(width: 852, height: 393), CGSize(width: 1210, height: 834)] {
            let split = try XCTUnwrap(VideoChapterSplitLayout.resolve(size: size, safeArea: .zero))
            for step in 0...20 {
                let progress = CGFloat(step) / 20
                let pictureRight = size.width + (split.videoFrame.maxX - size.width) * progress
                let panelLeft = size.width - split.panelWidth * progress
                XCTAssertLessThanOrEqual(pictureRight, panelLeft + 0.001)
            }
        }
    }

    func testChapterPanelMotionSupportsNaturalOpenCloseCancelAndReduceMotion() {
        XCTAssertEqual(VideoChapterPanelMotion.Timing.open.duration, 0.32)
        XCTAssertEqual(VideoChapterPanelMotion.Timing.close.duration, 0.30)

        var motion = VideoChapterPanelMotion()
        _ = motion.beginOpen()
        XCTAssertEqual(motion.phase, .visible)

        // Normal animated close returns a token and stays dismissing until finished.
        let closeToken = motion.beginClose(animated: true, reduceMotion: false)
        XCTAssertNotNil(closeToken)
        XCTAssertTrue(motion.isDismissing)
        // Duplicate animated close while already dismissing is idempotent.
        XCTAssertNil(motion.beginClose(animated: true, reduceMotion: false))

        // Re-opening mid-close cancels dismissal and invalidates the old close token.
        _ = motion.beginOpen()
        XCTAssertEqual(motion.phase, .visible)
        if let closeToken {
            XCTAssertFalse(motion.finishClose(generation: closeToken))
        }
        XCTAssertEqual(motion.phase, .visible)

        // Closing again and completing with the matching token reaches hidden.
        let finalToken = motion.beginClose(animated: true, reduceMotion: false)
        XCTAssertNotNil(finalToken)
        if let finalToken {
            XCTAssertTrue(motion.finishClose(generation: finalToken))
        }
        XCTAssertEqual(motion.phase, .hidden)

        // Reduce Motion and forced non-animated closes complete immediately without a dismissal token.
        _ = motion.beginOpen()
        XCTAssertNil(motion.beginClose(animated: true, reduceMotion: true))
        XCTAssertEqual(motion.phase, .hidden)

        _ = motion.beginOpen()
        let interruptedToken = motion.beginClose(animated: true, reduceMotion: false)
        XCTAssertNotNil(interruptedToken)
        XCTAssertNil(motion.beginClose(animated: false, reduceMotion: false))
        XCTAssertEqual(motion.phase, .hidden)
        if let interruptedToken {
            XCTAssertFalse(motion.finishClose(generation: interruptedToken))
        }

        // Resetting when already hidden is a pure no-op and does not churn generation state.
        let hiddenGeneration = motion.generation
        motion.resetImmediate()
        XCTAssertEqual(motion.phase, .hidden)
        XCTAssertEqual(motion.generation, hiddenGeneration)
    }

    @MainActor func testViewPointDecodesCamelAndSnakeImgURLAndPropagatesToChapterTimeline() throws {
        let payload = try JSONDecoder().decode(VideoPlayerSubtitlePayload.self, from: Data(#"""
            {"view_points":[
                {"type":2,"from":0,"to":60,"content":"第一章","imgUrl":"//i0.hdslb.com/bfs/vp/ch1.jpg"},
                {"type":2,"from":60,"to":120,"content":"第二章","img_url":"http://i1.hdslb.com/bfs/vp/ch2.jpg"},
                {"type":2,"from":120,"to":150,"content":"空图回退","imgUrl":"   ","img_url":"//i2.hdslb.com/bfs/vp/ch2b.jpg"},
                {"type":2,"from":150,"to":180,"content":"第三章"}
            ]}
            """#.utf8))
        let points = try XCTUnwrap(payload.viewPoints)
        XCTAssertEqual(points[0].imgURL, "https://i0.hdslb.com/bfs/vp/ch1.jpg")
        XCTAssertEqual(points[1].imgURL, "https://i1.hdslb.com/bfs/vp/ch2.jpg")
        XCTAssertEqual(points[2].imgURL, "https://i2.hdslb.com/bfs/vp/ch2b.jpg")
        XCTAssertNil(points[3].imgURL)

        let store = VideoChapterStore()
        store.replace(with: points, forCID: 77)
        let timeline = try XCTUnwrap(store.timeline(forCID: 77, duration: 180))
        XCTAssertEqual(timeline.chapters[0].imgURL, "https://i0.hdslb.com/bfs/vp/ch1.jpg")
        XCTAssertEqual(timeline.chapters[1].imgURL, "https://i1.hdslb.com/bfs/vp/ch2.jpg")
        XCTAssertEqual(timeline.chapters[2].imgURL, "https://i2.hdslb.com/bfs/vp/ch2b.jpg")
        XCTAssertNil(timeline.chapters[3].imgURL)
    }

    func testUnifiedChapterEpisodeSheetPlacementNeverCoversPlayerAndAdaptsToIPadWideGrid() {
        // iPhone / iPad portrait single-column always anchors below the 16:9 player.
        XCTAssertEqual(
            PlayerChapterEpisodeSheetPlacementPolicy.anchorMode(
                isTwoColumnSplit: false, isFullscreenLayout: false, trigger: .chapterControl),
            .belowPlayer)
        XCTAssertEqual(
            PlayerChapterEpisodeSheetPlacementPolicy.anchorMode(
                isTwoColumnSplit: false, isFullscreenLayout: false, trigger: .episodeRail),
            .belowPlayer)

        // iPad landscape split-column anchors chapter control to right comments column,
        // and left episode rail to left below-player area (never covering the 16:9 player).
        XCTAssertEqual(
            PlayerChapterEpisodeSheetPlacementPolicy.anchorMode(
                isTwoColumnSplit: true, isFullscreenLayout: false, trigger: .chapterControl),
            .splitCommentsColumn)
        XCTAssertEqual(
            PlayerChapterEpisodeSheetPlacementPolicy.anchorMode(
                isTwoColumnSplit: true, isFullscreenLayout: false, trigger: .episodeRail),
            .splitPlayerColumn)

        // Wide iPad portrait adopts 2-column thumbnail grid; iPhone stays 1-column; AX stays 1-column.
        XCTAssertTrue(PlayerChapterEpisodeSheetPlacementPolicy.usesTwoColumnGrid(
            sheetWidth: 760, isSplitPlayerSelectionSheet: false,
            isSplitPlayerTwoColumnGridEnabled: false, isAccessibilitySize: false, itemCount: 4))
        XCTAssertFalse(PlayerChapterEpisodeSheetPlacementPolicy.usesTwoColumnGrid(
            sheetWidth: 393, isSplitPlayerSelectionSheet: false,
            isSplitPlayerTwoColumnGridEnabled: false, isAccessibilitySize: false, itemCount: 4))
        XCTAssertFalse(PlayerChapterEpisodeSheetPlacementPolicy.usesTwoColumnGrid(
            sheetWidth: 760, isSplitPlayerSelectionSheet: false,
            isSplitPlayerTwoColumnGridEnabled: false, isAccessibilitySize: true, itemCount: 4))
    }
}
