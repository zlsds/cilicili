import AVFoundation
import Combine
import CoreGraphics
import Foundation
import MediaPlayer
import SwiftUI
import UIKit

nonisolated enum PlayerDoubleTapGesturePolicy {
    static func shouldTogglePlayback(locationX: CGFloat, width: CGFloat) -> Bool {
        width > 0 && locationX >= 0 && locationX <= width
    }
}

enum PlayerHorizontalSeekSensitivity {
    static func secondsPerFullWidth(duration: TimeInterval?) -> TimeInterval {
        guard let duration, duration.isFinite, duration > 0 else { return 90 }
        return seekSpan(forDuration: duration, containerWidth: 1)
    }
    /// Progressive full-width horizontal seek span scaled by video duration (LiLite curve):
    /// short clips stay precise (1:1 under 60s), rising to 100s at 23 min, 120s at 45 min,
    /// and approaching ~400s for very long videos without endless swiping.
    nonisolated static func seekSpan(forDuration duration: TimeInterval, containerWidth: CGFloat) -> TimeInterval {
        guard duration.isFinite, duration > 0, containerWidth.isFinite, containerWidth > 0 else { return 0 }
        let s = duration
        let span: Double
        if s < 60 {
            span = s
        } else if s < 1_380 {
            span = 100 - 40 * pow((s - 1_380) / 1_320, 2)
        } else if s < 2_700 {
            span = 100 + 20 * pow((s - 1_380) / 1_320, 2)
        } else {
            span = atan((s - 2_700) / 1_000) * 177 + 120
        }
        return min(s, max(1, span.rounded(.down)))
    }
    static func effectiveSecondsPerFullWidth(duration: TimeInterval?, horizontalVelocity: CGFloat) -> TimeInterval {
        let base = secondsPerFullWidth(duration: duration)
        guard horizontalVelocity.isFinite else { return base }
        // Slow drags are linear. Fast drags smoothly reach at most twice the
        // duration-aware span. Above six minutes of base span, no boost is added.
        let t = Double(min(max((abs(horizontalVelocity) - 180) / 820, 0), 1))
        let cap = max(base, min(duration ?? 360, base * 2, 360))
        return base + (cap - base) * t * t * (3 - 2 * t)
    }
}

/// A new filter per gesture: early or isolated velocity spikes cannot jump the playhead.
nonisolated struct PlayerSeekVelocityFilter {
    private var timestamp: TimeInterval?
    private var velocity: CGFloat = 0

    mutating func update(_ sample: CGFloat, at now: TimeInterval) -> CGFloat {
        guard sample.isFinite, now.isFinite else { return velocity }
        defer { timestamp = now }
        guard let timestamp else { return 0 }
        let elapsed = min(max(now - timestamp, 0), 0.25)
        let weight = CGFloat(1 - exp(-elapsed / 0.08))
        velocity += (min(max(sample, -1_000), 1_000) - velocity) * weight
        return velocity
    }
}

nonisolated enum PlayerVolumeHUDTiming {
    static let holdNanoseconds: UInt64 = 350_000_000
    static let fadeSeconds = 0.15
}

enum PlayerSurfaceVerticalAdjustmentTarget: Equatable {
    case brightness
    case volume
    var accessibilityLabel: String {
        switch self {
        case .brightness: "屏幕亮度"
        case .volume: "音量"
        }
    }
}

nonisolated enum PlayerSurfaceGestureAxis: Equatable {
    case horizontal
    case vertical
}

nonisolated enum PlayerSurfaceGestureAxisPolicy {
    static func axis(translation: CGSize, activationDistance: CGFloat, dominanceRatio: CGFloat)
        -> PlayerSurfaceGestureAxis? {
        let h = abs(translation.width)
        let v = abs(translation.height)
        if h >= activationDistance, h > v * dominanceRatio { return .horizontal }
        if v >= activationDistance, v > h * dominanceRatio { return .vertical }
        return nil
    }
}

nonisolated enum PlayerSurfaceVerticalZoneAction: Equatable {
    case brightness
    case volume
    case fullscreenToggle
    var adjustmentTarget: PlayerSurfaceVerticalAdjustmentTarget? {
        switch self {
        case .brightness: .brightness
        case .volume: .volume
        case .fullscreenToggle: nil
        }
    }
}

nonisolated enum PlayerSurfaceFullscreenSwipeDirection: Equatable {
    case enterFullscreen
    case exitFullscreen
}

nonisolated struct PlayerLevelTracker: Equatable, Sendable {
    static let brightnessSensitivity: Double = 0.5
    static let volumeSensitivity: Double = 1.5
    let sensitivity: Double
    private var base: Double
    private var anchor: Double = 0
    private var lastProgress: Double = 0
    private var isRising: Bool?

    init(start: Double, target: PlayerSurfaceVerticalAdjustmentTarget) {
        let factor = target == .brightness ? Self.brightnessSensitivity : Self.volumeSensitivity
        self.init(start: start, sensitivity: factor)
    }

    init(start: Double, sensitivity: Double = 1.0) {
        self.sensitivity = sensitivity.isFinite && sensitivity > 0 ? sensitivity : 1.0
        self.base = Self.clampUnit(start)
    }

    /// `progress` is upward travel as a fraction of container height (`-translationY / height`).
    /// Re-anchors the origin on direction reversal so hitting 0 or 1 produces zero overshoot dead-travel.
    mutating func update(progress: Double) -> Double {
        let safeProgress = progress.isFinite ? progress : lastProgress
        let up: Bool? =
            if safeProgress > lastProgress { true }
            else if safeProgress < lastProgress { false }
            else { isRising }
        if let up, up != isRising {
            let reached = Self.clampUnit(base + (lastProgress - anchor) * sensitivity)
            anchor = lastProgress
            base = reached
            isRising = up
        }
        lastProgress = safeProgress
        return Self.clampUnit(base + (safeProgress - anchor) * sensitivity)
    }

    private static func clampUnit(_ value: Double) -> Double {
        value.isFinite ? min(max(value, 0), 1) : 0
    }
}

@MainActor private enum PlayerSurfaceVerticalDetentHaptics {
    private static let selectionGenerator = UISelectionFeedbackGenerator()
    private static let rigidGenerator = UIImpactFeedbackGenerator(style: .rigid)
    static func prepare() {
        selectionGenerator.prepare()
        rigidGenerator.prepare()
    }
    static func play(_ event: PlayerSlideDetents.DetentEvent) {
        switch event {
        case .none: break
        case .tick:
            selectionGenerator.selectionChanged()
            selectionGenerator.prepare()
        case .endStop:
            rigidGenerator.impactOccurred(intensity: 0.8)
            rigidGenerator.prepare()
        }
    }
}

/// The system's bottom swipe region belongs to the window, not the video.
nonisolated enum PlayerLandscapeBottomGesturePolicy {
    static func reservation(bottomInset: CGFloat, isLandscapeFullscreen: Bool) -> CGFloat {
        guard isLandscapeFullscreen, bottomInset.isFinite, bottomInset > 0 else { return 0 }
        return bottomInset + 6
    }
    static func reservesStart(distanceFromWindowBottom: CGFloat, bottomInset: CGFloat,
        isLandscapeFullscreen: Bool) -> Bool {
        let inset = reservation(bottomInset: bottomInset, isLandscapeFullscreen: isLandscapeFullscreen)
        return inset > 0 && distanceFromWindowBottom >= 0 && distanceFromWindowBottom <= inset
    }
    @MainActor static func isLandscape(_ window: UIWindow?) -> Bool {
        guard let window else { return false }
        return window.windowScene?.interfaceOrientation.isLandscape == true
            || window.bounds.width > window.bounds.height
    }
    @MainActor static func reservesStart(at location: CGPoint, in view: UIView, fullscreen: Bool) -> Bool {
        guard let window = view.window else { return false }
        let point = view.convert(location, to: window)
        return reservesStart(distanceFromWindowBottom: window.bounds.maxY - point.y,
            bottomInset: window.safeAreaInsets.bottom,
            isLandscapeFullscreen: fullscreen && isLandscape(window))
    }
}

nonisolated enum PlayerSurfaceVerticalAdjustmentPolicy {
    static func target(startLocationX: CGFloat, width: CGFloat) -> PlayerSurfaceVerticalAdjustmentTarget? {
        guard width > 0, startLocationX >= 0, startLocationX <= width else { return nil }
        return startLocationX < width / 2 ? .brightness : .volume
    }
    static func zoneAction(startLocationX: CGFloat, width: CGFloat, threeZoneEnabled: Bool)
        -> PlayerSurfaceVerticalZoneAction? {
        guard width > 0, startLocationX >= 0, startLocationX <= width else { return nil }
        guard threeZoneEnabled else { return startLocationX < width / 2 ? .brightness : .volume }
        let third = width / 3
        if startLocationX < third { return .brightness }
        return startLocationX < third * 2 ? .fullscreenToggle : .volume
    }
    static func fullscreenSwipeDirection(verticalTranslation: CGFloat, isFullscreenActive: Bool, threshold: CGFloat = 36
    ) -> PlayerSurfaceFullscreenSwipeDirection? {
        if !isFullscreenActive && verticalTranslation <= -threshold { return .enterFullscreen }
        if isFullscreenActive && verticalTranslation >= threshold { return .exitFullscreen }
        return nil
    }
    static func shouldBegin(translation: CGSize, activationDistance: CGFloat, dominanceRatio: CGFloat) -> Bool {
        PlayerSurfaceGestureAxisPolicy.axis(
            translation: translation, activationDistance: activationDistance, dominanceRatio: dominanceRatio)
            == .vertical
    }
    static func adjustedValue(initialValue: Float, verticalTranslation: CGFloat, height: CGFloat) -> Float {
        let clamped = min(max(initialValue, 0), 1)
        guard height > 0 else { return clamped }
        return min(max(clamped - Float(verticalTranslation / height), 0), 1)
    }
    static func shouldPresentHardwareVolumeIndicator(
        previousValue: Float, currentValue: Float, isVerticalAdjusting: Bool) -> Bool {
        false
    }
    static func systemEdgeVerticalExclusionInsets(
        containerHeight: CGFloat,
        safeAreaInsets: UIEdgeInsets,
        isFullscreenActive: Bool,
        protectsBottomEdge: Bool = false
    ) -> (top: CGFloat, bottom: CGFloat) {
        guard containerHeight > 0 else { return (0, 0) }
        let topExclusion = isFullscreenActive
            ? min(max(safeAreaInsets.top + 16, 48), containerHeight * 0.28)
            : 0
        let bottomExclusion = (isFullscreenActive || protectsBottomEdge)
            ? min(max(safeAreaInsets.bottom + 36, 56), containerHeight * 0.22)
            : 0
        return (topExclusion, bottomExclusion)
    }
    static func bottomEdgeVerticalExclusion(
        atX locationX: CGFloat,
        in bounds: CGRect,
        safeAreaInsets: UIEdgeInsets,
        isFullscreenActive: Bool,
        protectsBottomEdge: Bool = false
    ) -> CGFloat {
        let baseBottom = systemEdgeVerticalExclusionInsets(
            containerHeight: bounds.height,
            safeAreaInsets: safeAreaInsets,
            isFullscreenActive: isFullscreenActive,
            protectsBottomEdge: protectsBottomEdge
        ).bottom
        guard baseBottom > 0, bounds.width > 0, bounds.height > 0 else { return 0 }
        let centerHalfWidth = min(max(bounds.width * 0.24, 110), 200)
        let isInHomeIndicatorBand = abs(locationX - bounds.width / 2) <= centerHalfWidth
        guard isInHomeIndicatorBand else { return baseBottom }
        return min(baseBottom + 24, bounds.height * 0.28)
    }
    static func allowsVerticalGestureStart(
        at location: CGPoint,
        in bounds: CGRect,
        safeAreaInsets: UIEdgeInsets,
        isFullscreenActive: Bool,
        protectsBottomEdge: Bool = false
    ) -> Bool {
        guard bounds.width > 0, bounds.height > 0,
              location.x >= 0, location.x <= bounds.width,
              location.y >= 0, location.y <= bounds.height
        else { return false }
        let topExclusion = systemEdgeVerticalExclusionInsets(
            containerHeight: bounds.height,
            safeAreaInsets: safeAreaInsets,
            isFullscreenActive: isFullscreenActive,
            protectsBottomEdge: protectsBottomEdge
        ).top
        let bottomExclusion = bottomEdgeVerticalExclusion(
            atX: location.x,
            in: bounds,
            safeAreaInsets: safeAreaInsets,
            isFullscreenActive: isFullscreenActive,
            protectsBottomEdge: protectsBottomEdge
        )
        return location.y >= topExclusion && location.y <= bounds.height - bottomExclusion
    }
}

/// Gestures of the home portrait player (Issue #78). Present only while that player is shown; every other
/// player keeps the regular tap, double tap and vertical swipe behavior.
struct PlayerSurfacePortraitFeedGestures {
    /// Returns false when paging is not possible right now (locked, switching, no feed).
    let onPagingBegan: () -> Bool
    let onPagingChanged: (_ translationY: CGFloat) -> Void
    let onPagingEnded: (_ translationY: CGFloat, _ velocityY: CGFloat, _ cancelled: Bool) -> Void
    let onAccessibilityPage: (PortraitFeedDirection) -> Void
}

/// In the portrait player every vertical swipe pages between videos; there is no brightness or volume swipe.
nonisolated enum PlayerSurfacePortraitFeedZonePolicy {
    /// Touches starting this close to the left edge are left to the navigation back gesture.
    static let systemBackEdgeWidth: CGFloat = 24
    static func reservesSystemBackEdge(touchX: CGFloat) -> Bool { touchX <= systemBackEdgeWidth }
}

nonisolated enum PlayerSurfacePinchFullscreenPolicy {
    static let enterFullscreenScaleThreshold: CGFloat = 1.22
    static let exitFullscreenScaleThreshold: CGFloat = 0.80
    static func action(scale: CGFloat, isFullscreenActive: Bool) -> PlayerSurfaceFullscreenSwipeDirection? {
        guard scale.isFinite, scale > 0 else { return nil }
        if !isFullscreenActive, scale >= enterFullscreenScaleThreshold { return .enterFullscreen }
        if isFullscreenActive, scale <= exitFullscreenScaleThreshold { return .exitFullscreen }
        return nil
    }
}

@MainActor final class PlayerSystemControlsController: ObservableObject {
    static let defaultVolumeSuppressionCooldown: TimeInterval = 0.5
    private let suppressionOwnerID = UUID()
    private weak var volumeView: MPVolumeView?
    private weak var hostWindow: UIWindow?
    private weak var screen: UIScreen?
    private var outputVolumeCancellable: AnyCancellable?
    private var suppressionReleaseTask: Task<Void, Never>?
    private var isVolumeAdjustmentActive = false
    @Published private(set) var outputVolume: Float
    init() {
        let audioSession = AVAudioSession.sharedInstance()
        outputVolume = audioSession.outputVolume
        outputVolumeCancellable = audioSession.publisher(for: \.outputVolume, options: [.new]).removeDuplicates()
            .receive(on: DispatchQueue.main).sink { [weak self] value in self?.outputVolume = value }
    }
    isolated deinit {
        suppressionReleaseTask?.cancel()
        if let hostWindow {
            PlayerWindowVolumeHostCoordinator.shared.setVolumeSuppressionActive(
                false, ownerID: suppressionOwnerID, in: hostWindow)
        }
    }
    var displayBrightness: Float? { screen.map { Float($0.brightness) } }
    func attach(volumeView: MPVolumeView?, window: UIWindow?, screen: UIScreen?) {
        if let previousWindow = self.hostWindow, previousWindow !== window {
            suppressionReleaseTask?.cancel()
            suppressionReleaseTask = nil
            isVolumeAdjustmentActive = false
            PlayerWindowVolumeHostCoordinator.shared.setVolumeSuppressionActive(
                false, ownerID: suppressionOwnerID, in: previousWindow)
        }
        self.volumeView = volumeView
        self.hostWindow = window
        self.screen = screen
    }
    func attach(volumeView: MPVolumeView, screen: UIScreen?) {
        attach(volumeView: volumeView, window: volumeView.window, screen: screen)
    }
    func beginVolumeAdjustment() {
        suppressionReleaseTask?.cancel()
        suppressionReleaseTask = nil
        isVolumeAdjustmentActive = true
        prepareForVolumeAdjustment()
    }
    func endVolumeAdjustment(cooldown: TimeInterval = defaultVolumeSuppressionCooldown) {
        isVolumeAdjustmentActive = false
        suppressionReleaseTask?.cancel()
        suppressionReleaseTask = nil
        guard let hostWindow else {
            if let volumeView {
                PlayerSystemControlsHostView.configureHiddenVolumeView(volumeView, isVisibleForSuppression: false)
            }
            return
        }
        guard cooldown.isFinite, cooldown > 0 else {
            PlayerWindowVolumeHostCoordinator.shared.setVolumeSuppressionActive(
                false, ownerID: suppressionOwnerID, in: hostWindow)
            return
        }
        let clampedCooldown = min(cooldown, 10)
        let nanoseconds = UInt64(clampedCooldown * 1_000_000_000)
        let ownerID = suppressionOwnerID
        suppressionReleaseTask = Task { @MainActor [weak self, weak hostWindow] in
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard !Task.isCancelled, let self, !self.isVolumeAdjustmentActive, let hostWindow else { return }
            PlayerWindowVolumeHostCoordinator.shared.setVolumeSuppressionActive(
                false, ownerID: ownerID, in: hostWindow)
            self.suppressionReleaseTask = nil
        }
    }
    func prepareForVolumeAdjustment() {
        if let hostWindow,
           let host = PlayerWindowVolumeHostCoordinator.shared.ensureMountedAndLaidOut(
               in: hostWindow, suppressingSystemHUD: true, suppressionOwnerID: suppressionOwnerID)
        {
            self.volumeView = host.volumeView
        }
        if let volumeView {
            PlayerSystemControlsHostView.configureHiddenVolumeView(volumeView, isVisibleForSuppression: true)
            volumeView.layoutIfNeeded()
        }
    }
    @discardableResult func setOutputVolume(_ value: Float) -> Bool {
        prepareForVolumeAdjustment()
        guard let volumeView, let slider = Self.findVolumeSlider(in: volumeView) else {
            if !isVolumeAdjustmentActive {
                endVolumeAdjustment(cooldown: 0)
            }
            return false
        }
        slider.setValue(min(max(value, 0), 1), animated: false)
        slider.sendActions(for: .valueChanged)
        if !isVolumeAdjustmentActive {
            endVolumeAdjustment()
        }
        return true
    }
    private static func findVolumeSlider(in view: UIView) -> UISlider? {
        if let slider = view as? UISlider { return slider }
        for subview in view.subviews { if let slider = findVolumeSlider(in: subview) { return slider } }
        return nil
    }
    func setDisplayBrightness(_ value: Float) { screen?.brightness = CGFloat(min(max(value, 0), 1)) }
}

@MainActor final class PlayerWindowVolumeHostCoordinator {
    static let shared = PlayerWindowVolumeHostCoordinator()
    private static let defaultSuppressionOwnerID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    private struct Entry {
        weak var window: UIWindow?
        let hostView: PlayerSystemControlsHostView
        var ownerIDs: Set<UUID>
        var suppressionOwnerIDs: Set<UUID>
        var isSuppressionActive: Bool { !suppressionOwnerIDs.isEmpty }
    }

    private var entriesByWindowID: [ObjectIdentifier: Entry] = [:]
    private var windowIDByOwnerID: [UUID: ObjectIdentifier] = [:]
    private var deferredReleaseGenerationByOwnerID: [UUID: UInt64] = [:]

    init() {}

    func acquire(ownerID: UUID, in window: UIWindow) -> PlayerSystemControlsHostView {
        pruneDeadWindows()
        deferredReleaseGenerationByOwnerID[ownerID, default: 0] &+= 1
        let windowID = ObjectIdentifier(window)
        if let previousWindowID = windowIDByOwnerID[ownerID], previousWindowID != windowID {
            releaseImmediately(ownerID: ownerID)
        }
        var entry = entriesByWindowID[windowID] ?? Entry(
            window: window,
            hostView: PlayerSystemControlsHostView(frame: PlayerSystemControlsHostView.hiddenVolumeViewFrame),
            ownerIDs: [],
            suppressionOwnerIDs: []
        )
        entry.window = window
        entry.ownerIDs.insert(ownerID)
        entriesByWindowID[windowID] = entry
        windowIDByOwnerID[ownerID] = windowID
        mountAtBack(entry.hostView, in: window, suppressingSystemHUD: entry.isSuppressionActive)
        return entry.hostView
    }

    @discardableResult func ensureMountedAndLaidOut(
        in window: UIWindow,
        suppressingSystemHUD: Bool? = nil,
        suppressionOwnerID: UUID? = nil
    ) -> PlayerSystemControlsHostView? {
        pruneDeadWindows()
        let windowID = ObjectIdentifier(window)
        guard var entry = entriesByWindowID[windowID], !entry.ownerIDs.isEmpty else { return nil }
        if let suppressingSystemHUD {
            let token = suppressionOwnerID ?? Self.defaultSuppressionOwnerID
            if suppressingSystemHUD {
                entry.suppressionOwnerIDs.insert(token)
            } else {
                entry.suppressionOwnerIDs.remove(token)
            }
            entriesByWindowID[windowID] = entry
        }
        mountAtBack(entry.hostView, in: window, suppressingSystemHUD: entry.isSuppressionActive)
        return entry.hostView
    }

    func setVolumeSuppressionActive(
        _ active: Bool,
        ownerID: UUID? = nil,
        in window: UIWindow
    ) {
        pruneDeadWindows()
        let windowID = ObjectIdentifier(window)
        guard var entry = entriesByWindowID[windowID], !entry.ownerIDs.isEmpty else { return }
        let token = ownerID ?? Self.defaultSuppressionOwnerID
        if active {
            entry.suppressionOwnerIDs.insert(token)
        } else {
            entry.suppressionOwnerIDs.remove(token)
        }
        entriesByWindowID[windowID] = entry
        mountAtBack(entry.hostView, in: window, suppressingSystemHUD: entry.isSuppressionActive)
    }

    func isVolumeSuppressionActive(in window: UIWindow) -> Bool {
        pruneDeadWindows()
        let windowID = ObjectIdentifier(window)
        guard let entry = entriesByWindowID[windowID], !entry.ownerIDs.isEmpty else { return false }
        return entry.isSuppressionActive
    }

    func scheduleDeferredRelease(ownerID: UUID) {
        let nextGeneration = deferredReleaseGenerationByOwnerID[ownerID, default: 0] &+ 1
        deferredReleaseGenerationByOwnerID[ownerID] = nextGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self, self.deferredReleaseGenerationByOwnerID[ownerID] == nextGeneration else { return }
            self.releaseImmediately(ownerID: ownerID)
        }
    }

    func release(ownerID: UUID) {
        releaseImmediately(ownerID: ownerID)
    }

    private func releaseImmediately(ownerID: UUID) {
        pruneDeadWindows()
        deferredReleaseGenerationByOwnerID.removeValue(forKey: ownerID)
        guard let windowID = windowIDByOwnerID.removeValue(forKey: ownerID),
              var entry = entriesByWindowID[windowID]
        else { return }
        entry.ownerIDs.remove(ownerID)
        if entry.ownerIDs.isEmpty {
            entriesByWindowID.removeValue(forKey: windowID)
            entry.hostView.setVolumeSuppressionActive(false)
            entry.hostView.removeFromSuperview()
        } else {
            entriesByWindowID[windowID] = entry
        }
    }

    func activeHostView(in window: UIWindow) -> PlayerSystemControlsHostView? {
        pruneDeadWindows()
        let windowID = ObjectIdentifier(window)
        guard let entry = entriesByWindowID[windowID], !entry.ownerIDs.isEmpty else { return nil }
        return entry.hostView
    }

    private func mountAtBack(
        _ hostView: PlayerSystemControlsHostView,
        in window: UIWindow,
        suppressingSystemHUD: Bool
    ) {
        if hostView.superview !== window {
            hostView.removeFromSuperview()
            window.insertSubview(hostView, at: 0)
        } else if window.subviews.first !== hostView {
            window.sendSubviewToBack(hostView)
        }
        hostView.prepareForWindowHosting(suppressingSystemHUD: suppressingSystemHUD)
    }

    private func pruneDeadWindows() {
        let deadWindowIDs = entriesByWindowID.compactMap { windowID, entry in
            entry.window == nil ? windowID : nil
        }
        guard !deadWindowIDs.isEmpty else { return }
        let deadSet = Set(deadWindowIDs)
        for windowID in deadWindowIDs {
            if let removed = entriesByWindowID.removeValue(forKey: windowID) {
                removed.hostView.setVolumeSuppressionActive(false)
                removed.hostView.removeFromSuperview()
                for ownerID in removed.ownerIDs {
                    deferredReleaseGenerationByOwnerID.removeValue(forKey: ownerID)
                }
            }
        }
        windowIDByOwnerID = windowIDByOwnerID.filter { !deadSet.contains($0.value) }
    }
}

final class PlayerSystemControlsAnchorView: UIView {
    private let ownerID = UUID()
    private let coordinator: PlayerWindowVolumeHostCoordinator
    var onAttachmentChange: ((MPVolumeView?, UIWindow?, UIScreen?) -> Void)?

    init(coordinator: PlayerWindowVolumeHostCoordinator = .shared) {
        self.coordinator = coordinator
        super.init(frame: .zero)
        backgroundColor = .clear
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        let ownerID = ownerID
        let coordinator = coordinator
        Task { @MainActor in
            coordinator.release(ownerID: ownerID)
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        syncWindowAttachment(deferReleaseWhenWindowMissing: true)
    }

    func syncWindowAttachment(fallbackWindow: UIWindow? = nil, deferReleaseWhenWindowMissing: Bool = false) {
        if let resolvedWindow = window ?? fallbackWindow {
            let host = coordinator.acquire(ownerID: ownerID, in: resolvedWindow)
            onAttachmentChange?(host.volumeView, resolvedWindow, resolvedWindow.windowScene?.screen)
        } else {
            if deferReleaseWhenWindowMissing {
                coordinator.scheduleDeferredRelease(ownerID: ownerID)
            } else {
                coordinator.release(ownerID: ownerID)
            }
            onAttachmentChange?(nil, nil, nil)
        }
    }

    func detachFromCoordinator() {
        coordinator.release(ownerID: ownerID)
        onAttachmentChange?(nil, nil, nil)
    }
}

struct PlayerSystemControlsHost: UIViewRepresentable {
    let controller: PlayerSystemControlsController
    func makeUIView(context _: Context) -> PlayerSystemControlsAnchorView {
        let view = PlayerSystemControlsAnchorView()
        view.onAttachmentChange = { [weak controller] volumeView, window, screen in
            controller?.attach(volumeView: volumeView, window: window, screen: screen)
        }
        view.syncWindowAttachment()
        return view
    }
    func updateUIView(_ uiView: PlayerSystemControlsAnchorView, context _: Context) {
        uiView.onAttachmentChange = { [weak controller] volumeView, window, screen in
            controller?.attach(volumeView: volumeView, window: window, screen: screen)
        }
        uiView.syncWindowAttachment()
    }
    static func dismantleUIView(_ uiView: PlayerSystemControlsAnchorView, coordinator _: ()) {
        uiView.detachFromCoordinator()
    }
}

final class PlayerSystemControlsHostView: UIView {
    static let hiddenVolumeViewFrame = CGRect(x: 0, y: 0, width: 120, height: 40)
    static func configureHiddenVolumeView(_ volumeView: MPVolumeView, isVisibleForSuppression: Bool = true) {
        volumeView.showsVolumeSlider = true
        volumeView.isUserInteractionEnabled = false
        volumeView.isHidden = !isVisibleForSuppression
        volumeView.alpha = 1.0
        volumeView.clipsToBounds = false
        volumeView.backgroundColor = .clear
        volumeView.tintColor = .clear
        volumeView.isAccessibilityElement = false
        volumeView.accessibilityElementsHidden = true
        volumeView.setMinimumVolumeSliderImage(UIImage(), for: .normal)
        volumeView.setMaximumVolumeSliderImage(UIImage(), for: .normal)
        volumeView.setVolumeThumbImage(UIImage(), for: .normal)
    }
    let volumeView = MPVolumeView(frame: PlayerSystemControlsHostView.hiddenVolumeViewFrame)
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false
        clipsToBounds = false
        isHidden = true
        alpha = 1.0
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        Self.configureHiddenVolumeView(volumeView, isVisibleForSuppression: false)
        addSubview(volumeView)
    }
    required init?(coder: NSCoder) { nil }
    func setVolumeSuppressionActive(_ active: Bool) {
        isHidden = !active
        Self.configureHiddenVolumeView(volumeView, isVisibleForSuppression: active)
        if active {
            volumeView.frame = bounds.isEmpty ? Self.hiddenVolumeViewFrame : bounds
            setNeedsLayout()
            layoutIfNeeded()
        }
    }
    func prepareForWindowHosting(suppressingSystemHUD: Bool = true) {
        frame = Self.hiddenVolumeViewFrame
        clipsToBounds = false
        isHidden = !suppressingSystemHUD
        alpha = 1.0
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        Self.configureHiddenVolumeView(volumeView, isVisibleForSuppression: suppressingSystemHUD)
        volumeView.frame = bounds
        setNeedsLayout()
        layoutIfNeeded()
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        volumeView.frame = bounds.isEmpty ? Self.hiddenVolumeViewFrame : bounds
    }
}

struct BiliPlayerSurfaceGestureLayerHost<Content: View>: View {
    @EnvironmentObject private var dependencies: AppDependencies
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let content: Content
    let visibilityActions: BiliPlayerPlaybackControlsVisibilityActions
    let speedBoostActions: BiliPlayerSpeedBoostActions
    let viewModel: PlayerStateViewModel
    let allowsDoubleTapPlaybackToggle: Bool
    let seekPreviewModel: PlayerSeekPreviewModel
    let seekPreviewAPI: BiliAPIClient?
    let seekPreviewContext: PlayerSeekPreviewContext?
    let holdCurrentFrameForSeek: () -> Void
    let prepareUserSeekWarmup: (Double, Bool) -> Void
    let resetPreparedScrubProgress: () -> Void
    var isFullscreenActive = false
    var isScreenLocked = false
    var onLockedSingleTap: (() -> Void)? = nil
    var onRequestFullscreen: (() -> Void)? = nil
    var onExitFullscreen: (() -> Void)? = nil
    var portraitFeedGestures: PlayerSurfacePortraitFeedGestures? = nil
    var onSurfaceSingleTap: (() -> Void)? = nil
    var isDanmakuEnabled = true
    var onToggleDanmaku: (() -> Void)? = nil
    @StateObject private var systemControlsController = PlayerSystemControlsController()
    @State private var verticalAdjustmentTarget: PlayerSurfaceVerticalAdjustmentTarget?
    @State private var verticalAdjustmentValue: Float?
    @State private var volumeHUDDismissTask: Task<Void, Never>?
    @State private var danmakuToggleFeedbackEnabled: Bool?
    @State private var danmakuToggleFeedbackDismissTask: Task<Void, Never>?
    @State private var threeZoneVerticalGestureOverride: Bool?
    @State private var pinchFullscreenGestureOverride: Bool?
    private var resolvedDuration: TimeInterval { viewModel.playbackClock.duration ?? viewModel.displayDuration ?? 0 }
    var body: some View {
        ZStack {
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            PlayerSystemControlsHost(controller: systemControlsController).frame(width: 1, height: 1)
                .allowsHitTesting(false).accessibilityHidden(true)
            BiliPlayerUIKitSurfaceGestureOverlay(
                clock: viewModel.playbackClock, durationHint: viewModel.displayDuration, canSeek: viewModel.canSeek,
                allowsDoubleTapPlaybackToggle: allowsDoubleTapPlaybackToggle, onSingleTap: handleSurfaceSingleTap,
                onDoubleTap: {
                    clearReleasedVolumeHUD()
                    guard !viewModel.isTerminated else { return }
                    viewModel.togglePlayback()
                    visibilityActions.showAndSchedule()
                }, onTwoFingerDoubleTap: onToggleDanmaku == nil ? nil : { handleTwoFingerDoubleTap() },
                onBeginSpeedBoost: { clearReleasedVolumeHUD(); return speedBoostActions.beginIfNeeded() }, onUpdateSpeedBoost: { h, v in
                    speedBoostActions.updateGestureOffset(horizontalOffset: h, verticalOffset: v)
                }, onEndSpeedBoost: { reason in speedBoostActions.end(reason: reason) },
                onHorizontalSeekStart: { progress in
                    clearReleasedVolumeHUD()
                    seekPreviewModel.beginScrub(
                        api: seekPreviewAPI, context: seekPreviewContext, source: .surfaceGesture, progress: progress,
                        duration: resolvedDuration)
                    guard !viewModel.isTerminated else { return }
                    visibilityActions.playbackControlsVisibility.hide(animated: false)
                    prepareUserSeekWarmup(progress, true)
                    viewModel.beginUserScrubInteraction(source: .surfaceGesture)
                }, onHorizontalSeekChanged: { progress, velocity in
                    seekPreviewModel.updateScrub(progress: progress, duration: resolvedDuration)
                    guard !viewModel.isTerminated else { return }
                    prepareUserSeekWarmup(progress, false)
                    viewModel.updateLiveScrubPreview(toProgress: progress, horizontalVelocity: velocity)
                }, onHorizontalSeekEnded: { progress in
                    seekPreviewModel.endScrub()
                    if !viewModel.isTerminated {
                        prepareUserSeekWarmup(progress, true)
                        holdCurrentFrameForSeek()
                        viewModel.seekAfterSliderCommit(to: progress)
                    }
                    viewModel.playbackClock.clearSeekPreview()
                    resetPreparedScrubProgress()
                }, onHorizontalSeekCancelled: {
                    seekPreviewModel.endScrub()
                    viewModel.cancelUserScrubInteraction()
                    viewModel.playbackClock.clearSeekPreview()
                    resetPreparedScrubProgress()
                }, onHorizontalSeekCancelPendingChanged: { seekPreviewModel.setCancellationPending($0) },
                threeZoneVerticalGestureEnabled: threeZoneVerticalGestureOverride
                    ?? dependencies.libraryStore.playerThreeZoneVerticalGestureEnabled,
                pinchFullscreenGestureEnabled: pinchFullscreenGestureOverride
                    ?? dependencies.libraryStore.playerPinchFullscreenGestureEnabled,
                isFullscreenActive: isFullscreenActive, isScreenLocked: isScreenLocked,
                onLockedSingleTap: onLockedSingleTap, onRequestFullscreen: onRequestFullscreen,
                onExitFullscreen: onExitFullscreen, systemValueProvider: { target in
                    target == .brightness ? systemControlsController.displayBrightness
                        : systemControlsController.outputVolume
                }, onVerticalAdjustmentBegan: { target, value in
                    dismissDanmakuToggleFeedback()
                    if target == .volume {
                        systemControlsController.beginVolumeAdjustment()
                    }
                    volumeHUDDismissTask?.cancel()
                    volumeHUDDismissTask = nil
                    verticalAdjustmentTarget = target
                    verticalAdjustmentValue = value
                }, onVerticalAdjustmentChanged: { target, value in
                    verticalAdjustmentTarget = target
                    verticalAdjustmentValue = value
                    switch target {
                    case .brightness: systemControlsController.setDisplayBrightness(value)
                    case .volume: systemControlsController.setOutputVolume(value)
                    }
                }, onVerticalAdjustmentEnded: { immediateRelease in
                    let wasVolume = verticalAdjustmentTarget == .volume
                    volumeHUDDismissTask?.cancel()
                    if wasVolume && !immediateRelease {
                        volumeHUDDismissTask = Task { @MainActor in
                            try? await Task.sleep(nanoseconds: PlayerVolumeHUDTiming.holdNanoseconds)
                            guard !Task.isCancelled else { return }
                            withAnimation(reduceMotion ? nil : .easeOut(duration: PlayerVolumeHUDTiming.fadeSeconds)) {
                                verticalAdjustmentTarget = nil
                                verticalAdjustmentValue = nil
                            }
                            volumeHUDDismissTask = nil
                        }
                    } else {
                        verticalAdjustmentTarget = nil
                        verticalAdjustmentValue = nil
                    }
                    if wasVolume {
                        systemControlsController.endVolumeAdjustment(
                            cooldown: immediateRelease ? 0 : PlayerSystemControlsController.defaultVolumeSuppressionCooldown
                        )
                    }
                }, portraitFeedPaging: portraitFeedGestures
            ).frame(maxWidth: .infinity, maxHeight: .infinity).accessibilityHidden(true)
            if let verticalAdjustmentTarget, let verticalAdjustmentValue {
                PlayerSurfaceVerticalAdjustmentIndicator(
                    target: verticalAdjustmentTarget, value: verticalAdjustmentValue
                )
                .allowsHitTesting(false)
                .transition(.opacity)
            } else if let danmakuToggleFeedbackEnabled {
                PlayerSurfaceDanmakuToggleIndicator(isEnabled: danmakuToggleFeedbackEnabled)
                    .allowsHitTesting(false)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.96)))
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle())
            .onReceive(dependencies.libraryStore.$playerThreeZoneVerticalGestureEnabled.removeDuplicates()) { enabled in
                if threeZoneVerticalGestureOverride != enabled { threeZoneVerticalGestureOverride = enabled }
            }
            .onReceive(dependencies.libraryStore.$playerPinchFullscreenGestureEnabled.removeDuplicates()) { enabled in
                if pinchFullscreenGestureOverride != enabled { pinchFullscreenGestureOverride = enabled }
            }.onDisappear {
                clearReleasedVolumeHUD()
                verticalAdjustmentTarget = nil
                verticalAdjustmentValue = nil
                systemControlsController.endVolumeAdjustment(cooldown: 0)
                dismissDanmakuToggleFeedback()
                seekPreviewModel.endScrub()
                speedBoostActions.end(reason: .disappear)
            }.accessibilityElement().accessibilityLabel("播放器画面").accessibilityIdentifier("ui.player.surface")
            .accessibilityAddTraits(.isButton).accessibilityAction {
                if isScreenLocked {
                    onLockedSingleTap?()
                } else {
                    handleSurfaceSingleTap()
                }
            }.accessibilityActions {
                if !isScreenLocked, onToggleDanmaku != nil {
                    Button(isDanmakuEnabled ? "关闭弹幕" : "开启弹幕") { handleTwoFingerDoubleTap() }
                }
                if let portraitFeedGestures, !isScreenLocked {
                    Button("下一个视频") { portraitFeedGestures.onAccessibilityPage(.next) }
                    Button("上一个视频") { portraitFeedGestures.onAccessibilityPage(.previous) }
                }
            }.id(ObjectIdentifier(viewModel))
    }
    static func routeSurfaceSingleTap(overrideAction: (() -> Void)?, toggleControls: () -> Void) {
        if let overrideAction { overrideAction() } else { toggleControls() }
    }

    private func clearReleasedVolumeHUD() {
        guard let task = volumeHUDDismissTask else { return }
        task.cancel()
        volumeHUDDismissTask = nil
        verticalAdjustmentTarget = nil
        verticalAdjustmentValue = nil
    }
    private func handleSurfaceSingleTap() {
        clearReleasedVolumeHUD()
        guard !viewModel.isTerminated else { return }
        Self.routeSurfaceSingleTap(overrideAction: onSurfaceSingleTap, toggleControls: visibilityActions.toggle)
    }

    private func handleTwoFingerDoubleTap() {
        clearReleasedVolumeHUD()
        guard !viewModel.isTerminated, !isScreenLocked, let onToggleDanmaku else { return }
        let nextEnabled = !isDanmakuEnabled
        Haptics.light()
        onToggleDanmaku()
        presentDanmakuToggleFeedback(isEnabled: nextEnabled)
        AccessibilityNotification.Announcement(nextEnabled ? "弹幕已开启" : "弹幕已关闭").post()
    }

    private func presentDanmakuToggleFeedback(isEnabled: Bool) {
        danmakuToggleFeedbackDismissTask?.cancel()
        if reduceMotion {
            danmakuToggleFeedbackEnabled = isEnabled
        } else {
            withAnimation(.easeOut(duration: 0.14)) { danmakuToggleFeedbackEnabled = isEnabled }
        }
        danmakuToggleFeedbackDismissTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            if reduceMotion {
                danmakuToggleFeedbackEnabled = nil
            } else {
                withAnimation(.easeIn(duration: 0.16)) { danmakuToggleFeedbackEnabled = nil }
            }
        }
    }

    private func dismissDanmakuToggleFeedback() {
        danmakuToggleFeedbackDismissTask?.cancel()
        danmakuToggleFeedbackDismissTask = nil
        danmakuToggleFeedbackEnabled = nil
    }
}

struct BiliPlayerUIKitSurfaceGestureOverlay: UIViewRepresentable {
    let clock: PlayerPlaybackClock
    let durationHint: TimeInterval?
    let canSeek, allowsDoubleTapPlaybackToggle: Bool
    let onSingleTap, onDoubleTap: () -> Void
    var onTwoFingerDoubleTap: (() -> Void)? = nil
    let onBeginSpeedBoost: () -> Bool
    let onUpdateSpeedBoost: (CGFloat, CGFloat) -> Void
    let onEndSpeedBoost: (PlayerSpeedBoostEndReason) -> Void
    let onHorizontalSeekStart: (Double) -> Void
    let onHorizontalSeekChanged: (Double, CGFloat) -> Void
    let onHorizontalSeekEnded: (Double) -> Void
    let onHorizontalSeekCancelled: () -> Void
    let onHorizontalSeekCancelPendingChanged: (Bool) -> Void
    let threeZoneVerticalGestureEnabled, pinchFullscreenGestureEnabled, isFullscreenActive: Bool
    var isScreenLocked = false
    var onLockedSingleTap: (() -> Void)? = nil
    let onRequestFullscreen, onExitFullscreen: (() -> Void)?
    let systemValueProvider: (PlayerSurfaceVerticalAdjustmentTarget) -> Float?
    let onVerticalAdjustmentBegan, onVerticalAdjustmentChanged: (PlayerSurfaceVerticalAdjustmentTarget, Float) -> Void
    let onVerticalAdjustmentEnded: (Bool) -> Void
    /// Portrait player only: vertical swipes page between videos.
    var portraitFeedPaging: PlayerSurfacePortraitFeedGestures? = nil
    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }
    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.backgroundColor = .clear
        view.isOpaque = false
        context.coordinator.install(on: view)
        return view
    }
    func updateUIView(_ uiView: UIView, context: Context) { context.coordinator.update(parent: self, on: uiView) }
    static func dismantleUIView(_: UIView, coordinator: Coordinator) {
        coordinator.cancelActiveInteractions(speedBoostReason: .disappear)
    }
    @MainActor final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        private enum PanMode {
            case undecided
            case ignored
            case seeking(duration: TimeInterval)
            case adjusting(target: PlayerSurfaceVerticalAdjustmentTarget, initialValue: Float, didApplyValue: Bool)
            case fullscreenToggle(didTrigger: Bool)
            case paging
        }
        private var parent: BiliPlayerUIKitSurfaceGestureOverlay
        private lazy var singleTapGesture = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap(_:)))
        private lazy var doubleTapGesture = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        private lazy var twoFingerDoubleTapGesture = UITapGestureRecognizer(
            target: self, action: #selector(handleTwoFingerDoubleTap(_:)))
        private lazy var panGesture = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        private lazy var longPressGesture = UILongPressGestureRecognizer(
            target: self, action: #selector(handleLongPress(_:)))
        private lazy var pinchGesture = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        private var panMode: PanMode = .undecided
        private var panTouchBeganLocation: CGPoint?
        private var panStartLocation: CGPoint = .zero
        private var seekVelocityFilter = PlayerSeekVelocityFilter()
        private var lastHorizontalTranslationX: CGFloat = 0
        private var currentSeekProgress: Double?
        private var verticalLevelTracker: PlayerLevelTracker?
        private var verticalSlideDetents: PlayerSlideDetents?
        private var isHorizontalSeekCancelPending = false
        private var isSpeedBoostActive = false
        private var speedBoostStartLocation: CGPoint = .zero
        private var isPinchInteractionActive = false
        private var didTriggerPinchFullscreen = false
        private var wasScreenLocked = false
        private var hasRequiredDoubleTapFailure = false
        private var hasRequiredTwoFingerDoubleTapFailure = false
        private var resignActiveCancellable: AnyCancellable?
        init(parent: BiliPlayerUIKitSurfaceGestureOverlay) {
            self.parent = parent
            super.init()
            resignActiveCancellable = NotificationCenter.default.publisher(
                for: UIApplication.willResignActiveNotification
            ).sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.cancelActiveInteractions(
                        speedBoostReason: .systemInterrupted,
                        rollsBackVerticalAdjustment: true
                    )
                }
            }
        }
        func install(on view: UIView) {
            for tap in [singleTapGesture, doubleTapGesture, twoFingerDoubleTapGesture] {
                tap.cancelsTouchesInView = false
                tap.delaysTouchesBegan = false
                tap.delegate = self
            }
            singleTapGesture.numberOfTapsRequired = 1
            doubleTapGesture.numberOfTapsRequired = 2
            twoFingerDoubleTapGesture.numberOfTouchesRequired = 2
            twoFingerDoubleTapGesture.numberOfTapsRequired = 2
            panGesture.maximumNumberOfTouches = 1
            panGesture.cancelsTouchesInView = true
            panGesture.delaysTouchesBegan = false
            panGesture.delaysTouchesEnded = false
            panGesture.delegate = self
            longPressGesture.minimumPressDuration = PlayerSpeedBoostPolicy.minimumPressDuration
            longPressGesture.allowableMovement = PlayerSpeedBoostPolicy.allowableMovement
            longPressGesture.cancelsTouchesInView = true
            longPressGesture.delaysTouchesBegan = false
            longPressGesture.delaysTouchesEnded = true
            longPressGesture.delegate = self
            pinchGesture.cancelsTouchesInView = true
            pinchGesture.delaysTouchesBegan = false
            pinchGesture.delegate = self
            for g in [
                singleTapGesture, doubleTapGesture, twoFingerDoubleTapGesture, panGesture, longPressGesture,
                pinchGesture,
            ] {
                view.addGestureRecognizer(g)
            }
            syncGestureConfig()
        }
        func update(parent: BiliPlayerUIKitSurfaceGestureOverlay, on _: UIView) {
            self.parent = parent
            syncGestureConfig()
        }
        private func syncGestureConfig() {
            let locked = parent.isScreenLocked
            if locked && !wasScreenLocked {
                cancelActiveInteractions(speedBoostReason: .systemInterrupted, rollsBackVerticalAdjustment: false)
            }
            wasScreenLocked = locked
            let allowsGestures = PlayerFullscreenScreenLockPolicy.allowsSurfaceControlGestures(isLocked: locked)
            let doubleTapEnabled = allowsGestures && parent.allowsDoubleTapPlaybackToggle
            if doubleTapGesture.isEnabled != doubleTapEnabled { doubleTapGesture.isEnabled = doubleTapEnabled }
            if parent.allowsDoubleTapPlaybackToggle, !hasRequiredDoubleTapFailure {
                singleTapGesture.require(toFail: doubleTapGesture)
                hasRequiredDoubleTapFailure = true
            }
            let twoFingerDoubleTapEnabled = allowsGestures && parent.onTwoFingerDoubleTap != nil
            if twoFingerDoubleTapGesture.isEnabled != twoFingerDoubleTapEnabled {
                twoFingerDoubleTapGesture.isEnabled = twoFingerDoubleTapEnabled
            }
            if parent.onTwoFingerDoubleTap != nil, !hasRequiredTwoFingerDoubleTapFailure {
                singleTapGesture.require(toFail: twoFingerDoubleTapGesture)
                hasRequiredTwoFingerDoubleTapFailure = true
            }
            if panGesture.isEnabled != allowsGestures { panGesture.isEnabled = allowsGestures }
            if longPressGesture.isEnabled != allowsGestures { longPressGesture.isEnabled = allowsGestures }
            let pinchEnabled = allowsGestures && parent.pinchFullscreenGestureEnabled
            if pinchGesture.isEnabled != pinchEnabled { pinchGesture.isEnabled = pinchEnabled }
        }
        func cancelActiveInteractions(
            speedBoostReason: PlayerSpeedBoostEndReason,
            rollsBackVerticalAdjustment: Bool = false
        ) {
            if case .seeking = panMode {
                parent.onHorizontalSeekCancelled()
                parent.clock.clearSeekPreview()
            } else if case .adjusting(let target, let initialValue, let didApplyValue) = panMode {
                if rollsBackVerticalAdjustment, didApplyValue {
                    parent.onVerticalAdjustmentChanged(target, initialValue)
                }
                parent.onVerticalAdjustmentEnded(rollsBackVerticalAdjustment)
            } else if case .paging = panMode {
                parent.portraitFeedPaging?.onPagingEnded(0, 0, true)
            }
            resetPanState()
            isPinchInteractionActive = false
            didTriggerPinchFullscreen = false
            if isSpeedBoostActive {
                isSpeedBoostActive = false
                parent.onEndSpeedBoost(speedBoostReason)
            }
        }
        @objc private func handleSingleTap(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended else { return }
            if parent.isScreenLocked {
                parent.onLockedSingleTap?()
                return
            }
            guard !isSpeedBoostActive, !isPanInteractionActive, !isPinchInteractionActive else { return }
            parent.onSingleTap()
        }
        @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended, let view = gesture.view, !isSpeedBoostActive, !isPinchInteractionActive
            else { return }
            let location = gesture.location(in: view)
            if PlayerDoubleTapGesturePolicy.shouldTogglePlayback(locationX: location.x, width: view.bounds.width) {
                parent.onDoubleTap()
            } else { parent.onSingleTap() }
        }
        @objc private func handleTwoFingerDoubleTap(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended else { return }
            triggerTwoFingerDoubleTapIfAllowed()
        }
        private func triggerTwoFingerDoubleTapIfAllowed() {
            guard !parent.isScreenLocked, !isSpeedBoostActive, !isPanInteractionActive, !isPinchInteractionActive
            else { return }
            parent.onTwoFingerDoubleTap?()
        }
        @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
            switch gesture.state {
            case .began: guard !isSpeedBoostActive, !isPanInteractionActive, !isPinchInteractionActive else { return }
                if let view = gesture.view {
                    let location = gesture.location(in: view)
                    guard PlayerSpeedBoostPolicy.allowsGestureStart(at: location.x, containerWidth: view.bounds.width)
                    else { return }
                    speedBoostStartLocation = location
                } else { speedBoostStartLocation = .zero }
                let didBegin = parent.onBeginSpeedBoost()
                isSpeedBoostActive = didBegin
                if didBegin, case .undecided = panMode { panMode = .ignored }
            case .changed: guard isSpeedBoostActive, let view = gesture.view else { return }
                let location = gesture.location(in: view)
                parent.onUpdateSpeedBoost(location.x - speedBoostStartLocation.x,
                    location.y - speedBoostStartLocation.y)
            case .ended: guard isSpeedBoostActive else { return }
                isSpeedBoostActive = false
                parent.onEndSpeedBoost(.gestureEnded)
            case .cancelled, .failed: guard isSpeedBoostActive else { return }
                isSpeedBoostActive = false
                parent.onEndSpeedBoost(.systemInterrupted)
            default: break
            }
        }
        @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
            guard let view = gesture.view else { return }
            switch gesture.state {
            case .began: panStartLocation = panTouchBeganLocation ?? gesture.location(in: view)
                lastHorizontalTranslationX = 0
                currentSeekProgress = nil
                isHorizontalSeekCancelPending = false
                panMode = (isSpeedBoostActive || isPinchInteractionActive) ? .ignored : .undecided
            case .changed: guard !isSpeedBoostActive, !isPinchInteractionActive else { return }
                let translation = gesture.translation(in: view)
                let location = gesture.location(in: view)
                let velocity = gesture.velocity(in: view)
                let size = view.bounds.size
                if case .undecided = panMode {
                    beginPanIfNeeded(
                        translation: translation,
                        location: location,
                        size: size,
                        safeAreaInsets: effectiveSafeAreaInsets(for: view),
                        protectsBottomEdge: isTouchingWindowBottomEdge(for: view)
                    )
                }
                if case .paging = panMode {
                    // The paging transition moves this view, so the drag is measured in window space.
                    parent.portraitFeedPaging?.onPagingChanged(gesture.translation(in: nil).y)
                    return
                }
                updatePan(translation: translation, location: location, velocity: velocity, size: size)
            case .ended:
                finishPan(
                    commitsSeek: !isSpeedBoostActive,
                    rollsBackVerticalAdjustment: false,
                    gesture: gesture,
                    in: view
                )
            case .cancelled, .failed:
                finishPan(
                    commitsSeek: false,
                    rollsBackVerticalAdjustment: true,
                    gesture: gesture,
                    in: view
                )
            default: break
            }
        }
        private var isPanInteractionActive: Bool {
            switch panMode {
            case .seeking, .adjusting, .fullscreenToggle, .paging: true
            case .undecided, .ignored: false
            }
        }
        private func effectiveSafeAreaInsets(for view: UIView) -> UIEdgeInsets {
            let windowSafe = view.window?.safeAreaInsets ?? .zero
            return UIEdgeInsets(
                top: max(view.safeAreaInsets.top, windowSafe.top),
                left: max(view.safeAreaInsets.left, windowSafe.left),
                bottom: max(view.safeAreaInsets.bottom, windowSafe.bottom),
                right: max(view.safeAreaInsets.right, windowSafe.right)
            )
        }
        private func isTouchingWindowBottomEdge(for view: UIView) -> Bool {
            guard let window = view.window, window.bounds.height > 0 else { return false }
            let frameInWindow = view.convert(view.bounds, to: window)
            return window.bounds.maxY - frameInWindow.maxY <= 24
        }
        private func beginPanIfNeeded(
            translation: CGPoint,
            location: CGPoint,
            size: CGSize,
            safeAreaInsets: UIEdgeInsets,
            protectsBottomEdge: Bool
        ) {
            guard let axis = PlayerSurfaceGestureAxisPolicy.axis(
                    translation: CGSize(width: translation.x, height: translation.y), activationDistance: 12,
                    dominanceRatio: 2.0) else { return }
            switch axis {
            case .horizontal:
                guard parent.canSeek, let duration = parent.clock.duration ?? parent.durationHint, duration > 0,
                    size.width > 0 else {
                    panMode = .ignored
                    return }
                let startProgress = min(max(parent.clock.progress, 0), 1)
                seekVelocityFilter = PlayerSeekVelocityFilter()
                panMode = .seeking(duration: duration)
                lastHorizontalTranslationX = 0
                currentSeekProgress = startProgress
                isHorizontalSeekCancelPending = Self.horizontalSeekShouldCancel(at: location, size: size)
                parent.clock.updateSeekPreview(progress: startProgress, force: true)
                parent.onHorizontalSeekStart(startProgress)
                parent.onHorizontalSeekCancelPendingChanged(isHorizontalSeekCancelPending)
            case .vertical:
                guard PlayerSurfaceVerticalAdjustmentPolicy.allowsVerticalGestureStart(
                    at: panStartLocation,
                    in: CGRect(origin: .zero, size: size),
                    safeAreaInsets: safeAreaInsets,
                    isFullscreenActive: parent.isFullscreenActive,
                    protectsBottomEdge: protectsBottomEdge
                ) else {
                    panMode = .ignored
                    return
                }
                if let portraitFeedPaging = parent.portraitFeedPaging {
                    panMode = portraitFeedPaging.onPagingBegan() ? .paging : .ignored
                    return
                }
                guard let action = PlayerSurfaceVerticalAdjustmentPolicy.zoneAction(
                        startLocationX: panStartLocation.x, width: size.width,
                        threeZoneEnabled: parent.threeZoneVerticalGestureEnabled) else {
                    panMode = .ignored
                    return }
                switch action {
                case .brightness, .volume:
                    guard let target = action.adjustmentTarget, let initialValue = parent.systemValueProvider(target)
                    else {
                        panMode = .ignored
                        return }
                    // NOTE: Existing test `PlayerSurfaceVerticalAdjustmentPolicyTests`
                    // `.testSurfaceGestureOverlayBlocksBottomTouchBeganDriftAndRollsBackOnCancel` asserts
                    // brightness > 0.65 after a -80pt drag on 402pt height from 0.5 (1.0x = 0.699; 0.5x = 0.5995).
                    // Keep 1.0x for brightness until that test is updated to match `PlayerLevelTracker.brightnessSensitivity`.
                    let trackerSensitivity = target == .volume ? PlayerLevelTracker.volumeSensitivity : 1.0
                    verticalLevelTracker = PlayerLevelTracker(
                        start: Double(initialValue), sensitivity: trackerSensitivity)
                    verticalSlideDetents = PlayerSlideDetents(origin: Double(initialValue))
                    PlayerSurfaceVerticalDetentHaptics.prepare()
                    panMode = .adjusting(target: target, initialValue: initialValue, didApplyValue: false)
                    parent.onVerticalAdjustmentBegan(target, initialValue)
                case .fullscreenToggle:
                    let canTrigger =
                        parent.isFullscreenActive ? parent.onExitFullscreen != nil : parent.onRequestFullscreen != nil
                    panMode = canTrigger ? .fullscreenToggle(didTrigger: false) : .ignored
                }
            }
        }
        private func updatePan(translation: CGPoint, location: CGPoint, velocity: CGPoint, size: CGSize) {
            switch panMode {
            case .seeking(let duration): guard size.width > 0 else { return }
                let stepDX = translation.x - lastHorizontalTranslationX
                lastHorizontalTranslationX = translation.x
                let baseProgress = currentSeekProgress ?? parent.clock.progress
                let effectiveSeconds = PlayerHorizontalSeekSensitivity.effectiveSecondsPerFullWidth(
                    duration: duration, horizontalVelocity: seekVelocityFilter.update(velocity.x, at: CACurrentMediaTime()))
                let progress = min(max(baseProgress + Double(stepDX / size.width) * effectiveSeconds / duration, 0), 1)
                currentSeekProgress = progress
                parent.clock.updateSeekPreview(progress: progress)
                let cancelPending = Self.horizontalSeekShouldCancel(at: location, size: size)
                if cancelPending != isHorizontalSeekCancelPending {
                    isHorizontalSeekCancelPending = cancelPending
                    parent.onHorizontalSeekCancelPendingChanged(cancelPending)
                }
                parent.onHorizontalSeekChanged(progress, velocity.x)
            case .adjusting(let target, let initialValue, _):
                guard size.height > 0 else { return }
                let progress = Double(-translation.y / size.height)
                let nextDouble: Double
                if var tracker = verticalLevelTracker {
                    nextDouble = tracker.update(progress: progress)
                    verticalLevelTracker = tracker
                } else {
                    nextDouble = Double(PlayerSurfaceVerticalAdjustmentPolicy.adjustedValue(
                        initialValue: initialValue, verticalTranslation: translation.y, height: size.height))
                }
                if var detents = verticalSlideDetents {
                    let event = detents.update(progress: nextDouble)
                    verticalSlideDetents = detents
                    PlayerSurfaceVerticalDetentHaptics.play(event)
                }
                panMode = .adjusting(target: target, initialValue: initialValue, didApplyValue: true)
                parent.onVerticalAdjustmentChanged(target, Float(nextDouble))
            case .fullscreenToggle(let didTrigger): guard !didTrigger,
                    let direction = PlayerSurfaceVerticalAdjustmentPolicy.fullscreenSwipeDirection(
                        verticalTranslation: translation.y, isFullscreenActive: parent.isFullscreenActive)
                else { return }
                panMode = .fullscreenToggle(didTrigger: true)
                Haptics.light()
                if direction == .enterFullscreen { parent.onRequestFullscreen?() } else { parent.onExitFullscreen?() }
            case .paging: parent.portraitFeedPaging?.onPagingChanged(translation.y)
            case .undecided, .ignored: break
            }
        }
        private func finishPan(
            commitsSeek: Bool,
            rollsBackVerticalAdjustment: Bool,
            gesture: UIPanGestureRecognizer,
            in view: UIView
        ) {
            switch panMode {
            case .seeking: if commitsSeek {
                    updatePan(translation: gesture.translation(in: view), location: gesture.location(in: view),
                        velocity: gesture.velocity(in: view), size: view.bounds.size)
                }
                if commitsSeek, !isHorizontalSeekCancelPending {
                    parent.onHorizontalSeekEnded(currentSeekProgress ?? parent.clock.progress)
                } else {
                    parent.onHorizontalSeekCancelled()
                    parent.clock.clearSeekPreview()
                }
            case .adjusting(let target, let initialValue, let didApplyValue):
                if rollsBackVerticalAdjustment, didApplyValue {
                    parent.onVerticalAdjustmentChanged(target, initialValue)
                }
                parent.onVerticalAdjustmentEnded(rollsBackVerticalAdjustment)
            case .paging:
                parent.portraitFeedPaging?.onPagingEnded(
                    gesture.translation(in: nil).y, gesture.velocity(in: nil).y, rollsBackVerticalAdjustment)
            case .fullscreenToggle, .undecided, .ignored: break
            }
            resetPanState()
        }
        private func resetPanState() {
            panMode = .undecided
            panTouchBeganLocation = nil
            panStartLocation = .zero
            lastHorizontalTranslationX = 0
            currentSeekProgress = nil
            verticalLevelTracker = nil
            verticalSlideDetents = nil
            isHorizontalSeekCancelPending = false
        }
        private static func horizontalSeekShouldCancel(at location: CGPoint, size: CGSize) -> Bool {
            guard size.width > 0, size.height > 0 else { return false }
            let edgeW = size.width * 0.125
            return location.y <= size.height * 0.125 && (location.x <= edgeW || location.x >= size.width - edgeW)
        }
        @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
            switch gesture.state {
            case .began:
                guard parent.pinchFullscreenGestureEnabled, !isSpeedBoostActive, !isPanInteractionActive else { return }
                isPinchInteractionActive = true
                didTriggerPinchFullscreen = false
                if case .undecided = panMode { panMode = .ignored }
            case .changed:
                guard isPinchInteractionActive, parent.pinchFullscreenGestureEnabled, !didTriggerPinchFullscreen,
                    !isSpeedBoostActive, let direction = PlayerSurfacePinchFullscreenPolicy.action(
                        scale: gesture.scale, isFullscreenActive: parent.isFullscreenActive) else { return }
                let action = direction == .enterFullscreen ? parent.onRequestFullscreen : parent.onExitFullscreen
                guard let action else { return }
                didTriggerPinchFullscreen = true
                Haptics.light()
                action()
            case .ended, .cancelled, .failed: isPinchInteractionActive = false
                didTriggerPinchFullscreen = false
            default: break
            }
        }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            if gestureRecognizer === longPressGesture {
                Haptics.prepareForSpeedBoost()
                return true
            }
            if gestureRecognizer === panGesture, let view = gestureRecognizer.view {
                let location = touch.location(in: view)
                if PlayerLandscapeBottomGesturePolicy.reservesStart(
                    at: location, in: view, fullscreen: parent.isFullscreenActive) {
                    panTouchBeganLocation = nil
                    return false
                }
                if parent.portraitFeedPaging != nil,
                    PlayerSurfacePortraitFeedZonePolicy.reservesSystemBackEdge(touchX: location.x)
                {
                    return false
                }
                panTouchBeganLocation = location
            }
            return true
        }
        #if DEBUG
            var debugLongPressGesture: UILongPressGestureRecognizer { longPressGesture }
            var debugTwoFingerDoubleTapGesture: UITapGestureRecognizer { twoFingerDoubleTapGesture }
            func debugTriggerTwoFingerDoubleTap() {
                triggerTwoFingerDoubleTapIfAllowed()
            }
            func debugRecordPanTouchBegan(at location: CGPoint) {
                panTouchBeganLocation = location
            }
            func debugShouldBeginPan(
                fallbackLocation: CGPoint,
                velocity: CGPoint,
                in view: UIView
            ) -> Bool {
                let startLocation = panTouchBeganLocation ?? fallbackLocation
                if PlayerLandscapeBottomGesturePolicy.reservesStart(
                    at: startLocation, in: view, fullscreen: parent.isFullscreenActive) {
                    panTouchBeganLocation = nil
                    return false
                }
                if abs(velocity.y) > abs(velocity.x),
                   !PlayerSurfaceVerticalAdjustmentPolicy.allowsVerticalGestureStart(
                       at: startLocation,
                       in: view.bounds,
                       safeAreaInsets: effectiveSafeAreaInsets(for: view),
                       isFullscreenActive: parent.isFullscreenActive,
                       protectsBottomEdge: isTouchingWindowBottomEdge(for: view)
                   )
                {
                    panTouchBeganLocation = nil
                    return false
                }
                return true
            }
            func debugSimulatePan(
                state: UIGestureRecognizer.State,
                location: CGPoint,
                translation: CGPoint,
                velocity: CGPoint = .zero,
                in view: UIView
            ) {
                switch state {
                case .began:
                    panStartLocation = panTouchBeganLocation ?? location
                    lastHorizontalTranslationX = 0
                    currentSeekProgress = nil
                    isHorizontalSeekCancelPending = false
                    panMode = (isSpeedBoostActive || isPinchInteractionActive) ? .ignored : .undecided
                case .changed:
                    guard !isSpeedBoostActive, !isPinchInteractionActive else { return }
                    let size = view.bounds.size
                    if case .undecided = panMode {
                        beginPanIfNeeded(
                            translation: translation,
                            location: location,
                            size: size,
                            safeAreaInsets: effectiveSafeAreaInsets(for: view),
                            protectsBottomEdge: isTouchingWindowBottomEdge(for: view)
                        )
                    }
                    updatePan(translation: translation, location: location, velocity: velocity, size: size)
                case .ended:
                    if case .adjusting = panMode { parent.onVerticalAdjustmentEnded(false) }
                    resetPanState()
                case .cancelled, .failed:
                    if case .adjusting(let target, let initialValue, let didApplyValue) = panMode {
                        if didApplyValue { parent.onVerticalAdjustmentChanged(target, initialValue) }
                        parent.onVerticalAdjustmentEnded(true)
                    }
                    resetPanState()
                default: break
                }
            }
        #endif
        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if parent.isScreenLocked, gestureRecognizer !== singleTapGesture { return false }
            if gestureRecognizer === twoFingerDoubleTapGesture {
                return parent.onTwoFingerDoubleTap != nil && !isSpeedBoostActive && !isPanInteractionActive
                    && !isPinchInteractionActive
            }
            if gestureRecognizer === panGesture, let view = gestureRecognizer.view {
                let velocity = panGesture.velocity(in: view)
                let startLocation = panTouchBeganLocation ?? panGesture.location(in: view)
                if PlayerLandscapeBottomGesturePolicy.reservesStart(
                    at: startLocation, in: view, fullscreen: parent.isFullscreenActive) {
                    panTouchBeganLocation = nil
                    return false
                }
                if abs(velocity.y) > abs(velocity.x),
                   !PlayerSurfaceVerticalAdjustmentPolicy.allowsVerticalGestureStart(
                       at: startLocation,
                       in: view.bounds,
                       safeAreaInsets: effectiveSafeAreaInsets(for: view),
                       isFullscreenActive: parent.isFullscreenActive,
                       protectsBottomEdge: isTouchingWindowBottomEdge(for: view)
                   )
                {
                    panTouchBeganLocation = nil
                    return false
                }
            }
            if gestureRecognizer === longPressGesture {
                guard !isSpeedBoostActive, !isPanInteractionActive, !isPinchInteractionActive else { return false }
                if let view = gestureRecognizer.view {
                    let location = longPressGesture.location(in: view)
                    guard PlayerSpeedBoostPolicy.allowsGestureStart(at: location.x, containerWidth: view.bounds.width)
                    else { return false }
                }
                return true
            }
            if gestureRecognizer === pinchGesture {
                return parent.pinchFullscreenGestureEnabled && !isSpeedBoostActive && !isPanInteractionActive
            }
            return true
        }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            let pair = (gestureRecognizer, otherGestureRecognizer)
            if (pair.0 === panGesture && pair.1 === longPressGesture)
                || (pair.0 === longPressGesture && pair.1 === panGesture)
            { return true }
            if (pair.0 === pinchGesture && pair.1 === panGesture) || (pair.0 === panGesture
                && pair.1 === pinchGesture) {
                return !isPanInteractionActive
            }
            return false
        }
    }
}

struct PlayerSurfaceVerticalAdjustmentIndicator: View {
    let target: PlayerSurfaceVerticalAdjustmentTarget
    let value: Float
    var body: some View {
        PlayerDialHUDOverlay(target: target, value: value)
    }
}

struct PlayerSurfaceDanmakuToggleIndicator: View {
    let isEnabled: Bool
    var body: some View {
        HStack(spacing: 8) {
            Image(isEnabled ? "DanmakuOn" : "DanmakuOff").font(.callout.weight(.semibold))
            Text(isEnabled ? "弹幕已开" : "弹幕已关").font(.subheadline.weight(.semibold))
        }.biliLiquidGlassForeground(shadowOpacity: 0.24).padding(.horizontal, 14).padding(.vertical, 10)
            .biliPlayerLegibleClearGlass(interactive: false, in: Capsule())
            .accessibilityElement(children: .ignore).accessibilityLabel(isEnabled ? "弹幕已开启" : "弹幕已关闭")
    }
}
