import Foundation
import XCTest
import UIKit

@testable import bili

final class VideoDetailFormalPerformancePolicyTests: XCTestCase {
    @MainActor func testRetiredNativeToolbarPickerSettingIsRemovedWithoutChangingOtherSettings() {
        let key = "cc.bili.videoDetail.nativeToolbarPickerExperimentEnabled.v1"
        for previousValue in [false, true] {
            let suiteName = "VideoDetailNativeToolbarPickerTests.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suiteName)!
            defer { defaults.removePersistentDomain(forName: suiteName) }
            defaults.set(previousValue, forKey: key)
            let store = LibraryStore(userDefaults: defaults)
            XCTAssertNil(defaults.object(forKey: key))
            store.setFollowsSystemFontSize(false)
            XCTAssertFalse(LibraryStore(userDefaults: defaults).followsSystemFontSize)
        }
    }
    @MainActor func testFormalPolicyDefersSecondaryContentAndReportsStableTraceGroup() {
        let runtimeSettings = VideoDetailRuntimeSettingsStore()
        runtimeSettings.bind(
            LibraryStore(
                userDefaults: UserDefaults(suiteName: "VideoDetailFormalPerformancePolicyTests.\(UUID().uuidString)")!))
        XCTAssertTrue(runtimeSettings.defersVideoDetailSecondaryContent)
        XCTAssertEqual(
            VideoDetailFormalPerformancePolicy.navigationTraceDetail, "group=formal transition=1 freeze=1 deferred=1")
    }
}

final class VideoDetailStartupTransitionObservationTests: XCTestCase {
    private func intent(_ id: UUID = UUID(), cid: Int? = 11) -> StartupTapIntent {
        .init(id: id, bvid: "BV17x411w7KC", cid: cid, at: 100, source: "fixture")
    }

    func testInitialTransitionMeasuresSameTapAcrossItsAppearanceGenerationIncrementOnce() {
        let tap = intent()
        var observation = VideoDetailStartupTransitionObservation()
        XCTAssertTrue(observation.begin(intent: tap, generation: 7))
        observation.initialAppearanceAdvanced(from: 7, to: 8)
        XCTAssertEqual(observation.finish(currentIntent: tap, generation: 8, bvid: tap.bvid, cid: 11,
            now: 100.25, isDestinationVisible: true, cancelled: false), .measured(milliseconds: 250, cid: 11))
        XCTAssertNil(observation.finish(currentIntent: tap, generation: 8, bvid: tap.bvid, cid: 11,
            now: 100.3, isDestinationVisible: true, cancelled: false))
        XCTAssertFalse(observation.begin(intent: tap, generation: 9))
    }

    func testCompletionBeforeAppearanceAndRepeatedAppearanceAreFenced() {
        let tap = intent()
        var early = VideoDetailStartupTransitionObservation()
        XCTAssertTrue(early.begin(intent: tap, generation: 1))
        XCTAssertEqual(early.finish(currentIntent: tap, generation: 1, bvid: tap.bvid, cid: 11,
            now: 100.125, isDestinationVisible: true, cancelled: false), .measured(milliseconds: 125, cid: 11))
        early.initialAppearanceAdvanced(from: 1, to: 2)
        XCTAssertFalse(early.isPending)

        var duplicate = VideoDetailStartupTransitionObservation()
        XCTAssertTrue(duplicate.begin(intent: tap, generation: 1))
        duplicate.initialAppearanceAdvanced(from: 1, to: 2)
        duplicate.initialAppearanceAdvanced(from: 2, to: 3)
        XCTAssertNil(duplicate.finish(currentIntent: tap, generation: 3, bvid: tap.bvid, cid: 11,
            now: 100.25, isDestinationVisible: true, cancelled: false))
    }

    func testNilTapCIDRequiresFirstSelectionAndExactAuthoritativePart() {
        let tap = intent(cid: nil)
        var unknown = VideoDetailStartupTransitionObservation()
        XCTAssertTrue(unknown.begin(intent: tap, generation: 1))
        unknown.observeCID(nil)
        unknown.observeCID(11)
        XCTAssertEqual(unknown.finish(currentIntent: tap, generation: 1, bvid: tap.bvid, cid: 11,
            now: 100.25, isDestinationVisible: true, cancelled: false), .unknownCID)

        var exact = VideoDetailStartupTransitionObservation()
        XCTAssertTrue(exact.begin(intent: tap, generation: 1))
        exact.observeCID(nil)
        exact.observeCID(11)
        XCTAssertEqual(exact.finish(currentIntent: tap, generation: 1, bvid: tap.bvid, cid: 11,
            authoritativeCID: 11, now: 100.25, isDestinationVisible: true, cancelled: false),
            .measured(milliseconds: 250, cid: 11))

        var changed = VideoDetailStartupTransitionObservation()
        XCTAssertTrue(changed.begin(intent: tap, generation: 1))
        changed.observeCID(11)
        changed.observeCID(22)
        changed.observeCID(11)
        XCTAssertNil(changed.finish(currentIntent: tap, generation: 1, bvid: tap.bvid, cid: 11,
            authoritativeCID: 11, now: 100.25, isDestinationVisible: true, cancelled: false))

        var unresolved = VideoDetailStartupTransitionObservation()
        XCTAssertTrue(unresolved.begin(intent: tap, generation: 1))
        unresolved.observeCID(nil)
        XCTAssertEqual(unresolved.finish(currentIntent: tap, generation: 1, bvid: tap.bvid, cid: nil,
            now: 100.25, isDestinationVisible: true, cancelled: false), .unknownCID)

        var reset = VideoDetailStartupTransitionObservation()
        XCTAssertTrue(reset.begin(intent: tap, generation: 1))
        reset.observeCID(11)
        reset.observeCID(nil)
        reset.observeCID(11)
        XCTAssertNil(reset.finish(currentIntent: tap, generation: 1, bvid: tap.bvid, cid: 11,
            authoritativeCID: 11, now: 100.25, isDestinationVisible: true, cancelled: false))

        let explicit = intent()
        var waitingExplicit = VideoDetailStartupTransitionObservation()
        XCTAssertTrue(waitingExplicit.begin(intent: explicit, generation: 1))
        waitingExplicit.observeCID(nil)
        waitingExplicit.observeCID(11)
        XCTAssertEqual(waitingExplicit.finish(currentIntent: explicit, generation: 1, bvid: explicit.bvid, cid: 11,
            now: 100.25, isDestinationVisible: true, cancelled: false), .measured(milliseconds: 250, cid: 11))
    }

    @MainActor func testTransitionVisibilityIncludesHiddenOrTransparentAncestor() {
        let ancestor = UIView(), parent = UIView(), child = UIView()
        ancestor.addSubview(parent)
        parent.addSubview(child)
        XCTAssertTrue(VideoDetailStartupTransitionObservation.hasUnhiddenAncestors(child))
        ancestor.isHidden = true
        XCTAssertFalse(VideoDetailStartupTransitionObservation.hasUnhiddenAncestors(child))
        ancestor.isHidden = false
        parent.alpha = 0
        XCTAssertFalse(VideoDetailStartupTransitionObservation.hasUnhiddenAncestors(child))
        parent.alpha = 1
        child.isHidden = true
        XCTAssertFalse(VideoDetailStartupTransitionObservation.hasUnhiddenAncestors(child))
    }

    func testTransitionExcludesCancelledReplacedHiddenWrongPartAndInvalidClock() {
        let tap = intent()
        for (current, generation, cid, now, visible, cancelled) in [
            (tap, UInt64(7), 11, 100.25, true, true),
            (intent(), UInt64(7), 11, 100.25, true, false),
            (tap, UInt64(8), 11, 100.25, true, false),
            (tap, UInt64(7), 22, 100.25, true, false),
            (tap, UInt64(7), 11, 99.0, true, false),
            (tap, UInt64(7), 11, 131.0, true, false),
            (tap, UInt64(7), 11, Double.nan, true, false),
            (tap, UInt64(7), 11, 100.25, false, false)
        ] {
            var observation = VideoDetailStartupTransitionObservation()
            XCTAssertTrue(observation.begin(intent: tap, generation: 7))
            XCTAssertNil(observation.finish(currentIntent: current, generation: generation, bvid: tap.bvid,
                cid: cid, now: now, isDestinationVisible: visible, cancelled: cancelled))
        }
        var cancelled = VideoDetailStartupTransitionObservation()
        XCTAssertTrue(cancelled.begin(intent: tap, generation: 7))
        cancelled.cancel()
        XCTAssertNil(cancelled.finish(currentIntent: tap, generation: 7, bvid: tap.bvid, cid: 11,
            now: 100.25, isDestinationVisible: true, cancelled: false))
        XCTAssertFalse(cancelled.begin(intent: intent(), generation: 9))
    }
}
