import Combine
import Darwin
import Foundation

nonisolated enum PlaybackCDNProbeDepth: String, Codable, Equatable, Sendable {
    case latencyOnly, adaptiveThroughput, fullThroughput
}

nonisolated enum PlaybackCDNProbeScope: String, CaseIterable, Identifiable, Sendable {
    case domestic, all
    var id: String { rawValue }
    var title: String { self == .domestic ? "仅测国内主流" : "全部线路" }
    var candidates: [PlaybackCDNPreference] {
        self == .domestic ? PlaybackCDNPreference.domesticProbeCandidates : PlaybackCDNPreference.manualProbeCandidates
    }
}

nonisolated enum PlaybackCDNProbeMode: String, Codable, Equatable, Sendable {
    case realPlaybackURL, bareHostFallback
    var title: String { self == .realPlaybackURL ? "真实播放 URL" : "Host 裸探测" }
}

nonisolated enum PlaybackCDNProbeFailureKind: String, Codable, Equatable, Sendable {
    case none
    case transportHostFailure
    case httpServerOrTimeout
    case httpObjectOrPolicy
    case cancelled
    case offlineOrLocal
    case unknown
}

nonisolated struct PlaybackCDNProbeResult: Identifiable, Codable, Equatable, Sendable {
    static let throttledThroughputThresholdKBps: Double = 512
    let preference: PlaybackCDNPreference
    let elapsedMilliseconds: Int?
    let didSucceed: Bool
    let errorDescription: String?
    let addressFamily: PlaybackNetworkAddressFamily?
    let probeMode: PlaybackCDNProbeMode
    let httpStatusCode: Int?
    let hostWasRewritten, isWeakReference, isCandidateCompatible: Bool
    let probedHost, probePathDescription: String?
    let measuredBytes: Int?
    let downloadKilobytesPerSecond: Double?
    let failureKind: PlaybackCDNProbeFailureKind?
    // Persist only on carried evidence; a fresh sample inherits its own snapshot time.
    var verifiedAt: Date? = nil
    private enum CodingKeys: String, CodingKey {
        case preference, elapsedMilliseconds, didSucceed, errorDescription, addressFamily, probeMode, httpStatusCode
        case hostWasRewritten, isWeakReference, isCandidateCompatible, probedHost, probePathDescription, measuredBytes
        case downloadKilobytesPerSecond, failureKind, verifiedAt
    }
    init(preference: PlaybackCDNPreference, elapsedMilliseconds: Int?, didSucceed: Bool, errorDescription: String?,
        addressFamily: PlaybackNetworkAddressFamily? = nil, probeMode: PlaybackCDNProbeMode = .bareHostFallback,
        httpStatusCode: Int? = nil, hostWasRewritten: Bool = false, isWeakReference: Bool = false,
        isCandidateCompatible: Bool = true, probedHost: String? = nil, probePathDescription: String? = nil,
        measuredBytes: Int? = nil, downloadKilobytesPerSecond: Double? = nil,
        failureKind: PlaybackCDNProbeFailureKind? = nil) {
        self.preference = preference
        self.elapsedMilliseconds = elapsedMilliseconds
        self.didSucceed = didSucceed
        self.errorDescription = errorDescription
        self.addressFamily = addressFamily
        self.probeMode = probeMode
        self.httpStatusCode = httpStatusCode
        self.hostWasRewritten = hostWasRewritten
        self.isWeakReference = isWeakReference
        self.isCandidateCompatible = isCandidateCompatible
        self.probedHost = probedHost
        self.probePathDescription = probePathDescription
        self.measuredBytes = measuredBytes
        self.downloadKilobytesPerSecond = downloadKilobytesPerSecond
        self.failureKind = failureKind
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        preference = try c.req(.preference)
        elapsedMilliseconds = try c.opt(.elapsedMilliseconds)
        didSucceed = try c.req(.didSucceed)
        errorDescription = try c.opt(.errorDescription)
        addressFamily = try c.opt(.addressFamily)
        probeMode = try c.opt(.probeMode) ?? .bareHostFallback
        httpStatusCode = try c.opt(.httpStatusCode)
        hostWasRewritten = try c.opt(.hostWasRewritten) ?? false
        isWeakReference = try c.opt(.isWeakReference) ?? false
        isCandidateCompatible = try c.opt(.isCandidateCompatible) ?? true
        probedHost = try c.opt(.probedHost)
        probePathDescription = try c.opt(.probePathDescription)
        measuredBytes = try c.opt(.measuredBytes)
        downloadKilobytesPerSecond = try c.opt(.downloadKilobytesPerSecond)
        failureKind = try c.opt(.failureKind)
        verifiedAt = try c.opt(.verifiedAt)
    }
    var id: PlaybackCDNPreference { preference }
    nonisolated var isHostLevelTransportFailure: Bool {
        guard !didSucceed, isCandidateCompatible, probeMode == .realPlaybackURL, !isWeakReference else { return false }
        // Only definitive TLS / certificate / TCP connect failures on the actual probed destination
        // may suppress a host. Timeouts, connection drops, HTTP 408/5xx, ambiguous DNS, cancellations,
        // offline states, weak/bare probes, and object-level HTTP statuses must NEVER poison hosts.
        return failureKind == .transportHostFailure
    }
    var isActionableForPlaybackRecommendation: Bool { didSucceed && !isWeakReference && elapsedMilliseconds != nil }
    var isThrottledThroughput: Bool {
        downloadKilobytesPerSecond.map { $0 < Self.throttledThroughputThresholdKBps } ?? false
    }
    var formattedThroughput: String? {
        guard let kbps = downloadKilobytesPerSecond, kbps > 0 else { return nil }
        return kbps >= 1024 ? String(format: "%.1f MB/s", kbps / 1024.0) : "\(Int(kbps.rounded())) KB/s"
    }
    var formattedMetricsSummary: String {
        if didSucceed {
            switch (elapsedMilliseconds, formattedThroughput) {
            case (let elapsed?, let throughput?): return "\(elapsed) ms · \(throughput)"
            case (let elapsed?, nil): return "\(elapsed) ms"
            case (nil, let throughput?): return throughput
            case (nil, nil): return "可用"
            }
        }
        if !isCandidateCompatible { return preference.requiresIntactSignedHost ? "未下发签名" : "不可改写" }
        return elapsedMilliseconds.map { "失败 · \($0) ms" } ?? "失败"
    }
    var failureReason: String? { didSucceed ? nil : (errorDescription?.emptyToNil ?? "连接失败") }
    var userFacingStatus: String {
        if didSucceed {
            return probeMode == .realPlaybackURL ? (downloadKilobytesPerSecond != nil ? "真实流吞吐测速成功" : "真实播放 URL 探测成功")
                : "Host 可达（弱参考）"
        }
        if !isCandidateCompatible {
            return errorDescription
                ?? (preference.requiresIntactSignedHost ? "当前视频未下发 Akamai 签名地址" : "当前视频未下发该 CDN 地址")
        }
        if probeMode == .bareHostFallback, let httpStatusCode, httpStatusCode == 403 || httpStatusCode == 959 {
            return "CDN 拒绝裸探测（弱参考）"
        }
        return failureReason ?? "连接失败"
    }
    var httpStatusTitle: String? { httpStatusCode.map { "HTTP \($0)" } }
}

nonisolated struct PlaybackCDNProbeSnapshot: Codable, Equatable, Sendable {
    static let defaultFreshnessInterval: TimeInterval = 24 * 60 * 60
    private static let minimumSwitchAdvantageMilliseconds = 80
    private static let minimumSwitchAdvantageRatio = 0.25
    let probedAt: Date
    let recommendedPreference: PlaybackCDNPreference?
    let results: [PlaybackCDNProbeResult]
    var actionableResults: [PlaybackCDNProbeResult] { results.filter(\.isActionableForPlaybackRecommendation) }
    func freshActionableResults(at now: Date) -> [PlaybackCDNProbeResult] {
        actionableResults.filter {
            let age = now.timeIntervalSince($0.verifiedAt ?? probedAt)
            return age >= -120 && age < Self.defaultFreshnessInterval
        }
    }
    var isWeakReferenceOnly: Bool { !results.isEmpty && results.allSatisfy(\.isWeakReference) }
    func result(for preference: PlaybackCDNPreference) -> PlaybackCDNProbeResult? {
        results.first { $0.preference == preference }
    }
    func isExpired(now: Date = Date(), freshnessInterval: TimeInterval = Self.defaultFreshnessInterval) -> Bool {
        now.timeIntervalSince(probedAt) >= freshnessInterval
    }
    func stabilizedRecommendation(previous: PlaybackCDNProbeSnapshot?, keepsCurrentRecommendation: Bool = true)
        -> PlaybackCDNProbeSnapshot {
        guard let previous else { return self }
        let freshPrevious = previous.freshActionableResults(at: probedAt)
        guard let currentPreference = previous.recommendedPreference ?? freshPrevious.first?.preference,
            freshPrevious.contains(where: { $0.preference == currentPreference })
        else { return self }
        if !keepsCurrentRecommendation {
            return actionableResults.isEmpty ? preservingActionableResults(from: previous) : self
        }
        if actionableResults.isEmpty { return preservingActionableResults(from: previous) }
        guard let challengerPreference = recommendedPreference,
            let challengerResult = result(for: challengerPreference),
            challengerResult.isActionableForPlaybackRecommendation,
            let challengerElapsed = challengerResult.elapsedMilliseconds
        else { return preservingActionableResults(from: previous) }
        guard challengerPreference != currentPreference else { return self }
        guard let currentResult = result(for: currentPreference) else {
            return preservingActionableResults(from: previous)
        }
        guard currentResult.isActionableForPlaybackRecommendation,
            let currentElapsed = currentResult.elapsedMilliseconds
        else { return !currentResult.isCandidateCompatible ? preservingActionableResults(from: previous) : self }
        if currentResult.isThrottledThroughput, !challengerResult.isThrottledThroughput,
            (challengerResult.downloadKilobytesPerSecond ?? 0) >= 1_536 { return self }
        let requiredAdvantage = max(Self.minimumSwitchAdvantageMilliseconds,
            Int((Double(currentElapsed) * Self.minimumSwitchAdvantageRatio).rounded(.up)))
        guard currentElapsed - challengerElapsed >= requiredAdvantage else {
            return PlaybackCDNProbeSnapshot(
                probedAt: probedAt, recommendedPreference: currentPreference, results: results)
        }
        return self
    }
    private func preservingActionableResults(from previous: PlaybackCDNProbeSnapshot) -> PlaybackCDNProbeSnapshot {
        let freshPrevious = previous.freshActionableResults(at: probedAt)
        var mergedResults = results
        for var previousResult in freshPrevious {
            previousResult.verifiedAt = previousResult.verifiedAt ?? previous.probedAt
            if let index = mergedResults.firstIndex(where: { $0.preference == previousResult.preference }) {
                if !mergedResults[index].isActionableForPlaybackRecommendation,
                   !mergedResults[index].isHostLevelTransportFailure
                {
                    mergedResults[index] = previousResult
                }
            } else { mergedResults.append(previousResult) }
        }
        let survivingActionable = mergedResults.filter(\.isActionableForPlaybackRecommendation)
        let recommended = previous.recommendedPreference.flatMap { pref in
            survivingActionable.contains(where: { $0.preference == pref }) ? pref : nil
        } ?? survivingActionable.first?.preference
        return PlaybackCDNProbeSnapshot(probedAt: probedAt, recommendedPreference: recommended, results: mergedResults)
    }
}

nonisolated struct ActiveProbeHint: Equatable, Sendable {
    let capturedContextKey: String
    let networkGeneration: UInt64
    let accountScope: String
    let settingsConfigToken: String
    let monotonicCompletionID: UInt64
    let probedAt: Date
    let preference: PlaybackCDNPreference
    let isVerifiedRealURL: Bool

    func matches(
        contextKey: String,
        networkGeneration: UInt64,
        accountScope: String,
        settingsConfigToken: String
    ) -> Bool {
        capturedContextKey == contextKey
            && self.networkGeneration == networkGeneration
            && self.accountScope == accountScope
            && self.settingsConfigToken == settingsConfigToken
    }

    func isFresh(at now: Date, freshnessInterval: TimeInterval) -> Bool {
        let age = now.timeIntervalSince(probedAt)
        return age >= -120 && age < freshnessInterval
    }

    func declaredAutoHostHint(
        now: Date = Date(),
        freshnessInterval: TimeInterval
    ) -> MPVDeclaredAutoHostHint {
        let age = max(0, now.timeIntervalSince(probedAt))
        guard isVerifiedRealURL, preference.isManualHost else {
            return MPVDeclaredAutoHostHint(
                preference: nil, isFresh: false, ageSeconds: age, isVerifiedRealURL: false)
        }
        guard isFresh(at: now, freshnessInterval: freshnessInterval) else {
            return MPVDeclaredAutoHostHint(
                preference: nil, isFresh: false, ageSeconds: age, isVerifiedRealURL: true)
        }
        return MPVDeclaredAutoHostHint(
            preference: preference, isFresh: true, ageSeconds: age, isVerifiedRealURL: true)
    }
}

nonisolated struct PlaybackCDNProbeAttemptToken: Equatable, Sendable {
    let context: PlaybackCDNProbeContext
    let capturedContextKey: String
    let networkGeneration: UInt64
    let accountScope: String
    let settingsConfigToken: String
    let monotonicIssueID: UInt64
}

/// The one live-only CDN recommendation owner. Persisted display snapshots never
/// enter this state. Both platform adapters supply credential/settings/network context.
nonisolated struct SharedPlaybackCDNLiveProbeOwner: Sendable {
    struct Context: Equatable, Sendable {
        let scope: PlaybackCDNRouteHealthScope
        let accountScope, settingsConfigToken: String
        let usesAutomaticCDN: Bool
        var contextKey: String { scope.persistentKey }
    }
    struct Evidence: Equatable, Sendable {
        let hint: MPVDeclaredAutoHostHint
        let failedHosts: Set<String>
        static let empty = Self(hint: .none, failedHosts: [])
    }
    struct Commit: Sendable { let snapshot: PlaybackCDNProbeSnapshot? }

    private var boundContext: Context?
    private(set) var activeHint: ActiveProbeHint?
    private(set) var snapshot: PlaybackCDNProbeSnapshot?
    private var epoch = PlaybackCDNProbeEpochGate()
    private var nextIssueID: UInt64 = 0
    private var highestCommittedID: UInt64 = 0
    private var nextCompletionID: UInt64 = 0

    mutating func invalidate() {
        epoch.noteNetworkContextChange()
        activeHint = nil
        snapshot = nil
        boundContext = nil
    }
    mutating func synchronize(_ context: Context) {
        guard boundContext != context else { return }
        invalidate()
        boundContext = context
    }
    mutating func begin(_ context: Context) -> PlaybackCDNProbeAttemptToken {
        synchronize(context)
        nextIssueID &+= 1
        return .init(context: epoch.makeContext(contextKey: context.contextKey,
            networkGeneration: context.scope.networkGeneration),
            capturedContextKey: context.contextKey, networkGeneration: context.scope.networkGeneration,
            accountScope: context.accountScope, settingsConfigToken: context.settingsConfigToken,
            monotonicIssueID: nextIssueID)
    }
    mutating func isCurrent(_ token: PlaybackCDNProbeAttemptToken, context: Context) -> Bool {
        synchronize(context)
        return epoch.accepts(token.context, currentContextKey: context.contextKey,
            currentNetworkGeneration: context.scope.networkGeneration)
            && token.capturedContextKey == context.contextKey
            && token.networkGeneration == context.scope.networkGeneration
            && token.accountScope == context.accountScope
            && token.settingsConfigToken == context.settingsConfigToken
            && token.monotonicIssueID > highestCommittedID
    }
    mutating func commit(_ incoming: PlaybackCDNProbeSnapshot?, token: PlaybackCDNProbeAttemptToken,
                         context: Context) -> Commit? {
        guard isCurrent(token, context: context) else { return nil }
        highestCommittedID = token.monotonicIssueID
        let stabilized = context.usesAutomaticCDN
            ? incoming?.stabilizedRecommendation(previous: snapshot) : incoming
        snapshot = stabilized
        if let stabilized {
            nextCompletionID &+= 1
            let verified = stabilized.actionableResults.filter {
                $0.probeMode == .realPlaybackURL && $0.preference.isManualHost
                    && $0.isCandidateCompatible && !$0.hostWasRewritten
                    && $0.preference.matchesHost($0.probedHost)
            }
            let winner = stabilized.recommendedPreference.flatMap { pref in
                verified.first(where: { $0.preference == pref })
            } ?? verified.first
            if let result = winner {
                activeHint = .init(capturedContextKey: context.contextKey,
                    networkGeneration: context.scope.networkGeneration, accountScope: context.accountScope,
                    settingsConfigToken: context.settingsConfigToken, monotonicCompletionID: nextCompletionID,
                    probedAt: result.verifiedAt ?? stabilized.probedAt,
                    preference: result.preference, isVerifiedRealURL: true)
            } else if stabilized.results.contains(where: { $0.probeMode == .realPlaybackURL }) {
                activeHint = nil
            }
        } else { activeHint = nil }
        return Commit(snapshot: stabilized)
    }
    mutating func verifiedHint(context: Context, now: Date, freshnessInterval: TimeInterval) -> ActiveProbeHint? {
        synchronize(context)
        guard let hint = activeHint, hint.isVerifiedRealURL,
            hint.isFresh(at: now, freshnessInterval: freshnessInterval) else { return nil }
        return hint
    }
    mutating func automaticHint(context: Context, now: Date, freshnessInterval: TimeInterval) -> MPVDeclaredAutoHostHint {
        synchronize(context)
        guard let hint = activeHint else { return .none }
        let resolved = hint.declaredAutoHostHint(now: now, freshnessInterval: freshnessInterval)
        guard resolved.isFresh, resolved.isVerifiedRealURL, let pref = resolved.preference else { return resolved }
        if let host = pref.host,
           PlaybackCDNRouteHealthStore.shared.hasDegradedServingEvidence(host: host, scope: context.scope, now: now) {
            return .init(preference:nil,isFresh:true,ageSeconds:resolved.ageSeconds,isVerifiedRealURL:true)
        }
        return resolved
    }
    mutating func failedHosts(context: Context, now: Date, freshnessInterval: TimeInterval) -> Set<String> {
        synchronize(context)
        guard let snapshot, !snapshot.isExpired(now: now, freshnessInterval: freshnessInterval) else { return [] }
        var hosts = Set<String>()
        for result in snapshot.results where result.isHostLevelTransportFailure {
            if let probed = result.probedHost?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !probed.isEmpty {
                hosts.insert(probed)
            }
            if !result.hostWasRewritten, let host = result.preference.host?.lowercased(), !host.isEmpty {
                hosts.insert(host)
            }
        }
        return hosts
    }
    mutating func healthyRealUPOSHosts(context: Context, now: Date, freshnessInterval: TimeInterval) -> [String] {
        synchronize(context)
        guard let snapshot, !snapshot.isExpired(now: now, freshnessInterval: freshnessInterval) else { return [] }
        let failed = failedHosts(context: context, now: now, freshnessInterval: freshnessInterval)
        var bestLatency: [String:Int] = [:]
        for result in snapshot.results where result.probeMode == .realPlaybackURL
            && result.didSucceed && !result.isWeakReference && result.isCandidateCompatible {
            let age = now.timeIntervalSince(result.verifiedAt ?? snapshot.probedAt)
            guard age >= -120, age < freshnessInterval,
                  let host = result.probedHost?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().emptyToNil
                    ?? result.preference.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().emptyToNil,
                  MPVDeclaredAutoRoutePlan.isEligibleUPOSMirrorHost(host), !failed.contains(host),
                  !PlaybackCDNRouteHealthStore.shared.hasDegradedServingEvidence(host:host,scope:context.scope,now:now)
            else { continue }
            let latency = result.elapsedMilliseconds ?? Int.max
            if let existing = bestLatency[host], existing <= latency { continue }
            bestLatency[host] = latency
        }
        return bestLatency.sorted { $0.value != $1.value ? $0.value < $1.value : $0.key < $1.key }.map(\.key)
    }
    mutating func healthyUPOSRescueHosts(context: Context, now: Date, freshnessInterval: TimeInterval) -> [String] {
        let failed = failedHosts(context:context, now:now, freshnessInterval:freshnessInterval)
        var ordered = healthyRealUPOSHosts(context:context,now:now,freshnessInterval:freshnessInterval)
        var seen = Set(ordered)
        for host in PlaybackCDNRouteHealthStore.shared.trustedHealthyUPOSHosts(scope:context.scope,now:now)
        where !failed.contains(host) && seen.insert(host).inserted { ordered.append(host) }
        return ordered
    }
    mutating func evidence(context: Context, now: Date, freshnessInterval: TimeInterval) -> Evidence {
        let hint = automaticHint(context:context,now:now,freshnessInterval:freshnessInterval)
        return Evidence(hint:hint, failedHosts:failedHosts(context:context,now:now,freshnessInterval:freshnessInterval))
    }
}

/// Candidate extraction is shared by both adapters; only the declared URLs of
/// the active variant may be probed under a still-valid playback owner.
nonisolated enum SharedCDNPlaybackProbeCandidates {
    static func urls(for variant: PlayVariant?) -> [URL] {
        guard let variant else { return [] }
        var urls = [variant.videoURL, variant.audioURL].compactMap { $0 }
        for stream in [variant.videoStream, variant.audioStream].compactMap({ $0 }) {
            if let base = URL(string: stream.baseURL) { urls.append(base) }
            urls += stream.backupPlayURLs
        }
        var seen = Set<String>()
        return urls.filter { seen.insert($0.absoluteString).inserted }
    }
}

#if !os(macOS)
nonisolated struct PlaybackProbeLease: Sendable {
    let scope: PlaybackSourceContextScope
    let expiration: Date

    init?(scope: PlaybackSourceContextScope?, data: PlayURLData, now: Date = Date()) {
        guard let scope, scope.probeConfiguration != nil,
              PlayURLMediaExpiration.usesMediaURLExpiration(for: data) else { return nil }
        self.scope = scope
        expiration = PlayURLMediaExpiration.expirationDate(for: data, storedAt: now, fallbackTTL: 300)
        guard PlayURLMediaExpiration.isReusable(expirationDate: expiration, now: now) else { return nil }
    }

    func accepts(_ current: PlaybackSourceContextScope, now: Date = Date()) -> Bool {
        scope == current && PlayURLMediaExpiration.isReusable(expirationDate: expiration, now: now)
    }
}

@MainActor final class PlaybackCDNProbeCoordinator {
    static let shared = PlaybackCDNProbeCoordinator()
    private var refreshTask: Task<PlaybackCDNProbeSnapshot?, Never>?
    private var refreshToken: UUID?
    private var refreshUsesPlaybackURLs = false
    private var lastPressureRefreshAt: Date?
    // Keep only a weak source and its authorization, never a global list of signed URLs.
    private weak var source: VideoDetailViewModel?
    private var lease: PlaybackProbeLease?
    private var sourceObservers = Set<AnyCancellable>()
    static func canRefreshForPressure(last: Date?, now: Date) -> Bool {
        SharedPlaybackRefreshPolicy.isPressureCooldownElapsed(last: last, now: now)
    }
    private let failedProbeRetryInterval: TimeInterval = 15 * 60
    private init() {}
    func bindPlaybackSource(_ owner: VideoDetailViewModel) {
        invalidatePlaybackSource()
        let store = owner.libraryStore
        guard store.playbackCDNPreference == .automatic, let data = owner.currentPlayURLData,
              let lease = PlaybackProbeLease(scope: owner.currentPlayURLContextScope, data: data),
              lease.accepts(owner.currentPlaybackSourceContextScope()) else { return }
        self.lease = lease
        source = owner
        store.updatePlaybackCDNProbeAccountScope(owner.playbackAccountScope)
        func observe<P: Publisher>(_ changes: P, invalidatesActiveHint: Bool = false) where P.Failure == Never {
            changes.dropFirst().sink { [weak self, weak store] _ in
                if invalidatesActiveHint { store?.invalidateActiveProbeHint() }
                self?.invalidatePlaybackSource()
            }
            .store(in: &sourceObservers)
        }
        observe(owner.sessionStore.$playbackCredentialVersion, invalidatesActiveHint: true)
        observe(owner.sessionStore.$playbackAccountCredentialVersion, invalidatesActiveHint: true)
        observe(owner.sessionStore.$accountConfigurationVersion, invalidatesActiveHint: true)
        observe(store.$guestModeEnabled, invalidatesActiveHint: true)
        observe(store.$playbackCDNPreference, invalidatesActiveHint: true)
        observe(store.$playbackNetworkAddressFamilyPreference, invalidatesActiveHint: true)
        observe(store.$playbackStreamSourcePreference, invalidatesActiveHint: true)
        observe(store.$videoCodecPreference, invalidatesActiveHint: true)
        observe(store.$forceHardwareDecodeEnabled, invalidatesActiveHint: true)
        NotificationCenter.default.publisher(for: .biliPlaybackNetworkClassDidChange)
            .sink { [weak self, weak store] _ in
                store?.handlePlaybackNetworkTransition()
                self?.invalidatePlaybackSource()
            }
            .store(in: &sourceObservers)
    }

    private func invalidatePlaybackSource() {
        sourceObservers.removeAll()
        source = nil
        lease = nil
        if refreshUsesPlaybackURLs { cancelRefresh() }
    }

    private func cancelRefresh() {
        refreshTask?.cancel()
        refreshTask = nil
        refreshToken = nil
        refreshUsesPlaybackURLs = false
    }

    private func resolvedPlaybackURLs(_ store: LibraryStore, owner: VideoDetailViewModel? = nil) -> [URL] {
        if let owner, source !== owner { return [] }
        guard let source, source.libraryStore === store,
              !source.isPlaybackInvalidatedForNavigation, !source.isPlaybackTerminatedForNavigation,
              let lease, lease.scope == source.currentPlayURLContextScope,
              lease.accepts(source.currentPlaybackSourceContextScope()),
              let data = source.currentPlayURLData else {
            invalidatePlaybackSource()
            return []
        }
        let declared = data.playbackMediaURLStrings
        return VideoDetailViewModel.playbackProbeURLs(for: source.selectedPlayVariant).filter {
            declared.contains($0.absoluteString) && ["http", "https"].contains($0.scheme?.lowercased() ?? "")
                && $0.host != nil
        }
    }

    func refreshIfNeeded(libraryStore: LibraryStore) {
        guard refreshTask == nil, shouldRefresh(libraryStore: libraryStore) else { return }
        let effectiveURLs = resolvedPlaybackURLs(libraryStore)
        PlayerMetricsLog.signpostEvent(
            "PlaybackCDNRefresh",
            message: "trigger=adaptive mode=\(effectiveURLs.isEmpty ? "host" : "realURL") urls=\(effectiveURLs.count) preference=\(libraryStore.playbackCDNPreference.rawValue)")
        startRefresh(libraryStore: libraryStore, playbackURLs: effectiveURLs)
    }
    func refreshAfterNetworkTransition(libraryStore: LibraryStore) {
        invalidatePlaybackSource()
        cancelRefresh()
        libraryStore.handlePlaybackNetworkTransition()
        lastPressureRefreshAt = nil
        guard shouldRefresh(libraryStore: libraryStore) else { return }
        PlayerMetricsLog.signpostEvent("PlaybackCDNRefresh", message: "trigger=networkTransition mode=host")
        startRefresh(libraryStore: libraryStore)
    }
    func refreshOnAppActivationIfNeeded(libraryStore: LibraryStore) {
        guard libraryStore.playbackCDNProbeRefreshPolicy == .appLaunch else {
            refreshIfNeeded(libraryStore: libraryStore)
            return
        }
        refreshNow(libraryStore: libraryStore, trigger: "appActivation")
    }
    func refreshNow(libraryStore: LibraryStore, trigger: String = "manual") {
        guard refreshTask == nil, libraryStore.playbackCDNPreference == .automatic else { return }
        let effectiveURLs = resolvedPlaybackURLs(libraryStore)
        PlayerMetricsLog.signpostEvent("PlaybackCDNRefresh",
            message: "trigger=\(trigger) mode=\(effectiveURLs.isEmpty ? "host" : "realURL") urls=\(effectiveURLs.count) preference=\(libraryStore.playbackCDNPreference.rawValue)")
        startRefresh(libraryStore: libraryStore, playbackURLs: effectiveURLs, isManual: trigger == "manual")
    }
    func refreshForPlaybackPressure(libraryStore: LibraryStore, owner: VideoDetailViewModel? = nil) {
        let now = Date()
        guard SharedPlaybackRefreshPolicy.canStartCDNPressureProbe(
            usesAutomaticCDN: libraryStore.playbackCDNPreference == .automatic,
            isNetworkUnavailable: NetworkPathSnapshot.shared.networkUnavailable == true,
            last: lastPressureRefreshAt, now: now) else { return }
        let effectiveURLs = resolvedPlaybackURLs(libraryStore, owner: owner)
        guard SharedPlaybackRefreshPolicy.canStartCDNProbe(isRunning: refreshTask != nil,
            runningUsesPlaybackURLs: refreshUsesPlaybackURLs, hasPlaybackURLs: !effectiveURLs.isEmpty) else { return }
        if refreshTask != nil { cancelRefresh() }
        lastPressureRefreshAt = now
        PlayerMetricsLog.signpostEvent(
            "PlaybackCDNRefresh",
            message: "trigger=pressure mode=\(effectiveURLs.isEmpty ? "host" : "realURL") urls=\(effectiveURLs.count) preference=\(libraryStore.playbackCDNPreference.rawValue)")
        startRefresh(libraryStore: libraryStore, playbackURLs: effectiveURLs)
    }
    func refreshAfterSuccessfulPlaybackIfNeeded(libraryStore: LibraryStore, owner: VideoDetailViewModel) {
        guard libraryStore.playbackCDNPreference == .automatic else { return }
        let playbackURLs = resolvedPlaybackURLs(libraryStore, owner: owner)
        guard !playbackURLs.isEmpty else { return }
        let now = Date()
        let liveHint = libraryStore.activePlaybackCDNProbeHint(now: now)
        let hasVerified = liveHint != nil
        let isHintDegraded = liveHint != nil && libraryStore.automaticPlaybackCDNHostHint(now: now).preference == nil
        guard SharedPlaybackRefreshPolicy.canProbeAfterFirstFrame(
            usesAutomaticCDN: true, hasPlaybackURLs: true, hasVerifiedHint: hasVerified,
            isHintDegraded: isHintDegraded, isRefreshDue: shouldRefresh(libraryStore: libraryStore)),
            SharedPlaybackRefreshPolicy.canStartCDNProbe(isRunning: refreshTask != nil,
                runningUsesPlaybackURLs: refreshUsesPlaybackURLs, hasPlaybackURLs: true) else { return }
        if refreshTask != nil { cancelRefresh() }
        PlayerMetricsLog.signpostEvent(
            "PlaybackCDNRefresh", message: "trigger=postFirstFrame mode=realURL urls=\(playbackURLs.count)")
        startRefresh(libraryStore: libraryStore, playbackURLs: playbackURLs)
    }
    private func shouldRefresh(libraryStore: LibraryStore) -> Bool {
        guard libraryStore.playbackCDNPreference == .automatic else { return false }
        guard let snapshot = libraryStore.playbackCDNProbeSnapshotForCurrentContext else { return true }
        return snapshot.isExpired(freshnessInterval: libraryStore.playbackCDNProbeRefreshInterval)
            || (snapshot.recommendedPreference == nil
                && snapshot.isExpired(freshnessInterval: failedProbeRetryInterval))
    }
    private func startRefresh(libraryStore: LibraryStore, playbackURLs: [URL] = [], isManual: Bool = false) {
        if !isManual, NetworkPathSnapshot.shared.networkUnavailable == true { return }
        let token = UUID()
        refreshToken = token
        refreshUsesPlaybackURLs = !playbackURLs.isEmpty
        let mode = playbackURLs.isEmpty ? "host" : "realURL"
        let probeToken = libraryStore.beginPlaybackCDNProbeAttempt()
        let addressFamilyPreference = libraryStore.playbackNetworkAddressFamilyPreference
        let serviceType: NSURLRequest.NetworkServiceType = isManual ? .responsiveData : .background
        refreshTask = Task(priority: .utility) { [weak self, weak libraryStore] in
            guard let self, self.refreshToken == token else { return nil }
            defer {
                if self.refreshToken == token {
                    self.refreshTask = nil
                    self.refreshToken = nil
                    self.refreshUsesPlaybackURLs = false
                }
            }
            guard let libraryStore, !Task.isCancelled,
                  libraryStore.isPlaybackCDNProbeAttemptCurrent(probeToken),
                  playbackURLs.isEmpty || self.resolvedPlaybackURLs(libraryStore) == playbackURLs
            else { return nil }
            let signpostState = PlayerMetricsLog.beginSignpostedInterval(
                "PlaybackCDNRefresh",
                message: "mode=\(mode) preference=\(libraryStore.playbackCDNPreference.rawValue)")
            var signpostMessage = "mode=\(mode) loading"
            defer {
                PlayerMetricsLog.endSignpostedInterval("PlaybackCDNRefresh", signpostState, message: signpostMessage)
            }
            let authorized: @MainActor @Sendable () -> Bool = { [weak self, weak libraryStore] in
                guard let self, let libraryStore, self.refreshToken == token,
                      libraryStore.isPlaybackCDNProbeAttemptCurrent(probeToken)
                else { return false }
                return playbackURLs.isEmpty || self.resolvedPlaybackURLs(libraryStore) == playbackURLs
            }
            let snapshot = await PlaybackCDNProbeService.$isAuthorized.withValue(authorized) {
                await PlaybackCDNProbeService.recommendedSnapshot(
                    addressFamilyPreference: addressFamilyPreference, playbackURLs: playbackURLs,
                    networkServiceType: serviceType)
            }
            guard !Task.isCancelled, authorized(),
                  libraryStore.commitPlaybackCDNProbeSnapshot(snapshot, token: probeToken)
            else { return nil }
            signpostMessage = "mode=\(mode) result=\(snapshot.recommendedPreference?.rawValue ?? "-")"
            return snapshot
        }
    }
}

#endif

nonisolated enum PlaybackCDNProbeService {
    typealias PrefixReader = @Sendable (URLRequest, Int, Int) async throws -> (response:HTTPURLResponse, count:Int)
    @TaskLocal static var prefixReader: PrefixReader?
    @TaskLocal static var allowedPreferences: Set<PlaybackCDNPreference>?
    @TaskLocal static var isAuthorized: (@MainActor @Sendable () -> Bool)?
    private static let probePath = "/upgcxcode/00/00/1/1.m4s"
    private static let timeout: TimeInterval = 2.2
    private static let throughputTimeout: TimeInterval = 3.8
    private static let acceptedSmallBodyLimit = 16 * 1024
    private static let latencyProbeMaxConcurrency = 5
    private static let throughputProbeMaxConcurrency = 4
    private static let adaptiveThroughputCandidateLimit = 3
    private static let adaptiveThroughputByteLength = 256 * 1024
    private static let manualThroughputWiFiByteLength = 512 * 1024
    private static let manualThroughputCellularByteLength = 256 * 1024
    private static let minimumBytesForThroughputEstimate = 8 * 1024
    static func probeAll(addressFamilyPreference: PlaybackNetworkAddressFamilyPreference = .automatic,
        playbackURLs: [URL] = [], scope: PlaybackCDNProbeScope = .all,
        depth: PlaybackCDNProbeDepth = .adaptiveThroughput,
        networkServiceType: NSURLRequest.NetworkServiceType = .responsiveData,
        onProgress: (@Sendable (PlaybackCDNProbeResult) async -> Void)? = nil) async -> [PlaybackCDNProbeResult] {
        let candidates = scope.candidates.filter { allowedPreferences?.contains($0) ?? true }
        let hasRealPlaybackURLs = !playbackURLs.isEmpty
        switch depth {
        case .latencyOnly:
            return sortedResults(
                await runBoundedProbes(
                    candidates: candidates, maxConcurrency: latencyProbeMaxConcurrency,
                    operation: {
                        await probe($0, addressFamilyPreference: addressFamilyPreference, playbackURLs: playbackURLs,
                            rangeByteLength: 1, timeout: timeout, networkServiceType: networkServiceType)
                    }, onProgress: onProgress))
        case .adaptiveThroughput:
            let rankedStage1 = sortedResults(
                await runBoundedProbes(
                    candidates: candidates, maxConcurrency: latencyProbeMaxConcurrency,
                    operation: {
                        await probe($0, addressFamilyPreference: addressFamilyPreference, playbackURLs: playbackURLs,
                            rangeByteLength: 1, timeout: timeout, networkServiceType: networkServiceType)
                    }, onProgress: onProgress))
            guard hasRealPlaybackURLs, !Task.isCancelled else { return rankedStage1 }
            let topCandidates = Array(
                rankedStage1.filter(\.isActionableForPlaybackRecommendation).prefix(adaptiveThroughputCandidateLimit))
            guard !topCandidates.isEmpty else { return rankedStage1 }
            let stage1ByPreference = Dictionary(uniqueKeysWithValues: topCandidates.map { ($0.preference, $0) })
            let throughputResults = await runBoundedProbes(
                candidates: topCandidates.map(\.preference),
                maxConcurrency: min(adaptiveThroughputCandidateLimit, throughputProbeMaxConcurrency),
                operation: { candidate in
                    let measured = await probe(
                        candidate, addressFamilyPreference: addressFamilyPreference, playbackURLs: playbackURLs,
                        rangeByteLength: adaptiveThroughputByteLength, timeout: throughputTimeout,
                        networkServiceType: networkServiceType)
                    guard measured.didSucceed, let stage1 = stage1ByPreference[candidate] else { return measured }
                    return PlaybackCDNProbeResult(preference: measured.preference,
                        elapsedMilliseconds: stage1.elapsedMilliseconds ?? measured.elapsedMilliseconds,
                        didSucceed: true, errorDescription: nil, addressFamily: measured.addressFamily,
                        probeMode: measured.probeMode, httpStatusCode: measured.httpStatusCode,
                        hostWasRewritten: measured.hostWasRewritten, isWeakReference: measured.isWeakReference,
                        isCandidateCompatible: measured.isCandidateCompatible, probedHost: measured.probedHost,
                        probePathDescription: measured.probePathDescription, measuredBytes: measured.measuredBytes,
                        downloadKilobytesPerSecond: measured.downloadKilobytesPerSecond,
                        failureKind: .none)
                }, onProgress: onProgress)
            var merged = Dictionary(uniqueKeysWithValues: rankedStage1.map { ($0.preference, $0) })
            for updated in throughputResults { merged[updated.preference] = updated }
            return sortedResults(Array(merged.values))
        case .fullThroughput:
            let chunkBytes = hasRealPlaybackURLs ? (PlaybackEnvironment.current.shouldPreferConservativePlayback
                    ? manualThroughputCellularByteLength : manualThroughputWiFiByteLength) : 1
            return sortedResults(
                await runBoundedProbes(
                    candidates: candidates,
                    maxConcurrency: hasRealPlaybackURLs ? throughputProbeMaxConcurrency : latencyProbeMaxConcurrency,
                    operation: {
                        await probe($0, addressFamilyPreference: addressFamilyPreference, playbackURLs: playbackURLs,
                            rangeByteLength: chunkBytes, timeout: hasRealPlaybackURLs ? throughputTimeout : timeout,
                            networkServiceType: networkServiceType)
                    }, onProgress: onProgress))
        }
    }
    static func recommendedPreference(
        addressFamilyPreference: PlaybackNetworkAddressFamilyPreference = .automatic, playbackURLs: [URL] = [],
        scope: PlaybackCDNProbeScope = .all, depth: PlaybackCDNProbeDepth = .adaptiveThroughput,
        networkServiceType: NSURLRequest.NetworkServiceType = .responsiveData,
        onProgress: (@Sendable (PlaybackCDNProbeResult) async -> Void)? = nil
    ) async -> (preference: PlaybackCDNPreference?, results: [PlaybackCDNProbeResult]) {
        let results = await probeAll(addressFamilyPreference: addressFamilyPreference, playbackURLs: playbackURLs,
            scope: scope, depth: depth, networkServiceType: networkServiceType, onProgress: onProgress)
        return (results.first(where: \.isActionableForPlaybackRecommendation)?.preference, results)
    }
    static func recommendedSnapshot(addressFamilyPreference: PlaybackNetworkAddressFamilyPreference = .automatic,
        playbackURLs: [URL] = [], scope: PlaybackCDNProbeScope = .all,
        depth: PlaybackCDNProbeDepth = .adaptiveThroughput,
        networkServiceType: NSURLRequest.NetworkServiceType = .responsiveData,
        onProgress: (@Sendable (PlaybackCDNProbeResult) async -> Void)? = nil) async -> PlaybackCDNProbeSnapshot {
        let r = await recommendedPreference(addressFamilyPreference: addressFamilyPreference,
            playbackURLs: playbackURLs, scope: scope, depth: depth, networkServiceType: networkServiceType,
            onProgress: onProgress)
        return PlaybackCDNProbeSnapshot(probedAt: Date(), recommendedPreference: r.preference, results: r.results)
    }
    static func sortedResults(_ results: [PlaybackCDNProbeResult]) -> [PlaybackCDNProbeResult] {
        func score(_ r: PlaybackCDNProbeResult) -> Double? {
            guard let elapsed = r.elapsedMilliseconds, let kbps = r.downloadKilobytesPerSecond else { return nil }
            return Double(elapsed) - min(kbps / 64.0, 200.0)
        }
        return results.sorted { lhs, rhs in
            if lhs.isActionableForPlaybackRecommendation != rhs.isActionableForPlaybackRecommendation {
                return lhs.isActionableForPlaybackRecommendation
            }
            if lhs.didSucceed != rhs.didSucceed { return lhs.didSucceed }
            if lhs.isActionableForPlaybackRecommendation && rhs.isActionableForPlaybackRecommendation {
                if lhs.isThrottledThroughput != rhs.isThrottledThroughput { return !lhs.isThrottledThroughput }
                if let ls = score(lhs), let rs = score(rhs), abs(ls - rs) > 0.5 { return ls < rs }
            }
            switch (lhs.elapsedMilliseconds, rhs.elapsedMilliseconds) {
            case (let left?, let right?): return left < right
            case (.some, .none): return true
            case (.none, .some): return false
            case (.none, .none): return lhs.preference.title < rhs.preference.title
            }
        }
    }
    private static func runBoundedProbes(candidates: [PlaybackCDNPreference], maxConcurrency: Int,
        operation: @escaping @Sendable (PlaybackCDNPreference) async -> PlaybackCDNProbeResult,
        onProgress: (@Sendable (PlaybackCDNProbeResult) async -> Void)? = nil) async -> [PlaybackCDNProbeResult] {
        guard !candidates.isEmpty else { return [] }
        let limit = max(1, min(maxConcurrency, candidates.count))
        return await withTaskGroup(of: PlaybackCDNProbeResult.self) { group in
            var nextIndex = 0
            while nextIndex < limit {
                let candidate = candidates[nextIndex]
                nextIndex += 1
                group.addTask(priority: .utility) { await operation(candidate) }
            }
            var results = [PlaybackCDNProbeResult]()
            results.reserveCapacity(candidates.count)
            for await result in group {
                results.append(result)
                if let onProgress { await onProgress(result) }
                if !Task.isCancelled, nextIndex < candidates.count {
                    let candidate = candidates[nextIndex]
                    nextIndex += 1
                    group.addTask(priority: .utility) { await operation(candidate) }
                }
            }
            return results
        }
    }
    private static func probe(_ preference: PlaybackCDNPreference,
        addressFamilyPreference: PlaybackNetworkAddressFamilyPreference, playbackURLs: [URL], rangeByteLength: Int = 1,
        timeout: TimeInterval = 2.2, networkServiceType: NSURLRequest.NetworkServiceType = .responsiveData
    ) async -> PlaybackCDNProbeResult {
        guard let host = preference.host else {
            return PlaybackCDNProbeResult(preference: preference, elapsedMilliseconds: nil, didSucceed: false,
                errorDescription: "没有可测速 Host", probeMode: .bareHostFallback, failureKind: .offlineOrLocal)
        }
        let defaultMode: PlaybackCDNProbeMode = playbackURLs.isEmpty ? .bareHostFallback : .realPlaybackURL
        guard let target = probeTarget(preference: preference, host: host, playbackURLs: playbackURLs) else {
            let reason = playbackURLs.isEmpty ? "没有可测速 Host"
                : (preference.requiresIntactSignedHost ? "当前视频未下发 Akamai 签名地址" : "当前视频未下发该 CDN 地址")
            return PlaybackCDNProbeResult(preference: preference, elapsedMilliseconds: nil, didSucceed: false,
                errorDescription: reason, addressFamily: addressFamilyPreference.requiredFamily,
                probeMode: defaultMode, isCandidateCompatible: playbackURLs.isEmpty, probedHost: host,
                failureKind: .offlineOrLocal)
        }
        let probeHost = target.url.host ?? host
        let authorizedBeforeDNS = await isAuthorized?() ?? true
        if Task.isCancelled || !authorizedBeforeDNS {
            return PlaybackCDNProbeResult(preference:preference,elapsedMilliseconds:nil,didSucceed:false,
                errorDescription:"测速已取消",probeMode:target.mode,failureKind:.cancelled)
        }
        if let requiredFamily = addressFamilyPreference.requiredFamily {
            do {
                guard try await resolvedAddressFamilies(for: probeHost).contains(requiredFamily) else {
                    return PlaybackCDNProbeResult(preference: preference, elapsedMilliseconds: nil, didSucceed: false,
                        errorDescription: "未解析到 \(requiredFamily.title) 地址", addressFamily: nil,
                        probeMode: target.mode, probedHost: probeHost, failureKind: .offlineOrLocal)
                }
            } catch {
                let reason =
                    (error as? DNSResolutionError)?.reasonDescription ?? "DNS 解析失败：\(error.localizedDescription)"
                return PlaybackCDNProbeResult(preference: preference, elapsedMilliseconds: nil, didSucceed: false,
                    errorDescription: reason, addressFamily: nil, probeMode: target.mode, probedHost: probeHost,
                    failureKind: .unknown)
            }
        }
        let effectiveRangeBytes = target.mode == .realPlaybackURL ? max(1, rangeByteLength) : 1
        let url = target.url
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.timeoutInterval = timeout
        request.networkServiceType = networkServiceType
        request.setValue("bytes=0-\(effectiveRangeBytes - 1)", forHTTPHeaderField: "Range")
        request.setValue("https://www.bilibili.com", forHTTPHeaderField: "Referer")
        request.setValue(SharedPlaybackTransport.mobileUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let start = ContinuousClock.now
        do {
            try Task.checkCancellation()
            if let isAuthorized, !(await isAuthorized()) { throw CancellationError() }
            let bareLimit = target.mode == .bareHostFallback ? acceptedSmallBodyLimit : 0
            let sample: (response: HTTPURLResponse, count: Int)
            if let prefixReader {
                sample = try await prefixReader(request,effectiveRangeBytes,bareLimit)
            } else {
#if os(macOS)
                // The desktop adapter must supply its scoped session, never create
                // an unowned transport or issue a probe after its lease is retired.
                throw CancellationError()
#else
                sample = try await PlaybackBoundedPrefixProbe.read(request,limit:effectiveRangeBytes,smallBareHostLimit:bareLimit)
#endif
            }
            try Task.checkCancellation()
            let elapsedDuration = ContinuousClock.now - start
            let elapsedSeconds = Double(elapsedDuration.components.seconds)
                + Double(elapsedDuration.components.attoseconds) / 1e18
            let elapsed = Int(elapsedSeconds * 1000)
            let statusCode = sample.response.statusCode
            let didSucceed = sample.count > 0
            let throughputKBps = (didSucceed && target.mode == .realPlaybackURL
                    && effectiveRangeBytes >= minimumBytesForThroughputEstimate
                    && sample.count >= minimumBytesForThroughputEstimate)
                ? (Double(sample.count) / 1024.0) / max(elapsedSeconds, 0.005) : nil
            let finalResponseHost = sample.response.url?.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().emptyToNil
            let requestedHost = url.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().emptyToNil
            let redirectedToDifferentHost = finalResponseHost != nil && requestedHost != nil && finalResponseHost != requestedHost
            let effectiveHostWasRewritten = target.hostWasRewritten || redirectedToDifferentHost
            let effectiveProbedHost = redirectedToDifferentHost ? finalResponseHost : url.host
            let httpFailureKind: PlaybackCDNProbeFailureKind = didSucceed
                ? .none
                : ((statusCode == 408 || (500...599).contains(statusCode)) ? .httpServerOrTimeout : .httpObjectOrPolicy)
            return PlaybackCDNProbeResult(preference: preference, elapsedMilliseconds: elapsed, didSucceed: didSucceed,
                errorDescription: didSucceed ? nil : ((200...299).contains(statusCode) ? "未收到可验证的范围数据" : httpFailureDescription(statusCode: statusCode, mode: target.mode)),
                addressFamily: addressFamilyPreference.requiredFamily, probeMode: target.mode,
                httpStatusCode: statusCode, hostWasRewritten: effectiveHostWasRewritten,
                isWeakReference: target.isWeakReference, probedHost: effectiveProbedHost,
                probePathDescription: pathDescription(for: url), measuredBytes: didSucceed ? sample.count : nil,
                downloadKilobytesPerSecond: throughputKBps, failureKind: httpFailureKind)
        } catch {
            let elapsedDuration = ContinuousClock.now - start
            let elapsedSeconds = Double(elapsedDuration.components.seconds)
                + Double(elapsedDuration.components.attoseconds) / 1e18
            let failingHost = (error as? URLError)?.failingURL?.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().emptyToNil
            let requestedHost = url.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().emptyToNil
            let redirectedToDifferentHost = failingHost != nil && requestedHost != nil && failingHost != requestedHost
            let effectiveHostWasRewritten = target.hostWasRewritten || redirectedToDifferentHost
            let effectiveProbedHost = failingHost ?? url.host
            return PlaybackCDNProbeResult(
                preference: preference, elapsedMilliseconds: Int(elapsedSeconds * 1000),
                didSucceed: false, errorDescription: networkFailureDescription(error),
                addressFamily: addressFamilyPreference.requiredFamily, probeMode: target.mode,
                hostWasRewritten: effectiveHostWasRewritten, isWeakReference: target.isWeakReference,
                probedHost: effectiveProbedHost, probePathDescription: pathDescription(for: url),
                failureKind: classifyProbeFailureKind(error))
        }
    }
    private struct ProbeTarget: Sendable {
        let url: URL
        let mode: PlaybackCDNProbeMode
        let hostWasRewritten, isWeakReference: Bool
    }
    private static func probeTarget(preference: PlaybackCDNPreference, host: String, playbackURLs: [URL])
        -> ProbeTarget? {
        let playbackURLs = playbackURLs.removingDuplicates()
        if !playbackURLs.isEmpty {
            if let url = preference.matchingPlaybackURL(in: playbackURLs) {
                return ProbeTarget(url: url, mode: .realPlaybackURL, hostWasRewritten: false, isWeakReference: false)
            }
            // A host substitution would send this signature to an undeclared endpoint.
            return nil
        }
        return URL(string: "https://\(host)\(probePath)").map {
            ProbeTarget(url: $0, mode: .bareHostFallback, hostWasRewritten: false, isWeakReference: true)
        }
    }
    private static func httpFailureDescription(statusCode: Int, mode: PlaybackCDNProbeMode) -> String {
        switch statusCode {
        case 0: return "未收到 HTTP 响应"
        case 400: return "请求参数异常（HTTP 400）"
        case 401: return "需要鉴权（HTTP 401）"
        case 403: return mode == .bareHostFallback ? "CDN 拒绝裸探测，仅代表 Host 可达性弱参考（HTTP 403）" : "播放地址被拒绝（HTTP 403）"
        case 404: return "探测资源不存在（HTTP 404）"
        case 408: return "CDN 响应超时（HTTP 408）"
        case 429: return "请求过于频繁（HTTP 429）"
        case 500...599: return "CDN 服务异常（HTTP \(statusCode)）"
        case 959: return mode == .bareHostFallback ? "CDN 拒绝裸探测，仅代表 Host 可达性弱参考（HTTP 959）" : "CDN 拒绝当前播放请求（HTTP 959）"
        default: return "HTTP 状态异常（\(statusCode)）"
        }
    }
    nonisolated static func classifyProbeFailureKind(_ error: Error) -> PlaybackCDNProbeFailureKind {
        if error is CancellationError { return .cancelled }
        guard let urlError = error as? URLError else { return .unknown }
        switch urlError.code {
        case .cancelled:
            return .cancelled
        case .cannotConnectToHost, .secureConnectionFailed, .serverCertificateUntrusted,
             .serverCertificateHasBadDate, .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot:
            return .transportHostFailure
        case .timedOut, .networkConnectionLost:
            return .httpServerOrTimeout
        case .notConnectedToInternet, .cannotLoadFromNetwork, .internationalRoamingOff, .dataNotAllowed,
             .appTransportSecurityRequiresSecureConnection:
            return .offlineOrLocal
        case .badServerResponse, .resourceUnavailable:
            return .httpObjectOrPolicy
        case .cannotFindHost, .dnsLookupFailed:
            return .unknown
        default:
            return .unknown
        }
    }
    private static func networkFailureDescription(_ error: Error) -> String {
        if error is CancellationError { return "测速已取消" }
        guard let urlError = error as? URLError else { return "连接失败：\(error.localizedDescription)" }
        switch urlError.code {
        case .timedOut: return "连接超时"
        case .cannotFindHost, .dnsLookupFailed: return "DNS 解析失败"
        case .cannotConnectToHost: return "无法连接到 CDN Host"
        case .networkConnectionLost: return "连接中断"
        case .notConnectedToInternet: return "当前网络不可用"
        case .cannotLoadFromNetwork: return "系统禁止从网络加载"
        case .secureConnectionFailed: return "TLS 握手失败"
        case .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid,
            .serverCertificateHasUnknownRoot:
            return "证书校验失败"
        case .appTransportSecurityRequiresSecureConnection: return "ATS 安全策略拦截"
        case .badServerResponse: return "服务器响应异常"
        case .resourceUnavailable: return "资源不可用"
        case .cancelled: return "测速被取消"
        default: return "连接失败（\(urlError.code.rawValue)）"
        }
    }
    private static func pathDescription(for url: URL) -> String {
        let path = url.path.lowercased()
        if path.contains("/upgcxcode/") { return "upgcxcode 媒体片段" }
        if URL.isMCDNResourcePath(path) { return "MCDN resource" }
        return url.pathExtension.isEmpty ? "媒体路径" : "\(url.pathExtension.lowercased()) 媒体路径"
    }
    private static let dnsResolutionQueue = DispatchQueue(
        label: "cc.bili.cdn-probe-dns", qos: .utility, attributes: .concurrent)
    private static func resolvedAddressFamilies(for host: String) async throws -> Set<PlaybackNetworkAddressFamily> {
        try await withCheckedThrowingContinuation { continuation in
            dnsResolutionQueue.async {
                var hints = addrinfo(ai_flags: 0, ai_family: AF_UNSPEC, ai_socktype: 0, ai_protocol: 0, ai_addrlen: 0,
                    ai_canonname: nil, ai_addr: nil, ai_next: nil)
                var result: UnsafeMutablePointer<addrinfo>?
                let status = getaddrinfo(host, nil, &hints, &result)
                guard status == 0 else {
                    continuation.resume(throwing: DNSResolutionError(code: status))
                    return
                }
                defer { if let result { freeaddrinfo(result) } }
                var families = Set<PlaybackNetworkAddressFamily>()
                var pointer = result
                while let current = pointer {
                    if current.pointee.ai_family == AF_INET { families.insert(.ipv4) }
                    else if current.pointee.ai_family == AF_INET6 { families.insert(.ipv6) }
                    pointer = current.pointee.ai_next
                }
                continuation.resume(returning: families)
            }
        }
    }
}

private nonisolated struct DNSResolutionError: LocalizedError {
    let code: Int32
    var errorDescription: String? { String(cString: gai_strerror(code)) }
    var reasonDescription: String {
        switch code {
        case EAI_NONAME: "DNS 未找到主机"
        case EAI_AGAIN: "DNS 临时失败"
        case EAI_FAIL: "DNS 查询失败"
        default: "DNS 解析失败：\(errorDescription ?? "code \(code)")"
        }
    }
}

#if !os(macOS)
nonisolated struct PlaybackCDNProbeVideo: Equatable, Sendable {
    let bvid: String
    let cid: Int
}

nonisolated enum PlaybackCDNSettingsProbe {
    static let fallbackSampleVideo = PlaybackCDNProbeVideo(bvid: "BV1fK4y1t7hj", cid: 196_018_899)
    struct ResolvedProbeVideo: Equatable, Sendable {
        let video: PlaybackCDNProbeVideo
        let isFallbackSample: Bool
    }
    enum Failure: LocalizedError {
        case noPlayableURL
        var errorDescription: String? { "测速样本暂无可用播放地址，请稍后或播放其他视频后重试。" }
    }
    static func latestVideo(in progress: [StoredPlaybackProgress]) -> PlaybackCDNProbeVideo? {
        progress.sorted { $0.updatedAt > $1.updatedAt }.compactMap { item -> PlaybackCDNProbeVideo? in
            guard let bvid = item.bvid.trimmedNil, let cid = item.cid, cid > 0 else { return nil }
            return PlaybackCDNProbeVideo(bvid: bvid, cid: cid)
        }.first
    }
    static func resolveProbeVideo(in progress: [StoredPlaybackProgress]) -> ResolvedProbeVideo {
        latestVideo(in: progress).map { ResolvedProbeVideo(video: $0, isFallbackSample: false) }
            ?? ResolvedProbeVideo(video: fallbackSampleVideo, isFallbackSample: true)
    }
    static func playbackURLs(in data: PlayURLData) -> [URL] {
        var addresses = [String]()
        for stream in [data.dash?.video?.first, data.dash?.audio?.first].compactMap({ $0 }) {
            addresses += [stream.baseURL] + (stream.backupURL ?? [])
        }
        if let progressive = data.durl?.first { addresses += [progressive.url] + (progressive.backupURL ?? []) }
        var seen = Set<URL>()
        return addresses.compactMap(URL.init(string:)).filter {
            ["http", "https"].contains($0.scheme?.lowercased() ?? "") && $0.host != nil && seen.insert($0).inserted
        }
    }
    static func run(video: PlaybackCDNProbeVideo, addressFamilyPreference: PlaybackNetworkAddressFamilyPreference,
        scope: PlaybackCDNProbeScope = .all, depth: PlaybackCDNProbeDepth = .fullThroughput,
        onProgress: (@Sendable (PlaybackCDNProbeResult) async -> Void)? = nil,
        fetchPlayURL: @Sendable (PlaybackCDNProbeVideo) async throws -> PlayURLData,
        probe: (@Sendable (PlaybackNetworkAddressFamilyPreference, [URL]) async -> PlaybackCDNProbeSnapshot)? = nil
    ) async throws -> PlaybackCDNProbeSnapshot {
        try Task.checkCancellation()
        let data = try await fetchPlayURL(video)
        try Task.checkCancellation()
        let urls = playbackURLs(in: data)
        guard !urls.isEmpty else { throw Failure.noPlayableURL }
        let snapshot =
            if let probe {
                await probe(addressFamilyPreference, urls)
            } else {
                await PlaybackCDNProbeService.recommendedSnapshot(
                    addressFamilyPreference: addressFamilyPreference, playbackURLs: urls, scope: scope, depth: depth,
                    onProgress: onProgress)
            }
        try Task.checkCancellation()
        return snapshot
    }
}

#endif
