import CoreGraphics
import Foundation
import SwiftUI
import UIKit
import XCTest

@testable import bili

final class PlayerEndedOverlayPolicyTests: XCTestCase {
    func testLayoutBreakpointsCoverPhoneAndIPadSizes() {
        let phonePortrait = PlayerEndedOverlayPolicy.layout(
            for: CGSize(width: 390, height: 220),
            horizontalSizeClass: .compact,
            verticalSizeClass: .regular)
        XCTAssertEqual(phonePortrait.mode, .compactSingle)
        XCTAssertEqual(phonePortrait.maxCards, 1)
        XCTAssertEqual(phonePortrait.columns, 1)

        let phoneLandscape = PlayerEndedOverlayPolicy.layout(
            for: CGSize(width: 844, height: 390),
            horizontalSizeClass: .regular,
            verticalSizeClass: .compact)
        XCTAssertEqual(phoneLandscape.mode, .compactWide)
        XCTAssertEqual(phoneLandscape.maxCards, 3)
        XCTAssertEqual(phoneLandscape.columns, 3)

        let phoneSEShort = PlayerEndedOverlayPolicy.layout(
            for: CGSize(width: 667, height: 300),
            horizontalSizeClass: .compact,
            verticalSizeClass: .compact)
        XCTAssertEqual(phoneSEShort.mode, .compactSingle)
        XCTAssertEqual(phoneSEShort.maxCards, 1)
        XCTAssertEqual(phoneSEShort.columns, 1)

        let ipadSplitNarrow = PlayerEndedOverlayPolicy.layout(
            for: CGSize(width: 560, height: 315),
            horizontalSizeClass: .regular,
            verticalSizeClass: .regular)
        XCTAssertEqual(ipadSplitNarrow.mode, .mediumRow)
        XCTAssertEqual(ipadSplitNarrow.maxCards, 2)
        XCTAssertEqual(ipadSplitNarrow.columns, 2)

        let ipadSplitTall = PlayerEndedOverlayPolicy.layout(
            for: CGSize(width: 560, height: 400),
            horizontalSizeClass: .regular,
            verticalSizeClass: .regular)
        XCTAssertEqual(ipadSplitTall.mode, .mediumGrid2x2)
        XCTAssertEqual(ipadSplitTall.maxCards, 4)
        XCTAssertEqual(ipadSplitTall.columns, 2)

        let ipadWideInline = PlayerEndedOverlayPolicy.layout(
            for: CGSize(width: 800, height: 420),
            horizontalSizeClass: .regular,
            verticalSizeClass: .regular)
        XCTAssertEqual(ipadWideInline.mode, .wideGrid3x1)
        XCTAssertEqual(ipadWideInline.maxCards, 3)
        XCTAssertEqual(ipadWideInline.columns, 3)

        let ipadWideTallInline = PlayerEndedOverlayPolicy.layout(
            for: CGSize(width: 820, height: 500),
            horizontalSizeClass: .regular,
            verticalSizeClass: .regular)
        XCTAssertEqual(ipadWideTallInline.mode, .wideGrid3x2)
        XCTAssertEqual(ipadWideTallInline.maxCards, 6)
        XCTAssertEqual(ipadWideTallInline.columns, 3)

        let ipadFullscreen = PlayerEndedOverlayPolicy.layout(
            for: CGSize(width: 1194, height: 834),
            horizontalSizeClass: .regular,
            verticalSizeClass: .regular)
        XCTAssertEqual(ipadFullscreen.mode, .largeGrid)
        XCTAssertEqual(ipadFullscreen.maxCards, 6)
        XCTAssertEqual(ipadFullscreen.columns, 3)
    }

    @MainActor func testLandscapeEndedOverlayUsesDeviceSafeAreaNotPortraitPictureInsets() {
        let size = CGSize(width: 844, height: 390)
        let deviceInsets = UIEdgeInsets(top: 0, left: 59, bottom: 21, right: 59)
        let host = PlayerEndedRecommendationOverlayHost(
            controller: PlayerEndedOverlayController(),
            playerViewportSize: size, deviceSafeAreaInsets: deviceInsets,
            isSuppressed: false, isFullscreen: true, onReplay: {},
            onSelectCandidate: { _ in }, onCancelCountdown: {}, onDismiss: {})
        let portraitPicture = DanmakuVideoViewport.fullscreenContentInsets(
            in: size, videoAspectRatio: 9.0 / 16.0, isPortraitFullscreen: false)
        let safe = host.overlaySafeAreaInsets
        let overlayWidth = size.width - 2 * max(safe.leading, safe.trailing, 20)
        let oldPictureWidth = size.width - 2 * max(portraitPicture.leading, portraitPicture.trailing, 20)
        XCTAssertEqual(host.playerViewportSize, size)
        XCTAssertEqual(safe.leading, 59)
        XCTAssertEqual(safe.trailing, 59)
        XCTAssertEqual(safe.bottom, 21)
        XCTAssertEqual(overlayWidth, 726, accuracy: 0.01)
        XCTAssertEqual(oldPictureWidth, 219.375, accuracy: 0.01)
        XCTAssertGreaterThan(overlayWidth, oldPictureWidth * 3)
        XCTAssertEqual(PlayerEndedOverlayPolicy.layout(
            for: host.playerViewportSize, verticalSizeClass: .compact).columns, 3)
    }

    func testShouldShowSuppressionGuards() {
        XCTAssertTrue(
            PlayerEndedOverlayPolicy.shouldShow(
                isPlaybackEnded: true,
                isDismissedForCurrentEnd: false,
                isAudioOnly: false,
                isPortraitFeedPagingActive: false,
                hasError: false,
                isPictureInPictureActive: false,
                isExternalPlaybackActive: false,
                isScreenLocked: false,
                isBareSurfaceTransitionActive: false,
                isCollapsedChromeActive: false,
                isUserSeeking: false))

        let flags: [(String, Bool)] = [
            ("isPlaybackEnded", PlayerEndedOverlayPolicy.shouldShow(
                isPlaybackEnded: false, isDismissedForCurrentEnd: false, isAudioOnly: false,
                isPortraitFeedPagingActive: false, hasError: false, isPictureInPictureActive: false,
                isExternalPlaybackActive: false, isScreenLocked: false, isBareSurfaceTransitionActive: false,
                isCollapsedChromeActive: false, isUserSeeking: false)),
            ("isDismissedForCurrentEnd", PlayerEndedOverlayPolicy.shouldShow(
                isPlaybackEnded: true, isDismissedForCurrentEnd: true, isAudioOnly: false,
                isPortraitFeedPagingActive: false, hasError: false, isPictureInPictureActive: false,
                isExternalPlaybackActive: false, isScreenLocked: false, isBareSurfaceTransitionActive: false,
                isCollapsedChromeActive: false, isUserSeeking: false)),
            ("isAudioOnly", PlayerEndedOverlayPolicy.shouldShow(
                isPlaybackEnded: true, isDismissedForCurrentEnd: false, isAudioOnly: true,
                isPortraitFeedPagingActive: false, hasError: false, isPictureInPictureActive: false,
                isExternalPlaybackActive: false, isScreenLocked: false, isBareSurfaceTransitionActive: false,
                isCollapsedChromeActive: false, isUserSeeking: false)),
            ("isPortraitFeedPagingActive", PlayerEndedOverlayPolicy.shouldShow(
                isPlaybackEnded: true, isDismissedForCurrentEnd: false, isAudioOnly: false,
                isPortraitFeedPagingActive: true, hasError: false, isPictureInPictureActive: false,
                isExternalPlaybackActive: false, isScreenLocked: false, isBareSurfaceTransitionActive: false,
                isCollapsedChromeActive: false, isUserSeeking: false)),
            ("hasError", PlayerEndedOverlayPolicy.shouldShow(
                isPlaybackEnded: true, isDismissedForCurrentEnd: false, isAudioOnly: false,
                isPortraitFeedPagingActive: false, hasError: true, isPictureInPictureActive: false,
                isExternalPlaybackActive: false, isScreenLocked: false, isBareSurfaceTransitionActive: false,
                isCollapsedChromeActive: false, isUserSeeking: false)),
            ("isPictureInPictureActive", PlayerEndedOverlayPolicy.shouldShow(
                isPlaybackEnded: true, isDismissedForCurrentEnd: false, isAudioOnly: false,
                isPortraitFeedPagingActive: false, hasError: false, isPictureInPictureActive: true,
                isExternalPlaybackActive: false, isScreenLocked: false, isBareSurfaceTransitionActive: false,
                isCollapsedChromeActive: false, isUserSeeking: false)),
            ("isExternalPlaybackActive", PlayerEndedOverlayPolicy.shouldShow(
                isPlaybackEnded: true, isDismissedForCurrentEnd: false, isAudioOnly: false,
                isPortraitFeedPagingActive: false, hasError: false, isPictureInPictureActive: false,
                isExternalPlaybackActive: true, isScreenLocked: false, isBareSurfaceTransitionActive: false,
                isCollapsedChromeActive: false, isUserSeeking: false)),
            ("isScreenLocked", PlayerEndedOverlayPolicy.shouldShow(
                isPlaybackEnded: true, isDismissedForCurrentEnd: false, isAudioOnly: false,
                isPortraitFeedPagingActive: false, hasError: false, isPictureInPictureActive: false,
                isExternalPlaybackActive: false, isScreenLocked: true, isBareSurfaceTransitionActive: false,
                isCollapsedChromeActive: false, isUserSeeking: false)),
            ("isBareSurfaceTransitionActive", PlayerEndedOverlayPolicy.shouldShow(
                isPlaybackEnded: true, isDismissedForCurrentEnd: false, isAudioOnly: false,
                isPortraitFeedPagingActive: false, hasError: false, isPictureInPictureActive: false,
                isExternalPlaybackActive: false, isScreenLocked: false, isBareSurfaceTransitionActive: true,
                isCollapsedChromeActive: false, isUserSeeking: false)),
            ("isCollapsedChromeActive", PlayerEndedOverlayPolicy.shouldShow(
                isPlaybackEnded: true, isDismissedForCurrentEnd: false, isAudioOnly: false,
                isPortraitFeedPagingActive: false, hasError: false, isPictureInPictureActive: false,
                isExternalPlaybackActive: false, isScreenLocked: false, isBareSurfaceTransitionActive: false,
                isCollapsedChromeActive: true, isUserSeeking: false)),
            ("isUserSeeking", PlayerEndedOverlayPolicy.shouldShow(
                isPlaybackEnded: true, isDismissedForCurrentEnd: false, isAudioOnly: false,
                isPortraitFeedPagingActive: false, hasError: false, isPictureInPictureActive: false,
                isExternalPlaybackActive: false, isScreenLocked: false, isBareSurfaceTransitionActive: false,
                isCollapsedChromeActive: false, isUserSeeking: true)),
        ]
        for (name, result) in flags {
            XCTAssertFalse(result, "Expected shouldShow to be false when \(name) blocks display")
        }
    }

    @MainActor func testCandidateBuilderPrioritizesNextPageAndFiltersVisitedRelated() {
        let p1 = VideoPage(cid: 11, page: 1, part: "第一部分", duration: 60, dimension: nil)
        let p2 = VideoPage(cid: 22, page: 2, part: "第二部分", duration: 90, dimension: nil)
        let current = makeVideo(bvid: "BV1CUR", aid: 100, cid: 11, pages: [p1, p2])
        let visited = makeVideo(bvid: "BV1VIS", aid: 200, cid: 201)
        let rel1 = makeVideo(bvid: "BV1REL1", aid: 201, cid: 202)
        let rel1Dup = makeVideo(bvid: "BV1REL1", aid: 201, cid: 202)
        let rel2 = makeVideo(bvid: "BV1REL2", aid: 202, cid: 203)

        let candidates = PlayerEndedOverlayCandidateBuilder.build(
            detail: current,
            selectedCID: 11,
            pgcSeasonInfo: nil,
            relatedVideos: [current, visited, rel1, rel1Dup, rel2],
            visitedKeys: [VideoListenQueueBuilder.contentKey(for: visited)],
            nextAction: .selectPage(p2),
            maxCount: 6)

        XCTAssertEqual(candidates.count, 3)
        XCTAssertEqual(candidates[0].badge, "下一P")
        XCTAssertEqual(candidates[0].title, "第二部分")
        if case .page(let cid, let pageNumber, _, _) = candidates[0].target {
            XCTAssertEqual(cid, 22)
            XCTAssertEqual(pageNumber, 2)
        } else {
            XCTFail("Expected page target at slot 0")
        }
        XCTAssertEqual(candidates[1].id, "bvid:bv1rel1")
        XCTAssertEqual(candidates[2].id, "bvid:bv1rel2")
    }

    @MainActor func testCandidateBuilderPlacesNextUgcSeasonEpisodeAtSlotZero() throws {
        let seasonJSON = """
            {
              "id": 9001,
              "title": "合集",
              "sections": [
                {
                  "id": 1,
                  "title": "正片",
                  "episodes": [
                    { "id": 1, "aid": 501, "bvid": "BV1EP1", "cid": 5011, "title": "第1集", "duration": 120 },
                    { "id": 2, "aid": 502, "bvid": "BV1EP2", "cid": 5021, "title": "第2集", "duration": 150 }
                  ]
                }
              ]
            }
            """
        let season = try JSONDecoder().decode(UgcSeason.self, from: Data(seasonJSON.utf8))
        let ep1 = makeVideo(bvid: "BV1EP1", aid: 501, cid: 5011, ugcSeason: season)
        let ep2 = try XCTUnwrap(season.episodes.last?.videoItem(in: season))
        let rel = makeVideo(bvid: "BV1REL", aid: 600, cid: 6001)

        let candidates = PlayerEndedOverlayCandidateBuilder.build(
            detail: ep1,
            selectedCID: 5011,
            pgcSeasonInfo: nil,
            relatedVideos: [ep2, rel],
            nextAction: .selectUgcSeasonEpisode(ep2))

        XCTAssertEqual(candidates.count, 2)
        XCTAssertEqual(candidates[0].badge, "下一集")
        XCTAssertEqual(candidates[0].title, "第2集")
        XCTAssertEqual(candidates[1].id, "bvid:bv1rel")
    }

    @MainActor func testCandidateBuilderForPgcNeverAppendsUgcRelatedVideos() throws {
        let seasonJSON = """
            {
              "season_id": 777,
              "title": "测试番剧",
              "episodes": [
                { "id": 1, "ep_id": 1, "aid": 701, "bvid": "BV1PGC1", "cid": 7011, "title": "1", "long_title": "第一话" },
                { "id": 2, "ep_id": 2, "aid": 702, "bvid": "BV1PGC2", "cid": 7021, "title": "2", "long_title": "第二话" },
                { "id": 3, "ep_id": 3, "aid": 703, "bvid": "BV1PGC3", "cid": 7031, "title": "3", "long_title": "第三话" }
              ]
            }
            """
        let season = try JSONDecoder().decode(PgcSeasonInfo.self, from: Data(seasonJSON.utf8))
        let ep1 = try XCTUnwrap(season.allPlayableEpisodes.first?.videoItem(in: season))
        let ep2 = try XCTUnwrap(season.allPlayableEpisodes[1].videoItem(in: season))
        let randomUgc = makeVideo(bvid: "BV1RANDOM", aid: 999, cid: 9991)

        let candidates = PlayerEndedOverlayCandidateBuilder.build(
            detail: ep1,
            selectedCID: ep1.cid,
            pgcSeasonInfo: season,
            relatedVideos: [randomUgc],
            nextAction: .selectPgcEpisode(ep2))

        XCTAssertEqual(candidates.count, 2)
        XCTAssertEqual(candidates[0].badge, "下一集")
        XCTAssertEqual(candidates[0].title, "2 第二话")
        XCTAssertEqual(candidates[1].title, "3 第三话")
        XCTAssertFalse(candidates.contains(where: { $0.title == randomUgc.title }))
    }

    @MainActor func testControllerCountdownFiresOnce() async {
        let controller = PlayerEndedOverlayController()
        let video = makeVideo(bvid: "BV1NEXT", aid: 10, cid: 11)
        let candidate = PlayerEndedOverlayCandidate(
            id: "bvid:bv1next",
            title: video.title,
            target: .relatedVideo(video))
        var fireCount = 0

        controller.startCountdown(
            target: candidate,
            candidates: [candidate],
            totalSeconds: 2,
            tickNanoseconds: 20_000_000
        ) {
            fireCount += 1
        }

        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while fireCount == 0 && ContinuousClock.now < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        try? await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(fireCount, 1)
        XCTAssertEqual(controller.mode, .hidden)
    }

    @MainActor func testControllerCancelCountdownKeepsRecommendationsAndPreventsAutoAdvance() async {
        let controller = PlayerEndedOverlayController()
        let video = makeVideo(bvid: "BV1NEXT", aid: 10, cid: 11)
        let candidate = PlayerEndedOverlayCandidate(
            id: "bvid:bv1next",
            title: video.title,
            target: .relatedVideo(video))
        var fireCount = 0

        controller.startCountdown(
            target: candidate,
            candidates: [candidate],
            totalSeconds: 2,
            tickNanoseconds: 20_000_000
        ) {
            fireCount += 1
        }
        controller.cancelCountdown()

        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(fireCount, 0)
        XCTAssertEqual(controller.mode, .recommendations(candidates: [candidate], caption: nil))
    }

    @MainActor func testControllerDismissStaysHiddenUntilReset() {
        let controller = PlayerEndedOverlayController()
        let video = makeVideo(bvid: "BV1NEXT", aid: 10, cid: 11)
        let candidate = PlayerEndedOverlayCandidate(
            id: "bvid:bv1next",
            title: video.title,
            target: .relatedVideo(video))

        controller.showRecommendations(candidates: [candidate], caption: "播放完成")
        controller.dismiss()
        XCTAssertEqual(controller.mode, .hidden)
        XCTAssertTrue(controller.isDismissedForCurrentEnd)

        controller.reset()
        XCTAssertEqual(controller.mode, .hidden)
        XCTAssertFalse(controller.isDismissedForCurrentEnd)
    }

    @MainActor func testIPadThreeCardInlineOverlayVerticallyCentered() async throws {
        let size = CGSize(width: 800, height: 420)
        let frame = try await measureOverlayContentFrame(
            playerSize: size,
            candidateCount: 3)
        XCTAssertGreaterThan(frame.height, 80, "Expected non-zero rendered content height")
        XCTAssertLessThan(frame.height, size.height - 40, "Expected 3-card row to fit comfortably inside 800x420")
        XCTAssertEqual(frame.midY, size.height / 2, accuracy: 8, "3-card iPad inline overlay should be vertically centered")
        XCTAssertGreaterThan(frame.minY, 40, "3-card iPad inline overlay must not stick to top padding")
        XCTAssertEqual(frame.midX, size.width / 2, accuracy: 4, "3-card iPad inline overlay should be horizontally centered")
    }

    @MainActor func testIPadFullscreenThreeAndSixCardOverlayVerticallyCentered() async throws {
        let size = CGSize(width: 1194, height: 834)
        let threeCardFrame = try await measureOverlayContentFrame(
            playerSize: size,
            candidateCount: 3)
        XCTAssertEqual(
            threeCardFrame.midY, size.height / 2, accuracy: 8,
            "3-card iPad fullscreen overlay should be vertically centered")
        XCTAssertGreaterThan(threeCardFrame.minY, 150, "3-card iPad fullscreen overlay must not stick near top edge")

        let sixCardFrame = try await measureOverlayContentFrame(
            playerSize: size,
            candidateCount: 6)
        XCTAssertEqual(
            sixCardFrame.midY, size.height / 2, accuracy: 8,
            "6-card iPad fullscreen overlay should be vertically centered")
        XCTAssertGreaterThan(sixCardFrame.minY, 60, "6-card iPad fullscreen overlay must not stick near top edge")
    }

    @MainActor func testIPadTwoCardPartialRowStaysCentered() async throws {
        let size = CGSize(width: 800, height: 420)
        let frame = try await measureOverlayContentFrame(
            playerSize: size,
            candidateCount: 2)
        XCTAssertEqual(frame.midY, size.height / 2, accuracy: 8, "2-card partial row should be vertically centered")
        XCTAssertEqual(frame.midX, size.width / 2, accuracy: 4, "2-card partial row should be horizontally centered")
    }

    func testHeaderActionPolicySeparatesFullscreenAndEmbeddedControls() {
        XCTAssertTrue(
            PlayerEndedOverlayHeaderActionPolicy.showsLeadingBackButton(
                isFullscreen: true, hasExitFullscreen: true))
        XCTAssertFalse(
            PlayerEndedOverlayHeaderActionPolicy.showsLeadingBackButton(
                isFullscreen: true, hasExitFullscreen: false))
        XCTAssertFalse(
            PlayerEndedOverlayHeaderActionPolicy.showsLeadingBackButton(
                isFullscreen: false, hasExitFullscreen: true))
        XCTAssertFalse(
            PlayerEndedOverlayHeaderActionPolicy.showsLeadingBackButton(
                isFullscreen: false, hasExitFullscreen: false))
        XCTAssertEqual(
            PlayerEndedOverlayHeaderActionPolicy.trailingAction(
                isFullscreen: true, hasExitFullscreen: true),
            .dismiss)
        XCTAssertEqual(
            PlayerEndedOverlayHeaderActionPolicy.trailingAction(
                isFullscreen: true, hasExitFullscreen: false),
            .dismiss)
        XCTAssertEqual(
            PlayerEndedOverlayHeaderActionPolicy.trailingAction(
                isFullscreen: false, hasExitFullscreen: true),
            .dismiss)
        XCTAssertEqual(
            PlayerEndedOverlayHeaderActionPolicy.trailingAction(
                isFullscreen: false, hasExitFullscreen: false),
            .dismiss)
    }

    @MainActor private func measureOverlayContentFrame(
        playerSize: CGSize,
        safeAreaInsets: EdgeInsets = EdgeInsets(),
        candidateCount: Int
    ) async throws -> CGRect {
        let candidates = (0..<candidateCount).map { idx in
            let video = makeVideo(bvid: "BV1END\(idx)", aid: 1000 + idx, cid: 2000 + idx)
            return PlayerEndedOverlayCandidate(
                id: "bvid:bv1end\(idx)",
                title: "测试推荐视频标题 \(idx + 1)",
                subtitle: "测试UP主",
                durationSeconds: 180 + idx * 30,
                viewCount: 12_345 + idx * 1000,
                target: .relatedVideo(video))
        }
        var reportedFrame: CGRect = .zero
        let overlay = PlayerEndedRecommendationOverlay(
            mode: .recommendations(candidates: candidates, caption: "播放完成"),
            isLoadingCandidates: false,
            playerSize: playerSize,
            safeAreaInsets: safeAreaInsets,
            onReplay: {},
            onSelectCandidate: { _ in },
            onCancelCountdown: {},
            onDismiss: {},
            onContentFrameChange: { reportedFrame = $0 }
        )
        .frame(width: playerSize.width, height: playerSize.height)

        let window = UIWindow(frame: CGRect(origin: .zero, size: playerSize))
        let host = UIHostingController(rootView: overlay)
        host.view.frame = CGRect(origin: .zero, size: playerSize)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()

        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while reportedFrame.height <= 1 && ContinuousClock.now < deadline {
            host.view.layoutIfNeeded()
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        window.isHidden = true
        window.rootViewController = nil
        return reportedFrame
    }

    private func makeVideo(
        bvid: String,
        aid: Int,
        cid: Int,
        pages: [VideoPage]? = nil,
        ugcSeason: UgcSeason? = nil
    ) -> VideoItem {
        VideoItem(
            bvid: bvid,
            aid: aid,
            title: "Video \(bvid)",
            pic: nil,
            desc: nil,
            duration: 120,
            pubdate: nil,
            owner: VideoOwner(mid: 1, name: "Tester", face: nil),
            stat: VideoStat(view: 1234, danmaku: nil, reply: nil, like: nil, coin: nil, favorite: nil),
            cid: cid,
            pages: pages,
            dimension: nil,
            ugcSeason: ugcSeason)
    }
}
