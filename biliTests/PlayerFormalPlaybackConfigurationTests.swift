import AVFoundation
import AVKit
import MediaPlayer
import SwiftUI
import UIKit
import XCTest

@testable import bili

#if DEBUG
final class PlayerFormalPlaybackConfigurationTests: XCTestCase {
    @MainActor func testTelegramProgressThumbTracksPlaybackPosition() {
        let width: CGFloat = 200
        let diameter: CGFloat = 16
        XCTAssertEqual(
            PlayerNativeProgressSlider.thumbLeadingOffset(progress: 0, width: width, thumbDiameter: diameter), 0)
        XCTAssertEqual(
            PlayerNativeProgressSlider.thumbLeadingOffset(progress: 0.5, width: width, thumbDiameter: diameter), 92)
        XCTAssertEqual(
            PlayerNativeProgressSlider.thumbLeadingOffset(progress: 1, width: width, thumbDiameter: diameter), 184)
    }
    @MainActor func testBottomEdgeHairlineProgressStyleUsesSlimTrackAndExpandsWhileEditing() {
        XCTAssertTrue(PlayerNativeProgressStyle.bottomEdgeHairline.usesEdgeToEdgeBottomAlignment)
        XCTAssertFalse(PlayerNativeProgressStyle.telegram.usesEdgeToEdgeBottomAlignment)
        XCTAssertFalse(PlayerNativeProgressStyle.standard.usesEdgeToEdgeBottomAlignment)
        XCTAssertEqual(
            PlayerNativeProgressSlider.resolvedTrackHeight(
                for: .bottomEdgeHairline, isEditing: false, sliderVisualScale: 0.82), 8.0, accuracy: 0.001)
        XCTAssertEqual(
            PlayerNativeProgressSlider.resolvedTrackHeight(
                for: .bottomEdgeHairline, isEditing: true, sliderVisualScale: 0.82), 13.0, accuracy: 0.001)
        XCTAssertEqual(PlayerNativeProgressSlider.bottomEdgeLayoutHeight, 28.0, accuracy: 0.001)
        XCTAssertEqual(PlayerNativeProgressSlider.bottomEdgeHitHeight, 44.0, accuracy: 0.001)
        XCTAssertEqual(
            PlayerNativeProgressSlider.resolvedTrackHeight(for: .telegram, isEditing: false, sliderVisualScale: 0.92),
            8.0, accuracy: 0.001)
        XCTAssertEqual(
            PlayerNativeProgressSlider.resolvedTrackHeight(for: .telegram, isEditing: true, sliderVisualScale: 0.92),
            10.0, accuracy: 0.001)

        // All full-height bottom progress bars (portrait/landscape/swipe-feed/audio) use pure clear glass with a
        // transparent unplayed track, no redundant manual white border, and restrained translucent played fill.
        XCTAssertTrue(
            PlayerNativeProgressTrackStylePolicy.usesClearGlassTrack(
                style: .bottomEdgeHairline, usesCompactTrack: false, isEditing: false))
        XCTAssertEqual(
            PlayerNativeProgressTrackStylePolicy.unplayedTrackOpacity(
                style: .bottomEdgeHairline, usesCompactTrack: false, isEditing: false), 0, accuracy: 0.001)
        XCTAssertEqual(
            PlayerNativeProgressTrackStylePolicy.unplayedTrackOpacity(
                style: .bottomEdgeHairline, usesCompactTrack: false, isEditing: true), 0, accuracy: 0.001)
        XCTAssertEqual(
            PlayerNativeProgressTrackStylePolicy.unplayedTrackOpacity(
                style: .telegram, usesCompactTrack: false, isEditing: false), 0, accuracy: 0.001)
        XCTAssertLessThanOrEqual(
            PlayerNativeProgressTrackStylePolicy.playedTrackOpacity(isEditing: false, highContrast: false), 0.60)
        XCTAssertGreaterThan(
            PlayerNativeProgressTrackStylePolicy.playedTrackOpacity(isEditing: true, highContrast: false),
            PlayerNativeProgressTrackStylePolicy.playedTrackOpacity(isEditing: false, highContrast: false))
        XCTAssertGreaterThan(
            PlayerNativeProgressTrackStylePolicy.playedTrackOpacity(isEditing: false, highContrast: true), 0.80)
        // Compact 3.5 pt idle hairline retains subtle unplayed visibility, switching to clear glass when expanded.
        XCTAssertFalse(
            PlayerNativeProgressTrackStylePolicy.usesClearGlassTrack(
                style: .bottomEdgeHairline, usesCompactTrack: true, isEditing: false))
        XCTAssertGreaterThan(
            PlayerNativeProgressTrackStylePolicy.unplayedTrackOpacity(
                style: .bottomEdgeHairline, usesCompactTrack: true, isEditing: false), 0)
        XCTAssertTrue(
            PlayerNativeProgressTrackStylePolicy.usesClearGlassTrack(
                style: .bottomEdgeHairline, usesCompactTrack: true, isEditing: true))
        XCTAssertEqual(
            PlayerNativeProgressTrackStylePolicy.unplayedTrackOpacity(
                style: .bottomEdgeHairline, usesCompactTrack: true, isEditing: true), 0, accuracy: 0.001)
    }
    @MainActor func testAdaptivePlayerControlMetricsScaleAcrossPhoneDuoAndIPad() {
        let duoCover = PlayerNativeControlMetrics.adaptive(
            for: CGSize(width: 381, height: 214), horizontalSizeClass: .compact, verticalSizeClass: .regular,
            isFullscreen: false)
        XCTAssertEqual(duoCover.controlHeight, 32)
        XCTAssertEqual(duoCover.horizontalEdgeInset, 16)
        XCTAssertNil(duoCover.maxChromeWidth)
        let compactPhone = PlayerNativeControlMetrics.adaptive(
            for: CGSize(width: 390, height: 220), horizontalSizeClass: .compact, verticalSizeClass: .regular,
            isFullscreen: false)
        XCTAssertEqual(compactPhone.controlHeight, 32)
        XCTAssertEqual(compactPhone.horizontalEdgeInset, 16)
        let proMaxInline = PlayerNativeControlMetrics.adaptive(
            for: CGSize(width: 440, height: 248), horizontalSizeClass: .compact, verticalSizeClass: .regular,
            isFullscreen: false)
        XCTAssertEqual(proMaxInline.controlHeight, 34)
        XCTAssertEqual(proMaxInline.horizontalEdgeInset, 20)
        let portraitFullscreen = PlayerNativeControlMetrics.adaptive(
            for: CGSize(width: 440, height: 956), horizontalSizeClass: .compact, verticalSizeClass: .regular,
            isFullscreen: true)
        XCTAssertEqual(portraitFullscreen.controlHeight, 38)
        XCTAssertEqual(portraitFullscreen.horizontalEdgeInset, 16)
        let duoInner = PlayerNativeControlMetrics.adaptive(
            for: CGSize(width: 669, height: 376), horizontalSizeClass: .regular, verticalSizeClass: .regular,
            isFullscreen: false)
        XCTAssertEqual(duoInner.controlHeight, 38)
        XCTAssertEqual(duoInner.horizontalEdgeInset, 24)
        let landscapeFullscreen = PlayerNativeControlMetrics.adaptive(
            for: CGSize(width: 956, height: 440), horizontalSizeClass: .compact, verticalSizeClass: .compact,
            isFullscreen: true, isLandscapeFullscreen: true)
        XCTAssertEqual(landscapeFullscreen.controlHeight, 44)
        XCTAssertEqual(landscapeFullscreen.iconSize, 17)
        XCTAssertEqual(landscapeFullscreen.horizontalEdgeInset, 28)
        XCTAssertNil(landscapeFullscreen.maxChromeWidth)
        let iPadWideFullscreen = PlayerNativeControlMetrics.adaptive(
            for: CGSize(width: 1366, height: 1024), horizontalSizeClass: .regular, verticalSizeClass: .regular,
            isFullscreen: true, isLandscapeFullscreen: true)
        XCTAssertEqual(iPadWideFullscreen.controlHeight, 44)
        XCTAssertEqual(iPadWideFullscreen.iconSize, 17)
        XCTAssertEqual(iPadWideFullscreen.horizontalEdgeInset, 32)
        XCTAssertNil(iPadWideFullscreen.maxChromeWidth)
    }
    @MainActor func testFineScrubCalculatorScalesProgressAndClampsCleanly() {
        XCTAssertEqual(PlayerNativeProgressScrubCalculator.fineScrubScale(verticalLift: 0), 1.0, accuracy: 0.001)
        XCTAssertEqual(PlayerNativeProgressScrubCalculator.fineScrubScale(verticalLift: 31.9), 1.0, accuracy: 0.001)
        XCTAssertEqual(PlayerNativeProgressScrubCalculator.fineScrubScale(verticalLift: 32), 0.5, accuracy: 0.001)
        XCTAssertEqual(PlayerNativeProgressScrubCalculator.fineScrubScale(verticalLift: 63.9), 0.5, accuracy: 0.001)
        XCTAssertEqual(PlayerNativeProgressScrubCalculator.fineScrubScale(verticalLift: 64), 0.25, accuracy: 0.001)
        XCTAssertEqual(PlayerNativeProgressScrubCalculator.fineScrubScale(verticalLift: 120), 0.25, accuracy: 0.001)
        XCTAssertEqual(
            PlayerNativeProgressScrubCalculator.adjustedProgress(
                anchorProgress: 0.5, anchorX: 100, currentX: 140, width: 200, scale: 1.0), 0.7, accuracy: 0.0001)
        XCTAssertEqual(
            PlayerNativeProgressScrubCalculator.adjustedProgress(
                anchorProgress: 0.5, anchorX: 100, currentX: 140, width: 200, scale: 0.5), 0.6, accuracy: 0.0001)
        XCTAssertEqual(
            PlayerNativeProgressScrubCalculator.adjustedProgress(
                anchorProgress: 0.5, anchorX: 100, currentX: 140, width: 200, scale: 0.25), 0.55, accuracy: 0.0001)
        XCTAssertEqual(
            PlayerNativeProgressScrubCalculator.adjustedProgress(
                anchorProgress: 0.9, anchorX: 100, currentX: 300, width: 200, scale: 1.0), 1.0, accuracy: 0.0001)
        XCTAssertEqual(
            PlayerNativeProgressScrubCalculator.adjustedProgress(
                anchorProgress: 0.1, anchorX: 100, currentX: 0, width: 200, scale: 1.0), 0.0, accuracy: 0.0001)
        XCTAssertEqual(
            PlayerNativeProgressScrubCalculator.adjustedProgress(
                anchorProgress: 0.5, anchorX: 100, currentX: 140, width: 0, scale: 1.0), 0.0, accuracy: 0.0001)
    }
    @MainActor func testPortraitSubtitleLayerUsesCompactBottomClearanceWithBottomEdgeControls() {
        XCTAssertEqual(
            VideoDetailPlayerSurfaceSubtitleLayer.resolvedBottomPadding(
                controlsVisible: false, isFullscreen: false, contentBottomInset: 0), 24, accuracy: 0.001)
        XCTAssertEqual(
            VideoDetailPlayerSurfaceSubtitleLayer.resolvedBottomPadding(
                controlsVisible: true, isFullscreen: false, contentBottomInset: 0), 48, accuracy: 0.001)
        XCTAssertEqual(
            VideoDetailPlayerSurfaceSubtitleLayer.resolvedBottomPadding(
                controlsVisible: true, isFullscreen: true, contentBottomInset: 12), 82, accuracy: 0.001)
    }
    @MainActor func testControlsOverlayShowsOnlyProgressBarWhileScrubbing() {
        // Surface horizontal swipe when controls were hidden -> only progress bar appears, button row unmounted
        let hiddenSurfaceScrub = PlayerControlsOverlayPresentation.resolve(
            showsActivePlaybackControls: false, playbackControlsOpacity: 0, playbackControlsAllowsHitTesting: false,
            activeScrubSource: .surfaceGesture, allowsProgressOnlyOverlay: true)
        XCTAssertTrue(hiddenSurfaceScrub.isProgressOnlyScrubbing)
        XCTAssertFalse(hiddenSurfaceScrub.showsAuxiliaryChrome)
        XCTAssertEqual(hiddenSurfaceScrub.auxiliaryChromeOpacity, 0, accuracy: 0.001)
        XCTAssertFalse(hiddenSurfaceScrub.auxiliaryChromeAllowsHitTesting)
        XCTAssertTrue(hiddenSurfaceScrub.showsPlaybackControlsContainer)
        XCTAssertFalse(hiddenSurfaceScrub.showsControlButtonRow)
        XCTAssertEqual(hiddenSurfaceScrub.playbackControlsContainerOpacity, 1, accuracy: 0.001)
        XCTAssertFalse(hiddenSurfaceScrub.playbackControlsContainerAllowsHitTesting)
        // End of surface swipe while controls remain hidden -> button row stays false (cannot flash during dismiss)
        let hiddenAfterSwipe = PlayerControlsOverlayPresentation.resolve(
            showsActivePlaybackControls: false, playbackControlsOpacity: 0, playbackControlsAllowsHitTesting: false,
            activeScrubSource: nil, allowsProgressOnlyOverlay: true)
        XCTAssertFalse(hiddenAfterSwipe.isProgressOnlyScrubbing)
        XCTAssertFalse(hiddenAfterSwipe.showsAuxiliaryChrome)
        XCTAssertFalse(hiddenAfterSwipe.showsPlaybackControlsContainer)
        XCTAssertFalse(hiddenAfterSwipe.showsControlButtonRow)
        // Direct progress slider drag when controls were visible -> hides all other chrome, keeps slider hit-testable
        let directSliderScrub = PlayerControlsOverlayPresentation.resolve(
            showsActivePlaybackControls: true, playbackControlsOpacity: 1, playbackControlsAllowsHitTesting: true,
            activeScrubSource: .nativeProgress, allowsProgressOnlyOverlay: true)
        XCTAssertTrue(directSliderScrub.isProgressOnlyScrubbing)
        XCTAssertFalse(directSliderScrub.showsAuxiliaryChrome)
        XCTAssertEqual(directSliderScrub.auxiliaryChromeOpacity, 0, accuracy: 0.001)
        XCTAssertFalse(directSliderScrub.auxiliaryChromeAllowsHitTesting)
        XCTAssertTrue(directSliderScrub.showsPlaybackControlsContainer)
        XCTAssertFalse(directSliderScrub.showsControlButtonRow)
        XCTAssertEqual(directSliderScrub.playbackControlsContainerOpacity, 1, accuracy: 0.001)
        XCTAssertTrue(directSliderScrub.playbackControlsContainerAllowsHitTesting)
        // End of scrub restores normal visibility when controls are active
        let idleVisible = PlayerControlsOverlayPresentation.resolve(
            showsActivePlaybackControls: true, playbackControlsOpacity: 1, playbackControlsAllowsHitTesting: true,
            activeScrubSource: nil, allowsProgressOnlyOverlay: true)
        XCTAssertFalse(idleVisible.isProgressOnlyScrubbing)
        XCTAssertTrue(idleVisible.showsAuxiliaryChrome)
        XCTAssertEqual(idleVisible.auxiliaryChromeOpacity, 1, accuracy: 0.001)
        XCTAssertTrue(idleVisible.auxiliaryChromeAllowsHitTesting)
        XCTAssertTrue(idleVisible.showsPlaybackControlsContainer)
        XCTAssertTrue(idleVisible.showsControlButtonRow)
        XCTAssertEqual(idleVisible.playbackControlsContainerOpacity, 1, accuracy: 0.001)
        XCTAssertTrue(idleVisible.playbackControlsContainerAllowsHitTesting)
        // SeekPreviewModel updates scrubState only across beginScrub / endScrub
        let previewModel = PlayerSeekPreviewModel()
        XCTAssertNil(previewModel.scrubState.activeSource)
        previewModel.beginScrub(api: nil, context: nil, source: .surfaceGesture, progress: 0.25, duration: 120)
        XCTAssertEqual(previewModel.scrubState.activeSource, .surfaceGesture)
        previewModel.endScrub()
        XCTAssertNil(previewModel.scrubState.activeSource)
    }
    @MainActor func testControlsOverlayKeepsButtonRowMountedButHiddenAndNonInteractiveWhileScrubbing() {
        let probeID = "test.player.controls.buttonRowProbe"
        for progressStyle in [PlayerNativeProgressStyle.bottomEdgeHairline, .telegram] {
            let clock = PlayerPlaybackClock()
            clock.update(time: 30, duration: 120, force: true)
            let scrubState = PlayerScrubChromeState()
            func makeChromeState(showsControls: Bool) -> BiliPlayerSurfaceChromeState {
                BiliPlayerSurfaceChromeState(
                    presentation: .embedded, surfaceOverlay: nil, rotationSnapshot: nil, seekSnapshot: nil,
                    appBackgroundRecoverySnapshot: nil, rotationFallbackCoverURL: nil, rotationSnapshotOpacity: 0,
                    seekSnapshotOpacity: 0, appBackgroundRecoverySnapshotOpacity: 0,
                    constrainsRotationSnapshotToVideoAspect: false, showsPlayerLoadingChrome: false, isBuffering: false,
                    isPlaying: true, hasPresentedPlayback: true, showsInlineLoadingProgress: false,
                    isUserSeeking: scrubState.isScrubbing, showsActivePlaybackControls: showsControls,
                    playbackControlsOpacity: showsControls ? 1 : 0, playbackControlsAllowsHitTesting: showsControls,
                    topLeadingControlsAccessory: nil, topCenterControlsAccessory: nil,
                    topTrailingControlsAccessory: nil, isFullscreenActive: false, controlsBottomLift: 0,
                    controlsHorizontalInset: 0, contentInsets: EdgeInsets(), errorMessage: nil)
            }
            func makeRootView(showsControls: Bool) -> AnyView {
                let actions = PlayerNativePlaybackControlsActions(
                    onScrubStart: { _ in }, onScrubChanged: { _ in }, onScrubEnded: { _ in }, onScrubCancelled: {},
                    onTogglePlayback: {}, onToggleDanmaku: {}, onToggleFullscreen: {})
                let controls = PlayerNativePlaybackControls(
                    clock: clock, seekUndo: clock.seekUndo, metrics: .portrait, layout: .standard, canSeek: true, isPlaying: true,
                    isDanmakuEnabled: true, showsDanmakuButton: false, canToggleFullscreen: true,
                    isFullscreenActive: false,
                    controlsAccessory: AnyView(ScrubButtonRowUIKitProbe(identifier: probeID)),
                    controlsCenterAccessory: nil, progressStyle: progressStyle, actions: actions)
                return AnyView(
                    BiliPlayerControlsOverlayLayer(
                        state: makeChromeState(showsControls: showsControls), playbackControls: AnyView(controls),
                        usesEdgeToEdgeBottomProgress: progressStyle.usesEdgeToEdgeBottomAlignment,
                        scrubState: scrubState, allowsProgressOnlyOverlay: true,
                        fullscreenSafeAreaOverride: EdgeInsets()
                    ).frame(width: 390, height: 220).ignoresSafeArea())
            }
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 400))
            let host = UIHostingController(rootView: makeRootView(showsControls: false))
            host.view.frame = window.bounds
            window.rootViewController = host
            window.makeKeyAndVisible()
            func flushLayout() {
                host.view.setNeedsLayout()
                host.view.layoutIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                host.view.layoutIfNeeded()
            }
            func findProbeButton(in view: UIView) -> UIButton? {
                if let button = view as? UIButton, button.accessibilityIdentifier == probeID { return button }
                for subview in view.subviews { if let match = findProbeButton(in: subview) { return match } }
                return nil
            }
            func effectiveOpacity(of view: UIView) -> Float {
                var value: Float = 1
                var currentLayer: CALayer? = view.layer
                while let layer = currentLayer {
                    value *= layer.opacity
                    currentLayer = layer.superlayer
                }
                return value
            }
            func isHitTestable(_ button: UIButton) -> (Bool, String) {
                let point = button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: host.view)
                let hit = host.view.hitTest(point, with: nil)
                let ok = hit.map { $0 === button || $0.isDescendant(of: button) } ?? false
                return (ok, "point=\(point) hostBounds=\(host.view.bounds) bounds=\(button.bounds) hit=\(String(describing: hit))")
            }
            // 1. Controls hidden + reactive surface swipe -> button row stays mounted, hidden, and non-interactive
            flushLayout()
            let initialButton = findProbeButton(in: host.view)
            XCTAssertNotNil(initialButton, "Style \(progressStyle): chrome stays mounted to avoid rebuild stutter")
            if let initialButton {
                XCTAssertEqual(effectiveOpacity(of: initialButton), 0, accuracy: 0.01)
                let probe = isHitTestable(initialButton)
                XCTAssertFalse(probe.0, probe.1)
            }
            scrubState.update(source: .surfaceGesture)
            flushLayout()
            let swipingButton = findProbeButton(in: host.view)
            XCTAssertTrue(swipingButton === initialButton)
            if let swipingButton {
                XCTAssertEqual(effectiveOpacity(of: swipingButton), 0, accuracy: 0.01)
                let probe = isHitTestable(swipingButton)
                XCTAssertFalse(probe.0, probe.1)
            }
            // 2. Controls visible + idle -> same UIButton instance becomes visible and interactive
            scrubState.update(source: nil)
            host.rootView = makeRootView(showsControls: true)
            flushLayout()
            let visibleButton = findProbeButton(in: host.view)
            XCTAssertTrue(visibleButton === initialButton, "Style \(progressStyle): showing controls reuses the mounted UIButton")
            if let visibleButton {
                XCTAssertEqual(effectiveOpacity(of: visibleButton), 1, accuracy: 0.01)
                let probe = isHitTestable(visibleButton)
                XCTAssertTrue(probe.0, probe.1)
            }
            // 3. Controls visible -> direct slider drag -> button row stays mounted, invisible, and non-interactive
            scrubState.update(source: .nativeProgress)
            flushLayout()
            let draggingButton = findProbeButton(in: host.view)
            XCTAssertTrue(draggingButton === initialButton, "Style \(progressStyle): scrubbing must not tear down UIKit button row")
            if let draggingButton {
                XCTAssertEqual(effectiveOpacity(of: draggingButton), 0, accuracy: 0.01)
                let probe = isHitTestable(draggingButton)
                XCTAssertFalse(probe.0, probe.1)
            }
            // 4. Release while controls stay visible -> same UIButton instance becomes visible and interactive again
            scrubState.update(source: nil)
            flushLayout()
            let restoredButton = findProbeButton(in: host.view)
            XCTAssertTrue(restoredButton === initialButton, "Style \(progressStyle): ending scrub reuses the same UIButton")
            if let restoredButton {
                XCTAssertEqual(effectiveOpacity(of: restoredButton), 1, accuracy: 0.01)
                let probe = isHitTestable(restoredButton)
                XCTAssertTrue(probe.0, probe.1)
            }
            // 5. Hide controls -> stays mounted, invisible, and non-interactive
            host.rootView = makeRootView(showsControls: false)
            flushLayout()
            let hiddenAgainButton = findProbeButton(in: host.view)
            XCTAssertTrue(hiddenAgainButton === initialButton)
            if let hiddenAgainButton {
                XCTAssertEqual(effectiveOpacity(of: hiddenAgainButton), 0, accuracy: 0.01)
                let probe = isHitTestable(hiddenAgainButton)
                XCTAssertFalse(probe.0, probe.1)
            }
            window.isHidden = true
            window.rootViewController = nil
        }
    }
    @MainActor func testLeadingControlsAccessoryMountsRightOfPlaybackToggleAndLeftOfTrailingAccessory() {
        let leadingProbeID = "test.player.controls.leadingProbe"
        let trailingProbeID = "test.player.controls.trailingProbe"
        for width in [CGFloat(390), CGFloat(852)] {
            let clock = PlayerPlaybackClock()
            clock.update(time: 30, duration: 120, force: true)
            let actions = PlayerNativePlaybackControlsActions(
                onScrubStart: { _ in }, onScrubChanged: { _ in }, onScrubEnded: { _ in }, onScrubCancelled: {},
                onTogglePlayback: {}, onToggleDanmaku: {}, onToggleFullscreen: {})
            let row = PlayerNativeControlButtonRow(
                clock: clock, metrics: width > 600 ? .landscape : .portrait, layout: .standard, isPlaying: true,
                isDanmakuEnabled: true, showsDanmakuButton: false, canToggleFullscreen: true,
                isFullscreenActive: width > 600,
                controlsLeadingAccessory: AnyView(ScrubButtonRowUIKitProbe(identifier: leadingProbeID)),
                controlsAccessory: AnyView(ScrubButtonRowUIKitProbe(identifier: trailingProbeID)),
                controlsCenterAccessory: nil, hidesTimeLabel: true, actions: actions
            ).frame(width: width, height: 44)
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 44))
            let host = UIHostingController(rootView: row)
            host.view.frame = window.bounds
            window.rootViewController = host
            window.makeKeyAndVisible()
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            host.view.layoutIfNeeded()
            func findProbe(id: String, in view: UIView) -> UIButton? {
                if let button = view as? UIButton, button.accessibilityIdentifier == id { return button }
                for subview in view.subviews { if let match = findProbe(id: id, in: subview) { return match } }
                return nil
            }
            let leadingButton = findProbe(id: leadingProbeID, in: host.view)
            let trailingButton = findProbe(id: trailingProbeID, in: host.view)
            XCTAssertNotNil(leadingButton, "Width \(width): leading accessory should mount")
            XCTAssertNotNil(trailingButton, "Width \(width): trailing accessory should mount")
            if let leadingButton, let trailingButton {
                let leadingFrame = leadingButton.convert(leadingButton.bounds, to: window)
                let trailingFrame = trailingButton.convert(trailingButton.bounds, to: window)
                XCTAssertGreaterThan(leadingFrame.minX, 0)
                XCTAssertLessThan(leadingFrame.maxX, trailingFrame.minX)
            }
            window.isHidden = true
            window.rootViewController = nil
        }
    }
    @MainActor func testSystemControlsHostViewKeepsVolumeViewVisibleAndFullSizedInsideClippedHost() {
        let host = PlayerSystemControlsHostView(frame: PlayerSystemControlsHostView.hiddenVolumeViewFrame)
        host.prepareForWindowHosting()
        XCTAssertFalse(host.clipsToBounds)
        XCTAssertFalse(host.volumeView.clipsToBounds)
        XCTAssertEqual(host.alpha, 1.0, accuracy: 0.001)
        XCTAssertFalse(host.volumeView.isHidden)
        XCTAssertEqual(host.volumeView.alpha, 1.0, accuracy: 0.001)
        XCTAssertTrue(host.volumeView.showsVolumeSlider)
        XCTAssertEqual(host.volumeView.frame, PlayerSystemControlsHostView.hiddenVolumeViewFrame)
        XCTAssertTrue(host.accessibilityElementsHidden)
    }
    @MainActor func testLivePlayerControlLayoutOnlyKeepsNavigationActions() {
        XCTAssertFalse(BiliPlayerControlLayout.live.showsProgress)
        XCTAssertFalse(BiliPlayerControlLayout.live.showsPlaybackToggle)
        XCTAssertFalse(BiliPlayerControlLayout.live.showsTimeLabel)
        XCTAssertFalse(BiliPlayerControlLayout.livePiliPod.showsProgress)
        XCTAssertTrue(BiliPlayerControlLayout.livePiliPod.showsPlaybackToggle)
        XCTAssertFalse(BiliPlayerControlLayout.livePiliPod.showsTimeLabel)
        XCTAssertTrue(BiliPlayerControlLayout.standard.showsProgress)
        XCTAssertTrue(BiliPlayerControlLayout.standard.showsPlaybackToggle)
        XCTAssertTrue(BiliPlayerControlLayout.standard.showsTimeLabel)
    }
    @MainActor func testSystemNowPlayingPublicationRequiresBackgroundAndListenOrBackgroundPlaybackMode() {
        XCTAssertTrue(PlayerSystemMediaPresentationPolicy.publishesNowPlayingInfo)
        XCTAssertFalse(
            PlayerSystemMediaPresentationPolicy.continuesPlaybackInBackground(
                playbackContentMode: .video, isLiveStream: false, backgroundPlaybackEnabled: false))
        XCTAssertTrue(
            PlayerSystemMediaPresentationPolicy.continuesPlaybackInBackground(
                playbackContentMode: .video, isLiveStream: false, backgroundPlaybackEnabled: true))
        XCTAssertTrue(
            PlayerSystemMediaPresentationPolicy.continuesPlaybackInBackground(
                playbackContentMode: .video, isLiveStream: true, backgroundPlaybackEnabled: true))
        XCTAssertTrue(
            PlayerSystemMediaPresentationPolicy.continuesPlaybackInBackground(
                playbackContentMode: .audioOnly, isLiveStream: false, backgroundPlaybackEnabled: false))
        XCTAssertEqual(PlayerSystemMediaPresentationPolicy.mediaType(for: .video), .video)
        XCTAssertEqual(PlayerSystemMediaPresentationPolicy.mediaType(for: .audioOnly), .audio)

        // Foreground playback must never publish Now Playing / Dynamic Island, even in listen or background-playback mode.
        XCTAssertFalse(
            PlayerNowPlayingPublicationPolicy.shouldPublish(
                isActive: true, wantsAutoplay: true, isPlaying: true, isTerminated: false, hasPlaybackFailure: false,
                playbackContentMode: .video, isLiveStream: false, backgroundPlaybackEnabled: false,
                isAppInBackground: false))
        XCTAssertFalse(
            PlayerNowPlayingPublicationPolicy.shouldPublish(
                isActive: true, wantsAutoplay: true, isPlaying: true, isTerminated: false, hasPlaybackFailure: false,
                playbackContentMode: .video, isLiveStream: false, backgroundPlaybackEnabled: true,
                isAppInBackground: false))
        XCTAssertFalse(
            PlayerNowPlayingPublicationPolicy.shouldPublish(
                isActive: true, wantsAutoplay: true, isPlaying: true, isTerminated: false, hasPlaybackFailure: false,
                playbackContentMode: .audioOnly, isLiveStream: false, backgroundPlaybackEnabled: false,
                isAppInBackground: false))

        // Background playback without listen mode or background-playback toggle must not publish.
        XCTAssertFalse(
            PlayerNowPlayingPublicationPolicy.shouldPublish(
                isActive: true, wantsAutoplay: true, isPlaying: true, isTerminated: false, hasPlaybackFailure: false,
                playbackContentMode: .video, isLiveStream: false, backgroundPlaybackEnabled: false,
                isAppInBackground: true))
        XCTAssertFalse(
            PlayerNowPlayingPublicationPolicy.shouldPublish(
                isActive: true, wantsAutoplay: true, isPlaying: true, isTerminated: false, hasPlaybackFailure: false,
                playbackContentMode: .video, isLiveStream: true, backgroundPlaybackEnabled: false,
                isAppInBackground: true))

        // Background playback with background-playback enabled publishes only when active, healthy, and playing (or retained pause).
        let playbackStates = [
            (true, true, false, false, false, false, true),
            (true, false, true, false, false, false, true),
            (true, false, false, false, false, false, false),
            (true, false, false, false, false, true, true),
            (false, true, true, false, false, false, false),
            (true, true, true, true, false, false, false),
            (true, true, true, false, true, false, false),
        ]
        for state in playbackStates {
            XCTAssertEqual(
                PlayerNowPlayingPublicationPolicy.shouldPublish(
                    isActive: state.0, wantsAutoplay: state.1, isPlaying: state.2, isTerminated: state.3,
                    hasPlaybackFailure: state.4, playbackContentMode: .video, isLiveStream: false,
                    backgroundPlaybackEnabled: true, isAppInBackground: true,
                    retainsPausedSessionInBackground: state.5), state.6)
        }
        XCTAssertTrue(
            PlayerNowPlayingPublicationPolicy.shouldPublish(
                isActive: true, wantsAutoplay: true, isPlaying: true, isTerminated: false, hasPlaybackFailure: false,
                playbackContentMode: .video, isLiveStream: true, backgroundPlaybackEnabled: true,
                isAppInBackground: true))
    }
    @MainActor func testBackgroundPlaybackPreferenceDefaultsOffAndPersists() {
        let suite = "PlayerFormalPlaybackConfigurationTests.backgroundPlayback.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = LibraryStore(userDefaults: defaults)
        XCTAssertFalse(store.backgroundPlaybackEnabled)
        store.setBackgroundPlaybackEnabled(true)
        XCTAssertTrue(LibraryStore(userDefaults: defaults).backgroundPlaybackEnabled)
        store.setBackgroundPlaybackEnabled(false)
        XCTAssertFalse(LibraryStore(userDefaults: defaults).backgroundPlaybackEnabled)
    }
    @MainActor func testAudioOnlyPlaybackPublishesNowPlayingOnlyWhenActiveInBackground() {
        XCTAssertFalse(
            PlayerNowPlayingPublicationPolicy.shouldPublish(
                isActive: true, wantsAutoplay: true, isPlaying: true, isTerminated: false, hasPlaybackFailure: false,
                playbackContentMode: .audioOnly, isAppInBackground: false))
        XCTAssertTrue(
            PlayerNowPlayingPublicationPolicy.shouldPublish(
                isActive: true, wantsAutoplay: true, isPlaying: true, isTerminated: false, hasPlaybackFailure: false,
                playbackContentMode: .audioOnly, isAppInBackground: true))
        XCTAssertFalse(
            PlayerNowPlayingPublicationPolicy.shouldPublish(
                isActive: false, wantsAutoplay: true, isPlaying: true, isTerminated: false, hasPlaybackFailure: false,
                playbackContentMode: .audioOnly, isAppInBackground: true))
    }
    @MainActor func testPlayerRemoteControlSessionPublishesOnlyInBackgroundAndUnregistersOnForeground() {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        PlayerSystemMediaControls.clear()
        defer {
            coordinator.stopActivePlayback()
            PlayerSystemMediaControls.clear()
        }

        let standardEngine = PlayerLifecycleEngineSpy(isPlaying: true)
        let standardPlayer = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/video.mp4"), audioURL: nil, title: "普通视频",
            authorName: "UP主A", referer: "https://www.bilibili.com", playbackContentMode: .video,
            engine: standardEngine)
        defer { standardPlayer.stop() }
        coordinator.activate(standardPlayer)
        standardPlayer.setBackgroundPlaybackEnabled(false)
        standardPlayer.setPlaybackIntent(true)
        standardEngine.onPlaybackStateChange?(.playing)
        XCTAssertFalse(PlayerSystemMediaControls.hasActiveNowPlayingSession)
        XCTAssertFalse(PlayerSystemMediaControls.hasRegisteredRemoteCommands)
        XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo)

        // Exiting to background with backgroundPlaybackEnabled == false must not publish Now Playing.
        standardPlayer.setAppInBackgroundForNowPlaying(true)
        XCTAssertFalse(PlayerSystemMediaControls.hasActiveNowPlayingSession)
        XCTAssertFalse(PlayerSystemMediaControls.hasRegisteredRemoteCommands)
        XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo)

        // Enabling background playback while in background publishes Now Playing & registers remote controls.
        standardPlayer.setBackgroundPlaybackEnabled(true)
        XCTAssertTrue(PlayerSystemMediaControls.hasActiveNowPlayingSession)
        XCTAssertTrue(PlayerSystemMediaControls.hasRegisteredRemoteCommands)
        XCTAssertNotNil(MPNowPlayingInfoCenter.default().nowPlayingInfo)

        // Pausing while in background retains paused Now Playing session so Lock Screen / Dynamic Island resume works.
        standardPlayer.pause()
        XCTAssertTrue(PlayerSystemMediaControls.hasActiveNowPlayingSession)
        XCTAssertEqual(MPNowPlayingInfoCenter.default().playbackState, .paused)

        // Returning to foreground clears Now Playing and unregisters all remote commands cleanly.
        standardPlayer.setAppInBackgroundForNowPlaying(false)
        XCTAssertFalse(PlayerSystemMediaControls.hasActiveNowPlayingSession)
        XCTAssertFalse(PlayerSystemMediaControls.hasRegisteredRemoteCommands)
        XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo)
        XCTAssertEqual(MPNowPlayingInfoCenter.default().playbackState, .stopped)

        // Listen mode (audioOnly) stays silent in foreground and publishes upon entering background.
        let listenEngine = PlayerLifecycleEngineSpy(isPlaying: true)
        let listenPlayer = PlayerStateViewModel(
            videoURL: nil, audioURL: URL(string: "https://example.com/audio.m4a"), title: "听视频内容",
            authorName: "UP主B", referer: "https://www.bilibili.com", playbackContentMode: .audioOnly,
            engine: listenEngine)
        defer { listenPlayer.stop() }
        coordinator.activate(listenPlayer)
        listenPlayer.setPlaybackIntent(true)
        listenEngine.onPlaybackStateChange?(.playing)
        XCTAssertFalse(PlayerSystemMediaControls.hasActiveNowPlayingSession)
        XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo)

        listenPlayer.setAppInBackgroundForNowPlaying(true)
        XCTAssertTrue(PlayerSystemMediaControls.hasActiveNowPlayingSession)
        XCTAssertTrue(PlayerSystemMediaControls.hasRegisteredRemoteCommands)
        XCTAssertEqual(
            MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, "听视频内容")

        listenPlayer.restoreVideoSurfaceForAppForegroundIfNeeded()
        XCTAssertFalse(PlayerSystemMediaControls.hasActiveNowPlayingSession)
        XCTAssertFalse(PlayerSystemMediaControls.hasRegisteredRemoteCommands)
        XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo)
    }
    @MainActor func testNowPlayingMetadataUsesVideoAuthorWhenAvailable() {
        let player = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "播放标题", authorName: "  投稿作者  ", referer: "https://www.bilibili.com")
        defer { player.stop() }
        XCTAssertEqual(player.nowPlayingArtist, "投稿作者")
    }
    @MainActor func testPlayerSettingsRestoresLegacyAV1CodecPreferenceOnlyWhenSupported() {
        let defaults = makeUserDefaults()
        defaults.set("forceAV1", forKey: VideoCodecPreference.storageKey)
        let settings = PlayerSettings(userDefaults: defaults)
        settings.reload()
        let expectedPreference: VideoCodecPreference = PlaybackCodecPolicy.canDecodeAV1 ? .preferAV1 : .auto
        XCTAssertEqual(settings.videoCodecPreference, expectedPreference)
        XCTAssertEqual(defaults.string(forKey: VideoCodecPreference.storageKey), expectedPreference.rawValue)
    }
    @MainActor func testLibraryStorePersistsCodecEnablementAndOrder() {
        let defaults = makeUserDefaults()
        let store = LibraryStore(userDefaults: defaults)
        let preference = VideoCodecPreference(codecOrder: [.h264, .hevc])
        store.setVideoCodecPreference(preference)
        XCTAssertEqual(LibraryStore(userDefaults: defaults).videoCodecPreference, preference)
        XCTAssertEqual(defaults.string(forKey: VideoCodecPreference.storageKey), "h264,hevc")
    }
    @MainActor func testPlayerSettingsPersistsForceHardwareDecode() {
        let defaults = makeUserDefaults()
        let settings = PlayerSettings(userDefaults: defaults)
        settings.setForceHardwareDecodeEnabled(true)
        XCTAssertTrue(settings.forceHardwareDecodeEnabled)
        XCTAssertTrue(PlaybackHardwareDecodePolicy.stored(in: defaults))
    }
    @MainActor func testLibraryStorePersistsVideoCoverDurationBadgeVisibility() {
        let defaults = makeUserDefaults()
        let store = LibraryStore(userDefaults: defaults)
        XCTAssertFalse(store.showsVideoCoverDurationBadges)
        store.setShowsVideoCoverDurationBadges(true)
        XCTAssertTrue(LibraryStore(userDefaults: defaults).showsVideoCoverDurationBadges)
    }
    @MainActor func testVideoCoverStatsDefaultOffAndPersistIndependentlyOfDuration() {
        let defaults = makeUserDefaults()
        let store = LibraryStore(userDefaults: defaults)
        XCTAssertFalse(RootRuntimeSettingsSnapshot(libraryStore: store).showsVideoCoverStats)
        store.setShowsVideoCoverStats(true)
        let restored = LibraryStore(userDefaults: defaults)
        XCTAssertTrue(RootRuntimeSettingsSnapshot(libraryStore: restored).showsVideoCoverStats)
        XCTAssertFalse(restored.showsVideoCoverDurationBadges)
        restored.setShowsVideoCoverStats(false)
        XCTAssertFalse(LibraryStore(userDefaults: defaults).showsVideoCoverStats)
    }
    @MainActor func testLibraryStoreDefaultsVideoDetailAutoplayOnAndPersistsSelection() {
        let defaults = makeUserDefaults()
        let store = LibraryStore(userDefaults: defaults)
        XCTAssertTrue(store.videoDetailAutoplayEnabled)
        store.setVideoDetailAutoplayEnabled(false)
        XCTAssertFalse(LibraryStore(userDefaults: defaults).videoDetailAutoplayEnabled)
    }
    @MainActor func testLibraryStoreRetiresFormerListenExperimentFlags() {
        let defaults = makeUserDefaults()
        let retiredKeys = [
            "cc.bili.playback.videoListenModeExperimentEnabled.v1",
            "cc.bili.playback.officialListenerPlaylistExperimentEnabled.v1",
        ]
        for key in retiredKeys { defaults.set(false, forKey: key) }
        _ = LibraryStore(userDefaults: defaults)
        for key in retiredKeys { XCTAssertNil(defaults.object(forKey: key)) }
    }
    @MainActor func testPlayerStreamSourceResumeTimePreservesPlaybackConfiguration() {
        let source = PlayerStreamSource(
            metricsID: "audio-only-test", videoURL: nil, audioURL: URL(string: "https://example.com/audio.m4s"),
            videoStream: nil, audioStream: nil, alternateVideoRenditions: [], referer: "https://www.bilibili.com",
            httpHeaders: [:], title: "Test", durationHint: 100, isLiveStream: false, isLiveHLS: false,
            liveHLSFormat: nil, resumeTime: 0, dynamicRange: .sdr, cdnPreference: .automatic,
            playbackContentMode: .audioOnly)
        let resumed = source.withResumeTime(42)
        XCTAssertEqual(resumed.resumeTime, 42)
        XCTAssertEqual(resumed.playbackContentMode, .audioOnly)
    }
    @MainActor func testLibraryStoreRetiresPromotedVideoAndLiveExperimentPreferences() {
        let defaults = makeUserDefaults()
        let videoSurfaceKey = "cc.bili.videoDetail.directUIKitSurfaceExperimentEnabled.v1"
        let liveLayoutKey = "cc.bili.live.simpleLiveRoomLayoutExperimentEnabled.v1"
        defaults.set(false, forKey: videoSurfaceKey)
        defaults.set(false, forKey: liveLayoutKey)
        _ = LibraryStore(userDefaults: defaults)
        XCTAssertNil(defaults.object(forKey: videoSurfaceKey))
        XCTAssertNil(defaults.object(forKey: liveLayoutKey))
    }
    @MainActor func testExplicitPlaybackPromptsDoNotReturnAfterPause() {
        let player = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "Test", referer: "https://www.bilibili.com")
        defer { player.stop() }
        player.setInitialManualPlaybackPrompt(true)
        player.setRelatedVideoReturnPlaybackPrompt(true)
        XCTAssertTrue(player.isAwaitingInitialManualPlayback)
        XCTAssertTrue(player.isAwaitingRelatedVideoReturnPlayback)
        player.play()
        player.pause()
        XCTAssertFalse(player.isAwaitingInitialManualPlayback)
        XCTAssertFalse(player.isAwaitingRelatedVideoReturnPlayback)
    }
    @MainActor func testPlayerSurfaceSnapshotIncludesDurationAndExplicitPlaybackPrompt() {
        let player = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "Test", referer: "https://www.bilibili.com")
        defer { player.stop() }
        player.duration = 88
        player.setInitialManualPlaybackPrompt(true)
        let snapshot = PlayerSurfaceSnapshot(viewModel: player)
        XCTAssertEqual(snapshot.duration, 88)
        XCTAssertTrue(snapshot.showsExplicitPlaybackStartControl)
    }
    @MainActor func testPlayerSurfaceStateRebindStopsOldPlayerUpdatesAndTracksNewPlayer() async {
        let playerA = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "Player A", referer: "https://www.bilibili.com")
        let playerB = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "Player B", referer: "https://www.bilibili.com")
        defer {
            playerA.stop()
            playerB.stop()
        }
        playerA.duration = 10
        playerB.duration = 20
        let surfaceState = PlayerSurfaceStateModel(viewModel: playerA)
        surfaceState.bind(viewModel: playerA)
        XCTAssertEqual(surfaceState.duration, 10)
        surfaceState.bind(viewModel: playerB)
        XCTAssertEqual(surfaceState.duration, 20)
        playerA.duration = 30
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(surfaceState.duration, 20)
        playerB.duration = 40
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(surfaceState.duration, 40)
    }
    @MainActor func testVideoDetailRuntimeSettingsSnapshotTracksPlayerOverlayInputs() async {
        let defaults = makeUserDefaults()
        let libraryStore = LibraryStore(userDefaults: defaults)
        let runtimeSettings = VideoDetailRuntimeSettingsStore()
        runtimeSettings.bind(libraryStore)
        libraryStore.setPictureInPictureEnabled(true)
        libraryStore.setDefaultPlaybackRate(1.5)
        XCTAssertTrue(libraryStore.setAppTintColorHex("#123456"))
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertTrue(runtimeSettings.pictureInPictureEnabled)
        XCTAssertEqual(runtimeSettings.defaultPlaybackRate, 1.5)
        XCTAssertEqual(runtimeSettings.snapshot.appTintColorHex, "#123456")
    }
    @MainActor func testVideoDetailDefaultExpandDescriptionDefaultsOffPersistsAndUpdatesSnapshot() async {
        let defaults = makeUserDefaults()
        let libraryStore = LibraryStore(userDefaults: defaults)
        let runtimeSettings = VideoDetailRuntimeSettingsStore()
        runtimeSettings.bind(libraryStore)
        XCTAssertFalse(LibraryStore.defaultVideoDetailDefaultExpandDescriptionEnabled)
        XCTAssertFalse(libraryStore.videoDetailDefaultExpandDescriptionEnabled)
        XCTAssertFalse(runtimeSettings.defaultExpandDescriptionEnabled)
        libraryStore.setVideoDetailDefaultExpandDescriptionEnabled(true)
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertTrue(libraryStore.videoDetailDefaultExpandDescriptionEnabled)
        XCTAssertTrue(runtimeSettings.defaultExpandDescriptionEnabled)
        XCTAssertTrue(LibraryStore(userDefaults: defaults).videoDetailDefaultExpandDescriptionEnabled)
        libraryStore.setVideoDetailDefaultExpandDescriptionEnabled(false)
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertFalse(runtimeSettings.defaultExpandDescriptionEnabled)
        XCTAssertFalse(LibraryStore(userDefaults: defaults).videoDetailDefaultExpandDescriptionEnabled)
    }
    @MainActor func testSponsorBlockEnabledDefaultsOnAndPersists() {
        let defaults = makeUserDefaults()
        let libraryStore = LibraryStore(userDefaults: defaults)
        XCTAssertTrue(LibraryStore.defaultSponsorBlockEnabled)
        XCTAssertTrue(libraryStore.sponsorBlockEnabled)
        libraryStore.setSponsorBlockEnabled(false)
        XCTAssertFalse(libraryStore.sponsorBlockEnabled)
        XCTAssertFalse(LibraryStore(userDefaults: defaults).sponsorBlockEnabled)
        libraryStore.setSponsorBlockEnabled(true)
        XCTAssertTrue(libraryStore.sponsorBlockEnabled)
        XCTAssertTrue(LibraryStore(userDefaults: defaults).sponsorBlockEnabled)
    }
    @MainActor func testLibraryStoreDefaultsAppIconStyleToClassicRefinedAndPersistsSelection() throws {
        let defaults = makeUserDefaults()
        let store = LibraryStore(userDefaults: defaults)
        XCTAssertEqual(AppIconStyle.allCases, [.classicRefined, .playGlass, .kawaii, .legacy])
        XCTAssertEqual(AppIconStyle.defaultStyle, .classicRefined)
        XCTAssertEqual(store.appIconStyle, .classicRefined)

        for style in [AppIconStyle.playGlass, .kawaii, .legacy, .classicRefined] {
            store.setAppIconStyle(style)
            XCTAssertEqual(LibraryStore(userDefaults: defaults).appIconStyle, style)
        }

        store.setAppIconStyle(.playGlass)
        let archive = SettingsBackupService.exportArchive(from: defaults)
        let restoredDefaults = makeUserDefaults()
        try SettingsBackupService.importArchive(archive, into: restoredDefaults)
        XCTAssertEqual(LibraryStore(userDefaults: restoredDefaults).appIconStyle, .playGlass)
    }
    @MainActor func testLibraryStoreHandlesLegacyAppIconPreferenceAndReconcilesRemovedAlternateIcons() {
        for legacyValue in ["light", "dark", "system", "unexpected"] {
            let defaults = makeUserDefaults()
            defaults.set(legacyValue, forKey: "cc.bili.appearance.appIconPreference.v1")
            let store = LibraryStore(userDefaults: defaults)
            XCTAssertEqual(store.appIconStyle, .classicRefined)
            XCTAssertEqual(defaults.string(forKey: "cc.bili.appearance.appIconPreference.v1"), "system")
        }

        let aliasDefaults = makeUserDefaults()
        aliasDefaults.set("kawaiiTV", forKey: "cc.bili.appearance.appIconStyle.v1")
        XCTAssertEqual(LibraryStore(userDefaults: aliasDefaults).appIconStyle, .kawaii)
        aliasDefaults.set("legacyClassic", forKey: "cc.bili.appearance.appIconStyle.v1")
        XCTAssertEqual(LibraryStore(userDefaults: aliasDefaults).appIconStyle, .legacy)

        XCTAssertEqual(AppIconController.reconciledStyle(forRemovedAlternateIconName: "AppIconClassic"), .classicRefined)
        XCTAssertEqual(AppIconController.reconciledStyle(forRemovedAlternateIconName: "AppIconLight"), .classicRefined)
        XCTAssertEqual(AppIconController.reconciledStyle(forRemovedAlternateIconName: "AppIconDark"), .classicRefined)
        XCTAssertNil(AppIconController.reconciledStyle(forRemovedAlternateIconName: "AppIconPlay"))

        XCTAssertTrue(
            AppIconController.shouldUpdateAlternateIcon(
                currentAlternateIconName: "AppIconClassic",
                targetStyle: .classicRefined
            )
        )
        XCTAssertTrue(
            AppIconController.shouldUpdateAlternateIcon(
                currentAlternateIconName: "AppIconLight",
                targetStyle: .classicRefined
            )
        )
        XCTAssertTrue(
            AppIconController.shouldUpdateAlternateIcon(
                currentAlternateIconName: "AppIconDark",
                targetStyle: .classicRefined
            )
        )
        XCTAssertTrue(
            AppIconController.shouldUpdateAlternateIcon(
                currentAlternateIconName: nil,
                targetStyle: .playGlass
            )
        )
        XCTAssertFalse(
            AppIconController.shouldUpdateAlternateIcon(
                currentAlternateIconName: nil,
                targetStyle: .classicRefined
            )
        )
        XCTAssertFalse(
            AppIconController.shouldUpdateAlternateIcon(
                currentAlternateIconName: "AppIconPlay",
                targetStyle: .playGlass
            )
        )
    }
    @MainActor func testAppIconStylesMapAllAlternateIconsPreviewAssetsAndBundleDeclarations() {
        XCTAssertNil(AppIconStyle.classicRefined.alternateIconName)
        XCTAssertEqual(AppIconStyle.playGlass.alternateIconName, "AppIconPlay")
        XCTAssertEqual(AppIconStyle.kawaii.alternateIconName, "AppIconKawaii")
        XCTAssertEqual(AppIconStyle.legacy.alternateIconName, "AppIconLegacy")
        XCTAssertEqual(
            AppIconStyle.declaredAlternateIconNames,
            ["AppIconPlay", "AppIconKawaii", "AppIconLegacy"]
        )

        for style in AppIconStyle.allCases {
            XCTAssertNotNil(
                UIImage(named: style.previewAssetName(isDark: false), in: .main, compatibleWith: nil),
                "Missing light preview asset for \(style.rawValue)"
            )
            XCTAssertNotNil(
                UIImage(named: style.previewAssetName(isDark: true), in: .main, compatibleWith: nil),
                "Missing dark preview asset for \(style.rawValue)"
            )
        }

        let bundleIcons = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any]
        let declaredAlternates = bundleIcons?["CFBundleAlternateIcons"] as? [String: Any]
        XCTAssertNotNil(declaredAlternates, "Expected CFBundleAlternateIcons in compiled Info.plist")
        XCTAssertEqual(
            Set(declaredAlternates?.keys ?? [:].keys),
            Set(["AppIconPlay", "AppIconKawaii", "AppIconLegacy"])
        )
    }
    @MainActor func testLibraryStoreDefaultsThemeTintToBilibiliPink() {
        let store = LibraryStore(userDefaults: makeUserDefaults())
        XCTAssertEqual(store.appTintColorHex, "#FB7299")
        XCTAssertEqual(LibraryStore.defaultAppTintColorHex, "#FB7299")
    }
    @MainActor func testLibraryStoreMigratesPreviousDefaultThemeTint() {
        let defaults = makeUserDefaults()
        defaults.set("#EE719E", forKey: "cc.bili.appearance.tintColorHex.v1")
        let store = LibraryStore(userDefaults: defaults)
        XCTAssertEqual(store.appTintColorHex, "#FB7299")
        XCTAssertEqual(defaults.string(forKey: "cc.bili.appearance.tintColorHex.v1"), "#FB7299")
    }
    @MainActor func testLibraryStoreDefaultsFontSizeToSystemAndPersistsManualSelection() {
        let defaults = makeUserDefaults()
        let store = LibraryStore(userDefaults: defaults)
        XCTAssertTrue(store.followsSystemFontSize)
        XCTAssertEqual(store.manualFontSize, .standard)
        store.setFollowsSystemFontSize(false)
        store.setManualFontSize(.extraLarge)
        let restoredStore = LibraryStore(userDefaults: defaults)
        XCTAssertFalse(restoredStore.followsSystemFontSize)
        XCTAssertEqual(restoredStore.manualFontSize, .extraLarge)
        XCTAssertEqual(restoredStore.manualFontSize.contentSizeCategory, .extraExtraLarge)
    }
    @MainActor func testAppTypographyUsesSemanticVideoTitleRoles() {
        let regular = AppTypography.Role.feedVideoTitle.uiFont(contentSizeCategory: .large)
        let compact = AppTypography.Role.compactVideoTitle.uiFont(contentSizeCategory: .large)
        let accessibility = AppTypography.Role.feedVideoTitle.uiFont(contentSizeCategory: .accessibilityExtraLarge)
        XCTAssertEqual(regular.pointSize, UIFont.preferredFont(forTextStyle: .headline).pointSize, accuracy: 0.001)
        XCTAssertEqual(compact.pointSize, UIFont.preferredFont(forTextStyle: .subheadline).pointSize, accuracy: 0.001)
        XCTAssertGreaterThan(accessibility.pointSize, regular.pointSize)
    }
    @MainActor func testNativeTypographyMapsRolesToSystemStylesAndConservativeWeights() {
        XCTAssertEqual(
            AppTypography.Role.videoDetailTitle.nativeUITextStyle.rawValue, UIFont.TextStyle.headline.rawValue)
        XCTAssertEqual(AppTypography.Role.feedVideoTitle.nativeUITextStyle.rawValue, UIFont.TextStyle.headline.rawValue)
        XCTAssertEqual(AppTypography.Role.dynamicBody.nativeUITextStyle.rawValue, UIFont.TextStyle.body.rawValue)
        XCTAssertEqual(AppTypography.Role.videoDetailTitle.nativeWeight, .semibold)
        XCTAssertEqual(AppTypography.Role.videoDetailMetaAuthor.nativeWeight, .semibold)
        XCTAssertEqual(AppTypography.Role.videoDetailMetaAuthor.pointSize, 13)
        XCTAssertEqual(AppTypography.Role.videoDetailBody.pointSize, 14)
        XCTAssertEqual(AppTypography.Role.videoDetailEntryValue.pointSize, 14)
        XCTAssertEqual(AppTypography.Role.videoDetailEntryValue.nativeWeight, .medium)
        XCTAssertEqual(AppTypography.Role.relatedVideoTitle.pointSize, 14)
        XCTAssertEqual(AppTypography.Role.relatedVideoTitle.nativeWeight, .medium)
        XCTAssertNil(AppTypography.Role.feedVideoTitle.nativeWeight)
        XCTAssertNil(AppTypography.Role.author.nativeWeight)
        XCTAssertEqual(AppTypography.Role.commentAuthor.nativeWeight, .semibold)
        XCTAssertEqual(AppTypography.Role.diagnostic.nativeUITextStyle.rawValue, UIFont.TextStyle.caption1.rawValue)
        XCTAssertEqual(AppTypography.Role.diagnostic.design, .monospaced)
        let bodyLarge = AppTypography.Role.videoDetailBody.uiFont(contentSizeCategory: .large)
        let bodyA11y = AppTypography.Role.videoDetailBody.uiFont(contentSizeCategory: .accessibilityMedium)
        XCTAssertEqual(bodyLarge.pointSize, 14, accuracy: 0.001)
        XCTAssertGreaterThan(bodyA11y.pointSize, bodyLarge.pointSize)
        let entryLarge = AppTypography.Role.videoDetailEntryValue.uiFont(contentSizeCategory: .large)
        let relatedLarge = AppTypography.Role.relatedVideoTitle.uiFont(contentSizeCategory: .large)
        XCTAssertEqual(entryLarge.pointSize, 14, accuracy: 0.001)
        XCTAssertEqual(relatedLarge.pointSize, 14, accuracy: 0.001)
        XCTAssertEqual(AppTypography.Role.homeCardTitle.pointSize, 14)
        XCTAssertEqual(AppTypography.Role.homeCardTitle.nativeWeight, .semibold)
        XCTAssertEqual(AppTypography.Role.homeSingleTitle.pointSize, 16)
        XCTAssertEqual(AppTypography.Role.homeSingleTitle.nativeWeight, .semibold)
        XCTAssertEqual(AppTypography.Role.homeCardAuthor.pointSize, 13)
        XCTAssertEqual(AppTypography.Role.homeCardAuthor.nativeWeight, .medium)
        XCTAssertEqual(AppTypography.Role.homeCardMeta.pointSize, 12)
        XCTAssertNil(AppTypography.Role.homeCardMeta.nativeWeight)
        let homeCardLarge = AppTypography.Role.homeCardTitle.uiFont(contentSizeCategory: .large)
        let homeCardA11y = AppTypography.Role.homeCardTitle.uiFont(contentSizeCategory: .accessibilityMedium)
        XCTAssertEqual(homeCardLarge.pointSize, 14, accuracy: 0.001)
        XCTAssertGreaterThan(homeCardA11y.pointSize, homeCardLarge.pointSize)
        XCTAssertEqual(
            AppTypography.Role.homeCardAuthor.uiFont(contentSizeCategory: .large).pointSize, 13, accuracy: 0.001)
    }
    @MainActor func testNativeTypographyUsesPreferredUIKitFontAndResetsRichTextLineSpacing() {
        let preferred = UIFont.preferredFont(forTextStyle: .body)
        let nativeBody = AppTypography.Role.dynamicBody.uiFont(contentSizeCategory: .large)
        XCTAssertEqual(nativeBody.pointSize, preferred.pointSize, accuracy: 0.001)
        let input = DynamicAttributedTextInput.dynamicFeedBody(
            segments: [.text("正文 [doge]")], emoteSize: 20, maxLines: nil)
        let resolved = input.resolvingTypography(contentSizeCategory: .accessibilityExtraExtraLarge)
        XCTAssertGreaterThan(resolved.emoteSize, input.emoteSize)
        let rendered = resolved.render().attributedString
        let paragraphStyle = rendered.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        XCTAssertEqual(paragraphStyle?.lineSpacing ?? -1, 0, accuracy: 0.001)
    }
    @MainActor func testRetiredTypographyKeyDoesNotChangeFormalDynamicBodyTypography() {
        let defaults = makeUserDefaults()
        defaults.set(true, forKey: "cc.bili.display.unifiedAppTypographyExperimentEnabled.v1")
        _ = LibraryStore(userDefaults: defaults)
        XCTAssertEqual(
            AppTypography.Role.dynamicBody.uiFont(contentSizeCategory: .large).pointSize,
            UIFont.preferredFont(forTextStyle: .body).pointSize, accuracy: 0.001)
    }
    @MainActor func testLibraryStoreDefaultsPlayableFallbackDeadlineExperimentOffAndPersistsToggle() {
        let defaults = makeUserDefaults()
        let store = LibraryStore(userDefaults: defaults)
        XCTAssertFalse(store.playbackPlayableFallbackDeadlineExperimentEnabled)
        store.setPlaybackPlayableFallbackDeadlineExperimentEnabled(true)
        XCTAssertTrue(LibraryStore(userDefaults: defaults).playbackPlayableFallbackDeadlineExperimentEnabled)
    }
    @MainActor func testLibraryStoreRemovesRetiredExperimentPreferences() {
        let defaults = makeUserDefaults()
        let retiredKeys = [
            "cc.bili.playback.bilibiliResourceLoaderManifestExperimentEnabled.v1",
            "cc.bili.display.rootNavigationContainerExperimentEnabled.v1",
            "cc.bili.display.rootTabBarTransitionCoordinationExperimentEnabled.v1",
            "cc.bili.display.officialDestinationTabBarVisibilityExperimentEnabled.v1",
            "cc.bili.display.singleOwnerTabBarExperimentEnabled.v1",
            "cc.bili.videoDetail.systemBottomBarExperimentEnabled.v1",
            "cc.bili.display.softPrimaryPageTopEdgeEffectExperimentEnabled.v1",
            "cc.bili.display.scrollEdgeEffectPreference.v1", "cc.bili.videoDetail.segmentedPickerExperimentEnabled.v1",
            "cc.bili.videoDetail.segmentedPickerSelectionFill.v1",
            "cc.bili.experimental.videoDetailToolbarSegmentedPicker.v1",
            "cc.bili.home.navigationModeSwitcherExperimentEnabled.v1",
            "cc.bili.home.navigationToolbarScrollVisibilityExperimentEnabled.v1",
            "cc.bili.home.navigationChromeDelayedReturnExperimentEnabled.v1",
            "cc.bili.home.navigationChromeUnifiedScrollVisibilityExperimentEnabled.v1",
            "cc.bili.home.navigationModeTitleTransitionExperimentEnabled.v1",
            "cc.bili.playback.startupRequestSchedulingExperimentEnabled.v1",
            "cc.bili.live.videoDetailLayoutExperimentEnabled.v1", "cc.bili.live.piliPodLayoutExperimentEnabled.v1",
            "cc.bili.live.parallelStartupExperimentEnabled.v1", "cc.bili.live.adaptiveCDNStartupExperimentEnabled.v1",
            "cc.bili.live.slowStartupRouteSwitchExperimentEnabled.v1", "cc.bili.live.hlsFastStartExperimentEnabled.v1",
            "cc.bili.live.danmakuRenderBatchingExperimentEnabled.v1",
            "cc.bili.live.rotationSurfaceAlignmentExperimentEnabled.v1",
            "cc.bili.display.mineSingleStackNavigationExperimentEnabled.v1",
            "cc.bili.display.fixedVideoTitleTypographyExperimentEnabled.v1",
            "cc.bili.display.unifiedAppTypographyExperimentEnabled.v1",
            "cc.bili.display.nativeTypographyRefinementExperimentEnabled.v1",
            "cc.bili.experimental.dynamicDetailBottomInteractionBarExperimentEnabled.v1",
            "cc.bili.experimental.dynamicDetailComposer.v1", "cc.bili.display.richCommentComposerExperimentEnabled.v1",
            "cc.bili.experimental.dynamicDetailTelegramInputStyle.v1",
            "cc.bili.display.highQualityImageViewerExperimentEnabled.v1",
            "cc.bili.account.messageCenterExperimentEnabled.v1",
            "cc.bili.display.telegramTopEdgeBlurExperimentEnabled.v1",
            "cc.bili.display.uploaderProfileGlassSheetExperimentEnabled.v1",
            "cc.bili.display.uploaderProfileGlassSheetExperimentEnabled.v2",
            "cc.bili.videoDetail.moreControlsSwiftUISheetExperimentEnabled.v1",
            "cc.bili.playback.nativePlayerProgressSliderExperimentEnabled.v1",
            "cc.bili.playback.iosNativePlaybackControlsExperimentEnabled.v1",
            NativePlaybackControlsExperiment.storageKey, NativePlaybackControlsExperiment.primaryDefaultMigrationKey,
            NativePlaybackControlsExperiment.overlayModeStorageKey,
            NativePlaybackControlsExperiment.customOverlayDefaultMigrationKey,
            NativePlaybackControlsExperiment.speedsStorageKey,
            NativePlaybackControlsExperiment.showsPlaybackControlsStorageKey,
            NativePlaybackControlsExperiment.allowsPictureInPicturePlaybackStorageKey,
            "cc.bili.playback.metalDanmakuRendererExperimentEnabled.v1",
            "cc.bili.playback.danmakuSynchronizedLayerRenderer.v1",
            "cc.bili.display.unifiedVideoCoverBorderExperimentEnabled.v1",
            "cc.bili.display.thumbnailLongPressPreviewExperimentEnabled.v1",
            "cc.bili.display.fastScrollImageLoadSuppressionExperimentEnabled.v1",
            "cc.bili.display.remoteImageCDNFailoverExperimentEnabled.v1",
            "cc.bili.home.nativePullRefreshIndicatorExperimentEnabled.v1",
            "cc.bili.videoDetail.rotationOptimizationExperimentEnabled.v1",
            "cc.bili.playback.diagnosticsBackgroundProcessingExperimentEnabled.v1",
            "cc.bili.playback.avPlayerStartupPathOptimizationExperimentEnabled.v1",
            "cc.bili.playback.piliPlusStylePlayURLSelectionExperimentEnabled.v1",
            "cc.bili.resourceLoading.experimentEnabled.v1",
            "cc.bili.resourceLoading.firstScreenPriorityExperimentEnabled.v1",
            "cc.bili.resourceLoading.visibleImagePriorityExperimentEnabled.v1",
            "cc.bili.resourceLoading.readRequestCoalescingExperimentEnabled.v1",
            "cc.bili.resourceLoading.dynamicDiskSnapshotExperimentEnabled.v1",
            "cc.bili.playback.immediatePlayerCreationExperimentEnabled.v1",
            "cc.bili.videoDetail.transitionStabilityExperimentEnabled.v1",
            "cc.bili.videoDetail.backgroundRenderFreezeExperimentEnabled.v1",
            "cc.bili.videoDetail.deferredSecondaryContentExperimentEnabled.v1",
            "cc.bili.videoDetail.fastNavigationExperimentEnabled.v1",
            "cc.bili.videoDetail.shortNavigationTransitionExperimentEnabled.v1",
            "cc.bili.dynamic.commentReadingExperimentEnabled.v1", "cc.bili.dynamic.commentSortPreference.v1",
            "cc.bili.home.navigationBarScrollVisibilityExperimentEnabled.v2",
            "cc.bili.home.navigationTitleHideDistanceExperimentEnabled.v1",
            "cc.bili.home.navigationTitleHideDistance.v1", "cc.bili.search.tabExpansionExperimentEnabled.v1",
            "cc.bili.playback.relatedEarlyPlayURLPrefetchExperimentEnabled.v1",
            "cc.bili.playback.relatedStartupPackageWarmupExperimentEnabled.v1",
            "cc.bili.pullRefresh.unifiedDetailStyleExperimentEnabled.v1",
        ]
        for key in retiredKeys { defaults.set(true, forKey: key) }
        _ = LibraryStore(userDefaults: defaults)
        for key in retiredKeys { XCTAssertNil(defaults.object(forKey: key)) }
    }
    @MainActor func testRemovedSponsoredBadgePreferenceIsCleared() {
        for value in [false, true] {
            let defaults = makeUserDefaults()
            let key = "cc.bili.experimental.videoDetailSponsoredBadge.v1"
            defaults.set(value, forKey: key)
            _ = LibraryStore(userDefaults: defaults)
            XCTAssertNil(defaults.object(forKey: key))
        }
    }
    @MainActor func testLibraryStoreDefaultsImageDiagnosticsOffAndPersistsToggle() {
        let defaults = makeUserDefaults()
        let store = LibraryStore(userDefaults: defaults)
        XCTAssertFalse(store.remoteImageDiagnosticsEnabled)
        XCTAssertFalse(RemoteImageDiagnosticsSettings.isEnabled(in: defaults))
        store.setRemoteImageDiagnosticsEnabled(true)
        XCTAssertTrue(LibraryStore(userDefaults: defaults).remoteImageDiagnosticsEnabled)
        store.setRemoteImageDiagnosticsEnabled(false)
        XCTAssertFalse(LibraryStore(userDefaults: defaults).remoteImageDiagnosticsEnabled)
    }
    @MainActor func testPlaybackSessionTracksActivePlayerIdentityAndDetaches() {
        let player = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "Playback session test", referer: "https://www.bilibili.com")
        let session = PlaybackSession()
        session.replaceActivePlayer(with: player)
        XCTAssertTrue(session.activePlayer === player)
        XCTAssertEqual(session.snapshot.playerID, ObjectIdentifier(player))
        XCTAssertEqual(session.snapshot.phase, .preparing)
        player.isPreparing = false
        player.isPlaying = true
        XCTAssertEqual(session.snapshot.phase, .playing)
        player.isBuffering = true
        XCTAssertEqual(session.snapshot.phase, .buffering)
        player.errorMessage = "Test failure"
        XCTAssertEqual(session.snapshot.phase, .failed)
        session.detach()
        XCTAssertNil(session.activePlayer)
        XCTAssertEqual(session.snapshot, .idle)
        player.stop(reason: .navigation)
    }
    @MainActor func testLibraryStoreRootTabVisibilityPersistsForEveryTab() {
        let defaults = makeUserDefaults()
        let store = LibraryStore(userDefaults: defaults)
        for tab in AppTab.defaultVisibleTabs where tab != .home {
            XCTAssertTrue(tab.canHideFromRootTabBar)
            store.setRootTab(tab, isVisible: false)
            let expected = AppTab.defaultVisibleTabs.filter { $0 != tab }
            XCTAssertEqual(store.visibleRootTabs, expected)
            XCTAssertEqual(LibraryStore(userDefaults: defaults).visibleRootTabs, expected)
            store.setRootTab(tab, isVisible: true)
            XCTAssertEqual(store.visibleRootTabs, AppTab.defaultVisibleTabs)
        }
    }
    @MainActor func testLibraryStoreCannotHideLastRootTabAndCanRestoreAll() {
        let defaults = makeUserDefaults()
        let store = LibraryStore(userDefaults: defaults)
        for tab in AppTab.defaultVisibleTabs where tab != .home { store.setRootTab(tab, isVisible: false) }
        XCTAssertEqual(store.visibleRootTabs, [.home])
        store.setRootTab(.home, isVisible: false)
        XCTAssertFalse(AppTab.home.canHideFromRootTabBar)
        XCTAssertEqual(store.visibleRootTabs, [.home])
        XCTAssertEqual(LibraryStore(userDefaults: defaults).visibleRootTabs, [.home])
        store.resetVisibleRootTabs()
        XCTAssertEqual(LibraryStore(userDefaults: defaults).visibleRootTabs, AppTab.defaultVisibleTabs)
    }
    @MainActor func testRootTabVisibilityNormalizesStoredValues() {
        XCTAssertEqual(AppTab.normalizedVisibleTabs([.search, .home, .search]), [.home, .search])
        XCTAssertEqual(AppTab.normalizedVisibleTabs([]), AppTab.defaultVisibleTabs)
        let defaults = makeUserDefaults()
        defaults.set(["search", "unknown", "search", "live"], forKey: "cc.bili.display.visibleRootTabs.v1")
        XCTAssertEqual(LibraryStore(userDefaults: defaults).visibleRootTabs, [.home, .search])
        defaults.set(["unknown"], forKey: "cc.bili.display.visibleRootTabs.v1")
        XCTAssertEqual(LibraryStore(userDefaults: defaults).visibleRootTabs, AppTab.defaultVisibleTabs)
    }
    @MainActor func testRootTabOptionalPagesRespectFiveTabLimitAndCustomOrder() {
        let defaults = makeUserDefaults()
        let store = LibraryStore(userDefaults: defaults)
        XCTAssertEqual(store.visibleRootTabs, [.home, .dynamic, .mine, .search])

        store.setRootTab(.favorites, isVisible: true)
        XCTAssertEqual(store.visibleRootTabs, [.home, .dynamic, .favorites, .mine, .search])

        // At 5-tab maximum, enabling another optional page is rejected.
        store.setRootTab(.messages, isVisible: true)
        store.setRootTab(.watchLater, isVisible: true)
        store.setRootTab(.history, isVisible: true)
        XCTAssertEqual(store.visibleRootTabs, [.home, .dynamic, .favorites, .mine, .search])

        // Replacing one tab and reordering middle tabs persists across reload.
        store.setRootTab(.dynamic, isVisible: false)
        store.setRootTab(.watchLater, isVisible: true)
        XCTAssertEqual(store.visibleRootTabs, [.home, .favorites, .watchLater, .mine, .search])

        store.moveReorderableRootTabs(fromOffsets: IndexSet(integer: 2), toOffset: 0)
        XCTAssertEqual(store.visibleRootTabs, [.home, .mine, .favorites, .watchLater, .search])
        XCTAssertEqual(
            LibraryStore(userDefaults: defaults).visibleRootTabs,
            [.home, .mine, .favorites, .watchLater, .search])

        // Without search, up to 4 middle tabs (5 total) are allowed and a 6th is rejected.
        store.setRootTab(.search, isVisible: false)
        store.setRootTab(.history, isVisible: true)
        XCTAssertEqual(store.visibleRootTabs, [.home, .mine, .favorites, .watchLater, .history])
        store.setRootTab(.messages, isVisible: true)
        XCTAssertEqual(store.visibleRootTabs, [.home, .mine, .favorites, .watchLater, .history])
    }
    @MainActor func testRootTabNormalizationCapsAtFiveHiddenMenuAndBackupRoundTrip() throws {
        XCTAssertEqual(
            AppTab.normalizedVisibleTabs([.home, .watchLater, .favorites, .messages, .history, .mine, .search]),
            [.home, .watchLater, .favorites, .messages, .search])
        XCTAssertEqual(
            AppTab.normalizedVisibleTabs([.watchLater, .favorites, .messages, .history, .mine, .dynamic]),
            [.home, .watchLater, .favorites, .messages, .history])
        XCTAssertEqual(AppTab.hiddenDefaultRootPages(visibleTabs: AppTab.defaultVisibleTabs), [])
        XCTAssertEqual(
            AppTab.hiddenDefaultRootPages(visibleTabs: [.home, .favorites, .messages, .watchLater, .history]),
            [.dynamic, .mine, .search])

        let sourceDefaults = makeUserDefaults()
        let sourceStore = LibraryStore(userDefaults: sourceDefaults)
        sourceStore.setRootTab(.dynamic, isVisible: false)
        sourceStore.setRootTab(.mine, isVisible: false)
        sourceStore.setRootTab(.favorites, isVisible: true)
        sourceStore.setRootTab(.messages, isVisible: true)
        sourceStore.setRootTab(.watchLater, isVisible: true)
        sourceStore.moveReorderableRootTabs(fromOffsets: IndexSet(integer: 2), toOffset: 0)
        let expected: [AppTab] = [.home, .watchLater, .favorites, .messages, .search]
        XCTAssertEqual(sourceStore.visibleRootTabs, expected)

        let data = try SettingsBackupService.encodeJSON(SettingsBackupService.exportArchive(from: sourceDefaults))
        let targetDefaults = makeUserDefaults()
        try SettingsBackupService.importArchive(try SettingsBackupService.decodeJSON(data), into: targetDefaults)
        XCTAssertEqual(LibraryStore(userDefaults: targetDefaults).visibleRootTabs, expected)
    }
    @MainActor func testDolbyVisionQualityUsesAutomaticCodecNegotiation() {
        XCTAssertTrue(BiliAPIClient.requiresAutomaticCodecNegotiation(requestedQuality: 125))
        XCTAssertTrue(BiliAPIClient.requiresAutomaticCodecNegotiation(requestedQuality: 126))
        XCTAssertTrue(BiliAPIClient.requiresAutomaticCodecNegotiation(requestedQuality: 129))
        XCTAssertFalse(BiliAPIClient.requiresAutomaticCodecNegotiation(requestedQuality: 120))
    }
    @MainActor func testHDRPlaybackRecoveryWatchdogAllowsSlowerFirstFrame() {
        XCTAssertLessThan(
            PlaybackRecoveryWatchdogReason.firstFrame.delay(for: .sdr),
            PlaybackRecoveryWatchdogReason.firstFrame.delay(for: .dolbyVision))
        XCTAssertGreaterThanOrEqual(PlaybackRecoveryWatchdogReason.firstFrame.delay(for: .dolbyVision), 11_000_000_000)
        XCTAssertLessThan(
            PlaybackRecoveryWatchdogReason.stall.delay(for: .sdr),
            PlaybackRecoveryWatchdogReason.stall.delay(for: .hdr10))
    }
    @MainActor
    func testSystemBackgroundKeepsRecordedVideoPlayingWhenBackgroundPlaybackIsEnabledAndPictureInPictureIsInactive() {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        let engine = PlayerLifecycleEngineSpy(isPlaying: true)
        let player = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "系统后台续播测试", referer: "https://www.bilibili.com", engine: engine)
        let surface = VideoSurfaceContainerView()
        player.attachSurface(surface, prefersNativePlaybackControls: false)
        coordinator.activate(player)
        player.setPictureInPictureEnabled(true)
        player.setBackgroundPlaybackEnabled(true)
        player.setPlaybackIntent(true)
        engine.onFirstFrame?(12)
        defer {
            player.stop()
            coordinator.stopActivePlayback()
        }
        XCTAssertFalse(player.isPictureInPictureActive)
        XCTAssertFalse(player.pauseForAppBackground())
        XCTAssertTrue(player.wantsAutoplay)
        XCTAssertEqual(engine.backgroundPauseCallCount, 0)
        XCTAssertFalse(player.isAwaitingAppBackgroundSurfaceRecovery)
        XCTAssertFalse(player.resumePlaybackAfterAppBackgroundIfNeeded())
        XCTAssertFalse(player.prepareStoppedPlaybackAfterAppBackgroundIfNeeded())
        XCTAssertEqual(engine.backgroundPauseCallCount, 0)
    }
    @MainActor
    func testHealthyUserPausedNativeMediaSurvivesBackgroundWithoutSeekOrReprepare() {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        let engine = PlayerLifecycleEngineSpy(isPlaying: true)
        engine.canRetainPausedMediaAcrossAppBackground = true
        let player = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/retained-native.m4s"), audioURL: nil,
            title: "Retained paused native", referer: "", engine: engine)
        let surface = VideoSurfaceContainerView()
        player.attachSurface(surface, prefersNativePlaybackControls: false)
        coordinator.activate(player)
        player.setBackgroundPlaybackEnabled(false)
        player.setPlaybackIntent(true)
        engine.onFirstFrame?(12)
        player.pause()
        defer { player.stop(); coordinator.stopActivePlayback() }

        XCTAssertTrue(player.shouldRetainPausedNativeBackgroundMedia)
        let seekBefore = engine.seekCallCount
        let prepareBefore = engine.prepareCallCount
        let warmBefore = engine.pausedPlaybackWarmCallCount
        let playBefore = engine.playCallCount

        player.debugApplicationStateOverride = .background
        XCTAssertTrue(player.pauseForAppBackground()) // retain frame transition, not stopped recovery
        XCTAssertTrue(engine.isVideoSurfaceSuspendedForBackgroundPlayback)
        XCTAssertEqual(engine.backgroundPauseCallCount, 1)
        XCTAssertTrue(player.pauseForAppBackground())
        XCTAssertEqual(engine.backgroundPauseCallCount, 1)
        XCTAssertFalse(player.isAwaitingAppBackgroundSurfaceRecovery)
        player.debugApplicationStateOverride = .active
        player.restoreVideoSurfaceForAppForegroundIfNeeded()
        XCTAssertTrue(player.hasRetainedPausedNativeBackgroundSurface)
        XCTAssertFalse(engine.isVideoSurfaceSuspendedForBackgroundPlayback)
        // Session restored surface, but no view-host recovery yet. Another
        // background must suspend output again without opening media.
        player.debugApplicationStateOverride = .background
        XCTAssertTrue(player.pauseForAppBackground())
        XCTAssertEqual(engine.backgroundPauseCallCount, 2)
        XCTAssertTrue(engine.isVideoSurfaceSuspendedForBackgroundPlayback)
        player.debugApplicationStateOverride = .active
        player.restoreVideoSurfaceForAppForegroundIfNeeded()
        XCTAssertTrue(player.hasRetainedPausedNativeBackgroundSurface)
        XCTAssertFalse(engine.isVideoSurfaceSuspendedForBackgroundPlayback)
        XCTAssertFalse(player.prepareStoppedPlaybackAfterAppBackgroundIfNeeded())
        XCTAssertFalse(player.resumePlaybackAfterAppBackgroundIfNeeded())
        player.recoverPlaybackAfterAppResume()

        XCTAssertTrue(player.shouldRetainPausedNativeBackgroundMedia)
        XCTAssertFalse(player.hasRetainedPausedNativeBackgroundSurface)
        XCTAssertFalse(player.wantsAutoplay)
        XCTAssertEqual(engine.seekCallCount, seekBefore)
        XCTAssertEqual(engine.prepareCallCount, prepareBefore)
        XCTAssertEqual(engine.pausedPlaybackWarmCallCount, warmBefore)
        XCTAssertEqual(engine.playCallCount, playBefore)

        player.play()
        XCTAssertTrue(player.wantsAutoplay)
        XCTAssertEqual(engine.seekCallCount, seekBefore)
        XCTAssertEqual(engine.prepareCallCount, prepareBefore)
    }

    @MainActor
    func testPausedNativeMediaGenuineFailureStillAllowsForegroundMediaRecovery() async throws {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        let engine = PlayerLifecycleEngineSpy(isPlaying: true)
        engine.canRetainPausedMediaAcrossAppBackground = true
        let player = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/lost-native.m4s"), audioURL: nil,
            title: "Lost paused native", referer: "", engine: engine)
        let surface = VideoSurfaceContainerView()
        player.attachSurface(surface, prefersNativePlaybackControls: false)
        coordinator.activate(player)
        player.setBackgroundPlaybackEnabled(false)
        player.setPlaybackIntent(true)
        engine.onFirstFrame?(12)
        player.pause()
        defer { player.stop(); coordinator.stopActivePlayback() }

        XCTAssertTrue(player.shouldRetainPausedNativeBackgroundMedia)
        player.debugApplicationStateOverride = .background
        XCTAssertTrue(player.pauseForAppBackground())
        // Actual failure callback can arrive after surface restore but before
        // the lifecycle host makes the asynchronous stopped-recovery decision.
        let prepareBefore = engine.prepareCallCount
        let playBefore = engine.playCallCount
        player.debugApplicationStateOverride = .active
        player.restoreVideoSurfaceForAppForegroundIfNeeded()
        engine.needsMediaRecovery = true
        engine.onPlaybackStateChange?(.failed("remote range failed"))
        XCTAssertEqual(player.errorMessage, "remote range failed")
        XCTAssertFalse(player.shouldRetainPausedNativeBackgroundMedia)
        XCTAssertTrue(player.prepareStoppedPlaybackAfterAppBackgroundIfNeeded())
        try await waitForSeekDeadlineCondition { engine.prepareCallCount > prepareBefore }
        XCTAssertFalse(player.wantsAutoplay)
        XCTAssertEqual(engine.playCallCount, playBefore)
    }

    @MainActor
    func testPausedNativeMediaDisappearanceRestoresOriginalTargetWithoutAutoplay() async throws {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        let engine = PlayerLifecycleEngineSpy(isPlaying: true)
        engine.canRetainPausedMediaAcrossAppBackground = true
        let player = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/missing-native.m4s"), audioURL: nil,
            title: "Missing paused native", referer: "", engine: engine)
        let surface = VideoSurfaceContainerView()
        player.attachSurface(surface, prefersNativePlaybackControls: false)
        coordinator.activate(player)
        player.setBackgroundPlaybackEnabled(false)
        player.setPlaybackIntent(true)
        engine.onFirstFrame?(12)
        player.pause()
        defer { player.stop(); coordinator.stopActivePlayback() }

        player.debugApplicationStateOverride = .background
        XCTAssertTrue(player.pauseForAppBackground())
        engine.hasMedia = false
        engine.snapshotTime = 99
        let prepareBefore = engine.prepareCallCount
        let playBefore = engine.playCallCount
        player.debugApplicationStateOverride = .active
        player.restoreVideoSurfaceForAppForegroundIfNeeded()
        XCTAssertTrue(player.prepareStoppedPlaybackAfterAppBackgroundIfNeeded())
        try await waitForSeekDeadlineCondition { engine.prepareCallCount > prepareBefore && engine.lastSeekTime == 12 }
        XCTAssertFalse(player.wantsAutoplay)
        XCTAssertEqual(engine.playCallCount, playBefore)
    }

    @MainActor
    func testRetainedPausedNativeDoesNotRecoverReplacedOwner() {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        let engine = PlayerLifecycleEngineSpy(isPlaying: true)
        engine.canRetainPausedMediaAcrossAppBackground = true
        let player = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/previous-native.m4s"), audioURL: nil,
            title: "Previous paused native", referer: "", engine: engine)
        let surface = VideoSurfaceContainerView()
        player.attachSurface(surface, prefersNativePlaybackControls: false)
        coordinator.activate(player)
        player.setBackgroundPlaybackEnabled(false)
        player.setPlaybackIntent(true)
        engine.onFirstFrame?(12)
        player.pause()
        defer { player.stop(); coordinator.stopActivePlayback() }

        player.debugApplicationStateOverride = .background
        XCTAssertTrue(player.pauseForAppBackground())
        engine.needsMediaRecovery = true
        let replacement = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/new-native.m4s"), audioURL: nil,
            title: "Replacement native", referer: "", engine: PlayerLifecycleEngineSpy(isPlaying: false))
        defer { replacement.stop() }
        coordinator.activate(replacement)
        let prepareBefore = engine.prepareCallCount
        let seekBefore = engine.seekCallCount
        player.debugApplicationStateOverride = .active
        player.restoreVideoSurfaceForAppForegroundIfNeeded()
        XCTAssertFalse(player.prepareStoppedPlaybackAfterAppBackgroundIfNeeded())
        player.recoverPlaybackAfterAppResume()
        XCTAssertFalse(player.hasRetainedPausedNativeBackgroundSurface)
        XCTAssertEqual(engine.prepareCallCount, prepareBefore)
        XCTAssertEqual(engine.seekCallCount, seekBefore)
    }

    @MainActor
    func testNativePlayingBeforeBackgroundKeepsExistingManualResumeRecovery() {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        let engine = PlayerLifecycleEngineSpy(isPlaying: true)
        engine.canRetainPausedMediaAcrossAppBackground = true
        let player = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/interrupted-native.m4s"), audioURL: nil,
            title: "Interrupted native", referer: "", engine: engine)
        let surface = VideoSurfaceContainerView()
        player.attachSurface(surface, prefersNativePlaybackControls: false)
        coordinator.activate(player)
        player.setBackgroundPlaybackEnabled(false)
        player.setPlaybackIntent(true)
        engine.onFirstFrame?(12)
        defer { player.stop(); coordinator.stopActivePlayback() }

        XCTAssertFalse(player.shouldRetainPausedNativeBackgroundMedia)
        let seekBefore = engine.seekCallCount
        player.debugApplicationStateOverride = .background
        XCTAssertTrue(player.pauseForAppBackground())
        player.debugApplicationStateOverride = .active
        XCTAssertTrue(player.prepareStoppedPlaybackAfterAppBackgroundIfNeeded())
        XCTAssertGreaterThan(engine.seekCallCount, seekBefore)
        XCTAssertFalse(player.wantsAutoplay) // recorded-video background playback disabled
    }

    @MainActor func testFullscreenBackgroundPauseIgnoresOnlyActiveAppAndRebuildsDeadMediaWithLoadingState() {
        XCTAssertTrue(
            PlayerStateViewModel.shouldIgnoreNativeFullscreenBackgroundPause(
                isNativeFullScreenPresented: true, applicationState: .active))
        XCTAssertFalse(
            PlayerStateViewModel.shouldIgnoreNativeFullscreenBackgroundPause(
                isNativeFullScreenPresented: true, applicationState: .background))
        XCTAssertFalse(
            PlayerStateViewModel.shouldIgnoreNativeFullscreenBackgroundPause(
                isNativeFullScreenPresented: true, applicationState: .inactive))
        XCTAssertFalse(
            PlayerStateViewModel.shouldIgnoreNativeFullscreenBackgroundPause(
                isNativeFullScreenPresented: false, applicationState: .active))

        let coordinator = ActivePlaybackCoordinator.shared
        let engine = PlayerLifecycleEngineSpy(isPlaying: true)
        let player = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/fullscreen-lock-recovery.m4s"), audioURL: nil,
            title: "全屏熄屏黑屏恢复测试", referer: "https://www.bilibili.com", engine: engine)
        defer {
            player.stop()
            coordinator.stopActivePlayback()
        }
        coordinator.activate(player)
        let surface = VideoSurfaceContainerView(frame: CGRect(x: 0, y: 0, width: 1210, height: 834))
        player.attachSurface(surface)
        player.setBackgroundPlaybackEnabled(false)
        player.setPlaybackIntent(true)
        engine.onFirstFrame?(42)
        XCTAssertTrue(player.pauseForAppBackground())

        // Simulate dead local HLS listener / failed item after screen lock.
        engine.needsMediaRecovery = true
        XCTAssertTrue(player.prepareStoppedPlaybackAfterAppBackgroundIfNeeded())
        XCTAssertTrue(player.isBuffering)
        XCTAssertEqual(player.playbackPhase, .recovering)

        // Consecutive screen lock while still paused must re-arm foreground recovery check.
        engine.needsMediaRecovery = false
        let refreshBefore = engine.videoOutputRefreshCallCount
        let warmBefore = engine.pausedPlaybackWarmCallCount
        XCTAssertTrue(player.pauseForAppBackground())
        XCTAssertTrue(player.prepareStoppedPlaybackAfterAppBackgroundIfNeeded())
        XCTAssertGreaterThan(engine.videoOutputRefreshCallCount, refreshBefore)
        XCTAssertGreaterThan(engine.pausedPlaybackWarmCallCount, warmBefore)

        // Native play intent from AVKit controls clears stopped-background state and hands off cleanly,
        // while keeping recovery active when audio advances without a healthy video surface.
        engine.isCurrentVideoSurfaceHealthyForDisplay = false
        engine.renderedVideoTime = nil
        engine.snapshotTime = 45
        engine.onPlaybackIntentChange?(true)
        XCTAssertTrue(player.wantsAutoplay)
        XCTAssertFalse(player.prepareStoppedPlaybackAfterAppBackgroundIfNeeded())
        XCTAssertTrue(player.isAwaitingAppBackgroundSurfaceRecovery)
        XCTAssertFalse(player.isAppBackgroundSurfaceRecoveryReadyForReveal())
    }
    @MainActor func testForegroundResumeKeepsRecoveryActiveWhenAudioAdvancesWithUnhealthyVideoSurface() {
        let coordinator = ActivePlaybackCoordinator.shared
        let engine = PlayerLifecycleEngineSpy(isPlaying: true)
        engine.isCurrentVideoSurfaceHealthyForDisplay = false
        engine.renderedVideoTime = nil
        let player = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/audio-advances-black-surface.m4s"), audioURL: nil,
            title: "音频推进画面异常恢复测试", referer: "https://www.bilibili.com", engine: engine)
        defer {
            player.stop()
            coordinator.stopActivePlayback()
        }
        coordinator.activate(player)
        let surface = VideoSurfaceContainerView(frame: CGRect(x: 0, y: 0, width: 1210, height: 834))
        player.attachSurface(surface)
        player.setBackgroundPlaybackEnabled(true)
        player.setPlaybackIntent(true)
        engine.onFirstFrame?(30)
        // Simulate audio advancing while video surface remains unhealthy after unlock.
        engine.snapshotTime = 35
        player.recoverPlaybackAfterAppResume()
        XCTAssertTrue(player.isAwaitingAppBackgroundSurfaceRecovery)
        XCTAssertTrue(player.isBuffering)
        XCTAssertNotEqual(player.playbackPhase, .playing)
        XCTAssertFalse(player.isAppBackgroundSurfaceRecoveryReadyForReveal())

        // Once two rendered video frame samples advance, reveal readiness succeeds and exits buffering.
        engine.isCurrentVideoSurfaceHealthyForDisplay = true
        engine.renderedVideoTime = 35.1
        XCTAssertFalse(player.isAppBackgroundSurfaceRecoveryReadyForReveal())
        engine.renderedVideoTime = 35.2
        XCTAssertTrue(player.isAppBackgroundSurfaceRecoveryReadyForReveal())
        player.finishAppBackgroundSurfaceRecoveryReveal()
        XCTAssertFalse(player.isAwaitingAppBackgroundSurfaceRecovery)
        XCTAssertFalse(player.isBuffering)
        XCTAssertEqual(player.playbackPhase, .playing)
    }
    @MainActor func testForegroundPictureInPictureRecoveryReusesCurrentPlaybackPage() async {
        let engine = PlayerLifecycleEngineSpy(isPlaying: true)
        engine.supportsPictureInPicture = true
        engine.isPictureInPictureActive = true
        let player = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "画中画返回测试", referer: "https://www.bilibili.com", engine: engine)
        var restoreRequestCount = 0
        player.restoreUserInterfaceForPictureInPictureStop = {
            restoreRequestCount += 1
            return true
        }
        defer { player.stop() }
        let didRestore = await player.restoreInlinePlaybackFromPictureInPictureIfNeeded()
        XCTAssertTrue(didRestore)
        XCTAssertEqual(restoreRequestCount, 0)
        XCTAssertEqual(engine.stopPictureInPictureCallCount, 1)
        XCTAssertFalse(player.isPictureInPictureActive)
    }
    @MainActor func testPictureInPictureRestoreCoordinatorCoalescesDuplicateRequests() async {
        let coordinator = PictureInPictureRestoreCoordinator.shared
        let previousHandler = coordinator.restoreHandler
        let video = VideoItem(
            bvid: "BV1PiPRestoreTest", aid: nil, title: "画中画恢复合并测试", pic: nil, desc: nil, duration: nil, pubdate: nil,
            owner: nil, stat: nil, cid: nil, pages: nil, dimension: nil)
        var restoreRequestCount = 0
        coordinator.restoreHandler = { _ in
            restoreRequestCount += 1
            try? await Task.sleep(nanoseconds: 20_000_000)
            return true
        }
        defer { coordinator.restoreHandler = previousHandler }
        async let firstRestore = coordinator.restorePlaybackUI(for: video)
        await Task.yield()
        async let secondRestore = coordinator.restorePlaybackUI(for: video)
        let results = await (firstRestore, secondRestore)
        XCTAssertTrue(results.0)
        XCTAssertTrue(results.1)
        XCTAssertEqual(restoreRequestCount, 1)
    }
    @MainActor func testAudioOnlyPlaybackContinuesWhenApplicationEntersBackground() throws {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        let engine = PlayerLifecycleEngineSpy(isPlaying: true)
        let audioURL = try XCTUnwrap(URL(string: "https://example.com/audio.m4s"))
        let player = PlayerStateViewModel(
            videoURL: nil, audioURL: audioURL, title: "听视频后台播放测试", referer: "https://www.bilibili.com",
            playbackContentMode: .audioOnly, engine: engine)
        coordinator.activate(player)
        player.setPlaybackIntent(true)
        defer {
            player.stop()
            coordinator.stopActivePlayback()
        }
        XCTAssertFalse(player.pauseForAppBackground())
        XCTAssertEqual(engine.backgroundPauseCallCount, 0)
        XCTAssertTrue(player.wantsAutoplay)
    }
    @MainActor func testDelayedStartupResumeCorrectionDoesNotRewindAdvancedAudioPlayback() async throws {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        let engine = PlayerLifecycleEngineSpy(isPlaying: true)
        engine.snapshotTime = 30
        let audioURL = try XCTUnwrap(URL(string: "https://example.com/audio.m4s"))
        let player = PlayerStateViewModel(
            videoURL: nil, audioURL: audioURL, title: "听视频前台进度测试", referer: "https://www.bilibili.com", resumeTime: 12,
            startupResumePolicy: .immediate, playbackContentMode: .audioOnly, engine: engine)
        let surface = VideoSurfaceContainerView()
        player.attachSurface(surface, prefersNativePlaybackControls: false)
        coordinator.activate(player)
        player.setPlaybackIntent(true)
        defer {
            player.stop()
            coordinator.stopActivePlayback()
        }
        player.play()
        try await Task.sleep(nanoseconds: 220_000_000)
        XCTAssertEqual(engine.seekCallCount, 0)
        XCTAssertEqual(engine.snapshotTime, 30)
    }
    @MainActor func testSeamlessPlaybackHandoffKeepsOldAudioUntilNewPlaybackStarts() {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        let oldEngine = PlayerLifecycleEngineSpy(isPlaying: true)
        oldEngine.snapshotTime = 18
        let oldPlayer = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/video.m4s"),
            audioURL: URL(string: "https://example.com/video-audio.m4s"), title: "原视频播放器",
            referer: "https://www.bilibili.com", engine: oldEngine)
        let newEngine = PlayerLifecycleEngineSpy(isPlaying: false)
        let newPlayer = PlayerStateViewModel(
            videoURL: nil, audioURL: URL(string: "https://example.com/audio-only.m4s"), title: "听视频播放器",
            referer: "https://www.bilibili.com", playbackContentMode: .audioOnly, engine: newEngine)
        let surface = VideoSurfaceContainerView()
        newPlayer.attachSurface(surface, prefersNativePlaybackControls: false)
        coordinator.activate(oldPlayer)
        defer {
            newPlayer.stop()
            oldPlayer.stop()
            coordinator.stopActivePlayback()
        }
        newPlayer.startSeamlessPlaybackHandoff(from: oldPlayer)
        XCTAssertTrue(coordinator.currentActivePlayer() === oldPlayer)
        XCTAssertEqual(oldEngine.pauseCallCount, 0)
        XCTAssertEqual(newEngine.lastSeekTime, 18)
        XCTAssertEqual(newEngine.temporaryAudioSuppressionValues.last, true)
        newEngine.onFirstFrame?(18)
        XCTAssertTrue(coordinator.currentActivePlayer() === newPlayer)
        XCTAssertGreaterThanOrEqual(oldEngine.pauseCallCount, 1)
        XCTAssertEqual(newEngine.temporaryAudioSuppressionValues.last, false)
    }
    @MainActor func testExplicitPauseCancelsPendingAppBackgroundPlaybackResume() {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        let engine = PlayerLifecycleEngineSpy(isPlaying: true)
        let player = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "系统后台手动暂停测试", referer: "https://www.bilibili.com", isLiveStream: true,
            engine: engine)
        let surface = VideoSurfaceContainerView()
        player.attachSurface(surface, prefersNativePlaybackControls: false)
        coordinator.activate(player)
        player.setPlaybackIntent(true)
        defer {
            player.stop()
            coordinator.stopActivePlayback()
        }
        player.pauseForAppBackground()
        player.pause()
        XCTAssertFalse(player.resumePlaybackAfterAppBackgroundIfNeeded())
        XCTAssertEqual(engine.playCallCount, 0)
    }
    @MainActor func testExplicitPlayClearsStaleBackgroundIntentSoNextLockPausesAgain() {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        let engine = PlayerLifecycleEngineSpy(isPlaying: true)
        let player = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "连续锁屏暂停测试", referer: "https://www.bilibili.com", isLiveStream: true,
            engine: engine)
        let surface = VideoSurfaceContainerView()
        player.attachSurface(surface, prefersNativePlaybackControls: false)
        coordinator.activate(player)
        player.setPlaybackIntent(true)
        defer {
            player.stop()
            coordinator.stopActivePlayback()
        }
        XCTAssertTrue(player.pauseForAppBackground())
        XCTAssertEqual(engine.backgroundPauseCallCount, 1)
        player.play()
        XCTAssertTrue(player.wantsAutoplay)
        XCTAssertTrue(player.pauseForAppBackground())
        XCTAssertEqual(engine.backgroundPauseCallCount, 2)
        XCTAssertFalse(player.wantsAutoplay)
    }
    @MainActor func testAppBackgroundRecoveryWaitsForFreshRenderedVideoFrame() {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        let engine = PlayerLifecycleEngineSpy(isPlaying: true)
        let player = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "后台画面恢复测试", referer: "https://www.bilibili.com", isLiveStream: true,
            engine: engine)
        let surface = VideoSurfaceContainerView()
        player.attachSurface(surface, prefersNativePlaybackControls: false)
        coordinator.activate(player)
        player.setPlaybackIntent(true)
        engine.onFirstFrame?(12)
        defer {
            player.stop()
            coordinator.stopActivePlayback()
        }
        XCTAssertTrue(player.isCurrentPlaybackSurfaceReadyForDisplay)
        XCTAssertTrue(player.pauseForAppBackground())
        XCTAssertFalse(player.isCurrentPlaybackSurfaceReadyForDisplay)
        XCTAssertTrue(player.resumePlaybackAfterAppBackgroundIfNeeded())
        XCTAssertFalse(player.isCurrentPlaybackSurfaceReadyForDisplay)
        // A stale AVPlayerLayer readiness callback must not remove the held frame
        // before the video output proves that fresh media is advancing.
        engine.onFirstFrame?(12)
        XCTAssertTrue(player.isAwaitingAppBackgroundSurfaceRecovery)
        XCTAssertFalse(player.isCurrentPlaybackSurfaceReadyForDisplay)
        engine.renderedVideoTime = 12
        XCTAssertFalse(player.isAppBackgroundSurfaceRecoveryReadyForReveal())
        engine.renderedVideoTime = 12.04
        XCTAssertTrue(player.isAppBackgroundSurfaceRecoveryReadyForReveal())
        player.finishAppBackgroundSurfaceRecoveryReveal()
        XCTAssertTrue(player.isCurrentPlaybackSurfaceReadyForDisplay)
    }
    @MainActor func testAppBackgroundRecoveryRefreshesVideoOutputBeforeMediaRebuild() async throws {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        let engine = PlayerLifecycleEngineSpy(isPlaying: true)
        engine.playerItemRecoveryResult = nil
        let player = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "后台分阶段恢复测试", referer: "https://www.bilibili.com", isLiveStream: true,
            engine: engine)
        let surface = VideoSurfaceContainerView()
        player.attachSurface(surface, prefersNativePlaybackControls: false)
        coordinator.activate(player)
        player.setPlaybackIntent(true)
        engine.onFirstFrame?(12)
        defer {
            player.stop()
            coordinator.stopActivePlayback()
        }
        XCTAssertTrue(player.pauseForAppBackground())
        XCTAssertTrue(player.resumePlaybackAfterAppBackgroundIfNeeded())
        try await Task.sleep(nanoseconds: 1_100_000_000)
        XCTAssertEqual(engine.videoOutputRefreshCallCount, 1)
        XCTAssertEqual(engine.playerItemRecoveryCallCount, 0)
        XCTAssertEqual(engine.prepareCallCount, 0)
        try await Task.sleep(nanoseconds: 1_350_000_000)
        XCTAssertEqual(engine.videoOutputRefreshCallCount, 1)
        XCTAssertEqual(engine.playerItemRecoveryCallCount, 1)
        XCTAssertEqual(engine.prepareCallCount, 1)
    }
    @MainActor func testFreshRenderedFramesAfterVideoOutputRefreshAvoidMediaRebuild() async throws {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        let engine = PlayerLifecycleEngineSpy(isPlaying: true)
        let player = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "后台软恢复成功测试", referer: "https://www.bilibili.com", isLiveStream: true,
            engine: engine)
        let surface = VideoSurfaceContainerView()
        player.attachSurface(surface, prefersNativePlaybackControls: false)
        coordinator.activate(player)
        player.setPlaybackIntent(true)
        engine.onFirstFrame?(12)
        defer {
            player.stop()
            coordinator.stopActivePlayback()
        }
        XCTAssertTrue(player.pauseForAppBackground())
        XCTAssertTrue(player.resumePlaybackAfterAppBackgroundIfNeeded())
        try await Task.sleep(nanoseconds: 1_100_000_000)
        XCTAssertEqual(engine.videoOutputRefreshCallCount, 1)
        XCTAssertEqual(engine.prepareCallCount, 0)
        engine.renderedVideoTime = 12
        XCTAssertFalse(player.isAppBackgroundSurfaceRecoveryReadyForReveal())
        engine.renderedVideoTime = 12.04
        XCTAssertTrue(player.isAppBackgroundSurfaceRecoveryReadyForReveal())
        try await Task.sleep(nanoseconds: 1_350_000_000)
        XCTAssertEqual(engine.videoOutputRefreshCallCount, 1)
        XCTAssertEqual(engine.playerItemRecoveryCallCount, 0)
        XCTAssertEqual(engine.prepareCallCount, 0)
    }
    @MainActor func testFreshRenderedFramesAfterPlayerItemRecoveryAvoidMediaRebuild() async throws {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        let engine = PlayerLifecycleEngineSpy(isPlaying: true)
        let player = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "后台 PlayerItem 恢复成功测试", referer: "https://www.bilibili.com",
            isLiveStream: true, engine: engine)
        let surface = VideoSurfaceContainerView()
        player.attachSurface(surface, prefersNativePlaybackControls: false)
        coordinator.activate(player)
        player.setPlaybackIntent(true)
        engine.onFirstFrame?(12)
        defer {
            player.stop()
            coordinator.stopActivePlayback()
        }
        XCTAssertTrue(player.pauseForAppBackground())
        XCTAssertTrue(player.resumePlaybackAfterAppBackgroundIfNeeded())
        try await Task.sleep(nanoseconds: 2_500_000_000)
        XCTAssertEqual(engine.videoOutputRefreshCallCount, 1)
        XCTAssertEqual(engine.playerItemRecoveryCallCount, 1)
        XCTAssertEqual(engine.prepareCallCount, 0)
        engine.renderedVideoTime = 12
        XCTAssertFalse(player.isAppBackgroundSurfaceRecoveryReadyForReveal())
        engine.renderedVideoTime = 12.04
        XCTAssertTrue(player.isAppBackgroundSurfaceRecoveryReadyForReveal())
        try await Task.sleep(nanoseconds: 1_650_000_000)
        XCTAssertEqual(engine.playerItemRecoveryCallCount, 1)
        XCTAssertEqual(engine.prepareCallCount, 0)
    }
    @MainActor func testPlayerItemRecoveryWithoutFreshFramesFallsBackToMediaRebuild() async throws {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        let engine = PlayerLifecycleEngineSpy(isPlaying: true)
        let player = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "后台 PlayerItem 兜底测试", referer: "https://www.bilibili.com",
            isLiveStream: true, engine: engine)
        let surface = VideoSurfaceContainerView()
        player.attachSurface(surface, prefersNativePlaybackControls: false)
        coordinator.activate(player)
        player.setPlaybackIntent(true)
        engine.onFirstFrame?(12)
        defer {
            player.stop()
            coordinator.stopActivePlayback()
        }
        XCTAssertTrue(player.pauseForAppBackground())
        XCTAssertTrue(player.resumePlaybackAfterAppBackgroundIfNeeded())
        try await Task.sleep(nanoseconds: 2_500_000_000)
        XCTAssertEqual(engine.playerItemRecoveryCallCount, 1)
        XCTAssertEqual(engine.prepareCallCount, 0)
        try await Task.sleep(nanoseconds: 1_650_000_000)
        XCTAssertEqual(engine.playerItemRecoveryCallCount, 1)
        XCTAssertEqual(engine.prepareCallCount, 1)
    }
    @MainActor func testPictureInPictureFeatureControlsAutomaticInlinePictureInPicture() {
        let surface = VideoSurfaceContainerView()
        let isSupported = AVPictureInPictureController.isPictureInPictureSupported()
        surface.setPictureInPictureEnabled(true)
        XCTAssertEqual(surface.nativePlayerViewController.allowsPictureInPicturePlayback, isSupported)
        XCTAssertEqual(surface.nativePlayerViewController.canStartPictureInPictureAutomaticallyFromInline, isSupported)
        surface.setPictureInPictureEnabled(false)
        XCTAssertFalse(surface.nativePlayerViewController.allowsPictureInPicturePlayback)
        XCTAssertFalse(surface.nativePlayerViewController.canStartPictureInPictureAutomaticallyFromInline)
    }
    @MainActor func testDisablingPictureInPictureLeavesNoCustomControllerAndRemainsDisabled() {
        let isSupported = AVPictureInPictureController.isPictureInPictureSupported()
        let player = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "画中画开关测试", referer: "https://www.bilibili.com")
        let surface = VideoSurfaceContainerView()
        defer {
            surface.detachPlayerSurface()
            player.stop()
        }
        player.attachSurface(surface, prefersNativePlaybackControls: false)
        player.setPictureInPictureEnabled(true)
        XCTAssertEqual(player.hasConfiguredPictureInPictureControllerForTesting, isSupported)
        player.setPictureInPictureEnabled(false)
        player.setPictureInPictureEnabled(false)
        XCTAssertFalse(player.isPictureInPictureEnabled)
        XCTAssertFalse(player.hasConfiguredPictureInPictureControllerForTesting)
        XCTAssertFalse(surface.nativePlayerViewController.allowsPictureInPicturePlayback)
        XCTAssertFalse(surface.nativePlayerViewController.canStartPictureInPictureAutomaticallyFromInline)
    }
    @MainActor func testRepeatedPictureInPictureDisableStillStopsEngine() {
        let engine = PlayerLifecycleEngineSpy(isPlaying: true)
        engine.supportsPictureInPicture = true
        let player = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "画中画重复关闭测试", referer: "https://www.bilibili.com", engine: engine)
        defer { player.stop() }
        player.setPictureInPictureEnabled(true)
        player.setPictureInPictureEnabled(false)
        player.stopPictureInPictureIfNeeded()
        XCTAssertEqual(engine.pictureInPictureEnabledValues, [true, false])
        XCTAssertEqual(engine.stopPictureInPictureCallCount, 2)
        XCTAssertFalse(player.isPictureInPictureEnabled)
    }
    @MainActor func testBackgroundPlaybackToggleConfiguresAVPlayerBeforeBackgroundEntry() throws {
        let engine = AVPlayerHLSBridgeEngine()
        let player = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "后台策略测试", referer: "https://www.bilibili.com", engine: engine)
        let controller = AVPlayerViewController()
        engine.attachNativePlaybackController(controller)
        let avPlayer = try XCTUnwrap(controller.player)
        defer {
            engine.detachNativePlaybackController(controller)
            player.stop()
        }
        XCTAssertEqual(avPlayer.audiovisualBackgroundPlaybackPolicy, .automatic)
        for _ in 0..<2 {
            player.setBackgroundPlaybackEnabled(true)
            XCTAssertEqual(avPlayer.audiovisualBackgroundPlaybackPolicy, .continuesIfPossible)
            XCTAssertTrue(controller.player === avPlayer)
            player.setBackgroundPlaybackEnabled(false)
            XCTAssertEqual(avPlayer.audiovisualBackgroundPlaybackPolicy, .automatic)
        }
    }
    @MainActor func testAudioOnlyAVPlayerContinuesInBackgroundWithoutVideoOptIn() throws {
        let engine = AVPlayerHLSBridgeEngine()
        let player = PlayerStateViewModel(
            videoURL: nil, audioURL: URL(string: "https://example.com/audio.m4s"), title: "听视频后台策略测试",
            referer: "https://www.bilibili.com", playbackContentMode: .audioOnly, engine: engine)
        let controller = AVPlayerViewController()
        engine.attachNativePlaybackController(controller)
        defer {
            engine.detachNativePlaybackController(controller)
            player.stop()
        }
        let avPlayer = try XCTUnwrap(controller.player)
        XCTAssertEqual(avPlayer.audiovisualBackgroundPlaybackPolicy, .continuesIfPossible)
        player.setBackgroundPlaybackEnabled(false)
        XCTAssertEqual(avPlayer.audiovisualBackgroundPlaybackPolicy, .continuesIfPossible)
    }
    @MainActor func testBackgroundPlaybackDetachesVisualSinksOnBackgroundAndRestoresOnForeground() throws {
        let engine = AVPlayerHLSBridgeEngine()
        let player = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/v.m4s"), audioURL: URL(string: "https://example.com/a.m4s"),
            title: "后台音轨无感切换测试", referer: "https://www.bilibili.com", engine: engine)
        let surface = VideoSurfaceContainerView()
        surface.setPlayerViewModel(player, prefersNativePlaybackControls: true)
        player.attachSurface(surface, prefersNativePlaybackControls: true)
        let controller = surface.nativePlayerViewController
        let avPlayer = try XCTUnwrap(controller.player)
        defer {
            surface.detachPlayerSurface()
            ActivePlaybackCoordinator.shared.unregister(player)
            player.stop()
        }
        ActivePlaybackCoordinator.shared.activate(player)
        player.setBackgroundPlaybackEnabled(true)
        player.setAutomaticPictureInPictureFromInlineAllowed(false)
        XCTAssertFalse(ActivePlaybackCoordinator.shared.pauseActivePlaybackForAppBackground())
        XCTAssertEqual(avPlayer.audiovisualBackgroundPlaybackPolicy, .continuesIfPossible)
        XCTAssertNil(controller.player)
        ActivePlaybackCoordinator.shared.restoreActivePlaybackForAppForeground()
        XCTAssertTrue(controller.player === avPlayer)
    }
    @MainActor func testVideoSurfaceContainerCanShowSystemPlaybackControls() {
        let surface = VideoSurfaceContainerView()
        XCTAssertFalse(surface.nativePlayerViewController.showsPlaybackControls)
        surface.setShowsSystemPlaybackControls(true)
        XCTAssertTrue(surface.nativePlayerViewController.showsPlaybackControls)
        XCTAssertTrue(surface.nativePlayerViewController.speeds.isEmpty)
        XCTAssertFalse(surface.nativePlayerViewController.allowsVideoFrameAnalysis)
        let engine = AVPlayerHLSBridgeEngine()
        engine.attachNativePlaybackController(surface.nativePlayerViewController)
        XCTAssertTrue(surface.nativePlayerViewController.showsPlaybackControls)
        XCTAssertTrue(surface.nativePlayerViewController.speeds.isEmpty)
        XCTAssertFalse(surface.nativePlayerViewController.allowsVideoFrameAnalysis)
        engine.detachNativePlaybackController(surface.nativePlayerViewController)
    }
    @MainActor func testNativePlaybackControlsInstallNonCancellingSurfaceGestures() {
        let surface = VideoSurfaceContainerView()
        let player = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "原生手势测试", referer: "https://www.bilibili.com")
        defer {
            surface.detachPlayerSurface()
            player.stop()
        }
        surface.setPlayerViewModel(player, prefersNativePlaybackControls: true)
        surface.setShowsSystemPlaybackControls(true)
        surface.setNativePlaybackControllerEnabled(true)
        let gestureRecognizers =
            surface.nativePlayerViewController.contentOverlayView?.subviews.flatMap { $0.gestureRecognizers ?? [] }
            ?? []
        let doubleTapGesture = gestureRecognizers.compactMap { $0 as? UITapGestureRecognizer }.first {
            $0.numberOfTapsRequired == 2
        }
        let panGesture = gestureRecognizers.first { $0 is UIPanGestureRecognizer }
        let longPressGesture = gestureRecognizers.compactMap { $0 as? UILongPressGestureRecognizer }.first
        XCTAssertNotNil(doubleTapGesture)
        XCTAssertNotNil(panGesture)
        XCTAssertNotNil(longPressGesture)
        XCTAssertFalse(doubleTapGesture?.cancelsTouchesInView ?? true)
        XCTAssertFalse(doubleTapGesture?.delaysTouchesBegan ?? true)
        XCTAssertTrue(panGesture?.cancelsTouchesInView ?? false)
        XCTAssertFalse(panGesture?.delaysTouchesBegan ?? true)
        XCTAssertTrue(longPressGesture?.cancelsTouchesInView ?? false)
        XCTAssertFalse(longPressGesture?.delaysTouchesBegan ?? true)
        XCTAssertTrue(longPressGesture?.delaysTouchesEnded ?? false)
        XCTAssertEqual(
            longPressGesture?.minimumPressDuration ?? 0,
            PlayerSpeedBoostPolicy.minimumPressDuration, accuracy: 0.001)
        XCTAssertEqual(
            longPressGesture?.allowableMovement ?? 0,
            PlayerSpeedBoostPolicy.allowableMovement, accuracy: 0.001)
        XCTAssertTrue(surface.nativePlayerViewController.contentOverlayView?.isUserInteractionEnabled == true)
        surface.setShowsSystemPlaybackControls(false)
        let recognizersWhenControlsHidden =
            surface.nativePlayerViewController.contentOverlayView?.subviews.flatMap { $0.gestureRecognizers ?? [] }
            ?? []
        XCTAssertTrue(recognizersWhenControlsHidden.contains { $0 is UIPanGestureRecognizer })
        XCTAssertTrue(
            recognizersWhenControlsHidden.contains { ($0 as? UITapGestureRecognizer)?.numberOfTapsRequired == 2 })
        XCTAssertTrue(
            recognizersWhenControlsHidden.contains {
                ($0 as? UILongPressGestureRecognizer)?.minimumPressDuration
                    == PlayerSpeedBoostPolicy.minimumPressDuration
            })
        XCTAssertTrue(surface.nativePlayerViewController.contentOverlayView?.isUserInteractionEnabled == true)
    }
    @MainActor func testNativePlaybackControlsLongPressSpeedBoostTogglesTemporaryTwoXRateAndResetsSafely() async throws
    {
        let engine = PlayerLifecycleEngineSpy(isPlaying: true)
        engine.usesNativePlaybackControls = true
        let player = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "原生控件长按二倍速测试", referer: "https://www.bilibili.com", engine: engine)
        let surface = VideoSurfaceContainerView()
        let hostVC = UIViewController()
        hostVC.view.frame = CGRect(x: 0, y: 0, width: 390, height: 220)
        surface.frame = hostVC.view.bounds
        hostVC.view.addSubview(surface)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = .light
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 220)
        window.rootViewController = hostVC
        window.makeKeyAndVisible()
        defer {
            surface.detachPlayerSurface()
            player.stop()
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKey()
        }
        surface.setPlayerViewModel(player, prefersNativePlaybackControls: true)
        surface.setShowsSystemPlaybackControls(true)
        player.attachSurface(surface, prefersNativePlaybackControls: true)
        engine.onPlaybackStateChange?(.playing)
        hostVC.view.layoutIfNeeded()
        let controller = surface.debugNativeSurfaceGestureController
        XCTAssertEqual(
            controller.debugLongPressGesture.minimumPressDuration,
            PlayerSpeedBoostPolicy.minimumPressDuration, accuracy: 0.001)
        XCTAssertEqual(
            controller.debugLongPressGesture.allowableMovement,
            PlayerSpeedBoostPolicy.allowableMovement, accuracy: 0.001)
        XCTAssertEqual(controller.debugHostingViewController.overrideUserInterfaceStyle, .dark)
        XCTAssertEqual(player.playbackRate, .x10)
        XCTAssertEqual(controller.debugSpeedBoostPhase, .idle)
        XCTAssertFalse(controller.debugIsSpeedBoostIndicatorVisible)
        let bounds = CGRect(x: 0, y: 0, width: 390, height: 220)
        XCTAssertFalse(
            controller.debugShouldBeginLongPress(at: CGPoint(x: 12, y: 110), in: bounds, showsPlaybackControls: true))
        XCTAssertFalse(
            controller.debugShouldBeginLongPress(at: CGPoint(x: 378, y: 110), in: bounds, showsPlaybackControls: true))
        XCTAssertFalse(
            controller.debugShouldBeginLongPress(at: CGPoint(x: 195, y: 185), in: bounds, showsPlaybackControls: true))
        XCTAssertTrue(
            controller.debugShouldBeginLongPress(at: CGPoint(x: 195, y: 185), in: bounds, showsPlaybackControls: false))
        XCTAssertTrue(
            controller.debugShouldBeginLongPress(at: CGPoint(x: 195, y: 110), in: bounds, showsPlaybackControls: true))
        // Active pan/seek must prevent long-press speed boost from starting.
        controller.debugSimulatePanActive(isSeeking: true)
        XCTAssertFalse(
            controller.debugShouldBeginLongPress(at: CGPoint(x: 195, y: 110), in: bounds, showsPlaybackControls: true))
        controller.debugTriggerLongPress(state: .began)
        XCTAssertEqual(player.playbackRate, .x10)
        XCTAssertEqual(controller.debugSpeedBoostPhase, .idle)
        controller.debugSimulatePanActive(isSeeking: false)
        // Begin long-press -> temporary 2.0x default boost & top capsule HUD visible, pan blocked.
        controller.debugTriggerLongPress(state: .began, location: CGPoint(x: 195, y: 110), containerWidth: bounds.width)
        XCTAssertEqual(player.playbackRate, .x20)
        XCTAssertEqual(controller.debugSpeedBoostPhase, .boosting)
        XCTAssertEqual(controller.debugSpeedBoostDisplayedRate, .x20)
        XCTAssertTrue(controller.debugIsSpeedBoostIndicatorVisible)
        XCTAssertFalse(controller.gestureRecognizerShouldBegin(controller.debugPanGesture))
        // Slide right -> 3.0x; slide left -> 1.5x, further left clamps at 1.5x.
        controller.debugTriggerLongPress(
            state: .changed, location: CGPoint(x: 255, y: 110), containerWidth: bounds.width)
        XCTAssertEqual(player.playbackRate, .x30)
        XCTAssertEqual(controller.debugSpeedBoostDisplayedRate, .x30)
        controller.debugTriggerLongPress(
            state: .changed, location: CGPoint(x: 135, y: 110), containerWidth: bounds.width)
        XCTAssertEqual(player.playbackRate, .x15)
        XCTAssertEqual(controller.debugSpeedBoostDisplayedRate, .x15)
        controller.debugTriggerLongPress(
            state: .changed, location: CGPoint(x: 85, y: 110), containerWidth: bounds.width)
        XCTAssertEqual(player.playbackRate, .x15)
        XCTAssertEqual(controller.debugSpeedBoostDisplayedRate, .x15)
        // End long-press -> restores 1.0x immediately and transitions restoring -> idle.
        controller.debugTriggerLongPress(state: .ended)
        XCTAssertEqual(player.playbackRate, .x10)
        XCTAssertEqual(controller.debugSpeedBoostPhase, .restoring)
        XCTAssertEqual(controller.debugSpeedBoostDisplayedRate, .x10)
        for _ in 0..<25 where controller.debugSpeedBoostPhase != .idle { try await Task.sleep(for: .milliseconds(40)) }
        XCTAssertEqual(controller.debugSpeedBoostPhase, .idle)
        XCTAssertFalse(controller.debugIsSpeedBoostIndicatorVisible)
        // Slide up to lock, then verify detaching & re-attaching (e.g. native fullscreen / PiP reparenting)
        // preserves locked speed and HUD, while unlock & stop restore/clear cleanly.
        player.setPlaybackRate(.x15)
        controller.debugTriggerLongPress(state: .began, location: CGPoint(x: 195, y: 110), containerWidth: bounds.width)
        XCTAssertEqual(player.playbackRate, .x20)
        XCTAssertEqual(controller.debugSpeedBoostPhase, .boosting)
        controller.debugTriggerLongPress(
            state: .changed, location: CGPoint(x: 195, y: 50), containerWidth: bounds.width)
        controller.debugTriggerLongPress(state: .ended)
        XCTAssertEqual(controller.debugSpeedBoostPhase, .locked)
        XCTAssertEqual(player.speedBoostModel.phase, .locked)
        XCTAssertEqual(player.playbackRate, .x20)
        // A rejected edge long-press ending must not disrupt the locked boost.
        controller.debugTriggerLongPress(state: .began, location: CGPoint(x: 8, y: 110), containerWidth: bounds.width)
        controller.debugTriggerLongPress(state: .ended)
        XCTAssertEqual(controller.debugSpeedBoostPhase, .locked)
        XCTAssertEqual(player.playbackRate, .x20)
        // Detaching surface preserves locked speed on the player while detached controller falls back to idle.
        surface.detachPlayerSurface()
        XCTAssertEqual(player.playbackRate, .x20)
        XCTAssertEqual(player.speedBoostModel.phase, .locked)
        XCTAssertEqual(controller.debugSpeedBoostPhase, .idle)
        // Re-attaching surface rebinds controller HUD to the player's locked speed boost.
        surface.setPlayerViewModel(player, prefersNativePlaybackControls: true)
        player.attachSurface(surface, prefersNativePlaybackControls: true)
        XCTAssertEqual(controller.debugSpeedBoostPhase, .locked)
        XCTAssertEqual(controller.debugSpeedBoostDisplayedRate, .x20)
        XCTAssertTrue(controller.debugIsSpeedBoostIndicatorVisible)
        // Explicit unlock restores original 1.5x baseline rate.
        player.speedBoostModel.unlock(playerViewModel: player) {}
        XCTAssertEqual(player.playbackRate, .x15)
        XCTAssertEqual(controller.debugSpeedBoostPhase, .restoring)
        // Locking again and stopping the player ends locked state via .terminated.
        controller.debugTriggerLongPress(state: .began, location: CGPoint(x: 195, y: 110), containerWidth: bounds.width)
        controller.debugTriggerLongPress(
            state: .changed, location: CGPoint(x: 195, y: 50), containerWidth: bounds.width)
        controller.debugTriggerLongPress(state: .ended)
        XCTAssertEqual(player.speedBoostModel.phase, .locked)
        player.stop()
        XCTAssertNotEqual(player.speedBoostModel.phase, .boosting)
        XCTAssertNotEqual(player.speedBoostModel.phase, .locked)
    }
    @MainActor func testCoreVideoPlayerManagerUsesAVPlayer() {
        let manager = CoreVideoPlayerManager()
        XCTAssertTrue(manager.makeRenderingEngine() is AVPlayerHLSBridgeEngine)
        XCTAssertTrue(manager.makePlayer() is AVPlayerAdapter)
    }
    @MainActor func testUserSeekKeepsAudioSuppressedUntilTargetVideoAdvancesAndUIReveals() async throws {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        let engine = PlayerLifecycleEngineSpy(isPlaying: true)
        let metricsID = UUID().uuidString
        engine.snapshotBufferObservationAvailable = true
        let player = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "Seek moving-frame reveal", referer: "https://www.bilibili.com",
            metricsID: metricsID, engine: engine)
        let surface = VideoSurfaceContainerView()
        player.attachSurface(surface, prefersNativePlaybackControls: false)
        coordinator.activate(player)
        player.setPlaybackIntent(true)
        engine.onFirstFrame?(12)
        defer {
            player.stop()
            coordinator.stopActivePlayback()
        }
        engine.snapshotTime = 30
        engine.renderedVideoTime = 30
        engine.requiresRenderedVideoTimeForRecovery = true
        player.beginUserScrubInteraction()
        player.seekAfterSliderCommit(to: 0.5)
        for _ in 0..<100 where engine.playCallCount == 0 { await Task.yield() }
        XCTAssertGreaterThan(engine.playCallCount, 0)
        let suppressionStart = try XCTUnwrap(engine.temporaryAudioSuppressionValues.lastIndex(of: true))
        try await Task.sleep(nanoseconds: 200_000_000)
        engine.onPlaybackStateChange?(.playing)
        player.finishUserSeekVisualReveal()
        XCTAssertTrue(player.isUserSeeking, "A static target frame must not release audio/video")
        XCTAssertFalse(engine.temporaryAudioSuppressionValues.dropFirst(suppressionStart).contains(false))
        engine.renderedVideoTime = 30.04
        engine.snapshotTime = 30.04
        engine.onPlaybackStateChange?(.playing)
        try await Task.sleep(nanoseconds: 180_000_000)
        engine.onPlaybackStateChange?(.playing)
        XCTAssertFalse(player.isUserSeeking)
        player.finishUserSeekVisualReveal()
        XCTAssertEqual(engine.temporaryAudioSuppressionValues.last, false)
        let session = try XCTUnwrap(PlayerPerformanceStore.shared.session(for: metricsID))
        let transition = try XCTUnwrap(session.seekMessage)
        let recovery = try XCTUnwrap(session.seekRecoveryMessage)
        let sampleID = try XCTUnwrap(
            transition.components(separatedBy: "sampleID=").last?.components(separatedBy: " ").first)
        XCTAssertFalse(sampleID.isEmpty)
        XCTAssertTrue(recovery.contains("sampleID=\(sampleID)"))
        XCTAssertTrue(recovery.contains("mode=seekPlaying"))
        XCTAssertTrue(recovery.contains("targetLoadedRange=covered"))
    }
    @MainActor func testUserSeekRevealsWhenVerifiedVideoNaturallyLeavesTargetWindow() async throws {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        let engine = PlayerLifecycleEngineSpy(isPlaying: true)
        let player = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "Seek advancing beyond target window",
            referer: "https://www.bilibili.com", engine: engine)
        let surface = VideoSurfaceContainerView()
        player.attachSurface(surface, prefersNativePlaybackControls: false)
        coordinator.activate(player)
        player.setPlaybackIntent(true)
        engine.onFirstFrame?(12)
        defer {
            player.stop()
            coordinator.stopActivePlayback()
        }
        engine.snapshotTime = 30.2667
        engine.renderedVideoTime = 30.2667
        engine.requiresRenderedVideoTimeForRecovery = true
        player.beginUserScrubInteraction()
        player.seekAfterSliderCommit(to: 0.5)
        for _ in 0..<100 where engine.playCallCount == 0 { await Task.yield() }
        XCTAssertGreaterThan(engine.playCallCount, 0)
        engine.snapshotTime = 30.3
        engine.renderedVideoTime = 30.3
        engine.onPlaybackStateChange?(.playing)
        XCTAssertTrue(player.isUserSeeking)
        // Normal forward motion crosses +0.5s before the settle timer is checked.
        engine.snapshotTime = 30.5602
        engine.renderedVideoTime = 30.5333
        engine.onPlaybackStateChange?(.playing)
        try await Task.sleep(nanoseconds: 180_000_000)
        engine.onPlaybackStateChange?(.playing)
        XCTAssertFalse(player.isUserSeeking, "Verified moving video must not wait for the 2.4s fallback")
        player.finishUserSeekVisualReveal()
        XCTAssertEqual(engine.temporaryAudioSuppressionValues.last, false)
    }
    @MainActor func testSeekDeadlineRechecksFreshSnapshotWithoutPeriodicOrEngineCallbacks() async throws {
        let (player, engine, surface) = try await makePlayerWithPendingSeekDeadline()
        defer {
            withExtendedLifetime(surface) { player.stop() }
            ActivePlaybackCoordinator.shared.stopActivePlayback()
        }
        try await waitForSeekDeadlineCondition { engine.recoveryEvents.contains("uiRevealDeadlineCheck") }
        XCTAssertFalse(player.isUserSeeking)
        XCTAssertFalse(player.debugHasPendingUserSeekRevealDeadline)
        XCTAssertEqual(
            engine.temporaryAudioSuppressionValues.last, true,
            "Deadline reveal must still wait for the visual release callback before restoring audio")
        player.finishUserSeekVisualReveal()
        XCTAssertEqual(engine.temporaryAudioSuppressionValues.last, false)
    }
    @MainActor func testSeekDeadlineRejectsFreshInvalidFrame() async throws {
        let (player, engine, surface) = try await makePlayerWithPendingSeekDeadline()
        defer {
            withExtendedLifetime(surface) { player.stop() }
            ActivePlaybackCoordinator.shared.stopActivePlayback()
        }
        engine.renderedVideoTime = 5
        try await waitForSeekDeadlineCondition { engine.recoveryEvents.contains("uiRevealDeadlineCheck") }
        XCTAssertTrue(player.isUserSeeking, "The timer itself must never authorize reveal")
        XCTAssertFalse(player.debugHasPendingUserSeekRevealDeadline)
        XCTAssertEqual(engine.temporaryAudioSuppressionValues.last, true)
    }
    @MainActor func testPauseCancelsPendingSeekDeadline() async throws {
        let (player, engine, surface) = try await makePlayerWithPendingSeekDeadline()
        defer {
            withExtendedLifetime(surface) { player.stop() }
            ActivePlaybackCoordinator.shared.stopActivePlayback()
        }
        player.pause()
        XCTAssertFalse(player.debugHasPendingUserSeekRevealDeadline)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(engine.recoveryEvents.contains("uiRevealDeadlineCheck"))
        XCTAssertFalse(player.wantsAutoplay)
    }
    @MainActor func testNewSeekToSameTargetCannotConsumeOldDeadline() async throws {
        let (player, engine, surface) = try await makePlayerWithPendingSeekDeadline()
        defer {
            withExtendedLifetime(surface) { player.stop() }
            ActivePlaybackCoordinator.shared.stopActivePlayback()
        }
        let previousPlayCount = engine.playCallCount
        player.beginUserScrubInteraction()
        player.seekAfterSliderCommit(to: 0.5)
        XCTAssertFalse(player.debugHasPendingUserSeekRevealDeadline)
        try await waitForSeekDeadlineCondition { engine.playCallCount > previousPlayCount }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(engine.recoveryEvents.contains("uiRevealDeadlineCheck"))
        XCTAssertTrue(player.isUserSeeking, "The replacement seek still has only a static frame")
        XCTAssertEqual(engine.temporaryAudioSuppressionValues.last, true)
    }
    @MainActor func testSurfaceDetachCancelsPendingSeekDeadline() async throws {
        let (player, engine, surface) = try await makePlayerWithPendingSeekDeadline()
        defer {
            player.stop()
            ActivePlaybackCoordinator.shared.stopActivePlayback()
        }
        player.detachSurface(surface)
        XCTAssertFalse(player.debugHasPendingUserSeekRevealDeadline)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(engine.recoveryEvents.contains("uiRevealDeadlineCheck"))
    }
    @MainActor func testStopCancelsPendingSeekDeadline() async throws {
        let (player, engine, surface) = try await makePlayerWithPendingSeekDeadline()
        defer {
            withExtendedLifetime(surface) {}
            ActivePlaybackCoordinator.shared.stopActivePlayback()
        }
        player.stop()
        XCTAssertFalse(player.debugHasPendingUserSeekRevealDeadline)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(engine.recoveryEvents.contains("uiRevealDeadlineCheck"))
        XCTAssertFalse(engine.hasMedia)
    }
    @MainActor private func makePlayerWithPendingSeekDeadline() async throws -> (
        PlayerStateViewModel, PlayerLifecycleEngineSpy, VideoSurfaceContainerView
    ) {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        let engine = PlayerLifecycleEngineSpy(isPlaying: true)
        let player = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "Seek deadline recheck", referer: "https://www.bilibili.com",
            engine: engine)
        let surface = VideoSurfaceContainerView()
        player.attachSurface(surface, prefersNativePlaybackControls: false)
        coordinator.activate(player)
        player.setPlaybackIntent(true)
        engine.onFirstFrame?(12)
        engine.snapshotTime = 30
        engine.renderedVideoTime = 30
        engine.requiresRenderedVideoTimeForRecovery = true
        player.beginUserScrubInteraction()
        player.seekAfterSliderCommit(to: 0.5)
        try await waitForSeekDeadlineCondition { engine.playCallCount > 0 }
        engine.snapshotTime = 30.04
        engine.renderedVideoTime = 30.04
        engine.onPlaybackStateChange?(.playing)
        try await waitForSeekDeadlineCondition { player.debugHasPendingUserSeekRevealDeadline }
        // Exclude the periodic fallback so this scenario proves the one-shot callback.
        player.debugSuspendPeriodicPlaybackRefresh()
        return (player, engine, surface)
    }
    @MainActor private func waitForSeekDeadlineCondition(_ predicate: () -> Bool) async throws {
        let timeout = ContinuousClock.now.advanced(by: .seconds(2))
        while ContinuousClock.now < timeout {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Seek deadline condition did not become true")
        throw NSError(domain: "SeekDeadlineTest", code: 1)
    }
    @MainActor func testSeekResumeUsesNonDestructiveSurfaceRecoveryWithoutRebind() async throws {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        let engine = PlayerLifecycleEngineSpy(isPlaying: true)
        engine.usesNativePlaybackControls = true
        let player = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "Seek resume without rebind", referer: "https://www.bilibili.com",
            engine: engine)
        let surface = VideoSurfaceContainerView()
        player.attachSurface(surface, prefersNativePlaybackControls: true)
        coordinator.activate(player)
        player.setPlaybackIntent(true)
        engine.onFirstFrame?(12)
        defer {
            player.stop()
            coordinator.stopActivePlayback()
        }
        engine.snapshotTime = 30
        engine.renderedVideoTime = 30
        player.beginUserScrubInteraction()
        player.seekAfterSliderCommit(to: 0.5)
        try await waitForSeekDeadlineCondition { engine.playCallCount > 0 }
        XCTAssertGreaterThan(engine.recoverSurfaceForSeekResumeCallCount, 0)
        XCTAssertEqual(engine.recoverSurfaceCallCount, 0)
        XCTAssertFalse(player.isUserSeeking)
        XCTAssertFalse(player.isBuffering)
        XCTAssertEqual(engine.temporaryAudioSuppressionValues.last, false)
    }
    @MainActor func testNativeSurfaceWatchdogDoesNotReseekWhenPlaybackAdvancesPastTargetWindow() async throws {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        let engine = PlayerLifecycleEngineSpy(isPlaying: true)
        engine.usesNativePlaybackControls = true
        let metricsID = UUID().uuidString
        let player = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "Native surface watchdog progression",
            referer: "https://www.bilibili.com", durationHint: 600, metricsID: metricsID, engine: engine)
        let surface = VideoSurfaceContainerView()
        player.attachSurface(surface, prefersNativePlaybackControls: true)
        coordinator.activate(player)
        player.setPlaybackIntent(true)
        engine.onFirstFrame?(12)
        engine.onPlaybackStateChange?(.playing)
        defer {
            player.stop()
            coordinator.stopActivePlayback()
        }
        engine.snapshotTime = 12
        player.beginUserScrubInteraction()
        player.seekAfterSliderCommit(to: 0.5)
        try await waitForSeekDeadlineCondition { engine.playCallCount > 0 }
        // Simulate real 1.2s timer tick beyond the old +/-0.5s reveal window
        // without a UIKit surface snapshot image on AVPlayerViewController.
        engine.surfaceSnapshotImage = nil
        engine.renderedVideoTime = nil
        engine.snapshotTime = 301.2
        engine.onPlaybackStateChange?(.playing)
        try await waitForSeekDeadlineCondition {
            PlayerPerformanceStore.shared.session(for: metricsID)?.seekRecoveryMessage?.contains("recovered=true")
                == true
        }
        XCTAssertEqual(engine.seekCallCount, 0)
        XCTAssertEqual(engine.recoverSurfaceCallCount, 0)
    }
    @MainActor func testLiveScrubPreviewDispatchesBufferedKeyframesAndCancelsOnCommit() async throws {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        let engine = PlayerLifecycleEngineSpy(isPlaying: true)
        engine.usesNativePlaybackControls = true
        engine.bufferedTimeCheckHandler = { $0 < 30 }
        let player = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "Live keyframe scrub", referer: "https://www.bilibili.com",
            engine: engine)
        let surface = VideoSurfaceContainerView()
        player.attachSurface(surface, prefersNativePlaybackControls: true)
        coordinator.activate(player)
        player.setPlaybackIntent(true)
        engine.onFirstFrame?(12)
        engine.onPlaybackStateChange?(.playing)
        defer {
            player.stop()
            coordinator.stopActivePlayback()
        }
        player.beginUserScrubInteraction()
        player.updateLiveScrubPreview(toProgress: 0.25, horizontalVelocity: 120)
        XCTAssertEqual(engine.liveScrubPreviewProgresses, [0.25])
        player.updateLiveScrubPreview(toProgress: 0.85, horizontalVelocity: 320)
        player.seekAfterSliderCommit(to: 0.85)
        try await Task.sleep(nanoseconds: 140_000_000)
        XCTAssertEqual(engine.liveScrubPreviewProgresses, [0.25])
    }
    @MainActor func testResumeWatchdogEndsAttemptWithoutRetiringLogicalOpenAndExplicitPauseStillWins() async throws {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        defer { coordinator.stopActivePlayback() }
        let ledger = StartupTapMeasurementLedger.shared
        for (index, arm) in ["retry","pause","background","pip"].enumerated() {
            let owner = UUID(), bvid = "BVResumeWatchdog"+arm
            let cid = 99881201 + index
            let tap = try XCTUnwrap(ledger.begin(bvid:bvid,cid:cid,source:"resumeWatchdogFixture",ownerID:owner))
            let claimed = try XCTUnwrap(ledger.claim(bvid:bvid,cid:cid,ownerID:owner))
            defer { ledger.invalidate(claimed,reason:"fixtureCleanup") }
            XCTAssertTrue(ledger.bind(claimed,bvid:bvid,cid:cid))
            let first = try XCTUnwrap(ledger.beginResumeMeasurement(claimed,owner:owner,cid:cid,target:28))
            XCTAssertTrue(ledger.claimResumePreparation(first))
            ledger.stage(claimed,attempt:first.attempt,name:"nativeLoadfileCallMs")
            let engine = PlayerLifecycleEngineSpy(isPlaying:false)
            engine.snapshotTime = 0
            engine.isCurrentVideoSurfaceHealthyForDisplay = false
            let player = PlayerStateViewModel(videoURL:URL(string:"https://example.com/resume-watchdog.m4s"),
                audioURL:nil,title:"actual VM watchdog fixture",referer:"https://www.bilibili.com",
                durationHint:60,resumeTime:28,metricsID:bvid,engine:engine,resumeMeasurement:first)
            defer { player.stop() }
            player.debugPlaybackRecoveryWatchdogDelayOverride = 50_000_000
            let surface = VideoSurfaceContainerView()
            player.attachSurface(surface,prefersNativePlaybackControls:false)
            coordinator.activate(player)
            player.setPlaybackIntent(true)
            let reported = expectation(description:"real watchdog terminal failure "+bvid)
            reported.assertForOverFulfill = false
            player.onPlaybackFailureWithReason = { _,_ in reported.fulfill() }
            let priorPauseCount = engine.pauseCallCount
            player.isBuffering = true
            engine.onPlaybackStateChange?(.buffering)
            await fulfillment(of:[reported],timeout:3)
            XCTAssertGreaterThan(engine.pauseCallCount,priorPauseCount,"The ordinary engine pause still executes.")
            XCTAssertFalse(player.wantsAutoplay)
            XCTAssertNotNil(player.errorMessage)
            XCTAssertFalse(ledger.active(claimed,attempt:first.attempt))
            XCTAssertTrue(ledger.matches(claimed,bvid:bvid,cid:cid),"An internal failure must retain the logical resume owner.")
            let failed = try XCTUnwrap(ledger.snapshot(ownerID:owner,tapID:tap.id,bvid:bvid,cid:cid))
            XCTAssertTrue(failed.lastAttemptFailureReason?.hasPrefix("watchdog:") == true)
            XCTAssertNil(failed.qualifiedDrawableMs)
            XCTAssertNil(failed.totalMs)
            if arm == "retry" {
                // Simulate the upper-level same-CID recovery constructing the
                // next actual receipt, not a synthetic physical presentation.
                let second = try XCTUnwrap(ledger.beginResumeMeasurement(claimed,owner:owner,cid:cid,target:28))
                XCTAssertNotEqual(first.attempt,second.attempt)
                XCTAssertTrue(ledger.claimResumePreparation(second))
                ledger.recordResumeFrame(first,source:.mpvEngine)
                XCTAssertTrue(ledger.active(claimed,attempt:second.attempt),"Late raw callback from the old attempt is fenced.")
                player.pause()
                XCTAssertTrue(ledger.active(claimed,attempt:second.attempt),"Old player's explicit pause must not retire successor receipt.")
                ledger.recordResumeFrame(second,source:.mpvEngine)
                let recovered = try XCTUnwrap(ledger.snapshot(ownerID:owner,tapID:tap.id,bvid:bvid,cid:cid))
                XCTAssertEqual(recovered.attemptIndex,2)
                XCTAssertEqual(recovered.totalEvidenceKind,.resumeUnqualifiedFrame)
                XCTAssertNil(recovered.qualifiedDrawableMs)
                XCTAssertNotNil(recovered.totalMs)
            } else if arm == "background" {
                // Actual watchdog left no active media; standard background
                // handling returns without another engine pause. Still retire
                // the failed logical receipt at the real lifecycle boundary.
                engine.hasMedia = false
                player.setBackgroundPlaybackEnabled(false)
                player.debugApplicationStateOverride = .background
                let afterWatchdogPauses = engine.pauseCallCount
                XCTAssertFalse(player.pauseForAppBackground())
                XCTAssertEqual(engine.pauseCallCount,afterWatchdogPauses)
                XCTAssertFalse(ledger.matches(claimed,bvid:bvid,cid:cid))
                let paused = try XCTUnwrap(ledger.snapshot(ownerID:owner,tapID:tap.id,bvid:bvid,cid:cid))
                XCTAssertEqual(paused.invalidationReason,"background")
                XCTAssertNil(ledger.beginResumeMeasurement(claimed,owner:owner,cid:cid,target:28))
            } else {
                if arm == "pip" {
                    engine.isPictureInPictureActive = true
                    player.debugApplicationStateOverride = .background
                    XCTAssertFalse(player.pauseForAppBackground())
                    XCTAssertTrue(ledger.matches(claimed,bvid:bvid,cid:cid),
                        "The existing active PiP background route must not be retired by the failed-gap observer.")
                    engine.isPictureInPictureActive = false
                }
                player.pause()
                XCTAssertFalse(ledger.matches(claimed,bvid:bvid,cid:cid),"A real user pause during the failed-attempt gap ends this open.")
                XCTAssertNil(ledger.beginResumeMeasurement(claimed,owner:owner,cid:cid,target:28))
            }
            player.stop()
            coordinator.stopActivePlayback()
        }
    }
    @MainActor func testStallWatchdogDoesNotFalseTriggerInBackgroundWhenAudioAdvancesWithSuspendedVideoSurface()
        async throws
    {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        let engine = PlayerLifecycleEngineSpy(isPlaying: true)
        engine.snapshotTime = 12
        let player = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/bg-stall-guard.m4s"), audioURL: nil,
            title: "后台音频推进不误触发恢复测试", referer: "https://www.bilibili.com", engine: engine)
        player.debugPlaybackRecoveryWatchdogDelayOverride = 120_000_000
        let surface = VideoSurfaceContainerView()
        player.attachSurface(surface, prefersNativePlaybackControls: false)
        coordinator.activate(player)
        player.setBackgroundPlaybackEnabled(true)
        player.setAutomaticPictureInPictureFromInlineAllowed(false)
        player.setPlaybackIntent(true)
        engine.onFirstFrame?(12)
        defer {
            player.stop()
            coordinator.stopActivePlayback()
        }
        // Arm the .stall watchdog, then immediately enter background with video surface suspended.
        player.play()
        XCTAssertFalse(player.pauseForAppBackground())
        engine.isVideoSurfaceSuspendedForBackgroundPlayback = true
        engine.isCurrentVideoSurfaceHealthyForDisplay = false
        engine.snapshotTime = 18
        try await Task.sleep(nanoseconds: 280_000_000)
        XCTAssertEqual(engine.recoverSurfaceCallCount, 0)
        XCTAssertEqual(engine.prepareCallCount, 0)
        XCTAssertNil(player.errorMessage)
        XCTAssertNotEqual(player.playbackPhase, .recovering)
    }
    @MainActor func testStallWatchdogRecoversRealStallAndForegroundUnhealthySurfaceWhileExcludingNonLocalDisplayModes()
        async throws
    {
        XCTAssertTrue(
            PlayerStateViewModel.expectsForegroundLocalVideoDisplay(
                playbackContentMode: .video, isAppInBackgroundForNowPlaying: false,
                isVideoSurfaceSuspendedForBackgroundPlayback: false, applicationState: .active,
                isPictureInPictureActive: false, isExternalPlaybackActive: false,
                hasPendingSeamlessPlaybackHandoff: false, isSwappedToAVPlayerForMPVBackgroundPiP: false,
                isStandbyPrewarm: false))
        XCTAssertFalse(
            PlayerStateViewModel.expectsForegroundLocalVideoDisplay(
                playbackContentMode: .audioOnly, isAppInBackgroundForNowPlaying: false,
                isVideoSurfaceSuspendedForBackgroundPlayback: false, applicationState: .active,
                isPictureInPictureActive: false, isExternalPlaybackActive: false,
                hasPendingSeamlessPlaybackHandoff: false, isSwappedToAVPlayerForMPVBackgroundPiP: false,
                isStandbyPrewarm: false))
        XCTAssertFalse(
            PlayerStateViewModel.expectsForegroundLocalVideoDisplay(
                playbackContentMode: .video, isAppInBackgroundForNowPlaying: true,
                isVideoSurfaceSuspendedForBackgroundPlayback: false, applicationState: .active,
                isPictureInPictureActive: false, isExternalPlaybackActive: false,
                hasPendingSeamlessPlaybackHandoff: false, isSwappedToAVPlayerForMPVBackgroundPiP: false,
                isStandbyPrewarm: false))
        XCTAssertFalse(
            PlayerStateViewModel.expectsForegroundLocalVideoDisplay(
                playbackContentMode: .video, isAppInBackgroundForNowPlaying: false,
                isVideoSurfaceSuspendedForBackgroundPlayback: true, applicationState: .active,
                isPictureInPictureActive: false, isExternalPlaybackActive: false,
                hasPendingSeamlessPlaybackHandoff: false, isSwappedToAVPlayerForMPVBackgroundPiP: false,
                isStandbyPrewarm: false))
        XCTAssertFalse(
            PlayerStateViewModel.expectsForegroundLocalVideoDisplay(
                playbackContentMode: .video, isAppInBackgroundForNowPlaying: false,
                isVideoSurfaceSuspendedForBackgroundPlayback: false, applicationState: .background,
                isPictureInPictureActive: false, isExternalPlaybackActive: false,
                hasPendingSeamlessPlaybackHandoff: false, isSwappedToAVPlayerForMPVBackgroundPiP: false,
                isStandbyPrewarm: false))
        XCTAssertFalse(
            PlayerStateViewModel.expectsForegroundLocalVideoDisplay(
                playbackContentMode: .video, isAppInBackgroundForNowPlaying: false,
                isVideoSurfaceSuspendedForBackgroundPlayback: false, applicationState: .active,
                isPictureInPictureActive: true, isExternalPlaybackActive: false,
                hasPendingSeamlessPlaybackHandoff: false, isSwappedToAVPlayerForMPVBackgroundPiP: false,
                isStandbyPrewarm: false))
        XCTAssertFalse(
            PlayerStateViewModel.expectsForegroundLocalVideoDisplay(
                playbackContentMode: .video, isAppInBackgroundForNowPlaying: false,
                isVideoSurfaceSuspendedForBackgroundPlayback: false, applicationState: .active,
                isPictureInPictureActive: false, isExternalPlaybackActive: true,
                hasPendingSeamlessPlaybackHandoff: false, isSwappedToAVPlayerForMPVBackgroundPiP: false,
                isStandbyPrewarm: false))
        XCTAssertFalse(
            PlayerStateViewModel.expectsForegroundLocalVideoDisplay(
                playbackContentMode: .video, isAppInBackgroundForNowPlaying: false,
                isVideoSurfaceSuspendedForBackgroundPlayback: false, applicationState: .active,
                isPictureInPictureActive: false, isExternalPlaybackActive: false,
                hasPendingSeamlessPlaybackHandoff: true, isSwappedToAVPlayerForMPVBackgroundPiP: false,
                isStandbyPrewarm: false))
        XCTAssertFalse(
            PlayerStateViewModel.expectsForegroundLocalVideoDisplay(
                playbackContentMode: .video, isAppInBackgroundForNowPlaying: false,
                isVideoSurfaceSuspendedForBackgroundPlayback: false, applicationState: .active,
                isPictureInPictureActive: false, isExternalPlaybackActive: false,
                hasPendingSeamlessPlaybackHandoff: false, isSwappedToAVPlayerForMPVBackgroundPiP: true,
                isStandbyPrewarm: false))
        XCTAssertFalse(
            PlayerStateViewModel.expectsForegroundLocalVideoDisplay(
                playbackContentMode: .video, isAppInBackgroundForNowPlaying: false,
                isVideoSurfaceSuspendedForBackgroundPlayback: false, applicationState: .active,
                isPictureInPictureActive: false, isExternalPlaybackActive: false,
                hasPendingSeamlessPlaybackHandoff: false, isSwappedToAVPlayerForMPVBackgroundPiP: false,
                isStandbyPrewarm: true))

        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        defer { coordinator.stopActivePlayback() }

        // Positive 1: real stall (buffering with stalled playback time) still triggers recovery.
        let stallEngine = PlayerLifecycleEngineSpy(isPlaying: true)
        stallEngine.snapshotTime = 12
        stallEngine.isCurrentVideoSurfaceHealthyForDisplay = true
        let stallPlayer = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/real-stall.m4s"), audioURL: nil,
            title: "真实卡顿恢复测试", referer: "https://www.bilibili.com", engine: stallEngine)
        stallPlayer.debugPlaybackRecoveryWatchdogDelayOverride = 120_000_000
        let stallSurface = VideoSurfaceContainerView()
        stallPlayer.attachSurface(stallSurface, prefersNativePlaybackControls: false)
        coordinator.activate(stallPlayer)
        stallPlayer.setPlaybackIntent(true)
        stallEngine.onFirstFrame?(12)
        defer { stallPlayer.stop() }
        stallPlayer.isBuffering = true
        stallEngine.onPlaybackStateChange?(.buffering)
        try await Task.sleep(nanoseconds: 280_000_000)
        XCTAssertGreaterThanOrEqual(stallEngine.recoverSurfaceCallCount, 1)
        stallPlayer.stop()

        // Positive 2: foreground video with advancing audio + unhealthy surface still triggers recovery.
        let blackSurfaceEngine = PlayerLifecycleEngineSpy(isPlaying: true)
        blackSurfaceEngine.snapshotTime = 12
        blackSurfaceEngine.isCurrentVideoSurfaceHealthyForDisplay = false
        let blackSurfacePlayer = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/black-surface.m4s"), audioURL: nil,
            title: "前台黑屏恢复测试", referer: "https://www.bilibili.com", engine: blackSurfaceEngine)
        blackSurfacePlayer.debugPlaybackRecoveryWatchdogDelayOverride = 120_000_000
        let blackSurface = VideoSurfaceContainerView()
        blackSurfacePlayer.attachSurface(blackSurface, prefersNativePlaybackControls: false)
        coordinator.activate(blackSurfacePlayer)
        blackSurfacePlayer.setPlaybackIntent(true)
        blackSurfaceEngine.onFirstFrame?(12)
        defer { blackSurfacePlayer.stop() }
        blackSurfacePlayer.play()
        blackSurfaceEngine.snapshotTime = 20
        try await Task.sleep(nanoseconds: 280_000_000)
        XCTAssertGreaterThanOrEqual(blackSurfaceEngine.recoverSurfaceCallCount, 1)
        blackSurfacePlayer.stop()

        // Negative: audio-only resume with unhealthy video surface must not enter surface recovery.
        let audioOnlyEngine = PlayerLifecycleEngineSpy(isPlaying: true)
        audioOnlyEngine.isCurrentVideoSurfaceHealthyForDisplay = false
        let audioOnlyPlayer = PlayerStateViewModel(
            videoURL: nil, audioURL: URL(string: "https://example.com/audio.m4s"),
            title: "听视频恢复守卫测试", referer: "https://www.bilibili.com", playbackContentMode: .audioOnly,
            engine: audioOnlyEngine)
        let audioSurface = VideoSurfaceContainerView()
        audioOnlyPlayer.attachSurface(audioSurface, prefersNativePlaybackControls: false)
        coordinator.activate(audioOnlyPlayer)
        audioOnlyPlayer.setPlaybackIntent(true)
        audioOnlyEngine.onFirstFrame?(12)
        defer { audioOnlyPlayer.stop() }
        audioOnlyPlayer.recoverPlaybackAfterAppResume()
        XCTAssertFalse(audioOnlyPlayer.isAwaitingAppBackgroundSurfaceRecovery)
        XCTAssertEqual(audioOnlyEngine.recoverSurfaceCallCount, 0)
    }
    @MainActor func testStandbyPrewarmAsyncFailureAndStalePrepareCompletionNeverLeakOrPromote() async throws {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        defer { coordinator.stopActivePlayback() }

        // 1. Async .failed AFTER engine.prepare returns revokes readiness, suppresses callbacks, and blocks promotion.
        let engine = PlayerLifecycleEngineSpy(isPlaying: false)
        engine.hasMedia = false
        let player = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/standby-async-fail.m4s"), audioURL: nil,
            title: "Standby 异步失败测试", referer: "https://www.bilibili.com", engine: engine)
        defer { player.stop() }
        var failureCallbackCount = 0
        var failureWithReasonCallbackCount = 0
        player.onPlaybackFailure = { _ in failureCallbackCount += 1 }
        player.onPlaybackFailureWithReason = { _, _ in failureWithReasonCallbackCount += 1 }

        player.prepareForStandbyPrewarm()
        for _ in 0..<100 where !player.isStandbyReady { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(player.isStandbyPrewarm)
        XCTAssertTrue(player.isStandbyReady)
        XCTAssertFalse(player.didFailStandbyPrewarm)

        engine.onPlaybackStateChange?(.failed("HTTP 403"))
        XCTAssertTrue(player.didFailStandbyPrewarm)
        XCTAssertTrue(player.isStandbyPrewarmFailed)
        XCTAssertFalse(player.isStandbyReady)
        XCTAssertEqual(failureCallbackCount, 0)
        XCTAssertEqual(failureWithReasonCallbackCount, 0)

        // Late engine .ready must not clear failure or restore readiness.
        engine.onPlaybackStateChange?(.ready)
        XCTAssertTrue(player.didFailStandbyPrewarm)
        XCTAssertFalse(player.isStandbyReady)
        XCTAssertNotNil(player.errorMessage)

        // Failed standby player must refuse promotion.
        player.promoteFromStandbyPrewarm(shouldAutoplay: true, playbackRate: .x10)
        XCTAssertEqual(engine.playCallCount, 0)
        XCTAssertFalse(player.isStandbyReady)

        // 2. Late prepare completion arriving AFTER async .failed must not overwrite failure.
        let slowEngine = PlayerLifecycleEngineSpy(isPlaying: false)
        slowEngine.hasMedia = false
        slowEngine.holdsPrepare = true
        let slowPlayer = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/standby-stale-complete.m4s"), audioURL: nil,
            title: "Standby 晚到完成防覆盖测试", referer: "https://www.bilibili.com", engine: slowEngine)
        defer {
            slowEngine.holdsPrepare = false
            slowPlayer.stop()
        }
        slowPlayer.prepareForStandbyPrewarm()
        for _ in 0..<100 where slowEngine.prepareCallCount == 0 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(slowEngine.prepareCallCount, 1)
        slowEngine.onPlaybackStateChange?(.failed("timeout"))
        XCTAssertTrue(slowPlayer.didFailStandbyPrewarm)
        XCTAssertFalse(slowPlayer.isStandbyReady)
        slowEngine.holdsPrepare = false
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertTrue(slowPlayer.didFailStandbyPrewarm)
        XCTAssertFalse(slowPlayer.isStandbyReady)
    }
    @MainActor func testStandbyPromotionWithAttachedSurfaceUnmutesCleanlyAndDoesNotLeakUnlockedSpeedBoost()
        async throws
    {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        defer { coordinator.stopActivePlayback() }

        let engine = PlayerLifecycleEngineSpy(isPlaying: false)
        engine.hasMedia = false
        let player = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/standby-unmute.m4s"), audioURL: nil,
            title: "Standby 接管解静音测试", referer: "https://www.bilibili.com", engine: engine)
        let surface = VideoSurfaceContainerView()
        defer { player.stop() }
        player.prepareForStandbyPrewarm()
        for _ in 0..<100 where !player.isStandbyReady { try await Task.sleep(for: .milliseconds(5)) }
        player.attachSurface(surface, prefersNativePlaybackControls: false)
        // Early first frame during standby must stay audio-suppressed until promotion.
        engine.onFirstFrame?(0)
        XCTAssertEqual(engine.temporaryAudioSuppressionValues, [true])
        XCTAssertFalse(player.hasPresentedPlayback)

        player.promoteFromStandbyPrewarm(shouldAutoplay: true, playbackRate: .x15)
        XCTAssertEqual(engine.temporaryAudioSuppressionValues.last, false)
        XCTAssertTrue(player.hasPresentedPlayback)
        XCTAssertGreaterThanOrEqual(engine.playCallCount, 1)
        XCTAssertEqual(player.playbackRate, .x15)

        // Unlocked temporary speed boost must not leak into cross-video carry-over rate.
        XCTAssertTrue(player.speedBoostModel.beginIfNeeded(playerViewModel: player, isSurfacePlaying: true) {})
        XCTAssertEqual(player.speedBoostModel.phase, .boosting)
        XCTAssertEqual(player.playbackRate, .x20)
        XCTAssertEqual(player.playbackRateForCrossVideoCarryOver, .x15)
    }
    @MainActor func testBackgroundRealStallAndDeadBridgeRecoverTransportWithoutTouchingLocalVideoSurface()
        async throws
    {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        defer { coordinator.stopActivePlayback() }

        // 1. Real stall in background with suspended video surface must recover transport without touching local surface.
        let engine = PlayerLifecycleEngineSpy(isPlaying: true)
        engine.snapshotTime = 12
        engine.isCurrentVideoSurfaceHealthyForDisplay = false
        let player = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/bg-real-stall.m4s"), audioURL: nil,
            title: "后台真实卡顿仅恢复传输测试", referer: "https://www.bilibili.com", engine: engine)
        player.debugPlaybackRecoveryWatchdogDelayOverride = 120_000_000
        let surface = VideoSurfaceContainerView()
        player.attachSurface(surface, prefersNativePlaybackControls: false)
        player.debugCancelSurfaceLayoutStabilization()
        coordinator.activate(player)
        player.setBackgroundPlaybackEnabled(true)
        player.setAutomaticPictureInPictureFromInlineAllowed(false)
        player.setPlaybackRate(.x15)
        player.setPlaybackIntent(true)
        engine.onFirstFrame?(12)
        defer { player.stop() }

        XCTAssertFalse(player.pauseForAppBackground())
        XCTAssertTrue(engine.isVideoSurfaceSuspendedForBackgroundPlayback)
        XCTAssertFalse(player.expectsForegroundLocalVideoDisplay)

        let playBefore = engine.playCallCount
        let refreshBefore = engine.refreshSurfaceLayoutCallCount
        let ratesBefore = engine.appliedPlaybackRates.count
        player.isBuffering = true
        engine.onPlaybackStateChange?(.buffering)
        try await waitForSeekDeadlineCondition { engine.playCallCount > playBefore }
        XCTAssertGreaterThan(engine.playCallCount, playBefore)
        XCTAssertGreaterThan(engine.appliedPlaybackRates.count, ratesBefore)
        XCTAssertEqual(engine.appliedPlaybackRates.last, 1.5)
        XCTAssertEqual(engine.recoverSurfaceCallCount, 0)
        XCTAssertEqual(engine.refreshSurfaceLayoutCallCount, refreshBefore)
        XCTAssertTrue(engine.isVideoSurfaceSuspendedForBackgroundPlayback)
        XCTAssertNil(player.errorMessage)
        player.stop()

        // 2. Dead bridge in background (needsMediaRecovery = true) must rebuild media while keeping video surface suspended.
        let deadEngine = PlayerLifecycleEngineSpy(isPlaying: true)
        deadEngine.snapshotTime = 24
        deadEngine.isCurrentVideoSurfaceHealthyForDisplay = false
        let deadPlayer = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/bg-dead-bridge.m4s"), audioURL: nil,
            title: "后台死桥重建保暂停表面测试", referer: "https://www.bilibili.com", engine: deadEngine)
        deadPlayer.debugPlaybackRecoveryWatchdogDelayOverride = 120_000_000
        let deadSurface = VideoSurfaceContainerView()
        deadPlayer.attachSurface(deadSurface, prefersNativePlaybackControls: false)
        deadPlayer.debugCancelSurfaceLayoutStabilization()
        coordinator.activate(deadPlayer)
        deadPlayer.setBackgroundPlaybackEnabled(true)
        deadPlayer.setAutomaticPictureInPictureFromInlineAllowed(false)
        deadPlayer.setPlaybackIntent(true)
        deadEngine.onFirstFrame?(24)
        defer { deadPlayer.stop() }

        XCTAssertFalse(deadPlayer.pauseForAppBackground())
        XCTAssertTrue(deadEngine.isVideoSurfaceSuspendedForBackgroundPlayback)

        let deadPlayBefore = deadEngine.playCallCount
        let deadRefreshBefore = deadEngine.refreshSurfaceLayoutCallCount
        let deadSuspendBefore = deadEngine.suspendVideoSurfaceCallCount
        deadEngine.needsMediaRecovery = true
        deadPlayer.isBuffering = true
        deadEngine.onPlaybackStateChange?(.buffering)
        try await waitForSeekDeadlineCondition {
            deadEngine.prepareCallCount >= 1 && deadEngine.playCallCount > deadPlayBefore
        }
        XCTAssertGreaterThanOrEqual(deadEngine.prepareCallCount, 1)
        XCTAssertGreaterThan(deadEngine.playCallCount, deadPlayBefore)
        XCTAssertTrue(deadEngine.isVideoSurfaceSuspendedForBackgroundPlayback)
        XCTAssertGreaterThan(deadEngine.suspendVideoSurfaceCallCount, deadSuspendBefore)
        XCTAssertEqual(deadEngine.recoverSurfaceCallCount, 0)
        XCTAssertEqual(deadEngine.refreshSurfaceLayoutCallCount, deadRefreshBefore)
        XCTAssertNil(deadPlayer.errorMessage)
    }
    @MainActor func testForegroundLocalVideoRecoveryStillRebindsSurfaceForStallAndUnhealthySurface()
        async throws
    {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        defer { coordinator.stopActivePlayback() }

        // 1. Foreground real stall recovers both local video surface and transport.
        let stallEngine = PlayerLifecycleEngineSpy(isPlaying: true)
        stallEngine.snapshotTime = 12
        stallEngine.isCurrentVideoSurfaceHealthyForDisplay = true
        let stallPlayer = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/fg-real-stall.m4s"), audioURL: nil,
            title: "前台卡顿恢复表面测试", referer: "https://www.bilibili.com", engine: stallEngine)
        stallPlayer.debugPlaybackRecoveryWatchdogDelayOverride = 120_000_000
        let stallSurface = VideoSurfaceContainerView()
        stallPlayer.attachSurface(stallSurface, prefersNativePlaybackControls: false)
        stallPlayer.debugCancelSurfaceLayoutStabilization()
        coordinator.activate(stallPlayer)
        stallPlayer.setPlaybackIntent(true)
        stallEngine.onFirstFrame?(12)
        defer { stallPlayer.stop() }

        let stallPlayBefore = stallEngine.playCallCount
        let stallRefreshBefore = stallEngine.refreshSurfaceLayoutCallCount
        stallPlayer.isBuffering = true
        stallEngine.onPlaybackStateChange?(.buffering)
        try await waitForSeekDeadlineCondition { stallEngine.recoverSurfaceCallCount >= 1 }
        XCTAssertGreaterThanOrEqual(stallEngine.recoverSurfaceCallCount, 1)
        XCTAssertGreaterThan(stallEngine.refreshSurfaceLayoutCallCount, stallRefreshBefore)
        XCTAssertGreaterThan(stallEngine.playCallCount, stallPlayBefore)
        stallPlayer.stop()

        // 2. Foreground unhealthy surface (advancing audio + black screen) still triggers local surface recovery.
        let blackEngine = PlayerLifecycleEngineSpy(isPlaying: true)
        blackEngine.snapshotTime = 12
        blackEngine.isCurrentVideoSurfaceHealthyForDisplay = false
        let blackPlayer = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/fg-unhealthy-surface.m4s"), audioURL: nil,
            title: "前台黑屏表面恢复测试", referer: "https://www.bilibili.com", engine: blackEngine)
        blackPlayer.debugPlaybackRecoveryWatchdogDelayOverride = 120_000_000
        let blackSurface = VideoSurfaceContainerView()
        blackPlayer.attachSurface(blackSurface, prefersNativePlaybackControls: false)
        blackPlayer.debugCancelSurfaceLayoutStabilization()
        coordinator.activate(blackPlayer)
        blackPlayer.setPlaybackIntent(true)
        blackEngine.onFirstFrame?(12)
        defer { blackPlayer.stop() }

        let blackRefreshBefore = blackEngine.refreshSurfaceLayoutCallCount
        blackPlayer.play()
        blackEngine.snapshotTime = 22
        try await waitForSeekDeadlineCondition { blackEngine.recoverSurfaceCallCount >= 1 }
        XCTAssertGreaterThanOrEqual(blackEngine.recoverSurfaceCallCount, 1)
        XCTAssertGreaterThan(blackEngine.refreshSurfaceLayoutCallCount, blackRefreshBefore)
    }
    @MainActor func testHealthyNonLocalStartupAudioAdvancingDoesNotRestartOrTouchLocalSurface()
        async throws
    {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        defer { coordinator.stopActivePlayback() }

        // 1. Healthy advancing audio-only startup must not restart or recover local video surface.
        let audioEngine = PlayerLifecycleEngineSpy(isPlaying: false)
        audioEngine.snapshotTime = 0
        let audioPlayer = PlayerStateViewModel(
            videoURL: nil, audioURL: URL(string: "https://example.com/audio-healthy-startup.m4s"),
            title: "听视频健康起播不重启测试", referer: "https://www.bilibili.com", playbackContentMode: .audioOnly,
            engine: audioEngine)
        audioPlayer.debugPlaybackRecoveryWatchdogDelayOverride = 120_000_000
        let audioSurface = VideoSurfaceContainerView()
        audioPlayer.attachSurface(audioSurface, prefersNativePlaybackControls: false)
        audioPlayer.debugCancelSurfaceLayoutStabilization()
        coordinator.activate(audioPlayer)
        audioPlayer.setPlaybackIntent(true)
        defer { audioPlayer.stop() }

        audioPlayer.play()
        let audioPlayAfterStart = audioEngine.playCallCount
        let audioRefreshAfterStart = audioEngine.refreshSurfaceLayoutCallCount
        audioEngine.snapshotTime = 5
        try await Task.sleep(nanoseconds: 320_000_000)
        XCTAssertEqual(audioEngine.playCallCount, audioPlayAfterStart)
        XCTAssertEqual(audioEngine.recoverSurfaceCallCount, 0)
        XCTAssertEqual(audioEngine.refreshSurfaceLayoutCallCount, audioRefreshAfterStart)
        XCTAssertEqual(audioEngine.prepareCallCount, 0)
        XCTAssertNil(audioPlayer.errorMessage)
        audioPlayer.stop()

        // 2. Healthy advancing background video startup (surface suspended before first frame) must not restart.
        let bgEngine = PlayerLifecycleEngineSpy(isPlaying: false)
        bgEngine.snapshotTime = 0
        let bgPlayer = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/bg-healthy-startup.m4s"), audioURL: nil,
            title: "后台健康音频推进不重启测试", referer: "https://www.bilibili.com", engine: bgEngine)
        bgPlayer.debugPlaybackRecoveryWatchdogDelayOverride = 120_000_000
        let bgSurface = VideoSurfaceContainerView()
        bgPlayer.attachSurface(bgSurface, prefersNativePlaybackControls: false)
        bgPlayer.debugCancelSurfaceLayoutStabilization()
        coordinator.activate(bgPlayer)
        bgPlayer.setBackgroundPlaybackEnabled(true)
        bgPlayer.setAutomaticPictureInPictureFromInlineAllowed(false)
        bgPlayer.setPlaybackIntent(true)
        defer { bgPlayer.stop() }

        bgPlayer.play()
        XCTAssertFalse(bgPlayer.pauseForAppBackground())
        let bgPlayAfterStart = bgEngine.playCallCount
        let bgRefreshAfterStart = bgEngine.refreshSurfaceLayoutCallCount
        bgEngine.snapshotTime = 5
        try await Task.sleep(nanoseconds: 320_000_000)
        XCTAssertEqual(bgEngine.playCallCount, bgPlayAfterStart)
        XCTAssertEqual(bgEngine.recoverSurfaceCallCount, 0)
        XCTAssertEqual(bgEngine.refreshSurfaceLayoutCallCount, bgRefreshAfterStart)
        XCTAssertEqual(bgEngine.prepareCallCount, 0)
        XCTAssertTrue(bgEngine.isVideoSurfaceSuspendedForBackgroundPlayback)
        XCTAssertNil(bgPlayer.errorMessage)
    }
    @MainActor func testStuckNonLocalStartupAndDeadBridgeRecoverTransportWhilePreservingForegroundFirstFrameRecovery()
        async throws
    {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        defer { coordinator.stopActivePlayback() }

        // 1. Stuck audio-only startup (!hasPresentedPlayback, snapshotTime stuck at 0) triggers transport-only recovery.
        let audioEngine = PlayerLifecycleEngineSpy(isPlaying: false)
        audioEngine.snapshotTime = 0
        let audioPlayer = PlayerStateViewModel(
            videoURL: nil, audioURL: URL(string: "https://example.com/audio-stuck-startup.m4s"),
            title: "听视频不起播传输恢复测试", referer: "https://www.bilibili.com", playbackContentMode: .audioOnly,
            engine: audioEngine)
        audioPlayer.debugPlaybackRecoveryWatchdogDelayOverride = 120_000_000
        let audioSurface = VideoSurfaceContainerView()
        audioPlayer.attachSurface(audioSurface, prefersNativePlaybackControls: false)
        audioPlayer.debugCancelSurfaceLayoutStabilization()
        coordinator.activate(audioPlayer)
        audioPlayer.setPlaybackIntent(true)
        defer { audioPlayer.stop() }

        audioPlayer.play()
        let audioPlayAfterStart = audioEngine.playCallCount
        let audioRefreshAfterStart = audioEngine.refreshSurfaceLayoutCallCount
        try await waitForSeekDeadlineCondition { audioEngine.playCallCount > audioPlayAfterStart }
        XCTAssertGreaterThan(audioEngine.playCallCount, audioPlayAfterStart)
        XCTAssertEqual(audioEngine.recoverSurfaceCallCount, 0)
        XCTAssertEqual(audioEngine.refreshSurfaceLayoutCallCount, audioRefreshAfterStart)
        XCTAssertEqual(audioEngine.prepareCallCount, 0)
        XCTAssertNil(audioPlayer.errorMessage)
        audioPlayer.stop()

        // 2. Stuck background video startup (surface suspended before first frame) triggers transport-only recovery.
        let bgEngine = PlayerLifecycleEngineSpy(isPlaying: false)
        bgEngine.snapshotTime = 0
        let bgPlayer = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/bg-stuck-startup.m4s"), audioURL: nil,
            title: "后台不起播传输恢复测试", referer: "https://www.bilibili.com", engine: bgEngine)
        bgPlayer.debugPlaybackRecoveryWatchdogDelayOverride = 120_000_000
        let bgSurface = VideoSurfaceContainerView()
        bgPlayer.attachSurface(bgSurface, prefersNativePlaybackControls: false)
        bgPlayer.debugCancelSurfaceLayoutStabilization()
        coordinator.activate(bgPlayer)
        bgPlayer.setBackgroundPlaybackEnabled(true)
        bgPlayer.setAutomaticPictureInPictureFromInlineAllowed(false)
        bgPlayer.setPlaybackIntent(true)
        defer { bgPlayer.stop() }

        bgPlayer.play()
        XCTAssertFalse(bgPlayer.pauseForAppBackground())
        let bgPlayAfterStart = bgEngine.playCallCount
        let bgRefreshAfterStart = bgEngine.refreshSurfaceLayoutCallCount
        try await waitForSeekDeadlineCondition { bgEngine.playCallCount > bgPlayAfterStart }
        XCTAssertGreaterThan(bgEngine.playCallCount, bgPlayAfterStart)
        XCTAssertEqual(bgEngine.recoverSurfaceCallCount, 0)
        XCTAssertEqual(bgEngine.refreshSurfaceLayoutCallCount, bgRefreshAfterStart)
        XCTAssertEqual(bgEngine.prepareCallCount, 0)
        XCTAssertTrue(bgEngine.isVideoSurfaceSuspendedForBackgroundPlayback)
        XCTAssertNil(bgPlayer.errorMessage)
        bgPlayer.stop()

        // 3. Dead bridge before first frame in background rebuilds media while preserving suspended video surface.
        let deadBgEngine = PlayerLifecycleEngineSpy(isPlaying: false)
        deadBgEngine.snapshotTime = 0
        let deadBgPlayer = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/bg-dead-startup.m4s"), audioURL: nil,
            title: "后台起播死桥重建测试", referer: "https://www.bilibili.com", engine: deadBgEngine)
        deadBgPlayer.debugPlaybackRecoveryWatchdogDelayOverride = 120_000_000
        let deadBgSurface = VideoSurfaceContainerView()
        deadBgPlayer.attachSurface(deadBgSurface, prefersNativePlaybackControls: false)
        deadBgPlayer.debugCancelSurfaceLayoutStabilization()
        coordinator.activate(deadBgPlayer)
        deadBgPlayer.setBackgroundPlaybackEnabled(true)
        deadBgPlayer.setAutomaticPictureInPictureFromInlineAllowed(false)
        deadBgPlayer.setPlaybackIntent(true)
        defer { deadBgPlayer.stop() }

        deadBgPlayer.play()
        XCTAssertFalse(deadBgPlayer.pauseForAppBackground())
        deadBgEngine.needsMediaRecovery = true
        let deadBgPlayAfterStart = deadBgEngine.playCallCount
        let deadBgRefreshAfterStart = deadBgEngine.refreshSurfaceLayoutCallCount
        try await waitForSeekDeadlineCondition {
            deadBgEngine.prepareCallCount >= 1 && deadBgEngine.playCallCount > deadBgPlayAfterStart
        }
        XCTAssertGreaterThanOrEqual(deadBgEngine.prepareCallCount, 1)
        XCTAssertGreaterThan(deadBgEngine.playCallCount, deadBgPlayAfterStart)
        XCTAssertEqual(deadBgEngine.recoverSurfaceCallCount, 0)
        XCTAssertEqual(deadBgEngine.refreshSurfaceLayoutCallCount, deadBgRefreshAfterStart)
        XCTAssertTrue(deadBgEngine.isVideoSurfaceSuspendedForBackgroundPlayback)
        XCTAssertNil(deadBgPlayer.errorMessage)
        deadBgPlayer.stop()

        // 4. Active foreground local video first-frame recovery still triggers even if audio time advances.
        let fgEngine = PlayerLifecycleEngineSpy(isPlaying: false)
        fgEngine.snapshotTime = 0
        let fgPlayer = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/fg-first-frame-recovery.m4s"), audioURL: nil,
            title: "前台首帧恢复测试", referer: "https://www.bilibili.com", engine: fgEngine)
        fgPlayer.debugPlaybackRecoveryWatchdogDelayOverride = 120_000_000
        let fgSurface = VideoSurfaceContainerView()
        fgPlayer.attachSurface(fgSurface, prefersNativePlaybackControls: false)
        fgPlayer.debugCancelSurfaceLayoutStabilization()
        coordinator.activate(fgPlayer)
        fgPlayer.setPlaybackIntent(true)
        defer { fgPlayer.stop() }

        fgPlayer.play()
        let fgRefreshAfterStart = fgEngine.refreshSurfaceLayoutCallCount
        fgEngine.snapshotTime = 5
        try await waitForSeekDeadlineCondition { fgEngine.recoverSurfaceCallCount >= 1 }
        XCTAssertGreaterThanOrEqual(fgEngine.recoverSurfaceCallCount, 1)
        XCTAssertGreaterThan(fgEngine.refreshSurfaceLayoutCallCount, fgRefreshAfterStart)
    }
    @MainActor func testBackgroundActivationAllowsConfirmedExternalPlaybackAndRealPiPWhileRejectingOrdinaryBackgroundVideo()
        async throws
    {
        XCTAssertTrue(
            PlayerStateViewModel.allowsPlaybackInApplicationState(
                .active, playbackContentMode: .video, isPictureInPictureActive: false,
                isExternalPlaybackActive: false, continuesPlaybackInBackground: false))
        XCTAssertTrue(
            PlayerStateViewModel.allowsPlaybackInApplicationState(
                .background, playbackContentMode: .audioOnly, isPictureInPictureActive: false,
                isExternalPlaybackActive: false, continuesPlaybackInBackground: false))
        XCTAssertTrue(
            PlayerStateViewModel.allowsPlaybackInApplicationState(
                .background, playbackContentMode: .video, isPictureInPictureActive: false,
                isExternalPlaybackActive: false, continuesPlaybackInBackground: true))
        XCTAssertTrue(
            PlayerStateViewModel.allowsPlaybackInApplicationState(
                .background, playbackContentMode: .video, isPictureInPictureActive: false,
                isExternalPlaybackActive: true, continuesPlaybackInBackground: false))
        XCTAssertTrue(
            PlayerStateViewModel.allowsPlaybackInApplicationState(
                .background, playbackContentMode: .video, isPictureInPictureActive: true,
                isExternalPlaybackActive: false, continuesPlaybackInBackground: false))
        XCTAssertFalse(
            PlayerStateViewModel.allowsPlaybackInApplicationState(
                .background, playbackContentMode: .video, isPictureInPictureActive: false,
                isExternalPlaybackActive: false, continuesPlaybackInBackground: false))

        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        defer { coordinator.stopActivePlayback() }

        // 1. Confirmed external playback in .background with normal background playback OFF recovers transport.
        let airPlayEngine = PlayerLifecycleEngineSpy(isPlaying: true)
        airPlayEngine.snapshotTime = 12
        airPlayEngine.isExternalPlaybackActive = true
        let airPlayPlayer = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/bg-airplay-recovery.m4s"), audioURL: nil,
            title: "后台外播激活许可恢复测试", referer: "https://www.bilibili.com", engine: airPlayEngine)
        airPlayPlayer.debugPlaybackRecoveryWatchdogDelayOverride = 120_000_000
        let airPlaySurface = VideoSurfaceContainerView()
        airPlayPlayer.attachSurface(airPlaySurface, prefersNativePlaybackControls: false)
        airPlayPlayer.debugCancelSurfaceLayoutStabilization()
        coordinator.activate(airPlayPlayer)
        airPlayPlayer.setBackgroundPlaybackEnabled(false)
        airPlayPlayer.setPlaybackIntent(true)
        airPlayEngine.onFirstFrame?(12)
        defer { airPlayPlayer.stop() }

        airPlayPlayer.debugApplicationStateOverride = .background
        XCTAssertFalse(airPlayPlayer.pauseForAppBackground())
        XCTAssertFalse(airPlayPlayer.expectsForegroundLocalVideoDisplay)
        let airPlayBefore = airPlayEngine.playCallCount
        let airPlayRefreshBefore = airPlayEngine.refreshSurfaceLayoutCallCount
        airPlayPlayer.isBuffering = true
        airPlayEngine.onPlaybackStateChange?(.buffering)
        try await waitForSeekDeadlineCondition { airPlayEngine.playCallCount > airPlayBefore }
        XCTAssertGreaterThan(airPlayEngine.playCallCount, airPlayBefore)
        XCTAssertEqual(airPlayEngine.recoverSurfaceCallCount, 0)
        XCTAssertEqual(airPlayEngine.refreshSurfaceLayoutCallCount, airPlayRefreshBefore)
        XCTAssertNil(airPlayPlayer.errorMessage)
        airPlayPlayer.stop()

        // 2. Confirmed real engine PiP in .background with normal background playback OFF recovers transport.
        let pipEngine = PlayerLifecycleEngineSpy(isPlaying: true)
        pipEngine.snapshotTime = 12
        pipEngine.supportsPictureInPicture = true
        pipEngine.isPictureInPictureActive = true
        let pipPlayer = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/bg-pip-recovery.m4s"), audioURL: nil,
            title: "后台真实 PiP 激活许可恢复测试", referer: "https://www.bilibili.com", engine: pipEngine)
        pipPlayer.debugPlaybackRecoveryWatchdogDelayOverride = 120_000_000
        let pipSurface = VideoSurfaceContainerView()
        pipPlayer.attachSurface(pipSurface, prefersNativePlaybackControls: false)
        pipPlayer.debugCancelSurfaceLayoutStabilization()
        coordinator.activate(pipPlayer)
        pipPlayer.setBackgroundPlaybackEnabled(false)
        pipPlayer.setPlaybackIntent(true)
        pipEngine.onFirstFrame?(12)
        defer { pipPlayer.stop() }

        pipPlayer.debugApplicationStateOverride = .background
        XCTAssertFalse(pipPlayer.expectsForegroundLocalVideoDisplay)
        let pipPlayBefore = pipEngine.playCallCount
        let pipRefreshBefore = pipEngine.refreshSurfaceLayoutCallCount
        let pipInvalidateBefore = pipEngine.invalidatePictureInPicturePlaybackStateCallCount
        pipPlayer.isBuffering = true
        pipEngine.onPlaybackStateChange?(.buffering)
        try await waitForSeekDeadlineCondition { pipEngine.playCallCount > pipPlayBefore }
        XCTAssertGreaterThan(pipEngine.playCallCount, pipPlayBefore)
        XCTAssertGreaterThan(pipEngine.invalidatePictureInPicturePlaybackStateCallCount, pipInvalidateBefore)
        XCTAssertEqual(pipEngine.recoverSurfaceCallCount, 0)
        XCTAssertEqual(pipEngine.refreshSurfaceLayoutCallCount, pipRefreshBefore)
        XCTAssertNil(pipPlayer.errorMessage)
        pipPlayer.stop()

        // 3. Ordinary background video (normal background playback OFF, no PiP/external) must reject activation.
        let ordinaryEngine = PlayerLifecycleEngineSpy(isPlaying: true)
        ordinaryEngine.snapshotTime = 12
        let ordinaryPlayer = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/bg-ordinary-reject.m4s"), audioURL: nil,
            title: "普通后台视频拒绝激活测试", referer: "https://www.bilibili.com", engine: ordinaryEngine)
        ordinaryPlayer.debugPlaybackRecoveryWatchdogDelayOverride = 120_000_000
        let ordinarySurface = VideoSurfaceContainerView()
        ordinaryPlayer.attachSurface(ordinarySurface, prefersNativePlaybackControls: false)
        ordinaryPlayer.debugCancelSurfaceLayoutStabilization()
        coordinator.activate(ordinaryPlayer)
        ordinaryPlayer.setBackgroundPlaybackEnabled(false)
        ordinaryPlayer.setPlaybackIntent(true)
        ordinaryEngine.onFirstFrame?(12)
        defer { ordinaryPlayer.stop() }

        ordinaryPlayer.debugApplicationStateOverride = .background
        XCTAssertFalse(ordinaryPlayer.expectsForegroundLocalVideoDisplay)
        let ordinaryPlayBefore = ordinaryEngine.playCallCount
        let ordinaryRefreshBefore = ordinaryEngine.refreshSurfaceLayoutCallCount
        ordinaryPlayer.isBuffering = true
        ordinaryEngine.onPlaybackStateChange?(.buffering)
        try await Task.sleep(nanoseconds: 260_000_000)
        XCTAssertEqual(ordinaryEngine.playCallCount, ordinaryPlayBefore)
        XCTAssertEqual(ordinaryEngine.recoverSurfaceCallCount, 0)
        XCTAssertEqual(ordinaryEngine.refreshSurfaceLayoutCallCount, ordinaryRefreshBefore)
        XCTAssertEqual(ordinaryEngine.prepareCallCount, 0)
    }
    @MainActor func testAVPlayerBridgeEnginePreservesBackgroundSuspensionAcrossPrepareAndClearsOnStop() async throws {
        let engine = AVPlayerHLSBridgeEngine()
        let surface = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        defer { engine.stop() }

        engine.attachSurface(surface)
        let layer = try XCTUnwrap(surface.layer.sublayers?.compactMap { $0 as? AVPlayerLayer }.first)
        XCTAssertNotNil(layer.player)
        XCTAssertFalse(engine.isVideoSurfaceSuspendedForBackgroundPlayback)

        engine.suspendVideoSurfaceForBackgroundPlayback()
        XCTAssertTrue(engine.isVideoSurfaceSuspendedForBackgroundPlayback)
        XCTAssertNil(layer.player)

        var observedPreparingWhileSuspended = false
        engine.onPlaybackStateChange = { [weak engine, weak layer] state in
            guard state == .preparing, let engine, let layer else { return }
            observedPreparingWhileSuspended = true
            XCTAssertTrue(engine.isVideoSurfaceSuspendedForBackgroundPlayback)
            XCTAssertNil(layer.player)
        }

        let failingSource = PlayerStreamSource(
            metricsID: "r2a-suspended-failing", videoURL: nil, audioURL: nil, videoStream: nil, audioStream: nil,
            alternateVideoRenditions: [], referer: "https://www.bilibili.com", httpHeaders: [:],
            title: "Suspended Prepare Failure", durationHint: 120, isLiveStream: false, isLiveHLS: false,
            liveHLSFormat: nil, resumeTime: 0, dynamicRange: .hdr10, cdnPreference: .automatic,
            playbackContentMode: .video)
        do {
            try await engine.prepare(source: failingSource)
            XCTFail("Expected prepare(source:) with nil videoURL to throw")
        } catch {
            // Expected failure path.
        }
        engine.onPlaybackStateChange = nil
        XCTAssertTrue(observedPreparingWhileSuspended)
        XCTAssertTrue(engine.isVideoSurfaceSuspendedForBackgroundPlayback)
        XCTAssertNil(layer.player)
        XCTAssertFalse(engine.debugHasAttachedVideoOutput)
        XCTAssertFalse(engine.debugHasFirstFrameWatchdogTask)

        let directHDRSource = PlayerStreamSource(
            metricsID: "r2a-suspended-hdr", videoURL: URL(fileURLWithPath: "/dev/null"), audioURL: nil,
            videoStream: nil, audioStream: nil, alternateVideoRenditions: [], referer: "https://www.bilibili.com",
            httpHeaders: [:], title: "Suspended Prepare HDR", durationHint: 120, isLiveStream: false,
            isLiveHLS: false, liveHLSFormat: nil, resumeTime: 0, dynamicRange: .hdr10, cdnPreference: .automatic,
            playbackContentMode: .video)
        try await engine.prepare(source: directHDRSource)
        XCTAssertTrue(engine.isVideoSurfaceSuspendedForBackgroundPlayback)
        XCTAssertNil(layer.player)
        XCTAssertFalse(engine.debugHasAttachedVideoOutput)
        engine.play()
        XCTAssertFalse(engine.debugHasFirstFrameWatchdogTask)

        // Foreground restore cleanly rebinds local layer, attaches videoOutput, and re-arms HDR watchdog.
        engine.restoreVideoSurfaceAfterBackgroundPlayback()
        XCTAssertFalse(engine.isVideoSurfaceSuspendedForBackgroundPlayback)
        XCTAssertEqual(layer.player.map { ObjectIdentifier($0) }, engine.debugPlayerIdentity)
        XCTAssertTrue(engine.debugHasAttachedVideoOutput)
        XCTAssertTrue(engine.debugHasFirstFrameWatchdogTask)

        // Suspending again detaches layer & cancels HDR watchdog; stop() clears suspension for a new lifecycle.
        engine.suspendVideoSurfaceForBackgroundPlayback()
        XCTAssertTrue(engine.isVideoSurfaceSuspendedForBackgroundPlayback)
        XCTAssertNil(layer.player)
        XCTAssertFalse(engine.debugHasFirstFrameWatchdogTask)
        engine.stop()
        XCTAssertFalse(engine.isVideoSurfaceSuspendedForBackgroundPlayback)

        // New lifecycle after stop() starts unsuspended and preserves suspension on AVPlayerViewController too.
        let controller = AVPlayerViewController()
        engine.attachNativePlaybackController(controller)
        defer { engine.detachNativePlaybackController(controller) }
        XCTAssertFalse(engine.isVideoSurfaceSuspendedForBackgroundPlayback)
        XCTAssertEqual(controller.player.map { ObjectIdentifier($0) }, engine.debugPlayerIdentity)

        engine.suspendVideoSurfaceForBackgroundPlayback()
        XCTAssertTrue(engine.isVideoSurfaceSuspendedForBackgroundPlayback)
        XCTAssertNil(controller.player)

        engine.attachNativePlaybackController(controller)
        XCTAssertTrue(engine.isVideoSurfaceSuspendedForBackgroundPlayback)
        XCTAssertNil(controller.player)

        try await engine.prepare(source: directHDRSource)
        XCTAssertTrue(engine.isVideoSurfaceSuspendedForBackgroundPlayback)
        XCTAssertNil(controller.player)
        XCTAssertFalse(engine.debugHasAttachedVideoOutput)

        engine.restoreVideoSurfaceAfterBackgroundPlayback()
        XCTAssertFalse(engine.isVideoSurfaceSuspendedForBackgroundPlayback)
        XCTAssertEqual(controller.player.map { ObjectIdentifier($0) }, engine.debugPlayerIdentity)
        XCTAssertTrue(engine.debugHasAttachedVideoOutput)
    }
    @MainActor func testAVPlayerBridgeEnginePreservesCurrentItemDuringActiveSessionRecovery() async throws {
        let engine = AVPlayerHLSBridgeEngine()
        defer { engine.stop() }

        let initialSource = PlayerStreamSource(
            metricsID: "r3-2-initial", videoURL: URL(fileURLWithPath: "/dev/null"), audioURL: nil,
            videoStream: nil, audioStream: nil, alternateVideoRenditions: [],
            referer: "https://www.bilibili.com", httpHeaders: [:], title: "Active Session Initial",
            durationHint: 120, isLiveStream: false, isLiveHLS: false, liveHLSFormat: nil, resumeTime: 0,
            dynamicRange: .sdr, cdnPreference: .automatic, playbackContentMode: .video)
        try await engine.prepare(source: initialSource)

        let avPlayer = try XCTUnwrap(engine.danmakuSyncPlayer)
        let initialPlayerIdentity = try XCTUnwrap(engine.debugPlayerIdentity)
        let initialItemIdentity = try XCTUnwrap(engine.debugPlayerItemIdentity)
        XCTAssertTrue(engine.hasMedia)

        engine.debugIsExternalPlaybackActiveOverride = true
        XCTAssertTrue(engine.isExternalPlaybackActive)

        final class CurrentItemTransitionRecorder: @unchecked Sendable {
            private(set) var identities: [ObjectIdentifier?] = []
            func record(_ item: AVPlayerItem?) {
                identities.append(item.map { ObjectIdentifier($0) })
            }
        }
        let recorder = CurrentItemTransitionRecorder()
        let currentItemObserver = avPlayer.observe(\.currentItem, options: [.new]) { player, _ in
            recorder.record(player.currentItem)
        }
        defer { currentItemObserver.invalidate() }

        let failingSource = PlayerStreamSource(
            metricsID: "r3-2-failing", videoURL: nil, audioURL: nil, videoStream: nil, audioStream: nil,
            alternateVideoRenditions: [], referer: "https://www.bilibili.com", httpHeaders: [:],
            title: "Active Session Failing Recovery", durationHint: 120, isLiveStream: false, isLiveHLS: false,
            liveHLSFormat: nil, resumeTime: 0, dynamicRange: .sdr, cdnPreference: .automatic,
            playbackContentMode: .video)
        do {
            try await engine.preparePreservingCurrentItemUntilReplacement(source: failingSource)
            XCTFail("Expected preparePreservingCurrentItemUntilReplacement with nil videoURL to throw")
        } catch {
            // Expected failure path.
        }
        XCTAssertEqual(engine.debugPlayerIdentity, initialPlayerIdentity)
        XCTAssertEqual(engine.debugPlayerItemIdentity, initialItemIdentity)
        XCTAssertTrue(engine.hasMedia)
        XCTAssertTrue(recorder.identities.isEmpty)

        let replacementSource = PlayerStreamSource(
            metricsID: "r3-2-replacement", videoURL: URL(fileURLWithPath: "/dev/null"), audioURL: nil,
            videoStream: nil, audioStream: nil, alternateVideoRenditions: [],
            referer: "https://www.bilibili.com", httpHeaders: [:], title: "Active Session Replacement",
            durationHint: 120, isLiveStream: false, isLiveHLS: false, liveHLSFormat: nil, resumeTime: 0,
            dynamicRange: .sdr, cdnPreference: .automatic, playbackContentMode: .video)
        try await engine.preparePreservingCurrentItemUntilReplacement(source: replacementSource)

        let replacementItemIdentity = try XCTUnwrap(engine.debugPlayerItemIdentity)
        XCTAssertEqual(engine.debugPlayerIdentity, initialPlayerIdentity)
        XCTAssertNotEqual(replacementItemIdentity, initialItemIdentity)
        XCTAssertTrue(engine.hasMedia)
        XCTAssertEqual(recorder.identities, [replacementItemIdentity])
        XCTAssertFalse(recorder.identities.contains(nil))
    }
    @MainActor func testImmediateLiveStartupReleasesSuppressionWhenAirPlayTakesOverBeforeSurfaceAttach() throws {
        try XCTSkipIf(DLNACastSessionManager.shared.isAirPlayRouteActive, "Start with a local playback route")
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        let engine = PlayerLifecycleEngineSpy(isPlaying: false)
        engine.hasMedia = false
        let player = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/live.m3u8"), audioURL: nil,
            title: "Live startup", referer: "https://live.bilibili.com", isLiveStream: true,
            isLiveHLS: true, engine: engine)
        defer { player.stop() }
        player.debugApplicationStateOverride = .active
        player.setMuted(true)

        player.prepareForImmediateLiveStartup()
        XCTAssertEqual(engine.temporaryAudioSuppressionValues.last, true)
        XCTAssertFalse(player.hasPresentedPlayback)
        engine.isExternalPlaybackActive = true
        engine.onExternalPlaybackActiveChange?(true)
        XCTAssertEqual(engine.temporaryAudioSuppressionValues.last, false)
        XCTAssertTrue(engine.isMuted)
    }
    @MainActor func testStartupFirstFrameAudioSuppressionSkipsAndReleasesForValidNonLocalPlaybackWhilePreservingMuteAndStandby()
        async throws
    {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        defer { coordinator.stopActivePlayback() }

        // (a) Audio-only startup must not suppress audio while playback time advances without a local video first frame.
        let audioOnlyEngine = PlayerLifecycleEngineSpy(isPlaying: false)
        audioOnlyEngine.snapshotTime = 0
        let audioOnlyPlayer = PlayerStateViewModel(
            videoURL: nil, audioURL: URL(string: "https://example.com/startup-audio-only.m4s"),
            title: "纯音频首帧不静音测试", referer: "https://www.bilibili.com",
            playbackContentMode: .audioOnly, engine: audioOnlyEngine)
        audioOnlyPlayer.debugApplicationStateOverride = .active
        let audioOnlySurface = VideoSurfaceContainerView()
        audioOnlyPlayer.attachSurface(audioOnlySurface, prefersNativePlaybackControls: false)
        audioOnlyPlayer.debugCancelSurfaceLayoutStabilization()
        coordinator.activate(audioOnlyPlayer)
        defer { audioOnlyPlayer.stop() }

        audioOnlyPlayer.play()
        XCTAssertGreaterThanOrEqual(audioOnlyEngine.playCallCount, 1)
        XCTAssertFalse(audioOnlyPlayer.hasPresentedPlayback)
        XCTAssertNotEqual(audioOnlyEngine.temporaryAudioSuppressionValues.last, true)
        XCTAssertFalse(audioOnlyEngine.temporaryAudioSuppressionValues.contains(true))
        audioOnlyEngine.snapshotTime = 5
        audioOnlyEngine.onPlaybackStateChange?(.playing)
        XCTAssertNotEqual(audioOnlyEngine.temporaryAudioSuppressionValues.last, true)
        audioOnlyPlayer.stop()

        // (b) Foreground start arms startup suppression; locking screen with background playback enabled BEFORE first frame releases it.
        let bgLockEngine = PlayerLifecycleEngineSpy(isPlaying: false)
        bgLockEngine.snapshotTime = 0
        let bgLockPlayer = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/startup-bg-lock.m4s"), audioURL: nil,
            title: "前台起播锁屏解除首帧静音测试", referer: "https://www.bilibili.com", engine: bgLockEngine)
        bgLockPlayer.debugApplicationStateOverride = .active
        let bgLockSurface = VideoSurfaceContainerView()
        bgLockPlayer.attachSurface(bgLockSurface, prefersNativePlaybackControls: false)
        bgLockPlayer.debugCancelSurfaceLayoutStabilization()
        coordinator.activate(bgLockPlayer)
        bgLockPlayer.setBackgroundPlaybackEnabled(true)
        bgLockPlayer.setAutomaticPictureInPictureFromInlineAllowed(false)
        defer { bgLockPlayer.stop() }

        bgLockPlayer.play()
        XCTAssertTrue(bgLockPlayer.expectsForegroundLocalVideoDisplay)
        XCTAssertFalse(bgLockPlayer.hasPresentedPlayback)
        XCTAssertEqual(bgLockEngine.temporaryAudioSuppressionValues.last, true)

        bgLockPlayer.debugApplicationStateOverride = .background
        XCTAssertFalse(bgLockPlayer.pauseForAppBackground())
        XCTAssertEqual(bgLockEngine.temporaryAudioSuppressionValues.last, false)
        bgLockEngine.snapshotTime = 6
        bgLockEngine.onPlaybackStateChange?(.playing)
        XCTAssertFalse(bgLockPlayer.hasPresentedPlayback)
        XCTAssertEqual(bgLockEngine.temporaryAudioSuppressionValues.last, false)
        bgLockPlayer.stop()

        // (c) Explicit user mute remains muted even when startup suppression is released by valid non-local playback.
        let mutedEngine = PlayerLifecycleEngineSpy(isPlaying: false)
        mutedEngine.snapshotTime = 0
        let mutedPlayer = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/startup-muted-release.m4s"), audioURL: nil,
            title: "用户静音保留测试", referer: "https://www.bilibili.com", engine: mutedEngine)
        mutedPlayer.debugApplicationStateOverride = .active
        let mutedSurface = VideoSurfaceContainerView()
        mutedPlayer.attachSurface(mutedSurface, prefersNativePlaybackControls: false)
        mutedPlayer.debugCancelSurfaceLayoutStabilization()
        coordinator.activate(mutedPlayer)
        mutedPlayer.setMuted(true)
        defer { mutedPlayer.stop() }

        mutedPlayer.play()
        XCTAssertEqual(mutedEngine.temporaryAudioSuppressionValues.last, true)
        XCTAssertTrue(mutedPlayer.isMuted)
        XCTAssertTrue(mutedEngine.isMuted)

        mutedEngine.isExternalPlaybackActive = true
        mutedEngine.onExternalPlaybackActiveChange?(true)
        XCTAssertEqual(mutedEngine.temporaryAudioSuppressionValues.last, false)
        XCTAssertTrue(mutedPlayer.isMuted)
        XCTAssertTrue(mutedEngine.isMuted)
        mutedPlayer.stop()

        // (d) Standby prewarm stays audio-suppressed and is not unmuted by non-local playback checks.
        let standbyEngine = PlayerLifecycleEngineSpy(isPlaying: false)
        standbyEngine.hasMedia = false
        let standbyPlayer = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/startup-standby-muted.m4s"), audioURL: nil,
            title: "Standby 保静音测试", referer: "https://www.bilibili.com", engine: standbyEngine)
        defer { standbyPlayer.stop() }

        standbyPlayer.prepareForStandbyPrewarm()
        for _ in 0..<100 where !standbyPlayer.isStandbyReady { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(standbyPlayer.isStandbyPrewarm)
        XCTAssertTrue(standbyPlayer.isStandbyReady)
        standbyEngine.isExternalPlaybackActive = true
        standbyEngine.onExternalPlaybackActiveChange?(true)
        standbyEngine.isPictureInPictureActive = true
        standbyEngine.onPlaybackStateChange?(.playing)
        XCTAssertEqual(standbyEngine.temporaryAudioSuppressionValues, [true])
        standbyPlayer.stop()

        // (e) Ordinary background video (background playback OFF, no PiP/AirPlay) is still paused and not opened up.
        let ordinaryBgEngine = PlayerLifecycleEngineSpy(isPlaying: false)
        ordinaryBgEngine.snapshotTime = 0
        let ordinaryBgPlayer = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/startup-ordinary-bg.m4s"), audioURL: nil,
            title: "普通后台视频不放开测试", referer: "https://www.bilibili.com", engine: ordinaryBgEngine)
        ordinaryBgPlayer.debugApplicationStateOverride = .active
        let ordinaryBgSurface = VideoSurfaceContainerView()
        ordinaryBgPlayer.attachSurface(ordinaryBgSurface, prefersNativePlaybackControls: false)
        ordinaryBgPlayer.debugCancelSurfaceLayoutStabilization()
        coordinator.activate(ordinaryBgPlayer)
        ordinaryBgPlayer.setBackgroundPlaybackEnabled(false)
        defer { ordinaryBgPlayer.stop() }

        ordinaryBgPlayer.play()
        XCTAssertEqual(ordinaryBgEngine.temporaryAudioSuppressionValues.last, true)
        ordinaryBgPlayer.debugApplicationStateOverride = .background
        XCTAssertTrue(ordinaryBgPlayer.pauseForAppBackground())
        XCTAssertGreaterThanOrEqual(ordinaryBgEngine.backgroundPauseCallCount, 1)
        XCTAssertFalse(ordinaryBgPlayer.wantsAutoplay)
        XCTAssertFalse(ordinaryBgPlayer.isPlaying)
        XCTAssertEqual(ordinaryBgEngine.temporaryAudioSuppressionValues.last, true)
    }
    @MainActor func testActivePiPAndExternalPlaybackDeadMediaRecoveryPreservesItemAndRevalidatesLiveIntent()
        async throws
    {
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        defer { coordinator.stopActivePlayback() }

        // 1. Active PiP dead bridge in .background (normal background playback OFF) uses item-preserving prepare and resumes.
        let pipEngine = PlayerLifecycleEngineSpy(isPlaying: true)
        pipEngine.snapshotTime = 18
        pipEngine.supportsPictureInPicture = true
        pipEngine.isPictureInPictureActive = true
        let pipPlayer = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/bg-pip-dead-bridge.m4s"), audioURL: nil,
            title: "后台 PiP 死桥保项恢复测试", referer: "https://www.bilibili.com", engine: pipEngine)
        pipPlayer.debugPlaybackRecoveryWatchdogDelayOverride = 120_000_000
        let pipSurface = VideoSurfaceContainerView()
        pipPlayer.attachSurface(pipSurface, prefersNativePlaybackControls: false)
        pipPlayer.debugCancelSurfaceLayoutStabilization()
        coordinator.activate(pipPlayer)
        pipPlayer.setBackgroundPlaybackEnabled(false)
        pipPlayer.setPlaybackIntent(true)
        pipEngine.onFirstFrame?(18)
        defer { pipPlayer.stop() }

        pipPlayer.debugApplicationStateOverride = .background
        XCTAssertFalse(pipPlayer.pauseForAppBackground())
        let pipPlayBefore = pipEngine.playCallCount
        pipEngine.needsMediaRecovery = true
        pipPlayer.isBuffering = true
        pipEngine.onPlaybackStateChange?(.buffering)
        try await waitForSeekDeadlineCondition {
            pipEngine.preparePreservingCurrentItemCallCount == 1 && pipEngine.playCallCount > pipPlayBefore
        }
        XCTAssertEqual(pipEngine.preparePreservingCurrentItemCallCount, 1)
        XCTAssertGreaterThan(pipEngine.playCallCount, pipPlayBefore)
        XCTAssertNil(pipPlayer.errorMessage)
        pipPlayer.stop()

        // 2. Active AirPlay dead bridge in .background (normal background playback OFF) uses item-preserving prepare and resumes when still valid.
        let airPlayEngine = PlayerLifecycleEngineSpy(isPlaying: true)
        airPlayEngine.snapshotTime = 24
        airPlayEngine.isExternalPlaybackActive = true
        let airPlayPlayer = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/bg-airplay-dead-bridge.m4s"), audioURL: nil,
            title: "后台 AirPlay 死桥保项恢复测试", referer: "https://www.bilibili.com", engine: airPlayEngine)
        airPlayPlayer.debugPlaybackRecoveryWatchdogDelayOverride = 120_000_000
        let airPlaySurface = VideoSurfaceContainerView()
        airPlayPlayer.attachSurface(airPlaySurface, prefersNativePlaybackControls: false)
        airPlayPlayer.debugCancelSurfaceLayoutStabilization()
        coordinator.activate(airPlayPlayer)
        airPlayPlayer.setBackgroundPlaybackEnabled(false)
        airPlayPlayer.setPlaybackIntent(true)
        airPlayEngine.onFirstFrame?(24)
        defer { airPlayPlayer.stop() }

        airPlayPlayer.debugApplicationStateOverride = .background
        XCTAssertFalse(airPlayPlayer.pauseForAppBackground())
        let airPlayBefore = airPlayEngine.playCallCount
        airPlayEngine.needsMediaRecovery = true
        airPlayPlayer.isBuffering = true
        airPlayEngine.onPlaybackStateChange?(.buffering)
        try await waitForSeekDeadlineCondition {
            airPlayEngine.preparePreservingCurrentItemCallCount == 1 && airPlayEngine.playCallCount > airPlayBefore
        }
        XCTAssertEqual(airPlayEngine.preparePreservingCurrentItemCallCount, 1)
        XCTAssertGreaterThan(airPlayEngine.playCallCount, airPlayBefore)
        XCTAssertNil(airPlayPlayer.errorMessage)
        airPlayPlayer.stop()

        // 3. Manual pause during held preparePreservingCurrentItemUntilReplacement must stay paused when prepare finishes.
        let pausedEngine = PlayerLifecycleEngineSpy(isPlaying: true)
        pausedEngine.snapshotTime = 30
        pausedEngine.isExternalPlaybackActive = true
        pausedEngine.holdsPrepare = true
        let pausedPlayer = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/bg-airplay-manual-pause.m4s"), audioURL: nil,
            title: "保项恢复期间手动暂停测试", referer: "https://www.bilibili.com", engine: pausedEngine)
        pausedPlayer.debugPlaybackRecoveryWatchdogDelayOverride = 120_000_000
        let pausedSurface = VideoSurfaceContainerView()
        pausedPlayer.attachSurface(pausedSurface, prefersNativePlaybackControls: false)
        pausedPlayer.debugCancelSurfaceLayoutStabilization()
        coordinator.activate(pausedPlayer)
        pausedPlayer.setBackgroundPlaybackEnabled(false)
        pausedPlayer.setPlaybackIntent(true)
        pausedEngine.onFirstFrame?(30)
        defer {
            pausedEngine.holdsPrepare = false
            pausedPlayer.stop()
        }

        pausedPlayer.debugApplicationStateOverride = .background
        XCTAssertFalse(pausedPlayer.pauseForAppBackground())
        pausedEngine.needsMediaRecovery = true
        pausedPlayer.isBuffering = true
        pausedEngine.onPlaybackStateChange?(.buffering)
        try await waitForSeekDeadlineCondition { pausedEngine.preparePreservingCurrentItemCallCount == 1 }

        pausedPlayer.pause()
        let pausedPlayCountAfterManualPause = pausedEngine.playCallCount
        pausedEngine.holdsPrepare = false
        try await waitForSeekDeadlineCondition { pausedEngine.pausedPlaybackWarmCallCount >= 1 }
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(pausedEngine.playCallCount, pausedPlayCountAfterManualPause)
        XCTAssertFalse(pausedPlayer.wantsAutoplay)
        pausedPlayer.stop()

        // 4. Losing external playback during held preparePreservingCurrentItemUntilReplacement in .background must not resume via stale flag.
        let droppedEngine = PlayerLifecycleEngineSpy(isPlaying: true)
        droppedEngine.snapshotTime = 36
        droppedEngine.isExternalPlaybackActive = true
        droppedEngine.holdsPrepare = true
        let droppedPlayer = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/bg-airplay-dropped.m4s"), audioURL: nil,
            title: "保项恢复期间外播断开拒绝恢复测试", referer: "https://www.bilibili.com", engine: droppedEngine)
        droppedPlayer.debugPlaybackRecoveryWatchdogDelayOverride = 120_000_000
        let droppedSurface = VideoSurfaceContainerView()
        droppedPlayer.attachSurface(droppedSurface, prefersNativePlaybackControls: false)
        droppedPlayer.debugCancelSurfaceLayoutStabilization()
        coordinator.activate(droppedPlayer)
        droppedPlayer.setBackgroundPlaybackEnabled(false)
        droppedPlayer.setPlaybackIntent(true)
        droppedEngine.onFirstFrame?(36)
        defer {
            droppedEngine.holdsPrepare = false
            droppedPlayer.stop()
        }

        droppedPlayer.debugApplicationStateOverride = .background
        XCTAssertFalse(droppedPlayer.pauseForAppBackground())
        droppedEngine.needsMediaRecovery = true
        droppedPlayer.isBuffering = true
        droppedEngine.onPlaybackStateChange?(.buffering)
        try await waitForSeekDeadlineCondition { droppedEngine.preparePreservingCurrentItemCallCount == 1 }

        droppedEngine.isExternalPlaybackActive = false
        droppedEngine.onExternalPlaybackActiveChange?(false)
        let droppedPlayBeforeRelease = droppedEngine.playCallCount
        droppedEngine.holdsPrepare = false
        try await waitForSeekDeadlineCondition { !droppedEngine.needsMediaRecovery && !droppedPlayer.isBuffering }
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(droppedEngine.playCallCount, droppedPlayBeforeRelease)
    }
    private func makeUserDefaults() -> UserDefaults {
        let suiteName = "cc.bili.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        return defaults
    }
}

#endif

@MainActor final class PlayerLifecycleEngineSpy: PlayerRenderingEngine {
    var hasMedia = true
    var needsMediaRecovery = false
    var canRetainPausedMediaAcrossAppBackground = false
    var isVideoSurfaceSuspendedForBackgroundPlayback = false
    var isCurrentVideoSurfaceHealthyForDisplay = true
    var playbackErrorMessage: String?
    var lastFailureReason: HLSBridgeFailureReason?
    var supportsPictureInPicture = false
    var isPictureInPictureActive = false
    var isExternalPlaybackActive = false
    var usesNativePlaybackControls = false
    var diagnostics = PlayerEngineDiagnostics.empty
    var presentationSize = CGSize(width: 1920, height: 1080)
    var volume: Float = 1
    var isMuted = false
    var onPlaybackStateChange: (@MainActor (PlayerEnginePlaybackState) -> Void)?
    var onPlaybackIntentChange: (@MainActor (Bool) -> Void)?
    var onLoadingProgressChange: (@MainActor (Double) -> Void)?
    var onFirstFrame: (@MainActor (TimeInterval) -> Void)?
    var onExternalPlaybackActiveChange: (@MainActor (Bool) -> Void)?
    #if DEBUG
        private(set) var recoveryEvents: [String] = []
        func debugRecoveryEvent(_ name: String, fields: [String: String]) { recoveryEvents.append(name) }
    #endif
    private var isPlaying: Bool
    var snapshotTime: TimeInterval = 12
    var snapshotBufferObservationAvailable = false
    var snapshotBufferedRanges = [PlayerBufferedRange(start: 0, end: 60)]
    var bufferedRangesAfterSeek: [PlayerBufferedRange]?
    var renderedVideoTime: TimeInterval?
    var requiresRenderedVideoTimeForRecovery = false
    var videoOutputRefreshResult = true
    var pausedPlaybackWarmResult = true
    var playerItemRecoveryResult: TimeInterval? = 12
    var videoFrameImage, surfaceSnapshotImage: UIImage?
    private(set) var videoFrameImageReadCount = 0
    private(set) var surfaceSnapshotImageReadCount = 0
    private(set) var pauseCallCount = 0
    private(set) var stopCallCount = 0
    var onStop: (@MainActor () -> Void)?
    private(set) var scrubPauseCallCount = 0
    var interactiveSeekHandler: (@MainActor (Double, TimeInterval?) async -> TimeInterval?)?
    private(set) var backgroundPauseCallCount = 0
    private(set) var playCallCount = 0
    private(set) var refreshSurfaceLayoutCallCount = 0
    private(set) var recoverSurfaceCallCount = 0
    private(set) var recoverSurfaceForSeekResumeCallCount = 0
    private(set) var suspendVideoSurfaceCallCount = 0
    private(set) var restoreVideoSurfaceCallCount = 0
    private(set) var appliedPlaybackRates: [Double] = []
    private(set) var liveScrubPreviewProgresses: [Double] = []
    var bufferedTimeCheckHandler: ((TimeInterval) -> Bool)?
    private(set) var videoOutputRefreshCallCount = 0
    private(set) var pausedPlaybackWarmCallCount = 0
    private(set) var playerItemRecoveryCallCount = 0
    private(set) var lastPlayerItemRecoveryTime: TimeInterval?
    var holdsPrepare = false
    private(set) var prepareCallCount = 0
    private(set) var preparePreservingCurrentItemCallCount = 0
    private(set) var seekCallCount = 0
    var rejectSeekToTimeForTests = false
    private(set) var lastSeekTime: TimeInterval?
    private(set) var temporaryAudioSuppressionValues: [Bool] = []
    private(set) var pictureInPictureEnabledValues: [Bool] = []
    private(set) var backgroundPlaybackEnabledValues: [Bool] = []
    private(set) var stopPictureInPictureCallCount = 0
    private(set) var invalidatePictureInPicturePlaybackStateCallCount = 0
    private(set) var syncPlaybackRateMetadataRates: [Double] = []
    var switchToExternalDirectStreamResult = true
    private(set) var switchedExternalDirectStreamURLs: [URL] = []
    private(set) var switchedExternalDirectStreamHeaders: [[String: String]] = []
    private(set) var externalPlaybackAllowedValues: [Bool] = []
    init(isPlaying: Bool) { self.isPlaying = isPlaying }
    func attachSurface(_: UIView) {}
    func detachSurface(_: UIView) {}
    func refreshSurfaceLayout() { refreshSurfaceLayoutCallCount += 1 }
    func recoverSurface() {
        recoverSurfaceCallCount += 1
        isVideoSurfaceSuspendedForBackgroundPlayback = false
    }
    func recoverSurfaceForSeekResume() { recoverSurfaceForSeekResumeCallCount += 1 }
    func scrubLivePreview(toProgress progress: Double, duration _: TimeInterval?) {
        liveScrubPreviewProgresses.append(progress)
    }
    func isTimeBuffered(_ time: TimeInterval) -> Bool {
        if let bufferedTimeCheckHandler { return bufferedTimeCheckHandler(time) }
        return snapshotBufferedRanges.contains { time >= $0.start && time <= $0.end }
    }
    func refreshVideoOutputForPlaybackRecovery() -> Bool {
        videoOutputRefreshCallCount += 1
        recoverSurface()
        return videoOutputRefreshResult
    }
    func rebuildPlayerItemForPlaybackRecovery(at time: TimeInterval) -> TimeInterval? {
        playerItemRecoveryCallCount += 1
        lastPlayerItemRecoveryTime = time
        return playerItemRecoveryResult
    }
    func warmPausedPlaybackForRecovery() -> Bool {
        pausedPlaybackWarmCallCount += 1
        return pausedPlaybackWarmResult
    }
    func setViewModel(_: PlayerStateViewModel?) {}
    func setVideoGravity(_: AVLayerVideoGravity) {}
    func setContentOverlay(_: AnyView?) {}
    func setDanmakuControls(isEnabled _: Bool, onToggle _: (() -> Void)?, onShowSettings _: (() -> Void)?) {}
    func setQualityControls(_: PlayerQualityControls?) {}
    func setExternalPlaybackAllowed(_ allowed: Bool) {
        externalPlaybackAllowedValues.append(allowed)
        if !allowed {
            isExternalPlaybackActive = false
            onExternalPlaybackActiveChange?(false)
        }
    }
    @discardableResult func switchToExternalDirectStream(url: URL, headers: [String: String]) -> Bool {
        switchedExternalDirectStreamURLs.append(url)
        switchedExternalDirectStreamHeaders.append(headers)
        return switchToExternalDirectStreamResult
    }
    func attachNativePlaybackController(_: AVPlayerViewController) {}
    func detachNativePlaybackController(_: AVPlayerViewController) {}
    func prepare(source _: PlayerStreamSource) async throws {
        prepareCallCount += 1
        isVideoSurfaceSuspendedForBackgroundPlayback = false
        while holdsPrepare { try? await Task.sleep(for: .milliseconds(5)) }
        hasMedia = true
        needsMediaRecovery = false
    }
    func preparePreservingCurrentItemUntilReplacement(source: PlayerStreamSource) async throws {
        preparePreservingCurrentItemCallCount += 1
        try await prepare(source: source)
    }
    func play() {
        playCallCount += 1
        isPlaying = true
        onPlaybackIntentChange?(true)
        onPlaybackStateChange?(.playing)
    }
    func pause() {
        pauseCallCount += 1
        isPlaying = false
        onPlaybackIntentChange?(false)
        onPlaybackStateChange?(.paused)
    }
    func pauseForUserScrub() {
        scrubPauseCallCount += 1
        isPlaying = false
    }
    func pauseForAppBackground() {
        backgroundPauseCallCount += 1
        if canRetainPausedMediaAcrossAppBackground { isVideoSurfaceSuspendedForBackgroundPlayback = true }
        isPlaying = false
        onPlaybackIntentChange?(false)
        onPlaybackStateChange?(.paused)
    }
    func pauseForNavigation() { pause() }
    func suspendForNavigation() { pause() }
    func stop() {
        stopCallCount += 1
        onStop?()
        hasMedia = false
        isPlaying = false
    }
    func setPlaybackRate(_ rate: Double) { appliedPlaybackRates.append(rate) }
    func syncPlaybackRateMetadata(_ rate: Double) { syncPlaybackRateMetadataRates.append(rate) }
    func setPreferredPeakBitRate(_: Double?) {}
    func setVolume(_ volume: Float) { self.volume = volume }
    func setMuted(_ isMuted: Bool) { self.isMuted = isMuted }
    func setTemporaryAudioSuppressed(_ isSuppressed: Bool) { temporaryAudioSuppressionValues.append(isSuppressed) }
    func setPictureInPictureEnabled(_ isEnabled: Bool) { pictureInPictureEnabledValues.append(isEnabled) }
    func setBackgroundPlaybackEnabled(_ isEnabled: Bool) { backgroundPlaybackEnabledValues.append(isEnabled) }
    func suspendVideoSurfaceForBackgroundPlayback() {
        suspendVideoSurfaceCallCount += 1
        isVideoSurfaceSuspendedForBackgroundPlayback = true
    }
    func restoreVideoSurfaceAfterBackgroundPlayback() {
        restoreVideoSurfaceCallCount += 1
        isVideoSurfaceSuspendedForBackgroundPlayback = false
    }
    func seek(toTime time: TimeInterval) -> TimeInterval? {
        seekCallCount += 1
        lastSeekTime = time
        return rejectSeekToTimeForTests ? nil : time
    }
    func seekToLiveEdge() -> TimeInterval? { nil }
    func seek(toProgress progress: Double, duration: TimeInterval?) -> TimeInterval? {
        guard let duration else { return nil }
        if let bufferedRangesAfterSeek { snapshotBufferedRanges = bufferedRangesAfterSeek }
        return min(max(progress, 0), 1) * duration
    }
    func seek(by interval: TimeInterval, from currentTime: TimeInterval, duration _: TimeInterval?) -> TimeInterval? {
        max(currentTime + interval, 0)
    }
    func seekAfterUserScrub(toProgress progress: Double, duration: TimeInterval?) async -> TimeInterval? {
        if let interactiveSeekHandler { return await interactiveSeekHandler(progress, duration) }
        return seek(toProgress: progress, duration: duration)
    }
    func snapshot(durationHint: TimeInterval?) -> PlayerPlaybackSnapshot {
        PlayerPlaybackSnapshot(
            currentTime: snapshotTime, renderedVideoTime: renderedVideoTime,
            requiresRenderedVideoTimeForRecovery: requiresRenderedVideoTimeForRecovery, duration: durationHint ?? 60,
            isPlaying: isPlaying, isSeekable: true, bufferedRanges: snapshotBufferedRanges,
            bufferObservationAvailable: snapshotBufferObservationAvailable)
    }
    func recoveryBufferSnapshot() -> PlayerPlaybackSnapshot? { snapshot(durationHint: nil) }
    func currentVideoFrameImage() -> UIImage? {
        videoFrameImageReadCount += 1
        return videoFrameImage
    }
    func currentRenderedVideoTime() -> TimeInterval? { renderedVideoTime }
    func currentSurfaceSnapshotImage() -> UIImage? {
        surfaceSnapshotImageReadCount += 1
        return surfaceSnapshotImage
    }
    func pictureInPictureContentSource() -> AVPictureInPictureController.ContentSource? { nil }
    func togglePictureInPicture() {}
    func stopPictureInPictureIfNeeded() {
        stopPictureInPictureCallCount += 1
        isPictureInPictureActive = false
    }
    func invalidatePictureInPicturePlaybackState() { invalidatePictureInPicturePlaybackStateCallCount += 1 }
}

private struct ScrubButtonRowUIKitProbe: UIViewRepresentable {
    let identifier: String
    func makeUIView(context _: Context) -> UIButton {
        let button = UIButton(type: .system)
        button.accessibilityIdentifier = identifier
        return button
    }
    func updateUIView(_ uiView: UIButton, context _: Context) { uiView.accessibilityIdentifier = identifier }
}
