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

/// Native geometry adapter for passive visible candidates. Pointer hover/press
/// are explicit input edges; the shared mobile admission budget owns dwell.
nonisolated struct MacFeedPreloadCandidate: Equatable, Sendable {
    let bvid: String
    let visibleRatio: Double
    /// Normalized distance from viewport center (`0.0` = dead center, `1.0` = viewport edge).
    let centerDistanceNormalized: Double
    /// Signed vertical offset relative to viewport center (`> 0` below center, `< 0` above center).
    let signedCenterOffsetNormalized: Double
    let firstVisibleAt: TimeInterval
}

nonisolated struct MacFeedPreloadScrollState: Equatable, Sendable {
    /// Positive = scrolling down (content moving up), negative = scrolling up, `0` = settled.
    let velocityPointsPerSecond: Double
    let lastChangedAt: TimeInterval

    static let settled = MacFeedPreloadScrollState(velocityPointsPerSecond: 0, lastChangedAt: 0)
}

nonisolated struct MacFeedPreloadSelection: Equatable, Sendable {
    let bvid: String
    let score: Double
}

nonisolated enum MacFeedPreloadRanker {
    static let maximumScrollVelocityPointsPerSecond: Double = 420
    static let minimumVisibleRatio: Double = StableVisiblePreloadWindow.minimumVisibleRatio

    static func selectTop1(
        candidates: [MacFeedPreloadCandidate],
        scrollState: MacFeedPreloadScrollState,
        minimumDwellSeconds: TimeInterval,
        now: TimeInterval
    ) -> MacFeedPreloadSelection? {
        guard !candidates.isEmpty else { return nil }

        // Pause speculative visible selection during fast scrolling.
        guard abs(scrollState.velocityPointsPerSecond) <= maximumScrollVelocityPointsPerSecond else { return nil }

        // Closer to the viewport center, with a small look-ahead and bounded dwell bonus.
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
                    score: totalScore)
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

    func recordOpen(bvid: String, cacheOutcome: String,speculativeHit:Bool=true) -> MacPreloadTelemetrySnapshot {
        lock.withLock {
            switch cacheOutcome {
            case "ready":
                state.readyCount += 1
                if speculativeHit{state.top1ClickHitCount += 1}
            case "joined":
                state.joinedCount += 1
                if speculativeHit{state.top1ClickHitCount += 1}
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
