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
    case transportTransientFailure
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
    var throughputFailureDescription: String? = nil
    private enum CodingKeys: String, CodingKey {
        case preference, elapsedMilliseconds, didSucceed, errorDescription, addressFamily, probeMode, httpStatusCode
        case hostWasRewritten, isWeakReference, isCandidateCompatible, probedHost, probePathDescription, measuredBytes
        case downloadKilobytesPerSecond, failureKind, verifiedAt, throughputFailureDescription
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
        throughputFailureDescription = try c.opt(.throughputFailureDescription)
    }
    var id: PlaybackCDNPreference { preference }
    nonisolated var isHostLevelTransportFailure: Bool {
        guard !didSucceed, isCandidateCompatible, probeMode == .realPlaybackURL, !isWeakReference else { return false }
        // Only definitive TLS / certificate / TCP connect failures on the actual probed destination
        // may suppress a host. Timeouts, connection drops, HTTP 408/5xx, ambiguous DNS, cancellations,
        // offline states, weak/bare probes, and object-level HTTP statuses must NEVER poison hosts.
        return failureKind == .transportHostFailure
    }
    var isActionableForPlaybackRecommendation: Bool {
        didSucceed && probeMode == .realPlaybackURL && !isWeakReference && isCandidateCompatible
            && !hostWasRewritten && throughputFailureDescription == nil && elapsedMilliseconds != nil
    }
    var isThrottledThroughput: Bool {
        downloadKilobytesPerSecond.map { $0 < Self.throttledThroughputThresholdKBps } ?? false
    }
    var formattedThroughput: String? {
        guard let kbps = downloadKilobytesPerSecond, kbps > 0 else { return nil }
        return kbps >= 1024 ? String(format: "%.1f MB/s", kbps / 1024.0) : "\(Int(kbps.rounded())) KB/s"
    }
    var formattedMetricsSummary: String {
        if didSucceed {
            if throughputFailureDescription != nil, let elapsedMilliseconds {
                return "延迟 \(elapsedMilliseconds) ms · 吞吐未完成"
            }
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
            if let throughputFailureDescription {
                return "真实 URL 延迟已验证 · 吞吐未完成（\(throughputFailureDescription)）"
            }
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
        let excludeBiliMCDN: Bool

        init(scope: PlaybackCDNRouteHealthScope, accountScope: String, settingsConfigToken: String,
             usesAutomaticCDN: Bool, excludeBiliMCDN: Bool = true) {
            self.scope = scope
            self.accountScope = accountScope
            self.settingsConfigToken = settingsConfigToken
            self.usesAutomaticCDN = usesAutomaticCDN
            self.excludeBiliMCDN = excludeBiliMCDN
        }

        // One canonical key for begin/commit, persisted display snapshots and UI.
        var contextKey: String { "\(scope.persistentKey)|excludeMCDN\(excludeBiliMCDN ? 1 : 0)" }
    }
    /// Ephemeral UI identity only. Unlike the persisted display-history key,
    /// it cannot survive a live context invalidation or an A→B→A transition.
    struct DisplayIdentity: Equatable, Sendable {
        let context: Context
        let epoch: UInt64
    }
    func displayIdentity(context: Context) -> DisplayIdentity {
        .init(context: context, epoch: epoch.networkEpoch)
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
            && token.monotonicIssueID == nextIssueID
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
            } else if let hint = activeHint, stabilized.results.contains(where: {
                $0.isHostLevelTransportFailure && hint.preference.matchesHost($0.probedHost)
            }) {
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
        for result in snapshot.results where result.isActionableForPlaybackRecommendation
            && result.downloadKilobytesPerSecond != nil {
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
    static func urls(for variant: PlayVariant?,excludeBiliMCDN:Bool=SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN()) -> [URL] {
        guard let variant else { return [] }
        var urls = [variant.videoURL, variant.audioURL].compactMap { $0 }
        for stream in [variant.videoStream, variant.audioStream].compactMap({ $0 }) {
            if let base = URL(string: stream.baseURL) { urls.append(base) }
            urls += stream.backupPlayURLs
        }
        var seen = Set<String>()
        return urls.filter { SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL($0,excludeBiliMCDN:excludeBiliMCDN) && seen.insert($0.absoluteString).inserted }
    }
    static func declaredURLs(for variant: PlayVariant?, data: PlayURLData,excludeBiliMCDN:Bool=SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN()) -> [URL] {
        let declared = data.playbackMediaURLStrings
        return urls(for: variant,excludeBiliMCDN:excludeBiliMCDN).filter {
            declared.contains($0.absoluteString) && isValidRealURL($0)
        }
    }
    static func isValidRealURL(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased() ?? "")
            && url.host?.isEmpty == false && url.user == nil && url.password == nil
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
    private var deferredRefreshTask: Task<Void, Never>?
    private weak var pressureOwner: VideoDetailViewModel?
    private weak var startingOwner: VideoDetailViewModel?
    private var manualToken: PlaybackCDNProbeAttemptToken?
    private var lastAutomaticAttemptAt: Date?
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
        // New media takes priority over any old automatic host/real probe.
        cancelRefresh()
        if let pressureOwner, pressureOwner !== owner { self.pressureOwner = nil }
        if startingOwner === owner { startingOwner = nil }
        let store = owner.libraryStore
        guard let data = owner.currentPlayURLData,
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
        observe(store.$excludeBiliMCDN, invalidatesActiveHint: true)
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
        deferredRefreshTask?.cancel(); deferredRefreshTask = nil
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
        return SharedCDNPlaybackProbeCandidates.declaredURLs(for: source.selectedPlayVariant, data: data,excludeBiliMCDN:store.excludeBiliMCDN)
    }

    func currentManualPlaybackURLs(libraryStore: LibraryStore, metricsID: String) -> [URL] {
        guard source?.detail.bvid == metricsID else { return [] }
        return resolvedPlaybackURLs(libraryStore)
    }
    private func stablePlayback(_ owner: VideoDetailViewModel) -> Bool {
        guard !owner.isPlaybackInvalidatedForNavigation, !owner.isPlaybackTerminatedForNavigation,
            !owner.playURLState.isLoading, owner.playbackRecoveryReloadTask == nil,
            let player = owner.stablePlayerViewModel,
            player.hasPresentedPlayback, !player.isPreparing, !player.isBuffering, player.errorMessage == nil
        else { return false }
        return player.playbackPhase == .playing || player.playbackPhase == .paused
    }
    private func playbackStartupIsBusy() -> Bool {
        if let startingOwner, !startingOwner.isPlaybackInvalidatedForNavigation,
            !startingOwner.isPlaybackTerminatedForNavigation {
            if case .failed = startingOwner.playURLState {} else { return true }
        }
        if let source, !source.isPlaybackInvalidatedForNavigation,
            !source.isPlaybackTerminatedForNavigation,
            source.playURLState.isLoading || source.playbackRecoveryReloadTask != nil { return true }
        if let player = ActivePlaybackCoordinator.shared.currentActivePlayer(), !player.isTerminated {
            switch player.playbackPhase {
            case .preparing, .waitingForFirstFrame, .recovering, .buffering, .seeking: return true
            default: break
            }
        }
        return false
    }
    func cancelForPlaybackDemand(_ owner: VideoDetailViewModel) {
        startingOwner = owner
        deferredRefreshTask?.cancel(); deferredRefreshTask = nil
        cancelRefresh()
    }
    /// Manual views share one lease; a manual request supersedes automatic work,
    /// and an automatic refresh never races a manual measurement.
    func beginManualProbe(libraryStore: LibraryStore) -> PlaybackCDNProbeAttemptToken? {
        guard manualToken == nil, !playbackStartupIsBusy() else { return nil }
        deferredRefreshTask?.cancel(); deferredRefreshTask = nil
        cancelRefresh()
        let token = libraryStore.beginPlaybackCDNProbeAttempt()
        manualToken = token
        return token
    }
    func manualProbeAuthorized(_ token: PlaybackCDNProbeAttemptToken, libraryStore: LibraryStore) -> Bool {
        manualToken == token && !playbackStartupIsBusy()
            && libraryStore.isPlaybackCDNProbeAttemptCurrent(token)
    }
    func endManualProbe(_ token: PlaybackCDNProbeAttemptToken) {
        if manualToken == token { manualToken = nil }
    }
    func refreshIfNeeded(libraryStore: LibraryStore) {
        guard let source, shouldRefresh(libraryStore: libraryStore) else { return }
        refreshAfterSuccessfulPlaybackIfNeeded(libraryStore: libraryStore, owner: source)
    }
    func refreshAfterNetworkTransition(libraryStore: LibraryStore) {
        invalidatePlaybackSource()
        cancelRefresh()
        libraryStore.handlePlaybackNetworkTransition()
        lastPressureRefreshAt = nil
        lastAutomaticAttemptAt = nil
        // No speculative bare-host batch during network recovery. The next
        // current successful playback supplies real signed candidates.
    }
    func refreshOnAppActivationIfNeeded(libraryStore: LibraryStore) {
        guard let source else { return }
        refreshAfterSuccessfulPlaybackIfNeeded(libraryStore: libraryStore, owner: source,
            force: libraryStore.playbackCDNProbeRefreshPolicy == .appLaunch)
    }
    func refreshForPlaybackPressure(libraryStore: LibraryStore, owner: VideoDetailViewModel? = nil) {
        let now = Date()
        guard !PlaybackEnvironment.current.shouldPreferConservativePlayback,
            SharedPlaybackRefreshPolicy.canStartCDNPressureProbe(
            usesAutomaticCDN: libraryStore.playbackCDNPreference == .automatic,
            isNetworkUnavailable: NetworkPathSnapshot.shared.networkUnavailable == true,
            last: lastPressureRefreshAt, now: now), let owner = owner ?? source else { return }
        cancelRefresh()
        pressureOwner = owner
        refreshAfterSuccessfulPlaybackIfNeeded(libraryStore: libraryStore, owner: owner)
    }
    func refreshAfterSuccessfulPlaybackIfNeeded(libraryStore: LibraryStore, owner: VideoDetailViewModel, force: Bool = false) {
        guard libraryStore.playbackCDNPreference == .automatic, manualToken == nil,
            source === owner, deferredRefreshTask == nil,
            !PlaybackEnvironment.current.shouldPreferConservativePlayback else { return }
        // A pressure signal can arrive before a replacement renderer exists.
        // Never launch network work from it; wait for actual presentation and
        // one stable second, with a bounded rebuffer/recovery recheck window.
        let token = UUID()
        deferredRefreshToken = token
        deferredRefreshTask = Task(priority: .utility) { [weak self, weak owner, weak libraryStore] in
            guard let self else { return }
            defer {
                if self.deferredRefreshToken == token {
                    self.deferredRefreshTask = nil; self.deferredRefreshToken = nil
                }
            }
            guard let owner, let libraryStore,
                await owner.waitForPlaybackStartupReleaseBounded(acceptsFailure: false, timeoutNanoseconds: 8_000_000_000) == .firstFrame,
                !Task.isCancelled else { return }
            for _ in 0..<8 {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard !Task.isCancelled, self.source === owner,
                    self.manualToken == nil, libraryStore.playbackCDNPreference == .automatic else { return }
                if self.stablePlayback(owner) && !self.playbackStartupIsBusy() {
                    self.startStableRefresh(libraryStore: libraryStore, owner: owner, force: force)
                    return
                }
            }
        }
    }
    private var deferredRefreshToken: UUID?
    private func startStableRefresh(libraryStore: LibraryStore, owner: VideoDetailViewModel, force: Bool) {
        let urls = resolvedPlaybackURLs(libraryStore, owner: owner)
        guard !urls.isEmpty, refreshTask == nil, manualToken == nil,
            NetworkPathSnapshot.shared.networkUnavailable != true,
            !PlaybackEnvironment.current.shouldPreferConservativePlayback else { return }
        let now = Date()
        let previous = libraryStore.playbackCDNProbeSnapshotForCurrentContext
        if let previous, previous.recommendedPreference == nil,
            previous.results.contains(where: { $0.probeMode == .realPlaybackURL && $0.isCandidateCompatible && $0.elapsedMilliseconds != nil }),
            !previous.isExpired(now: now, freshnessInterval: failedProbeRetryInterval) { return }
        if let lastAutomaticAttemptAt, now.timeIntervalSince(lastAutomaticAttemptAt) < 60 { return }
        let hint = libraryStore.activePlaybackCDNProbeHint(now: now)
        let pressure = pressureOwner === owner && SharedPlaybackRefreshPolicy.isPressureCooldownElapsed(last: lastPressureRefreshAt, now: now)
        guard force || pressure || SharedPlaybackRefreshPolicy.canProbeAfterFirstFrame(
            usesAutomaticCDN: true, hasPlaybackURLs: true, hasVerifiedHint: hint != nil,
            isHintDegraded: hint != nil && libraryStore.automaticPlaybackCDNHostHint(now: now).preference == nil,
            isRefreshDue: shouldRefresh(libraryStore: libraryStore)) else { return }
        if pressure { lastPressureRefreshAt = now; pressureOwner = nil }
        lastAutomaticAttemptAt = now
        PlayerMetricsLog.signpostEvent("PlaybackCDNRefresh", message: "trigger=stablePlayback mode=realURL urls=\(urls.count)")
        startRefresh(libraryStore: libraryStore, playbackURLs: urls)
    }
    private func shouldRefresh(libraryStore: LibraryStore) -> Bool {
        guard libraryStore.playbackCDNPreference == .automatic else { return false }
        guard let snapshot = libraryStore.playbackCDNProbeSnapshotForCurrentContext else { return true }
        return snapshot.isExpired(freshnessInterval: libraryStore.playbackCDNProbeRefreshInterval)
            || (snapshot.recommendedPreference == nil
                && snapshot.isExpired(freshnessInterval: failedProbeRetryInterval))
    }
    private func startRefresh(libraryStore: LibraryStore, playbackURLs: [URL]) {
        guard manualToken == nil, !playbackStartupIsBusy(),
            !playbackURLs.isEmpty, NetworkPathSnapshot.shared.networkUnavailable != true,
            !PlaybackEnvironment.current.shouldPreferConservativePlayback else { return }
        let token = UUID()
        refreshToken = token
        refreshUsesPlaybackURLs = !playbackURLs.isEmpty
        let mode = playbackURLs.isEmpty ? "host" : "realURL"
        let probeToken = libraryStore.beginPlaybackCDNProbeAttempt()
        let addressFamilyPreference = libraryStore.playbackNetworkAddressFamilyPreference
        let serviceType: NSURLRequest.NetworkServiceType = .background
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
                  !self.playbackStartupIsBusy(), self.manualToken == nil,
                  self.resolvedPlaybackURLs(libraryStore) == playbackURLs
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
                      libraryStore.isPlaybackCDNProbeAttemptCurrent(probeToken),
                      !self.playbackStartupIsBusy(), self.manualToken == nil,
                      !PlaybackEnvironment.current.shouldPreferConservativePlayback
                else { return false }
                return self.resolvedPlaybackURLs(libraryStore) == playbackURLs
            }
            let snapshot = await PlaybackCDNProbeService.$isAuthorized.withValue(authorized) {
                await PlaybackCDNProbeService.recommendedSnapshot(
                    addressFamilyPreference: addressFamilyPreference, playbackURLs: playbackURLs,
                    networkServiceType: serviceType)
            }
            guard !Task.isCancelled, authorized(),
                  libraryStore.commitPlaybackCDNProbeSnapshot(snapshot, displaySnapshot: snapshot, token: probeToken)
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
    private static let timeout = PlaybackCDNProbeTiming.latency
    private static let throughputTimeout = PlaybackCDNProbeTiming.throughput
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
        let automatic = networkServiceType == .background
        let latencyConcurrency = automatic ? 2 : latencyProbeMaxConcurrency
        let throughputConcurrency = automatic ? 1 : throughputProbeMaxConcurrency
        switch depth {
        case .latencyOnly:
            return sortedResults(
                await runBoundedProbes(
                    candidates: candidates, maxConcurrency: latencyConcurrency,
                    operation: {
                        await probe($0, addressFamilyPreference: addressFamilyPreference, playbackURLs: playbackURLs,
                            rangeByteLength: 1, timeout: timeout, networkServiceType: networkServiceType)
                    }, onProgress: onProgress))
        case .adaptiveThroughput:
            let rankedStage1 = sortedResults(
                await runBoundedProbes(
                    candidates: candidates, maxConcurrency: latencyConcurrency,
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
                maxConcurrency: min(adaptiveThroughputCandidateLimit, throughputConcurrency),
                operation: { candidate in
                    let measured = await probe(
                        candidate, addressFamilyPreference: addressFamilyPreference, playbackURLs: playbackURLs,
                        rangeByteLength: adaptiveThroughputByteLength, timeout: throughputTimeout,
                        networkServiceType: networkServiceType)
                    guard var stage1 = stage1ByPreference[candidate] else { return measured }
                    guard measured.didSucceed else {
                        if measured.failureKind == .httpServerOrTimeout || measured.failureKind == .unknown {
                            stage1.throughputFailureDescription = measured.failureReason
                            return stage1
                        }
                        return measured
                    }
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
                    maxConcurrency: hasRealPlaybackURLs ? throughputConcurrency : latencyConcurrency,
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
        if prefixReader == nil {
            let sessionLease = SharedProbeURLSessionLease(
                session: SharedPlaybackTransport.makePlaybackCDNProbeSession(speedTest: true))
            defer { sessionLease.invalidate() }
            return await $prefixReader.withValue({ request, count, bare in
                try Task.checkCancellation()
                return try await sessionLease.read(request, limit: count, smallBareHostLimit: bare)
            }) {
                await buildSnapshot(addressFamilyPreference: addressFamilyPreference, playbackURLs: playbackURLs,
                    scope: scope, depth: depth, networkServiceType: networkServiceType, onProgress: onProgress)
            }
        }
        return await buildSnapshot(addressFamilyPreference: addressFamilyPreference, playbackURLs: playbackURLs,
            scope: scope, depth: depth, networkServiceType: networkServiceType, onProgress: onProgress)
    }
    private static func buildSnapshot(addressFamilyPreference: PlaybackNetworkAddressFamilyPreference,
        playbackURLs: [URL], scope: PlaybackCDNProbeScope, depth: PlaybackCDNProbeDepth,
        networkServiceType: NSURLRequest.NetworkServiceType,
        onProgress: (@Sendable (PlaybackCDNProbeResult) async -> Void)?) async -> PlaybackCDNProbeSnapshot {
        let r = await recommendedPreference(addressFamilyPreference: addressFamilyPreference,
            playbackURLs: playbackURLs, scope: scope, depth: depth, networkServiceType: networkServiceType,
            onProgress: onProgress)
        return PlaybackCDNProbeSnapshot(probedAt: Date(), recommendedPreference: r.preference, results: r.results)
    }
    static func sortedResults(_ results: [PlaybackCDNProbeResult]) -> [PlaybackCDNProbeResult] {
        func score(_ r: PlaybackCDNProbeResult) -> Double? {
            guard let elapsed = r.elapsedMilliseconds, let kbps = r.downloadKilobytesPerSecond,
                  kbps.isFinite, kbps >= 0 else { return nil }
            // Quantize independently; pairwise epsilon comparison is not transitive.
            return (Double(elapsed) - min(kbps / 64.0, 200.0)).rounded()
        }
        return results.sorted { lhs, rhs in
            if lhs.isActionableForPlaybackRecommendation != rhs.isActionableForPlaybackRecommendation {
                return lhs.isActionableForPlaybackRecommendation
            }
            if lhs.didSucceed != rhs.didSucceed { return lhs.didSucceed }
            if lhs.isActionableForPlaybackRecommendation && rhs.isActionableForPlaybackRecommendation {
                let ls=score(lhs), rs=score(rhs)
                if (ls != nil) != (rs != nil) { return ls != nil }
                if let ls, let rs {
                    if lhs.isThrottledThroughput != rhs.isThrottledThroughput { return !lhs.isThrottledThroughput }
                    if ls != rs { return ls < rs }
                }
            }
            switch (lhs.elapsedMilliseconds, rhs.elapsedMilliseconds) {
            case (let left?, let right?):
                if left != right { return left < right }
                return lhs.preference.rawValue < rhs.preference.rawValue
            case (.some, .none): return true
            case (.none, .some): return false
            case (.none, .none):
                if lhs.preference.title != rhs.preference.title { return lhs.preference.title < rhs.preference.title }
                return lhs.preference.rawValue < rhs.preference.rawValue
            }
        }
    }
    static func runBoundedProbes(candidates: [PlaybackCDNPreference], maxConcurrency: Int,
        operation: @escaping @Sendable (PlaybackCDNPreference) async -> PlaybackCDNProbeResult,
        onProgress: (@Sendable (PlaybackCDNProbeResult) async -> Void)? = nil) async -> [PlaybackCDNProbeResult] {
        guard !Task.isCancelled, !candidates.isEmpty else { return [] }
        let limit = max(1, min(maxConcurrency, candidates.count))
        return await withTaskGroup(of: PlaybackCDNProbeResult.self) { group in
            var nextIndex = 0
            while nextIndex < limit {
                let candidate = candidates[nextIndex]
                nextIndex += 1
                _ = group.addTaskUnlessCancelled(priority: .utility) { await operation(candidate) }
            }
            var results = [PlaybackCDNProbeResult]()
            results.reserveCapacity(candidates.count)
            for await result in group {
                guard !Task.isCancelled else { group.cancelAll(); break }
                results.append(result)
                if let onProgress { await onProgress(result) }
                guard !Task.isCancelled else { group.cancelAll(); break }
                if nextIndex < candidates.count {
                    let candidate = candidates[nextIndex]
                    nextIndex += 1
                    _ = group.addTaskUnlessCancelled(priority: .utility) { await operation(candidate) }
                }
            }
            return results
        }
    }
    private static func runStructuredRequestWithTimeout<Value: Sendable>(
        within nanoseconds: UInt64,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value? {
        guard nanoseconds > 0 else { return nil }
        try Task.checkCancellation()
        return try await withThrowingTaskGroup(of: Value?.self) { group in
            group.addTask {
                try Task.checkCancellation()
                return try await operation()
            }
            group.addTask {
                try await Task.sleep(nanoseconds: nanoseconds)
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { return nil }
            group.cancelAll()
            return first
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
        if let hostURL=URL(string:"https://"+host),!SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL(hostURL) {
            return PlaybackCDNProbeResult(preference:preference,elapsedMilliseconds:nil,didSucceed:false,
                errorDescription:"已按播放设置排除 MCDN",probeMode:defaultMode,isCandidateCompatible:false,failureKind:.offlineOrLocal)
        }
        guard let target = probeTarget(preference: preference, host: host, playbackURLs: playbackURLs) else {
            let reason = playbackURLs.isEmpty ? "没有可测速 Host"
                : (preference.requiresIntactSignedHost ? "当前视频未下发 Akamai 签名地址" : "当前视频未下发该 CDN 地址")
            return PlaybackCDNProbeResult(preference: preference, elapsedMilliseconds: nil, didSucceed: false,
                errorDescription: reason, addressFamily: addressFamilyPreference.requiredFamily,
                probeMode: defaultMode, isCandidateCompatible: playbackURLs.isEmpty, probedHost: host,
                failureKind: .offlineOrLocal)
        }
        let probeHost = target.url.host ?? host
        let start = ContinuousClock.now
        let deadline = start + .seconds(timeout)
        let authorizedBeforeDNS = await isAuthorized?() ?? true
        if Task.isCancelled || !authorizedBeforeDNS {
            return PlaybackCDNProbeResult(preference:preference,elapsedMilliseconds:nil,didSucceed:false,
                errorDescription:"测速已取消",probeMode:target.mode,failureKind:.cancelled)
        }
        if let requiredFamily = addressFamilyPreference.requiredFamily {
            do {
                let remaining = deadline - .now
                guard remaining > .zero else { throw URLError(.timedOut) }
                let dnsBudget = UInt64(max(0, remaining.components.seconds * 1_000_000_000
                    + remaining.components.attoseconds / 1_000_000_000))
                guard let families = try await PendingTaskDeadline.value(within: dnsBudget, operation: {
                    try await resolvedAddressFamilies(for: probeHost)
                }) else { throw URLError(.timedOut) }
                try Task.checkCancellation()
                guard families.contains(requiredFamily) else {
                    return PlaybackCDNProbeResult(preference: preference, elapsedMilliseconds: nil, didSucceed: false,
                        errorDescription: "未解析到 \(requiredFamily.title) 地址", addressFamily: nil,
                        probeMode: target.mode, probedHost: probeHost, failureKind: .offlineOrLocal)
                }
            } catch {
                let reason = (error as? DNSResolutionError)?.reasonDescription ?? networkFailureDescription(error)
                let elapsed = ContinuousClock.now - start
                return PlaybackCDNProbeResult(preference: preference,
                    elapsedMilliseconds: Int(elapsed.components.seconds * 1_000 + elapsed.components.attoseconds / 1_000_000_000_000_000),
                    didSucceed: false, errorDescription: reason, addressFamily: nil, probeMode: target.mode, probedHost: probeHost,
                    failureKind: classifyProbeFailureKind(error))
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
        request.httpShouldHandleCookies = false
        for (key,value) in SharedPlaybackTransport.playbackHeaders(referer: "https://www.bilibili.com/", cookieHeader: nil) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.setValue("https://www.bilibili.com", forHTTPHeaderField: "Origin")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        do {
            try Task.checkCancellation()
            if let isAuthorized, !(await isAuthorized()) { throw CancellationError() }
            let remaining = deadline - .now
            guard remaining > .zero else { throw URLError(.timedOut) }
            let requestBudget = UInt64(max(0, remaining.components.seconds * 1_000_000_000
                + remaining.components.attoseconds / 1_000_000_000))
            let bareLimit = target.mode == .bareHostFallback ? acceptedSmallBodyLimit : 0
            let capturedRequest = request
            let transferStart = ContinuousClock.now
            let sample = try await runStructuredRequestWithTimeout(within: requestBudget) {
                try Task.checkCancellation()
                if let prefixReader {
                    return try await prefixReader(capturedRequest,effectiveRangeBytes,bareLimit)
                }
#if os(macOS)
                throw CancellationError()
#else
                return try await PlaybackBoundedPrefixProbe.read(capturedRequest,limit:effectiveRangeBytes,smallBareHostLimit:bareLimit)
#endif
            }
            try Task.checkCancellation()
            guard let sample else { throw URLError(.timedOut) }
            try Task.checkCancellation()
            let now = ContinuousClock.now
            let elapsedDuration = now - start
            let elapsedSeconds = Double(elapsedDuration.components.seconds)
                + Double(elapsedDuration.components.attoseconds) / 1e18
            let transferDuration = now - transferStart
            let transferElapsedSeconds = Double(transferDuration.components.seconds)
                + Double(transferDuration.components.attoseconds) / 1e18
            let elapsed = Int(elapsedSeconds * 1000)
            let statusCode = sample.response.statusCode
            let didSucceed = sample.count > 0
            let throughputKBps = (didSucceed && target.mode == .realPlaybackURL
                    && effectiveRangeBytes >= minimumBytesForThroughputEstimate
                    && sample.count >= minimumBytesForThroughputEstimate)
                ? (Double(sample.count) / 1024.0) / max(transferElapsedSeconds, 0.005) : nil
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
            if let url = preference.matchingPlaybackURL(in: playbackURLs.filter { SharedCDNPlaybackProbeCandidates.isValidRealURL($0) && SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL($0) }) {
                return ProbeTarget(url: url, mode: .realPlaybackURL, hostWasRewritten: false, isWeakReference: false)
            }
            // A host substitution would send this signature to an undeclared endpoint.
            return nil
        }
        return URL(string: "https://\(host)\(probePath)").flatMap { url in
            guard SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL(url) else { return nil }
            return ProbeTarget(url: url, mode: .bareHostFallback, hostWasRewritten: false, isWeakReference: true)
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
        case .cannotConnectToHost:
            return .transportTransientFailure
        case .secureConnectionFailed, .serverCertificateUntrusted,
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
        if let authorized = PlaybackCDNProbeService.isAuthorized, !(await authorized()) { throw CancellationError() }
        let data = try await fetchPlayURL(video)
        try Task.checkCancellation()
        if let authorized = PlaybackCDNProbeService.isAuthorized, !(await authorized()) { throw CancellationError() }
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
