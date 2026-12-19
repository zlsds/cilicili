import Foundation
import UIKit

enum PlaybackDisplayWakePolicy {
    static func shouldKeepAwake(
        phase: PlayerPlaybackPhase, wantsPlayback: Bool, hasPresentedVideo: Bool, isLocalVideo: Bool,
        isInPictureInPicture: Bool, isForegroundSurface: Bool
    ) -> Bool {
        guard wantsPlayback, hasPresentedVideo, isLocalVideo, !isInPictureInPicture, isForegroundSurface else {
            return false
        }
        // Once playback has started, brief seek, buffering, or recovery is still a viewing session.
        switch phase {
        case .playing, .buffering, .seeking, .recovering: return true
        default: return false
        }
    }
}

/// The app idle timer is shared by all windows, playback engines, and debug diagnostics.
@MainActor final class PlaybackDisplayWakeCoordinator {
    static let shared = PlaybackDisplayWakeCoordinator(
        isIdleTimerDisabled: { UIApplication.shared.isIdleTimerDisabled },
        setIdleTimerDisabled: { UIApplication.shared.isIdleTimerDisabled = $0 })

    private let isIdleTimerDisabled: @MainActor () -> Bool
    private let setIdleTimerDisabled: @MainActor (Bool) -> Void
    private var playbackKeepsAwake = false
    private var diagnostics = Set<UUID>()
    private var hasActiveRequest = false
    private var didDisableIdleTimer = false

    init(
        isIdleTimerDisabled: @escaping @MainActor () -> Bool,
        setIdleTimerDisabled: @escaping @MainActor (Bool) -> Void
    ) {
        self.isIdleTimerDisabled = isIdleTimerDisabled
        self.setIdleTimerDisabled = setIdleTimerDisabled
    }

    func updatePlayback(keepsAwake: Bool) {
        playbackKeepsAwake = keepsAwake
        apply()
    }

    func acquireDiagnosticWake() -> DiagnosticLease {
        let id = UUID()
        diagnostics.insert(id)
        apply()
        return DiagnosticLease(owner: self, id: id)
    }

    private func apply() {
        let shouldKeepAwake = playbackKeepsAwake || !diagnostics.isEmpty
        guard shouldKeepAwake != hasActiveRequest else { return }
        hasActiveRequest = shouldKeepAwake
        if shouldKeepAwake {
            // Do not claim or later clear a timer that was already disabled.
            didDisableIdleTimer = !isIdleTimerDisabled()
            if didDisableIdleTimer { setIdleTimerDisabled(true) }
        } else if didDisableIdleTimer {
            didDisableIdleTimer = false
            if isIdleTimerDisabled() { setIdleTimerDisabled(false) }
        }
    }

    @MainActor final class DiagnosticLease {
        private weak var owner: PlaybackDisplayWakeCoordinator?
        private let id: UUID

        fileprivate init(owner: PlaybackDisplayWakeCoordinator, id: UUID) {
            self.owner = owner
            self.id = id
        }

        isolated deinit {
            owner?.diagnostics.remove(id)
            owner?.apply()
        }
    }
}
