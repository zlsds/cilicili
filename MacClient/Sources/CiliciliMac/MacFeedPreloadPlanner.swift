import Foundation

/// Scoped persistent WBI key cache for Mac desktop parity with iOS `BiliAPIClient`.
/// Keys are partitioned by account identity (MID or guest) so accounts never share signing keys,
/// and freshness is always verified via `WBISigner.isKeyFresh`.
nonisolated enum MacPersistedWBIKeyStore {
    private struct StoredEntry: Codable {
        let imgKey: String
        let subKey: String
        let storedAt: Date
        let accountScopeKey: String
    }

    static let defaultStorageKey = "cc.bili.desktop.persisted-wbi-keys.v1"

    static func accountScopeKey(isLoggedIn: Bool, accountMID: Int?) -> String {
        if isLoggedIn, let mid = accountMID, mid > 0 {
            return "mid-\(mid)"
        }
        return "guest"
    }

    static func load(
        accountScopeKey: String,
        userDefaults: UserDefaults = .standard,
        storageKey: String = defaultStorageKey,
        now: Date = Date()
    ) -> (keys: WBIKeys, storedAt: Date)? {
        guard let data = userDefaults.data(forKey: storageKey),
              let entry = try? JSONDecoder().decode(StoredEntry.self, from: data),
              entry.accountScopeKey == accountScopeKey,
              entry.imgKey.count == 32,
              entry.subKey.count == 32,
              WBISigner.isKeyFresh(storedAt: entry.storedAt, now: now)
        else { return nil }
        return (WBIKeys(imgKey: entry.imgKey, subKey: entry.subKey), entry.storedAt)
    }

    static func save(
        keys: WBIKeys,
        storedAt: Date,
        accountScopeKey: String,
        userDefaults: UserDefaults = .standard,
        storageKey: String = defaultStorageKey
    ) {
        guard keys.imgKey.count == 32, keys.subKey.count == 32 else { return }
        let entry = StoredEntry(
            imgKey: keys.imgKey,
            subKey: keys.subKey,
            storedAt: storedAt,
            accountScopeKey: accountScopeKey)
        guard let data = try? JSONEncoder().encode(entry) else { return }
        userDefaults.set(data, forKey: storageKey)
    }

    static func clear(
        userDefaults: UserDefaults = .standard,
        storageKey: String = defaultStorageKey
    ) {
        userDefaults.removeObject(forKey: storageKey)
    }
}

/// Transparent, deterministic Top-1 visible/hover/press preload ranker for Mac Home and Dynamic feeds.
/// Reuses mobile `StartupSpeculationPolicy` and `StartupMediaPrefetchBudgetPolicy` without black-box heuristics.
nonisolated struct MacFeedPreloadCandidate: Equatable, Sendable {
    let bvid: String
    let visibleRatio: Double
    /// Normalized distance from viewport center (`0.0` = dead center, `1.0` = viewport edge).
    let centerDistanceNormalized: Double
    /// Signed vertical offset relative to viewport center (`> 0` below center, `< 0` above center).
    let signedCenterOffsetNormalized: Double
    let firstVisibleAt: TimeInterval
    let isHovered: Bool
    let isPressed: Bool
}

nonisolated struct MacFeedPreloadScrollState: Equatable, Sendable {
    /// Positive = scrolling down (content moving up), negative = scrolling up, `0` = settled.
    let velocityPointsPerSecond: Double
    let lastChangedAt: TimeInterval

    static let settled = MacFeedPreloadScrollState(velocityPointsPerSecond: 0, lastChangedAt: 0)
}

nonisolated struct MacFeedPreloadSelection: Equatable, Sendable {
    let bvid: String
    let intent: PlaybackEntryIntent
    let score: Double
    let reason: String
}

nonisolated enum MacFeedPreloadRanker {
    static let maximumScrollVelocityPointsPerSecond: Double = 420
    static let minimumVisibleRatio: Double = 0.55

    static func selectTop1(
        candidates: [MacFeedPreloadCandidate],
        scrollState: MacFeedPreloadScrollState,
        minimumDwellSeconds: TimeInterval,
        now: TimeInterval
    ) -> MacFeedPreloadSelection? {
        guard !candidates.isEmpty else { return nil }

        // 1. Explicit press always wins immediately (matches mobile TouchDown priority).
        if let pressed = candidates.first(where: \.isPressed) {
            return MacFeedPreloadSelection(
                bvid: pressed.bvid,
                intent: .pressedCandidate,
                score: 10_000,
                reason: "pressed")
        }

        // 2. Hover beats passive visible cards when scroll is not actively flinging.
        let isFastScrolling = abs(scrollState.velocityPointsPerSecond) > maximumScrollVelocityPointsPerSecond
        if !isFastScrolling, let hovered = candidates.first(where: \.isHovered) {
            let dwell = max(0, now - hovered.firstVisibleAt)
            return MacFeedPreloadSelection(
                bvid: hovered.bvid,
                intent: .visibleCandidate,
                score: 5_000 + min(dwell, 5.0),
                reason: "hover")
        }

        // 3. During fast scrolling, pause speculative visible selection to avoid churn.
        guard !isFastScrolling else { return nil }

        // 4. Transparent linear score for stably visible viewport cards:
        //    closer to viewport center + slight look-ahead in scroll direction + bounded dwell stability.
        var best: MacFeedPreloadSelection?
        for candidate in candidates {
            guard candidate.visibleRatio >= minimumVisibleRatio else { continue }
            let dwell = now - candidate.firstVisibleAt
            guard dwell >= minimumDwellSeconds else { continue }

            let clampedCenter = min(max(candidate.centerDistanceNormalized, 0), 1.5)
            let centerScore = (1.5 - clampedCenter) * 100.0
            let dwellBonus = min(dwell, 4.0) * 10.0
            let directionBonus: Double
            if scrollState.velocityPointsPerSecond > 20, candidate.signedCenterOffsetNormalized >= 0 {
                directionBonus = 12.0
            } else if scrollState.velocityPointsPerSecond < -20, candidate.signedCenterOffsetNormalized <= 0 {
                directionBonus = 12.0
            } else {
                directionBonus = 0
            }
            let totalScore = centerScore + dwellBonus + directionBonus
            if best == nil || totalScore > best!.score
                || (totalScore == best!.score && candidate.bvid < best!.bvid)
            {
                best = MacFeedPreloadSelection(
                    bvid: candidate.bvid,
                    intent: .visibleCandidate,
                    score: totalScore,
                    reason: "visibleTop1")
            }
        }
        return best
    }
}

/// Real instrumentation for Mac speculative preloading (no assumed hit-rate).
/// Tracks real admitted packages, ready publications, measured user-tap cache outcomes and cancellations.
nonisolated struct MacPreloadTelemetrySnapshot: Equatable, Sendable {
    var top1SelectedCount: Int = 0
    var top1ClickHitCount: Int = 0
    var readyCount: Int = 0
    var joinedCount: Int = 0
    var missCount: Int = 0
    var cancelledCount: Int = 0
    var readyPublishedCount: Int = 0

    var top1ClickHitRate: Double {
        let totalOpens = readyCount + joinedCount + missCount
        guard totalOpens > 0 else { return 0 }
        return Double(top1ClickHitCount) / Double(totalOpens)
    }

    var cancelRate: Double {
        guard top1SelectedCount > 0 else { return 0 }
        return Double(cancelledCount) / Double(top1SelectedCount)
    }
}

nonisolated final class MacPreloadTelemetry: @unchecked Sendable {
    static let shared = MacPreloadTelemetry()
    private let lock = NSLock()
    private var state = MacPreloadTelemetrySnapshot()

    func reset() {
        lock.withLock {
            state = MacPreloadTelemetrySnapshot()
        }
    }

    func recordTop1Selected(bvid: String) {
        lock.withLock { state.top1SelectedCount += 1 }
    }

    func recordReadyPublished() {
        lock.withLock { state.readyPublishedCount += 1 }
    }

    func recordCancelled(bvid: String) {
        lock.withLock { state.cancelledCount += 1 }
    }

    func recordOpen(bvid: String, cacheOutcome: String) -> MacPreloadTelemetrySnapshot {
        lock.withLock {
            switch cacheOutcome {
            case "ready":
                state.readyCount += 1
                state.top1ClickHitCount += 1
            case "joined":
                state.joinedCount += 1
                state.top1ClickHitCount += 1
            default:
                state.missCount += 1
            }
            return state
        }
    }

    func snapshot() -> MacPreloadTelemetrySnapshot {
        lock.withLock { state }
    }
}
