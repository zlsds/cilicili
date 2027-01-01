import SwiftUI
import XCTest
@testable import bili

final class PlayerFullscreenShelfAndChromePerfTests: XCTestCase {
    private func makeVideo(bvid: String = "BV1test", cid: Int? = nil, pgcEpisodeID: Int? = nil) -> VideoItem {
        VideoItem(
            bvid: bvid, aid: 1, title: "Test Video", pic: nil, desc: nil, duration: 120,
            pubdate: nil, owner: nil, stat: nil, cid: cid, pages: nil, dimension: nil,
            pgcSeasonID: pgcEpisodeID == nil ? nil : 10, pgcEpisodeID: pgcEpisodeID, ugcSeason: nil)
    }

    private func makePage(cid: Int, page: Int) -> VideoPage {
        VideoPage(cid: cid, page: page, part: "P\(page)", duration: 60)
    }

    func testShelfRemovesInlineCloseButtonAndCollapsesPlaySlotWhenExpanded() {
        XCTAssertFalse(PlayerShelfTabAlignmentPolicy.showsInlineCloseButton)
        XCTAssertEqual(
            PlayerShelfTabAlignmentPolicy.collapsedPlaySlotWidth(showsPlay: true, controlHeight: 36, spacing: 8),
            44)
        XCTAssertEqual(
            PlayerShelfTabAlignmentPolicy.collapsedPlaySlotWidth(showsPlay: false, controlHeight: 36, spacing: 8),
            0)
        XCTAssertEqual(
            PlayerShelfTabAlignmentPolicy.resolvedPlaySlotWidth(
                isShelfExpanded: false, showsPlay: true, controlHeight: 36, spacing: 8),
            44)
        XCTAssertEqual(
            PlayerShelfTabAlignmentPolicy.resolvedPlaySlotWidth(
                isShelfExpanded: true, showsPlay: true, controlHeight: 36, spacing: 8),
            0)
        XCTAssertEqual(
            PlayerShelfTabAlignmentPolicy.resolvedPlaySlotWidth(
                isShelfExpanded: true, showsPlay: false, controlHeight: 36, spacing: 8),
            0)
    }

    func testEpisodeIdentityResolvesActivePartWithDetailCIDFallback() {
        let pages = [makePage(cid: 101, page: 1), makePage(cid: 102, page: 2), makePage(cid: 103, page: 3)]
        let detail = makeVideo(bvid: "BV1multi", cid: 102)

        XCTAssertEqual(
            PlayerShelfEpisodeIdentity.current(
                detail: detail, selectedCID: 103, pages: pages, seasonItems: [], pgcItems: []),
            .part(103))
        XCTAssertEqual(
            PlayerShelfEpisodeIdentity.current(
                detail: detail, selectedCID: nil, pages: pages, seasonItems: [], pgcItems: []),
            .part(102))
        XCTAssertTrue(
            PlayerShelfTabAlignmentPolicy.isPageSelected(pageCID: 102, selectedCID: nil, detailCID: 102))
        XCTAssertFalse(
            PlayerShelfTabAlignmentPolicy.isPageSelected(pageCID: 101, selectedCID: nil, detailCID: 102))
        XCTAssertTrue(
            PlayerShelfTabAlignmentPolicy.isPageSelected(pageCID: 103, selectedCID: 103, detailCID: 102))
        XCTAssertNil(
            PlayerShelfEpisodeIdentity.current(
                detail: makeVideo(bvid: "BV1none", cid: nil), selectedCID: 999,
                pages: pages, seasonItems: [], pgcItems: []))
    }

    func testEpisodeIdentityPrioritizesPGCAndCollectionFallback() {
        let pgc1 = makeVideo(bvid: "BV1p1", pgcEpisodeID: 11)
        let pgc2 = makeVideo(bvid: "BV1p2", pgcEpisodeID: 12)
        XCTAssertEqual(
            PlayerShelfEpisodeIdentity.current(
                detail: pgc2, selectedCID: nil, pages: [], seasonItems: [], pgcItems: [pgc1, pgc2]),
            .pgc(12))

        let ep1 = makeVideo(bvid: "BV1s1", cid: 201)
        let ep2 = makeVideo(bvid: "BV1s2", cid: 202)
        XCTAssertEqual(
            PlayerShelfEpisodeIdentity.current(
                detail: ep2, selectedCID: nil, pages: [makePage(cid: 202, page: 1)],
                seasonItems: [ep1, ep2], pgcItems: []),
            .collection("BV1s2"))
    }

    func testFullscreenShelfMotionStateKeepsTransitionsCoherent() {
        var state = FullscreenShelfMotionState()
        XCTAssertEqual(state.phase, .controls)
        XCTAssertFalse(state.controlsLifted)
        XCTAssertFalse(state.isActive)

        state.request(.episodes)
        XCTAssertEqual(state.phase, .opening)
        XCTAssertTrue(state.controlsLifted)
        XCTAssertTrue(state.shelfVisible)
        XCTAssertEqual(state.requestedSection, .episodes)
        XCTAssertEqual(state.displayedSection, .episodes)

        state.complete(.opening)
        XCTAssertEqual(state.phase, .shelf)
        XCTAssertTrue(state.shelfInteractive)

        state.request(.info)
        XCTAssertEqual(state.phase, .switching)
        XCTAssertEqual(state.displayedSection, .info)
        XCTAssertEqual(state.transitionFromSection, .episodes)
        XCTAssertEqual(state.insertionDirection, -1)
        XCTAssertEqual(state.offsetDirection(for: .episodes), 1)
        state.complete(.switching)
        XCTAssertEqual(state.phase, .shelf)
        XCTAssertTrue(state.outgoingSections.isEmpty)

        state.request(nil)
        XCTAssertEqual(state.phase, .closing)
        XCTAssertFalse(state.controlsLifted)
        state.complete(.closing)
        XCTAssertEqual(state.phase, .controls)
        XCTAssertNil(state.displayedSection)
        XCTAssertNil(state.requestedSection)

        state.request(.chapters, immediately: true)
        XCTAssertEqual(state.phase, .shelf)
        XCTAssertEqual(state.displayedSection, .chapters)
        state.request(nil, immediately: true)
        XCTAssertEqual(state.phase, .controls)
    }

    @MainActor func testVisibilityTogglePreservesCoreStateContract() {
        let model = PlayerPlaybackControlsVisibilityModel()
        XCTAssertTrue(model.isVisible)
        XCTAssertEqual(model.opacity, 1)
        XCTAssertTrue(model.acceptsHitTesting)

        model.toggle(showsPlaybackControls: true, isLayoutTransitioning: false)
        XCTAssertEqual(model.opacity, 0)
        XCTAssertFalse(model.acceptsHitTesting)

        model.toggle(showsPlaybackControls: true, isLayoutTransitioning: false)
        XCTAssertTrue(model.isVisible)
        XCTAssertEqual(model.opacity, 1)
        XCTAssertTrue(model.acceptsHitTesting)

        model.hide(animated: false)
        XCTAssertFalse(model.isVisible)
        XCTAssertEqual(model.opacity, 0)
        XCTAssertFalse(model.acceptsHitTesting)
    }

    func testFullscreenTopAndBottomChromeMetricsMatchAcrossDevices() {
        let phoneLandscape = PlayerNativeControlMetrics.adaptive(
            for: CGSize(width: 956, height: 440), horizontalSizeClass: .compact, verticalSizeClass: .compact,
            isFullscreen: true, isLandscapeFullscreen: true)
        let iPadLandscape = PlayerNativeControlMetrics.adaptive(
            for: CGSize(width: 1366, height: 1024), horizontalSizeClass: .regular, verticalSizeClass: .regular,
            isFullscreen: true, isLandscapeFullscreen: true)
        for metrics in [phoneLandscape, iPadLandscape, PlayerNativeControlMetrics.landscape] {
            XCTAssertEqual(metrics.controlHeight, PlayerFullscreenChromeMetricsPolicy.unifiedControlHeight)
            XCTAssertEqual(metrics.iconSize, PlayerFullscreenChromeMetricsPolicy.unifiedIconSize)
            XCTAssertEqual(
                PlayerFullscreenChromeMetricsPolicy.topBarControlHeight(metrics: metrics, isFullscreen: true),
                metrics.controlHeight)
            XCTAssertEqual(
                PlayerFullscreenChromeMetricsPolicy.topBarIconSize(
                    diameter: metrics.controlHeight, metrics: metrics, usesIndependentGlass: true),
                metrics.iconSize)
        }
    }

    func testShelfTabOrderKeepsEpisodesRightmostAndUsesIndependentWhiteActivePill() {
        XCTAssertFalse(PlayerShelfTabAlignmentPolicy.showsInlineCloseButton)
        XCTAssertFalse(PlayerShelfTabAlignmentPolicy.usesOuterTabWrapper)
        XCTAssertTrue(PlayerShelfTabAlignmentPolicy.usesSolidWhiteSelectionPill(isSelected: true))
        XCTAssertFalse(PlayerShelfTabAlignmentPolicy.usesSolidWhiteSelectionPill(isSelected: false))
        XCTAssertEqual(PlayerShelfTabAlignmentPolicy.tabSpacing, 10)
        XCTAssertEqual(PlayerShelfTabAlignmentPolicy.tabToContentSpacing, 16)
        XCTAssertEqual(PlayerShelfTabAlignmentPolicy.cardSpacing, 14)
        XCTAssertEqual(PlayerShelfTabAlignmentPolicy.cardCornerRadius, 14)
        XCTAssertEqual(PlayerShelfTabAlignmentPolicy.cardWidth(for: 126), 224)

        XCTAssertEqual(
            PlayerShelfTabAlignmentPolicy.orderedSections(hasWatching: true, hasChapters: true, hasEpisodes: true),
            [.info, .watching, .chapters, .episodes])
        XCTAssertEqual(
            PlayerShelfTabAlignmentPolicy.orderedSections(hasWatching: false, hasChapters: true, hasEpisodes: true),
            [.info, .chapters, .episodes])
        XCTAssertEqual(
            PlayerShelfTabAlignmentPolicy.orderedSections(hasWatching: true, hasChapters: false, hasEpisodes: true),
            [.info, .watching, .episodes])
        XCTAssertEqual(
            PlayerShelfTabAlignmentPolicy.orderedSections(hasWatching: false, hasChapters: false, hasEpisodes: true),
            [.info, .episodes])
        XCTAssertEqual(
            PlayerShelfTabAlignmentPolicy.orderedSections(hasWatching: true, hasChapters: true, hasEpisodes: false),
            [.info, .watching, .chapters])
        XCTAssertEqual(
            VideoDetailFullscreenShelfSection.allCases.last,
            .episodes)
    }

    @MainActor func testChapterScrollIdentityMatchesTimelineCurrentChapterAndCardID() throws {
        let payload = try JSONDecoder().decode(VideoPlayerSubtitlePayload.self, from: Data(#"""
            {"view_points":[
                {"type":2,"from":0,"to":30,"content":"开场"},
                {"type":2,"from":30,"to":90,"content":"核心内容"},
                {"type":2,"from":90,"to":150,"content":"总结"}
            ]}
            """#.utf8))
        let store = VideoChapterStore()
        store.replace(with: try XCTUnwrap(payload.viewPoints), forCID: 777)
        let timeline = try XCTUnwrap(store.timeline(forCID: 777, duration: 150))
        XCTAssertEqual(timeline.chapters.count, 3)
        let first = timeline.chapters[0]
        let second = timeline.chapters[1]
        let third = timeline.chapters[2]

        XCTAssertEqual(
            PlayerShelfChapterIdentity.current(in: timeline, at: 0),
            PlayerShelfChapterIdentity.id(for: first))
        XCTAssertEqual(
            PlayerShelfChapterIdentity.current(in: timeline, at: 45),
            PlayerShelfChapterIdentity.id(for: second))
        XCTAssertEqual(
            PlayerShelfChapterIdentity.current(in: timeline, at: 120),
            PlayerShelfChapterIdentity.id(for: third))
        XCTAssertNil(PlayerShelfChapterIdentity.current(in: nil, at: 45))
    }

    func testInfoPresentationPolicyBuildsMetadataAndDynamicSpecBadges() {
        let metadata = PlayerShelfInfoPresentationPolicy.metadataLine(
            ownerName: "影视飓风", duration: 605, viewCount: 125_000, pubdate: nil)
        XCTAssertTrue(metadata.contains("影视飓风"))
        XCTAssertTrue(metadata.contains("10:05"))
        XCTAssertTrue(metadata.contains("12.5万观看"))

        let flacAudio = DASHStream(
            id: 30251, url: URL(string: "https://example.invalid/a.m4s")!, backupURLs: [],
            bandwidth: 1_000_000, codecs: "fLaC", codecid: nil,
            width: nil, height: nil, frameRate: nil, mimeType: "audio/mp4", segmentBase: nil)
        let dvVideo = DASHStream(
            id: 126, url: URL(string: "https://example.invalid/v.m4s")!, backupURLs: [],
            bandwidth: 12_000_000, codecs: "dvh1.05.06", codecid: 12,
            width: 3840, height: 2160, frameRate: "60", mimeType: "video/mp4", segmentBase: nil)
        let variant = PlayVariant(
            quality: 126, title: "杜比视界", videoURL: URL(string: "https://example.invalid/v.m4s"),
            audioURL: URL(string: "https://example.invalid/a.m4s"),
            videoStream: dvVideo, audioStream: flacAudio,
            codec: "DV", resolution: "3840x2160", frameRate: "60",
            bandwidth: 12_000_000, isHDR: true, badge: "杜比", dynamicRangeOverride: .dolbyVision)
        let badges = PlayerShelfInfoPresentationPolicy.specBadges(variant: variant, hasSubtitles: true)
        XCTAssertEqual(badges.map(\.label), ["4K", "杜比视界", "60fps", "Hi-Res", "CC"])
        XCTAssertEqual(badges.first?.filled, true)
        XCTAssertEqual(badges.dropFirst().allSatisfy { !$0.filled }, true)

        XCTAssertTrue(PlayerShelfInfoPresentationPolicy.specBadges(variant: nil, hasSubtitles: false).isEmpty)
        XCTAssertEqual(
            PlayerShelfInfoPresentationPolicy.specBadges(variant: nil, hasSubtitles: true).map(\.label),
            ["CC"])
        XCTAssertEqual(PlayerShelfInfoPresentationPolicy.resolvedActionPillWidth(containerWidth: 900), 188)
        XCTAssertEqual(PlayerShelfInfoPresentationPolicy.resolvedActionPillWidth(containerWidth: 500), 136)
        XCTAssertEqual(PlayerShelfInfoPresentationPolicy.descriptionBottomFadeHeight, 18)

        // 2026-12-31 12:00:00 UTC -> compact YYYY-MM-DD, never verbose YYYY年MM月DD日
        let compactMetadata = PlayerShelfInfoPresentationPolicy.metadataLine(
            ownerName: "影视飓风", duration: 605, viewCount: 125_000, pubdate: 1_798_718_400)
        XCTAssertTrue(compactMetadata.contains("2026-12-31"), "expected compact date in \(compactMetadata)")
        XCTAssertFalse(compactMetadata.contains("2026年"), "unexpected verbose date in \(compactMetadata)")
    }

    func testZeroSecondChapterTimestampAndCoverFallback() {
        XCTAssertEqual(BiliFormatters.duration(0), "--:--")
        XCTAssertEqual(BiliFormatters.timestamp(0), "00:00")
        XCTAssertEqual(BiliFormatters.timestamp(142), "02:22")
        XCTAssertEqual(BiliFormatters.timestamp(3742), "1:02:22")
        XCTAssertEqual(BiliFormatters.timestamp(-3), "00:00")
        XCTAssertEqual(BiliFormatters.timestamp(.nan), "00:00")

        let intro = VideoChapterTimeline.Chapter(start: 0, end: 30, title: "引言", imgURL: nil)
        let cover = "//i0.hdslb.com/bfs/archive/cover.jpg"
        XCTAssertTrue(PlayerChapterThumbnailResolution.prefersFallbackCover(for: intro, fallbackCoverURL: cover))
        XCTAssertFalse(PlayerChapterThumbnailResolution.prefersFallbackCover(for: intro, fallbackCoverURL: nil))

        let introWithOfficial = VideoChapterTimeline.Chapter(
            start: 0, end: 30, title: "引言", imgURL: "//i0.hdslb.com/bfs/vp/intro.jpg")
        XCTAssertFalse(
            PlayerChapterThumbnailResolution.prefersFallbackCover(for: introWithOfficial, fallbackCoverURL: cover))

        let middle = VideoChapterTimeline.Chapter(start: 45, end: 90, title: "正文", imgURL: nil)
        XCTAssertFalse(PlayerChapterThumbnailResolution.prefersFallbackCover(for: middle, fallbackCoverURL: cover))
    }
}
