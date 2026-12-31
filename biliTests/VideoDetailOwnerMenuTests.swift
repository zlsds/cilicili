import XCTest

@testable import bili

@MainActor final class VideoDetailOwnerMenuTests: XCTestCase {
    func testRetiredExperimentPreferenceIsRemovedForEitherValue() {
        for enabled in [false, true] {
            let suite = "owner-menu-tests.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let key = "cc.bili.experimental.videoDetailOwnerMenu.v1"
            defaults.set(enabled, forKey: key)
            _ = LibraryStore(userDefaults: defaults)
            XCTAssertNil(defaults.object(forKey: key))
        }
    }
    func testActionStripUsesCompactLeftAlignedGeometryWithoutOverflow() {
        let widths: [CGFloat] = [160, 220, 226, 240, 320, 390, 768]
        for width in widths {
            let layout = VideoDetailActionStripLayout(contentWidth: width)
            XCTAssertEqual(layout.avatarColumnWidth, layout.columnWidth)
            XCTAssertLessThanOrEqual(layout.contentGroupWidth, width + 0.001)
            XCTAssertGreaterThan(layout.columnWidth, 0)
            XCTAssertEqual(layout.avatarActionSpacing, layout.actionSpacing, accuracy: 0.001)
            if width >= 220 { XCTAssertEqual(layout.contentGroupWidth, width, accuracy: 0.001) }
        }
        let wideLayout = VideoDetailActionStripLayout(contentWidth: 390)
        XCTAssertEqual(wideLayout.avatarActionSpacing, 42.5, accuracy: 0.001)
        XCTAssertEqual(wideLayout.actionSpacing, 42.5, accuracy: 0.001)
        XCTAssertEqual(wideLayout.contentGroupWidth, wideLayout.contentWidth, accuracy: 0.001)
    }
    func testVideoDetailInfoPresentationSplitsOwnerNameAndFormatsDotMetadata() {
        let store = VideoDetailDescriptionRenderStore()
        var snapshot = VideoDetailDescriptionRenderSnapshot()
        snapshot.titleText = "8K 电影机实测"
        snapshot.owner = VideoOwner(mid: 1, name: "  影视飓风 ", face: nil)
        snapshot.viewCountText = "128.4万"
        snapshot.publishDateText = "11-28"
        snapshot.descriptionText = "第一行简介\n第二行简介"
        store.update(snapshot)
        let collapsed = VideoDetailInfoPresentation(store: store, isExpanded: false)
        XCTAssertTrue(collapsed.hasDescriptionContent)
        XCTAssertEqual(collapsed.ownerName, "影视飓风")
        XCTAssertEqual(collapsed.detailMetadataText, "128.4万观看 · 11-28")
        XCTAssertEqual(collapsed.metadataText, "影视飓风 · 128.4万观看 · 11-28")
        let expanded = VideoDetailInfoPresentation(store: store, isExpanded: true)
        XCTAssertTrue(expanded.hasDescriptionContent)
        XCTAssertEqual(expanded.ownerName, "影视飓风")
        XCTAssertEqual(expanded.detailMetadataText, "128.4万观看 · 11-28")
        XCTAssertEqual(expanded.metadataText, "影视飓风 · 128.4万观看 · 11-28")
    }
    func testCollapsedInfoTitleUsesTwoLinesAndExpandButtonPolicy() {
        XCTAssertEqual(VideoDetailInfoTitleText.resolvedLineLimit(isExpanded: false), 2)
        XCTAssertNil(VideoDetailInfoTitleText.resolvedLineLimit(isExpanded: true))
        let store = VideoDetailDescriptionRenderStore()
        var withDescription = VideoDetailDescriptionRenderSnapshot()
        withDescription.titleText = "短标题"
        withDescription.descriptionText = "这里是视频简介"
        store.update(withDescription)
        let presentationWithDescription = VideoDetailInfoPresentation(store: store, isExpanded: false)
        XCTAssertTrue(
            VideoDetailResolvedInfoContent.canToggleExpansion(
                allowsCollapse: true, presentation: presentationWithDescription))
        XCTAssertFalse(
            VideoDetailResolvedInfoContent.canToggleExpansion(
                allowsCollapse: false, presentation: presentationWithDescription))
        var longTitleNoDescription = VideoDetailDescriptionRenderSnapshot()
        longTitleNoDescription.titleText = "这是一个超过十二个字符的长标题测试文本"
        longTitleNoDescription.descriptionText = "这个视频暂时没有简介。"
        store.update(longTitleNoDescription)
        let presentationLongTitle = VideoDetailInfoPresentation(store: store, isExpanded: false)
        XCTAssertFalse(presentationLongTitle.hasDescriptionContent)
        XCTAssertFalse(
            VideoDetailResolvedInfoContent.canToggleExpansion(
                allowsCollapse: true, presentation: presentationLongTitle, isTitleTruncated: false))
        XCTAssertTrue(
            VideoDetailResolvedInfoContent.canToggleExpansion(
                allowsCollapse: true, presentation: presentationLongTitle, isTitleTruncated: true))
        let font = UIFont.preferredFont(forTextStyle: .headline)
        XCTAssertFalse(
            VideoDetailResolvedInfoContent.isTitleTruncated("小米 18 Pro 深度评测", availableWidth: 350, font: font))
        XCTAssertTrue(
            VideoDetailResolvedInfoContent.isTitleTruncated(
                String(repeating: "超长标题实测折行验证", count: 8), availableWidth: 350, font: font))
        var shortTitleNoDescription = VideoDetailDescriptionRenderSnapshot()
        shortTitleNoDescription.titleText = "简短标题"
        shortTitleNoDescription.descriptionText = ""
        store.update(shortTitleNoDescription)
        let presentationShort = VideoDetailInfoPresentation(store: store, isExpanded: false)
        XCTAssertFalse(
            VideoDetailResolvedInfoContent.canToggleExpansion(allowsCollapse: true, presentation: presentationShort))
    }
    @MainActor func testRelatedArtworkPrefetchSpecMatchesRelatedRowDimensionsAndRuntimeSettingsMirrorLibrary() {
        let spec = VideoDetailViewModel.relatedArtworkPrefetchSpec(
            layoutWidth: 390, displayScale: 3, prefersConservativePlayback: false)
        XCTAssertEqual(spec.maximumPixelLength, VideoDetailRelatedStyle.standardCoverMaximumPixelLength)
        let expectedSize = VideoDetailRelatedListLayout(layoutWidth: 390).coverSize
        XCTAssertEqual(spec.coverSize, expectedSize)
        XCTAssertEqual(
            spec.targetPixelSize,
            String.biliThumbnailMaxPixelSide(
                fitting: expectedSize, scale: 3,
                maximumPixelLength: VideoDetailRelatedStyle.standardCoverMaximumPixelLength))
        let library = LibraryStore(userDefaults: UserDefaults(suiteName: #function)!)
        let runtime = VideoDetailRuntimeSettingsStore()
        runtime.bind(library)
        XCTAssertEqual(runtime.usesCustomPlaybackControlsOverlay, library.usesCustomPlaybackControlsOverlay)
        XCTAssertEqual(runtime.commentBodyCollapseLineLimit, library.commentBodyCollapseLineLimit)
        XCTAssertEqual(runtime.commentInlineReplyExpandThreshold, library.commentInlineReplyExpandThreshold)
    }

    func testJointSubmissionStaffDecodingMergingAndPresentation() throws {
        let json = """
        {
            "aid": 123456,
            "bvid": "BV1xx411c7mD",
            "title": "联合创作测试视频",
            "owner": { "mid": 1001, "name": "主创UP" },
            "staff": [
                { "mid": 1001, "title": "UP主", "name": "主创UP", "follower": 250000, "label_style": 0 },
                { "mid": 1002, "title": "剪辑", "name": "协作者B", "follower": 42000, "label_style": 0 },
                { "mid": 0, "title": "无效", "name": "" }
            ]
        }
        """
        let decoded = try JSONDecoder().decode(VideoItem.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.effectiveStaffMembers.count, 2)
        XCTAssertTrue(decoded.isJointSubmission)
        XCTAssertEqual(decoded.effectiveStaffMembers[0].displayRole, "UP主")
        XCTAssertEqual(decoded.effectiveStaffMembers[1].displayRole, "剪辑")
        XCTAssertEqual(decoded.effectiveStaffMembers[1].owner.mid, 1002)

        let seed = VideoItem(
            bvid: "BV1xx411c7mD", aid: 123456, title: "联合创作测试视频",
            pic: nil, desc: nil, duration: nil, pubdate: nil,
            owner: nil, stat: nil, cid: nil, pages: nil, dimension: nil)
        let merged = seed.mergingFilledValues(from: decoded)
        XCTAssertEqual(merged.effectiveStaffMembers.count, 2)
        let statUpdated = merged.updatingStat(VideoStat(view: 1000, danmaku: 50, reply: 10, like: 80, coin: 30, favorite: 20))
        XCTAssertEqual(statUpdated.effectiveStaffMembers.count, 2)

        let store = VideoDetailDescriptionRenderStore()
        var snapshot = VideoDetailDescriptionRenderSnapshot()
        snapshot.titleText = decoded.title
        snapshot.owner = decoded.owner
        snapshot.staff = decoded.effectiveStaffMembers
        snapshot.viewCountText = "1000"
        snapshot.publishDateText = "12-22"
        store.update(snapshot)
        let presentation = VideoDetailInfoPresentation(store: store, isExpanded: false)
        XCTAssertEqual(presentation.ownerName, "主创UP")
        XCTAssertEqual(presentation.ownerSummaryText, "主创UP 等2人")
        XCTAssertEqual(presentation.metadataText, "主创UP 等2人 · 1000观看 · 12-22")

        let invalidLeadingJSON = """
        {
            "aid": 123457,
            "bvid": "BV1xx411c7mE",
            "title": "前导空对象联合投稿",
            "owner": { "mid": 1, "name": "A" },
            "staff": [
                {},
                { "mid": 1, "name": "A" },
                "bad-entry",
                { "mid": 2, "title": "后期", "name": "B" }
            ]
        }
        """
        let leadingDecoded = try JSONDecoder().decode(VideoItem.self, from: Data(invalidLeadingJSON.utf8))
        XCTAssertEqual(leadingDecoded.effectiveStaffMembers.map(\.mid), [1, 2])
        XCTAssertEqual(leadingDecoded.effectiveStaffMembers.map(\.name), ["A", "B"])

        let twoElementJSON = """
        {
            "aid": 123458,
            "bvid": "BV1xx411c7mF",
            "title": "最小空对象复现",
            "staff": [
                {},
                { "mid": 1, "name": "A" }
            ]
        }
        """
        let twoElementDecoded = try JSONDecoder().decode(VideoItem.self, from: Data(twoElementJSON.utf8))
        XCTAssertEqual(twoElementDecoded.staff?.map(\.mid), [1])
        XCTAssertEqual(twoElementDecoded.staff?.map(\.name), ["A"])
        XCTAssertFalse(twoElementDecoded.isJointSubmission)
    }
}
