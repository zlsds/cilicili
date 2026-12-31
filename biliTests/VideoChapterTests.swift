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

    func testUnifiedChapterEpisodeSheetPlacementAdaptsToIPadWideGrid() {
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
