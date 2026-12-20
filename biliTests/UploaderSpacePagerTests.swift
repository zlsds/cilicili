import CoreGraphics
import Foundation
import XCTest

@testable import bili

final class UploaderSpacePagerTests: XCTestCase {
    func testSectionsDifferForOtherAndOwnSpace() {
        XCTAssertEqual(
            UploaderSpacePagerPolicy.sections(isOwnSpace: false),
            [.home, .dynamics, .videos])
        XCTAssertEqual(
            UploaderSpacePagerPolicy.sections(isOwnSpace: true),
            [.home, .dynamics, .videos, .favorites, .bangumi])
    }

    func testResolvedSelectionPreservesValidAndFallsBackWhenTabsShrink() {
        let otherSections = UploaderSpacePagerPolicy.sections(isOwnSpace: false)
        let ownSections = UploaderSpacePagerPolicy.sections(isOwnSpace: true)

        XCTAssertEqual(
            UploaderSpacePagerPolicy.resolvedSelection(current: .videos, available: otherSections),
            .videos)
        XCTAssertEqual(
            UploaderSpacePagerPolicy.resolvedSelection(current: .favorites, available: ownSections),
            .favorites)
        XCTAssertEqual(
            UploaderSpacePagerPolicy.resolvedSelection(current: .favorites, available: otherSections),
            .home)
        XCTAssertEqual(
            UploaderSpacePagerPolicy.resolvedSelection(current: .bangumi, available: otherSections),
            .home)
        XCTAssertEqual(
            UploaderSpacePagerPolicy.resolvedSelection(current: .videos, available: [.dynamics, .videos]),
            .videos)
        XCTAssertEqual(
            UploaderSpacePagerPolicy.resolvedSelection(current: .home, available: [.dynamics, .videos]),
            .dynamics)
        XCTAssertEqual(
            UploaderSpacePagerPolicy.resolvedSelection(current: .videos, available: []),
            .home)
    }

    func testIndexLookupAndProgressClamping() {
        let ownSections = UploaderSpacePagerPolicy.sections(isOwnSpace: true)
        XCTAssertEqual(UploaderSpacePagerPolicy.index(of: .home, in: ownSections), 0)
        XCTAssertEqual(UploaderSpacePagerPolicy.index(of: .favorites, in: ownSections), 3)
        XCTAssertEqual(UploaderSpacePagerPolicy.index(of: .bangumi, in: ownSections), 4)
        XCTAssertEqual(UploaderSpacePagerPolicy.index(of: .favorites, in: [.home, .dynamics]), 0)

        XCTAssertEqual(UploaderSpacePagerPolicy.clampedProgress(-0.4, pageCount: 3), 0, accuracy: 0.0001)
        XCTAssertEqual(UploaderSpacePagerPolicy.clampedProgress(1.35, pageCount: 3), 1.35, accuracy: 0.0001)
        XCTAssertEqual(UploaderSpacePagerPolicy.clampedProgress(3.8, pageCount: 3), 2, accuracy: 0.0001)
        XCTAssertEqual(UploaderSpacePagerPolicy.clampedProgress(4.5, pageCount: 5), 4, accuracy: 0.0001)
        XCTAssertEqual(UploaderSpacePagerPolicy.clampedProgress(.nan, pageCount: 5), 0)
        XCTAssertEqual(UploaderSpacePagerPolicy.clampedProgress(.infinity, pageCount: 5), 0)
        XCTAssertEqual(UploaderSpacePagerPolicy.clampedProgress(-.infinity, pageCount: 5), 0)
        XCTAssertEqual(UploaderSpacePagerPolicy.clampedProgress(2, pageCount: 1), 0)
        XCTAssertEqual(UploaderSpacePagerPolicy.clampedProgress(2, pageCount: 0), 0)

        XCTAssertEqual(UploaderSpacePagerPolicy.clampedIndex(for: -0.2, pageCount: 3), 0)
        XCTAssertEqual(UploaderSpacePagerPolicy.clampedIndex(for: 0.49, pageCount: 3), 0)
        XCTAssertEqual(UploaderSpacePagerPolicy.clampedIndex(for: 0.50, pageCount: 3), 1)
        XCTAssertEqual(UploaderSpacePagerPolicy.clampedIndex(for: 3.6, pageCount: 5), 4)
        XCTAssertEqual(UploaderSpacePagerPolicy.clampedIndex(for: 9.0, pageCount: 5), 4)
        XCTAssertEqual(UploaderSpacePagerPolicy.clampedIndex(for: .nan, pageCount: 5), 0)
    }

    @MainActor func testPagerMotionTracksSpaceSwipeAndResetsOnOwnerChange() {
        let motion = PagerIndicatorMotion()
        motion.update(0.49)
        XCTAssertEqual(motion.nearestIndex, 0)

        motion.update(0.50)
        XCTAssertEqual(motion.nearestIndex, 1)

        let ownSections = UploaderSpacePagerPolicy.sections(isOwnSpace: true)
        motion.update(UploaderSpacePagerPolicy.clampedProgress(4.4, pageCount: ownSections.count))
        XCTAssertEqual(motion.progress, 4.0, accuracy: 0.0001)
        XCTAssertEqual(motion.nearestIndex, 4)

        let tabFrames: [Int: CGRect] = [
            0: CGRect(x: 16, y: 0, width: 54, height: 44),   // midX = 43
            1: CGRect(x: 74, y: 0, width: 54, height: 44),   // midX = 101
            2: CGRect(x: 132, y: 0, width: 54, height: 44),  // midX = 159
            3: CGRect(x: 190, y: 0, width: 54, height: 44),  // midX = 217
            4: CGRect(x: 248, y: 0, width: 54, height: 44),  // midX = 275
        ]
        motion.update(2.5)
        XCTAssertEqual(
            PagerIndicatorLayoutPolicy.interpolatedCenterX(progress: motion.progress, frames: tabFrames) ?? -1,
            188,
            accuracy: 0.001)

        motion.reset(to: 0)
        XCTAssertEqual(motion.progress, 0)
        XCTAssertEqual(motion.nearestIndex, 0)
        XCTAssertEqual(
            PagerIndicatorLayoutPolicy.interpolatedCenterX(progress: motion.progress, frames: tabFrames) ?? -1,
            43,
            accuracy: 0.001)
    }

    func testRetainedPagerDeckMountRulesForSpaceSections() {
        let otherSections = UploaderSpacePagerPolicy.sections(isOwnSpace: false)
        XCTAssertTrue(
            RetainedPagerDeckPolicy.shouldMount(
                .home, selection: .home, visited: [.home], center: .home, in: otherSections))
        XCTAssertTrue(
            RetainedPagerDeckPolicy.shouldMount(
                .dynamics, selection: .home, visited: [.home], center: .home, in: otherSections))
        XCTAssertFalse(
            RetainedPagerDeckPolicy.shouldMount(
                .videos, selection: .home, visited: [.home], center: .home, in: otherSections))
        XCTAssertEqual(
            RetainedPagerDeckPolicy.idleCommitSelection(
                isIdle: true, scrolled: UploaderSpaceSection.videos, selection: UploaderSpaceSection.home),
            .videos)

        let ownSections = UploaderSpacePagerPolicy.sections(isOwnSpace: true)
        XCTAssertTrue(
            RetainedPagerDeckPolicy.shouldMount(
                .favorites, selection: .bangumi, visited: [.home, .bangumi], center: .bangumi, in: ownSections))
        XCTAssertFalse(
            RetainedPagerDeckPolicy.shouldMount(
                .dynamics, selection: .bangumi, visited: [.home, .bangumi], center: .bangumi, in: ownSections))
    }
}
