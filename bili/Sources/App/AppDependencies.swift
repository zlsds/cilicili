import Combine
import Foundation
import Metal
import UIKit

@MainActor final class PlaybackAccountScopeBindCoordinator {
    private var pendingTask: Task<Void, Never>?
    private var latestSequence: UInt64 = 0
    private let bindHandler: @Sendable (String, Bool) async -> Void

    init(
        bindHandler: @escaping @Sendable (String, Bool) async -> Void = { scope, onlyIfUnbound in
            await VideoPreloadCenter.shared.bindAuthoritativeAccountScope(
                scope, onlyIfUnbound: onlyIfUnbound)
        }
    ) {
        self.bindHandler = bindHandler
    }

    func enqueue(_ accountScope: String, onlyIfUnbound: Bool = false) {
        latestSequence &+= 1
        let sequence = latestSequence
        let previousTask = pendingTask
        let handler = bindHandler
        pendingTask = Task { @MainActor [weak self] in
            await previousTask?.value
            guard let self, self.latestSequence == sequence else { return }
            await handler(accountScope, onlyIfUnbound)
        }
    }

    deinit {
        pendingTask?.cancel()
    }
}

@MainActor final class AppDependencies: ObservableObject {
    let sessionStore: SessionStore
    let libraryStore: LibraryStore
    let homeRecommendDiagnosticsStore: HomeRecommendDiagnosticsStore
    let api: BiliAPIClient
    let accountMessageService: AccountMessageService
    let sponsorBlockService: SponsorBlockService
    let appUpdateStore: AppUpdateStore
    private var primaryHomeMode: HomeFeedMode?
    private var homeViewModelsByMode: [HomeFeedMode: HomeViewModel] = [:]
    private let networkMetricsRecorder: BiliNetworkMetricsRecorder
    private var sessionCancellables = Set<AnyCancellable>()
    private var hasScheduledStartupWork = false
    private var hasCompletedStartupMaintenance = false
    private var earlyHomeRecommendPrefetchTask, networkPreconnectTask, startupWarmupTask, startupMaintenanceTask: Task<Void, Never>?
    private let playbackNetworkRefreshCoordinator = PlaybackNetworkRefreshCoordinator()
    let accountScopeBindCoordinator = PlaybackAccountScopeBindCoordinator()
    init() {
        let sessionStore = SessionStore()
        let libraryStore = LibraryStore()
        let homeRecommendDiagnosticsStore = HomeRecommendDiagnosticsStore.shared
        let networkMetricsRecorder = BiliNetworkMetricsRecorder()
        self.sessionStore = sessionStore
        self.libraryStore = libraryStore
        self.homeRecommendDiagnosticsStore = homeRecommendDiagnosticsStore
        self.networkMetricsRecorder = networkMetricsRecorder
        StageOneBaselineMetricsStore.shared.beginLaunch()
        let apiSession: URLSession
        #if DEBUG
            apiSession =
                UITestVideoDetailNetworkFixture.isEnabled
                ? UITestVideoDetailNetworkFixture.makeSession()
                : BiliURLSessionFactory.makeAPISession(delegate: networkMetricsRecorder)
        #else
            apiSession = BiliURLSessionFactory.makeAPISession(delegate: networkMetricsRecorder)
        #endif
        let api = BiliAPIClient(
            session: apiSession, sessionStore: sessionStore, libraryStore: libraryStore,
            homeRecommendDiagnosticsStore: homeRecommendDiagnosticsStore)
        self.api = api
        self.accountMessageService = AccountMessageService(
            sessionStore: sessionStore, api: api, session: apiSession)
        self.sponsorBlockService = SponsorBlockService.shared
        self.appUpdateStore = AppUpdateStore(
            upstreamChecksEnabled: AppUpdatePolicy.allowsUpstreamChecks(
                disableSetting: Bundle.main.object(forInfoDictionaryKey: "CiliciliDisableUpstreamUpdates") as? String))
        let initialPlaybackAccountScope = PlaybackAccountScopeIdentity.make(
            libraryStore: libraryStore, sessionStore: sessionStore)
        libraryStore.updatePlaybackCDNProbeAccountScope(initialPlaybackAccountScope)
        accountScopeBindCoordinator.enqueue(initialPlaybackAccountScope, onlyIfUnbound: true)
        // Subscribe to the full 5-tuple before legacy invalidation sinks so emitted new values
        // bind atomically without @Published willSet staleness.
        Publishers.CombineLatest(
            Publishers.CombineLatest3(
                sessionStore.$playbackCredentialVersion,
                sessionStore.$playbackAccountCredentialVersion,
                sessionStore.$accountConfigurationVersion),
            Publishers.CombineLatest(
                libraryStore.$guestModeEnabled,
                libraryStore.$multiAccountEnabled)
        )
        .map { versions, flags in
            PlaybackAccountScopeIdentity.make(
                guestModeEnabled: flags.0,
                playbackCredentialVersion: versions.0,
                playbackAccountCredentialVersion: versions.1,
                accountConfigurationVersion: versions.2,
                multiAccountEnabled: flags.1)
        }
        .removeDuplicates()
        .dropFirst()
        .sink { [weak self] accountScope in
            guard let self else { return }
            self.libraryStore.updatePlaybackCDNProbeAccountScope(accountScope)
            self.accountScopeBindCoordinator.enqueue(accountScope)
        }.store(in: &sessionCancellables)
        sessionStore.$playbackCredentialVersion.dropFirst().sink { [weak self] _ in
            HomeFeedSnapshotStorage.shared.clear()
            BiliCommentFirstPageCache.shared.clear()
            self?.libraryStore.clearSessionWatchedVideos()
            if self?.sessionStore.isLoggedIn == false {
                Self.clearPartitionedPersistedWBIKeys()
            }
            Task {
                await PlayURLCache.shared.invalidateForLoginStateChange()
                await VideoPreloadCenter.shared.clearPlayURLCache()
                await self?.api.resetPlaybackAuthorizationState()
                await self?.api.reconcileHomeRecommendScope()
                self?.homeRecommendDiagnosticsStore.reset()
                HomeRecommendFeedbackCenter.shared.reset()
            }
        }.store(in: &sessionCancellables)
        libraryStore.$guestModeEnabled.removeDuplicates().dropFirst().sink { [weak self] _ in
            HomeFeedSnapshotStorage.shared.clear()
            BiliCommentFirstPageCache.shared.clear()
            self?.libraryStore.clearSessionWatchedVideos()
            Self.clearPartitionedPersistedWBIKeys()
            Task {
                await PlayURLCache.shared.invalidateForLoginStateChange()
                await VideoPreloadCenter.shared.clearPlayURLCache()
                await self?.api.resetPlaybackAuthorizationState()
                await self?.api.reconcileHomeRecommendScope()
                self?.homeRecommendDiagnosticsStore.reset()
                HomeRecommendFeedbackCenter.shared.reset()
            }
        }.store(in: &sessionCancellables)
        Publishers.CombineLatest3(
            sessionStore.$interactionAccountCredentialVersion,
            libraryStore.$multiAccountEnabled,
            libraryStore.$guestModeEnabled
        ).removeDuplicates { $0.0 == $1.0 && $0.1 == $1.1 && $0.2 == $1.2 }.dropFirst().sink { [weak self] _ in
            BiliCommentFirstPageCache.shared.clear()
            Task { await self?.api.resetRiskControlState() }
        }.store(in: &sessionCancellables)
        Publishers.CombineLatest(
            sessionStore.$dynamicFeedAccountCredentialVersion,
            sessionStore.$historyAccountCredentialVersion
        ).removeDuplicates { $0.0 == $1.0 && $0.1 == $1.1 }.dropFirst().sink { [weak self] _ in
            Task { await self?.api.resetRiskControlState() }
        }.store(in: &sessionCancellables)
        Publishers.CombineLatest(sessionStore.$playbackAccountCredentialVersion, libraryStore.$multiAccountEnabled)
            .removeDuplicates { $0.0 == $1.0 && $0.1 == $1.1 }.dropFirst().sink { [weak self] _ in
                Task {
                    await PlayURLCache.shared.invalidateForLoginStateChange()
                    await VideoPreloadCenter.shared.clearPlayURLCache()
                    await self?.api.resetPlaybackAuthorizationState()
                }
            }.store(in: &sessionCancellables)
        libraryStore.$playbackStreamSourcePreference.removeDuplicates().dropFirst().sink { _ in
            Task {
                await PlayURLCache.shared.clearMemoryCache()
                await VideoPreloadCenter.shared.clearPlayURLCache()
            }
        }.store(in: &sessionCancellables)
        NotificationCenter.default.publisher(for: .biliPlaybackNetworkClassDidChange).sink { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.playbackNetworkRefreshCoordinator.submit(
                    fastRefresh: { [weak self] in
                        self?.invalidatePlaybackSessionsForNetworkTransition()
                    },
                    refresh: { [weak self] in
                        self?.refreshForPlaybackNetworkClassChange()
                    })
            }
        }.store(in: &sessionCancellables)
        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification).sink { [weak self] _ in
            guard let self else { return }
            let libraryStore = self.libraryStore
            let homeRecommendDiagnosticsStore = self.homeRecommendDiagnosticsStore
            var bgTaskID: UIBackgroundTaskIdentifier = .invalid
            bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "cc.bili.background-flush") {
                if bgTaskID != .invalid {
                    let expired = bgTaskID
                    bgTaskID = .invalid
                    UIApplication.shared.endBackgroundTask(expired)
                }
            }
            Task(priority: .utility) {
                defer {
                    Task { @MainActor in
                        if bgTaskID != .invalid {
                            let completed = bgTaskID
                            bgTaskID = .invalid
                            UIApplication.shared.endBackgroundTask(completed)
                        }
                    }
                }
                await MainActor.run {
                    MacLocalHistory.flushStandardPendingWrites()
                    libraryStore.flushPendingPersistence()
                    HomeFeedSnapshotStorage.shared.flushPendingSaves()
                    StageOneBaselineMetricsStore.shared.flushPendingSaves()
                    HomeRecommendFeedbackCenter.shared.flushPendingSaves()
                    homeRecommendDiagnosticsStore.flushPendingSaves()
                    PlayerPerformanceStore.shared.flushPendingPersistenceForBackground()
                    // Notification observer order is unspecified. Drain both stores before eviction.
                    DailyPicksDiskStore.shared.flushPendingWrites()
                    MemoryPressureEvictionCoordinator.evictForBackground()
                }
                await PlayerDiagnosticsFileWriter.shared.flushNow()
                await LocalHLSBridge.flushSourcePreferencesForBackground()
            }
        }.store(in: &sessionCancellables)
        NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange).sink { _ in
            Task(priority: .utility) { await RemoteImageCache.shared.applyAdaptiveBudget() }
        }.store(in: &sessionCancellables)
        NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification).sink { _ in
            Task(priority: .utility) { await RemoteImageCache.shared.applyAdaptiveBudget() }
        }.store(in: &sessionCancellables)
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification).sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.handleAppDidBecomeActive() }
        }.store(in: &sessionCancellables)
        #if DEBUG
        let hasUITestFixture = UITestFixtureScenario.current != nil
        #else
        let hasUITestFixture = false
        #endif
        if !hasUITestFixture,
            Self.shouldRunEarlyHomeRecommendPrefetch(
                feedSource: libraryStore.homeRecommendFeedSourcePreference,
                guestModeEnabled: libraryStore.guestModeEnabled)
        {
            earlyHomeRecommendPrefetchTask = Task(priority: .userInitiated) { await api.prewarmInitialRecommendFeed() }
        }
        if !hasUITestFixture,
            ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
        {
            let feedSource = libraryStore.homeRecommendFeedSourcePreference
            networkPreconnectTask = Task(priority: .userInitiated) {
                async let imageWarm: Void = RemoteImageCache.shared.preconnectImageHost()
                async let apiWarm: Void = api.preconnectCoreHosts(feedSource: feedSource)
                _ = await (imageWarm, apiWarm)
            }
        }
    }
    deinit {
        earlyHomeRecommendPrefetchTask?.cancel()
        networkPreconnectTask?.cancel()
        startupWarmupTask?.cancel()
        startupMaintenanceTask?.cancel()
    }
    private static func clearPartitionedPersistedWBIKeys(userDefaults: UserDefaults = .standard) {
        let prefixes = [
            "cc.bili.desktop.persisted-wbi-keys.v1",
            "cc.bili.persisted-wbi-keys.v1",
        ]
        for key in userDefaults.dictionaryRepresentation().keys
            where prefixes.contains(where: { key.hasPrefix($0) })
        {
            userDefaults.removeObject(forKey: key)
        }
    }
    nonisolated static func needsImmediateWBIWarmup(for feedSource: HomeRecommendFeedSourcePreference) -> Bool {
        feedSource == .web
    }
    nonisolated static func shouldRunEarlyHomeRecommendPrefetch(
        feedSource: HomeRecommendFeedSourcePreference, guestModeEnabled: Bool,
        arguments: [String] = ProcessInfo.processInfo.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if environment["XCTestConfigurationFilePath"] != nil { return false }
        if ["--start-detail", "--start-live-room", "--start-uploader-mid", "--ui-test-fixture"].contains(
            where: arguments.contains)
        {
            return false
        }
        if let tabIndex = arguments.firstIndex(of: "--start-tab"),
            arguments.indices.contains(arguments.index(after: tabIndex))
        {
            let value = arguments[arguments.index(after: tabIndex)].trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if !value.isEmpty && value != "home" { return false }
        }
        return !(feedSource == .web && guestModeEnabled)
    }
    func resolveHomeViewModel(initialMode: HomeFeedMode) -> HomeViewModel {
        if let primaryHomeMode, let existing = homeViewModelsByMode[primaryHomeMode] { return existing }
        let model = resolveHomeViewModel(for: initialMode)
        primaryHomeMode = initialMode
        return model
    }
    func resolveHomeViewModel(for mode: HomeFeedMode) -> HomeViewModel {
        if let existing = homeViewModelsByMode[mode] { return existing }
        let model = HomeViewModel(
            api: api, libraryStore: libraryStore, sessionStore: sessionStore, initialMode: mode)
        homeViewModelsByMode[mode] = model
        if primaryHomeMode == nil { primaryHomeMode = mode }
        return model
    }
    func refreshPlaybackCDNProbeOnAppActivationIfNeeded() {
        PlaybackCDNProbeCoordinator.shared.refreshOnAppActivationIfNeeded(libraryStore: libraryStore)
    }
    func scheduleStartupWorkIfNeeded() {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil, !hasScheduledStartupWork else {
            return
        }
        hasScheduledStartupWork = true
        BiliFirstPartyZoneLookup.shared.enableAutomaticRuntimeIfNormalUI()
        StageOneBaselineMetricsStore.shared.markStartupWarmupStarted()
        let api = api
        let dynamicFeedIdentityKey = sessionStore.accountCacheIdentityKey(
            for: .dynamicFeed, multiAccountEnabled: libraryStore.multiAccountEnabled)
        let shouldPrewarmDynamicFeed = sessionStore.isLoggedIn
        let needsImmediateWBIWarmup = Self.needsImmediateWBIWarmup(for: libraryStore.homeRecommendFeedSourcePreference)
        startupWarmupTask = Task(priority: .utility) {
            if needsImmediateWBIWarmup {
                await api.prewarmStartupResources()
                guard !Task.isCancelled else { return }
            }
            await Self.waitForColdStartForegroundWindowIfNeeded(initialGraceNanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            if !needsImmediateWBIWarmup {
                await api.prewarmStartupResources()
                guard !Task.isCancelled else { return }
            }
            Task.detached(priority: .utility) {
                _ = MTLCreateSystemDefaultDevice()
            }
            if shouldPrewarmDynamicFeed {
                await DynamicFeedWarmCache.shared.prewarm(api: api, identityKey: dynamicFeedIdentityKey)
            }
            StageOneBaselineMetricsStore.shared.markStartupWarmupFinished()
        }
        startupMaintenanceTask = Task(priority: .utility) { @MainActor [weak self] in
            await Self.waitForColdStartForegroundWindowIfNeeded(initialGraceNanoseconds: 350_000_000)
            guard !Task.isCancelled, let self else { return }
            await RemoteImageCache.shared.applyAdaptiveBudget()
            await ResourceCacheCenter.enforceConfiguredLimit()
            _ = await Task.detached(priority: .utility) {
                PlaybackCDNRouteHealthStore.shared.preload()
                let zoomyRemoved = ZoomyTemporaryMediaMaintenance.cleanupTemporaryFiles()
                let rangeRemoved = VideoRangeStreamCacheMaintenance.cleanupOrphanedFiles(olderThan: 3600)
                return zoomyRemoved + rangeRemoved
            }.value
            await PlayerDiagnosticsFileWriter.shared.performStartupMaintenance()
            guard !Task.isCancelled else { return }
            self.refreshPlaybackCDNProbeOnAppActivationIfNeeded()
            self.hasCompletedStartupMaintenance = true
            await self.appUpdateStore.checkForUpdatesIfNeededOnLaunch()
        }
    }
    private nonisolated static func waitForColdStartForegroundWindowIfNeeded(initialGraceNanoseconds: UInt64) async {
        if initialGraceNanoseconds > 0 { try? await Task.sleep(nanoseconds: initialGraceNanoseconds) }
        guard !Task.isCancelled else { return }
        let foregroundDelay = await ResourceLoadingForegroundPriorityGate.shared.backgroundDelayNanoseconds(for: .home)
        if foregroundDelay > 0 { try? await Task.sleep(nanoseconds: foregroundDelay) }
    }
    private func handleAppDidBecomeActive() {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        if hasCompletedStartupMaintenance {
            refreshPlaybackCDNProbeOnAppActivationIfNeeded()
            let api = api
            let feedSource = libraryStore.homeRecommendFeedSourcePreference
            Task(priority: .utility) {
                async let imageWarm: Void = RemoteImageCache.shared.preconnectImageHost()
                async let apiWarm: Void = api.preconnectCoreHosts(feedSource: feedSource)
                _ = await (imageWarm, apiWarm)
            }
        } else {
            scheduleStartupWorkIfNeeded()
        }
    }
    private func invalidatePlaybackSessionsForNetworkTransition() {
        Task.detached(priority: .userInitiated) {
            HLSRemoteRangeStreamingSession.shared.invalidateForNetworkTransition()
            MPVRelaySharedSessionPool.shared.invalidateForNetworkTransition()
        }
    }
    private func refreshForPlaybackNetworkClassChange() {
        StageOneBaselineMetricsStore.shared.recordNetworkRefreshBatch()
        libraryStore.syncPlaybackCDNProbeSnapshotForCurrentContext()
        let api = api
        let feedSource = libraryStore.homeRecommendFeedSourcePreference
        Task(priority: .utility) { [libraryStore] in
            await RemoteImageCache.shared.refreshNetworkSessionForPathChange()
            BiliPlaybackNetworkSessionPool.shared.refreshForNetworkPathChange()
            PlaybackRangeStreamingSessionCoordinator.refreshForNetworkPathChange()
            PlaybackCDNProbeCoordinator.shared.refreshAfterNetworkTransition(libraryStore: libraryStore)
            guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
            await BiliNetworkPreconnectCoordinator.shared.reset()
            async let imageWarm: Void = RemoteImageCache.shared.preconnectImageHost(force: true)
            async let apiWarm: Void = api.preconnectCoreHosts(feedSource: feedSource, force: true)
            _ = await (imageWarm, apiWarm)
        }
    }
}

@MainActor final class PlaybackNetworkRefreshCoordinator {
    private let fastTransitionDelay: Duration
    private let stabilizationDelay: Duration
    private let fastDebouncer = TaskDebouncer()
    private let debouncer = TaskDebouncer()
    init(
        fastTransitionDelay: Duration = .milliseconds(150),
        stabilizationDelay: Duration = .seconds(1)
    ) {
        self.fastTransitionDelay = fastTransitionDelay
        self.stabilizationDelay = stabilizationDelay
    }
    func submit(
        fastRefresh: (@MainActor () -> Void)? = nil,
        refresh: @escaping @MainActor () -> Void
    ) {
        if let fastRefresh {
            fastDebouncer.schedule(delay: fastTransitionDelay) { fastRefresh() }
        }
        debouncer.schedule(delay: stabilizationDelay) { refresh() }
    }
}
