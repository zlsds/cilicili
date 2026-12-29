import XCTest
@testable import bili

final class PlayerControlsLayoutRedesignTests: XCTestCase {
    func testEmbeddedLiveControlRowUsesRealCanvasWithoutChangingFullscreenOrListenMode() {
        for width: CGFloat in [320,375,428,834,1024,1366] {
            var metrics=PlayerNativeControlMetrics.adaptive(for:CGSize(width:width,height:240),isLive:true)
            let pad=metrics.horizontalEdgeInset
            metrics.configureEmbeddedTransport(containerWidth:width,leadingPad:pad+8,trailingPad:pad+12,
                isPresentedFullscreen:false,isLive:true,alignsEmbeddedLiveTransport:true)
            XCTAssertTrue(metrics.alignsEmbeddedTransportToContainer)
            XCTAssertEqual(metrics.embeddedTransportContentWidth,width-2*pad-20)
            XCTAssertNil(metrics.maxTransportChromeWidth)
            metrics.configureEmbeddedTransport(containerWidth:width,leadingPad:pad,trailingPad:pad,
                isPresentedFullscreen:true,isLive:true,alignsEmbeddedLiveTransport:true)
            XCTAssertFalse(metrics.alignsEmbeddedTransportToContainer)
            XCTAssertNil(metrics.embeddedTransportContentWidth)
            metrics.configureEmbeddedTransport(containerWidth:width,leadingPad:pad,trailingPad:pad,
                isPresentedFullscreen:false,isAudioOnly:true,isLive:true,alignsEmbeddedLiveTransport:true)
            XCTAssertFalse(metrics.alignsEmbeddedTransportToContainer)
        }
        var zero=PlayerNativeControlMetrics.livePortrait
        zero.configureEmbeddedTransport(containerWidth:0,leadingPad:20,trailingPad:20,
            isPresentedFullscreen:false,isLive:true,alignsEmbeddedLiveTransport:true)
        XCTAssertTrue(zero.alignsEmbeddedTransportToContainer)
        XCTAssertNil(zero.embeddedTransportContentWidth)
        XCTAssertFalse(BiliPlayerControlLayout.livePiliPod.showsProgress)
        XCTAssertTrue(BiliPlayerControlLayout.livePiliPod.showsPlaybackToggle)
        XCTAssertTrue(BiliPlayerControlLayout.livePiliPod.isLive)
    }

    func testNarrowEmbeddedTransportReservesTrailingControlsBeforeScrollableShelf() {
        // A 560pt player has 520pt of transport space after its 20pt side insets.
        // Four tabs (including a longer chapter label) are wider than the slot.
        let placement = PlayerEmbeddedTransportPlacement.resolve(width: 520,
            leadingIdeal: 360, trailingIdeal: 242, minimumLeading: 44, spacing: 8)
        XCTAssertEqual(placement.trailingWidth, 242)
        XCTAssertEqual(placement.trailingLeading, 278)
        XCTAssertEqual(placement.leadingWidth, 270)
        XCTAssertGreaterThanOrEqual(placement.trailingLeading - placement.leadingWidth, 8)
        XCTAssertEqual(placement.gapWidth, 0)
    }

    func testEmbeddedTransportShelfKeepsNaturalWidthWhenThereIsRoom() {
        let placement = PlayerEmbeddedTransportPlacement.resolve(width: 900,
            leadingIdeal: 360, trailingIdeal: 242, minimumLeading: 44, spacing: 8)
        XCTAssertEqual(placement.leadingWidth, 360)
        XCTAssertEqual(placement.trailingWidth, 242)
        XCTAssertEqual(placement.gapWidth, 282)
        XCTAssertEqual(placement.trailingLeading, 658)
    }

    func testEveryOrdinaryEmbeddedCanvasKeepsEdgePlacementIndependentOfDensity() {
        for width: CGFloat in [320, 375, 390, 430, 479, 480, 559, 560, 744, 1024] {
            let spec = PlayerControlBarLayoutPolicy.resolve(containerWidth: width,
                isFullscreen: false, isPad: true)
            var metrics = PlayerNativeControlMetrics.adaptive(for: CGSize(width: width, height: 300))
            let inset = metrics.horizontalEdgeInset
            metrics.configureEmbeddedTransport(containerWidth: width, leadingPad: inset,
                trailingPad: inset, isPresentedFullscreen: false)
            XCTAssertTrue(metrics.alignsEmbeddedTransportToContainer, "width=\(width)")
            XCTAssertEqual(metrics.embeddedTransportContentWidth, width - inset * 2)
            XCTAssertNil(metrics.maxTransportChromeWidth)
            // Density still decides which actions belong in the row, never its anchoring.
            XCTAssertEqual(spec.mode, width < 560 ? .compactInline : .wideEmbedded)
            XCTAssertTrue(spec.showsDanmakuToggle)
            XCTAssertTrue(spec.showsInlineQualityOnTrailing)
        }
    }

    func testCompactPlayerHasSpaceForExistingPlayAndTrailingActions() {
        // A compact 375-point player has a 44-point play target and a
        // four-action right cluster (quality + danmaku + portrait + fullscreen).
        let placement = PlayerEmbeddedTransportPlacement.resolve(width: 343,
            leadingIdeal: 44, trailingIdeal: 232, minimumLeading: 44, spacing: 8)
        XCTAssertEqual(placement.leadingWidth, 44)
        XCTAssertEqual(placement.trailingWidth, 232)
        XCTAssertEqual(placement.trailingLeading, 111)
        XCTAssertGreaterThanOrEqual(placement.trailingLeading - placement.leadingWidth, 8)
    }

    func testNarrowLongQualityTitleKeeps44PointPlayTargetAndScrollableTrailingSlot() {
        // 320pt canvas minus two 16pt insets. A long intrinsic quality label
        // and other controls can exceed the remaining space without shrinking
        // the play target's 44pt hit region.
        let naturalTrailing = CGFloat(3 * 44 + 112 + 3 * 12)
        let narrow = PlayerEmbeddedTransportPlacement.resolve(width: 288,
            leadingIdeal: 32, trailingIdeal: naturalTrailing, minimumLeading: 44, spacing: 8)
        XCTAssertEqual(narrow.leadingWidth, 44)
        XCTAssertEqual(narrow.trailingWidth, 236)
        XCTAssertEqual(narrow.trailingLeading, 52)
        XCTAssertLessThan(narrow.trailingWidth, naturalTrailing) // ViewThatFits must use scroll viewport
        XCTAssertEqual(narrow.trailingLeading - narrow.leadingWidth, 8)
        XCTAssertEqual(narrow.gapWidth, 0)
        let wide = PlayerEmbeddedTransportPlacement.resolve(width: 520,
            leadingIdeal: 32, trailingIdeal: naturalTrailing, minimumLeading: 44, spacing: 8)
        XCTAssertEqual(wide.leadingWidth, 44)
        XCTAssertEqual(wide.trailingWidth, naturalTrailing) // natural-width candidate still fits
        XCTAssertEqual(wide.trailingLeading + wide.trailingWidth, 520)
        XCTAssertGreaterThan(wide.gapWidth, 0)
    }

    @MainActor
    func testEmbeddedReactivationDoesNotReuseFullscreenSnapshotOrStaleCanvas() {
        let rotation = PlaybackRotationCoordinator()
        rotation.activate(isLandscape: true)
        let staleRender = BiliPlayerViewConfiguration(fullscreenMode: .landscape(.landscapeRight))
        rotation.activate(isLandscape: false)
        XCTAssertTrue(staleRender.isFullscreenActive)
        // Pause/scene changes and provisional zero geometry must not select the
        // intrinsically centered legacy row, nor retain the previous width.
        var metrics = PlayerNativeControlMetrics.portrait
        for width: CGFloat in [744, 0, .nan, 430, 960] {
            metrics.configureEmbeddedTransport(containerWidth: width, leadingPad: 20,
                trailingPad: 20, isPresentedFullscreen: rotation.chromeLandscape || rotation.isPortraitFullscreen)
            XCTAssertTrue(metrics.alignsEmbeddedTransportToContainer)
            XCTAssertNil(metrics.maxTransportChromeWidth)
            if width.isFinite && width > 40 {
                XCTAssertEqual(metrics.embeddedTransportContentWidth, width - 40)
            } else {
                XCTAssertNil(metrics.embeddedTransportContentWidth)
            }
        }
    }

    func testSpecialPresentationsKeepExistingNonEmbeddedChrome() {
        for flags in [(true, false, false, false), (false, true, false, false),
                      (false, false, true, false), (false, false, false, true)] {
            var metrics = PlayerNativeControlMetrics.landscape
            metrics.configureEmbeddedTransport(containerWidth: 1000, leadingPad: 20, trailingPad: 20,
                isPresentedFullscreen: flags.0, isAudioOnly: flags.1, isPortraitFeed: flags.2, isLive: flags.3)
            XCTAssertFalse(metrics.alignsEmbeddedTransportToContainer)
            XCTAssertNil(metrics.embeddedTransportContentWidth)
            XCTAssertEqual(metrics.maxTransportChromeWidth, metrics.maxChromeWidth)
        }
    }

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

    func testIPhoneInlineTransportUsesSameExplicitCanvasEdgesWhenControlsFit() throws {
        for width: CGFloat in [320, 375, 390, 414, 430, 440] {
            let small = width < 414
            let inset: CGFloat = small ? 16 : 20
            let controlHeight: CGFloat = small ? 32 : 34
            let qualityWidth: CGFloat = small ? 68 : 112
            let spacing: CGFloat = small ? 12 : 10
            var metrics = PlayerNativeControlMetrics.portrait
            metrics.configureEmbeddedTransport(containerWidth: width, leadingPad: inset, trailingPad: inset,
                isPresentedFullscreen: false)
            XCTAssertTrue(metrics.alignsEmbeddedTransportToContainer, "width=\(width)")
            let available = try XCTUnwrap(metrics.embeddedTransportContentWidth)
            XCTAssertEqual(available, width - inset * 2, accuracy: 0.001)
            let leadingTarget = max(44, controlHeight)
            let trailing = 3 * controlHeight + qualityWidth + 3 * spacing
            let placement = PlayerEmbeddedTransportPlacement.resolve(width: available,
                leadingIdeal: controlHeight, trailingIdeal: trailing, minimumLeading: leadingTarget, spacing: spacing)
            let expectedTrailing = min(trailing, max(0, available - spacing - leadingTarget))
            XCTAssertEqual(placement.leadingWidth, min(leadingTarget, max(0, available - spacing - expectedTrailing)), accuracy: 0.001)
            XCTAssertEqual(placement.trailingWidth, expectedTrailing, accuracy: 0.001)
            XCTAssertEqual(placement.trailingLeading + placement.trailingWidth, available, accuracy: 0.001)
            XCTAssertGreaterThanOrEqual(placement.trailingLeading - placement.leadingWidth, min(spacing, available) - 0.001)
        }
    }

    func testInlineEdgeGroupsKeepChapterAndOptionalControlsWithinActualSafeWidth() throws {
        for width: CGFloat in [320, 375, 390, 430] {
            let small = width < 414
            let h: CGFloat = small ? 32 : 34
            let quality: CGFloat = small ? 68 : 112
            let outerSpacing: CGFloat = small ? 12 : 10
            for extraInset: CGFloat in [0, 8, 28] {
                let baseInset: CGFloat = small ? 16 : 20
                var metrics = PlayerNativeControlMetrics.portrait
                metrics.configureEmbeddedTransport(containerWidth: width, leadingPad: baseInset + extraInset,
                    trailingPad: baseInset, isPresentedFullscreen: false)
                XCTAssertTrue(metrics.alignsEmbeddedTransportToContainer, "width=\(width) extra=\(extraInset)")
                let available = try XCTUnwrap(metrics.embeddedTransportContentWidth)
                XCTAssertEqual(available, width - 2 * baseInset - extraInset, accuracy: 0.001)
                let leadingTarget = max(44, h)
                for hasDanmaku in [false, true] {
                    for hasQuality in [false, true] {
                        for hasEntry in [false, true] {
                            let rowSpacing = PlayerPortraitFeedEntryLayoutPolicy.rowSpacing(
                                controlSpacing: outerSpacing, showsEntry: hasEntry)
                            let accessoryWidths = [hasDanmaku ? h : nil, hasQuality ? quality : nil].compactMap { $0 }
                            let accessoryWidth = accessoryWidths.reduce(0, +)
                                + CGFloat(max(0, accessoryWidths.count - 1)) * min(outerSpacing, 8)
                            let fixedGroupCount = 2 + (hasEntry ? 1 : 0) + (accessoryWidths.isEmpty ? 0 : 1)
                            let reserved = h * CGFloat(2 + (hasEntry ? 1 : 0)) + accessoryWidth
                            let trailing = reserved - h + CGFloat(fixedGroupCount - 2) * rowSpacing
                            for hasChapter in [false, true] {
                                var leading = leadingTarget
                                if hasChapter, case .controlsRow(let chip) = VideoChapterBottomPlacementPolicy.resolve(
                                    availableWidth: available, reservedWidth: reserved, spacing: rowSpacing,
                                    reservedGroups: fixedGroupCount) {
                                    leading = max(leadingTarget, h + rowSpacing + chip)
                                }
                                let result = PlayerEmbeddedTransportPlacement.resolve(width: available, leadingIdeal: leading,
                                    trailingIdeal: trailing, minimumLeading: leadingTarget, spacing: rowSpacing)
                                let gapMinimum = min(rowSpacing, available)
                                let expectedTrailing = min(trailing, max(0, available - gapMinimum - leadingTarget))
                                let expectedLeading = min(leading, max(0, available - gapMinimum - expectedTrailing))
                                XCTAssertEqual(result.leadingWidth, expectedLeading, accuracy: 0.001)
                                XCTAssertEqual(result.trailingWidth, expectedTrailing, accuracy: 0.001)
                                XCTAssertEqual(result.trailingLeading + result.trailingWidth, available, accuracy: 0.001)
                                XCTAssertGreaterThanOrEqual(result.trailingLeading - result.leadingWidth, gapMinimum - 0.001)
                                XCTAssertGreaterThanOrEqual(result.trailingLeading, result.leadingWidth - 0.001)
                                XCTAssertGreaterThanOrEqual(result.leadingWidth, min(leadingTarget, available) - 0.001)
                                XCTAssertGreaterThanOrEqual(result.gapWidth, 0)
                            }
                        }
                    }
                }
            }
        }
    }

    func testPhoneNarrowBudgetAndNonEmbeddedModesPreservePriorLayout() {
        func configure(width: CGFloat = 440, leadingPad: CGFloat = 20, trailingPad: CGFloat = 20,
            fullscreen: Bool = false, audio: Bool = false, feed: Bool = false, live: Bool = false)
            -> PlayerNativeControlMetrics {
            var metrics = PlayerNativeControlMetrics.portrait
            metrics.configureEmbeddedTransport(containerWidth: width, leadingPad: leadingPad,
                trailingPad: trailingPad, isPresentedFullscreen: fullscreen,
                isAudioOnly: audio, isPortraitFeed: feed, isLive: live)
            return metrics
        }
        let wide = configure(width: 440)
        XCTAssertTrue(wide.alignsEmbeddedTransportToContainer)
        XCTAssertEqual(wide.embeddedTransportContentWidth, 400)
        let narrow = configure(width: 200)
        XCTAssertTrue(narrow.alignsEmbeddedTransportToContainer)
        XCTAssertEqual(narrow.embeddedTransportContentWidth, 160)
        let overflow = PlayerEmbeddedTransportPlacement.resolve(width: 160, leadingIdeal: 34,
            trailingIdeal: 244, minimumLeading: 44, spacing: 10)
        XCTAssertEqual(overflow.leadingWidth, 44, accuracy: 0.001)
        XCTAssertEqual(overflow.trailingWidth, 106, accuracy: 0.001)
        XCTAssertEqual(overflow.trailingLeading + overflow.trailingWidth, 160, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(overflow.trailingLeading - overflow.leadingWidth, 10 - 0.001)
        for invalid: CGFloat in [40, 0, -10, .nan, .infinity] {
            let m = configure(width: invalid)
            XCTAssertTrue(m.alignsEmbeddedTransportToContainer, "invalid=\(invalid)")
            XCTAssertNil(m.embeddedTransportContentWidth, "invalid=\(invalid)")
        }
        let badPad = configure(width: 440, leadingPad: .nan)
        XCTAssertTrue(badPad.alignsEmbeddedTransportToContainer)
        XCTAssertNil(badPad.embeddedTransportContentWidth)
        for special in [configure(fullscreen: true), configure(audio: true),
                        configure(feed: true), configure(live: true)] {
            XCTAssertFalse(special.alignsEmbeddedTransportToContainer)
            XCTAssertNil(special.embeddedTransportContentWidth)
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

    func testWideLandscapeFullscreenPinsBothButtonsToMeasuredWindowEdges() throws {
        for width: CGFloat in [744, 1024, 1376] {
            XCTAssertTrue(PlayerNativeControlMetrics.shouldAlignWideLandscapeFullscreen(containerWidth: width,
                isLandscapeFullscreen: true, isRegularWidth: true, isPad: true))
            var metrics = PlayerNativeControlMetrics.landscape
            // Include different leading and trailing actual safe insets in the
            // same shared outer padding accounting used by the UIKit overlay.
            metrics.configureEmbeddedTransport(containerWidth: width, leadingPad: 32 + 18, trailingPad: 32 + 4,
                isPresentedFullscreen: true, alignsWideLandscapeFullscreen: true)
            XCTAssertTrue(metrics.alignsEmbeddedTransportToContainer)
            XCTAssertNil(metrics.maxTransportChromeWidth)
            let available = try XCTUnwrap(metrics.embeddedTransportContentWidth)
            XCTAssertEqual(available, width - 86, accuracy: 0.001)
            let placement = PlayerEmbeddedTransportPlacement.resolve(width: available,
                leadingIdeal: 180, trailingIdeal: 280, minimumLeading: 44, spacing: 8)
            XCTAssertEqual(placement.trailingLeading + placement.trailingWidth, available, accuracy: 0.001)
            XCTAssertGreaterThanOrEqual(placement.leadingWidth, 44)
            XCTAssertGreaterThanOrEqual(placement.trailingLeading - placement.leadingWidth, 8)
            // Missing geometry cannot bring the old centered row back.
            metrics.configureEmbeddedTransport(containerWidth: 0, leadingPad: 50, trailingPad: 36,
                isPresentedFullscreen: true, alignsWideLandscapeFullscreen: true)
            XCTAssertTrue(metrics.alignsEmbeddedTransportToContainer)
            XCTAssertNil(metrics.embeddedTransportContentWidth)
        }
        XCTAssertTrue(PlayerNativeControlMetrics.shouldAlignWideLandscapeFullscreen(containerWidth: 0,
            isLandscapeFullscreen: true, isRegularWidth: true, isPad: true))
        // Preserve compact phone fullscreen, portrait full-screen/feed, audio, live and desktop defaults.
        XCTAssertFalse(PlayerNativeControlMetrics.shouldAlignWideLandscapeFullscreen(containerWidth: 956,
            isLandscapeFullscreen: true, isRegularWidth: false, isPad: false))
        XCTAssertFalse(PlayerNativeControlMetrics.shouldAlignWideLandscapeFullscreen(containerWidth: 1024,
            isLandscapeFullscreen: false, isRegularWidth: true, isPad: true))
        XCTAssertFalse(PlayerNativeControlMetrics.shouldAlignWideLandscapeFullscreen(containerWidth: 500,
            isLandscapeFullscreen: true, isRegularWidth: false, isPad: true))
        for flags in [(true, false, false), (false, true, false), (false, false, true)] {
            var metrics = PlayerNativeControlMetrics.landscape
            metrics.configureEmbeddedTransport(containerWidth: 1024, leadingPad: 32, trailingPad: 32,
                isPresentedFullscreen: true, isAudioOnly: flags.0, isPortraitFeed: flags.1, isLive: flags.2,
                alignsWideLandscapeFullscreen: true)
            XCTAssertFalse(metrics.alignsEmbeddedTransportToContainer)
            XCTAssertNil(metrics.embeddedTransportContentWidth)
            XCTAssertEqual(metrics.maxChromeWidth, 960)
        }
    }
}
