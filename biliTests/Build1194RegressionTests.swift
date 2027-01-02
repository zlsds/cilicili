import Combine
import Foundation
import QuartzCore
import SwiftUI
import UIKit
import XCTest

@testable import bili

@MainActor
final class Build1194RegressionTests: XCTestCase {

    // MARK: - 1. Long-Background Resume: Expired URL 403 & Relay isClosed

    private final class StubRangeStream: HLSRemoteRangeTransportStream, @unchecked Sendable {
        let urlResponse: URLResponse
        let chunks: AsyncThrowingStream<Data, Error>
        init(url: URL, payload: Data) {
            self.urlResponse = HTTPURLResponse(
                url: url,
                statusCode: 206,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Range": "bytes 0-0/\(payload.count)",
                    "Content-Length": "1",
                    "Accept-Ranges": "bytes",
                    "ETag": "\"build1194-v1\"",
                ])!
            self.chunks = AsyncThrowingStream { c in
                c.yield(Data(payload.prefix(1)))
                c.finish()
            }
        }
        func response() async throws -> URLResponse { urlResponse }
        func cancel() {}
    }

    private final class StubRangeTransport: HLSRemoteRangeTransport, @unchecked Sendable {
        let payload = Data(repeating: 0x5A, count: 4096)
        func start(request: URLRequest) -> any HLSRemoteRangeTransportStream {
            StubRangeStream(url: request.url!, payload: payload)
        }
    }

    func testRelayIsClosedAfterStopAndReturns403WhenAllApprovedURLsAreExpired() async throws {
        // Start valid with deadline = now + 1s, then wait past expiry (simulating long background) so serve() returns 403.
        let expiringDeadline = Int(Date().timeIntervalSince1970) + 1
        let expiringURL = URL(string: "https://upos-sz-mirrorcos.bilivideo.com/expiring.m4s?deadline=\(expiringDeadline)")!
        let scope = MPVStableVideoRangeRelayScope(
            sessionID: "build1194-expired-\(UUID().uuidString)",
            accountScope: "test-account",
            representationID: "id=80;codecs=avc1;bw=2000000",
            approvedURLs: [expiringURL],
            isAutomaticSelection: true
        )
        let relay = try MPVStableVideoRangeRelay(scope: scope, httpHeaders: [:], transport: StubRangeTransport())
        XCTAssertFalse(relay.isClosed)
        let localURL = try await relay.start()
        defer { relay.stop() }

        try await Task.sleep(nanoseconds: 1_300_000_000)

        var request = URLRequest(url: localURL)
        request.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
        let (_, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 403, "Expired signed URLs must return 403 Forbidden rather than 502")

        relay.stop()
        XCTAssertTrue(relay.isClosed, "Stopping relay must mark isClosed == true for foreground recovery detection")
    }

    // MARK: - 2. PlaybackAudioSession 350ms Trailing Owned Deactivation Coalescing

    func testAudioSessionCoalescesSingleTrailingAppInactiveWithin350msWindowAndInvalidatesOnSecond() async throws {
        let session = PlaybackAudioSession(deactivate: { true }, activate: { true })

        var activated = false
        session.activate(when: { true }) { ok in activated = ok }
        for _ in 0..<40 where !activated { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(activated)

        var deactivated = false
        session.deactivate { _, ok in deactivated = ok }
        for _ in 0..<40 where !deactivated { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(deactivated)

        let invalidationsBefore = session.externalInvalidationEpoch
        // Repeated .appInactive signals right after our own deactivation (e.g. ao_audiounit
        // double-firing during teardown) coalesce within the 350ms window without invalidating.
        session.debugHandleSessionSignalForTest(.appInactive)
        XCTAssertEqual(session.externalInvalidationEpoch, invalidationsBefore)

        session.debugHandleSessionSignalForTest(.appInactive)
        XCTAssertEqual(session.externalInvalidationEpoch, invalidationsBefore)

        // Once active again, an unowned .appInactive must invalidate immediately.
        activated = false
        session.activate(when: { true }) { ok in activated = ok }
        for _ in 0..<40 where !activated { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(activated)
        session.debugHandleSessionSignalForTest(.appInactive)
        XCTAssertEqual(session.externalInvalidationEpoch, invalidationsBefore + 1)
    }

    // MARK: - 3. CDN 4-Tier Latency Routing, Slow Avoidance & Cross-Vendor Diversity

    func testCDN4TierRoutingHistoricalWeakPriorAndSlowStartupAvoidance() {
        let scope = PlaybackCDNRouteHealthScope(networkClass: "wifi", protocolFamily: "automatic", networkGeneration: 42)
        let now = Date()
        let hostFast = URL(string: "https://upos-sz-mirrorcos.bilivideo.com/v.m4s?os=upos")!
        let hostUnknown = URL(string: "https://upos-sz-mirrorhw.bilivideo.com/v.m4s?os=upos")!
        let hostMedium = URL(string: "https://upos-sz-mirrorali.bilivideo.com/v.m4s?os=upos")!
        let hostSlow = URL(string: "https://upos-sz-estgoss.bilivideo.com/v.m4s?os=upos")!

        var model = PlaybackCDNRouteHealthModel()
        // Tier 0: single clean <180ms sample.
        model.record(
            PlaybackCDNRouteHealthSample(
                host: hostFast.host!, networkClass: "wifi", recordedAt: now.addingTimeInterval(-5),
                succeeded: true, isStartup: true, slowStartup: false, buffered: false, startupMilliseconds: 110),
            scope: scope, now: now)
        // Tier 2: medium 180-249ms.
        model.record(
            PlaybackCDNRouteHealthSample(
                host: hostMedium.host!, networkClass: "wifi", recordedAt: now.addingTimeInterval(-5),
                succeeded: true, isStartup: true, slowStartup: false, buffered: false, startupMilliseconds: 210),
            scope: scope, now: now)
        // Tier 3: slow >= 250ms.
        model.record(
            PlaybackCDNRouteHealthSample(
                host: hostSlow.host!, networkClass: "wifi", recordedAt: now.addingTimeInterval(-5),
                succeeded: true, isStartup: true, slowStartup: true, buffered: false, startupMilliseconds: 310),
            scope: scope, now: now)

        let plan = MPVDeclaredAutoRoutePlan.resolve(
            primary: hostSlow,
            backups: [hostMedium, hostUnknown, hostFast],
            requestedPreference: .automatic,
            scope: scope,
            healthSummary: { host, s in model.summary(host: host, scope: s, now: now) },
            isCellularNetwork: false,
            excludeBiliMCDN: true,
            now: now)
        XCTAssertEqual(plan.orderedURLs, [hostFast, hostUnknown, hostMedium, hostSlow])

        // Rehydrated 24h prior preserves historicalStartupMilliseconds without granting trustedSamples.
        let rehydrated = model.rehydratedFromDisk(networkGeneration: 43, now: now)
        let nextScope = PlaybackCDNRouteHealthScope(networkClass: "wifi", protocolFamily: "automatic", networkGeneration: 43)
        let priorSummary = rehydrated.summary(host: hostFast.host!, scope: nextScope, now: now)
        XCTAssertEqual(priorSummary.trustedSamples, 0)
        XCTAssertFalse(priorSummary.isTrustedCandidate)
        XCTAssertEqual(priorSummary.historicalPriorStartupMilliseconds, 110)

        // MPVSlowStartupHostAvoidance single-strike >=350ms, 2x hedge loss, <180ms recovery, generation invalidation.
        let avoidance = MPVSlowStartupHostAvoidance()
        let avoidHost = "upos-sz-mirrorbd.bilivideo.com"
        avoidance.recordVerifiedStartup(host: avoidHost, startupMilliseconds: 360, scope: scope, now: now)
        XCTAssertTrue(avoidance.isAvoided(host: avoidHost, scope: scope, now: now))
        avoidance.recordVerifiedStartup(host: avoidHost, startupMilliseconds: 120, scope: scope, now: now)
        XCTAssertFalse(avoidance.isAvoided(host: avoidHost, scope: scope, now: now))

        avoidance.recordHedgeLoss(host: avoidHost, scope: scope, now: now)
        XCTAssertFalse(avoidance.isAvoided(host: avoidHost, scope: scope, now: now))
        avoidance.recordHedgeLoss(host: avoidHost, scope: scope, now: now)
        XCTAssertTrue(avoidance.isAvoided(host: avoidHost, scope: scope, now: now))
        XCTAssertFalse(avoidance.isAvoided(host: avoidHost, scope: nextScope, now: now))
    }

    func testCDNVendorFamilyClassificationAndCrossVendorBackupSelection() {
        XCTAssertEqual(MPVStableVideoRangeRelay.CDNVendorFamily.classify(host: "upos-sz-mirrorcos.bilivideo.com"), .cos)
        XCTAssertEqual(MPVStableVideoRangeRelay.CDNVendorFamily.classify(host: "upos-sz-mirrorcosb.bilivideo.com"), .cos)
        XCTAssertEqual(MPVStableVideoRangeRelay.CDNVendorFamily.classify(host: "upos-sz-mirrorhw.bilivideo.com"), .hw)
        XCTAssertEqual(MPVStableVideoRangeRelay.CDNVendorFamily.classify(host: "upos-sz-mirrorali.bilivideo.com"), .ali)
        XCTAssertEqual(MPVStableVideoRangeRelay.CDNVendorFamily.classify(host: "upos-sz-mirrorbd.bilivideo.com"), .bd)
        XCTAssertEqual(MPVStableVideoRangeRelay.CDNVendorFamily.classify(host: "upos-sz-estgoss.bilivideo.com"), .estgoss)
        XCTAssertEqual(MPVStableVideoRangeRelay.CDNVendorFamily.classify(host: "cn-bj-ct-01-01.bilivideo.com"), .regional)

        let cosA = URL(string: "https://upos-sz-mirrorcos.bilivideo.com/v.m4s?os=upos")!
        let cosB = URL(string: "https://upos-sz-mirrorcosb.bilivideo.com/v.m4s?os=upos")!
        let hw = URL(string: "https://upos-sz-mirrorhw.bilivideo.com/v.m4s?os=upos")!
        XCTAssertEqual(
            MPVStableVideoRangeRelay.nextSequentialBackupURL(
                primaryURL: cosA,
                approvedURLs: [cosA, cosB, hw],
                attemptedURLs: [cosA],
                isAutomaticSelection: true),
            hw,
            "Cross-vendor backup (hw) must be preferred over same-vendor distinct host (cosB)")
    }

    // MARK: - 4. SessionStore.updateAccountUser Snapshot Sync

    func testSessionStoreUpdateAccountUserSyncsVersionAndThreadSafePlaybackScope() throws {
        let keychain = KeychainStore.inMemory(service: "cc.bili.tests.build1194.session.\(UUID().uuidString)")
        let store = SessionStore(keychain: keychain)
        defer { try? store.logout() }

        try store.saveLoginCookies(
            ["DedeUserID": "1001", "SESSDATA": "session-1001", "bili_jct": "csrf-1001"],
            credentialKind: .web)
        let versionBefore = store.accountConfigurationVersion
        let scopeBefore = store.threadSafePlaybackAccountScopeKey(multiAccountEnabled: true, guestModeEnabled: false)

        store.updateAccountUser(
            mid: 1001,
            user: NavUserInfo(
                isLogin: true, face: "https://i0.hdslb.com/avatar.jpg", uname: "UpdatedUser", mid: 1001, wbiImg: nil))

        XCTAssertGreaterThan(store.accountConfigurationVersion, versionBefore)
        let scopeAfter = store.threadSafePlaybackAccountScopeKey(multiAccountEnabled: true, guestModeEnabled: false)
        XCTAssertNotEqual(scopeAfter, scopeBefore)
    }

    // MARK: - 5. Formatters, LibraryStore & iPad Split Layout

    func testExactDateTimeCompactRelativeTimeAndLibraryStoreDefaults() {
        XCTAssertNil(BiliFormatters.exactDateTime(nil))
        XCTAssertNil(BiliFormatters.exactDateTime(0))
        XCTAssertNil(BiliFormatters.exactDateTime(-10))

        let exact = BiliFormatters.exactDateTime(1_767_225_600) // 2026-01-01 00:00:00 UTC
        XCTAssertNotNil(exact)
        XCTAssertEqual(exact?.count, 19)
        XCTAssertTrue(exact?.contains(":") == true)

        let nowTs = Int(Date().timeIntervalSince1970)
        XCTAssertEqual(BiliFormatters.compactRelativeTime(nowTs - 10), "刚刚")
        let crossYear = BiliFormatters.compactRelativeTime(1_577_836_800) // 2020-01-01 UTC
        XCTAssertEqual(crossYear.count, 8, "Cross-year compactRelativeTime must use YY-MM-DD")
        XCTAssertEqual(crossYear.filter { $0 == "-" }.count, 2)

        XCTAssertEqual(LibraryStore.defaultPlaybackCDNProbeRefreshIntervalMinutes, 60)

        let suite = "Build1194LibraryStore.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let lib = LibraryStore(userDefaults: defaults)
        XCTAssertFalse(lib.showsFirstFrameTimingHUD)
        lib.setShowsFirstFrameTimingHUD(true)
        XCTAssertTrue(lib.showsFirstFrameTimingHUD)
        XCTAssertTrue(LibraryStore(userDefaults: defaults).showsFirstFrameTimingHUD)

        XCTAssertEqual(MineSplitPaneLayout.resolve(width: 834, isRegular: true)?.railWidth, 304)
        XCTAssertEqual(MineSplitPaneLayout.resolve(width: 780, isRegular: true)?.railWidth, 280)
    }

    // MARK: - 6. Danmaku Expired Cursor Non-Pinning & Smart Mask Non-Finite Safety

    func testDanmakuExpiredItemsDoNotPinCursorAndSmartMaskGuardsNonFiniteTime() throws {
        let loader = DanmakuSmartMaskStreamLoader()
        XCTAssertNil(loader.frame(at: .nan))
        XCTAssertNil(loader.frame(at: .infinity))
        XCTAssertNil(loader.frame(at: -.infinity))

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 430, height: 242)
        window.rootViewController = UIViewController()
        window.isHidden = false
        let view = DanmakuSynchronizedLayerView(frame: CGRect(x: 0, y: 0, width: 430, height: 242))
        view.setClockMode(.standalone)
        window.rootViewController?.view.addSubview(view)
        view.layoutIfNeeded()
        defer {
            view.stop()
            window.isHidden = true
            window.rootViewController = nil
        }

        let items = (0..<80).map { i in
            DanmakuItem(id: "dm-\(i)", time: Double(i) * 0.2, mode: 1, fontSize: 25, color: 0xFFFFFF, text: "弹幕\(i)")
        }
        view.apply(
            configuration: DanmakuOverlayConfiguration(
                items: items, itemsRevision: 1, currentTime: 0.5, isPlaying: true, playbackRate: 1.0,
                isEnabled: true, hasPresentedPlayback: true, isLoadShedding: false,
                settings: DanmakuSettings(hidesInPortrait: false), topInset: 0, bottomInset: 0))
        view.debugScheduleForTesting(at: 0.5)
        // Jump ahead past early items; expired items must advance cursor rather than pinning it at 0.
        view.debugScheduleForTesting(at: 12.0)
        XCTAssertLessThan(view.debugPendingDanmakuCount, items.count)
        // Clearing items must reset cleanly.
        view.apply(
            configuration: DanmakuOverlayConfiguration(
                items: [], itemsRevision: 2, currentTime: 12.0, isPlaying: true, playbackRate: 1.0,
                isEnabled: true, hasPresentedPlayback: true, isLoadShedding: false,
                settings: DanmakuSettings(hidesInPortrait: false), topInset: 0, bottomInset: 0))
        XCTAssertTrue(view.debugActiveItemIDs.isEmpty)
        XCTAssertEqual(view.debugPendingDanmakuCount, 0)
    }

    // MARK: - 7. Physics Spring NaN Guard & First-Frame Host Redaction

    func testSpringNaNGuardAndFirstFrameCDNHostRedaction() {
        let nanSnap = VideoDetailContentSheetPolicy.snapTargetOffset(
            currentOffset: .nan, velocityY: .infinity, maxTravel: 200, isPausedCoverMode: true)
        XCTAssertTrue(nanSnap.isFinite)
        XCTAssertGreaterThanOrEqual(nanSnap, 0)
        XCTAssertLessThanOrEqual(nanSnap, 200)

        let driver = VideoDetailContentSheetDriver()
        driver.animate(to: .nan, duration: .nan, initialVelocity: .infinity)
        XCTAssertTrue(driver.outerOffset.isFinite)

        XCTAssertEqual(
            VideoDetailFirstFrameTimingPresentation.shortCDNHostLabel(from: "upos-sz-mirrorcos.bilivideo.com"),
            "mirrorcos")
        XCTAssertNil(VideoDetailFirstFrameTimingPresentation.shortCDNHostLabel(from: "114.114.114.114"))
        XCTAssertNil(VideoDetailFirstFrameTimingPresentation.shortCDNHostLabel(from: nil))
    }

    // MARK: - 8. SystemBackGestureDelegateLease Out-Of-Order Release

    func testSystemBackGestureDelegateLeaseRestoresRootDelegateOnOutOfOrderRelease() {
        final class DummyDelegate: NSObject, UIGestureRecognizerDelegate {}
        let nav = UINavigationController(rootViewController: UIViewController())
        _ = nav.view
        let originalDelegate = nav.interactivePopGestureRecognizer?.delegate
        let ownerA = DummyDelegate()
        let ownerB = DummyDelegate()
        let leaseA = SystemBackGestureDelegateLease()
        let leaseB = SystemBackGestureDelegateLease()

        leaseA.acquire(in: nav, owner: ownerA)
        leaseB.acquire(in: nav, owner: ownerB)
        XCTAssertTrue(nav.interactivePopGestureRecognizer?.delegate === ownerB)

        // Release A first, then B — original root delegate must be restored.
        leaseA.release()
        leaseB.release()
        XCTAssertTrue(nav.interactivePopGestureRecognizer?.delegate === originalDelegate)
    }
}
