import Combine
import CoreGraphics
import Foundation
import SwiftUI

nonisolated enum InAppMiniPlayerCorner: String, CaseIterable, Codable, Sendable {
    case topLeading
    case topTrailing
    case bottomLeading
    case bottomTrailing
}

nonisolated enum InAppMiniPlayerLayoutPolicy {
    static let edgeMargin: CGFloat = 12
    static let tabBarClearance: CGFloat = 60
    static let phoneDefaultWidth: CGFloat = 184
    static let padDefaultWidth: CGFloat = 260
    static let phoneMaxHeight: CGFloat = 196
    static let padMaxHeight: CGFloat = 260
    static let minAspectRatio: CGFloat = 0.75
    static let maxAspectRatio: CGFloat = 2.1
    static let defaultAspectRatio: CGFloat = 16.0 / 9.0
    static let velocityProjectionFactor: CGFloat = 0.18
    static let swipeDismissVelocityThreshold: CGFloat = 600
    static let swipeDismissTranslationFractionWithVelocity: CGFloat = 0.35
    static let swipeDismissTranslationFractionForce: CGFloat = 0.65

    static func cardSize(
        containerSize: CGSize,
        videoAspectRatio: CGFloat?,
        isPad: Bool,
        scale: CGFloat = 1.0
    ) -> CGSize {
        let rawAspect: CGFloat
        if let videoAspectRatio, videoAspectRatio.isFinite, videoAspectRatio > 0 {
            rawAspect = videoAspectRatio
        } else {
            rawAspect = defaultAspectRatio
        }
        let clampedAspect = min(max(rawAspect, minAspectRatio), maxAspectRatio)
        let clampedScale = min(max(scale, 0.5), 2.0)

        var width = (isPad ? padDefaultWidth : phoneDefaultWidth) * clampedScale
        if containerSize.width > 0 {
            let maxContainerWidth = max(120, containerSize.width - edgeMargin * 2)
            width = min(width, min(maxContainerWidth, max(120, containerSize.width * 0.62)))
        }

        var height = width / clampedAspect
        let baseMaxHeight = (isPad ? padMaxHeight : phoneMaxHeight) * clampedScale
        let heightCap: CGFloat
        if containerSize.height > 0 {
            heightCap = min(baseMaxHeight, max(100, containerSize.height * 0.42))
        } else {
            heightCap = baseMaxHeight
        }
        if height > heightCap {
            height = heightCap
            width = height * clampedAspect
        }

        return CGSize(width: max(width.rounded(), 1), height: max(height.rounded(), 1))
    }

    static func safeBounds(
        containerSize: CGSize,
        safeAreaInsets: EdgeInsets,
        isTabBarVisible: Bool,
        keyboardHeight: CGFloat,
        isPad: Bool = false
    ) -> CGRect {
        let left = max(safeAreaInsets.leading, 0) + edgeMargin
        let right = max(safeAreaInsets.trailing, 0) + edgeMargin
        let top = max(safeAreaInsets.top, 0) + edgeMargin

        let baseBottom = max(safeAreaInsets.bottom, 0)
            + (isTabBarVisible && !isPad ? tabBarClearance : 0)
            + edgeMargin
        let keyboardBottom = max(keyboardHeight, 0) > 0
            ? max(keyboardHeight, 0) + edgeMargin
            : 0
        let bottom = max(baseBottom, keyboardBottom)

        let width = max(0, containerSize.width - left - right)
        let height = max(0, containerSize.height - top - bottom)
        return CGRect(x: left, y: top, width: width, height: height)
    }

    static func centerPoint(
        for corner: InAppMiniPlayerCorner,
        cardSize: CGSize,
        safeBounds: CGRect
    ) -> CGPoint {
        let halfW = cardSize.width / 2
        let halfH = cardSize.height / 2

        let minX: CGFloat
        let maxX: CGFloat
        if cardSize.width >= safeBounds.width {
            minX = safeBounds.midX
            maxX = safeBounds.midX
        } else {
            minX = safeBounds.minX + halfW
            maxX = safeBounds.maxX - halfW
        }

        let minY: CGFloat
        let maxY: CGFloat
        if cardSize.height >= safeBounds.height {
            minY = safeBounds.midY
            maxY = safeBounds.midY
        } else {
            minY = safeBounds.minY + halfH
            maxY = safeBounds.maxY - halfH
        }

        switch corner {
        case .topLeading:
            return CGPoint(x: minX, y: minY)
        case .topTrailing:
            return CGPoint(x: maxX, y: minY)
        case .bottomLeading:
            return CGPoint(x: minX, y: maxY)
        case .bottomTrailing:
            return CGPoint(x: maxX, y: maxY)
        }
    }

    static func projectedPoint(
        from point: CGPoint,
        velocity: CGSize,
        factor: CGFloat = velocityProjectionFactor
    ) -> CGPoint {
        CGPoint(
            x: point.x + velocity.width * factor,
            y: point.y + velocity.height * factor
        )
    }

    static func nearestCorner(
        forProjectedPoint point: CGPoint,
        safeBounds: CGRect
    ) -> InAppMiniPlayerCorner {
        let isLeading = point.x < safeBounds.midX
        let isTop = point.y < safeBounds.midY
        switch (isLeading, isTop) {
        case (true, true): return .topLeading
        case (false, true): return .topTrailing
        case (true, false): return .bottomLeading
        case (false, false): return .bottomTrailing
        }
    }

    static func shouldSwipeDismiss(
        translationX: CGFloat,
        velocityX: CGFloat,
        cardWidth: CGFloat
    ) -> Bool {
        guard cardWidth > 0, translationX.isFinite, velocityX.isFinite else { return false }
        let absTranslation = abs(translationX)
        if absTranslation > cardWidth * swipeDismissTranslationFractionForce {
            return true
        }
        let isOutwardVelocity =
            (translationX > 0 && velocityX > swipeDismissVelocityThreshold)
            || (translationX < 0 && velocityX < -swipeDismissVelocityThreshold)
        return absTranslation > cardWidth * swipeDismissTranslationFractionWithVelocity && isOutwardVelocity
    }
}

@MainActor final class InAppMiniPlayerCoordinator: ObservableObject {
    static let shared = InAppMiniPlayerCoordinator()
    static let cornerDefaultsKey = "cc.bili.inAppMiniPlayer.corner"

    @Published private(set) var activeSession: SystemMiniPlayerCoordinator.RetainedSession?
    @Published var corner: InAppMiniPlayerCorner {
        didSet {
            userDefaults.set(corner.rawValue, forKey: Self.cornerDefaultsKey)
        }
    }
    @Published private(set) var isRestoringToDetail = false
    private(set) var restoringPlayerID: ObjectIdentifier?

    func isRestoring(player: PlayerStateViewModel) -> Bool {
        isRestoringToDetail || restoringPlayerID == ObjectIdentifier(player)
    }

    private let userDefaults: UserDefaults

    var isActive: Bool { activeSession != nil }

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        if let rawValue = userDefaults.string(forKey: Self.cornerDefaultsKey),
            let stored = InAppMiniPlayerCorner(rawValue: rawValue)
        {
            self.corner = stored
        } else {
            self.corner = .bottomTrailing
        }
    }

    func hasRetainedSession(for targetVideo: VideoItem) -> Bool {
        guard let session = activeSession, session.liveRoom == nil else { return false }
        return SystemMiniPlayerCoordinator.matches(session: session, targetVideo: targetVideo)
    }

    @discardableResult
    func begin(with session: SystemMiniPlayerCoordinator.RetainedSession) -> Bool {
        let player = session.playerViewModel
        guard !player.isTerminated else { return false }

        if let existing = activeSession, existing.playerViewModel !== player {
            if existing.recordsPlaybackHistory {
                VideoDetailViewModel.flushPlaybackHistoryProgress(
                    video: existing.video,
                    cid: existing.selectedCID ?? existing.video.cid,
                    resumeTime: existing.playerViewModel.currentTime,
                    libraryStore: existing.libraryStore,
                    api: existing.api
                )
            }
            existing.playerViewModel.stop(reason: .replacedByAnotherPlayer)
            ActivePlaybackCoordinator.shared.deactivate(existing.playerViewModel)
        }

        player.beginSurfaceMigrationHold()
        ActivePlaybackCoordinator.shared.activate(player)
        isRestoringToDetail = false
        restoringPlayerID = nil
        activeSession = session
        return true
    }

    func claimSessionIfMatching(for targetVideo: VideoItem) -> SystemMiniPlayerCoordinator.RetainedSession? {
        guard let session = activeSession,
            session.liveRoom == nil,
            SystemMiniPlayerCoordinator.matches(session: session, targetVideo: targetVideo)
        else { return nil }

        let player = session.playerViewModel
        player.beginSurfaceMigrationHold()
        restoringPlayerID = ObjectIdentifier(player)
        isRestoringToDetail = true
        activeSession = nil
        return session
    }

    func beginRestoreToDetail() {
        guard let session = activeSession else { return }
        restoringPlayerID = ObjectIdentifier(session.playerViewModel)
        isRestoringToDetail = true
    }

    func endRestoreToDetailIfNeeded() {
        isRestoringToDetail = false
        restoringPlayerID = nil
    }

    func prepareForOpeningVideo(_ video: VideoItem) {
        guard let session = activeSession else { return }
        if session.liveRoom != nil || !SystemMiniPlayerCoordinator.matches(session: session, targetVideo: video) {
            close(flushHistory: true)
        }
    }

    func prepareForOpeningLiveRoom(_ room: LiveRoom) {
        guard activeSession != nil else { return }
        close(flushHistory: true)
    }

    func close(flushHistory: Bool = true) {
        guard let session = activeSession else {
            isRestoringToDetail = false
            restoringPlayerID = nil
            return
        }
        activeSession = nil
        isRestoringToDetail = false
        restoringPlayerID = nil

        let player = session.playerViewModel
        if flushHistory && session.recordsPlaybackHistory {
            VideoDetailViewModel.flushPlaybackHistoryProgress(
                video: session.video,
                cid: session.selectedCID ?? session.video.cid,
                resumeTime: player.currentTime,
                libraryStore: session.libraryStore,
                api: session.api
            )
        }
        player.stop(reason: .navigation)
        ActivePlaybackCoordinator.shared.deactivate(player)
    }

    func togglePlayPause() {
        guard let player = activeSession?.playerViewModel, !player.isTerminated else { return }
        player.togglePlayback()
    }

    func replayFromStart() {
        guard let player = activeSession?.playerViewModel, !player.isTerminated else { return }
        player.seek(to: 0)
        player.playFromUserInteraction()
    }

    func toggleMute() {
        guard let player = activeSession?.playerViewModel, !player.isTerminated else { return }
        player.setMuted(!player.isMuted)
    }

    func handleSceneBackground() {
        guard let session = activeSession else { return }
        let player = session.playerViewModel
        guard !player.isTerminated else {
            close(flushHistory: false)
            return
        }
        if session.libraryStore.backgroundPlaybackEnabled {
            player.setBackgroundPlaybackEnabled(true)
        } else {
            let didPause = player.pauseForAppBackground(pausesActivePictureInPicture: false)
            if !didPause && player.isPlaying {
                player.pause()
            }
        }
    }

    #if DEBUG
        func resetForTesting(defaultCorner: InAppMiniPlayerCorner = .bottomTrailing) {
            close(flushHistory: false)
            corner = defaultCorner
            userDefaults.removeObject(forKey: Self.cornerDefaultsKey)
        }
    #endif
}
