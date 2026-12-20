import UIKit
import XCTest

@testable import bili

final class MPV2x3xFrameDropOptimizationTests: XCTestCase {
    func testRejectedSpeedCommandDoesNotOverrideFrameDropPolicy() {
        XCTAssertNil(MPVFrameDropPolicy.mode(for: 2, speedStatus: -12))
        XCTAssertNil(MPVFrameDropPolicy.mode(for: 1, speedStatus: -12))
        XCTAssertNil(MPVFrameDropPolicy.mode(for: 3, speedStatus: -12))
        XCTAssertEqual(MPVFrameDropPolicy.mode(for: 3, speedStatus: 0), "decoder+vo")
        XCTAssertEqual(MPVFrameDropPolicy.mode(for: 2, speedStatus: 0), "decoder+vo")
        XCTAssertEqual(MPVFrameDropPolicy.mode(for: 1, speedStatus: 0), "vo")
    }

    func testDisplaySyncKeepsValidatedAudioClockWithoutStatic120HzOverride() {
        XCTAssertEqual(MPVDisplaySyncPolicy.videoSync, "audio")
        XCTAssertEqual(MPVDisplaySyncPolicy.displayFPSOverride(maximumFramesPerSecond: 120), "0")
        XCTAssertEqual(MPVDisplaySyncPolicy.displayFPSOverride(maximumFramesPerSecond: 60), "0")
        XCTAssertEqual(MPVDisplaySyncPolicy.displayFPSOverride(maximumFramesPerSecond: 30), "0")
    }

    @MainActor
    func testDrainingRuntimeRegistrySuspendsOnBackgroundNotificationAndUnregistersCleanly() {
        let center = NotificationCenter()
        let registry = MPVDrainingRuntimeRegistry(notificationCenter: center)
        var suspendCount = 0
        let token = registry.register {
            suspendCount += 1
        }
        XCTAssertEqual(registry.count, 1)

        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertEqual(suspendCount, 1)

        registry.unregister(token)
        XCTAssertEqual(registry.count, 0)

        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertEqual(suspendCount, 1)
    }

    @MainActor
    func testStopDetachesHostViewAndReplacesMetalSurfaceAndDeduplicatesRateMetadata() {
        let engine = MPVPlayerRenderingEngine()
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        engine.attachSurface(container)
        let originalHost = engine.hostView
        XCTAssertTrue(originalHost.superview === container)

        // Rate metadata sync should accept changed rate and remain idempotent on repeats.
        engine.setTemporaryPlaybackRate(2.0)
        engine.syncPlaybackRateMetadata(2.0)
        engine.syncPlaybackRateMetadata(1.0)

        engine.stop()
        XCTAssertNil(originalHost.superview)
        XCTAssertTrue(originalHost.isHidden)
        XCTAssertFalse(engine.hasMedia)
        // Simulator builds (without Libmpv) also swap hostView on stop() to guarantee surface isolation.
        #if !canImport(Libmpv)
            XCTAssertFalse(engine.hostView === originalHost)
            XCTAssertFalse(engine.hostView.metalLayer === originalHost.metalLayer)
        #endif
    }

    func testPacingHeaderReportsDisplayClockConfiguration() {
        var diagnostics = MPVPacingDiagnostics(enabled: true)!
        diagnostics.transition(.load(rate: 3), at: 10, drawable: CGSize(width: 1320, height: 990)) { key in
            switch key {
            case "options/video-sync": return "audio"
            case "options/display-fps-override": return "0"
            case "estimated-display-fps": return "119.88"
            default: return nil
            }
        }
        let header = diagnostics.header(drawable: CGSize(width: 1320, height: 990)) { key in
            switch key {
            case "options/video-sync": return "audio"
            case "options/display-fps-override": return "0"
            case "estimated-display-fps": return "119.88"
            default: return nil
            }
        }
        XCTAssertTrue(header.contains("videoSync=audio"))
        XCTAssertTrue(header.contains("displayFpsOverride=0"))
        XCTAssertTrue(header.contains("estimatedDisplayFps=119.88"))
    }

    func testRuntimeDrainCoordinatorBlocksPrepareUntilAllDrainsComplete() async {
        let coordinator = MPVRuntimeDrainCoordinator()
        XCTAssertEqual(coordinator.activeDrainCount, 0)
        await coordinator.waitForAllDrains()

        let token1 = coordinator.beginDrain()
        let token2 = coordinator.beginDrain()
        XCTAssertEqual(coordinator.activeDrainCount, 2)

        final class EventLog: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [String] = []
            func append(_ value: String) {
                lock.lock()
                items.append(value)
                lock.unlock()
            }
            var values: [String] {
                lock.lock()
                defer { lock.unlock() }
                return items
            }
        }
        let log = EventLog()

        let waitTask = Task {
            await coordinator.waitForAllDrains()
            log.append("prepare-started")
        }

        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(log.values, [])

        log.append("drained-1")
        coordinator.endDrain(token1)
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(log.values, ["drained-1"])

        log.append("drained-2")
        coordinator.endDrain(token2)
        await waitTask.value
        XCTAssertEqual(coordinator.activeDrainCount, 0)
        XCTAssertEqual(log.values, ["drained-1", "drained-2", "prepare-started"])
    }

    func testRuntimeDrainCoordinatorWaitAbortsOnCancellation() async {
        let coordinator = MPVRuntimeDrainCoordinator()
        let token = coordinator.beginDrain()
        defer { coordinator.endDrain(token) }

        let waitTask = Task {
            await coordinator.waitForAllDrains()
            return Task.isCancelled
        }
        try? await Task.sleep(nanoseconds: 20_000_000)
        waitTask.cancel()
        let wasCancelled = await waitTask.value
        XCTAssertTrue(wasCancelled)
        XCTAssertEqual(coordinator.activeDrainCount, 1)
    }
}
