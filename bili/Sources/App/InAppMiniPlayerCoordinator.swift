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

nonisolated enum InAppMiniPlayerHorizontalEdge: String, CaseIterable, Codable, Sendable {
    case leading
    case trailing
}

nonisolated struct InAppMiniPlayerDockPosition: Equatable, Codable, Sendable {
    var edge: InAppMiniPlayerHorizontalEdge
    var verticalFraction: CGFloat {
        didSet {
            let clamped = Self.normalizedVerticalFraction(verticalFraction)
            if verticalFraction != clamped {
                verticalFraction = clamped
            }
        }
    }

    init(edge: InAppMiniPlayerHorizontalEdge, verticalFraction: CGFloat) {
        self.edge = edge
        self.verticalFraction = Self.normalizedVerticalFraction(verticalFraction)
    }

    private static func normalizedVerticalFraction(_ value: CGFloat) -> CGFloat {
        value.isFinite ? min(max(value, 0), 1) : 0.5
    }

    var nearestCorner: InAppMiniPlayerCorner {
        switch (edge, verticalFraction < 0.5) {
        case (.leading, true): return .topLeading
        case (.trailing, true): return .topTrailing
        case (.leading, false): return .bottomLeading
        case (.trailing, false): return .bottomTrailing
        }
    }

    static func from(corner: InAppMiniPlayerCorner) -> InAppMiniPlayerDockPosition {
        switch corner {
        case .topLeading: return InAppMiniPlayerDockPosition(edge: .leading, verticalFraction: 0)
        case .topTrailing: return InAppMiniPlayerDockPosition(edge: .trailing, verticalFraction: 0)
        case .bottomLeading: return InAppMiniPlayerDockPosition(edge: .leading, verticalFraction: 1)
        case .bottomTrailing: return InAppMiniPlayerDockPosition(edge: .trailing, verticalFraction: 1)
        }
    }
}

nonisolated enum InAppMiniPlayerLayoutPolicy {
    static let edgeMargin: CGFloat = 12
    static let tabBarClearance: CGFloat = 68
    static let phoneTopClearance: CGFloat = 52
    static let padTopClearance: CGFloat = 64
    static let padBottomTabBarClearance: CGFloat = 68
    static let verticalHiddenChromeMargin: CGFloat = 16
    static let verticalRubberBandFactor: CGFloat = 0.22
    static let snapSpringResponse: Double = 0.34
    static let snapSpringDampingFraction: Double = 0.86
    static let phoneDefaultWidth: CGFloat = 184
    static let padDefaultWidth: CGFloat = 260
    static let phoneMaxHeight: CGFloat = 196
    static let padMaxHeight: CGFloat = 260
    static let minAspectRatio: CGFloat = 0.75
    static let maxAspectRatio: CGFloat = 2.1
    static let defaultAspectRatio: CGFloat = 16.0 / 9.0
    static let velocityProjectionFactor: CGFloat = 0.16
    static let verticalEdgeMagnetismDistance: CGFloat = 24
    static let verticalEdgeMagnetismMaxVelocity: CGFloat = 300
    static let swipeDismissOutwardVelocityThreshold: CGFloat = 200
    static let swipeDismissOffscreenFraction: CGFloat = 0.25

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

    static func mergedSafeAreaInsets(proxy: EdgeInsets, window: EdgeInsets?) -> EdgeInsets {
        guard let window else { return proxy }
        return EdgeInsets(
            top: max(proxy.top, window.top),
            leading: max(proxy.leading, window.leading),
            bottom: max(proxy.bottom, window.bottom),
            trailing: max(proxy.trailing, window.trailing)
        )
    }

    static func safeBounds(
        containerSize: CGSize,
        safeAreaInsets: EdgeInsets,
        isTabBarVisible: Bool,
        keyboardHeight: CGFloat,
        isPad: Bool = false,
        isCompactWidth: Bool = false
    ) -> CGRect {
        let left = max(safeAreaInsets.leading, 0) + edgeMargin
        let right = max(safeAreaInsets.trailing, 0) + edgeMargin
        let topClearance = (isPad && isTabBarVisible && !isCompactWidth)
            ? padTopClearance
            : phoneTopClearance
        let top = max(safeAreaInsets.top, 0) + topClearance

        let bottomClearance: CGFloat
        if isTabBarVisible {
            bottomClearance = isPad ? padBottomTabBarClearance : tabBarClearance
        } else {
            bottomClearance = verticalHiddenChromeMargin
        }
        let baseBottom = max(safeAreaInsets.bottom, 0) + bottomClearance
        let keyboardBottom = max(keyboardHeight, 0) > 0
            ? max(keyboardHeight, 0) + edgeMargin
            : 0
        let bottom = max(baseBottom, keyboardBottom)

        let width = max(0, containerSize.width - left - right)
        let height = max(0, containerSize.height - top - bottom)
        return CGRect(x: left, y: top, width: width, height: height)
    }

    static func rubberBandClamp(
        _ value: CGFloat,
        min minValue: CGFloat,
        max maxValue: CGFloat,
        factor: CGFloat = verticalRubberBandFactor
    ) -> CGFloat {
        guard minValue <= maxValue else { return (minValue + maxValue) / 2 }
        if value < minValue {
            return minValue - (minValue - value) * factor
        }
        if value > maxValue {
            return maxValue + (value - maxValue) * factor
        }
        return value
    }

    static func clampedDragCenterY(
        rawCenterY: CGFloat,
        cardHeight: CGFloat,
        safeBounds: CGRect,
        rubberBandFactor: CGFloat = verticalRubberBandFactor
    ) -> CGFloat {
        let halfH = cardHeight / 2
        if cardHeight >= safeBounds.height {
            return safeBounds.midY
        }
        let minY = safeBounds.minY + halfH
        let maxY = safeBounds.maxY - halfH
        return rubberBandClamp(rawCenterY, min: minY, max: maxY, factor: rubberBandFactor)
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

    static func centerPoint(
        for dockPosition: InAppMiniPlayerDockPosition,
        cardSize: CGSize,
        safeBounds: CGRect
    ) -> CGPoint {
        let halfW = cardSize.width / 2
        let halfH = cardSize.height / 2

        let x: CGFloat
        if cardSize.width >= safeBounds.width {
            x = safeBounds.midX
        } else {
            x = dockPosition.edge == .leading
                ? safeBounds.minX + halfW
                : safeBounds.maxX - halfW
        }

        let y: CGFloat
        if cardSize.height >= safeBounds.height {
            y = safeBounds.midY
        } else {
            let minY = safeBounds.minY + halfH
            let maxY = safeBounds.maxY - halfH
            let clampedFraction = dockPosition.verticalFraction.isFinite
                ? min(max(dockPosition.verticalFraction, 0), 1)
                : 0.5
            y = minY + (maxY - minY) * clampedFraction
        }

        return CGPoint(x: x, y: y)
    }

    static func dockPosition(
        forProjectedPoint point: CGPoint,
        velocity: CGSize,
        cardSize: CGSize,
        safeBounds: CGRect
    ) -> InAppMiniPlayerDockPosition {
        let edge: InAppMiniPlayerHorizontalEdge = point.x < safeBounds.midX ? .leading : .trailing
        guard cardSize.height < safeBounds.height else {
            return InAppMiniPlayerDockPosition(edge: edge, verticalFraction: 0.5)
        }

        let halfH = cardSize.height / 2
        let minY = safeBounds.minY + halfH
        let maxY = safeBounds.maxY - halfH
        let span = maxY - minY
        guard span > 0 else {
            return InAppMiniPlayerDockPosition(edge: edge, verticalFraction: 0.5)
        }

        let rawY = point.y.isFinite ? point.y : safeBounds.midY
        let clampedY = min(max(rawY, minY), maxY)
        let allowsMagnetism = velocity.height.isFinite && abs(velocity.height) < verticalEdgeMagnetismMaxVelocity

        let topDistance = clampedY - minY
        let bottomDistance = maxY - clampedY
        let fraction: CGFloat
        if allowsMagnetism && topDistance <= verticalEdgeMagnetismDistance && topDistance <= bottomDistance {
            fraction = 0
        } else if allowsMagnetism && bottomDistance <= verticalEdgeMagnetismDistance {
            fraction = 1
        } else {
            fraction = topDistance / span
        }

        return InAppMiniPlayerDockPosition(edge: edge, verticalFraction: fraction)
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
        releasedCenterX: CGFloat,
        velocityX: CGFloat,
        containerWidth: CGFloat,
        cardWidth: CGFloat
    ) -> Bool {
        guard containerWidth > 0, cardWidth > 0,
              releasedCenterX.isFinite, velocityX.isFinite
        else { return false }
        if releasedCenterX < -cardWidth * swipeDismissOffscreenFraction {
            return true
        }
        if releasedCenterX > containerWidth + cardWidth * swipeDismissOffscreenFraction {
            return true
        }
        if releasedCenterX < 0 && velocityX <= -swipeDismissOutwardVelocityThreshold {
            return true
        }
        if releasedCenterX > containerWidth && velocityX >= swipeDismissOutwardVelocityThreshold {
            return true
        }
        return false
    }
}

@MainActor final class InAppMiniPlayerCoordinator: ObservableObject {
    static let shared = InAppMiniPlayerCoordinator()
    static let cornerDefaultsKey = "cc.bili.inAppMiniPlayer.corner"
    static let dockEdgeDefaultsKey = "cc.bili.inAppMiniPlayer.dockEdge"
    static let verticalFractionDefaultsKey = "cc.bili.inAppMiniPlayer.verticalFraction"

    private var isSyncingPosition = false

    @Published private(set) var activeSession: SystemMiniPlayerCoordinator.RetainedSession?
    @Published var corner: InAppMiniPlayerCorner {
        didSet {
            userDefaults.set(corner.rawValue, forKey: Self.cornerDefaultsKey)
            guard !isSyncingPosition else { return }
            isSyncingPosition = true
            defer { isSyncingPosition = false }
            let synced = InAppMiniPlayerDockPosition.from(corner: corner)
            if dockPosition != synced {
                dockPosition = synced
            }
        }
    }
    @Published var dockPosition: InAppMiniPlayerDockPosition {
        didSet {
            userDefaults.set(dockPosition.edge.rawValue, forKey: Self.dockEdgeDefaultsKey)
            userDefaults.set(Double(dockPosition.verticalFraction), forKey: Self.verticalFractionDefaultsKey)
            guard !isSyncingPosition else { return }
            isSyncingPosition = true
            defer { isSyncingPosition = false }
            let nearest = dockPosition.nearestCorner
            if corner != nearest {
                corner = nearest
            }
        }
    }
    @Published private(set) var restoringPlayerID: ObjectIdentifier?
    @Published private(set) var restoringToken: UUID?

    var isRestoringToDetail: Bool { restoringPlayerID != nil }

    func isRestoring(player: PlayerStateViewModel) -> Bool {
        restoringPlayerID == ObjectIdentifier(player)
    }

    #if DEBUG
        var shouldAllowBeginForTesting: ((SystemMiniPlayerCoordinator.RetainedSession) -> Bool)?
    #endif

    private let userDefaults: UserDefaults

    var isActive: Bool { activeSession != nil }

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        let storedCorner: InAppMiniPlayerCorner
        if let rawValue = userDefaults.string(forKey: Self.cornerDefaultsKey),
            let stored = InAppMiniPlayerCorner(rawValue: rawValue)
        {
            storedCorner = stored
        } else {
            storedCorner = .bottomTrailing
        }

        if let edgeRaw = userDefaults.string(forKey: Self.dockEdgeDefaultsKey),
            let edge = InAppMiniPlayerHorizontalEdge(rawValue: edgeRaw),
            userDefaults.object(forKey: Self.verticalFractionDefaultsKey) != nil
        {
            let fraction = CGFloat(userDefaults.double(forKey: Self.verticalFractionDefaultsKey))
            let restored = InAppMiniPlayerDockPosition(edge: edge, verticalFraction: fraction)
            self.dockPosition = restored
            self.corner = restored.nearestCorner
        } else {
            self.corner = storedCorner
            self.dockPosition = .from(corner: storedCorner)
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
        #if DEBUG
            if let shouldAllowBeginForTesting, !shouldAllowBeginForTesting(session) {
                return false
            }
        #endif

        if let existing = activeSession, existing.playerViewModel !== player {
            existing.flushOwnedHistory()
            existing.playerViewModel.stop(reason: .replacedByAnotherPlayer)
            ActivePlaybackCoordinator.shared.deactivate(existing.playerViewModel)
        }

        player.beginSurfaceMigrationHold()
        ActivePlaybackCoordinator.shared.activate(player)
        restoringPlayerID = nil
        restoringToken = nil
        activeSession = session
        return true
    }

    func claimSessionIfMatching(for targetVideo: VideoItem,explicitCID:Int?=nil) -> SystemMiniPlayerCoordinator.RetainedSession? {
        guard let session = activeSession,
            session.liveRoom == nil,
            SystemMiniPlayerCoordinator.matches(session: session, targetVideo: targetVideo,explicitCID:explicitCID)
        else { return nil }
        return claimVerifiedSession(session)
    }
    func claimExplicitOfflineSession(_ route:ExplicitOfflineRetainedRoute,store:OfflineVideoCacheStore = .shared)->SystemMiniPlayerCoordinator.RetainedSession? {
        guard let session=activeSession,SystemMiniPlayerCoordinator.matchesExplicitOffline(session:session,route:route,store:store) else{return nil}
        return claimVerifiedSession(session)
    }
    private func claimVerifiedSession(_ session:SystemMiniPlayerCoordinator.RetainedSession)->SystemMiniPlayerCoordinator.RetainedSession? {
        guard activeSession?.playerViewModel===session.playerViewModel else{return nil}
        let player = session.playerViewModel
        let playerID = ObjectIdentifier(player)
        player.beginSurfaceMigrationHold()
        if restoringPlayerID != playerID || restoringToken == nil {
            restoringToken = UUID()
        }
        restoringPlayerID = playerID
        activeSession = nil
        return session
    }

    @discardableResult
    func beginRestoreToDetail() -> UUID? {
        guard let session = activeSession else { return nil }
        let token = UUID()
        restoringPlayerID = ObjectIdentifier(session.playerViewModel)
        restoringToken = token
        return token
    }

    func completeRestoreToDetail(for player: PlayerStateViewModel) {
        guard restoringPlayerID == ObjectIdentifier(player) else { return }
        restoringPlayerID = nil
        restoringToken = nil
    }

    func endRestoreToDetailIfNeeded(token: UUID?) {
        guard let token, restoringToken == token else { return }
        restoringPlayerID = nil
        restoringToken = nil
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
            restoringPlayerID = nil
            restoringToken = nil
            return
        }
        activeSession = nil
        restoringPlayerID = nil
        restoringToken = nil

        let player = session.playerViewModel
        if flushHistory { session.flushOwnedHistory() }
        player.stop(reason: .navigation)
        ActivePlaybackCoordinator.shared.deactivate(player)
    }

    func togglePlayPause() {
        guard let player = activeSession?.playerViewModel, !player.isTerminated else { return }
        player.togglePlayback(source: "miniPlayer")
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
                player.pause(source: "miniPlayer")
            }
        }
    }

    #if DEBUG
        func resetForTesting(defaultCorner: InAppMiniPlayerCorner = .bottomTrailing) {
            shouldAllowBeginForTesting = nil
            close(flushHistory: false)
            isSyncingPosition = true
            corner = defaultCorner
            dockPosition = .from(corner: defaultCorner)
            isSyncingPosition = false
            userDefaults.removeObject(forKey: Self.cornerDefaultsKey)
            userDefaults.removeObject(forKey: Self.dockEdgeDefaultsKey)
            userDefaults.removeObject(forKey: Self.verticalFractionDefaultsKey)
        }
    #endif
}
