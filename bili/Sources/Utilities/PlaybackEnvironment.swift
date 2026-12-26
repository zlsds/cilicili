import Combine
import CoreMedia
import CryptoKit
import Foundation
import Network
import QuartzCore
import UIKit
import VideoToolbox

nonisolated enum AppMemoryPressureLevel: Equatable, Sendable {
    case warning, critical
}

nonisolated struct AppMemoryPressureCooldownPolicy: Sendable {
    let minimumWarningInterval: TimeInterval
    private(set) var lastHandledDate: Date?
    init(minimumWarningInterval: TimeInterval = 2.0) { self.minimumWarningInterval = minimumWarningInterval }
    mutating func shouldHandle(level: AppMemoryPressureLevel, now: Date) -> Bool {
        if level == .warning, let lastHandledDate, now.timeIntervalSince(lastHandledDate) < minimumWarningInterval {
            return false
        }
        lastHandledDate = now
        return true
    }
}

final class AppMemoryPressureMonitor: @unchecked Sendable {
    static let shared = AppMemoryPressureMonitor()
    private let lock = NSLock()
    private var source: DispatchSourceMemoryPressure?
    private var cooldownPolicy = AppMemoryPressureCooldownPolicy()
    private init() {}
    func start() {
        lock.withLock {
            guard source == nil else { return }
            let pressureSource = DispatchSource.makeMemoryPressureSource(
                eventMask: [.warning, .critical], queue: .global(qos: .utility))
            pressureSource.setEventHandler { [weak self, weak pressureSource] in
                guard let self, let pressureSource else { return }
                self.handleMemoryPressure(level: pressureSource.data.contains(.critical) ? .critical : .warning)
            }
            source = pressureSource
            pressureSource.resume()
        }
    }
    private func handleMemoryPressure(level: AppMemoryPressureLevel) {
        guard lock.withLock({ cooldownPolicy.shouldHandle(level: level, now: Date()) }) else { return }
        MemoryPressureEvictionCoordinator.evict(level: level, cancelInFlightImageLoads: false)
    }
}

nonisolated enum MemoryPressureEvictionCoordinator {
    static func evict(
        level: AppMemoryPressureLevel,
        cancelInFlightImageLoads: Bool = false,
        cleansTemporaryFiles: Bool = true
    ) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { evictMainActorCaches() }
        } else {
            Task { @MainActor in evictMainActorCaches() }
        }
        evictSynchronousNonisolatedCaches(level: level)
        Task(priority: .utility) {
            await evictAsyncCaches(
                cancelInFlightImageLoads: cancelInFlightImageLoads,
                cleansTemporaryFiles: cleansTemporaryFiles)
        }
    }

    static func evictNow(
        level: AppMemoryPressureLevel,
        cancelInFlightImageLoads: Bool = false,
        cleansTemporaryFiles: Bool = true
    ) async {
        await MainActor.run { evictMainActorCaches() }
        evictSynchronousNonisolatedCaches(level: level)
        await evictAsyncCaches(
            cancelInFlightImageLoads: cancelInFlightImageLoads,
            cleansTemporaryFiles: cleansTemporaryFiles)
    }

    static func evictForBackground() {
        if Thread.isMainThread {
            MainActor.assumeIsolated { evictMainActorCaches() }
        } else {
            Task { @MainActor in evictMainActorCaches() }
        }
        evictSynchronousNonisolatedCaches(level: .critical)
        Task(priority: .utility) {
            await evictBackgroundAsyncCaches()
        }
    }

    static func evictForBackgroundNow() async {
        await MainActor.run { evictMainActorCaches() }
        evictSynchronousNonisolatedCaches(level: .critical)
        await evictBackgroundAsyncCaches()
    }

    @MainActor private static func evictMainActorCaches() {
        RemoteImageDisplayMemoryCache.shared.clear()
        BiliEmoteMemoryCache.clear()
    }

    private static func evictSynchronousNonisolatedCaches(level: AppMemoryPressureLevel) {
        BiliAPIDecodedObjectCache.shared.clear()
        BiliCommentFirstPageCache.shared.clear()
        DailyPicksDiskStore.shared.evictInMemoryCacheIfIdle()
        if level == .critical {
            BiliURLSessionFactory.imageURLCache.removeAllCachedResponses()
        }
    }

    private static func evictBackgroundAsyncCaches() async {
        await RemoteImageCache.shared.clearMemoryCache(cancelInFlight: false)
        await VideoRangeCache.shared.clearHotMemoryCache()
        await BiliAPIResponseMemoryCache.shared.clearMemoryOnly()
        await ProgressiveMediaSegmentCache.shared.clear()
        await DanmakuResourceCache.shared.clear()
        await HLSRenditionCache.shared.clearMemoryCache()
        await DynamicFeedWarmCache.shared.clear()
        await DynamicAuthorFirstPagePrefetchCache.shared.clearAll()
        DailyPicksDiskStore.shared.evictInMemoryCacheIfIdle()
    }

    private static func evictAsyncCaches(
        cancelInFlightImageLoads: Bool,
        cleansTemporaryFiles: Bool
    ) async {
        await RemoteImageCache.shared.clearMemoryCache(cancelInFlight: cancelInFlightImageLoads)
        await VideoRangeCache.shared.clearHotMemoryCache()
        await BiliAPIResponseMemoryCache.shared.clearMemoryOnly()
        await ProgressiveMediaSegmentCache.shared.clear()
        await DanmakuResourceCache.shared.clear()
        await HLSRenditionCache.shared.clearMemoryCache()
        await PlayURLCache.shared.clearMemoryCache()
        await VideoPreloadCenter.shared.clearMemoryCache()
        await DynamicFeedWarmCache.shared.clear()
        if cleansTemporaryFiles {
            _ = ZoomyTemporaryMediaMaintenance.cleanupTemporaryFiles()
        }
    }
}

@MainActor private final class WeakDisplayLinkProxy: NSObject {
    private let onFire: @MainActor (CADisplayLink) -> Void
    init(onFire: @escaping @MainActor (CADisplayLink) -> Void) {
        self.onFire = onFire
        super.init()
    }
    @objc func handleTick(_ link: CADisplayLink) { onFire(link) }
}

@MainActor final class RefreshRateManager: NSObject {
    static let shared = RefreshRateManager()
    static let isEnabledKey = "cc.bili.display.force120HzScrollingEnabled.v1"
    static let displayLinkRunLoopMode: RunLoop.Mode = .tracking
    private var displayLink: CADisplayLink?
    private(set) var isForce120HzEnabled = false
    private(set) var isPausedForAppLifecycle = false
    private(set) var isPausedForPowerOrThermalConstraint = false
    private var lifecycleObservers: [NSObjectProtocol] = []
    private var shouldPauseDisplayLink: Bool { isPausedForAppLifecycle || isPausedForPowerOrThermalConstraint }
    var isDisplayLinkActive: Bool { displayLink.map { !$0.isPaused } ?? false }
    init(observesApplicationLifecycle: Bool = true) {
        super.init()
        guard observesApplicationLifecycle else { return }
        let processInfo = ProcessInfo.processInfo
        isPausedForPowerOrThermalConstraint = Self.isPowerOrThermalConstrained(
            isLowPowerMode: processInfo.isLowPowerModeEnabled, thermalState: processInfo.thermalState)
        let center = NotificationCenter.default
        lifecycleObservers = [
            center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) {
                [weak self] _ in Task { @MainActor [weak self] in self?.handleAppWillResignActive() }
            },
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) {
                [weak self] _ in Task { @MainActor [weak self] in self?.handleAppWillResignActive() }
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) {
                [weak self] _ in Task { @MainActor [weak self] in self?.handleAppDidBecomeActive() }
            },
            center.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) {
                [weak self] _ in Task { @MainActor [weak self] in self?.refreshPowerAndThermalConstraint() }
            },
            center.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) {
                [weak self] _ in Task { @MainActor [weak self] in self?.refreshPowerAndThermalConstraint() }
            },
        ]
    }
    isolated deinit {
        displayLink?.invalidate()
        lifecycleObservers.forEach { NotificationCenter.default.removeObserver($0) }
    }
    nonisolated static func isPowerOrThermalConstrained(
        isLowPowerMode: Bool, thermalState: ProcessInfo.ThermalState
    ) -> Bool {
        isLowPowerMode || thermalState == .serious || thermalState == .critical
    }
    func restorePersistedPreference() {
        setForce120HzEnabled(UserDefaults.standard.bool(forKey: Self.isEnabledKey), persists: false)
    }
    func setForce120HzEnabled(_ isEnabled: Bool, persists: Bool = true) {
        if persists { UserDefaults.standard.set(isEnabled, forKey: Self.isEnabledKey) }
        isForce120HzEnabled = isEnabled
        if isEnabled { enableForce120Hz() } else { disableForce120Hz() }
    }
    func enableForce120Hz() {
        isForce120HzEnabled = true
        if let displayLink {
            displayLink.isPaused = shouldPauseDisplayLink
            return
        }
        let proxy = WeakDisplayLinkProxy { [weak self] link in self?.displayLinkDidFire(link) }
        let link = CADisplayLink(target: proxy, selector: #selector(WeakDisplayLinkProxy.handleTick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 120, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: Self.displayLinkRunLoopMode)
        link.isPaused = shouldPauseDisplayLink
        displayLink = link
    }
    func disableForce120Hz() {
        isForce120HzEnabled = false
        displayLink?.invalidate()
        displayLink = nil
    }
    func handleAppWillResignActive() {
        isPausedForAppLifecycle = true
        displayLink?.isPaused = true
    }
    func handleAppDidBecomeActive() {
        isPausedForAppLifecycle = false
        guard isForce120HzEnabled else { return }
        if let displayLink { displayLink.isPaused = shouldPauseDisplayLink } else { enableForce120Hz() }
    }
    func refreshPowerAndThermalConstraint() {
        let processInfo = ProcessInfo.processInfo
        updatePowerAndThermalConstraint(
            isLowPowerMode: processInfo.isLowPowerModeEnabled, thermalState: processInfo.thermalState)
    }
    func updatePowerAndThermalConstraint(isLowPowerMode: Bool, thermalState: ProcessInfo.ThermalState) {
        let constrained = Self.isPowerOrThermalConstrained(
            isLowPowerMode: isLowPowerMode, thermalState: thermalState)
        isPausedForPowerOrThermalConstraint = constrained
        guard isForce120HzEnabled else { return }
        if let displayLink {
            displayLink.isPaused = shouldPauseDisplayLink
        } else if !shouldPauseDisplayLink {
            enableForce120Hz()
        }
    }
    private func displayLinkDidFire(_: CADisplayLink) {}
}

@MainActor final class TaskDebouncer {
    private var task: Task<Void, Never>?
    func schedule(delay: Duration = .milliseconds(350), action: @escaping @MainActor () async -> Void) {
        task?.cancel()
        task = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await action()
        }
    }
    func cancel() {
        task?.cancel()
        task = nil
    }
}

nonisolated enum AVPlayerStartupPathOptimizationExperiment {
    static func stored() -> Bool { true }
    static func playerCreationWarmupWait(normalBudget _: TimeInterval) -> TimeInterval { 0 }
    static func diagnosticStateTitle(for isEnabled: Bool?) -> String {
        isEnabled.map { $0 ? "on" : "off" } ?? "unknown"
    }
    static func sampleGroupStateTitle(for isEnabled: Bool?) -> String {
        isEnabled.map { $0 ? "启动链路：已启用" : "启动链路：未启用" } ?? "启动链路：旧样本未知"
    }
    static func playerCreationMode(_ rawValue: String?) -> (key: String, title: String) {
        switch rawValue {
        case "immediateCreate", "immediateCreateExperiment": ("immediateCreate", "播放器：即时创建")
        case "packetGate": ("packetGate", "播放器：40ms 预热门槛")
        default: ("unknown", "播放器：旧样本未知")
        }
    }
}

nonisolated enum PiliPlusStylePlayURLSelectionExperiment {
    static let currentStrategyKey = "piliPlusTargetFirstCompatibilityRescueV18"
    static let webpageHedgeDelayNanoseconds: UInt64 = 280_000_000
    private static let legacyStrategies: [(needle: String, key: String, title: String)] = [
        ("strategy=piliPlusConditionalWBIRescueV17", "piliPlusConditionalWBIRescueV17", "取流策略：V17"),
        ("strategy=piliPlusPromptWinnerCancellationV16", "piliPlusPromptWinnerCancellationV16", "取流策略：V16"),
        ("strategy=piliPlusBaseQualitySelectionV15", "piliPlusBaseQualitySelectionV15", "取流策略：V15"),
        ("strategy=piliPlusWBIKeyRefreshRecoveryV14", "piliPlusWBIKeyRefreshRecoveryV14", "取流策略：V14"),
        ("strategy=piliPlusWBIResponseDiagnosticsV13", "piliPlusWBIResponseDiagnosticsV13", "取流策略：V13"),
        ("strategy=piliPlusImmediateStreamingWebpageHedgeV12", "piliPlusImmediateStreamingWebpageHedgeV12", "取流策略：V12"),
        ("strategy=piliPlusStreamingWebpagePlayInfoV11", "piliPlusStreamingWebpagePlayInfoV11", "取流策略：V11"),
        ("strategy=piliPlusScopedWBIHealthV10", "piliPlusScopedWBIHealthV10", "取流策略：V10"),
        ("strategy=piliPlusCancellableWebpageHedgeV9", "piliPlusCancellableWebpageHedgeV9", "取流策略：V9"),
        ("strategy=piliPlusBaseQualityWBIWebpageRaceV8", "piliPlusBaseQualityWBIWebpageRaceV8", "取流策略：V8"),
        ("strategy=piliPlusStandardWBIWebpageRaceV7", "piliPlusStandardWBIWebpageRaceV7", "取流策略：V7"),
        ("strategy=piliPlusStandardWBIRaceV6", "piliPlusStandardWBIRaceV6", "取流策略：V6"),
        ("strategy=piliPlusLegacyFirstFallbackV5", "piliPlusLegacyFirstFallbackV5", "取流策略：V5"),
        ("strategy=piliPlusStaggeredRescueV4", "piliPlusStaggeredRescueV4", "取流策略：V4"),
        ("strategy=piliPlusTargetRescueV3", "piliPlusTargetRescueV3", "取流策略：V3"),
        ("route=singleWBITargetQ", "piliPlusTargetRaceV2", "取流策略：V2"),
        ("route=singleWBIBaseQ80", "piliPlusSingleResponseV1", "取流策略：V1")]
    static func stored() -> Bool { true }
    static func diagnosticStateTitle(for isEnabled: Bool?) -> String {
        isEnabled.map { $0 ? "on" : "off" } ?? "unknown"
    }
    static func sampleGroupStateTitle(for isEnabled: Bool?) -> String {
        isEnabled.map { $0 ? "PiliPlus AV1 取流：已启用" : "PiliPlus AV1 取流：未启用" } ?? "PiliPlus AV1 取流：旧样本未知"
    }
    static func sampleGroupStrategy(startupSchedulerMessage: String?, isEnabled: Bool?) -> (key: String, title: String)
    {
        guard isEnabled == true else {
            return isEnabled == false ? ("disabled", "取流策略：非 PiliPlus") : ("unknown", "取流策略：旧样本未知")
        }
        let message = startupSchedulerMessage ?? ""
        if message.contains("fallbackDeadline=on") {
            return (PlayableFallbackDeadlineExperiment.strategyKey, "取流策略：V18 + 降级限时实验")
        }
        if message.contains("strategy=\(currentStrategyKey)") { return (currentStrategyKey, "取流策略：V18") }
        for item in legacyStrategies where message.contains(item.needle) { return (item.key, item.title) }
        return ("piliPlusUnknown", "取流策略：旧样本未知")
    }
}

nonisolated enum PlayableFallbackDeadlineExperiment {
    static let storageKey = "cc.bili.playback.playableFallbackDeadlineExperimentEnabled.v1"
    static let defaultIsEnabled = false
    static let strategyKey = "piliPlusPlayableFallbackDeadlineV1"
    static let fullFallbackGraceNanoseconds: UInt64 = 650_000_000
    static func stored(in userDefaults: UserDefaults = .standard) -> Bool {
        userDefaults.object(forKey: storageKey) as? Bool ?? defaultIsEnabled
    }
    enum FallbackReason: String, Sendable, Equatable {
        case verifiedUnavailable
        case experimentTimeout
        case automaticCompatibilityFallback
    }
    static func allowsEarlyReturn(isEnabled: Bool, hasPlayableFallback: Bool) -> Bool {
        isEnabled && hasPlayableFallback
    }
    static func effectiveFullFallbackDeadlineNanoseconds(isEnabled: Bool, hasPlayableFallback: Bool) -> UInt64? {
        guard allowsEarlyReturn(isEnabled: isEnabled, hasPlayableFallback: hasPlayableFallback) else { return nil }
        return fullFallbackGraceNanoseconds
    }
}

nonisolated struct HLSStartupPacketWarmupResult: Equatable, Sendable {
    let videoReady, audioReady: Bool
    var isReady: Bool { videoReady && audioReady }
    var diagnosticState: String { "video=\(videoReady ? "ready" : "skip") audio=\(audioReady ? "ready" : "skip")" }
}

nonisolated enum NativePlaybackControlsExperiment {
    static let storageKey = "cc.bili.playback.nativePlaybackControlsExperimentEnabled.v1"
    static let primaryDefaultMigrationKey = "cc.bili.playback.nativePlaybackControlsPrimaryDefaultMigration.v2"
    static let overlayModeStorageKey = "cc.bili.playback.nativePlaybackControlsOverlayMode.v1"
    static let customOverlayDefaultMigrationKey = "cc.bili.playback.nativeSurfaceCustomOverlayDefaultMigration.v1"
    static let speedsStorageKey = "cc.bili.playback.nativePlaybackControlsSpeedsEnabled.v1"
    static let showsPlaybackControlsStorageKey = "cc.bili.playback.nativePlaybackControlsShowsPlaybackControls.v1"
    static let allowsPictureInPicturePlaybackStorageKey =
        "cc.bili.playback.nativePlaybackControlsAllowsPictureInPicturePlayback.v1"
    static let retiredKeys: [String] = [storageKey, primaryDefaultMigrationKey, overlayModeStorageKey,
        customOverlayDefaultMigrationKey, speedsStorageKey, showsPlaybackControlsStorageKey,
        allowsPictureInPicturePlaybackStorageKey]
    static let defaultIsEnabled = true
    static let defaultAllowsPictureInPicturePlayback = false
    static func stored(in _: UserDefaults = .standard) -> Bool { true }
    static func storedSpeedsEnabled(in _: UserDefaults = .standard) -> Bool { true }
    static func storedShowsPlaybackControls(in _: UserDefaults = .standard) -> Bool { false }
    static func usesSystemPlaybackControlsUI(in _: UserDefaults = .standard) -> Bool { false }
    static func usesCustomControlsOverlay(in _: UserDefaults = .standard) -> Bool { true }
    static func usesNativeSurfaceGestureController(in _: UserDefaults = .standard) -> Bool { false }
    static func storedAllowsPictureInPicturePlayback(in _: UserDefaults = .standard, fallback: Bool? = nil) -> Bool {
        fallback ?? defaultAllowsPictureInPicturePlayback
    }
}

nonisolated enum RelatedPlaybackStartupPackageWarmupPolicy {
    static func isEligible(environment: PlaybackEnvironment) -> Bool {
        environment.networkClass == .wifi && !environment.isLowPowerModeEnabled && !environment.isThermallyConstrained
    }
    static func diagnosticStateTitle(for isEnabled: Bool?) -> String {
        switch isEnabled {
        case true: "相关推荐首包：已启用"
        case false: "相关推荐首包：历史未启用"
        case nil: "相关推荐首包：旧样本未知"
        }
    }
    static func diagnosticMessage(event: String, targetBVID: String, result: String, packageState: String? = nil,
        leadMilliseconds: Int? = nil) -> String {
        var parts = ["relatedStartupPackageWarmup", "event=\(event)", "target=\(targetBVID)", "result=\(result)"]
        if let packageState { parts.append("package=\(packageState)") }
        if let leadMilliseconds { parts.append("lead=\(leadMilliseconds)ms") }
        return parts.joined(separator: " ")
    }
}

nonisolated enum RelatedPlaybackStartupPackageWarmupDisposition: String, Sendable {
    case cacheHit, joined, started, missingPlayURL, budgetSkipped, notApplicable
}

nonisolated struct RelatedPlaybackStartupPackageWarmupTrace: Sendable {
    let disposition: RelatedPlaybackStartupPackageWarmupDisposition
    let startedAt: Date
    func leadMilliseconds(at date: Date = Date()) -> Int {
        max(0, Int((date.timeIntervalSince(startedAt) * 1_000).rounded()))
    }
}

nonisolated enum RelatedPlaybackEarlyPlayURLPrefetchPolicy {
    static func isEligible(environment: PlaybackEnvironment) -> Bool {
        RelatedPlaybackStartupPackageWarmupPolicy.isEligible(environment: environment)
    }
    static func diagnosticStateTitle(for isEnabled: Bool?) -> String {
        switch isEnabled {
        case true: "相关推荐早取：已启用"
        case false: "相关推荐早取：历史未启用"
        case nil: "相关推荐早取：旧样本未知"
        }
    }
    static func diagnosticMessage(event: String, targetBVID: String,
        disposition: RelatedPlaybackEarlyPlayURLPrefetchDisposition, leadMilliseconds: Int? = nil) -> String {
        var parts = ["relatedEarlyPlayURLPrefetch", "event=\(event)", "target=\(targetBVID)",
            "result=\(disposition.rawValue)", "mediaWarm=off"]
        if let leadMilliseconds { parts.append("lead=\(leadMilliseconds)ms") }
        return parts.joined(separator: " ")
    }
}

nonisolated enum RelatedPlaybackEarlyPlayURLPrefetchDisposition: String, Sendable {
    case cacheHit, joined, started
}

nonisolated struct RelatedPlaybackEarlyPlayURLPrefetchTrace: Sendable {
    let disposition: RelatedPlaybackEarlyPlayURLPrefetchDisposition
    let startedAt: Date
    func leadMilliseconds(at date: Date = Date()) -> Int {
        max(0, Int((date.timeIntervalSince(startedAt) * 1_000).rounded()))
    }
}

// Probes count a bounded prefix; never accumulate the response body. The playback data path is unchanged.
nonisolated enum PlaybackBoundedPrefixProbe {
    static func read(_ request: URLRequest, limit: Int, smallBareHostLimit: Int = 0, requireExactPrefix:Bool=false,onVerifiedFirstByte:(@Sendable()->Void)?=nil) async throws -> (response:HTTPURLResponse,count:Int) {
        try Task.checkCancellation()
        let lease=BiliPlaybackNetworkSessionPool.shared.playbackProbeSessionLease()
        defer{withExtendedLifetime(lease){}}
        return try await SharedBoundedPrefixProbe.read(request,limit:limit,smallBareHostLimit:smallBareHostLimit,requireExactPrefix:requireExactPrefix,onVerifiedFirstByte:onVerifiedFirstByte,session:lease.session)
    }
}

enum PlaybackStartupURLProbeService {
    private static let throughputCandidateLimit = 4
    static func rankVariantCandidates(for variant: PlayVariant, cdnPreference: PlaybackCDNPreference,
        headers: [String: String]) async {
        let environment = PlaybackEnvironment.current
        guard !environment.shouldPreferConservativePlayback else { return }
        let scope = PlaybackCDNRouteHealthScope.current(networkClass: environment.networkClass)
        await rankURLs(
            candidateURLs(
                primary: variant.videoURL,
                backups: variant.videoStream?.backupPlayURLs(cdnPreference: cdnPreference) ?? []),
            headers: headers, byteLimit: environment.networkClass == .wifi ? 512 * 1024 : 256 * 1024, timeout: 1.8,
            scope: scope, networkClass: environment.networkClass)
        if variant.audioURL != nil {
            await rankURLs(
                candidateURLs(
                    primary: variant.audioURL,
                    backups: variant.audioStream?.backupPlayURLs(cdnPreference: cdnPreference) ?? []),
                headers: headers, byteLimit: 128 * 1024, timeout: 1.4,
                scope: scope, networkClass: environment.networkClass)
        }
    }
    private static func candidateURLs(primary: URL?, backups: [URL]) -> [URL] {
        Array(([primary].compactMap { $0 } + backups).removingDuplicates().prefix(throughputCandidateLimit))
    }
    private static func rankURLs(_ urls: [URL], headers: [String: String], byteLimit: Int, timeout: TimeInterval,
        scope: PlaybackCDNRouteHealthScope, networkClass: PlaybackEnvironment.NetworkClass) async {
        guard urls.count > 1 else { return }
        for url in urls {
            guard !Task.isCancelled, scope.isCurrent() else { return }
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            request.timeoutInterval = timeout
            request.networkServiceType = .background
            for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
            request.setValue("bytes=0-\(byteLimit - 1)", forHTTPHeaderField: "Range")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            let started = ContinuousClock.now
            do {
                let sample = try await PlaybackBoundedPrefixProbe.read(request, limit: byteLimit)
                guard !Task.isCancelled, scope.isCurrent() else { return }
                if sample.count >= 8192, let responder = sample.response.url {
                    let elapsed = ContinuousClock.now - started
                    let ms = Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
                    PlaybackURLPreferenceStore.shared.record(url: responder, elapsedMilliseconds: max(1, ms),
                        bytes: Int64(sample.count), succeeded: true, networkClass: networkClass)
                }
            } catch {
                guard !Task.isCancelled, scope.isCurrent() else { return }
                // Only penalize a positively identified failing request, not cancellation or an HTTP policy response.
                if let cause = error as? URLError,
                   [.cannotConnectToHost, .timedOut, .networkConnectionLost].contains(cause.code),
                   let failed = cause.failingURL, failed.host?.lowercased() == url.host?.lowercased() {
                    PlaybackURLPreferenceStore.shared.record(url: failed, elapsedMilliseconds: timeout * 1000,
                        bytes: 0, succeeded: false, networkClass: networkClass)
                }
            }
            try? await Task.sleep(nanoseconds: 120_000_000)
        }
    }
}

nonisolated enum PlaybackStartupRequestSchedulingPolicy {
    static let staggeredFallbackDelayNanoseconds: UInt64 = 180_000_000
    static let wbiFailureThreshold = 2
    static let wbiFailureWindow: TimeInterval = 20
    static let wbiSuppressionDuration: TimeInterval = 30
    static let wbiRouteHintDuration: TimeInterval = 2 * 60
}

nonisolated final class StartupPlayURLRequestLease: @unchecked Sendable {
    private let lock = NSLock()
    private var active = true
    var isActive: Bool { lock.withLock { active } }
    func invalidate() { lock.withLock { active = false } }
}

nonisolated enum StartupPlayURLFeedbackEligibility {
    static func allows(_ lease: StartupPlayURLRequestLease?) -> Bool { lease?.isActive ?? true }
}

nonisolated enum StartupPlayURLRequestSource: String, Sendable {
    case foreground, preload
    var recordsSchedulerFeedback: Bool { self == .foreground }
}

nonisolated struct StartupWBISuppressionStatus: Equatable, Sendable {
    let reason: String
    let remainingMilliseconds: Int
}

nonisolated enum StartupWBIHealthUpdate: Equatable, Sendable {
    case observed(consecutiveFailures: Int)
    case suppressed(StartupWBISuppressionStatus)
}

actor StartupWBIHealthStore {
    private let failureThreshold: Int
    private let failureWindow, suppressionDuration: TimeInterval
    private var consecutiveFailures = 0
    private var lastFailureAt, suppressionUntil: TimeInterval?
    private var suppressionReason: String?
    init(failureThreshold: Int = PlaybackStartupRequestSchedulingPolicy.wbiFailureThreshold,
        failureWindow: TimeInterval = PlaybackStartupRequestSchedulingPolicy.wbiFailureWindow,
        suppressionDuration: TimeInterval = PlaybackStartupRequestSchedulingPolicy.wbiSuppressionDuration) {
        self.failureThreshold = max(failureThreshold, 1)
        self.failureWindow = max(failureWindow, 0)
        self.suppressionDuration = max(suppressionDuration, 1)
    }
    func suppressionStatus(now: TimeInterval = Date().timeIntervalSinceReferenceDate) -> StartupWBISuppressionStatus? {
        guard let suppressionUntil, now < suppressionUntil else {
            self.suppressionUntil = nil
            suppressionReason = nil
            return nil
        }
        return StartupWBISuppressionStatus(reason: suppressionReason ?? "unknown",
            remainingMilliseconds: max(Int(((suppressionUntil - now) * 1000).rounded()), 1))
    }
    @discardableResult func recordSuccess() -> Bool {
        let didReset = consecutiveFailures > 0
        consecutiveFailures = 0
        lastFailureAt = nil
        return didReset
    }
    func recordFailure(reason: String, now: TimeInterval = Date().timeIntervalSinceReferenceDate)
        -> StartupWBIHealthUpdate {
        if let status = suppressionStatus(now: now) { return .suppressed(status) }
        if let lastFailureAt, now - lastFailureAt > failureWindow { consecutiveFailures = 0 }
        consecutiveFailures += 1
        lastFailureAt = now
        guard consecutiveFailures >= failureThreshold else {
            return .observed(consecutiveFailures: consecutiveFailures)
        }
        consecutiveFailures = 0
        lastFailureAt = nil
        suppressionUntil = now + suppressionDuration
        suppressionReason = reason
        return .suppressed(
            StartupWBISuppressionStatus(
                reason: reason, remainingMilliseconds: Int((suppressionDuration * 1000).rounded())))
    }
}

nonisolated struct StartupWBIRouteHintKey: Hashable, Sendable {
    let bvid: String
    let cid, requestedQuality: Int
    let accountMID: Int?
    let credentialVersion: Int
}

nonisolated enum StartupWBIRouteHint: String, Equatable, Sendable {
    case compatibilityWBI, webpageOnly
}

actor StartupWBIRouteHintStore {
    private struct Entry: Sendable {
        let hint: StartupWBIRouteHint
        let expiresAt: TimeInterval
    }
    private let duration: TimeInterval
    private let limit: Int
    private var entries = [StartupWBIRouteHintKey: Entry]()
    init(duration: TimeInterval = PlaybackStartupRequestSchedulingPolicy.wbiRouteHintDuration, limit: Int = 64) {
        self.duration = max(duration, 1)
        self.limit = max(limit, 1)
    }
    func hint(for key: StartupWBIRouteHintKey, now: TimeInterval = Date().timeIntervalSinceReferenceDate)
        -> StartupWBIRouteHint? {
        guard let entry = entries[key] else { return nil }
        guard entry.expiresAt > now else {
            entries[key] = nil
            return nil
        }
        return entry.hint
    }
    func store(_ hint: StartupWBIRouteHint, for key: StartupWBIRouteHintKey,
        now: TimeInterval = Date().timeIntervalSinceReferenceDate) {
        entries[key] = Entry(hint: hint, expiresAt: now + duration)
        guard entries.count > limit else { return }
        entries.sorted { $0.value.expiresAt < $1.value.expiresAt }.prefix(entries.count - limit).forEach {
            entries[$0.key] = nil
        }
    }
    func clear(containing bvid: String) { entries.keys.filter { $0.bvid == bvid }.forEach { entries[$0] = nil } }
    func clear() { entries.removeAll() }
}

nonisolated enum StartupPlayURLRoute: String, CaseIterable, Hashable, Sendable {
    case webpage, wbi
}

nonisolated struct StartupPlayURLSchedulingDecision: Equatable, Sendable {
    let primaryRoute, fallbackRoute: StartupPlayURLRoute?
    static let race = StartupPlayURLSchedulingDecision(primaryRoute: nil, fallbackRoute: nil)
    var usesStaggeredFallback: Bool { primaryRoute != nil && fallbackRoute != nil }
    func preferringWBIForPiliPlus(piliPlusStyleEnabled: Bool, wbiAvailable: Bool) -> StartupPlayURLSchedulingDecision {
        piliPlusStyleEnabled && wbiAvailable
            ? StartupPlayURLSchedulingDecision(primaryRoute: .wbi, fallbackRoute: .webpage) : self
    }
    var diagnosticMessage: String {
        guard let primaryRoute, let fallbackRoute else { return "startupScheduler=adaptive mode=race learning" }
        let delayMilliseconds = PlaybackStartupRequestSchedulingPolicy.staggeredFallbackDelayNanoseconds / 1_000_000
        return
            "startupScheduler=adaptive mode=staggered primary=\(primaryRoute.rawValue) fallback=\(fallbackRoute.rawValue) delay=\(delayMilliseconds)ms"
    }
    func defersWebpageFallbackUntilWBIFailure(piliPlusStyleEnabled: Bool) -> Bool {
        piliPlusStyleEnabled && primaryRoute == .wbi && fallbackRoute == .webpage
    }
    func diagnosticMessage(piliPlusStyleEnabled: Bool) -> String {
        guard defersWebpageFallbackUntilWBIFailure(piliPlusStyleEnabled: piliPlusStyleEnabled) else {
            return diagnosticMessage
        }
        let delayMilliseconds = PiliPlusStylePlayURLSelectionExperiment.webpageHedgeDelayNanoseconds / 1_000_000
        let startMode = delayMilliseconds == 0 ? "immediate" : "delayed"
        return
            "startupScheduler=adaptive mode=hedged primary=wbi fallback=webpage delay=\(delayMilliseconds)ms start=\(startMode) cancel=promptWaiter+underlying"
    }
}

nonisolated struct StartupPlayURLRoutingPlan: Equatable, Sendable {
    let schedulingDecision: StartupPlayURLSchedulingDecision
    let shouldRaceWBI, defersWebpageFallbackUntilWBIFailure: Bool
    init(schedulingDecision: StartupPlayURLSchedulingDecision, shouldRaceWBI: Bool, piliPlusStyleEnabled: Bool) {
        self.schedulingDecision = schedulingDecision
        self.shouldRaceWBI = shouldRaceWBI
        defersWebpageFallbackUntilWBIFailure = schedulingDecision.defersWebpageFallbackUntilWBIFailure(
            piliPlusStyleEnabled: piliPlusStyleEnabled)
    }
    var usesStaggeredFallback: Bool { schedulingDecision.usesStaggeredFallback }
    var startsWebpageHedge: Bool { defersWebpageFallbackUntilWBIFailure }
    func deferredFallbackRoute(forUnacceptableResultFrom route: StartupPlayURLRoute?) -> StartupPlayURLRoute? {
        defersWebpageFallbackUntilWBIFailure && route == .wbi ? schedulingDecision.fallbackRoute : nil
    }
}

actor StartupPlayURLFallbackTracker {
    enum Status: String, Equatable, Sendable {
        case waiting, deferred, started, startedAfterWBIFailure, cancelledBeforeStart, notNeeded
    }
    private var status: Status
    init(initialStatus: Status = .waiting) { status = initialStatus }
    func markStarted() { if status == .waiting { status = .started } }
    func markCancelledBeforeStart() { if status == .waiting { status = .cancelledBeforeStart } }
    func markStartedAfterWBIFailure() { if status == .deferred { status = .startedAfterWBIFailure } }
    func markNotNeeded() { if status == .deferred { status = .notNeeded } }
    func currentStatus() -> Status { status }
}

actor StartupPlayURLRoutePerformanceStore {
    static let shared = StartupPlayURLRoutePerformanceStore()
    private struct RouteStatistics: Sendable {
        var acceptedSamples = [Int]()
        var rejectedCount = 0
        mutating func record(elapsedMilliseconds: Int, accepted: Bool, sampleLimit: Int) {
            if accepted {
                acceptedSamples.append(max(elapsedMilliseconds, 1))
                rejectedCount = max(rejectedCount - 1, 0)
                if acceptedSamples.count > sampleLimit {
                    acceptedSamples.removeFirst(acceptedSamples.count - sampleLimit)
                }
            } else { rejectedCount = min(rejectedCount + 1, sampleLimit) }
        }
        func medianElapsedMilliseconds() -> Int? {
            guard !acceptedSamples.isEmpty else { return nil }
            let sorted = acceptedSamples.sorted()
            return sorted[sorted.count / 2]
        }
    }
    private let sampleLimit, minimumAcceptedSamples, minimumMedianAdvantageMilliseconds: Int
    private var statisticsByNetwork = [String: [StartupPlayURLRoute: RouteStatistics]]()
    init(sampleLimit: Int = 8, minimumAcceptedSamples: Int = 3, minimumMedianAdvantageMilliseconds: Int = 35) {
        self.sampleLimit = max(sampleLimit, 1)
        self.minimumAcceptedSamples = max(minimumAcceptedSamples, 1)
        self.minimumMedianAdvantageMilliseconds = max(minimumMedianAdvantageMilliseconds, 0)
    }
    func decision(networkClass: PlaybackEnvironment.NetworkClass, wbiAvailable: Bool)
        -> StartupPlayURLSchedulingDecision {
        guard wbiAvailable, let statistics = statisticsByNetwork[networkClass.rawValue] else { return .race }
        let webpage = statistics[.webpage]
        let wbi = statistics[.wbi]
        switch ((webpage?.acceptedSamples.count ?? 0) >= minimumAcceptedSamples,
            (wbi?.acceptedSamples.count ?? 0) >= minimumAcceptedSamples) {
        case (false, false): return .race
        case (true, false): return StartupPlayURLSchedulingDecision(primaryRoute: .webpage, fallbackRoute: .wbi)
        case (false, true): return StartupPlayURLSchedulingDecision(primaryRoute: .wbi, fallbackRoute: .webpage)
        case (true, true): break
        }
        guard let webpage, let wbi, let webpageMedian = webpage.medianElapsedMilliseconds(),
            let wbiMedian = wbi.medianElapsedMilliseconds()
        else { return .race }
        let webpageScore = webpageMedian + webpage.rejectedCount * minimumMedianAdvantageMilliseconds
        let wbiScore = wbiMedian + wbi.rejectedCount * minimumMedianAdvantageMilliseconds
        guard abs(webpageScore - wbiScore) >= minimumMedianAdvantageMilliseconds else { return .race }
        return wbiScore < webpageScore ? StartupPlayURLSchedulingDecision(primaryRoute: .wbi, fallbackRoute: .webpage)
            : StartupPlayURLSchedulingDecision(primaryRoute: .webpage, fallbackRoute: .wbi)
    }
    @discardableResult func record(route: StartupPlayURLRoute, networkClass: PlaybackEnvironment.NetworkClass,
        elapsedMilliseconds: Int, accepted: Bool, requestLease: StartupPlayURLRequestLease? = nil) -> Bool {
        guard StartupPlayURLFeedbackEligibility.allows(requestLease) else { return false }
        statisticsByNetwork[networkClass.rawValue, default: [:]][route, default: RouteStatistics()].record(
            elapsedMilliseconds: elapsedMilliseconds, accepted: accepted, sampleLimit: sampleLimit)
        return true
    }
    func reset() { statisticsByNetwork.removeAll() }
}

nonisolated struct StageOneBaselineSnapshot: Codable, Equatable, Sendable {
    let launchStartedAt: Date
    var homeFirstInteractiveMilliseconds, homeFirstDataMilliseconds, dynamicFirstDataMilliseconds: Int?
    var startupWarmupStartedMilliseconds, startupWarmupFinishedMilliseconds: Int?
    var networkRawChangeCount = 0, networkRefreshBatchCount = 0
    init(launchStartedAt: Date) { self.launchStartedAt = launchStartedAt }
    private enum CodingKeys: String, CodingKey {
        case launchStartedAt, homeFirstInteractiveMilliseconds, homeFirstDataMilliseconds
        case dynamicFirstDataMilliseconds, startupWarmupStartedMilliseconds, startupWarmupFinishedMilliseconds
        case deferredWarmupStartedMilliseconds, deferredWarmupFinishedMilliseconds, networkRawChangeCount
        case networkRefreshBatchCount
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        launchStartedAt = try c.req(.launchStartedAt)
        homeFirstInteractiveMilliseconds = try c.opt(.homeFirstInteractiveMilliseconds)
        homeFirstDataMilliseconds = try c.opt(.homeFirstDataMilliseconds)
        dynamicFirstDataMilliseconds = try c.opt(.dynamicFirstDataMilliseconds)
        startupWarmupStartedMilliseconds = try c.firstOpt(
            .startupWarmupStartedMilliseconds, .deferredWarmupStartedMilliseconds)
        startupWarmupFinishedMilliseconds = try c.firstOpt(
            .startupWarmupFinishedMilliseconds, .deferredWarmupFinishedMilliseconds)
        networkRawChangeCount = try c.opt(.networkRawChangeCount) ?? 0
        networkRefreshBatchCount = try c.opt(.networkRefreshBatchCount) ?? 0
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(launchStartedAt, forKey: .launchStartedAt)
        try c.encodeIfPresent(homeFirstInteractiveMilliseconds, forKey: .homeFirstInteractiveMilliseconds)
        try c.encodeIfPresent(homeFirstDataMilliseconds, forKey: .homeFirstDataMilliseconds)
        try c.encodeIfPresent(dynamicFirstDataMilliseconds, forKey: .dynamicFirstDataMilliseconds)
        try c.encodeIfPresent(startupWarmupStartedMilliseconds, forKey: .startupWarmupStartedMilliseconds)
        try c.encodeIfPresent(startupWarmupFinishedMilliseconds, forKey: .startupWarmupFinishedMilliseconds)
        try c.encode(networkRawChangeCount, forKey: .networkRawChangeCount)
        try c.encode(networkRefreshBatchCount, forKey: .networkRefreshBatchCount)
    }
    mutating func markHomeFirstInteractive(elapsedMilliseconds: Int) {
        homeFirstInteractiveMilliseconds = homeFirstInteractiveMilliseconds ?? elapsedMilliseconds
    }
    mutating func markHomeFirstData(elapsedMilliseconds: Int) {
        homeFirstDataMilliseconds = homeFirstDataMilliseconds ?? elapsedMilliseconds
    }
    mutating func markDynamicFirstData(elapsedMilliseconds: Int) {
        dynamicFirstDataMilliseconds = dynamicFirstDataMilliseconds ?? elapsedMilliseconds
    }
    mutating func markStartupWarmupStarted(elapsedMilliseconds: Int) {
        startupWarmupStartedMilliseconds = startupWarmupStartedMilliseconds ?? elapsedMilliseconds
    }
    mutating func markStartupWarmupFinished(elapsedMilliseconds: Int) {
        startupWarmupFinishedMilliseconds = startupWarmupFinishedMilliseconds ?? elapsedMilliseconds
    }
    mutating func recordNetworkRawChange() { networkRawChangeCount += 1 }
    mutating func recordNetworkRefreshBatch() { networkRefreshBatchCount += 1 }
}

nonisolated struct StageOneBaselineHistory: Codable, Equatable, Sendable {
    static let capacity = 20
    private(set) var snapshots: [StageOneBaselineSnapshot]
    init(snapshots: [StageOneBaselineSnapshot] = []) { self.snapshots = Array(snapshots.suffix(Self.capacity)) }
    mutating func upsert(_ snapshot: StageOneBaselineSnapshot) {
        if let index = snapshots.firstIndex(where: { $0.launchStartedAt == snapshot.launchStartedAt }) {
            snapshots[index] = snapshot
        } else { snapshots.append(snapshot) }
        snapshots = Array(snapshots.suffix(Self.capacity))
    }
    func networkSummary(excludingLaunchStartedAt: Date? = nil) -> StageOneNetworkSummary {
        StageOneNetworkSummary(snapshots: snapshots.filter { $0.launchStartedAt != excludingLaunchStartedAt })
    }
    static func decode(historyData: Data?, legacyLatestData: Data?) -> Self {
        let decoder = JSONDecoder()
        if let historyData, let history = try? decoder.decode(Self.self, from: historyData) { return history }
        if let historyData, let snapshots = try? decoder.decode([StageOneBaselineSnapshot].self, from: historyData) {
            return Self(snapshots: snapshots)
        }
        if let legacyLatestData,
            let snapshot = try? decoder.decode(StageOneBaselineSnapshot.self, from: legacyLatestData)
        { return Self(snapshots: [snapshot]) }
        return Self()
    }
}

nonisolated struct StageOneNetworkSummary: Equatable, Sendable {
    let sessionCount, rawChangeCount, refreshBatchCount: Int
    init(snapshots: [StageOneBaselineSnapshot]) {
        sessionCount = snapshots.count
        rawChangeCount = snapshots.reduce(0) { $0 + $1.networkRawChangeCount }
        refreshBatchCount = snapshots.reduce(0) { $0 + $1.networkRefreshBatchCount }
    }
    var averageRawChangeCount: Double { sessionCount > 0 ? Double(rawChangeCount) / Double(sessionCount) : 0 }
    var averageRefreshBatchCount: Double { sessionCount > 0 ? Double(refreshBatchCount) / Double(sessionCount) : 0 }
    var coalescingRatePercent: Int? {
        guard rawChangeCount > 0 else { return nil }
        return Int((Double(max(0, rawChangeCount - refreshBatchCount)) / Double(rawChangeCount) * 100).rounded())
    }
}

nonisolated final class CoalescedDiskPersistenceQueue: @unchecked Sendable {
    private let queue: DispatchQueue
    private let delay: TimeInterval
    private var revision: UInt64 = 0
    private var pendingWork: (@Sendable () -> Void)?
    init(label: String, delay: TimeInterval = 0.35) {
        self.queue = DispatchQueue(label: label, qos: .utility)
        self.delay = max(0, delay)
    }
    func enqueueRead<T: Sendable>(_ operation: @escaping @Sendable () -> T, completion: @escaping @Sendable (T) -> Void)
    { queue.async { completion(operation()) } }
    func scheduleWrite(_ operation: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            revision &+= 1
            let scheduledRevision = revision
            pendingWork = operation
            guard delay > 0 else {
                flushOnQueue()
                return
            }
            queue.asyncAfter(deadline: .now() + delay) { [self] in
                if revision == scheduledRevision { flushOnQueue() }
            }
        }
    }
    func flush() { queue.async { [self] in flushOnQueue() } }
    func waitForPendingOperations() async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                flushOnQueue()
                continuation.resume()
            }
        }
    }
    private func flushOnQueue() {
        guard let work = pendingWork else { return }
        pendingWork = nil
        work()
    }
}

nonisolated private final class StageOneBaselineDiskHistoryBox: @unchecked Sendable {
    private var loadedHistory: StageOneBaselineHistory?
    func loadIfNeeded(historyURL: URL, legacyLatestURL: URL) -> StageOneBaselineHistory {
        if let loadedHistory { return loadedHistory }
        let decoded = StageOneBaselineHistory.decode(
            historyData: try? Data(contentsOf: historyURL), legacyLatestData: try? Data(contentsOf: legacyLatestURL))
        loadedHistory = decoded
        return decoded
    }
    func persist(snapshot: StageOneBaselineSnapshot, legacyDirectoryURL: URL, historyDirectoryURL: URL,
        latestSnapshotURL: URL, historyURL: URL) -> StageOneBaselineHistory {
        var mergedHistory = loadIfNeeded(historyURL: historyURL, legacyLatestURL: latestSnapshotURL)
        mergedHistory.upsert(snapshot)
        loadedHistory = mergedHistory
        do {
            try FileManager.default.createDirectory(at: legacyDirectoryURL, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: historyDirectoryURL, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(snapshot).write(to: latestSnapshotURL, options: .atomic)
            try encoder.encode(mergedHistory).write(to: historyURL, options: .atomic)
        } catch {}
        return mergedHistory
    }
}

@MainActor final class StageOneBaselineMetricsStore: ObservableObject {
    static let shared = StageOneBaselineMetricsStore()
    private static let legacyDirectoryURL = URL.cachesDirectory.appending(
        path: "StageOneBaseline", directoryHint: .isDirectory)
    private static let historyDirectoryURL = URL.applicationSupportDirectory.appending(
        path: "StageOneBaseline", directoryHint: .isDirectory)
    static let latestSnapshotURL = legacyDirectoryURL.appending(path: "latest.json")
    static let historyURL = historyDirectoryURL.appending(path: "history.json")
    @Published private(set) var snapshot = StageOneBaselineSnapshot(launchStartedAt: Date())
    @Published private(set) var history = StageOneBaselineHistory()
    private var launchStartedUptime = ProcessInfo.processInfo.systemUptime
    private var hasRecordedCurrentLaunch = false
    private let persistenceQueue = CoalescedDiskPersistenceQueue(
        label: "cc.bili.stage-one-baseline-persistence", delay: 0.35)
    private let diskHistoryBox = StageOneBaselineDiskHistoryBox()
    private init() {
        let diskBox = diskHistoryBox
        let historyURL = Self.historyURL
        let latestURL = Self.latestSnapshotURL
        persistenceQueue.enqueueRead(
            { diskBox.loadIfNeeded(historyURL: historyURL, legacyLatestURL: latestURL) },
            completion: { [weak self] loadedHistory in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    var merged = loadedHistory
                    if self.hasRecordedCurrentLaunch {
                        merged.upsert(self.snapshot)
                    } else if let last = loadedHistory.snapshots.last { self.snapshot = last }
                    self.history = merged
                }
            })
    }
    func beginLaunch() {
        launchStartedUptime = ProcessInfo.processInfo.systemUptime
        commitMutation { $0 = StageOneBaselineSnapshot(launchStartedAt: Date()) }
    }
    func markHomeFirstInteractive() { markOnce(\.homeFirstInteractiveMilliseconds) }
    func markHomeFirstData() { markOnce(\.homeFirstDataMilliseconds) }
    func markDynamicFirstData() { markOnce(\.dynamicFirstDataMilliseconds) }
    func markStartupWarmupStarted() { markOnce(\.startupWarmupStartedMilliseconds) }
    func markStartupWarmupFinished() { markOnce(\.startupWarmupFinishedMilliseconds) }
    func recordNetworkRawChange() { commitMutation { $0.recordNetworkRawChange() } }
    func recordNetworkRefreshBatch() { commitMutation { $0.recordNetworkRefreshBatch() } }
    func flushPendingSaves() { persistenceQueue.flush() }
    private func markOnce(_ keyPath: WritableKeyPath<StageOneBaselineSnapshot, Int?>) {
        guard snapshot[keyPath: keyPath] == nil else { return }
        let elapsed = max(0, Int(((ProcessInfo.processInfo.systemUptime - launchStartedUptime) * 1_000).rounded()))
        commitMutation { $0[keyPath: keyPath] = elapsed }
    }
    private func commitMutation(_ mutate: (inout StageOneBaselineSnapshot) -> Void) {
        hasRecordedCurrentLaunch = true
        mutate(&snapshot)
        history.upsert(snapshot)
        let snapshotToWrite = snapshot
        let diskBox = diskHistoryBox
        let (legacyDir, historyDir, latestURL, historyURL) = (
            Self.legacyDirectoryURL, Self.historyDirectoryURL, Self.latestSnapshotURL, Self.historyURL)
        persistenceQueue.scheduleWrite {
            _ = diskBox.persist(snapshot: snapshotToWrite, legacyDirectoryURL: legacyDir,
                historyDirectoryURL: historyDir, latestSnapshotURL: latestURL, historyURL: historyURL)
        }
    }
}

struct VideoRotationFrameReport: Identifiable, Equatable {
    let id = UUID()
    let date: Date
    let metricsID: String
    let title: String?
    let message: String
    var copyText: String {
        ["CiliCili 旋转帧报告", "generated: \(Self.dateFormatter.string(from: date))", "metricsID: \(metricsID)",
            "title: \(title ?? "-")", message].joined(separator: "\n")
    }
    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()
}

@MainActor final class VideoRotationFrameReportStore: ObservableObject {
    static let shared = VideoRotationFrameReportStore()
    @Published private(set) var latestReport: VideoRotationFrameReport?
    private init() {}
    func record(metricsID: String, title: String?, message: String) {
        latestReport = VideoRotationFrameReport(date: Date(), metricsID: metricsID, title: title, message: message)
    }
}

@MainActor final class VideoRotationFrameProbe: NSObject {
    private struct Sample { let elapsedMilliseconds, frameMilliseconds: Double }
    private struct ProbeEvent {
        let elapsedMilliseconds: Double
        let message: String
    }
    private var displayLink: CADisplayLink?
    private var finishTask: Task<Void, Never>?
    private var metricsID, title: String?
    private var startTimestamp: CFTimeInterval = 0
    private var previousFrameTimestamp: CFTimeInterval?
    private var samples = [Sample]()
    private var events = [ProbeEvent]()
    private var isRecording: Bool { displayLink != nil }
    isolated deinit {
        finishTask?.cancel()
        displayLink?.invalidate()
    }
    func start(metricsID: String, title: String?, mode: String, generation: Int, toLandscape: Bool,
        coordinatorSummary: String, maximumFrameRate: Int) {
        finishTask?.cancel()
        if isRecording {
            mark("结束 reason=被新的旋转打断")
            stopAndRecordReport()
        }
        self.metricsID = metricsID
        self.title = title
        startTimestamp = CACurrentMediaTime()
        previousFrameTimestamp = nil
        samples.removeAll(keepingCapacity: true)
        events.removeAll(keepingCapacity: true)
        mark("开始 mode=\(mode) generation=\(generation) to=\(toLandscape ? "横屏" : "竖屏") \(coordinatorSummary)")
        let proxy = WeakDisplayLinkProxy { [weak self] link in self?.displayLinkDidFire(link) }
        let link = CADisplayLink(target: proxy, selector: #selector(WeakDisplayLinkProxy.handleTick(_:)))
        let maxFPS = Float(max(maximumFrameRate, 60))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: maxFPS, preferred: maxFPS)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }
    func mark(_ message: String) {
        guard startTimestamp > 0 else { return }
        events.append(ProbeEvent(elapsedMilliseconds: (CACurrentMediaTime() - startTimestamp) * 1000, message: message))
        if events.count > 24 { events.removeFirst(events.count - 24) }
    }
    func finish(reason: String, delayNanoseconds: UInt64 = 1_200_000_000) {
        guard isRecording else { return }
        mark("结束 reason=\(reason)")
        finishTask?.cancel()
        finishTask = Task { @MainActor [weak self] in
            if delayNanoseconds > 0 { try? await Task.sleep(nanoseconds: delayNanoseconds) }
            guard let self, !Task.isCancelled else { return }
            self.stopAndRecordReport()
        }
    }
    func cancel() {
        finishTask?.cancel()
        stopDisplayLink()
        reset()
    }
    private func displayLinkDidFire(_ link: CADisplayLink) {
        defer { previousFrameTimestamp = link.timestamp }
        guard let previousFrameTimestamp else { return }
        samples.append(
            Sample(
                elapsedMilliseconds: max(0, (link.timestamp - startTimestamp) * 1000),
                frameMilliseconds: max(0, (link.timestamp - previousFrameTimestamp) * 1000)))
        if samples.count > 420 { samples.removeFirst(samples.count - 420) }
    }
    private func stopAndRecordReport() {
        stopDisplayLink()
        defer { reset() }
        guard let metricsID else { return }
        VideoRotationFrameReportStore.shared.record(metricsID: metricsID, title: title, message: reportMessage())
    }
    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        finishTask = nil
    }
    private func reset() {
        metricsID = nil
        title = nil
        startTimestamp = 0
        previousFrameTimestamp = nil
        samples.removeAll(keepingCapacity: true)
        events.removeAll(keepingCapacity: true)
    }
    private func reportMessage() -> String {
        guard !samples.isEmpty else { return "旋转帧报告 samples=0 events=\(eventSummary)" }
        let frameValues = samples.map(\.frameMilliseconds).sorted()
        let targetFrameRate = percentile(0.5, in: frameValues) <= 12 ? 120 : 60
        let budget = 1000 / Double(targetFrameRate)
        let dropCount = samples.reduce(0) { $0 + max(0, Int(($1.frameMilliseconds / budget).rounded(.down)) - 1) }
        let avg = frameValues.reduce(0, +) / Double(frameValues.count)
        let worst = samples.sorted { $0.frameMilliseconds > $1.frameMilliseconds }.prefix(5).map { sample in
            let dropped = max(0, Int((sample.frameMilliseconds / budget).rounded(.down)) - 1)
            let near =
                events.min {
                    abs($0.elapsedMilliseconds - sample.elapsedMilliseconds)
                        < abs($1.elapsedMilliseconds - sample.elapsedMilliseconds)
                }?.message ?? "-"
            return "+\(secondsText(sample.elapsedMilliseconds))/\(millisecondsText(sample.frameMilliseconds))/drop=\(dropped)/near=\(near)"
        }.joined(separator: ";")
        return ["旋转帧报告", "duration=\(secondsText(samples.last?.elapsedMilliseconds ?? 0))", "samples=\(samples.count)",
            "target=\(targetFrameRate)fps", "budget=\(millisecondsText(budget))", "avg=\(millisecondsText(avg))",
            "p95=\(millisecondsText(percentile(0.95, in: frameValues)))",
            "p99=\(millisecondsText(percentile(0.99, in: frameValues)))",
            "max=\(millisecondsText(frameValues.last ?? 0))", "drop=\(dropCount)",
            "over=\(samples.filter { $0.frameMilliseconds > budget * 1.2 }.count)",
            "severe=\(samples.filter { $0.frameMilliseconds >= budget * 2 }.count)",
            "hitch=\(samples.filter { $0.frameMilliseconds >= 50 }.count)", "worst=\(worst)", "events=\(eventSummary)"
        ].joined(separator: " ")
    }
    private var eventSummary: String {
        events.suffix(8).map { "+\(secondsText($0.elapsedMilliseconds)):\($0.message)" }.joined(separator: ";")
    }
    private func percentile(_ p: Double, in values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let index = Int((Double(values.count - 1) * min(max(p, 0), 1)).rounded())
        return values[min(max(index, 0), values.count - 1)]
    }
    private func millisecondsText(_ value: Double) -> String { String(format: "%.1fms", value) }
    private func secondsText(_ milliseconds: Double) -> String { String(format: "%.2fs", milliseconds / 1000) }
}
