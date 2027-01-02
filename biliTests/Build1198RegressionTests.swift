import Combine
import Foundation
import XCTest

@testable import bili

@MainActor
final class Build1198RegressionTests: XCTestCase {

    private func withRestoredDiagnosticsDefaults(
        overlay: Any? = nil,
        backgroundLog: Any? = nil,
        simulateReleaseGating: Bool = true,
        _ body: () async throws -> Void
    ) async throws {
        let defaults = UserDefaults.standard
        let overlayKey = LibraryStore.playerPerformanceOverlayEnabledKey
        let backgroundKey = PlayerPerformanceStore.backgroundDiagnosticsLogEnabledKey
        let previousOverlay = defaults.object(forKey: overlayKey)
        let previousBackground = defaults.object(forKey: backgroundKey)

        if let overlay {
            defaults.set(overlay, forKey: overlayKey)
        } else {
            defaults.removeObject(forKey: overlayKey)
        }
        if let backgroundLog {
            defaults.set(backgroundLog, forKey: backgroundKey)
        } else {
            defaults.removeObject(forKey: backgroundKey)
        }
        PlayerPerformanceStore.refreshDiagnosticsFlagsCache(from: defaults)
        PlayerPerformanceStore.setSimulateReleaseDiagnosticsGatingForTesting(simulateReleaseGating)
        PlayerMetricsLog.resetReleaseTerminalDiagnosticBudgetForTesting()

        defer {
            if let previousOverlay {
                defaults.set(previousOverlay, forKey: overlayKey)
            } else {
                defaults.removeObject(forKey: overlayKey)
            }
            if let previousBackground {
                defaults.set(previousBackground, forKey: backgroundKey)
            } else {
                defaults.removeObject(forKey: backgroundKey)
            }
            PlayerPerformanceStore.refreshDiagnosticsFlagsCache(from: defaults)
            PlayerPerformanceStore.setSimulateReleaseDiagnosticsGatingForTesting(false)
            PlayerMetricsLog.setFileWriterOverrideForTesting(nil)
            PlayerMetricsLog.resetReleaseTerminalDiagnosticBudgetForTesting()
        }

        try await body()
    }

    private func makeIsolatedLogWriter() throws -> (writer: PlayerDiagnosticsFileWriter, logURL: URL, cleanup: () -> Void) {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "build1198-diag-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let writer = PlayerDiagnosticsFileWriter(
            fileName: "player-diagnostics.log",
            directoryURL: tempDir,
            flushDelayNanoseconds: 60_000_000_000,
            maximumPendingLineCount: 96
        )
        let logURL = tempDir.appendingPathComponent("player-diagnostics.log")
        return (writer, logURL, { try? FileManager.default.removeItem(at: tempDir) })
    }

    private func waitForLogFile(at url: URL, containing needle: String, timeoutSeconds: TimeInterval = 2.0) async -> String? {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if let text = try? String(contentsOf: url, encoding: .utf8), text.contains(needle) {
                return text
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    // MARK: - 1. Default background logging ON while overlay & SwiftUI publishing remain OFF

    func testDefaultBackgroundLoggingEnabledWithZeroOverlayAndZeroSwiftUIChurn() async throws {
        try await withRestoredDiagnosticsDefaults(overlay: nil, backgroundLog: nil, simulateReleaseGating: true) {
            XCTAssertEqual(
                PlayerPerformanceStore.backgroundDiagnosticsLogEnabledKey,
                "cc.bili.playback.backgroundDiagnosticsLog.v1"
            )
            XCTAssertEqual(
                LibraryStore.backgroundDiagnosticsLogEnabledKey,
                PlayerPerformanceStore.backgroundDiagnosticsLogEnabledKey
            )
            XCTAssertEqual(
                MacPlaybackDiagLogger.backgroundDiagnosticsLogEnabledKey,
                PlayerPerformanceStore.backgroundDiagnosticsLogEnabledKey
            )

            XCTAssertTrue(PlayerPerformanceStore.resolvedBackgroundDiagnosticsLogEnabled())
            XCTAssertTrue(MacPlaybackDiagLogger.resolvedBackgroundDiagnosticsLogEnabled())
            XCTAssertTrue(PlayerPerformanceStore.isBackgroundFileLoggingEnabledCached)
            XCTAssertFalse(PlayerPerformanceStore.isOverlayEnabledCached)
            XCTAssertTrue(PlayerPerformanceStore.isDiagnosticsFileLoggingEnabled)
            XCTAssertFalse(PlayerPerformanceStore.isVerboseFileLoggingEnabled)

            let store = PlayerPerformanceStore.shared
            XCTAssertFalse(
                store.shouldPublishObjectWillChangeForTesting,
                "Background-only flight recorder MUST NOT trigger SwiftUI objectWillChange redraws"
            )
            XCTAssertFalse(
                store.shouldPersistSessionsForTesting,
                "Background-only flight recorder MUST NOT persist PlayerPerformanceSession UserDefaults snapshots"
            )

            var objectWillChangeCount = 0
            let cancellable = store.objectWillChange.sink { _ in
                objectWillChangeCount += 1
            }
            defer { cancellable.cancel() }

            store.record(.firstFrame, metricsID: "BV1198DEFAULT", title: "零浮层测试", message: "firstFrame ms=120")
            XCTAssertEqual(objectWillChangeCount, 0, "Recording events in background-only mode must emit 0 objectWillChange")

            // Verify isolated LibraryStore defaults & independent toggle behavior.
            let suiteName = "cc.bili.tests.build1198.library.\(UUID().uuidString)"
            let isolatedDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { isolatedDefaults.removePersistentDomain(forName: suiteName) }
            let library = LibraryStore(userDefaults: isolatedDefaults)
            XCTAssertTrue(library.backgroundDiagnosticsLogEnabled)
            XCTAssertFalse(library.playerPerformanceOverlayEnabled)
            library.setBackgroundDiagnosticsLogEnabled(false)
            XCTAssertFalse(library.backgroundDiagnosticsLogEnabled)
            XCTAssertFalse(library.playerPerformanceOverlayEnabled)
            XCTAssertEqual(
                isolatedDefaults.object(forKey: LibraryStore.backgroundDiagnosticsLogEnabledKey) as? Bool,
                false
            )
        }
    }

    // MARK: - 2. High-frequency spam filtered while discrete events pass & redact URLs/tokens

    func testBackgroundFlightRecorderFiltersHighFrequencySpamAndRedactsSecrets() async throws {
        // Pure helper contract
        let spamSamples = [
            "event=mpvDiagV2 seg=1 reason=tick winMs=1000.0 fps=60.0",
            "mpvPresentationWindow trigger=play samples=120 p95=16.7",
            "preview state=frameReady frame=12 grid=10x10",
            "preview state=metadataLoading",
            "preview state=metadataReady sprites=4 requestMs=82",
            "commentsRow header height=44.0",
            "commentsRefresh sort=hot items=20",
        ]
        for sample in spamSamples {
            XCTAssertFalse(
                PlayerMetricsLog.shouldEmitInBackgroundFlightRecorder(sample),
                "High-frequency spam should be suppressed in background-only mode: \(sample)"
            )
        }

        let discreteSamples = [
            "relayStart host=upos-sz-mirrorcos.bilivideo.com",
            "relayStop reason=eof",
            "mpvLoad codec=hevc",
            "firstFrame qualifiedDrawable=1",
            "audioReady localAudio=1",
            "scrub target=42.5",
            "audioSessionSignalV1 signal=appInactive",
            "audioSessionRouteV1 route=Speaker",
            "mpvCacheStall durationMs=900",
            "mpvEndFileUnexpected reason=3",
            "foregroundSurfaceWatchdog fired=1",
            "videoRangeRelayClosedRecovery target=42",
            "localAudioSeekRetired reason=scrub",
            "audioMediaServicesReset recovering=1",
            "playbackRecovery attempt=1",
        ]
        for sample in discreteSamples {
            XCTAssertTrue(
                PlayerMetricsLog.shouldEmitInBackgroundFlightRecorder(sample),
                "Discrete playback event must pass background flight recorder filter: \(sample)"
            )
        }

        // End-to-end file write verification under Release gating with background logging ON and overlay OFF.
        try await withRestoredDiagnosticsDefaults(overlay: false, backgroundLog: true, simulateReleaseGating: true) {
            let (writer, logURL, cleanup) = try makeIsolatedLogWriter()
            defer { cleanup() }
            PlayerMetricsLog.setFileWriterOverrideForTesting(writer)

            // Suppressed spam lines via diagnostic() & record()
            PlayerMetricsLog.diagnostic("event=mpvDiagV2 seg=2 reason=tick winMs=1000.0")
            PlayerMetricsLog.record(.manifestStage, metricsID: "BV1198SPAM", message: "mpvPresentationWindow samples=60")
            PlayerMetricsLog.record(.manifestStage, metricsID: "BV1198SPAM", message: "preview state=frameReady frame=4 grid=10x10")
            PlayerMetricsLog.record(.manifestStage, metricsID: "BV1198SPAM", message: "preview state=metadataLoading")
            PlayerMetricsLog.record(.manifestStage, metricsID: "BV1198SPAM", message: "preview state=metadataReady sprites=2")
            PlayerMetricsLog.record(.manifestStage, metricsID: "BV1198SPAM", message: "commentsRow item=1 height=96.0")
            PlayerMetricsLog.record(.manifestStage, metricsID: "BV1198SPAM", message: "commentsRefresh sort=hot items=15")

            // Discrete events containing sensitive URLs / tokens that MUST pass through & be redacted
            PlayerMetricsLog.diagnostic(
                "relayStart url=https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/1/2/secret.m4s?sign=TOPSECRET123&SESSDATA=COOKIEVALUE999"
            )
            PlayerMetricsLog.record(
                .playbackRecovery,
                metricsID: "BV1198KEEP",
                message: "foregroundSurfaceWatchdog scrub=1 url=https://api.bilibili.com/x/player/playurl?bvid=BV1198KEEP&access_key=SECRETKEY777"
            )

            await writer.flushNow()
            let contents = try String(contentsOf: logURL, encoding: .utf8)

            // Spam must NOT be written
            XCTAssertFalse(contents.contains("event=mpvDiagV2 "))
            XCTAssertFalse(contents.contains("mpvPresentationWindow"))
            XCTAssertFalse(contents.contains("preview state=frameReady"))
            XCTAssertFalse(contents.contains("preview state=metadataLoading"))
            XCTAssertFalse(contents.contains("preview state=metadataReady"))
            XCTAssertFalse(contents.contains("commentsRow "))
            XCTAssertFalse(contents.contains("commentsRefresh "))

            // Discrete events MUST be written
            XCTAssertTrue(contents.contains("relayStart"))
            XCTAssertTrue(contents.contains("foregroundSurfaceWatchdog"))
            XCTAssertTrue(contents.contains("BV1198KEEP"))

            // Secrets / signed query params MUST be redacted
            XCTAssertFalse(contents.contains("TOPSECRET123"))
            XCTAssertFalse(contents.contains("COOKIEVALUE999"))
            XCTAssertFalse(contents.contains("SECRETKEY777"))
        }
    }

    // MARK: - 3. recordReleaseTerminalDiagnostic & .failed still write + immediately flush when background logging is ON

    func testReleaseTerminalDiagnosticAndFailedEventWriteWithBuildAndFlushImmediatelyWhenBackgroundLoggingIsOn() async throws {
        try await withRestoredDiagnosticsDefaults(overlay: false, backgroundLog: true, simulateReleaseGating: true) {
            let (writer, logURL, cleanup) = try makeIsolatedLogWriter()
            defer { cleanup() }
            PlayerMetricsLog.setFileWriterOverrideForTesting(writer)

            XCTAssertTrue(PlayerPerformanceStore.isDiagnosticsFileLoggingEnabled)

            // Must NOT be dropped by `!isDiagnosticsFileLoggingEnabled`, and MUST flush without waiting 60s timer!
            PlayerMetricsLog.recordReleaseTerminalDiagnostic(
                event: "mpvEndFileUnexpected",
                metricsID: "BV1198TERM",
                message: "reason=3 url=https://upos-sz-mirrorcos.bilivideo.com/x.m4s?sign=SECRETTERM"
            )

            let afterTerminal = await waitForLogFile(at: logURL, containing: "event=mpvEndFileUnexpected")
            let terminalLog = try XCTUnwrap(afterTerminal, "recordReleaseTerminalDiagnostic must write and flush immediately when background logging is ON")
            XCTAssertTrue(terminalLog.contains("build="))
            XCTAssertTrue(terminalLog.contains("metricsID=BV1198TERM"))
            XCTAssertFalse(terminalLog.contains("SECRETTERM"))

            // `.failed` via record() must also include `build=` and flush immediately even when background logging is ON.
            PlayerMetricsLog.record(
                .failed,
                metricsID: "BV1198FAIL",
                title: "失败测试",
                message: "videoRangeRelayClosedRecovery token=FAILSECRET"
            )
            let afterFailed = await waitForLogFile(at: logURL, containing: "metricsID=BV1198FAIL")
            let failedLog = try XCTUnwrap(afterFailed, ".failed event must write and flush immediately when background logging is ON")
            XCTAssertTrue(failedLog.contains("metricsID=BV1198FAIL"))
            XCTAssertTrue(failedLog.contains("videoRangeRelayClosedRecovery"))
            let failedLine = try XCTUnwrap(failedLog.split(separator: "\n").first { $0.contains("metricsID=BV1198FAIL") })
            XCTAssertTrue(failedLine.contains("build="), ".failed line must always include build=<CFBundleVersion>")
        }
    }

    // MARK: - 4. Disabling backgroundDiagnosticsLogEnabledKey cleanly turns off non-terminal file logging

    func testDisablingBackgroundDiagnosticsLogStopsNonTerminalFileLogging() async throws {
        try await withRestoredDiagnosticsDefaults(overlay: false, backgroundLog: false, simulateReleaseGating: true) {
            let (writer, logURL, cleanup) = try makeIsolatedLogWriter()
            defer { cleanup() }
            PlayerMetricsLog.setFileWriterOverrideForTesting(writer)

            XCTAssertFalse(PlayerPerformanceStore.isBackgroundFileLoggingEnabledCached)
            XCTAssertFalse(PlayerPerformanceStore.isOverlayEnabledCached)
            XCTAssertFalse(PlayerPerformanceStore.isDiagnosticsFileLoggingEnabled)
            XCTAssertFalse(PlayerPerformanceStore.isVerboseFileLoggingEnabled)

            PlayerMetricsLog.diagnostic("relayStart shouldNotWrite=1")
            PlayerMetricsLog.record(.firstFrame, metricsID: "BV1198OFF", message: "firstFrame ms=99")
            await writer.flushNow()

            XCTAssertFalse(
                FileManager.default.fileExists(atPath: logURL.path),
                "Disabling backgroundDiagnosticsLogEnabledKey must prevent non-terminal file writes"
            )

            // Critical terminal diagnostic still writes under release terminal budget and flushes immediately.
            PlayerMetricsLog.recordReleaseTerminalDiagnostic(
                event: "audioMediaServicesReset",
                metricsID: "BV1198OFFTERM",
                message: "recovering=1"
            )
            let afterTerminal = await waitForLogFile(at: logURL, containing: "event=audioMediaServicesReset")
            let terminalLog = try XCTUnwrap(afterTerminal)
            XCTAssertTrue(terminalLog.contains("build="))
            XCTAssertTrue(terminalLog.contains("BV1198OFFTERM"))
            XCTAssertFalse(terminalLog.contains("shouldNotWrite=1"))
            XCTAssertFalse(terminalLog.contains("BV1198OFF "))
        }
    }
}
