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
            isPad: false
        )
        let withoutTabBar = InAppMiniPlayerLayoutPolicy.safeBounds(
            containerSize: size,
            safeAreaInsets: insets,
            isTabBarVisible: false,
            keyboardHeight: 0,
            isPad: false
        )
        XCTAssertEqual(withTabBar.minX, 12, accuracy: 0.5)
        XCTAssertEqual(withTabBar.minY, 59 + 12, accuracy: 0.5)
        XCTAssertEqual(withoutTabBar.maxY - withTabBar.maxY, InAppMiniPlayerLayoutPolicy.tabBarClearance, accuracy: 0.5)

        let withKeyboard = InAppMiniPlayerLayoutPolicy.safeBounds(
            containerSize: size,
            safeAreaInsets: insets,
            isTabBarVisible: true,
            keyboardHeight: 336,
            isPad: false
        )
        XCTAssertEqual(size.height - withKeyboard.maxY, 336 + 12, accuracy: 0.5)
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

    func testShouldSwipeDismissThresholds() {
        let width: CGFloat = 184

        XCTAssertFalse(InAppMiniPlayerLayoutPolicy.shouldSwipeDismiss(translationX: 40, velocityX: 100, cardWidth: width))
        XCTAssertTrue(InAppMiniPlayerLayoutPolicy.shouldSwipeDismiss(translationX: 70, velocityX: 700, cardWidth: width))
        XCTAssertTrue(InAppMiniPlayerLayoutPolicy.shouldSwipeDismiss(translationX: -70, velocityX: -700, cardWidth: width))
        XCTAssertFalse(InAppMiniPlayerLayoutPolicy.shouldSwipeDismiss(translationX: 70, velocityX: -700, cardWidth: width))
        XCTAssertTrue(InAppMiniPlayerLayoutPolicy.shouldSwipeDismiss(translationX: 125, velocityX: 0, cardWidth: width))
        XCTAssertTrue(InAppMiniPlayerLayoutPolicy.shouldSwipeDismiss(translationX: -125, velocityX: 0, cardWidth: width))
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

        coordinator.beginRestoreToDetail()
        XCTAssertTrue(coordinator.isRestoringToDetail)

        let claimed = coordinator.claimSessionIfMatching(for: video)
        XCTAssertNotNil(claimed)
        XCTAssertTrue(claimed?.playerViewModel === player)
        XCTAssertFalse(coordinator.isActive)
        XCTAssertTrue(coordinator.isRestoring(player: player))
        coordinator.endRestoreToDetailIfNeeded()
        XCTAssertFalse(coordinator.isRestoring(player: player))
        XCTAssertFalse(coordinator.isRestoringToDetail)
        XCTAssertFalse(player.isTerminated)
        XCTAssertEqual(engine.stopCallCount, 0)
        XCTAssertEqual(engine.pauseCallCount, 0)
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
