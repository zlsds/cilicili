import Combine
import XCTest

@testable import bili

final class PlayerBottomProgressBarTests: XCTestCase {
    // MARK: - PlayerBottomProgressBarMode matrix

    func testShowsIdleHairlineMatrixAcrossAllModesAndStates() {
        let cases: [(PlayerBottomProgressBarMode, Bool, Bool)] = [
            (.inlineOnly, false, true),
            (.inlineOnly, true, false),
            (.always, false, true),
            (.always, true, true),
            (.fullscreenOnly, false, false),
            (.fullscreenOnly, true, true),
            (.never, false, false),
            (.never, true, false),
        ]
        for (mode, isFullscreen, expected) in cases {
            XCTAssertEqual(
                mode.showsIdleHairline(
                    isFullscreen: isFullscreen,
                    isControlsContainerVisible: false,
                    isLive: false,
                    isAudioOnly: false,
                    isScreenLocked: false,
                    isCollapsedChrome: false,
                    isLayoutTransitioning: false,
                    isPictureInPicture: false,
                    hasDuration: true),
                expected,
                "mode=\(mode) isFullscreen=\(isFullscreen)")
            XCTAssertFalse(
                mode.showsIdleHairline(
                    isFullscreen: isFullscreen,
                    isControlsContainerVisible: true,
                    isLive: false,
                    isAudioOnly: false,
                    isScreenLocked: false,
                    isCollapsedChrome: false,
                    isLayoutTransitioning: false,
                    isPictureInPicture: false,
                    hasDuration: true),
                "controls visible must suppress mode=\(mode) isFullscreen=\(isFullscreen)")
        }
    }

    func testShowsIdleHairlineSuppressesAllGuardFlags() {
        for mode in [PlayerBottomProgressBarMode.inlineOnly, .always, .fullscreenOnly] {
            let isFullscreen = mode == .fullscreenOnly
            XCTAssertTrue(
                mode.showsIdleHairline(
                    isFullscreen: isFullscreen, isControlsContainerVisible: false, isLive: false, isAudioOnly: false,
                    isScreenLocked: false, isCollapsedChrome: false, isLayoutTransitioning: false,
                    isPictureInPicture: false, hasDuration: true))
            XCTAssertFalse(
                mode.showsIdleHairline(
                    isFullscreen: isFullscreen, isControlsContainerVisible: false, isLive: true, isAudioOnly: false,
                    isScreenLocked: false, isCollapsedChrome: false, isLayoutTransitioning: false,
                    isPictureInPicture: false, hasDuration: true))
            XCTAssertFalse(
                mode.showsIdleHairline(
                    isFullscreen: isFullscreen, isControlsContainerVisible: false, isLive: false, isAudioOnly: true,
                    isScreenLocked: false, isCollapsedChrome: false, isLayoutTransitioning: false,
                    isPictureInPicture: false, hasDuration: true))
            XCTAssertFalse(
                mode.showsIdleHairline(
                    isFullscreen: isFullscreen, isControlsContainerVisible: false, isLive: false, isAudioOnly: false,
                    isScreenLocked: true, isCollapsedChrome: false, isLayoutTransitioning: false,
                    isPictureInPicture: false, hasDuration: true))
            XCTAssertFalse(
                mode.showsIdleHairline(
                    isFullscreen: isFullscreen, isControlsContainerVisible: false, isLive: false, isAudioOnly: false,
                    isScreenLocked: false, isCollapsedChrome: true, isLayoutTransitioning: false,
                    isPictureInPicture: false, hasDuration: true))
            XCTAssertFalse(
                mode.showsIdleHairline(
                    isFullscreen: isFullscreen, isControlsContainerVisible: false, isLive: false, isAudioOnly: false,
                    isScreenLocked: false, isCollapsedChrome: false, isLayoutTransitioning: true,
                    isPictureInPicture: false, hasDuration: true))
            XCTAssertFalse(
                mode.showsIdleHairline(
                    isFullscreen: isFullscreen, isControlsContainerVisible: false, isLive: false, isAudioOnly: false,
                    isScreenLocked: false, isCollapsedChrome: false, isLayoutTransitioning: false,
                    isPictureInPicture: true, hasDuration: true))
            XCTAssertFalse(
                mode.showsIdleHairline(
                    isFullscreen: isFullscreen, isControlsContainerVisible: false, isLive: false, isAudioOnly: false,
                    isScreenLocked: false, isCollapsedChrome: false, isLayoutTransitioning: false,
                    isPictureInPicture: false, hasDuration: false))
        }
    }

    func testLocalizedModeTitles() {
        XCTAssertEqual(PlayerBottomProgressBarMode.inlineOnly.title, "仅非全屏")
        XCTAssertEqual(PlayerBottomProgressBarMode.always.title, "始终显示")
        XCTAssertEqual(PlayerBottomProgressBarMode.fullscreenOnly.title, "仅全屏")
        XCTAssertEqual(PlayerBottomProgressBarMode.never.title, "始终隐藏")
    }

    // MARK: - PlayerSlideDetents

    func testSlideDetentsBucketTicksAndNoDuplicates() {
        var detents = PlayerSlideDetents(origin: 0.25)
        XCTAssertEqual(detents.update(progress: 0.26), .none)
        XCTAssertEqual(detents.update(progress: 0.29), .none)
        XCTAssertEqual(detents.update(progress: 0.30), .tick)
        XCTAssertEqual(detents.update(progress: 0.32), .none)
        XCTAssertEqual(detents.update(progress: 0.39), .none)
        XCTAssertEqual(detents.update(progress: 0.41), .tick)
        XCTAssertEqual(detents.update(progress: 0.35), .tick)
        XCTAssertEqual(detents.update(progress: 0.31), .none)
    }

    func testSlideDetentsOriginCrossing() {
        var detents = PlayerSlideDetents(origin: 0.35)
        XCTAssertEqual(detents.update(progress: 0.38), .none)
        XCTAssertEqual(detents.update(progress: 0.36), .none)
        XCTAssertEqual(detents.update(progress: 0.32), .tick)
        XCTAssertEqual(detents.update(progress: 0.31), .none)
        XCTAssertEqual(detents.update(progress: 0.35), .tick)
        XCTAssertEqual(detents.update(progress: 0.36), .none)
    }

    func testSlideDetentsEndStopsAtBounds() {
        var detents = PlayerSlideDetents(origin: 0.5)
        XCTAssertEqual(detents.update(progress: 0.001), .tick)
        XCTAssertEqual(detents.update(progress: 0.0005), .endStop)
        XCTAssertEqual(detents.update(progress: 0.0), .none)
        XCTAssertEqual(detents.update(progress: 0.05), .none)
        XCTAssertEqual(detents.update(progress: 0.0001), .endStop)
        XCTAssertEqual(detents.update(progress: 0.9995), .endStop)
        XCTAssertEqual(detents.update(progress: 1.0), .none)
        XCTAssertEqual(detents.update(progress: 0.95), .none)
        XCTAssertEqual(detents.update(progress: 0.9999), .endStop)
    }

    func testSlideDetentsStartingAtBoundDoesNotImmediatelyFireEndStop() {
        var atStart = PlayerSlideDetents(origin: 0.0)
        XCTAssertEqual(atStart.update(progress: 0.0), .none)
        XCTAssertEqual(atStart.update(progress: 0.05), .none)
        XCTAssertEqual(atStart.update(progress: 0.0), .endStop)

        var atEnd = PlayerSlideDetents(origin: 1.0)
        XCTAssertEqual(atEnd.update(progress: 1.0), .none)
        XCTAssertEqual(atEnd.update(progress: 0.95), .none)
        XCTAssertEqual(atEnd.update(progress: 1.0), .endStop)
    }

    // MARK: - PlayerPlaybackClock buffered ranges

    @MainActor func testPlaybackClockBufferedRangesDeduplicationAndReset() {
        let clock = PlayerPlaybackClock()
        var publishCount = 0
        let cancellable = clock.$bufferedRanges.dropFirst().sink { _ in publishCount += 1 }
        defer { cancellable.cancel() }

        XCTAssertTrue(clock.bufferedRanges.isEmpty)

        // Invalid ranges are ignored and keep empty state
        clock.updateBufferedRanges([
            PlayerBufferedRange(start: 10, end: 10),
            PlayerBufferedRange(start: .nan, end: 5),
            PlayerBufferedRange(start: 8, end: 4),
        ])
        XCTAssertTrue(clock.bufferedRanges.isEmpty)
        XCTAssertEqual(publishCount, 0)

        // Unsorted + overlapping ranges normalize and merge
        clock.updateBufferedRanges([
            PlayerBufferedRange(start: 10, end: 20),
            PlayerBufferedRange(start: -1, end: 5),
            PlayerBufferedRange(start: 4.98, end: 11),
        ])
        XCTAssertEqual(clock.bufferedRanges, [PlayerBufferedRange(start: 0, end: 20)])
        XCTAssertEqual(publishCount, 1)

        // Delta < 0.5s is ignored
        clock.updateBufferedRanges([PlayerBufferedRange(start: 0, end: 20.49)])
        XCTAssertEqual(clock.bufferedRanges, [PlayerBufferedRange(start: 0, end: 20)])
        XCTAssertEqual(publishCount, 1)

        // Delta >= 0.5s publishes
        clock.updateBufferedRanges([PlayerBufferedRange(start: 0, end: 20.5)])
        XCTAssertEqual(clock.bufferedRanges, [PlayerBufferedRange(start: 0, end: 20.5)])
        XCTAssertEqual(publishCount, 2)

        // Empty <-> non-empty transition publishes
        clock.updateBufferedRanges([])
        XCTAssertTrue(clock.bufferedRanges.isEmpty)
        XCTAssertEqual(publishCount, 3)

        clock.updateBufferedRanges([PlayerBufferedRange(start: 2, end: 8)])
        XCTAssertEqual(publishCount, 4)

        // Reset clears buffered ranges
        clock.reset()
        XCTAssertTrue(clock.bufferedRanges.isEmpty)
        XCTAssertEqual(publishCount, 5)
    }

    // MARK: - PlayerControlsOverlayPresentation

    func testPinnedProgressDoesNotTriggerProgressOnlyScrubbingWhileSurfaceGestureDoes() {
        let pinnedIdleHidden = PlayerControlsOverlayPresentation.resolve(
            showsActivePlaybackControls: false,
            playbackControlsOpacity: 0,
            playbackControlsAllowsHitTesting: false,
            activeScrubSource: .pinnedProgress,
            allowsProgressOnlyOverlay: true)
        XCTAssertFalse(pinnedIdleHidden.isProgressOnlyScrubbing)
        XCTAssertFalse(pinnedIdleHidden.showsPlaybackControlsContainer)
        XCTAssertFalse(pinnedIdleHidden.showsAuxiliaryChrome)

        let surfaceScrub = PlayerControlsOverlayPresentation.resolve(
            showsActivePlaybackControls: false,
            playbackControlsOpacity: 0,
            playbackControlsAllowsHitTesting: false,
            activeScrubSource: .surfaceGesture,
            allowsProgressOnlyOverlay: true)
        XCTAssertTrue(surfaceScrub.isProgressOnlyScrubbing)
        XCTAssertTrue(surfaceScrub.showsPlaybackControlsContainer)
        XCTAssertFalse(surfaceScrub.showsAuxiliaryChrome)

        let nativeScrub = PlayerControlsOverlayPresentation.resolve(
            showsActivePlaybackControls: true,
            playbackControlsOpacity: 1,
            playbackControlsAllowsHitTesting: true,
            activeScrubSource: .nativeProgress,
            allowsProgressOnlyOverlay: true)
        XCTAssertTrue(nativeScrub.isProgressOnlyScrubbing)
        XCTAssertTrue(nativeScrub.showsPlaybackControlsContainer)
        XCTAssertTrue(nativeScrub.playbackControlsContainerAllowsHitTesting)
    }

    // MARK: - Persistence & legacy backup migration

    @MainActor func testBottomProgressBarModeDefaultsPersistenceAndBackupMigration() throws {
        let suite = "PlayerBottomProgressBarTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let fresh = LibraryStore(userDefaults: defaults)
        XCTAssertEqual(fresh.bottomProgressBarMode, .inlineOnly)

        fresh.setBottomProgressBarMode(.fullscreenOnly)
        XCTAssertEqual(LibraryStore(userDefaults: defaults).bottomProgressBarMode, .fullscreenOnly)
        XCTAssertFalse(LibraryStore(userDefaults: defaults).showsVideoDetailPinnedProgressBar)

        fresh.setBottomProgressBarMode(.always)
        XCTAssertTrue(LibraryStore(userDefaults: defaults).showsVideoDetailPinnedProgressBar)

        // Legacy backup with only showsPinnedProgressBar == true migrates to .always
        let legacySuite = "PlayerBottomProgressBarTests.legacy.\(UUID().uuidString)"
        let legacyDefaults = try XCTUnwrap(UserDefaults(suiteName: legacySuite))
        defer { legacyDefaults.removePersistentDomain(forName: legacySuite) }

        let legacyArchive = SettingsBackupArchive(
            schemaVersion: 1,
            exportedAt: Date(),
            appVersion: "1.0",
            buildNumber: "100",
            entries: [LibraryStore.showsVideoDetailPinnedProgressBarKey: .bool(true)])
        try SettingsBackupService.importArchive(legacyArchive, into: legacyDefaults)
        let migratedStore = LibraryStore(userDefaults: legacyDefaults)
        XCTAssertEqual(migratedStore.bottomProgressBarMode, .always)
        XCTAssertTrue(migratedStore.showsVideoDetailPinnedProgressBar)

        // Legacy backup with explicit showsPinnedProgressBar == false migrates to .never (overriding existing .always)
        let legacyFalseArchive = SettingsBackupArchive(
            schemaVersion: 1,
            exportedAt: Date(),
            appVersion: "1.0",
            buildNumber: "100",
            entries: [LibraryStore.showsVideoDetailPinnedProgressBarKey: .bool(false)])
        try SettingsBackupService.importArchive(legacyFalseArchive, into: legacyDefaults)
        let migratedFalseStore = LibraryStore(userDefaults: legacyDefaults)
        XCTAssertEqual(migratedFalseStore.bottomProgressBarMode, .never)
        XCTAssertFalse(migratedFalseStore.showsVideoDetailPinnedProgressBar)
    }

    // MARK: - Track geometry invariants

    func testTrackHeightInvariants() {
        XCTAssertEqual(PlayerBottomEdgeIdleProgressBar.hitHeight, 22.0)
        XCTAssertEqual(PlayerBottomEdgeIdleProgressBar.idleTrackHeight, 2.5)
        XCTAssertEqual(PlayerBottomEdgeIdleProgressBar.highContrastIdleTrackHeight, 3.0)
        XCTAssertEqual(PlayerBottomEdgeIdleProgressBar.draggingTrackHeight, 6.0)
        XCTAssertEqual(PlayerBottomEdgeIdleProgressBar.thumbDiameter, 14.0)
        XCTAssertEqual(PlayerBottomEdgeIdleProgressBar.haloDiameter, 36.0)
        // Legacy slider heights must stay untouched for PlayerFormalPlaybackConfigurationTests
        XCTAssertEqual(PlayerNativeProgressSlider.bottomEdgeIdleTrackHeight, 8.0)
        XCTAssertEqual(PlayerNativeProgressSlider.bottomEdgeEditingTrackHeight, 13.0)
    }
}
