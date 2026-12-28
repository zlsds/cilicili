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

    private static func scopedStorageKey(base: String, accountScopeKey: String) -> String {
        "\(base).\(accountScopeKey)"
    }

    static func load(
        accountScopeKey: String,
        userDefaults: UserDefaults = .standard,
        storageKey: String = defaultStorageKey,
        now: Date = Date()
    ) -> (keys: WBIKeys, storedAt: Date)? {
        let resolvedKey = scopedStorageKey(base: storageKey, accountScopeKey: accountScopeKey)
        let data = userDefaults.data(forKey: resolvedKey) ?? userDefaults.data(forKey: storageKey)
        guard let data,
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
        let resolvedKey = scopedStorageKey(base: storageKey, accountScopeKey: accountScopeKey)
        userDefaults.set(data, forKey: resolvedKey)
    }

    static func clear(
        accountScopeKey: String? = nil,
        userDefaults: UserDefaults = .standard,
        storageKey: String = defaultStorageKey
    ) {
        if let accountScopeKey {
            userDefaults.removeObject(forKey: scopedStorageKey(base: storageKey, accountScopeKey: accountScopeKey))
            if let legacyData = userDefaults.data(forKey: storageKey),
               let legacyEntry = try? JSONDecoder().decode(StoredEntry.self, from: legacyData),
               legacyEntry.accountScopeKey == accountScopeKey {
                userDefaults.removeObject(forKey: storageKey)
            }
        } else {
            userDefaults.removeObject(forKey: storageKey)
        }
    }
}

// Independent opt-in trials. Release builds retain the existing behavior.
nonisolated enum MacStartupMetadataExperiment {
    static let viewportKey = "cc.bili.mac.startup.viewportEligibleDwell.v1"
    static let earlyAdmissionKey = "cc.bili.mac.startup.immediateAdmission.v1"
    static let pendingDetailKey = "cc.bili.mac.startup.pendingDetailReuse.v1"
    static func enabled(_ key:String,defaults:UserDefaults = .standard)->Bool {
#if DEBUG
        defaults.bool(forKey:key)
#else
        false
#endif
    }
}

/// Demand detail observations use the actual single request; no new
/// network request, owner, or cooldown bypass. Actual resume already has
/// macDetailRequestStartedMs in the startup tap ledger.
nonisolated enum MacDemandDetailPhase:String,CaseIterable,Sendable {
    case taskEntered="macDetailTaskEnteredMs"
    case requestBuilt="macDetailRequestBuiltMs"
    case riskEpochSynced="macDetailRiskEpochSyncedMs"
    case cooldownReturned="macDetailCooldownReturnedMs"
}
typealias MacDemandDetailObserver = @MainActor @Sendable (MacDemandDetailPhase,Double)->Void

#if DEBUG
/// One bounded diagnostic stream per visible-feed generation. Deduplication
/// prevents repeated geometry updates or repeated identical skips flooding logs.
nonisolated enum MacViewportStartupDecision:String,Hashable,Sendable {
    case appInactive,detailOpenOrLoading,hoverOwns,environmentBlocked
    case readyCoverageFull,fastScroll,noVisibleCandidate,readyOrBudgetBlocked
    case dwellScheduled,dwellElapsed,admitted,joined,coalescedReady,declined,ready,notReady
    case eligibilityLost,replaced,cancelled
}
nonisolated struct MacViewportStartupDiagnosticBudget {
    private struct Key:Hashable {
        let decision:MacViewportStartupDecision
        let bvid:String?
        let ticket:UUID?
    }
    private var generation:UUID?
    private var seen=Set<Key>()
    static let limit=32
    mutating func shouldEmit(generation:UUID,currentGeneration:UUID,decision:MacViewportStartupDecision,
        bvid:String?=nil,ticket:UUID?=nil)->Bool {
        guard generation==currentGeneration else{return false}
        if self.generation != generation {self.generation=generation;seen.removeAll(keepingCapacity:true)}
        guard seen.count<Self.limit else{return false}
        return seen.insert(.init(decision:decision,bvid:bvid,ticket:ticket)).inserted
    }
}
#endif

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

    /// Rank only eligible candidates, preserving the existing score and Top-2
    /// ceiling. No change to the rolling admission budget or pressure fences.
    static func eligibleTopTwo(candidates:[MacFeedPreloadCandidate],scrollState:MacFeedPreloadScrollState,
        now:TimeInterval,eligible:(String)->Bool)->[String] {
        let available=candidates.filter{eligible($0.bvid)}
        guard let first=selectTop1(candidates:available,scrollState:scrollState,minimumDwellSeconds:0,now:now) else{return []}
        let second=selectTop1(candidates:available.filter{$0.bvid != first.bvid},scrollState:scrollState,minimumDwellSeconds:0,now:now)
        return StableVisiblePreloadWindow.topTwo([first.bvid]+[second?.bvid].compactMap{$0})
    }

    static func remainingDwellNanoseconds(firstVisibleAt:TimeInterval,now:TimeInterval)->UInt64 {
        let required=Double(StableVisiblePreloadBudget.dwellNanoseconds)/1_000_000_000
        guard firstVisibleAt.isFinite,now.isFinite else{return StableVisiblePreloadBudget.dwellNanoseconds}
        return UInt64((max(0,required-max(0,now-firstVisibleAt))*1_000_000_000).rounded(.up))
    }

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
