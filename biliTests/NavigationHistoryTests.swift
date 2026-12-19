import SwiftUI
import UIKit
import XCTest

@testable import bili

final class NavigationHistoryTests: XCTestCase {
    @MainActor func testActualStackHistoryExcludesCurrentAndOrdersNearestFirst() {
        let (history, navigation, pages) = makeStack(["首页", "A", "B", "C"])
        withExtendedLifetime(navigation) {
            XCTAssertEqual(history.entries.map(\.title), ["B", "A", "首页"])
            XCTAssertEqual(history.entries.map(\.depth), [2, 1, 0])
            XCTAssertEqual(history.entries.map(\.id), [pages[2], pages[1], pages[0]].map(ObjectIdentifier.init))
        }
    }
    @MainActor func testPopMutatesOnlyPathSuffixAndRetainsOriginalRouteValues() {
        let (history, navigation, _) = makeStack(["首页", "A", "B", "C"])
        let original = [UUID(), UUID(), UUID()]
        var path = NavigationPath(original)
        let context = NavigationHistoryContext(
            controller: history, path: Binding(get: { path }, set: { path = $0 }), rootTitle: "首页")
        withExtendedLifetime(navigation) {
            context.pop(to: history.entries[0])
            XCTAssertEqual(path, NavigationPath(Array(original.prefix(2))))
        }
    }
    @MainActor func testMultiLevelPopUsesDepthAndKeepsOriginalPrefix() {
        let (history, navigation, _) = makeStack(["首页", "A", "B", "C"])
        let original = [UUID(), UUID(), UUID()]
        var path = NavigationPath(original)
        let context = NavigationHistoryContext(
            controller: history, path: Binding(get: { path }, set: { path = $0 }), rootTitle: "首页")
        withExtendedLifetime(navigation) {
            context.pop(to: history.entries[1])
            XCTAssertEqual(path, NavigationPath([original[0]]))
        }
    }
    @MainActor func testRootPopAndShortTap() {
        let (history, navigation, _) = makeStack(["首页", "A", "B"])
        var path = NavigationPath([1, 2])
        let context = NavigationHistoryContext(
            controller: history, path: Binding(get: { path }, set: { path = $0 }), rootTitle: "首页")
        withExtendedLifetime(navigation) {
            context.pop(to: history.entries.last!)
            XCTAssertTrue(path.isEmpty)
            context.popOne()
            XCTAssertTrue(path.isEmpty)
            path.append(1)
            context.popOne()
            XCTAssertTrue(path.isEmpty)
        }
    }
    @MainActor func testDuplicateTitlesHaveDistinctIdentityAndDepth() {
        let (history, navigation, _) = makeStack(["首页", "同名", "同名", "C"])
        withExtendedLifetime(navigation) {
            let entries = history.entries
            XCTAssertEqual(entries[0].title, entries[1].title)
            XCTAssertNotEqual(entries[0].id, entries[1].id)
            XCTAssertEqual(history.removalCount(to: entries[0], pathDepth: 3), 1)
            XCTAssertEqual(history.removalCount(to: entries[1], pathDepth: 3), 2)
        }
    }
    @MainActor func testFullTitleAndMixedHistoryArePreserved() {
        let longTitle = String(repeating: "这是一个完整标题", count: 30)
        let (history, navigation, _) = makeStack(["搜索", "搜索结果", "某 UP 主空间", longTitle, "B"])
        withExtendedLifetime(navigation) {
            XCTAssertEqual(history.entries.map(\.title), [longTitle, "某 UP 主空间", "搜索结果", "搜索"])
        }
    }
    @MainActor func testStaleSelectionCannotPopReplacementAtSameDepth() {
        let (history, navigation, _) = makeStack(["首页", "A", "B", "C"])
        let oldEntry = history.entries[0]
        navigation.setViewControllers(
            [UIViewController(), UIViewController(), UIViewController(), UIViewController()], animated: false)
        XCTAssertNil(history.removalCount(to: oldEntry, pathDepth: 3))
    }
    @MainActor func testMismatchedControllerStackDoesNotInventHistory() {
        let (history, navigation, _) = makeStack(["首页", "A", "B"])
        withExtendedLifetime(navigation) {
            history.refresh(pathDepth: 4, rootTitle: "首页")
            XCTAssertTrue(history.entries.isEmpty)
        }
    }
    @MainActor func testSystemPopRefreshRemovesDepartedEntries() {
        let (history, navigation, _) = makeStack(["首页", "A", "B", "C"])
        navigation.popViewController(animated: false)
        history.refresh(pathDepth: 2, rootTitle: "首页")
        XCTAssertEqual(history.entries.map(\.title), ["A", "首页"])
    }
    @MainActor func testHistoryMetadataDoesNotRetainNavigationController() {
        let history = NavigationHistoryController()
        weak var weakNavigation: UINavigationController?
        autoreleasepool {
            let root = UIViewController()
            let navigation = UINavigationController(rootViewController: root)
            weakNavigation = navigation
            history.register(title: "首页", controller: root, in: navigation)
        }
        XCTAssertNil(weakNavigation)
        XCTAssertNil(history.navigationController)
    }
    @MainActor func testLegacyExperimentPreferenceIsRemoved() {
        let suite = "HistoryBackTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let legacyKey = "cc.bili.videoDetail.bottomHistoryBackButtonExperimentEnabled.v1"
        defaults.set(false, forKey: legacyKey)
        _ = LibraryStore(userDefaults: defaults)
        XCTAssertNil(defaults.object(forKey: legacyKey))
    }
    @MainActor func testVideoOriginReturnRemovesVideoChainAndPreservesPrefixOnce() {
        let (history, navigation, pages) = makeStack(["首页", "UP主", "A", "B", "C"])
        withExtendedLifetime(navigation) {
            for index in 2...4 { history.register(role: .video, controller: pages[index], in: navigation) }
            history.refresh(pathDepth: 4, rootTitle: "首页")
            let caller = NavigationHistoryCallerReference(
                hostingController: pages[4], navigationController: navigation)
            let plan = history.videoOriginReturnPlan(pathDepth: 4, caller: caller)
            XCTAssertEqual(plan?.removalCount, 3)
            XCTAssertEqual(plan?.activeControllerID, ObjectIdentifier(pages[4]))
            XCTAssertEqual(plan?.targetControllerID, ObjectIdentifier(pages[1]))
            let original = [UUID(), UUID(), UUID(), UUID()]
            var path = NavigationPath(original)
            var pathWrites = 0
            let context = NavigationHistoryContext(
                controller: history,
                path: Binding(get: { path }, set: { path = $0; pathWrites += 1 }), rootTitle: "首页")
            XCTAssertTrue(context.returnToOrigin(caller: caller))
            XCTAssertEqual(pathWrites, 1)
            XCTAssertEqual(path, NavigationPath([original[0]]))
        }
    }
    @MainActor func testVideoOriginReturnStopsAtNearestNonVideoBoundary() {
        let (history, navigation, pages) = makeStack(["首页", "A", "B", "UP主", "C"])
        withExtendedLifetime(navigation) {
            for index in [1, 2, 4] { history.register(role: .video, controller: pages[index], in: navigation) }
            history.refresh(pathDepth: 4, rootTitle: "首页")
            let caller = NavigationHistoryCallerReference(
                hostingController: pages[4], navigationController: navigation)
            let plan = history.videoOriginReturnPlan(pathDepth: 4, caller: caller)
            XCTAssertEqual(plan?.removalCount, 1)
            XCTAssertEqual(plan?.targetControllerID, ObjectIdentifier(pages[3]))
            var path = NavigationPath([1, 2, 3, 4])
            let context = NavigationHistoryContext(
                controller: history, path: Binding(get: { path }, set: { path = $0 }), rootTitle: "首页")
            XCTAssertTrue(context.returnToOrigin(caller: caller))
            XCTAssertEqual(path, NavigationPath([1, 2, 3]))
        }
    }
    @MainActor func testVideoOriginReturnAllowsSingleVideoToRoot() {
        let (history, navigation, pages) = makeStack(["首页", "A"])
        withExtendedLifetime(navigation) {
            history.register(role: .video, controller: pages[1], in: navigation)
            history.refresh(pathDepth: 1, rootTitle: "首页")
            let caller = NavigationHistoryCallerReference(
                hostingController: pages[1], navigationController: navigation)
            let plan = history.videoOriginReturnPlan(pathDepth: 1, caller: caller)
            XCTAssertEqual(plan?.removalCount, 1)
            XCTAssertEqual(plan?.targetControllerID, ObjectIdentifier(pages[0]))
            var path = NavigationPath([1])
            let context = NavigationHistoryContext(
                controller: history, path: Binding(get: { path }, set: { path = $0 }), rootTitle: "首页")
            XCTAssertTrue(context.returnToOrigin(caller: caller))
            XCTAssertTrue(path.isEmpty)
        }
    }
    @MainActor func testVideoOriginReturnRejectsInvalidTargetWithoutMutatingPath() {
        let (history, navigation, pages) = makeStack(["首页", "A", "B"])
        withExtendedLifetime(navigation) {
            history.register(role: .video, controller: pages[1], in: navigation)
            history.register(role: .video, controller: pages[2], in: navigation)
            history.refresh(pathDepth: 2, rootTitle: "首页")
            let caller = NavigationHistoryCallerReference(
                hostingController: pages[2], navigationController: navigation)
            XCTAssertNil(history.videoOriginReturnPlan(pathDepth: 3, caller: caller))
            let plan = history.videoOriginReturnPlan(pathDepth: 2, caller: caller)
            XCTAssertNotNil(plan)
            var path = NavigationPath([1, 2])
            var pathWrites = 0
            let context = NavigationHistoryContext(
                controller: history,
                path: Binding(get: { path }, set: { path = $0; pathWrites += 1 }), rootTitle: "首页")
            let replacement = UIViewController()
            navigation.setViewControllers([pages[0], pages[1], replacement], animated: false)
            history.refresh(pathDepth: 2, rootTitle: "首页")
            XCTAssertFalse(context.commitReturnToOrigin(plan!, caller: caller))
            XCTAssertEqual(pathWrites, 0)
            XCTAssertEqual(path, NavigationPath([1, 2]))
            XCTAssertNil(history.videoOriginReturnPlan(pathDepth: 2, caller: caller))
        }
    }
    @MainActor func testVideoOriginReturnRejectsNonVideoTopWithoutMutation() {
        let (history, navigation, pages) = makeStack(["首页", "UP主"])
        withExtendedLifetime(navigation) {
            let caller = NavigationHistoryCallerReference(
                hostingController: pages[1], navigationController: navigation)
            var path = NavigationPath([1])
            var pathWrites = 0
            let context = NavigationHistoryContext(
                controller: history,
                path: Binding(get: { path }, set: { path = $0; pathWrites += 1 }), rootTitle: "首页")
            XCTAssertNil(context.prepareReturnToOrigin(caller: caller))
            XCTAssertFalse(context.returnToOrigin(caller: caller))
            XCTAssertEqual(pathWrites, 0)
            XCTAssertEqual(path, NavigationPath([1]))
        }
    }
    @MainActor func testMismatchedOwningNavigationRejectsReturnAndDoesNotRunHook() {
        let (history, navigation, pages) = makeStack(["首页", "A"])
        withExtendedLifetime(navigation) {
            history.register(role: .video, controller: pages[1], in: navigation)
            history.refresh(pathDepth: 1, rootTitle: "首页")
            let sheetRoot = UIViewController()
            let sheetVideo = UIViewController()
            let sheetNavigation = UINavigationController()
            sheetNavigation.setViewControllers([sheetRoot, sheetVideo], animated: false)
            let sheetCaller = NavigationHistoryCallerReference(
                hostingController: sheetVideo, navigationController: sheetNavigation)
            var hookCalls = 0
            var path = NavigationPath([1])
            let context = NavigationHistoryContext(
                controller: history, path: Binding(get: { path }, set: { path = $0 }), rootTitle: "首页")
            XCTAssertNil(context.prepareReturnToOrigin(caller: sheetCaller))
            XCTAssertFalse(context.returnToOrigin(caller: sheetCaller) { hookCalls += 1 })
            XCTAssertEqual(hookCalls, 0)
            XCTAssertEqual(path, NavigationPath([1]))
            withExtendedLifetime((sheetNavigation, sheetRoot, sheetVideo)) {}
        }
    }
    @MainActor func testNonActiveCallerCannotReturnOrStop() {
        let (history, navigation, pages) = makeStack(["首页", "A", "B"])
        withExtendedLifetime(navigation) {
            history.register(role: .video, controller: pages[1], in: navigation)
            history.register(role: .video, controller: pages[2], in: navigation)
            history.refresh(pathDepth: 2, rootTitle: "首页")
            let inactiveCaller = NavigationHistoryCallerReference(
                hostingController: pages[1], navigationController: navigation)
            var hookCalls = 0
            var path = NavigationPath([1, 2])
            let context = NavigationHistoryContext(
                controller: history, path: Binding(get: { path }, set: { path = $0 }), rootTitle: "首页")
            XCTAssertFalse(context.ownsCaller(inactiveCaller))
            XCTAssertFalse(context.returnToOrigin(caller: inactiveCaller) { hookCalls += 1 })
            XCTAssertEqual(hookCalls, 0)
            XCTAssertEqual(path, NavigationPath([1, 2]))
        }
    }
    @MainActor func testAtomicReturnRunsHookOnceOnlyForValidCaller() {
        let (history, navigation, pages) = makeStack(["首页", "UP主", "A", "B"])
        withExtendedLifetime(navigation) {
            history.register(role: .video, controller: pages[2], in: navigation)
            history.register(role: .video, controller: pages[3], in: navigation)
            history.refresh(pathDepth: 3, rootTitle: "首页")
            let caller = NavigationHistoryCallerReference(
                hostingController: pages[3], navigationController: navigation)
            var hookCalls = 0
            var path = NavigationPath([1, 2, 3])
            let context = NavigationHistoryContext(
                controller: history, path: Binding(get: { path }, set: { path = $0 }), rootTitle: "首页")
            XCTAssertTrue(context.returnToOrigin(caller: caller) { hookCalls += 1 })
            XCTAssertEqual(hookCalls, 1)
            XCTAssertEqual(path, NavigationPath([1]))
        }
    }
    @MainActor private func makeStack(_ titles: [String]) -> (
        NavigationHistoryController, UINavigationController, [UIViewController]
    ) {
        let pages = titles.map { _ in UIViewController() }
        let navigation = UINavigationController()
        navigation.setViewControllers(pages, animated: false)
        let history = NavigationHistoryController()
        for (page, title) in zip(pages, titles) { history.register(title: title, controller: page, in: navigation) }
        history.refresh(pathDepth: pages.count - 1, rootTitle: titles[0])
        return (history, navigation, pages)
    }
}
