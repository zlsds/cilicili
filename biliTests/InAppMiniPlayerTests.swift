import AVFoundation
import AVKit
import SwiftUI
import UIKit
import XCTest

@testable import bili

@MainActor final class InAppMiniPlayerTests: XCTestCase {
    private var suiteName: String!
    private var userDefaults: UserDefaults!
    private var libraryStore: LibraryStore!
    private var sessionStore: SessionStore!
    private var api: BiliAPIClient!
    private var coordinator: InAppMiniPlayerCoordinator!

    override func setUp() {
        super.setUp()
        MainActor.assumeIsolated {
            suiteName = "cc.bili.tests.InAppMiniPlayer.\(UUID().uuidString)"
            userDefaults = UserDefaults(suiteName: suiteName)!
            libraryStore = LibraryStore(userDefaults: userDefaults)
            sessionStore = SessionStore(
                keychain: KeychainStore.inMemory(service: "cc.bili.tests.inAppMini.\(UUID().uuidString)")
            )
            api = BiliAPIClient(
                session: URLSession(configuration: .ephemeral),
                sessionStore: sessionStore,
                libraryStore: libraryStore,
                homeRecommendDiagnosticsStore: .shared
            )
            coordinator = InAppMiniPlayerCoordinator(userDefaults: userDefaults)
            InAppMiniPlayerCoordinator.shared.resetForTesting()
            SystemMiniPlayerCoordinator.shared.resetForTesting()
        }
    }

    override func tearDown() {
        MainActor.assumeIsolated {
            coordinator.resetForTesting()
            InAppMiniPlayerCoordinator.shared.resetForTesting()
            SystemMiniPlayerCoordinator.shared.resetForTesting()
            userDefaults.removePersistentDomain(forName: suiteName)
            coordinator = nil
            api = nil
            sessionStore = nil
            libraryStore = nil
            userDefaults = nil
            suiteName = nil
        }
        super.tearDown()
    }

    // MARK: - Layout Policy

    func testCardSizeLandscapePhoneAndPad() {
        let phone = InAppMiniPlayerLayoutPolicy.cardSize(
            containerSize: CGSize(width: 402, height: 874),
            videoAspectRatio: 16.0 / 9.0,
            isPad: false
        )
        XCTAssertEqual(phone.width, 184, accuracy: 1)
        XCTAssertEqual(phone.height, 104, accuracy: 1)

        let pad = InAppMiniPlayerLayoutPolicy.cardSize(
            containerSize: CGSize(width: 1024, height: 1366),
            videoAspectRatio: 16.0 / 9.0,
            isPad: true
        )
        XCTAssertEqual(pad.width, 260, accuracy: 1)
        XCTAssertEqual(pad.height, 146, accuracy: 1)
    }

    func testCardSizeClampsPortraitAndUltraWideAspectRatios() {
        let portrait = InAppMiniPlayerLayoutPolicy.cardSize(
            containerSize: CGSize(width: 402, height: 874),
            videoAspectRatio: 0.3,
            isPad: false
        )
        XCTAssertLessThanOrEqual(portrait.height, InAppMiniPlayerLayoutPolicy.phoneMaxHeight + 0.5)
        XCTAssertEqual(portrait.width / portrait.height, 0.75, accuracy: 0.02)

        let ultraWide = InAppMiniPlayerLayoutPolicy.cardSize(
            containerSize: CGSize(width: 402, height: 874),
            videoAspectRatio: 3.5,
            isPad: false
        )
        XCTAssertEqual(ultraWide.width / ultraWide.height, 2.1, accuracy: 0.05)
    }

    func testCardSizeRespectsScaleAndSmallContainer() {
        let scaled = InAppMiniPlayerLayoutPolicy.cardSize(
            containerSize: CGSize(width: 1024, height: 768),
            videoAspectRatio: 16.0 / 9.0,
            isPad: false,
            scale: 1.2
        )
        XCTAssertEqual(scaled.width, (184 * 1.2).rounded(), accuracy: 1)

        let narrow = InAppMiniPlayerLayoutPolicy.cardSize(
            containerSize: CGSize(width: 260, height: 400),
            videoAspectRatio: 16.0 / 9.0,
            isPad: true
        )
        XCTAssertLessThanOrEqual(narrow.width, 260 - InAppMiniPlayerLayoutPolicy.edgeMargin * 2)
    }

    func testSafeBoundsAccountsForTabBarAndKeyboard() {
        let insets = EdgeInsets(top: 59, leading: 0, bottom: 34, trailing: 0)
        let size = CGSize(width: 402, height: 874)

        let withTabBar = InAppMiniPlayerLayoutPolicy.safeBounds(
            containerSize: size,
            safeAreaInsets: insets,
            isTabBarVisible: true,
            keyboardHeight: 0,
            isPad: false,
            isCompactWidth: true
        )
        let withoutTabBar = InAppMiniPlayerLayoutPolicy.safeBounds(
            containerSize: size,
            safeAreaInsets: insets,
            isTabBarVisible: false,
            keyboardHeight: 0,
            isPad: false,
            isCompactWidth: true
        )
        XCTAssertGreaterThanOrEqual(
            InAppMiniPlayerLayoutPolicy.phoneTopClearance, 44,
            "Phone top clearance must clear navigation bar above hardware safe area"
        )
        XCTAssertGreaterThanOrEqual(
            InAppMiniPlayerLayoutPolicy.padTopClearance, 56,
            "iPad top clearance must clear floating top TabBar above hardware safe area"
        )
        XCTAssertEqual(withTabBar.minX, 12, accuracy: 0.5)
        XCTAssertEqual(withTabBar.minY, 59 + InAppMiniPlayerLayoutPolicy.phoneTopClearance, accuracy: 0.5)
        XCTAssertEqual(
            withoutTabBar.maxY - withTabBar.maxY,
            InAppMiniPlayerLayoutPolicy.tabBarClearance - InAppMiniPlayerLayoutPolicy.verticalHiddenChromeMargin,
            accuracy: 0.5
        )
        XCTAssertEqual(
            size.height - withTabBar.maxY,
            34 + InAppMiniPlayerLayoutPolicy.tabBarClearance,
            accuracy: 0.5
        )

        let withKeyboard = InAppMiniPlayerLayoutPolicy.safeBounds(
            containerSize: size,
            safeAreaInsets: insets,
            isTabBarVisible: true,
            keyboardHeight: 336,
            isPad: false,
            isCompactWidth: true
        )
        XCTAssertEqual(size.height - withKeyboard.maxY, 336 + InAppMiniPlayerLayoutPolicy.edgeMargin, accuracy: 0.5)
    }

    func testSafeBoundsIPadCompactAndRegularTabBarClearance() {
        let insets = EdgeInsets(top: 24, leading: 0, bottom: 20, trailing: 0)
        let regularSize = CGSize(width: 1024, height: 1366)
        let regularBounds = InAppMiniPlayerLayoutPolicy.safeBounds(
            containerSize: regularSize,
            safeAreaInsets: insets,
            isTabBarVisible: true,
            keyboardHeight: 0,
            isPad: true,
            isCompactWidth: false
        )
        XCTAssertEqual(regularBounds.minY, 24 + InAppMiniPlayerLayoutPolicy.padTopClearance, accuracy: 0.5)
        XCTAssertEqual(
            regularSize.height - regularBounds.maxY,
            20 + InAppMiniPlayerLayoutPolicy.padBottomTabBarClearance,
            accuracy: 0.5
        )

        let compactSize = CGSize(width: 375, height: 1024)
        let compactBounds = InAppMiniPlayerLayoutPolicy.safeBounds(
            containerSize: compactSize,
            safeAreaInsets: insets,
            isTabBarVisible: true,
            keyboardHeight: 0,
            isPad: true,
            isCompactWidth: true
        )
        XCTAssertEqual(compactBounds.minY, 24 + InAppMiniPlayerLayoutPolicy.phoneTopClearance, accuracy: 0.5)
        XCTAssertEqual(
            compactSize.height - compactBounds.maxY,
            20 + InAppMiniPlayerLayoutPolicy.padBottomTabBarClearance,
            accuracy: 0.5
        )

        let hiddenTabBarBounds = InAppMiniPlayerLayoutPolicy.safeBounds(
            containerSize: regularSize,
            safeAreaInsets: insets,
            isTabBarVisible: false,
            keyboardHeight: 0,
            isPad: true,
            isCompactWidth: false
        )
        XCTAssertEqual(hiddenTabBarBounds.minY, 24 + InAppMiniPlayerLayoutPolicy.phoneTopClearance, accuracy: 0.5)
        XCTAssertEqual(
            regularSize.height - hiddenTabBarBounds.maxY,
            20 + InAppMiniPlayerLayoutPolicy.verticalHiddenChromeMargin,
            accuracy: 0.5
        )
    }

    func testClampedDragCenterYRubberBandsTopAndBottom() {
        let safe = CGRect(x: 12, y: 111, width: 378, height: 661)
        let cardHeight: CGFloat = 104
        let minY = safe.minY + cardHeight / 2
        let maxY = safe.maxY - cardHeight / 2

        XCTAssertEqual(
            InAppMiniPlayerLayoutPolicy.clampedDragCenterY(rawCenterY: 400, cardHeight: cardHeight, safeBounds: safe),
            400,
            accuracy: 0.01
        )
        let clampedTop = InAppMiniPlayerLayoutPolicy.clampedDragCenterY(
            rawCenterY: minY - 100,
            cardHeight: cardHeight,
            safeBounds: safe
        )
        XCTAssertEqual(
            clampedTop,
            minY - 100 * InAppMiniPlayerLayoutPolicy.verticalRubberBandFactor,
            accuracy: 0.01
        )
        let clampedBottom = InAppMiniPlayerLayoutPolicy.clampedDragCenterY(
            rawCenterY: maxY + 100,
            cardHeight: cardHeight,
            safeBounds: safe
        )
        XCTAssertEqual(
            clampedBottom,
            maxY + 100 * InAppMiniPlayerLayoutPolicy.verticalRubberBandFactor,
            accuracy: 0.01
        )
        XCTAssertEqual(
            InAppMiniPlayerLayoutPolicy.clampedDragCenterY(rawCenterY: 100, cardHeight: 900, safeBounds: safe),
            safe.midY,
            accuracy: 0.01
        )
    }

    func testCenterPointAllFourCorners() {
        let safe = CGRect(x: 12, y: 71, width: 378, height: 697)
        let card = CGSize(width: 184, height: 104)

        let tl = InAppMiniPlayerLayoutPolicy.centerPoint(for: .topLeading, cardSize: card, safeBounds: safe)
        let tr = InAppMiniPlayerLayoutPolicy.centerPoint(for: .topTrailing, cardSize: card, safeBounds: safe)
        let bl = InAppMiniPlayerLayoutPolicy.centerPoint(for: .bottomLeading, cardSize: card, safeBounds: safe)
        let br = InAppMiniPlayerLayoutPolicy.centerPoint(for: .bottomTrailing, cardSize: card, safeBounds: safe)

        XCTAssertEqual(tl, CGPoint(x: 12 + 92, y: 71 + 52))
        XCTAssertEqual(tr, CGPoint(x: 390 - 92, y: 71 + 52))
        XCTAssertEqual(bl, CGPoint(x: 12 + 92, y: 768 - 52))
        XCTAssertEqual(br, CGPoint(x: 390 - 92, y: 768 - 52))
    }

    func testNearestCornerWithVelocityProjection() {
        let safe = CGRect(x: 12, y: 71, width: 378, height: 697)

        XCTAssertEqual(
            InAppMiniPlayerLayoutPolicy.nearestCorner(forProjectedPoint: CGPoint(x: 50, y: 120), safeBounds: safe),
            .topLeading
        )
        XCTAssertEqual(
            InAppMiniPlayerLayoutPolicy.nearestCorner(forProjectedPoint: CGPoint(x: 350, y: 120), safeBounds: safe),
            .topTrailing
        )
        XCTAssertEqual(
            InAppMiniPlayerLayoutPolicy.nearestCorner(forProjectedPoint: CGPoint(x: 50, y: 700), safeBounds: safe),
            .bottomLeading
        )
        XCTAssertEqual(
            InAppMiniPlayerLayoutPolicy.nearestCorner(forProjectedPoint: CGPoint(x: 350, y: 700), safeBounds: safe),
            .bottomTrailing
        )

        let projected = InAppMiniPlayerLayoutPolicy.projectedPoint(
            from: CGPoint(x: safe.midX - 40, y: safe.midY + 40),
            velocity: CGSize(width: 600, height: 0)
        )
        XCTAssertEqual(
            InAppMiniPlayerLayoutPolicy.nearestCorner(forProjectedPoint: projected, safeBounds: safe),
            .bottomTrailing
        )
    }

    func testShouldSwipeDismissUsesPhysicalScreenEdgeNotTranslation() {
        let containerWidth: CGFloat = 393
        let cardWidth: CGFloat = 184

        // Moving from right corner (x≈289) to left corner (x≈104) or vice versa must NEVER dismiss,
        // even with a strong flick velocity.
        XCTAssertFalse(
            InAppMiniPlayerLayoutPolicy.shouldSwipeDismiss(
                releasedCenterX: 104, velocityX: -1500, containerWidth: containerWidth, cardWidth: cardWidth
            )
        )
        XCTAssertFalse(
            InAppMiniPlayerLayoutPolicy.shouldSwipeDismiss(
                releasedCenterX: 289, velocityX: 1500, containerWidth: containerWidth, cardWidth: cardWidth
            )
        )
        XCTAssertFalse(
            InAppMiniPlayerLayoutPolicy.shouldSwipeDismiss(
                releasedCenterX: 10, velocityX: -500, containerWidth: containerWidth, cardWidth: cardWidth
            )
        )

        // Slightly past edge without outward velocity springs back.
        XCTAssertFalse(
            InAppMiniPlayerLayoutPolicy.shouldSwipeDismiss(
                releasedCenterX: -10, velocityX: -100, containerWidth: containerWidth, cardWidth: cardWidth
            )
        )
        XCTAssertFalse(
            InAppMiniPlayerLayoutPolicy.shouldSwipeDismiss(
                releasedCenterX: containerWidth + 10, velocityX: 100, containerWidth: containerWidth, cardWidth: cardWidth
            )
        )
        // Past edge with inward recovery flick springs back.
        XCTAssertFalse(
            InAppMiniPlayerLayoutPolicy.shouldSwipeDismiss(
                releasedCenterX: -10, velocityX: 300, containerWidth: containerWidth, cardWidth: cardWidth
            )
        )
        XCTAssertFalse(
            InAppMiniPlayerLayoutPolicy.shouldSwipeDismiss(
                releasedCenterX: containerWidth + 10, velocityX: -300, containerWidth: containerWidth, cardWidth: cardWidth
            )
        )

        // Past edge with outward velocity >= 200 dismisses.
        XCTAssertTrue(
            InAppMiniPlayerLayoutPolicy.shouldSwipeDismiss(
                releasedCenterX: -1, velocityX: -200, containerWidth: containerWidth, cardWidth: cardWidth
            )
        )
        XCTAssertTrue(
            InAppMiniPlayerLayoutPolicy.shouldSwipeDismiss(
                releasedCenterX: containerWidth + 1, velocityX: 200, containerWidth: containerWidth, cardWidth: cardWidth
            )
        )

        // Pushed well past screen edge dismisses even at zero velocity.
        XCTAssertTrue(
            InAppMiniPlayerLayoutPolicy.shouldSwipeDismiss(
                releasedCenterX: -cardWidth * 0.25 - 1, velocityX: 0, containerWidth: containerWidth, cardWidth: cardWidth
            )
        )
        XCTAssertTrue(
            InAppMiniPlayerLayoutPolicy.shouldSwipeDismiss(
                releasedCenterX: containerWidth + cardWidth * 0.25 + 1, velocityX: 0, containerWidth: containerWidth, cardWidth: cardWidth
            )
        )

        // Invalid dimensions or non-finite inputs never dismiss.
        XCTAssertFalse(
            InAppMiniPlayerLayoutPolicy.shouldSwipeDismiss(
                releasedCenterX: -100, velocityX: -500, containerWidth: 0, cardWidth: cardWidth
            )
        )
        XCTAssertFalse(
            InAppMiniPlayerLayoutPolicy.shouldSwipeDismiss(
                releasedCenterX: .nan, velocityX: -500, containerWidth: containerWidth, cardWidth: cardWidth
            )
        )
    }

    // MARK: - Coordinator Lifecycle & Matching

    func testCornerPersistence() {
        XCTAssertEqual(coordinator.corner, .bottomTrailing)
        coordinator.corner = .topLeading
        let reloaded = InAppMiniPlayerCoordinator(userDefaults: userDefaults)
        XCTAssertEqual(reloaded.corner, .topLeading)
    }

    func testBeginClaimAndMatchingSession() {
        let video = makeVideo(bvid: "BV1InAppMiniA", cid: 101)
        let otherVideo = makeVideo(bvid: "BV1InAppMiniB", cid: 202)
        let (player, engine) = makePlayer(video: video)
        let session = makeSession(video: video, cid: 101, player: player)

        XCTAssertTrue(coordinator.begin(with: session))
        XCTAssertTrue(coordinator.isActive)
        XCTAssertTrue(coordinator.hasRetainedSession(for: video))
        XCTAssertFalse(coordinator.hasRetainedSession(for: otherVideo))

        let differentCIDVideo = makeVideo(bvid: "BV1InAppMiniA", cid: 999)
        XCTAssertFalse(coordinator.hasRetainedSession(for: differentCIDVideo))

        let restoreToken = coordinator.beginRestoreToDetail()
        XCTAssertNotNil(restoreToken)
        XCTAssertTrue(coordinator.isRestoringToDetail)

        let claimed = coordinator.claimSessionIfMatching(for: video)
        XCTAssertNotNil(claimed)
        XCTAssertTrue(claimed?.playerViewModel === player)
        XCTAssertFalse(coordinator.isActive)
        XCTAssertTrue(coordinator.isRestoring(player: player))
        XCTAssertEqual(coordinator.restoringToken, restoreToken)
        coordinator.endRestoreToDetailIfNeeded(token: restoreToken)
        XCTAssertFalse(coordinator.isRestoring(player: player))
        XCTAssertFalse(coordinator.isRestoringToDetail)
        XCTAssertFalse(player.isTerminated)
        XCTAssertEqual(engine.stopCallCount, 0)
        XCTAssertEqual(engine.pauseCallCount, 0)
    }

    func testIsRestoringIsScopedToMatchingPlayerOnly() {
        let videoA = makeVideo(bvid: "BV1ScopeA", cid: 1)
        let videoB = makeVideo(bvid: "BV1ScopeB", cid: 2)
        let (playerA, _) = makePlayer(video: videoA)
        let (playerB, _) = makePlayer(video: videoB)

        XCTAssertTrue(coordinator.begin(with: makeSession(video: videoA, cid: 1, player: playerA)))
        let token = coordinator.beginRestoreToDetail()
        XCTAssertNotNil(token)
        XCTAssertTrue(coordinator.isRestoringToDetail)
        XCTAssertTrue(coordinator.isRestoring(player: playerA))
        XCTAssertFalse(coordinator.isRestoring(player: playerB))

        coordinator.completeRestoreToDetail(for: playerA)
        XCTAssertFalse(coordinator.isRestoring(player: playerA))
        XCTAssertFalse(coordinator.isRestoring(player: playerB))
        XCTAssertFalse(coordinator.isRestoringToDetail)
    }

    func testEventDrivenCompleteRestoreAndStaleTokenSafety() {
        let videoA = makeVideo(bvid: "BV1TokenA", cid: 10)
        let videoB = makeVideo(bvid: "BV1TokenB", cid: 20)
        let (playerA, _) = makePlayer(video: videoA)
        let (playerB, _) = makePlayer(video: videoB)

        XCTAssertTrue(coordinator.begin(with: makeSession(video: videoA, cid: 10, player: playerA)))
        let tokenA = coordinator.beginRestoreToDetail()
        XCTAssertNotNil(tokenA)

        // Unrelated player completion must not clear restore state.
        coordinator.completeRestoreToDetail(for: playerB)
        XCTAssertTrue(coordinator.isRestoring(player: playerA))
        XCTAssertEqual(coordinator.restoringToken, tokenA)

        // Matching player completion clears immediately.
        coordinator.completeRestoreToDetail(for: playerA)
        XCTAssertFalse(coordinator.isRestoringToDetail)
        XCTAssertNil(coordinator.restoringToken)

        // Stale or nil tokens must never clear a newer restore.
        XCTAssertTrue(coordinator.begin(with: makeSession(video: videoB, cid: 20, player: playerB)))
        let tokenB = coordinator.beginRestoreToDetail()
        XCTAssertNotNil(tokenB)
        XCTAssertNotEqual(tokenA, tokenB)

        coordinator.endRestoreToDetailIfNeeded(token: nil)
        XCTAssertTrue(coordinator.isRestoring(player: playerB))

        coordinator.endRestoreToDetailIfNeeded(token: tokenA)
        XCTAssertTrue(coordinator.isRestoring(player: playerB))

        coordinator.endRestoreToDetailIfNeeded(token: tokenB)
        XCTAssertFalse(coordinator.isRestoring(player: playerB))
        XCTAssertFalse(coordinator.isRestoringToDetail)
    }

    func testHandoffToInAppMiniPlayerRollsBackWhenBeginFails() {
        let video = makeVideo(bvid: "BV1Rollback", cid: 77)
        let (player, engine) = makePlayer(video: video)
        let detailVM = VideoDetailViewModel(
            seedVideo: video,
            api: api,
            libraryStore: libraryStore,
            sessionStore: sessionStore,
            sponsorBlockService: SponsorBlockService()
        )
        let variant = PlayVariant(
            quality: 80,
            title: "1080P",
            videoURL: URL(string: "https://example.com/v.m4s"),
            audioURL: URL(string: "https://example.com/a.m4s"),
            videoStream: nil,
            audioStream: nil,
            codec: "AVC",
            resolution: nil,
            frameRate: "30",
            bandwidth: 2_000_000,
            isHDR: false,
            badge: nil
        )
        detailVM.playVariants = [variant]
        detailVM.selectedPlayVariant = variant
        detailVM.state = .loaded
        detailVM.playURLState = .loaded
        detailVM.installStablePlayerViewModel(
            player,
            variant: variant,
            resumeCandidate: PlaybackResumeCandidate(time: 0, sourceTitle: "test", reason: "test", cid: 77),
            resumeTime: 0,
            playbackRate: .x10,
            shouldAutoplay: true,
            playbackHandoffSource: nil
        )
        player.play()

        InAppMiniPlayerCoordinator.shared.shouldAllowBeginForTesting = { _ in false }
        let didHandoff = detailVM.handoffToInAppMiniPlayer()

        XCTAssertFalse(didHandoff)
        XCTAssertFalse(detailVM.didTransferToSystemMiniPlayer)
        XCTAssertFalse(detailVM.isPlaybackInvalidatedForNavigation)
        XCTAssertTrue(detailVM.stablePlayerViewModel === player)
        XCTAssertFalse(player.isTerminated)
        XCTAssertEqual(engine.stopCallCount, 0)
        XCTAssertFalse(InAppMiniPlayerCoordinator.shared.isActive)
    }

    func testPrepareForOpeningVideoKeepsMatchAndClosesMismatch() {
        let video = makeVideo(bvid: "BV1OpenKeep", cid: 11)
        let other = makeVideo(bvid: "BV1OpenOther", cid: 22)
        let (player, engine) = makePlayer(video: video)
        let session = makeSession(video: video, cid: 11, player: player)

        XCTAssertTrue(coordinator.begin(with: session))
        coordinator.prepareForOpeningVideo(video)
        XCTAssertTrue(coordinator.isActive)
        XCTAssertFalse(player.isTerminated)
        XCTAssertEqual(engine.stopCallCount, 0)

        coordinator.prepareForOpeningVideo(other)
        XCTAssertFalse(coordinator.isActive)
        XCTAssertTrue(player.isTerminated)
        XCTAssertEqual(engine.stopCallCount, 1)
    }

    func testPrepareForOpeningLiveRoomClosesActiveSession() {
        let video = makeVideo(bvid: "BV1CloseOnLive", cid: 33)
        let (player, engine) = makePlayer(video: video)
        let session = makeSession(video: video, cid: 33, player: player)
        let room = LiveRoom(
            roomID: 12345,
            title: "Test Live",
            uname: "Host",
            uid: 99,
            face: nil,
            cover: "https://example.com/live.jpg",
            keyframe: nil,
            online: 100,
            areaName: "Chat",
            parentAreaName: "Ent",
            liveStatus: 1
        )

        XCTAssertTrue(coordinator.begin(with: session))
        coordinator.prepareForOpeningLiveRoom(room)
        XCTAssertFalse(coordinator.isActive)
        XCTAssertTrue(player.isTerminated)
        XCTAssertEqual(engine.stopCallCount, 1)
    }

    func testBeginReplacesPreviousSessionAndStopsOldPlayer() {
        let videoA = makeVideo(bvid: "BV1ReplaceA", cid: 1)
        let videoB = makeVideo(bvid: "BV1ReplaceB", cid: 2)
        let (playerA, engineA) = makePlayer(video: videoA)
        let (playerB, engineB) = makePlayer(video: videoB)

        XCTAssertTrue(coordinator.begin(with: makeSession(video: videoA, cid: 1, player: playerA)))
        XCTAssertTrue(coordinator.begin(with: makeSession(video: videoB, cid: 2, player: playerB)))

        XCTAssertTrue(playerA.isTerminated)
        XCTAssertEqual(engineA.stopCallCount, 1)
        XCTAssertFalse(playerB.isTerminated)
        XCTAssertEqual(engineB.stopCallCount, 0)
        XCTAssertTrue(coordinator.hasRetainedSession(for: videoB))
        XCTAssertFalse(coordinator.hasRetainedSession(for: videoA))
    }

    func testSceneBackgroundRespectsBackgroundPlaybackSetting() {
        libraryStore.setBackgroundPlaybackEnabled(false)
        let video = makeVideo(bvid: "BV1BgPause", cid: 55)
        let (player, engine) = makePlayer(video: video)
        XCTAssertTrue(coordinator.begin(with: makeSession(video: video, cid: 55, player: player)))

        coordinator.handleSceneBackground()
        XCTAssertGreaterThanOrEqual(engine.pauseCallCount, 1)

        engine.play()
        libraryStore.setBackgroundPlaybackEnabled(true)
        let pausesBefore = engine.pauseCallCount
        coordinator.handleSceneBackground()
        XCTAssertEqual(engine.pauseCallCount, pausesBefore)
        XCTAssertTrue(engine.isPlaying)
    }

    // MARK: - Helpers

    private func makeVideo(bvid: String, cid: Int) -> VideoItem {
        VideoItem(
            bvid: bvid,
            aid: 1000 + cid,
            title: "Test \(bvid)",
            pic: nil,
            desc: nil,
            duration: 120,
            pubdate: nil,
            owner: nil,
            stat: nil,
            cid: cid,
            pages: [VideoPage(cid: cid, page: 1, part: "P1", duration: 120, dimension: nil)],
            dimension: VideoDimension(width: 1920, height: 1080, rotate: 0)
        )
    }

    private func makePlayer(video: VideoItem) -> (PlayerStateViewModel, StubInAppMiniPlayerRenderingEngine) {
        let engine = StubInAppMiniPlayerRenderingEngine()
        let player = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/v.m4s"),
            audioURL: URL(string: "https://example.com/a.m4s"),
            title: video.title,
            referer: "https://www.bilibili.com/video/\(video.bvid)",
            durationHint: 120,
            startupResumePolicy: .immediate,
            playbackContentMode: .video,
            engine: engine
        )
        player.play()
        return (player, engine)
    }

    private func makeSession(
        video: VideoItem,
        cid: Int,
        player: PlayerStateViewModel
    ) -> SystemMiniPlayerCoordinator.RetainedSession {
        SystemMiniPlayerCoordinator.RetainedSession(
            video: video,
            selectedCID: cid,
            playVariants: [],
            selectedPlayVariant: nil,
            currentPlayURLData: nil,
            isDanmakuEnabled: true,
            hasResolvedDetailMetadata: true,
            stablePlayerIdentity: video.bvid,
            playerViewModel: player,
            recordsPlaybackHistory: false,
            api: api,
            libraryStore: libraryStore
        )
    }

    func testDockPositionAllowsFreeVerticalYWithEdgeMagnetismAndFastFlickBypass() {
        let safeBounds = CGRect(x: 12, y: 71, width: 366, height: 671)
        let cardSize = CGSize(width: 184, height: 104)
        let minY = safeBounds.minY + cardSize.height / 2
        let maxY = safeBounds.maxY - cardSize.height / 2

        let midDock = InAppMiniPlayerLayoutPolicy.dockPosition(
            forProjectedPoint: CGPoint(x: 80, y: safeBounds.midY),
            velocity: .zero,
            cardSize: cardSize,
            safeBounds: safeBounds
        )
        XCTAssertEqual(midDock.edge, .leading)
        XCTAssertEqual(midDock.verticalFraction, 0.5, accuracy: 0.01)

        let topMagnet = InAppMiniPlayerLayoutPolicy.dockPosition(
            forProjectedPoint: CGPoint(x: 340, y: minY + 18),
            velocity: CGSize(width: 0, height: 80),
            cardSize: cardSize,
            safeBounds: safeBounds
        )
        XCTAssertEqual(topMagnet.edge, .trailing)
        XCTAssertEqual(topMagnet.verticalFraction, 0, accuracy: 0.0001)

        let bottomMagnet = InAppMiniPlayerLayoutPolicy.dockPosition(
            forProjectedPoint: CGPoint(x: 340, y: maxY - 20),
            velocity: CGSize(width: 0, height: 120),
            cardSize: cardSize,
            safeBounds: safeBounds
        )
        XCTAssertEqual(bottomMagnet.edge, .trailing)
        XCTAssertEqual(bottomMagnet.verticalFraction, 1, accuracy: 0.0001)

        let fastFlick = InAppMiniPlayerLayoutPolicy.dockPosition(
            forProjectedPoint: CGPoint(x: 340, y: minY + 18),
            velocity: CGSize(width: 0, height: 420),
            cardSize: cardSize,
            safeBounds: safeBounds
        )
        XCTAssertEqual(fastFlick.edge, .trailing)
        XCTAssertGreaterThan(fastFlick.verticalFraction, 0)
        XCTAssertLessThan(fastFlick.verticalFraction, 0.1)
    }

    @MainActor
    func testCoordinatorPersistsDockPositionAndSyncsWithCorner() {
        let suiteName = "InAppMiniPlayerTests.dockPosition.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let coordinator = InAppMiniPlayerCoordinator(userDefaults: defaults)
        coordinator.dockPosition = InAppMiniPlayerDockPosition(edge: .leading, verticalFraction: 0.35)
        XCTAssertEqual(coordinator.corner, .topLeading)

        let restored = InAppMiniPlayerCoordinator(userDefaults: defaults)
        XCTAssertEqual(restored.dockPosition.edge, .leading)
        XCTAssertEqual(restored.dockPosition.verticalFraction, 0.35, accuracy: 0.0001)
        XCTAssertEqual(restored.corner, .topLeading)

        restored.corner = .bottomTrailing
        XCTAssertEqual(restored.dockPosition.edge, .trailing)
        XCTAssertEqual(restored.dockPosition.verticalFraction, 1.0, accuracy: 0.0001)
    }

    func testMergedSafeAreaInsetsPreservesWindowEdgesWhenProxyIsPartial() {
        let partialProxy = EdgeInsets(top: 0, leading: 59, bottom: 0, trailing: 0)
        let windowInsets = EdgeInsets(top: 59, leading: 0, bottom: 34, trailing: 59)
        let merged = InAppMiniPlayerLayoutPolicy.mergedSafeAreaInsets(proxy: partialProxy, window: windowInsets)
        XCTAssertEqual(merged.top, 59, accuracy: 0.001)
        XCTAssertEqual(merged.leading, 59, accuracy: 0.001)
        XCTAssertEqual(merged.bottom, 34, accuracy: 0.001)
        XCTAssertEqual(merged.trailing, 59, accuracy: 0.001)

        var dock = InAppMiniPlayerDockPosition(edge: .leading, verticalFraction: 0.3)
        dock.verticalFraction = .nan
        XCTAssertEqual(dock.verticalFraction, 0.5, accuracy: 0.0001)
        dock.verticalFraction = 2.4
        XCTAssertEqual(dock.verticalFraction, 1.0, accuracy: 0.0001)
        dock.verticalFraction = -0.3
        XCTAssertEqual(dock.verticalFraction, 0.0, accuracy: 0.0001)
    }
}

@MainActor private final class StubInAppMiniPlayerRenderingEngine: PlayerRenderingEngine {
    private(set) var hasMedia = true
    private(set) var isPlaying = false
    private(set) var playCallCount = 0
    private(set) var stopCallCount = 0
    private(set) var pauseCallCount = 0
    var playbackErrorMessage: String? { nil }
    var needsMediaRecovery: Bool { false }
    var lastFailureReason: HLSBridgeFailureReason? { nil }
    var supportsPictureInPicture = false
    var canHandOffToSystemPictureInPicture = false
    var isPictureInPictureActive = false
    var keepsPictureInPictureActiveOnStopRequest = false
    var usesNativePlaybackControls: Bool { false }
    var diagnostics: PlayerEngineDiagnostics { .empty }
    var presentationSize: CGSize { CGSize(width: 1920, height: 1080) }
    var volume: Float = 1
    var isMuted = false
    var onPlaybackStateChange: (@MainActor (PlayerEnginePlaybackState) -> Void)?
    var onPlaybackIntentChange: (@MainActor (Bool) -> Void)?
    var onLoadingProgressChange: (@MainActor (Double) -> Void)?
    var onFirstFrame: (@MainActor (TimeInterval) -> Void)?

    func attachSurface(_: UIView) {}
    func detachSurface(_: UIView) {}
    func refreshSurfaceLayout() {}
    func recoverSurface() {}
    func setViewModel(_: PlayerStateViewModel?) {}
    func setVideoGravity(_: AVLayerVideoGravity) {}
    func attachNativePlaybackController(_: AVPlayerViewController) {}
    func detachNativePlaybackController(_: AVPlayerViewController) {}
    func prepare(source _: PlayerStreamSource) async throws {
        hasMedia = true
        onPlaybackStateChange?(.ready)
    }
    func play() {
        playCallCount += 1
        isPlaying = true
        onPlaybackIntentChange?(true)
        onPlaybackStateChange?(.playing)
        onFirstFrame?(12)
    }
    func pause() {
        pauseCallCount += 1
        isPlaying = false
        onPlaybackIntentChange?(false)
        onPlaybackStateChange?(.paused)
    }
    func pauseForAppBackground() { pause() }
    func pauseForNavigation() { pause() }
    func suspendForNavigation() { pause() }
    func stop() {
        stopCallCount += 1
        hasMedia = false
        isPlaying = false
    }
    func setPlaybackRate(_: Double) {}
    func setPreferredPeakBitRate(_: Double?) {}
    func setVolume(_ volume: Float) { self.volume = volume }
    func setMuted(_ isMuted: Bool) { self.isMuted = isMuted }
    func setTemporaryAudioSuppressed(_: Bool) {}
    func setPictureInPictureEnabled(_: Bool) {}
    func seek(toTime time: TimeInterval) -> TimeInterval? { time }
    func seekToLiveEdge() -> TimeInterval? { nil }
    func seek(toProgress progress: Double, duration: TimeInterval?) -> TimeInterval? {
        guard let duration else { return nil }
        return progress * duration
    }
    func seek(by interval: TimeInterval, from currentTime: TimeInterval, duration _: TimeInterval?) -> TimeInterval? {
        max(currentTime + interval, 0)
    }
    func seekAfterUserScrub(toProgress progress: Double, duration: TimeInterval?) async -> TimeInterval? {
        seek(toProgress: progress, duration: duration)
    }
    func snapshot(durationHint: TimeInterval?) -> PlayerPlaybackSnapshot {
        PlayerPlaybackSnapshot(
            currentTime: 12,
            renderedVideoTime: 12,
            requiresRenderedVideoTimeForRecovery: false,
            duration: durationHint ?? 120,
            isPlaying: isPlaying,
            isSeekable: true,
            bufferedRanges: [],
            bufferObservationAvailable: true
        )
    }
    func recoveryBufferSnapshot() -> PlayerPlaybackSnapshot? { snapshot(durationHint: 120) }
    func currentVideoFrameImage() -> UIImage? { nil }
    func currentRenderedVideoTime() -> TimeInterval? { 12 }
    func currentSurfaceSnapshotImage() -> UIImage? { nil }
    func pictureInPictureContentSource() -> AVPictureInPictureController.ContentSource? { nil }
    func togglePictureInPicture() { isPictureInPictureActive.toggle() }
    func stopPictureInPictureIfNeeded() {
        if !keepsPictureInPictureActiveOnStopRequest { isPictureInPictureActive = false }
    }
    func invalidatePictureInPicturePlaybackState() {}
}
