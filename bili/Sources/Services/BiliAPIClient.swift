import CryptoKit
import Foundation
import OSLog
import QuartzCore
import Security

struct CachedPlayURLFailure {
    let error: BiliAPIError
    let expiresAt: CFTimeInterval
}

nonisolated struct PendingPlayURLRequestKey: Hashable, Sendable {
    let cacheKey: PlayURLCacheKey
    let scope: PlayURLCacheLoginScope
}

typealias PendingPlayURLRequest = SharedPlaybackTransportFlight<PlayURLData,Error>
typealias PendingPlayURLStageRequest = SharedPlaybackTransportFlight<PlayURLData,Error>

nonisolated enum HomeRecommendClaimResult: Sendable {
    case prewarmedVideos([VideoItem])
    case inFlightTask(Task<[VideoItem], Error>)
    case none
}

actor BiliAPIClientState {
    private struct PersistedWBIKeys: Codable {
        let keys: WBIKeys
        let storedAt: Date
    }
    private struct PrewarmedHomeRecommendResult {
        let key: String
        let videos: [VideoItem]
        let storedAt: Date
    }
    nonisolated enum WBIFetchPolicy: Sendable, Equatable {
        case normal, force, riskControl
    }
    private let persistedWBIKeysKey: String
    init(persistedWBIKeysKey: String = "cc.bili.persisted-wbi-keys.v1") {
        self.persistedWBIKeysKey = persistedWBIKeysKey
    }
    private let playURLFailureCacheLimit = 96
    private var cachedWBIKeys: WBIKeys?
    private var cachedWBIKeysDate: Date?
    private var wbiKeysTask: Task<WBIKeys, Error>?
    private var wbiFetchEpoch: UInt64 = 0
    private var wbiFetchID: UInt64 = 0
    private var wbiFetchHandlesRiskControl = false
    private var lastWBIRiskControlRefreshAt: Date?
    private var lastWBIRiskControlRefreshEpoch: UInt64 = 0
    private var navTask: Task<NavUserInfo, Error>?
    private var videoListTasks: [String: Task<[VideoItem], Error>] = [:]
    private var prewarmedHomeRecommend: PrewarmedHomeRecommendResult?
    private var foregroundClaimedPrewarmKeys: Set<String> = []
    private var videoDetailTasks: [String: Task<VideoItem, Error>] = [:]
    private var uploaderProfileTasks: [Int: Task<UploaderProfile, Error>] = [:]
    private var homeRecommendCursor=BiliAppRecommendCursor()
    private var recommendEpoch:UInt64=0
    private var recommendScopeKey:String?
    var homeRecommendEpoch:UInt64{recommendEpoch}
    func admitRecommendScope(_ key:String,isCurrent:@Sendable ()->Bool)->UInt64? {
        guard isCurrent() else{return nil}
        if let previous=recommendScopeKey,previous != key{clearHomeRecommendState()}
        recommendScopeKey=key
        return recommendEpoch
    }
    /// The portrait player's own recommendation cursor (Issue #78), kept apart from the home feed's.
    private var portraitRecommendCursor=BiliAppRecommendCursor()
    private let startupWBIHealth = StartupWBIHealthStore()
    private let startupWBIRouteHints = StartupWBIRouteHintStore()
    private var playURLFailureCache: [String: CachedPlayURLFailure] = [:]
    private var playURLRequestTasks: [PendingPlayURLRequestKey: PendingPlayURLRequest] = [:]
    private var playURLStageTasks: [String: PendingPlayURLStageRequest] = [:]
    func freshCachedWBIKeys(now: Date = Date()) -> WBIKeys? {
        if let keys = cachedWBIKeys, let date = cachedWBIKeysDate {
            if WBISigner.isKeyFresh(storedAt: date, now: now) {
                return keys
            }
            cachedWBIKeys = nil
            cachedWBIKeysDate = nil
        }
        guard let data = UserDefaults.standard.data(forKey: persistedWBIKeysKey),
            let persisted = try? JSONDecoder.bili.decode(PersistedWBIKeys.self, from: data),
            WBISigner.isKeyFresh(storedAt: persisted.storedAt, now: now)
        else { return nil }
        cachedWBIKeys = persisted.keys
        cachedWBIKeysDate = persisted.storedAt
        return persisted.keys
    }
    func storeWBIKeys(_ keys: WBIKeys) {
        cachedWBIKeys = keys
        cachedWBIKeysDate = Date()
        if let data = try? JSONEncoder.bili.encode(PersistedWBIKeys(keys: keys, storedAt: Date())) {
            UserDefaults.standard.set(data, forKey: persistedWBIKeysKey)
        }
    }
    func clearWBIKeys() {
        cachedWBIKeys = nil
        cachedWBIKeysDate = nil
        UserDefaults.standard.removeObject(forKey: persistedWBIKeysKey)
    }
    private func isWBICoolingDown(epoch: UInt64, now: Date, cooldown: TimeInterval = 5) -> Bool {
        SharedWBIRefreshPolicy.isCoolingDown(epoch: epoch, lastEpoch: lastWBIRiskControlRefreshEpoch,
            lastRefresh: lastWBIRiskControlRefreshAt, now: now, cooldown: cooldown)
    }
    func shouldForceWBIRefreshAfterRiskControl(epoch: UInt64, now: Date = Date(), cooldown: TimeInterval = 5) -> Bool {
        guard SharedWBIRefreshPolicy.canRefresh(epoch: epoch, lastEpoch: lastWBIRiskControlRefreshEpoch,
            lastRefresh: lastWBIRiskControlRefreshAt, now: now, cooldown: cooldown)
        else { return false }
        lastWBIRiskControlRefreshEpoch = epoch
        lastWBIRiskControlRefreshAt = now
        return true
    }
    func wbiKeysFetchTask() -> Task<WBIKeys, Error>? { wbiKeysTask }
    func setWBIKeysFetchTask(_ task: Task<WBIKeys, Error>) {
        wbiFetchID &+= 1
        wbiKeysTask = task
        wbiFetchHandlesRiskControl = false
    }
    func clearWBIKeysFetchTask() {
        wbiFetchID &+= 1
        wbiKeysTask = nil
        wbiFetchHandlesRiskControl = false
    }

    // No suspension between checking the epoch/cooldown and publishing the shared task.
    func claimWBIKeysFetch(
        policy: WBIFetchPolicy, epoch: UInt64, priority: TaskPriority, now: Date = Date(),
        fetch: @escaping @Sendable () async throws -> WBIKeys
    ) throws -> Task<WBIKeys, Error> {
        guard epoch >= wbiFetchEpoch else { throw CancellationError() }
        if epoch != wbiFetchEpoch {
            clearWBIKeysFetchTask()
            wbiFetchEpoch = epoch
        }
        let denial = BiliAPIError.api(code: -352, message: "WBI 签名刷新冷却中")
        if policy == .riskControl {
            if let task = wbiKeysTask, wbiFetchHandlesRiskControl { return task }
            guard shouldForceWBIRefreshAfterRiskControl(epoch: epoch, now: now) else { throw denial }
            clearWBIKeysFetchTask()
            clearWBIKeys()
            wbiFetchHandlesRiskControl = true
        }
        if let task = wbiKeysTask { return task }
        if policy == .normal, let keys = freshCachedWBIKeys(now: now) { return Task { keys } }
        // Startup fallback can request a second forced refresh after a failed -352 retry.
        if policy != .riskControl, isWBICoolingDown(epoch: epoch, now: now) { throw denial }
        if policy == .force { clearWBIKeys() }

        wbiFetchID &+= 1
        let id = wbiFetchID
        let task = Task<WBIKeys, Error>(priority: priority) {
            defer { if id == self.wbiFetchID { self.clearWBIKeysFetchTask() } }
            let keys = try await fetch()
            guard id == self.wbiFetchID else { throw CancellationError() }
            self.storeWBIKeys(keys)
            return keys
        }
        wbiKeysTask = task
        return task
    }
    func navUserTask() -> Task<NavUserInfo, Error>? { navTask }
    func setNavUserTask(_ task: Task<NavUserInfo, Error>) { navTask = task }
    func clearNavUserTask() { navTask = nil }
    func videoListTask(for key: String) -> Task<[VideoItem], Error>? { videoListTasks[key] }
    func setVideoListTask(_ task: Task<[VideoItem], Error>, for key: String) { videoListTasks[key] = task }
    func clearVideoListTask(for key: String) { videoListTasks[key] = nil }
    func clearHomeRecommendState() {
        recommendEpoch &+= 1
        recommendScopeKey=nil
        for (key,task) in videoListTasks where key.hasPrefix("recommend|"){task.cancel()}
        homeRecommendCursor=BiliAppRecommendCursor()
        portraitRecommendCursor=BiliAppRecommendCursor()
        prewarmedHomeRecommend = nil
        foregroundClaimedPrewarmKeys.removeAll()
        videoListTasks = videoListTasks.filter { !$0.key.hasPrefix("recommend|") }
    }
    func claimPrewarmOrActiveRecommendTask(for key: String, allowPrewarmHandoff: Bool, maxAge: TimeInterval = 8)
        -> HomeRecommendClaimResult {
        if allowPrewarmHandoff,let entry=prewarmedHomeRecommend {
            if entry.key==key {
                prewarmedHomeRecommend=nil
                if Date().timeIntervalSince(entry.storedAt)<=maxAge{return .prewarmedVideos(entry.videos)}
            }else if Date().timeIntervalSince(entry.storedAt)>maxAge{prewarmedHomeRecommend=nil}
        }
        if let task = videoListTasks[key] {
            foregroundClaimedPrewarmKeys.insert(key)
            return .inFlightTask(task)
        }
        return .none
    }
    func finishPrewarmRecommendTask(for key:String,videos:[VideoItem],expectedEpoch:UInt64?=nil) {
        guard expectedEpoch == nil || expectedEpoch == recommendEpoch else{return}
        videoListTasks[key] = nil
        if foregroundClaimedPrewarmKeys.remove(key) == nil, !videos.isEmpty {
            prewarmedHomeRecommend = PrewarmedHomeRecommendResult(key: key, videos: videos, storedAt: Date())
        }
    }
    func failPrewarmRecommendTask(for key: String) {
        videoListTasks[key] = nil
        foregroundClaimedPrewarmKeys.remove(key)
    }
    func appRecommendFeedIndex(defaulting defaultIndex: Int, scope: RecommendFeedCursorScope = .home) -> Int {
        switch scope {
        case .home: homeRecommendCursor.index(defaulting:defaultIndex)
        case .portraitFeed: portraitRecommendCursor.index(defaulting:defaultIndex)
        }
    }
    func setAppRecommendFeedIndex(_ index: Int?, scope: RecommendFeedCursorScope = .home, expectedEpoch:UInt64?=nil) {
        guard expectedEpoch == nil || expectedEpoch == recommendEpoch else{return}
        switch scope {
        case .home: homeRecommendCursor.setIndex(index)
        case .portraitFeed: portraitRecommendCursor.setIndex(index)
        }
    }
    func ownedNextAppFallbackWebFreshIndex(for index:Int,scope:RecommendFeedCursorScope,epoch:UInt64)->Int? {
        guard epoch==recommendEpoch else{return nil}
        return nextAppFallbackWebFreshIndex(for:index,scope:scope)
    }
    func nextAppFallbackWebFreshIndex(for requestedFreshIndex: Int, scope: RecommendFeedCursorScope = .home) -> Int {
        switch scope {
        case .home: return homeRecommendCursor.nextFallbackWebIndex(for:requestedFreshIndex)
        case .portraitFeed: return portraitRecommendCursor.nextFallbackWebIndex(for:requestedFreshIndex)
        }
    }
    func videoDetailTask(for bvid: String) -> Task<VideoItem, Error>? { videoDetailTasks[bvid] }
    func setVideoDetailTask(_ task: Task<VideoItem, Error>, for bvid: String) { videoDetailTasks[bvid] = task }
    func clearVideoDetailTask(for bvid: String) { videoDetailTasks[bvid] = nil }
    func clearVideoDetailTasks(containing bvid: String) {
        for key in videoDetailTasks.keys.filter({ $0.hasPrefix("bvid:\(bvid)|") }) {
            videoDetailTasks[key]?.cancel()
            videoDetailTasks[key] = nil
        }
    }
    func uploaderProfileTask(for mid: Int) -> Task<UploaderProfile, Error>? { uploaderProfileTasks[mid] }
    func setUploaderProfileTask(_ task: Task<UploaderProfile, Error>, for mid: Int) { uploaderProfileTasks[mid] = task }
    func clearUploaderProfileTask(for mid: Int) { uploaderProfileTasks[mid] = nil }
    func startupWBISuppressionStatus() async -> StartupWBISuppressionStatus? {
        await startupWBIHealth.suppressionStatus()
    }
    func recordStartupWBISuccess() async -> Bool { await startupWBIHealth.recordSuccess() }
    func recordStartupWBIFailure(reason: String) async -> StartupWBIHealthUpdate {
        await startupWBIHealth.recordFailure(reason: reason)
    }
    func startupWBIRouteHint(for key: StartupWBIRouteHintKey) async -> StartupWBIRouteHint? {
        await startupWBIRouteHints.hint(for: key)
    }
    func storeStartupWBIRouteHint(_ hint: StartupWBIRouteHint, for key: StartupWBIRouteHintKey) async {
        await startupWBIRouteHints.store(hint, for: key)
    }
    func pendingPlayURLRequest(for key: PendingPlayURLRequestKey) -> PendingPlayURLRequest? { playURLRequestTasks[key] }
    func insertPendingPlayURLRequestIfAbsent(_ request: PendingPlayURLRequest, for key: PendingPlayURLRequestKey)
        -> PendingPlayURLRequest? {
        if let existing = playURLRequestTasks[key] { return existing }
        playURLRequestTasks[key] = request
        return nil
    }
    func clearPendingPlayURLRequest(for key: PendingPlayURLRequestKey, id: UUID) {
        if let flight=playURLRequestTasks[key],flight.id==id {flight.complete();playURLRequestTasks[key]=nil}
    }
    func playURLStageTask(for key: String) -> PendingPlayURLStageRequest? { playURLStageTasks[key] }
    func insertPlayURLStageTaskIfAbsent(_ request: PendingPlayURLStageRequest, for key: String)
        -> PendingPlayURLStageRequest? {
        if let existing = playURLStageTasks[key] { return existing }
        playURLStageTasks[key] = request
        return nil
    }
    func clearPlayURLStageTask(for key: String, id: UUID) {
        if let flight=playURLStageTasks[key],flight.id==id {flight.complete();playURLStageTasks[key]=nil}
    }
    func clearPlayURLFailuresAndTasks(containing bvid: String, cid: Int? = nil) async {
        guard !bvid.isEmpty else { return }
        await startupWBIRouteHints.clear(containing: bvid, cid: cid)
        let identity = "|\(bvid)|" + (cid.map { "\($0)|" } ?? "")
        // A retry invalidates local work, not an unexpired service denial.
        for (key, failure) in playURLFailureCache where key.contains(identity)
            && SharedFullPlayURLFallbackTransaction.serviceDenial(failure.error) == nil {
            playURLFailureCache[key] = nil
        }
        for key in playURLStageTasks.keys.filter({ $0.contains(identity) }) {
            playURLStageTasks[key]?.retire()
            playURLStageTasks[key] = nil
        }
        for key in playURLRequestTasks.keys.filter({ $0.cacheKey.bvid == bvid && (cid == nil || $0.cacheKey.cid == cid) }) {
            playURLRequestTasks[key]?.retire()
            playURLRequestTasks[key] = nil
        }
    }
    func clearAllPlayURLFailuresAndTasks() async {
        await startupWBIRouteHints.clear()
        playURLFailureCache.removeAll()
        playURLStageTasks.values.forEach { $0.retire() }
        playURLStageTasks.removeAll()
        playURLRequestTasks.values.forEach { $0.retire() }
        playURLRequestTasks.removeAll()
    }
    func cachedPlayURLFailure(for key: String) -> BiliAPIError? {
        let now = CACurrentMediaTime()
        if let cached = playURLFailureCache[key] {
            if cached.expiresAt > now { return cached.error }
            playURLFailureCache[key] = nil
        }
        playURLFailureCache = playURLFailureCache.filter { $0.value.expiresAt > now }
        return nil
    }
    func storePlayURLFailure(_ error: Error, for key: String) {
        guard let cacheableError = BiliAPIClient.cacheablePlayURLFailure(error) else { return }
        let now = CACurrentMediaTime()
        playURLFailureCache[key] = CachedPlayURLFailure(
            error: cacheableError, expiresAt: now + BiliAPIClient.playURLFailureTTL(for: cacheableError))
        playURLFailureCache = playURLFailureCache.filter { $0.value.expiresAt > now }
        guard playURLFailureCache.count > playURLFailureCacheLimit else { return }
        let overflow = playURLFailureCache.count - playURLFailureCacheLimit
        for key in playURLFailureCache.sorted(by: { $0.value.expiresAt < $1.value.expiresAt }).prefix(overflow).map(
            \.key) { playURLFailureCache[key] = nil }
    }
}


nonisolated struct InteractionRequestContext: Sendable {
    let cookieHeader: String
    let appAccessKey: String?
    let isLoggedIn: Bool
    let csrfToken: String?
    let currentUserMID: Int?
}

nonisolated struct AccountLibraryRequestContext: Sendable {
    let cookieHeader: String
    let isLoggedIn: Bool
    let currentUserMID: Int?
}

nonisolated struct HomeRecommendRequestContext: Equatable, Sendable {
    let cookieHeader, anonymousCookieHeader: String
    let appAccessKey: String?
    let identityKey: String
    let isLoggedIn, guestModeEnabled: Bool
    let feedSource: HomeRecommendFeedSourcePreference
    let credentialVersion:Int
    var scopeKey:String {"\(credentialVersion)|\(identityKey)|\(guestModeEnabled)|\(feedSource.rawValue)"}
}

nonisolated struct VideoListenPlaylistRequestContext: Sendable {
    let cookieHeader, anonymousCookieHeader: String
    let appAccessKey: String?
    let guestModeEnabled: Bool
}

nonisolated struct BiliAPITransportRequestContext: Sendable {
    let cookieHeader, anonymousCookieHeader: String
    let isLoggedIn: Bool
    let csrfToken: String?
    let guestModeEnabled: Bool
}

nonisolated final class BiliAPIClient: @unchecked Sendable {
    let baseURL = URL(string: "https://api.bilibili.com")!
    let appURL = URL(string: "https://app.bilibili.com")!
    let commentURL = URL(string: "https://comment.bilibili.com")!
    let searchSuggestURL = URL(string: "https://s.search.bilibili.com")!
    static let mobileUserAgent = BiliSharedPlayURLQuery.mobileUserAgent
    static let webUserAgent = BiliSharedPlayURLQuery.webUserAgent
    let session: URLSession
    let sessionStore: SessionStore
    let libraryStore: LibraryStore
    let homeRecommendDiagnosticsStore: HomeRecommendDiagnosticsStore
    let playURLCache: PlayURLCache
    let webPagePlayInfoStreamFetch: @Sendable (URLRequest, Float) async throws -> BiliWebPagePlayInfoStreamResult
    let state = BiliAPIClientState()
    let riskControl = BiliAPIRiskControl()
    #if os(iOS)
    // This adapter has no independent login or risk store. It calls the same
    // actual Catalog source that Mac invokes, using this client's authority.
    @MainActor lazy var macReferenceCoordinator=MobileMacReferenceCoordinator(api:self)
    #endif
    private let readCoalescingSourceID = UUID()
    static let uploaderLogger = Logger(subsystem: "cc.bili", category: "Uploader")
    init(
        session: URLSession = .shared, sessionStore: SessionStore, libraryStore: LibraryStore,
        homeRecommendDiagnosticsStore: HomeRecommendDiagnosticsStore, playURLCache: PlayURLCache = .shared,
        webPagePlayInfoStreamFetch:
            @escaping @Sendable (URLRequest, Float) async throws -> BiliWebPagePlayInfoStreamResult = {
                request, priority in
                try await BiliWebPagePlayInfoStreamingSession.shared.fetch(request: request, priority: priority)
            }
    ) {
        self.session = session
        self.sessionStore = sessionStore
        self.libraryStore = libraryStore
        self.homeRecommendDiagnosticsStore = homeRecommendDiagnosticsStore
        self.playURLCache = playURLCache
        self.webPagePlayInfoStreamFetch = webPagePlayInfoStreamFetch
    }
    struct RequestSnapshot: Sendable {
        let cookieHeader, anonymousCookieHeader: String
        let appAccessKey: String?
        let homeRecommendIdentityKey: String
        let isLoggedIn: Bool
        let csrfToken: String?
        let currentUserMID, preferredVideoQuality, cellularPreferredVideoQuality: Int?
        let playbackStreamSourcePreference: PlaybackStreamSourcePreference
        let homeRecommendFeedSourcePreference: HomeRecommendFeedSourcePreference
        let guestModeEnabled: Bool
        let playbackCredentialVersion: Int
        let isAccountPurposeEnabled: Bool
        let effectivePreferredVideoQuality: Int?
        let playbackPlayableFallbackDeadlineExperimentEnabled: Bool
    }
    // Content and playback have different account purposes. Only an exact
    // authenticated match may use the shared authority-first demand path.
    nonisolated func matchingAuthoritativeDemandCredentialVersion() -> Int? {
        let content=requestSnapshot(purpose:.main), playback=requestSnapshot(purpose:.playback)
        guard content.isLoggedIn,playback.isLoggedIn,!content.guestModeEnabled,!playback.guestModeEnabled,
              playback.isAccountPurposeEnabled,let mid=playback.currentUserMID,mid>0,
              content.currentUserMID==mid,content.playbackCredentialVersion==playback.playbackCredentialVersion else{return nil}
        return playback.playbackCredentialVersion
    }
    nonisolated func foregroundLinkScope() -> SharedForegroundLinkScope? {
        guard let version = matchingAuthoritativeDemandCredentialVersion() else { return nil }
        let playback = requestSnapshot(purpose: .playback)
        guard playback.playbackCredentialVersion == version, playback.isLoggedIn,
              !playback.guestModeEnabled, playback.isAccountPurposeEnabled,
              let mid = playback.currentUserMID, mid > 0 else { return nil }
        return .init(accountMID: mid, credentialVersion: version,
            networkGeneration: NetworkPathSnapshot.shared.networkGeneration,
            configured: playback.playbackStreamSourcePreference,
            requestedQuality:playback.effectivePreferredVideoQuality ?? LibraryStore.defaultPreferredVideoQuality)
    }
    nonisolated func requestSnapshot(purpose: BiliAccountPurpose = .main) -> RequestSnapshot {
        let settings = libraryStore.threadSafeRequestSettings()
        let preferred = settings.preferredVideoQuality
        let cellular = settings.cellularPreferredVideoQuality
        let account = sessionStore.requestAccountScope(for: purpose, multiAccountEnabled: settings.multiAccountEnabled,
            guestModeEnabled: settings.guestModeEnabled).credential
        return RequestSnapshot(
            cookieHeader: account.cookieHeader, anonymousCookieHeader: account.anonymousCookieHeader,
            appAccessKey: account.accessKey, homeRecommendIdentityKey: sessionStore.threadSafeRecommendCacheIdentityKey(
                guestModeEnabled: settings.guestModeEnabled),
            isLoggedIn: account.isLoggedIn, csrfToken: account.csrfToken, currentUserMID: account.accountMID,
            preferredVideoQuality: preferred, cellularPreferredVideoQuality: cellular,
            playbackStreamSourcePreference: settings.playbackStreamSourcePreference,
            homeRecommendFeedSourcePreference: settings.homeRecommendFeedSourcePreference,
            guestModeEnabled: settings.guestModeEnabled, playbackCredentialVersion: account.version,
            isAccountPurposeEnabled: account.isPurposeEnabled,
            effectivePreferredVideoQuality: LibraryStore.effectivePreferredVideoQuality(
                preferred: preferred, cellular: cellular, networkClass: PlaybackEnvironment.current.networkClass),
            playbackPlayableFallbackDeadlineExperimentEnabled: settings
                .playbackPlayableFallbackDeadlineExperimentEnabled)
    }
}

nonisolated extension BiliAPIClient {
    typealias AppRecommendHeaderContext = BiliAppRecommendRequestPolicy.HeaderContext
    static func awaitSharedTask<Value: Sendable>(_ task: Task<Value, Error>) async throws -> Value {
        let waiter = PendingTaskWaiter<Value>()
        Task { do { waiter.succeed(try await task.value) } catch { waiter.fail(error) } }
        return try await withTaskCancellationHandler {
            try await waiter.value()
        } onCancel: { waiter.fail(CancellationError()) }
    }
    static func md5Hex(_ value: String) -> String {
        BiliSharedCrypto.md5Hex(value)
    }
    static func buildMultipartBody(boundary: String, fields: [String: String], fileField: String, fileName: String,
        mimeType: String, fileData: Data) -> Data {
        var body = Data()
        for (name, value) in fields.sorted(by: { $0.key < $1.key }) {
            body.append(contentsOf: "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8)
        }
        body.append(
            contentsOf:
                "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(fileField)\"; filename=\"\(fileName)\"\r\nContent-Type: \(mimeType)\r\n\r\n"
                .utf8)
        body.append(fileData)
        body.append(contentsOf: "\r\n--\(boundary)--\r\n".utf8)
        return body
    }
    static func extractMarkedJSONObject(from html: String, markers: [String]) -> Data? {
        markers.lazy.compactMap { marker in
            html.range(of: marker).flatMap { extractBalancedJSONObject(from: html[$0.upperBound...]) }?.data(using: .utf8)
        }.first
    }
    static func piliPodStyleAppRecommendHeaders(cookieHeader: String, profile: BiliAppSigner.Profile)
        -> AppRecommendHeaderContext {
        BiliAppRecommendRequestPolicy.headers(cookieHeader:cookieHeader,profile:profile)
    }
    static func uploaderAppHeaders(cookieHeader: String, profile: BiliAppSigner.Profile) -> [String: String] {
        piliPodStyleAppRecommendHeaders(cookieHeader: cookieHeader, profile: profile).headers
    }
    static func interactionAppHeaders(cookieHeader: String, profile: BiliAppSigner.Profile) -> [String: String] {
        piliPodStyleAppRecommendHeaders(cookieHeader: cookieHeader, profile: profile).headers
    }
    static func piliPlusTraceID() -> String { BiliAppRecommendRequestPolicy.piliPlusTraceID() }
    static func stableHexToken(seed:String,length:Int)->String {
        BiliAppRecommendRequestPolicy.stableHexToken(seed:seed,length:length)
    }
    func prewarmStartupResources() async {
        _ = try? await fetchNavUser()
        if await state.freshCachedWBIKeys() == nil { await prewarmPlaybackSigningKeys() }
    }
    static func preconnectTargetURLs(feedSource: HomeRecommendFeedSourcePreference, force: Bool = false) -> [URL] {
        if force {
            return [BiliURLSessionFactory.preconnectAPIURL, BiliURLSessionFactory.preconnectAppAPIURL]
        }
        return feedSource == .app
            ? [BiliURLSessionFactory.preconnectAppAPIURL, BiliURLSessionFactory.preconnectAPIURL]
            : [BiliURLSessionFactory.preconnectAPIURL]
    }
    func preconnectCoreHosts(feedSource: HomeRecommendFeedSourcePreference, force: Bool = false) async {
        var targets = Self.preconnectTargetURLs(feedSource: feedSource, force: force)
        if !targets.contains(BiliURLSessionFactory.preconnectAppAPIURL) {
            targets.append(BiliURLSessionFactory.preconnectAppAPIURL)
        }
        _ = await BiliNetworkPreconnectCoordinator.shared.preconnect(
            urls: targets, using: session, assumesHTTP3: true, force: force)
    }
    func resetPlaybackAuthorizationState() async {
        await state.clearAllPlayURLFailuresAndTasks()
        await state.clearWBIKeys()
        await ResourceCacheCenter.clearAPI()
        await riskControl.advanceSessionEpoch()
    }
    func resetRiskControlState() async {
        await riskControl.advanceSessionEpoch()
    }
    func activeNavUserTask() async -> Task<NavUserInfo, Error>? { await state.navUserTask() }
    func storeNavUserTask(_ task: Task<NavUserInfo, Error>) async { await state.setNavUserTask(task) }
    func clearStoredNavUserTask() async { await state.clearNavUserTask() }
    func clearWBIKeysForDynamicFeed() async { await state.clearWBIKeys() }
    func prewarmPlaybackSigningKeys(priority: Float = URLSessionTask.defaultPriority) async {
        _ = try? await fetchWBIKeys(priority: priority)
    }
    nonisolated static func isWBIRiskControlError(_ error: Error) -> Bool {
        SharedWBIRefreshPolicy.isRiskControlError(error)
    }
    func refreshPlaybackSigningKeys() async throws -> WBIKeys {
        try await fetchWBIKeys(priority: URLSessionTask.highPriority, forcesNetworkRefresh: true)
    }
    func refreshWBIKeysAfterRiskControl() async throws -> WBIKeys {
        try await fetchWBIKeys(priority: URLSessionTask.highPriority, policy: .riskControl)
    }
    func signedWBIQuery(_ query: [String: String]) async throws -> [String: String] {
        WBISigner.sign(query, keys: try await fetchWBIKeys(priority: URLSessionTask.highPriority))
    }
    func storeWBIKeysIfPresent(from info: NavUserInfo) async {
        guard let image = info.wbiImg else { return }
        let keys = WBIKeys(imgKey: Self.fileStem(from: image.imgURL), subKey: Self.fileStem(from: image.subURL))
        guard !keys.imgKey.isEmpty, !keys.subKey.isEmpty else { return }
        await state.storeWBIKeys(keys)
    }
    func fetchWBIKeys(priority: Float = URLSessionTask.defaultPriority, forcesNetworkRefresh: Bool = false) async throws
        -> WBIKeys {
        try await fetchWBIKeys(priority: priority, policy: forcesNetworkRefresh ? .force : .normal)
    }
    private func fetchWBIKeys(priority: Float, policy: BiliAPIClientState.WBIFetchPolicy) async throws -> WBIKeys {
        if policy == .normal, let keys = await state.freshCachedWBIKeys() { return keys }
        let epoch = await riskControl.currentEpoch
        let task = try await state.claimWBIKeysFetch(
            policy: policy, epoch: epoch, priority: priority >= URLSessionTask.highPriority ? .userInitiated : .utility
        ) { [self] in
            if policy == .normal, let navTask = await activeNavUserTask() {
                if let info = try? await navTask.value, let image = info.wbiImg {
                    let keys = WBIKeys(imgKey: Self.fileStem(from: image.imgURL), subKey: Self.fileStem(from: image.subURL))
                    if !keys.imgKey.isEmpty, !keys.subKey.isEmpty { return keys }
                }
                if let keys = await state.freshCachedWBIKeys() { return keys }
            }
            let snapshot=requestSnapshot()
            let response: BiliResponse<NavUserInfo> = try await get(
                base: baseURL, path: "/x/web-interface/nav", query: [:],
                cookieHeader:snapshot.guestModeEnabled ? snapshot.anonymousCookieHeader:nil,
                cachePolicy: policy == .normal ? .useProtocolCachePolicy : .reloadIgnoringLocalCacheData,
                priority: priority)
            guard response.code != -352, let image = response.payload?.wbiImg else {
                try response.checkCode()
                throw BiliAPIError.missingPayload
            }
            let keys = WBIKeys(imgKey: Self.fileStem(from: image.imgURL), subKey: Self.fileStem(from: image.subURL))
            guard !keys.imgKey.isEmpty, !keys.subKey.isEmpty else { throw BiliAPIError.missingPayload }
            return keys
        }
        return try await task.value
    }
    private static func fileStem(from url: String) -> String {
        URL(string: url)?.deletingPathExtension().lastPathComponent ?? ""
    }
    func transportRequestContext(purpose: BiliAccountPurpose = .main) async -> BiliAPITransportRequestContext {
        let s = requestSnapshot(purpose: purpose)
        return BiliAPITransportRequestContext(
            cookieHeader: s.cookieHeader, anonymousCookieHeader: s.anonymousCookieHeader, isLoggedIn: s.isLoggedIn,
            csrfToken: s.csrfToken, guestModeEnabled: s.guestModeEnabled)
    }
    nonisolated func playbackHistoryWriteOwner() -> SharedPlaybackHistoryWriteOwner? {
        let settings = libraryStore.threadSafeRequestSettings()
        let scope = sessionStore.requestAccountScope(for: .historyWrite,
            multiAccountEnabled: settings.multiAccountEnabled, guestModeEnabled: settings.guestModeEnabled)
        return SharedPlaybackHistoryWriteOwner(scope: scope,
            privacyGeneration: settings.cloudHistoryPrivacyGeneration, incognito: settings.incognitoModeEnabled)
    }
    nonisolated func validatePlaybackHistoryWriteOwner(_ owner: SharedPlaybackHistoryWriteOwner) throws {
        try Task.checkCancellation()
        guard playbackHistoryWriteOwner() == owner else { throw CancellationError() }
    }
    func videoListenPlaylistRequestContext() async -> VideoListenPlaylistRequestContext {
        let s = requestSnapshot(purpose: BiliRequestAccountUse.playback.purpose)
        return VideoListenPlaylistRequestContext(
            cookieHeader: s.cookieHeader, anonymousCookieHeader: s.anonymousCookieHeader, appAccessKey: s.appAccessKey,
            guestModeEnabled: s.guestModeEnabled)
    }
    func interactionRequestContext(purpose: BiliAccountPurpose = BiliRequestAccountUse.commentWeb.purpose) async -> InteractionRequestContext {
        let s = requestSnapshot(purpose: purpose)
        return InteractionRequestContext(cookieHeader: s.cookieHeader, appAccessKey: s.appAccessKey,
            isLoggedIn: s.isLoggedIn, csrfToken: s.csrfToken, currentUserMID: s.currentUserMID)
    }
    func requireInteractionCSRF(purpose: BiliAccountPurpose = .interaction) async throws -> (
        csrf: String, context: InteractionRequestContext) {
        let context = await interactionRequestContext(purpose: purpose)
        guard context.isLoggedIn else { throw BiliAPIError.missingSESSDATA }
        guard let csrf = context.csrfToken, !csrf.isEmpty else { throw BiliAPIError.missingCSRF }
        return (csrf, context)
    }
    func playbackAPIRequestContext() async -> PlaybackAPIRequestContext {
        let s = requestSnapshot(purpose: BiliRequestAccountUse.playback.purpose)
        return PlaybackAPIRequestContext(cookieHeader: s.cookieHeader, anonymousCookieHeader: s.anonymousCookieHeader,
            appAccessKey: s.appAccessKey, effectivePreferredVideoQuality: s.effectivePreferredVideoQuality,
            playbackStreamSourcePreference: s.playbackStreamSourcePreference, isLoggedIn: s.isLoggedIn,
            currentUserMID: s.currentUserMID, guestModeEnabled: s.guestModeEnabled,
            playbackCredentialVersion: s.playbackCredentialVersion, isAccountPurposeEnabled: s.isAccountPurposeEnabled)
    }
    func videoContentRequestContext() async -> VideoContentRequestContext {
        let s = requestSnapshot()
        return VideoContentRequestContext(
            cookieHeader: s.cookieHeader, guestModeCookieHeader: s.guestModeEnabled ? s.anonymousCookieHeader : nil,
            credentialVersion:s.playbackCredentialVersion,identityKey:s.homeRecommendIdentityKey)
    }
    func homeRecommendRequestContext() async -> HomeRecommendRequestContext {
        captureHomeRecommendRequestContext()
    }
    nonisolated func captureHomeRecommendRequestContext()->HomeRecommendRequestContext {
        let s=requestSnapshot()
        return HomeRecommendRequestContext(
            cookieHeader: s.cookieHeader, anonymousCookieHeader: s.anonymousCookieHeader, appAccessKey: s.appAccessKey,
            identityKey: s.homeRecommendIdentityKey, isLoggedIn: s.isLoggedIn, guestModeEnabled: s.guestModeEnabled,
            feedSource:s.homeRecommendFeedSourcePreference,credentialVersion:s.playbackCredentialVersion)
    }
    func accountLibraryRequestContext(purpose: BiliAccountPurpose) async -> AccountLibraryRequestContext {
        let s = requestSnapshot(purpose: purpose)
        return AccountLibraryRequestContext(
            cookieHeader: s.cookieHeader, isLoggedIn: s.isLoggedIn, currentUserMID: s.currentUserMID)
    }
    func liveAccountRequestIdentity() async -> (cookieHeader: String, currentUserMID: Int?) {
        let s = requestSnapshot()
        return (s.cookieHeader, s.currentUserMID)
    }
    nonisolated struct DynamicFeedAuthSnapshot: Equatable, Sendable {
        let identityKey: String
        let cookieHeader: String
        let anonymousCookieHeader: String
        let isLoggedIn: Bool
        let currentUserMID: Int?
    }
    nonisolated func dynamicFeedAuthSnapshot() -> DynamicFeedAuthSnapshot {
        let s = requestSnapshot(purpose: BiliRequestAccountUse.dynamic.purpose)
        let identityKey =
            "\(BiliAccountPurpose.dynamicFeed.rawValue)|mid-\(s.currentUserMID ?? 0)|credential-\(s.playbackCredentialVersion)|enabled-\(s.isAccountPurposeEnabled)"
        return DynamicFeedAuthSnapshot(
            identityKey: identityKey,
            cookieHeader: s.cookieHeader,
            anonymousCookieHeader: s.anonymousCookieHeader,
            isLoggedIn: s.isLoggedIn,
            currentUserMID: s.currentUserMID)
    }
    func dynamicFeedRequestContext() async -> (cookieHeader: String, anonymousCookieHeader: String, isLoggedIn: Bool,
        currentUserMID: Int?) {
        let s = dynamicFeedAuthSnapshot()
        return (s.cookieHeader, s.anonymousCookieHeader, s.isLoggedIn, s.currentUserMID)
    }
    func anonymousCookieHeader(purpose: BiliAccountPurpose = .main) async -> String {
        requestSnapshot(purpose: purpose).anonymousCookieHeader
    }
    func uploaderProfileRequestContext() async -> (cookieHeader: String, anonymousCookieHeader: String,
        appAccessKey: String?, isLoggedIn: Bool) {
        let s = requestSnapshot()
        return (s.cookieHeader, s.anonymousCookieHeader, s.appAccessKey, s.isLoggedIn)
    }
    func transportSession() -> URLSession { session }
    private var usesPersistentDiskCache: Bool { session.configuration.urlCache != nil }
    func getPayload<T: Decodable & Sendable>(base: URL? = nil, path: String, query: [String: String],
        referer: String = "https://www.bilibili.com", userAgent: String? = nil, cookieHeader: String? = nil,
        additionalHeaders: [String: String] = [:], cachePolicy: URLRequest.CachePolicy = .useProtocolCachePolicy,
        responseCachePolicy: BiliAPIResponseCachePolicy? = nil, priority: Float = URLSessionTask.defaultPriority,
        timeoutInterval: TimeInterval? = nil, responseDataObserver: (@Sendable (Data) -> Void)? = nil,
        onUnwrappedData: (@Sendable (Data) -> Void)? = nil
    ) async throws -> T {
        let response: BiliResponse<T> = try await get(base: base ?? baseURL, path: path, query: query,
            referer: referer, userAgent: userAgent, cookieHeader: cookieHeader, additionalHeaders: additionalHeaders,
            cachePolicy: cachePolicy, responseCachePolicy: responseCachePolicy, priority: priority,
            timeoutInterval: timeoutInterval, responseDataObserver: responseDataObserver,
            onUnwrappedData: onUnwrappedData)
        return try response.unwrap()
    }
    func postFormOK(base: URL? = nil, path: String, body: [String: String],
        referer: String = "https://www.bilibili.com", userAgent: String? = nil, cookieHeader: String? = nil,
        retryPolicy: BiliNetworkRetryPolicy = .api) async throws {
        let response: BiliResponse<EmptyPayload> = try await postForm(
            base: base ?? baseURL, path: path, body: body, referer: referer, userAgent: userAgent,
            cookieHeader: cookieHeader, retryPolicy: retryPolicy)
        try response.checkCode()
    }
    func get<T: Decodable & Sendable>(base: URL, path: String, query: [String: String],
        referer: String = "https://www.bilibili.com", userAgent: String? = nil, cookieHeader: String? = nil,
        additionalHeaders: [String: String] = [:], cachePolicy: URLRequest.CachePolicy = .useProtocolCachePolicy,
        responseCachePolicy: BiliAPIResponseCachePolicy? = nil, priority: Float = URLSessionTask.defaultPriority,
        timeoutInterval: TimeInterval? = nil, coalesceRead: Bool = true,
        onTransportOwnerSuccess: (@Sendable (UInt64) -> Void)? = nil, responseDataObserver: (@Sendable (Data) -> Void)? = nil,
        onUnwrappedData: (@Sendable (Data) -> Void)? = nil
    ) async throws -> T {
        var request = try await makeRequest(
            base: base, path: path, query: query, referer: referer, userAgent: userAgent, cookieHeader: cookieHeader,
            additionalHeaders: additionalHeaders, cachePolicy: cachePolicy)
        request.networkServiceType =
            priority >= URLSessionTask.highPriority
            ? .responsiveData
            : (priority <= URLSessionTask.lowPriority ? .background : .default)
        if let timeoutInterval { request.timeoutInterval = timeoutInterval }
        let bypassesLocalCache = cachePolicy == .reloadIgnoringLocalCacheData
        let hasVolatileWBIQuery = query["w_rid"] != nil || query["wts"] != nil
        if cachePolicy == .useProtocolCachePolicy,
            hasVolatileWBIQuery || responseCachePolicy.map(BiliAPIResponseDiskCache.shouldPersist(policy:)) == true
        {
            request.cachePolicy = .reloadIgnoringLocalCacheData
        }
        let responseCacheKey = responseCachePolicy.flatMap { _ in Self.responseCacheKey(for: request) }
        if let responseCachePolicy, !bypassesLocalCache, let responseCacheKey {
            if let freshObject = BiliAPIDecodedObjectCache.shared.freshValue(for: responseCacheKey, as: T.self) {
                if let onUnwrappedData,
                    (freshObject as? any BiliUnwrappableAPIResponse)?.hasUnwrappablePayload == true
                {
                    if let cachedData = await BiliAPIResponseMemoryCache.shared.freshData(for: responseCacheKey),
                        !cachedData.isEmpty
                    {
                        onUnwrappedData(cachedData)
                    } else if usesPersistentDiskCache,
                        BiliAPIResponseDiskCache.shouldPersist(policy: responseCachePolicy),
                        let diskEntry = await BiliAPIResponseDiskCache.shared.loadAsync(
                            for: responseCacheKey, allowingStale: false),
                        !diskEntry.data.isEmpty
                    {
                        onUnwrappedData(diskEntry.data)
                    }
                }
                return freshObject
            }
            let allowsStale = responseCachePolicy.staleTTL > responseCachePolicy.freshTTL
            if let memoryEntry = await BiliAPIResponseMemoryCache.shared.lookup(
                for: responseCacheKey, allowingStale: allowsStale)
            {
                if memoryEntry.isFresh {
                    guard !memoryEntry.data.isEmpty else { throw BiliAPIError.emptyData }
                    let decoded: T = try await Self.decode(memoryEntry.data, priority: priority)
                    BiliAPIDecodedObjectCache.shared.store(decoded, for: responseCacheKey, policy: responseCachePolicy)
                    Self.notifyUnwrappedDataIfEligible(
                        decoded: decoded, data: memoryEntry.data, onUnwrappedData: onUnwrappedData)
                    return decoded
                }
                if let staleObject = BiliAPIDecodedObjectCache.shared.staleValue(for: responseCacheKey, as: T.self) {
                    refreshResponseCacheInBackground(request, responseType: T.self, cacheKey: responseCacheKey,
                        policy: responseCachePolicy, priority: priority, coalesceRead: coalesceRead, responseDataObserver: responseDataObserver,
                        onUnwrappedData: onUnwrappedData)
                    return staleObject
                }
                if let decoded: T = try? await Self.decode(memoryEntry.data, priority: priority) {
                    refreshResponseCacheInBackground(request, responseType: T.self, cacheKey: responseCacheKey,
                        policy: responseCachePolicy, priority: priority, coalesceRead: coalesceRead, responseDataObserver: responseDataObserver,
                        onUnwrappedData: onUnwrappedData)
                    return decoded
                }
            } else if allowsStale {
                if let staleObject = BiliAPIDecodedObjectCache.shared.staleValue(for: responseCacheKey, as: T.self) {
                    refreshResponseCacheInBackground(request, responseType: T.self, cacheKey: responseCacheKey,
                        policy: responseCachePolicy, priority: priority, coalesceRead: coalesceRead, responseDataObserver: responseDataObserver,
                        onUnwrappedData: onUnwrappedData)
                    return staleObject
                }
                if usesPersistentDiskCache, BiliAPIResponseDiskCache.shouldPersist(policy: responseCachePolicy),
                    let diskEntry = await BiliAPIResponseDiskCache.shared.loadAsync(
                        for: responseCacheKey, allowingStale: true),
                    let decoded: T = try? await Self.decode(diskEntry.data, priority: priority)
                {
                    if diskEntry.isFresh {
                        await BiliAPIResponseMemoryCache.shared.store(
                            diskEntry.data, for: responseCacheKey, policy: responseCachePolicy)
                        BiliAPIDecodedObjectCache.shared.store(
                            decoded, for: responseCacheKey, policy: responseCachePolicy)
                        Self.notifyUnwrappedDataIfEligible(
                            decoded: decoded, data: diskEntry.data, onUnwrappedData: onUnwrappedData)
                    } else {
                        refreshResponseCacheInBackground(request, responseType: T.self, cacheKey: responseCacheKey,
                            policy: responseCachePolicy, priority: priority, coalesceRead: coalesceRead, responseDataObserver: responseDataObserver,
                            onUnwrappedData: onUnwrappedData)
                    }
                    return decoded
                }
            }
        }
        do {
            let data = try await readData(for: request, priority: priority, coalesceRead: coalesceRead,
                onTransportOwnerSuccess: onTransportOwnerSuccess)
            guard !data.isEmpty else { throw BiliAPIError.emptyData }
            let decodeTrace=BiliPlayURLRequestTraceContext.current
            let decodeObserver=decodeTrace?.ownerDecodeObserver(for:request)
            let decoded:T=try await Self.decode(data,priority:priority,decodeObserver:decodeObserver)
            if decodeObserver != nil{decodeTrace?.recordOwnerDecodeReturned(request)}
            if let endpoint = BiliAPIReadEndpointDiagnostics.endpoint(for: request),
                let code = (decoded as? any BiliCacheableAPIResponse)?.code, code != 0 {
                BiliAPIReadEndpointDiagnostics.recordAPIRejection(endpoint: endpoint, code: code, stage: .apiResponse)
            }
            let shouldCache = (decoded as? any BiliCacheableAPIResponse)?.shouldCacheResponseData ?? true
            if shouldCache, let responseCachePolicy, let responseCacheKey {
                await BiliAPIResponseMemoryCache.shared.store(data, for: responseCacheKey, policy: responseCachePolicy)
                BiliAPIDecodedObjectCache.shared.store(decoded, for: responseCacheKey, policy: responseCachePolicy)
                if usesPersistentDiskCache, BiliAPIResponseDiskCache.shouldPersist(policy: responseCachePolicy) {
                    BiliAPIResponseDiskCache.shared.store(data, for: responseCacheKey, policy: responseCachePolicy)
                }
            }
            responseDataObserver?(data)
            Self.notifyUnwrappedDataIfEligible(decoded: decoded, data: data, onUnwrappedData: onUnwrappedData)
            return decoded
        } catch {
            if let responseCachePolicy, responseCachePolicy.staleTTL > responseCachePolicy.freshTTL,
                let responseCacheKey {
                if let staleObject = BiliAPIDecodedObjectCache.shared.staleValue(for: responseCacheKey, as: T.self) {
                    return staleObject
                }
                if let staleData = await BiliAPIResponseMemoryCache.shared.staleData(for: responseCacheKey),
                    let decoded: T = try? await Self.decode(staleData, priority: priority)
                { return decoded }
                if usesPersistentDiskCache, BiliAPIResponseDiskCache.shouldPersist(policy: responseCachePolicy),
                    let diskEntry = await BiliAPIResponseDiskCache.shared.loadAsync(
                        for: responseCacheKey, allowingStale: true),
                    let decoded: T = try? await Self.decode(diskEntry.data, priority: priority)
                { return decoded }
            }
            throw error
        }
    }
    private nonisolated static func notifyUnwrappedDataIfEligible<T>(
        decoded: T,
        data: Data,
        onUnwrappedData: (@Sendable (Data) -> Void)?
    ) {
        guard let onUnwrappedData,
            (decoded as? any BiliUnwrappableAPIResponse)?.hasUnwrappablePayload == true
        else { return }
        onUnwrappedData(data)
    }

    func postForm<T: Decodable & Sendable>(base: URL, path: String, body: [String: String],
        referer: String = "https://www.bilibili.com", userAgent: String? = nil, cookieHeader: String? = nil,
        retryPolicy: BiliNetworkRetryPolicy = .api) async throws -> T {
        var request = try await makeRequest(
            base: base, path: path, query: [:], referer: referer, userAgent: userAgent, cookieHeader: cookieHeader)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.formBody(from: body)
        let (data, _) = try await data(for: request, priority: URLSessionTask.highPriority, retryPolicy: retryPolicy)
        guard !data.isEmpty else { throw BiliAPIError.emptyData }
        return try await Self.decode(data, priority: URLSessionTask.highPriority)
    }
    func postMultipart<T: Decodable & Sendable>(base: URL, path: String, fields: [String: String], fileField: String,
        fileName: String, mimeType: String, fileData: Data, referer: String = "https://www.bilibili.com"
    ) async throws -> T {
        let boundary = "CiliCiliBoundary\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        let body = Self.buildMultipartBody(boundary: boundary, fields: fields, fileField: fileField,
            fileName: fileName, mimeType: mimeType, fileData: fileData)
        var request = try await makeRequest(base: base, path: path, query: [:], referer: referer,
            cookieHeader: await interactionRequestContext().cookieHeader)
        request.httpMethod = "POST"
        request.timeoutInterval = 45
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue(String(body.count), forHTTPHeaderField: "Content-Length")
        request.httpBody = body
        let (data, _) = try await data(for: request, priority: URLSessionTask.highPriority, retryPolicy: .api)
        guard !data.isEmpty else { throw BiliAPIError.emptyData }
        return try await Self.decode(data, priority: URLSessionTask.highPriority)
    }
    func postSignedAPIForm<T: Decodable & Sendable>(path: String, fields: [String: String],
        profile: BiliAppSigner.Profile, cookieHeader: String, additionalHeaders: [String: String]) async throws -> T {
        var request = try await makeRequest(base: baseURL, path: path, query: [:],
            referer: "https://space.bilibili.com", userAgent: profile.userAgent, cookieHeader: cookieHeader,
            additionalHeaders: additionalHeaders, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.formBody(from: BiliAppSigner.sign(fields, profile: profile))
        let (data, _) = try await data(for: request, priority: URLSessionTask.highPriority)
        guard !data.isEmpty else { throw BiliAPIError.emptyData }
        return try await Self.decode(data, priority: URLSessionTask.highPriority)
    }
    @inline(__always) private static func isUnreservedASCIIQueryToken(_ value: String) -> Bool {
        for byte in value.utf8 {
            let safe = (byte >= 0x30 && byte <= 0x39)
                || (byte >= 0x41 && byte <= 0x5A)
                || (byte >= 0x61 && byte <= 0x7A)
                || byte == 0x2D || byte == 0x2E || byte == 0x5F || byte == 0x7E
            if !safe { return false }
        }
        return true
    }
    @inline(__always) private static func isSafeASCIIPath(_ path: String) -> Bool {
        guard path.utf8.first == 0x2F else { return false }
        for byte in path.utf8 {
            let safe = (byte >= 0x30 && byte <= 0x39)
                || (byte >= 0x41 && byte <= 0x5A)
                || (byte >= 0x61 && byte <= 0x7A)
                || byte == 0x2F || byte == 0x2D || byte == 0x2E || byte == 0x5F || byte == 0x7E
            if !safe { return false }
        }
        return true
    }
    static func fastResolvedRequestURL(base: URL, path: String, query: [String: String]) -> URL? {
        let basePath = base.path
        guard basePath.isEmpty || basePath == "/", isSafeASCIIPath(path) else { return nil }
        let rawBase = base.absoluteString
        guard !rawBase.utf8.contains(where: { $0 == 0x3F || $0 == 0x23 }) else { return nil }
        for (key, value) in query {
            guard isUnreservedASCIIQueryToken(key), isUnreservedASCIIQueryToken(value) else { return nil }
        }
        let trimmedBase = rawBase.utf8.last == 0x2F ? rawBase.dropLast() : Substring(rawBase)
        var built = String()
        built.reserveCapacity(trimmedBase.utf8.count + path.utf8.count + query.count * 20 + 2)
        built.append(contentsOf: trimmedBase)
        built.append(path)
        if !query.isEmpty {
            let sorted = query.sorted { $0.key < $1.key }
            built.append("?")
            for (index, item) in sorted.enumerated() {
                if index > 0 { built.append("&") }
                built.append(item.key)
                built.append("=")
                built.append(item.value)
            }
        }
        return URL(string: built)
    }
    func makeRequest(base: URL, path: String, query: [String: String], referer: String = "https://www.bilibili.com",
        userAgent: String? = nil, cookieHeader: String? = nil, additionalHeaders: [String: String] = [:],
        cachePolicy: URLRequest.CachePolicy = .useProtocolCachePolicy) async throws -> URLRequest {
        let url: URL
        if let fastURL = Self.fastResolvedRequestURL(base: base, path: path, query: query) {
            url = fastURL
        } else {
            url = try BiliContentEndpoint.resolvedURL(base: base, path: path, query: query)
        }
        var request = URLRequest(url: url, cachePolicy: cachePolicy)
        let resolvedCookieHeader: String
        if let cookieHeader {
            resolvedCookieHeader = cookieHeader
        } else { resolvedCookieHeader = await transportRequestContext().cookieHeader }
        for header in BiliURLSessionFactory.apiHeaders(
            referer: referer, userAgent: userAgent ?? Self.mobileUserAgent, cookieHeader: resolvedCookieHeader) {
            request.setValue(header.value, forHTTPHeaderField: header.key)
        }
        for (key, value) in additionalHeaders { request.setValue(value, forHTTPHeaderField: key) }
        if cachePolicy != .useProtocolCachePolicy {
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            request.setValue("no-cache", forHTTPHeaderField: "Pragma")
        }
        return request
    }
    func data(for request: URLRequest, priority: Float = URLSessionTask.defaultPriority,
        retryPolicy: BiliNetworkRetryPolicy = .api,
        beforeStart: (@Sendable () throws -> Void)? = nil) async throws -> (Data, URLResponse) {
        try await executeTransportRequest(
            request, priority: priority, priorityHandle: nil, retryPolicy: retryPolicy, beforeStart: beforeStart)
    }
    private func executeTransportRequest(
        _ request: URLRequest,
        priority: Float,
        priorityHandle: BiliNetworkTaskPriorityHandle?,
        retryPolicy: BiliNetworkRetryPolicy,
        beforeStart: (@Sendable () throws -> Void)? = nil
    ) async throws -> (Data, URLResponse) {
        try beforeStart?()
        let (cooldown, requestEpoch) = await riskControl.checkCooldownAndEpoch(for: request)
        try beforeStart?()
        if cooldown.isCoolingDown {
            let rawSeconds = cooldown.retryAfterSeconds
            let safeSeconds = rawSeconds.isFinite
                ? min(max(0, rawSeconds), BiliAPIRiskControl.maxCooldownSeconds)
                : BiliAPIRiskControl.defaultCooldownSeconds
            let waitSeconds = max(1, Int(ceil(safeSeconds)))
            if let endpoint = BiliAPIReadEndpointDiagnostics.endpoint(for: request) {
                BiliAPIReadEndpointDiagnostics.recordAPIRejection(endpoint: endpoint,
                    code: cooldown.reasonCode == 0 ? -412 : cooldown.reasonCode, stage: .riskCooldown)
            }
            throw BiliAPIError.api(
                code: cooldown.reasonCode == 0 ? -412 : cooldown.reasonCode,
                message: "接口触发风控冷却，请 \(waitSeconds) 秒后重试")
        }
        var req = request
        req.networkServiceType = priority >= URLSessionTask.highPriority ? .responsiveData : .default
        let (data, response) = try await BiliNetworkRetry.data(
            session: transportSession(), request: req, priority: priority, priorityHandle: priorityHandle,
            policy: retryPolicy, beforeStart: beforeStart)
        if let httpResponse = response as? HTTPURLResponse,
            BiliAPIRiskControl.isRiskHTTPStatus(httpResponse.statusCode)
        {
            await riskControl.recordHTTPResponse(httpResponse, for: req, expectedEpoch: requestEpoch)
        }
        try beforeStart?()
        ResourceCacheAutoTrim.schedule()
        return (data, response)
    }
    func requireCSRF() async throws -> String {
        let context = await transportRequestContext(purpose: .main)
        guard context.isLoggedIn else { throw BiliAPIError.missingSESSDATA }
        guard let csrf = context.csrfToken, !csrf.isEmpty else { throw BiliAPIError.missingCSRF }
        return csrf
    }
    static func formBody(from fields: [String: String]) -> Data {
        guard !fields.isEmpty else { return Data() }
        var allSafe = true
        for (key, value) in fields {
            if !isUnreservedASCIIQueryToken(key) || !isUnreservedASCIIQueryToken(value) {
                allSafe = false
                break
            }
        }
        if allSafe {
            var encoded = String()
            encoded.reserveCapacity(fields.count * 20)
            var isFirst = true
            for (key, value) in fields {
                if !isFirst { encoded.append("&") }
                isFirst = false
                encoded.append(key)
                encoded.append("=")
                encoded.append(value)
            }
            return Data(encoded.utf8)
        }
        var components = URLComponents()
        components.queryItems = fields.map { URLQueryItem(name: $0.key, value: $0.value) }
        return Data((components.percentEncodedQuery ?? "").utf8)
    }
    static func randomAlphaNumeric(length:Int)->String {
        BiliSharedPlayURLQuery.randomAlphaNumeric(length:length)
    }
    static func cookieValue(named name:String,in header:String)->String? {
        BiliSharedCookie.cookieValue(named:name,in:header)
    }
    @inline(__always) private static func trimmedASCIISubstring(_ slice: Substring) -> Substring {
        var s = slice.startIndex
        var e = slice.endIndex
        while s < e && (slice[s] == " " || slice[s] == "\t" || slice[s] == "\r" || slice[s] == "\n") {
            s = slice.index(after: s)
        }
        while e > s {
            let prev = slice.index(before: e)
            let ch = slice[prev]
            if ch == " " || ch == "\t" || ch == "\r" || ch == "\n" { e = prev } else { break }
        }
        return slice[s..<e]
    }
    private static func extractCacheKeyCookies(from header: String) -> (mid: String, hasSession: Bool, buvid: String) {
        guard !header.isEmpty else { return ("0", false, "-") }
        var mid: String?
        var hasSession = false
        var buvid: String?
        var cursor = header.startIndex
        while cursor < header.endIndex {
            let nextSemi = header[cursor...].firstIndex(of: ";") ?? header.endIndex
            let pair = header[cursor..<nextSemi]
            if let eq = pair.firstIndex(of: "=") {
                let key = trimmedASCIISubstring(pair[..<eq])
                if key == "DedeUserID", mid == nil {
                    let value = trimmedASCIISubstring(pair[pair.index(after: eq)...])
                    if !value.isEmpty { mid = String(value) }
                } else if key == "SESSDATA", !hasSession {
                    let value = trimmedASCIISubstring(pair[pair.index(after: eq)...])
                    if !value.isEmpty { hasSession = true }
                } else if key == "buvid3", buvid == nil {
                    let value = trimmedASCIISubstring(pair[pair.index(after: eq)...])
                    if !value.isEmpty { buvid = String(value) }
                }
                if mid != nil && hasSession && buvid != nil { break }
            }
            cursor = nextSemi < header.endIndex ? header.index(after: nextSemi) : header.endIndex
        }
        return (mid ?? "0", hasSession, buvid ?? "-")
    }
    static func decode<T: Decodable & Sendable>(_ type: T.Type = T.self, from data: Data, priority: Float,
        decodeObserver:(@Sendable (Bool,Double)->Void)?=nil) async throws -> T {
        if data.count < 8_192 {
            if let decodeObserver{decodeObserver(true,CACurrentMediaTime())}
            let decoded=try JSONDecoder.bili.decode(T.self,from:data)
            if let decodeObserver{decodeObserver(false,CACurrentMediaTime())}
            return decoded
        }
        let taskPriority:TaskPriority=priority>=URLSessionTask.highPriority
            ? .userInitiated:(priority<=URLSessionTask.lowPriority ? .background:.utility)
        return try await Task.detached(priority:taskPriority) {
            if let decodeObserver{decodeObserver(true,CACurrentMediaTime())}
            let decoded=try JSONDecoder.bili.decode(T.self,from:data)
            if let decodeObserver{decodeObserver(false,CACurrentMediaTime())}
            return decoded
        }.value
    }
    static func decode<T:Decodable & Sendable>(_ data:Data,priority:Float,
        decodeObserver:(@Sendable (Bool,Double)->Void)?=nil) async throws->T {
        try await decode(T.self,from:data,priority:priority,decodeObserver:decodeObserver)
    }
    private func refreshResponseCacheInBackground<T: Decodable & Sendable>(
        _ request: URLRequest, responseType _: T.Type, cacheKey: String, policy: BiliAPIResponseCachePolicy,
        priority: Float, coalesceRead: Bool, responseDataObserver: (@Sendable (Data) -> Void)?,
        onUnwrappedData: (@Sendable (Data) -> Void)?) {
        Task(priority: priority >= URLSessionTask.highPriority ? .userInitiated : .utility) { [self] in
            guard let data = try? await readData(for: request, priority: priority, coalesceRead: coalesceRead), !data.isEmpty,
                let decoded: T = try? await Self.decode(data, priority: priority),
                (decoded as? any BiliCacheableAPIResponse)?.shouldCacheResponseData ?? true
            else { return }
            await BiliAPIResponseMemoryCache.shared.store(data, for: cacheKey, policy: policy)
            BiliAPIDecodedObjectCache.shared.store(decoded, for: cacheKey, policy: policy)
            if usesPersistentDiskCache, BiliAPIResponseDiskCache.shouldPersist(policy: policy) {
                BiliAPIResponseDiskCache.shared.store(data, for: cacheKey, policy: policy)
            }
            responseDataObserver?(data)
            if let onUnwrappedData,
                (decoded as? any BiliUnwrappableAPIResponse)?.hasUnwrappablePayload == true
            {
                onUnwrappedData(data)
            }
        }
    }
    func readData(for request: URLRequest, priority: Float, coalesceRead: Bool = true,
        onTransportOwnerSuccess: (@Sendable (UInt64) -> Void)? = nil) async throws -> Data {
        guard coalesceRead, let digest = Self.readRequestCoalescingKey(for: request) else {
            let startedAt = onTransportOwnerSuccess.map { _ in DispatchTime.now().uptimeNanoseconds }
            let (body, response) = try await data(for: request, priority: priority)
            if let startedAt, !body.isEmpty, !Task.isCancelled,
               (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) == true {
                onTransportOwnerSuccess?(startedAt)
            }
            return body
        }
        let scope = BiliReadCoalescingScope(sourceID: readCoalescingSourceID,
            networkGeneration: NetworkPathSnapshot.shared.networkGeneration)
        let onJoin: (@Sendable () -> Void)?
        if let context = BiliPlayURLRequestTraceContext.current,
           BiliPlayURLRequestTraceContext.isTraceRelevantPlayURLRequest(
               request, bvid: context.expectedBVID, cid: context.expectedCID) {
            onJoin = { context.recordUnprovenPlayURLActivity() }
        } else {
            onJoin = nil
        }
        return try await BiliReadRequestCoalescer.shared.data(
            for: scope.key(for: digest), priority: priority, onJoin: onJoin
        ) { [self] priorityHandle in
            // The coalescer invokes this closure only for its actual owner.
            // Joined callers never execute it or receive a new provenance stamp.
            let startedAt = onTransportOwnerSuccess.map { _ in DispatchTime.now().uptimeNanoseconds }
            let (data, response) = try await self.executeTransportRequest(
                request, priority: priority, priorityHandle: priorityHandle, retryPolicy: .api)
            if let startedAt, !data.isEmpty, !Task.isCancelled,
               (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) == true {
                onTransportOwnerSuccess?(startedAt)
            }
            return data
        }
    }
    private static let volatileCacheQueryParamNames: Set<String> = [
        "wts", "w_rid", "dm_img_str", "dm_cover_img_str",
    ]
    private static let ephemeralCoalescingHeaderNames: Set<String> = [
        "x-bili-trace-id", "cache-control", "pragma",
    ]
    static func canonicalCacheURLString(for url: URL) -> String {
        let absolute = url.absoluteString
        guard let qIndex = absolute.firstIndex(of: "?") else { return absolute }
        let queryStart = absolute.index(after: qIndex)
        let hashIndex = absolute[queryStart...].firstIndex(of: "#")
        let queryEnd = hashIndex ?? absolute.endIndex
        let rawQuery = absolute[queryStart..<queryEnd]
        guard rawQuery.contains("wts=") || rawQuery.contains("w_rid=")
            || rawQuery.contains("dm_img_str=") || rawQuery.contains("dm_cover_img_str=")
        else { return absolute }
        // Pure-Swift fast path when query contains no percent-encoding ('%') or '+'
        if !rawQuery.utf8.contains(where: { $0 == 0x25 || $0 == 0x2B }) {
            var pairs: [(name: Substring, value: Substring, raw: Substring)] = []
            pairs.reserveCapacity(12)
            var cursor = rawQuery.startIndex
            while cursor < rawQuery.endIndex {
                let nextAmp = rawQuery[cursor...].firstIndex(of: "&") ?? rawQuery.endIndex
                let item = rawQuery[cursor..<nextAmp]
                if !item.isEmpty {
                    let name: Substring
                    let value: Substring
                    if let eq = item.firstIndex(of: "=") {
                        name = item[..<eq]
                        value = item[item.index(after: eq)...]
                    } else {
                        name = item
                        value = ""
                    }
                    if name != "wts" && name != "w_rid" && name != "dm_img_str" && name != "dm_cover_img_str" {
                        pairs.append((name, value, item))
                    }
                }
                cursor = nextAmp < rawQuery.endIndex ? rawQuery.index(after: nextAmp) : rawQuery.endIndex
            }
            let prefix = absolute[..<qIndex]
            let fragment = hashIndex.map { absolute[$0...] } ?? ""
            guard !pairs.isEmpty else { return String(prefix) + String(fragment) }
            pairs.sort { $0.name != $1.name ? $0.name < $1.name : $0.value < $1.value }
            var output = String()
            output.reserveCapacity(absolute.utf8.count)
            output.append(contentsOf: prefix)
            output.append("?")
            for (idx, pair) in pairs.enumerated() {
                if idx > 0 { output.append("&") }
                output.append(contentsOf: pair.raw)
            }
            output.append(contentsOf: fragment)
            return output
        }
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
            let items = components.queryItems
        else { return absolute }
        let filtered = items.filter { !volatileCacheQueryParamNames.contains($0.name) }.sorted {
            $0.name != $1.name ? $0.name < $1.name : ($0.value ?? "") < ($1.value ?? "")
        }
        components.queryItems = filtered.isEmpty ? nil : filtered
        return components.url?.absoluteString ?? absolute
    }
    private static func updateSHA256(_ hasher: inout SHA256, with string: String) {
        if string.utf8.withContiguousStorageIfAvailable({ buf in
            hasher.update(bufferPointer: UnsafeRawBufferPointer(buf))
        }) == nil {
            var copy = string
            copy.makeContiguousUTF8()
            if copy.utf8.withContiguousStorageIfAvailable({ buf in
                hasher.update(bufferPointer: UnsafeRawBufferPointer(buf))
            }) == nil {
                hasher.update(data: Data(string.utf8))
            }
        }
    }
    static func readRequestCoalescingKey(for request: URLRequest) -> String? {
        guard let url = request.url else { return nil }
        if let method = request.httpMethod, method != "GET", method.caseInsensitiveCompare("GET") != .orderedSame {
            return nil
        }
        var hasher = SHA256()
        updateSHA256(&hasher, with: canonicalCacheURLString(for: url))
        updateSHA256(&hasher, with: "\ncache=\(request.cachePolicy.rawValue)\n")
        if let rawHeaders = request.allHTTPHeaderFields, !rawHeaders.isEmpty {
            var sortedHeaders = [(String, String)]()
            sortedHeaders.reserveCapacity(rawHeaders.count)
            for (k, v) in rawHeaders {
                let lowercased = k.lowercased()
                if ephemeralCoalescingHeaderNames.contains(lowercased) { continue }
                sortedHeaders.append((lowercased, v))
            }
            if sortedHeaders.count > 1 { sortedHeaders.sort { $0.0 < $1.0 } }
            var newline: UInt8 = 0x0A
            var equals: UInt8 = 0x3D
            for index in sortedHeaders.indices {
                if index > 0 {
                    withUnsafeBytes(of: &newline) { hasher.update(bufferPointer: $0) }
                }
                updateSHA256(&hasher, with: sortedHeaders[index].0)
                withUnsafeBytes(of: &equals) { hasher.update(bufferPointer: $0) }
                updateSHA256(&hasher, with: sortedHeaders[index].1)
            }
        }
        return BiliFastHexEncoder.lowercaseHex(hasher.finalize())
    }
    static func responseCacheKey(for request: URLRequest) -> String? {
        guard let url = request.url else { return nil }
        let canonical = canonicalCacheURLString(for: url)
        let ua = request.value(forHTTPHeaderField: "User-Agent") ?? ""
        let ref = request.value(forHTTPHeaderField: "Referer") ?? ""
        let cookie = request.value(forHTTPHeaderField: "Cookie") ?? ""
        let (mid, hasSession, buvid) = extractCacheKeyCookies(from: cookie)
        var result = String()
        result.reserveCapacity(canonical.utf8.count + ua.utf8.count + ref.utf8.count + mid.utf8.count + buvid.utf8.count + 40)
        result.append(canonical)
        result.append("\nua:")
        result.append(ua)
        result.append("\nref:")
        result.append(ref)
        result.append("\ncookie:")
        result.append(hasSession ? "auth" : "anon")
        result.append("|mid:")
        result.append(mid)
        result.append("|buvid:")
        result.append(buvid)
        return result
    }
}

nonisolated final class BiliNetworkMetricsRecorder: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let logger = Logger(subsystem: "cc.bili", category: "NetworkMetrics")
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        let transaction = metrics.transactionMetrics.last
        if let request = task.originalRequest,
            let endpoint = BiliAPIReadEndpointDiagnostics.endpoint(for: request) {
            let ms = { (s: Date?, e: Date?) -> Int in
                guard let s, let e else { return -1 }
                return max(0, Int((e.timeIntervalSince(s) * 1000).rounded()))
            }
            BiliAPIReadEndpointDiagnostics.recordMetrics(endpoint: endpoint,
                totalMS: max(0, Int((metrics.taskInterval.duration * 1000).rounded())),
                queueMS: ms(metrics.taskInterval.start, transaction?.fetchStartDate),
                dnsMS: ms(transaction?.domainLookupStartDate, transaction?.domainLookupEndDate),
                connectMS: ms(transaction?.connectStartDate, transaction?.connectEndDate),
                tlsMS: ms(transaction?.secureConnectionStartDate, transaction?.secureConnectionEndDate),
                ttfbMS: ms(transaction?.requestStartDate, transaction?.responseStartDate),
                httpStatus: ((transaction?.response ?? task.response) as? HTTPURLResponse)?.statusCode ?? 0,
                urlErrorCode: (task.error as? URLError)?.code.rawValue ?? 0,
                hasTransaction: transaction != nil, completionGeneration: NetworkPathSnapshot.shared.networkGeneration)
        }
        guard let tx = transaction, let url = tx.request.url else { return }
        let resolvedMetricsID = Self.metricsID(for: url)
        #if !DEBUG
            guard let metricsID = resolvedMetricsID else { return }
        #endif
        let ms = { (s: Date?, e: Date?) -> Int in
            guard let s, let e else { return 0 }
            return max(0, Int((e.timeIntervalSince(s) * 1000).rounded()))
        }
        let message =
            "host=\(url.host ?? "-") path=\(Self.metricsPath(for: url)) proto=\(tx.networkProtocolName ?? "-") \(tx.isReusedConnection ? "reuse" : "new") total=\(Int((max(0, metrics.taskInterval.duration) * 1000).rounded()))ms dns=\(ms(tx.domainLookupStartDate, tx.domainLookupEndDate))ms conn=\(ms(tx.connectStartDate, tx.connectEndDate))ms tls=\(ms(tx.secureConnectionStartDate, tx.secureConnectionEndDate))ms ttfb=\(ms(tx.requestStartDate, tx.responseStartDate))ms"
        logger.info("\(message, privacy: .public)")
        #if DEBUG
            guard let metricsID = resolvedMetricsID else { return }
        #endif
        Task { @MainActor in
            PlayerPerformanceStore.shared.record(.network, metricsID: metricsID, title: nil, message: message)
        }
    }
    private static func metricsPath(for url: URL) -> String {
        guard url.host?.contains("bilibili.com") == true else { return url.path.isEmpty ? "/" : url.path }
        switch url.path {
        case "/x/player/playurl", "/x/player/wbi/playurl": return "playurl"
        case "/x/web-interface/view": return "detail"
        case "/x/web-interface/archive/related": return "related"
        case "/x/v2/reply/main": return "comments"
        default: return url.path.contains("/video/") ? "webpage" : (url.path.isEmpty ? "/" : url.path)
        }
    }
    static func metricsID(for url: URL) -> String? {
        if let query = url.query, let bvid = extractQueryBVID(from: query) {
            return bvid
        }
        let path = url.path
        var searchStart = path.startIndex
        while let bvRange = path.range(of: "BV", range: searchStart..<path.endIndex) {
            var end = bvRange.upperBound
            while end < path.endIndex {
                let scalar = path[end]
                guard scalar.isASCII, scalar.isLetter || scalar.isNumber else { break }
                end = path.index(after: end)
            }
            if end > bvRange.upperBound {
                return String(path[bvRange.lowerBound..<end])
            }
            searchStart = bvRange.upperBound
        }
        return nil
    }
    private static func extractQueryBVID(from query: String) -> String? {
        guard query.contains("bvid=") else { return nil }
        for pair in query.split(separator: "&", omittingEmptySubsequences: true) {
            if pair.hasPrefix("bvid=") {
                let raw = pair.dropFirst(5)
                guard !raw.isEmpty else { return nil }
                return raw.removingPercentEncoding ?? String(raw)
            }
        }
        return nil
    }
}

nonisolated struct EmptyPayload: Decodable, Sendable {}
