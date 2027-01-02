import Combine
import Foundation
import XCTest

@testable import CiliciliMac

@MainActor
final class Build1194MacRegressionTests: XCTestCase {

    func testMacPlaybackClockStoreIsolatesWindowStateFromHighFrequencyClockUpdates() {
        let state = WindowState()
        var windowEmissions = 0
        var clockEmissions = 0
        let windowCancellable = state.objectWillChange.sink { _ in windowEmissions += 1 }
        let clockCancellable = state.playbackClock.objectWillChange.sink { _ in clockEmissions += 1 }
        defer {
            windowCancellable.cancel()
            clockCancellable.cancel()
        }

        state.playbackClock.duration = 120
        state.playbackClock.position = 15
        state.playbackClock.position = 15.25
        state.playbackClock.sliderValue = 42
        state.playbackClock.playbackDiagnostics = MacPlaybackDiagnosticsSnapshot()

        XCTAssertGreaterThanOrEqual(clockEmissions, 5)
        XCTAssertEqual(windowEmissions, 0, "Updating playbackClock must not trigger WindowState.objectWillChange")

        // Display clamping & priority: editingSeek > gesturePreviewSeconds > position.
        state.playbackClock.editingSeek = false
        state.playbackClock.gesturePreviewSeconds = nil
        XCTAssertEqual(state.playbackClock.displayCurrentTime, 15.25, accuracy: 0.001)

        state.playbackClock.gesturePreviewSeconds = 30
        XCTAssertEqual(state.playbackClock.displayCurrentTime, 30, accuracy: 0.001)

        state.playbackClock.editingSeek = true
        state.playbackClock.sliderValue = 200
        XCTAssertEqual(state.playbackClock.displayCurrentTime, 120, accuracy: 0.001)

        state.playbackClock.sliderValue = .nan
        XCTAssertEqual(state.playbackClock.displayCurrentTime, 0)
        XCTAssertEqual(state.playbackClock.displayProgress, 0)
    }

    func testCommandTargetDoesNotStronglyRetainWindowState() {
        var target: CommandTarget?
        weak var weakState: WindowState?
        autoreleasepool {
            let state = WindowState()
            weakState = state
            target = CommandTarget(model: state, canSeek: true, isPlayerFullscreen: false)
            XCTAssertNotNil(target?.model)
        }
        XCTAssertNil(weakState, "CommandTarget.model must be weak so closed windows deallocate")
        XCTAssertNil(target?.model)
    }

    func testSharedMacReferenceCatalogDetailsDecodesPubdateAndFallsBackToCtime() throws {
        let withPubdate = #"{"cid":123,"pubdate":1767225600,"ctime":1767000000}"#.data(using: .utf8)!
        let decoded1 = try JSONDecoder().decode(DesktopCatalog.Details.self, from: withPubdate)
        XCTAssertEqual(decoded1.pubdate, 1_767_225_600)

        let onlyCtime = #"{"cid":456,"ctime":1767000000}"#.data(using: .utf8)!
        let decoded2 = try JSONDecoder().decode(DesktopCatalog.Details.self, from: onlyCtime)
        XCTAssertEqual(decoded2.pubdate, 1_767_000_000)

        XCTAssertNotNil(BiliFormatters.exactDateTime(decoded1.pubdate))
        XCTAssertNil(BiliFormatters.exactDateTime(0))
        XCTAssertNil(BiliFormatters.exactDateTime(nil))
    }

    func testCDN4TierRoutingAndCrossVendorBackupSelectionOnMac() {
        let scope = PlaybackCDNRouteHealthScope(networkClass: "wifi", protocolFamily: "automatic", networkGeneration: 91)
        let now = Date()
        let fast = URL(string: "https://upos-sz-mirrorcos.bilivideo.com/v.m4s?os=upos")!
        let unknown = URL(string: "https://upos-sz-mirrorhw.bilivideo.com/v.m4s?os=upos")!
        let slow = URL(string: "https://upos-sz-estgoss.bilivideo.com/v.m4s?os=upos")!

        var model = PlaybackCDNRouteHealthModel()
        model.record(
            PlaybackCDNRouteHealthSample(
                host: fast.host!, networkClass: "wifi", recordedAt: now.addingTimeInterval(-5),
                succeeded: true, isStartup: true, slowStartup: false, buffered: false, startupMilliseconds: 95),
            scope: scope, now: now)
        model.record(
            PlaybackCDNRouteHealthSample(
                host: slow.host!, networkClass: "wifi", recordedAt: now.addingTimeInterval(-5),
                succeeded: true, isStartup: true, slowStartup: true, buffered: false, startupMilliseconds: 320),
            scope: scope, now: now)

        let plan = MPVDeclaredAutoRoutePlan.resolve(
            primary: slow, backups: [unknown, fast], requestedPreference: .automatic, scope: scope,
            healthSummary: { h, s in model.summary(host: h, scope: s, now: now) },
            isCellularNetwork: false, excludeBiliMCDN: true, now: now)
        XCTAssertEqual(plan.orderedURLs, [fast, unknown, slow])

        let cosB = URL(string: "https://upos-sz-mirrorcosb.bilivideo.com/v.m4s?os=upos")!
        XCTAssertEqual(
            MPVStableVideoRangeRelay.nextSequentialBackupURL(
                primaryURL: fast, approvedURLs: [fast, cosB, unknown], attemptedURLs: [fast], isAutomaticSelection: true),
            unknown)
    }
}
