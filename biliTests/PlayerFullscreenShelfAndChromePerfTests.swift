import XCTest
@testable import bili

final class PlayerFullscreenShelfAndChromePerfTests: XCTestCase {
    private func makeVideo(bvid: String = "BV1test", cid: Int? = nil, pgcEpisodeID: Int? = nil) -> VideoItem {
        VideoItem(
            bvid: bvid, aid: 1, title: "Test Video", pic: nil, desc: nil, duration: 120,
            pubdate: nil, owner: nil, stat: nil, cid: cid, pages: nil, dimension: nil,
            pgcSeasonID: pgcEpisodeID == nil ? nil : 10, pgcEpisodeID: pgcEpisodeID, ugcSeason: nil)
    }

    private func makePage(cid: Int, page: Int) -> VideoPage {
        VideoPage(cid: cid, page: page, part: "P\(page)", duration: 60)
    }

    func testShelfRemovesInlineCloseButtonAndCollapsesPlaySlotWhenExpanded() {
        XCTAssertFalse(PlayerShelfTabAlignmentPolicy.showsInlineCloseButton)
        XCTAssertEqual(
            PlayerShelfTabAlignmentPolicy.collapsedPlaySlotWidth(showsPlay: true, controlHeight: 36, spacing: 8),
            44)
        XCTAssertEqual(
            PlayerShelfTabAlignmentPolicy.collapsedPlaySlotWidth(showsPlay: false, controlHeight: 36, spacing: 8),
            0)
        XCTAssertEqual(
            PlayerShelfTabAlignmentPolicy.resolvedPlaySlotWidth(
                isShelfExpanded: false, showsPlay: true, controlHeight: 36, spacing: 8),
            44)
        XCTAssertEqual(
            PlayerShelfTabAlignmentPolicy.resolvedPlaySlotWidth(
                isShelfExpanded: true, showsPlay: true, controlHeight: 36, spacing: 8),
            0)
        XCTAssertEqual(
            PlayerShelfTabAlignmentPolicy.resolvedPlaySlotWidth(
                isShelfExpanded: true, showsPlay: false, controlHeight: 36, spacing: 8),
            0)
    }

    func testEpisodeIdentityResolvesActivePartWithDetailCIDFallback() {
        let pages = [makePage(cid: 101, page: 1), makePage(cid: 102, page: 2), makePage(cid: 103, page: 3)]
        let detail = makeVideo(bvid: "BV1multi", cid: 102)

        XCTAssertEqual(
            PlayerShelfEpisodeIdentity.current(
                detail: detail, selectedCID: 103, pages: pages, seasonItems: [], pgcItems: []),
            .part(103))
        XCTAssertEqual(
            PlayerShelfEpisodeIdentity.current(
                detail: detail, selectedCID: nil, pages: pages, seasonItems: [], pgcItems: []),
            .part(102))
        XCTAssertTrue(
            PlayerShelfTabAlignmentPolicy.isPageSelected(pageCID: 102, selectedCID: nil, detailCID: 102))
        XCTAssertFalse(
            PlayerShelfTabAlignmentPolicy.isPageSelected(pageCID: 101, selectedCID: nil, detailCID: 102))
        XCTAssertTrue(
            PlayerShelfTabAlignmentPolicy.isPageSelected(pageCID: 103, selectedCID: 103, detailCID: 102))
        XCTAssertNil(
            PlayerShelfEpisodeIdentity.current(
                detail: makeVideo(bvid: "BV1none", cid: nil), selectedCID: 999,
                pages: pages, seasonItems: [], pgcItems: []))
    }

    func testEpisodeIdentityPrioritizesPGCAndCollectionFallback() {
        let pgc1 = makeVideo(bvid: "BV1p1", pgcEpisodeID: 11)
        let pgc2 = makeVideo(bvid: "BV1p2", pgcEpisodeID: 12)
        XCTAssertEqual(
            PlayerShelfEpisodeIdentity.current(
                detail: pgc2, selectedCID: nil, pages: [], seasonItems: [], pgcItems: [pgc1, pgc2]),
            .pgc(12))

        let ep1 = makeVideo(bvid: "BV1s1", cid: 201)
        let ep2 = makeVideo(bvid: "BV1s2", cid: 202)
        XCTAssertEqual(
            PlayerShelfEpisodeIdentity.current(
                detail: ep2, selectedCID: nil, pages: [makePage(cid: 202, page: 1)],
                seasonItems: [ep1, ep2], pgcItems: []),
            .collection("BV1s2"))
    }

    func testFullscreenShelfMotionStateKeepsTransitionsCoherent() {
        var state = FullscreenShelfMotionState()
        XCTAssertEqual(state.phase, .controls)
        XCTAssertFalse(state.controlsLifted)
        XCTAssertFalse(state.isActive)

        state.request(.episodes)
        XCTAssertEqual(state.phase, .opening)
        XCTAssertTrue(state.controlsLifted)
        XCTAssertTrue(state.shelfVisible)
        XCTAssertEqual(state.requestedSection, .episodes)
        XCTAssertEqual(state.displayedSection, .episodes)

        state.complete(.opening)
        XCTAssertEqual(state.phase, .shelf)
        XCTAssertTrue(state.shelfInteractive)

        state.request(.info)
        XCTAssertEqual(state.phase, .switching)
        XCTAssertEqual(state.displayedSection, .info)
        XCTAssertEqual(state.transitionFromSection, .episodes)
        XCTAssertEqual(state.insertionDirection, -1)
        XCTAssertEqual(state.offsetDirection(for: .episodes), 1)
        state.complete(.switching)
        XCTAssertEqual(state.phase, .shelf)
        XCTAssertTrue(state.outgoingSections.isEmpty)

        state.request(nil)
        XCTAssertEqual(state.phase, .closing)
        XCTAssertFalse(state.controlsLifted)
        state.complete(.closing)
        XCTAssertEqual(state.phase, .controls)
        XCTAssertNil(state.displayedSection)
        XCTAssertNil(state.requestedSection)

        state.request(.chapters, immediately: true)
        XCTAssertEqual(state.phase, .shelf)
        XCTAssertEqual(state.displayedSection, .chapters)
        state.request(nil, immediately: true)
        XCTAssertEqual(state.phase, .controls)
    }

    @MainActor func testVisibilityTogglePreservesCoreStateContract() {
        let model = PlayerPlaybackControlsVisibilityModel()
        XCTAssertTrue(model.isVisible)
        XCTAssertEqual(model.opacity, 1)
        XCTAssertTrue(model.acceptsHitTesting)

        model.toggle(showsPlaybackControls: true, isLayoutTransitioning: false)
        XCTAssertEqual(model.opacity, 0)
        XCTAssertFalse(model.acceptsHitTesting)

        model.toggle(showsPlaybackControls: true, isLayoutTransitioning: false)
        XCTAssertTrue(model.isVisible)
        XCTAssertEqual(model.opacity, 1)
        XCTAssertTrue(model.acceptsHitTesting)

        model.hide(animated: false)
        XCTAssertFalse(model.isVisible)
        XCTAssertEqual(model.opacity, 0)
        XCTAssertFalse(model.acceptsHitTesting)
    }
}
