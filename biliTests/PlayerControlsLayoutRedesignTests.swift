import XCTest
@testable import bili

final class PlayerControlsLayoutRedesignTests: XCTestCase {
    func testIPhonePortraitInlineUsesBalancedCompact1BLayout() {
        for width: CGFloat in [375, 390, 430] {
            let spec = PlayerControlBarLayoutPolicy.resolve(
                containerWidth: width,
                isFullscreen: false,
                isLandscapeFullscreen: false,
                isAudioOnly: false,
                isPortraitFeed: false,
                isPad: false,
                canUseListenMode: true,
                hasMiniPlayerAction: true
            )
            XCTAssertEqual(spec.mode, .compactInline, "width=\(width)")
            XCTAssertTrue(spec.showsDanmakuToggle, "1B requires 1-tap danmaku toggle on inline bar")
            XCTAssertTrue(spec.showsInlineQualityOnTrailing, "1B moves quality to trailing cluster")
            XCTAssertFalse(spec.showsDanmakuCompose, "1B moves compose out of cramped inline bar")
            XCTAssertFalse(spec.showsInlineSubtitleButton, "1B moves CC out of cramped inline bar")
            XCTAssertFalse(spec.showsInlineSpeed, "1B moves speed out of cramped inline bar")
            XCTAssertFalse(spec.showsTopLeadingFullscreenClose)
            XCTAssertTrue(spec.showsTopTrailingMiniPlayerButton)
            XCTAssertTrue(spec.showsTopTrailingCastButton)
            XCTAssertTrue(spec.showsTopTrailingMoreButton)
            XCTAssertFalse(spec.showsTopTrailingListenButton)
            XCTAssertFalse(spec.usesGlassForNonInteractiveStatus, "2A strips glass from non-interactive status")
        }
    }

    func testIPhoneLandscapeFullscreenUses3ALayoutWithCloseButtonAndInlineSpeed() {
        let spec = PlayerControlBarLayoutPolicy.resolve(
            containerWidth: 844,
            isFullscreen: true,
            isLandscapeFullscreen: true,
            isAudioOnly: false,
            isPortraitFeed: false,
            isPad: false,
            canUseListenMode: true,
            hasMiniPlayerAction: true
        )
        XCTAssertEqual(spec.mode, .landscapeFullscreen)
        XCTAssertTrue(spec.showsTopLeadingFullscreenClose, "iPhone fullscreen shows leading X close button")
        XCTAssertTrue(spec.showsDanmakuToggle)
        XCTAssertTrue(spec.showsDanmakuCompose)
        XCTAssertTrue(spec.showsInlineSubtitleButton)
        XCTAssertTrue(spec.showsInlineQualityOnTrailing)
        XCTAssertTrue(spec.showsInlineSpeed)
        XCTAssertFalse(spec.showsTopTrailingMiniPlayerButton)
        XCTAssertTrue(spec.showsTopTrailingCastButton)
        XCTAssertTrue(spec.showsTopTrailingMoreButton)
        XCTAssertFalse(spec.showsTopTrailingListenButton)
        XCTAssertFalse(spec.usesGlassForNonInteractiveStatus)
    }

    func testIPadEmbeddedWideUses3AWideEmbeddedLayout() {
        for width: CGFloat in [560, 744, 1024] {
            let spec = PlayerControlBarLayoutPolicy.resolve(
                containerWidth: width,
                isFullscreen: false,
                isLandscapeFullscreen: false,
                isAudioOnly: false,
                isPortraitFeed: false,
                isPad: true,
                canUseListenMode: true,
                hasMiniPlayerAction: true
            )
            XCTAssertEqual(spec.mode, .wideEmbedded, "width=\(width)")
            XCTAssertFalse(spec.showsTopLeadingFullscreenClose, "iPad uses chevron back button")
            XCTAssertTrue(spec.showsDanmakuToggle)
            XCTAssertTrue(spec.showsDanmakuCompose)
            XCTAssertTrue(spec.showsInlineSubtitleButton)
            XCTAssertTrue(spec.showsInlineQualityOnTrailing)
            XCTAssertTrue(spec.showsInlineSpeed)
            XCTAssertTrue(spec.showsTopTrailingListenButton)
            XCTAssertTrue(spec.showsTopTrailingMiniPlayerButton)
            XCTAssertTrue(spec.showsTopTrailingCastButton)
            XCTAssertTrue(spec.showsTopTrailingMoreButton)
            XCTAssertFalse(spec.usesGlassForNonInteractiveStatus)
        }
    }

    func testIPadFullscreenUses3ALayoutWithoutIPhoneCloseButton() {
        for width: CGFloat in [1024, 1366] {
            let spec = PlayerControlBarLayoutPolicy.resolve(
                containerWidth: width,
                isFullscreen: true,
                isLandscapeFullscreen: true,
                isAudioOnly: false,
                isPortraitFeed: false,
                isPad: true,
                canUseListenMode: true,
                hasMiniPlayerAction: true
            )
            XCTAssertEqual(spec.mode, .landscapeFullscreen, "width=\(width)")
            XCTAssertFalse(spec.showsTopLeadingFullscreenClose, "iPad fullscreen keeps chevron back/exit button")
            XCTAssertTrue(spec.showsDanmakuToggle)
            XCTAssertTrue(spec.showsDanmakuCompose)
            XCTAssertTrue(spec.showsInlineSubtitleButton)
            XCTAssertTrue(spec.showsInlineQualityOnTrailing)
            XCTAssertTrue(spec.showsInlineSpeed)
            XCTAssertTrue(spec.showsTopTrailingListenButton)
            XCTAssertFalse(spec.showsTopTrailingMiniPlayerButton)
            XCTAssertTrue(spec.showsTopTrailingCastButton)
            XCTAssertTrue(spec.showsTopTrailingMoreButton)
            XCTAssertFalse(spec.usesGlassForNonInteractiveStatus)
        }
    }

    func testIPadNarrowSlideOverFallsBackToCompactInline1BLayout() {
        for width: CGFloat in [320, 400, 499, 559] {
            let spec = PlayerControlBarLayoutPolicy.resolve(
                containerWidth: width,
                isFullscreen: false,
                isLandscapeFullscreen: false,
                isAudioOnly: false,
                isPortraitFeed: false,
                isPad: true,
                canUseListenMode: true,
                hasMiniPlayerAction: true
            )
            XCTAssertEqual(spec.mode, .compactInline, "narrow iPad width=\(width) must fall back to compact inline")
            XCTAssertFalse(spec.showsInlineSpeed)
            XCTAssertFalse(spec.showsDanmakuCompose)
            XCTAssertFalse(spec.showsInlineSubtitleButton)
            XCTAssertFalse(spec.showsTopTrailingListenButton)
            XCTAssertTrue(spec.showsDanmakuToggle)
            XCTAssertTrue(spec.showsInlineQualityOnTrailing)
        }
    }

    func testPortraitFullscreenNonFeedKeepsCompactControlsWithoutMiniPlayerButton() {
        let spec = PlayerControlBarLayoutPolicy.resolve(
            containerWidth: 440,
            isFullscreen: true,
            isLandscapeFullscreen: false,
            isAudioOnly: false,
            isPortraitFeed: false,
            isPad: false,
            canUseListenMode: true,
            hasMiniPlayerAction: true
        )
        XCTAssertEqual(spec.mode, .compactInline)
        XCTAssertFalse(spec.showsTopTrailingMiniPlayerButton)
        XCTAssertTrue(spec.showsTopTrailingCastButton)
        XCTAssertTrue(spec.showsTopTrailingMoreButton)
        XCTAssertTrue(spec.showsDanmakuToggle)
        XCTAssertTrue(spec.showsInlineQualityOnTrailing)
    }

    func testAudioOnlyAndPortraitFeedBypassStandardVODChrome() {
        let audioSpec = PlayerControlBarLayoutPolicy.resolve(
            containerWidth: 1024,
            isFullscreen: true,
            isLandscapeFullscreen: true,
            isAudioOnly: true,
            isPortraitFeed: false,
            isPad: true,
            canUseListenMode: true,
            hasMiniPlayerAction: true
        )
        XCTAssertEqual(audioSpec.mode, .compactInline)
        XCTAssertFalse(audioSpec.showsDanmakuToggle)
        XCTAssertFalse(audioSpec.showsInlineQualityOnTrailing)
        XCTAssertFalse(audioSpec.showsTopTrailingMoreButton)
        XCTAssertFalse(audioSpec.showsTopTrailingCastButton)

        let feedSpec = PlayerControlBarLayoutPolicy.resolve(
            containerWidth: 430,
            isFullscreen: true,
            isLandscapeFullscreen: false,
            isAudioOnly: false,
            isPortraitFeed: true,
            isPad: false,
            canUseListenMode: true,
            hasMiniPlayerAction: true
        )
        XCTAssertEqual(feedSpec.mode, .compactInline)
        XCTAssertFalse(feedSpec.showsDanmakuToggle)
        XCTAssertFalse(feedSpec.showsInlineQualityOnTrailing)
        XCTAssertFalse(feedSpec.showsTopTrailingMoreButton)
        XCTAssertFalse(feedSpec.showsTopTrailingCastButton)
    }

    func testMoreMenuTierSeparationAndQualityInlineThreshold() {
        XCTAssertEqual(PlaybackSettingsTierPolicy.inlineQualityMaxCount, 5)
        XCTAssertEqual(PlaybackSettingsTierPolicy.landscapeDrawerWidth, 340)

        XCTAssertFalse(PlaybackSettingsTierPolicy.showsInlineQualityPills(variantCount: 0))
        XCTAssertTrue(PlaybackSettingsTierPolicy.showsInlineQualityPills(variantCount: 1))
        XCTAssertTrue(PlaybackSettingsTierPolicy.showsInlineQualityPills(variantCount: 5))
        XCTAssertFalse(PlaybackSettingsTierPolicy.showsInlineQualityPills(variantCount: 6))

        XCTAssertFalse(PlaybackSettingsTierPolicy.showsQualitySubpageRow(variantCount: 0))
        XCTAssertFalse(PlaybackSettingsTierPolicy.showsQualitySubpageRow(variantCount: 5))
        XCTAssertTrue(PlaybackSettingsTierPolicy.showsQualitySubpageRow(variantCount: 6))

        let tier1 = PlaybackSettingsTierPolicy.tier1QuickActionIDs
        let tier2 = PlaybackSettingsTierPolicy.tier2PersistentSwitchIDs
        XCTAssertEqual(tier1.count, 12, "Tier 1 quick action grid must stay a balanced 3x4 grid")
        XCTAssertEqual(
            tier1,
            [
                "listen", "danmakuToggle", "watchLater", "screenshot",
                "pipNow", "miniPlayerNow", "sleepTimer", "cast",
                "backgroundPlayback", "autoMiniPlayerOnExit", "allowPictureInPicture", "mute",
            ]
        )
        XCTAssertTrue(tier2.isEmpty)
        XCTAssertTrue(Set(tier1).isDisjoint(with: Set(tier2)), "Immediate actions and persistent switches must not overlap")
    }
}
