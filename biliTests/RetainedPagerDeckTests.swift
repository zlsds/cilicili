import CoreGraphics
import XCTest

@testable import bili

@MainActor
final class RetainedPagerDeckTests: XCTestCase {
    func testPagerIndicatorMotionIgnoresNonFiniteAndDuplicatesAndFlipsNearestAtHalf() {
        let motion = PagerIndicatorMotion()
        XCTAssertEqual(motion.progress, 0)
        XCTAssertEqual(motion.nearestIndex, 0)

        motion.update(.nan)
        XCTAssertEqual(motion.progress, 0)
        XCTAssertEqual(motion.nearestIndex, 0)

        motion.update(.infinity)
        XCTAssertEqual(motion.progress, 0)
        XCTAssertEqual(motion.nearestIndex, 0)

        motion.update(-.infinity)
        XCTAssertEqual(motion.progress, 0)
        XCTAssertEqual(motion.nearestIndex, 0)

        motion.update(0.49)
        XCTAssertEqual(motion.progress, 0.49, accuracy: 0.0001)
        XCTAssertEqual(motion.nearestIndex, 0)

        motion.update(0.50)
        XCTAssertEqual(motion.progress, 0.50, accuracy: 0.0001)
        XCTAssertEqual(motion.nearestIndex, 1)

        // Duplicate update is a no-op
        motion.update(0.50)
        XCTAssertEqual(motion.progress, 0.50, accuracy: 0.0001)
        XCTAssertEqual(motion.nearestIndex, 1)

        motion.update(1.49)
        XCTAssertEqual(motion.nearestIndex, 1)

        motion.update(1.51)
        XCTAssertEqual(motion.nearestIndex, 2)

        motion.reset(to: 0)
        XCTAssertEqual(motion.progress, 0)
        XCTAssertEqual(motion.nearestIndex, 0)
    }

    func testNeighborAdjacencyAndMountRules() {
        let choices = ["all", "video", "pgc", "article", "up"]

        // Single-item list has no neighbors
        XCTAssertFalse(RetainedPagerDeckPolicy.isAdjacent("only", to: "only", in: ["only"]))

        // Nil center has no neighbors
        XCTAssertFalse(RetainedPagerDeckPolicy.isAdjacent("video", to: nil, in: choices))

        // Leading boundary
        XCTAssertFalse(RetainedPagerDeckPolicy.isAdjacent("all", to: "all", in: choices))
        XCTAssertTrue(RetainedPagerDeckPolicy.isAdjacent("video", to: "all", in: choices))
        XCTAssertFalse(RetainedPagerDeckPolicy.isAdjacent("pgc", to: "all", in: choices))

        // Interior center
        XCTAssertFalse(RetainedPagerDeckPolicy.isAdjacent("all", to: "pgc", in: choices))
        XCTAssertTrue(RetainedPagerDeckPolicy.isAdjacent("video", to: "pgc", in: choices))
        XCTAssertFalse(RetainedPagerDeckPolicy.isAdjacent("pgc", to: "pgc", in: choices))
        XCTAssertTrue(RetainedPagerDeckPolicy.isAdjacent("article", to: "pgc", in: choices))
        XCTAssertFalse(RetainedPagerDeckPolicy.isAdjacent("up", to: "pgc", in: choices))

        // Trailing boundary
        XCTAssertTrue(RetainedPagerDeckPolicy.isAdjacent("article", to: "up", in: choices))
        XCTAssertFalse(RetainedPagerDeckPolicy.isAdjacent("pgc", to: "up", in: choices))

        // shouldMount honors selection, visited, and adjacent-to-center
        let visited: Set<String> = ["all"]
        XCTAssertTrue(
            RetainedPagerDeckPolicy.shouldMount("pgc", selection: "pgc", visited: visited, center: "pgc", in: choices))
        XCTAssertTrue(
            RetainedPagerDeckPolicy.shouldMount("all", selection: "pgc", visited: visited, center: "pgc", in: choices))
        XCTAssertTrue(
            RetainedPagerDeckPolicy.shouldMount(
                "video", selection: "pgc", visited: visited, center: "pgc", in: choices))
        XCTAssertTrue(
            RetainedPagerDeckPolicy.shouldMount(
                "article", selection: "pgc", visited: visited, center: "pgc", in: choices))
        XCTAssertFalse(
            RetainedPagerDeckPolicy.shouldMount("up", selection: "pgc", visited: visited, center: "pgc", in: choices))
    }

    func testCommitAtIdleAndWidthChangeRealignmentThreshold() {
        // Commit occurs ONLY when idle and scrolled differs from selection
        XCTAssertNil(RetainedPagerDeckPolicy.idleCommitSelection(isIdle: false, scrolled: "popular", selection: "recommend"))
        XCTAssertNil(RetainedPagerDeckPolicy.idleCommitSelection(isIdle: true, scrolled: nil, selection: "recommend"))
        XCTAssertNil(
            RetainedPagerDeckPolicy.idleCommitSelection(isIdle: true, scrolled: "recommend", selection: "recommend"))
        XCTAssertEqual(
            RetainedPagerDeckPolicy.idleCommitSelection(isIdle: true, scrolled: "popular", selection: "recommend"),
            "popular")

        // Progress clamping
        XCTAssertEqual(RetainedPagerDeckPolicy.clampedProgress(contentOffsetX: -40, containerWidth: 393, pageCount: 3), 0)
        XCTAssertEqual(
            RetainedPagerDeckPolicy.clampedProgress(contentOffsetX: 393, containerWidth: 393, pageCount: 3), 1,
            accuracy: 0.0001)
        XCTAssertEqual(
            RetainedPagerDeckPolicy.clampedProgress(contentOffsetX: 1200, containerWidth: 393, pageCount: 3), 2,
            accuracy: 0.0001)
        XCTAssertEqual(RetainedPagerDeckPolicy.clampedProgress(contentOffsetX: 200, containerWidth: 0, pageCount: 3), 0)
        XCTAssertEqual(RetainedPagerDeckPolicy.clampedProgress(contentOffsetX: .nan, containerWidth: 393, pageCount: 3), 0)
        XCTAssertEqual(RetainedPagerDeckPolicy.clampedProgress(contentOffsetX: 200, containerWidth: 393, pageCount: 1), 0)

        // Width-change threshold (> 0.5pt, ignores 0 -> W)
        XCTAssertFalse(RetainedPagerDeckPolicy.shouldRealignForWidthChange(previousWidth: 0, newWidth: 393))
        XCTAssertFalse(RetainedPagerDeckPolicy.shouldRealignForWidthChange(previousWidth: 393, newWidth: 0))
        XCTAssertFalse(RetainedPagerDeckPolicy.shouldRealignForWidthChange(previousWidth: 393, newWidth: 393.5))
        XCTAssertTrue(RetainedPagerDeckPolicy.shouldRealignForWidthChange(previousWidth: 393, newWidth: 393.6))
        XCTAssertTrue(RetainedPagerDeckPolicy.shouldRealignForWidthChange(previousWidth: 393, newWidth: 852))
        XCTAssertFalse(RetainedPagerDeckPolicy.shouldRealignForWidthChange(previousWidth: .nan, newWidth: 393))
        XCTAssertFalse(RetainedPagerDeckPolicy.shouldRealignForWidthChange(previousWidth: 393, newWidth: .infinity))
    }

    func testTabBarContentScrollViewBinderEligibilityPolicy() {
        // Accepts vertical feed >= 50% width with content width within bounds + 2pt tolerance
        XCTAssertTrue(
            TabBarContentScrollViewPolicy.isEligibleVerticalFeedScrollView(
                contentWidth: 393, boundsWidth: 393, hostBoundsWidth: 393))
        XCTAssertTrue(
            TabBarContentScrollViewPolicy.isEligibleVerticalFeedScrollView(
                contentWidth: 395, boundsWidth: 393, hostBoundsWidth: 393))
        XCTAssertTrue(
            TabBarContentScrollViewPolicy.isEligibleVerticalFeedScrollView(
                contentWidth: 500, boundsWidth: 500, hostBoundsWidth: 1000))

        // Rejects horizontal pager (contentWidth > boundsWidth + 2)
        XCTAssertFalse(
            TabBarContentScrollViewPolicy.isEligibleVerticalFeedScrollView(
                contentWidth: 786, boundsWidth: 393, hostBoundsWidth: 393))
        XCTAssertFalse(
            TabBarContentScrollViewPolicy.isEligibleVerticalFeedScrollView(
                contentWidth: 395.5, boundsWidth: 393, hostBoundsWidth: 393))

        // Rejects narrow iPad sidebar / avatar rail (< 50% host width)
        XCTAssertFalse(
            TabBarContentScrollViewPolicy.isEligibleVerticalFeedScrollView(
                contentWidth: 216, boundsWidth: 216, hostBoundsWidth: 1024))
        XCTAssertFalse(
            TabBarContentScrollViewPolicy.isEligibleVerticalFeedScrollView(
                contentWidth: 499, boundsWidth: 499, hostBoundsWidth: 1000))

        // Rejects zero and non-finite dimensions
        XCTAssertFalse(
            TabBarContentScrollViewPolicy.isEligibleVerticalFeedScrollView(
                contentWidth: 393, boundsWidth: 0, hostBoundsWidth: 393))
        XCTAssertFalse(
            TabBarContentScrollViewPolicy.isEligibleVerticalFeedScrollView(
                contentWidth: 393, boundsWidth: 393, hostBoundsWidth: 0))
        XCTAssertFalse(
            TabBarContentScrollViewPolicy.isEligibleVerticalFeedScrollView(
                contentWidth: .nan, boundsWidth: 393, hostBoundsWidth: 393))
    }

    func testIndicatorInterpolationAndHomePagerFeedModes() {
        let frames: [Int: CGRect] = [
            0: CGRect(x: 16, y: 0, width: 54, height: 44),   // midX = 43
            1: CGRect(x: 74, y: 0, width: 54, height: 44),   // midX = 101
            2: CGRect(x: 132, y: 0, width: 54, height: 44),  // midX = 159
        ]
        XCTAssertEqual(PagerIndicatorLayoutPolicy.interpolatedCenterX(progress: 0, frames: frames) ?? -1, 43, accuracy: 0.001)
        XCTAssertEqual(PagerIndicatorLayoutPolicy.interpolatedCenterX(progress: 0.5, frames: frames) ?? -1, 72, accuracy: 0.001)
        XCTAssertEqual(PagerIndicatorLayoutPolicy.interpolatedCenterX(progress: 2.5, frames: frames) ?? -1, 159, accuracy: 0.001)
        XCTAssertEqual(PagerIndicatorLayoutPolicy.interpolatedCenterX(progress: -1, frames: frames) ?? -1, 43, accuracy: 0.001)
        XCTAssertNil(PagerIndicatorLayoutPolicy.interpolatedCenterX(progress: .nan, frames: frames))
        XCTAssertNil(PagerIndicatorLayoutPolicy.interpolatedCenterX(progress: 0, frames: [:]))

        XCTAssertEqual(PagerIndicatorLayoutPolicy.capsuleWidth(for: 0, progress: 0), 14, accuracy: 0.001)
        XCTAssertEqual(PagerIndicatorLayoutPolicy.capsuleWidth(for: 0, progress: 0.5), 9.5, accuracy: 0.001)
        XCTAssertEqual(PagerIndicatorLayoutPolicy.capsuleWidth(for: 1, progress: 0), 5, accuracy: 0.001)

        XCTAssertEqual(
            HomePageOption.pagerFeedModes(from: [.recommend, .popular, .live, .portraitStream]),
            [.recommend, .popular])
        XCTAssertEqual(
            HomePageOption.pagerFeedModes(from: [.popular, .recommend]),
            [.popular, .recommend])
        XCTAssertEqual(
            HomePageOption.pagerFeedModes(from: [.recommend, .live]),
            [.recommend])
        XCTAssertEqual(HomePageOption.pagerFeedModes(from: [.live]), [])
    }
}
