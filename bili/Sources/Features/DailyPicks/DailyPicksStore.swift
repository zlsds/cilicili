import Foundation
import UIKit

nonisolated struct DailyPicksPersistedState: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 6

    let schemaVersion: Int
    var snapshot: DailyPicksSnapshot?
    var poolCache: DailyPicksDailyPoolCache?
    var signalCache: DailyPicksSignalCache?
    var negativeFeedback: DailyPicksNegativeFeedback
    /// Active positive local preferences (e.g. user-pinned primary regions and custom boosted keywords).
    var userPreferences: DailyPicksUserPreferences
    /// Per-BVID point-in-time engagement snapshots retained up to 7 days for 24h growth measurement.
    var statSnapshots: [String: [DailyPicksStatSample]]
    /// Per-BVID real Bilibili video tags cached locally to minimize `/x/tag/archive/tags` traffic.
    var videoTagCache: [String: [String]]
    /// Rolling 90-day local history archive powering multi-week digest comparisons.
    var archivedHistorySignals: [DailyPicksSignalEntry]
    /// Archived completed natural-week reports (up to 12 most recent per account).
    var weeklyReports: [DailyPicksWeeklyReport]
    /// Most recently viewed completed weekKey (powers unread indicator when a new week finishes).
    var lastViewedWeeklyReportKey: String?
    /// Last 7 natural days of generated Daily Picks snapshots per account for revisit/archive browsing.
    var archivedDailySnapshots: [DailyPicksSnapshot]

    init(
        schemaVersion: Int = Self.currentSchemaVersion,
        snapshot: DailyPicksSnapshot? = nil,
        poolCache: DailyPicksDailyPoolCache? = nil,
        signalCache: DailyPicksSignalCache? = nil,
        negativeFeedback: DailyPicksNegativeFeedback = .empty,
        userPreferences: DailyPicksUserPreferences = .empty,
        statSnapshots: [String: [DailyPicksStatSample]] = [:],
        videoTagCache: [String: [String]] = [:],
        archivedHistorySignals: [DailyPicksSignalEntry] = [],
        weeklyReports: [DailyPicksWeeklyReport] = [],
        lastViewedWeeklyReportKey: String? = nil,
        archivedDailySnapshots: [DailyPicksSnapshot] = []
    ) {
        self.schemaVersion = schemaVersion
        self.snapshot = snapshot
        self.poolCache = poolCache
        self.signalCache = signalCache
        self.negativeFeedback = negativeFeedback
        self.userPreferences = userPreferences
        self.statSnapshots = statSnapshots
        self.videoTagCache = videoTagCache
        self.archivedHistorySignals = archivedHistorySignals
        self.weeklyReports = weeklyReports
        self.lastViewedWeeklyReportKey = lastViewedWeeklyReportKey
        self.archivedDailySnapshots = archivedDailySnapshots
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = (try? c.decode(Int.self, forKey: .schemaVersion)) ?? 1
        snapshot = try? c.decodeIfPresent(DailyPicksSnapshot.self, forKey: .snapshot)
        poolCache = try? c.decodeIfPresent(DailyPicksDailyPoolCache.self, forKey: .poolCache)
        signalCache = try? c.decodeIfPresent(DailyPicksSignalCache.self, forKey: .signalCache)
        negativeFeedback =
            (try? c.decodeIfPresent(DailyPicksNegativeFeedback.self, forKey: .negativeFeedback)) ?? .empty
        userPreferences =
            (try? c.decodeIfPresent(DailyPicksUserPreferences.self, forKey: .userPreferences)) ?? .empty
        statSnapshots =
            (try? c.decodeIfPresent([String: [DailyPicksStatSample]].self, forKey: .statSnapshots)) ?? [:]
        videoTagCache =
            (try? c.decodeIfPresent([String: [String]].self, forKey: .videoTagCache)) ?? [:]
        archivedHistorySignals =
            (try? c.decodeIfPresent([DailyPicksSignalEntry].self, forKey: .archivedHistorySignals)) ?? []
        weeklyReports =
            (try? c.decodeIfPresent([DailyPicksWeeklyReport].self, forKey: .weeklyReports)) ?? []
        lastViewedWeeklyReportKey =
            try? c.decodeIfPresent(String.self, forKey: .lastViewedWeeklyReportKey)
        archivedDailySnapshots =
            (try? c.decodeIfPresent([DailyPicksSnapshot].self, forKey: .archivedDailySnapshots)) ?? []
    }
}

/// Pure local JSON persistence for Daily Picks snapshots, same-day candidate pools, 6h personal signal cache,
/// 7-day engagement stat snapshots, real video tag cache, 90-day local history, 12-week digests, and negative feedback.
nonisolated final class DailyPicksDiskStore: @unchecked Sendable {
    static let shared = DailyPicksDiskStore(directoryURL: nil, writesSynchronously: false)
    static let maxTrackedStatBVIDs = 600
    static let maxCachedTagBVIDs = 400
    static let maxArchivedHistorySignals = 600
    static let maxArchivedDailySnapshotsPerAccount = 7
    static let statSnapshotRetentionSeconds: TimeInterval = 7 * 86_400
    static let historyArchiveRetentionSeconds: TimeInterval = 90 * 86_400
    static let minimumSampleSpacingSeconds: TimeInterval = 30 * 60

    static let globalPlaybackWriteDebounceSeconds: TimeInterval = 15.0
    static let defaultWriteDebounceSeconds: TimeInterval = 0.15

    private let directoryURL: URL
    private let fileName = "daily-picks-state-v1.json"
    private let historyFileName = "daily-picks-history-v2.json"
    private let writesSynchronously: Bool
    private let writeQueue = DispatchQueue(label: "cc.bili.dailyPicks.diskStore.write", qos: .utility)
    private let lock = NSLock()
    private var lastGlobalPlaybackByBVID: [String: (recordedAt: Date, completionRatio: Double)] = [:]
    private var cachedState: DailyPicksPersistedState?
    private var hasLoadedFromDisk = false
    private var cachedHistorySignals: [DailyPicksSignalEntry]?
    private var hasLoadedHistoryFromDisk = false
    private enum WriteScope { case history, state, clear }
    private var pendingWrite: WriteScope?
    private var hasPendingWrites: Bool { pendingWrite != nil }
    private var inFlightWriteCount = 0
    private var flushWorkItem: DispatchWorkItem?
    private var scheduledFlushDeadline: DispatchTime?
    private let beforeAsyncPersist: (@Sendable () -> Void)?
    private var hasPendingWeeklyReportReconciliation = false
    private var stateRevision: UInt64 = 0
    private var _diskDecodeCount = 0
    private var lifecycleObserverTokens: [NSObjectProtocol] = []

    init(
        directoryURL: URL? = nil,
        writesSynchronously: Bool? = nil,
        beforeAsyncPersist: (@Sendable () -> Void)? = nil
    ) {
        self.beforeAsyncPersist = beforeAsyncPersist
        if let directoryURL {
            self.directoryURL = directoryURL
        } else {
            let base =
                FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.directoryURL = base.appendingPathComponent("DailyPicks", isDirectory: true)
        }
        let syncWrites = writesSynchronously ?? (directoryURL != nil)
        self.writesSynchronously = syncWrites
        if !syncWrites {
            let center = NotificationCenter.default
            let resignToken = center.addObserver(
                forName: UIApplication.willResignActiveNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.flushPendingWrites()
            }
            let bgToken = center.addObserver(
                forName: UIApplication.didEnterBackgroundNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.flushPendingWrites()
            }
            lifecycleObserverTokens = [resignToken, bgToken]
        }
    }

    deinit {
        for token in lifecycleObserverTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    var currentRevision: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return stateRevision
    }

    var diskDecodeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _diskDecodeCount
    }

    var isStateLoadedInMemory: Bool {
        lock.lock()
        defer { lock.unlock() }
        return hasLoadedFromDisk
    }

    var prefersSynchronousHydration: Bool {
        writesSynchronously
    }

    func flushPendingWrites() {
        writeQueue.sync { drainPendingDiskWrite() }
    }

    func evictInMemoryCacheIfIdle() {
        lock.lock()
        defer { lock.unlock() }
        guard !hasPendingWrites, inFlightWriteCount == 0 else { return }
        cachedState = nil
        hasLoadedFromDisk = false
        cachedHistorySignals = nil
        hasLoadedHistoryFromDisk = false
    }

    func prewarmIfNeeded() {
        lock.lock()
        let alreadyLoaded = hasLoadedFromDisk
        lock.unlock()
        guard !alreadyLoaded else { return }
        writeQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            _ = self.loadStateUnlocked()
            self.lock.unlock()
        }
    }

    private var stateFileURL: URL {
        directoryURL.appendingPathComponent(fileName, isDirectory: false)
    }

    private var historyFileURL: URL {
        directoryURL.appendingPathComponent(historyFileName, isDirectory: false)
    }

    func loadState() -> DailyPicksPersistedState {
        lock.lock()
        defer { lock.unlock() }
        return loadStateUnlocked()
    }

    func loadSnapshot(forDayKey dayKey: String, accountMID: Int?, isSignedIn: Bool) -> DailyPicksSnapshot? {
        let state = loadState()
        guard let snapshot = state.snapshot,
            snapshot.dayKey == dayKey,
            snapshot.isSignedIn == isSignedIn,
            snapshot.accountMID == accountMID
        else {
            return nil
        }
        return snapshot
    }

    func loadPoolCache(forDayKey dayKey: String, accountMID: Int?, isSignedIn: Bool) -> DailyPicksDailyPoolCache? {
        let state = loadState()
        guard let cache = state.poolCache,
            cache.dayKey == dayKey,
            cache.isSignedIn == isSignedIn,
            cache.accountMID == accountMID
        else {
            return nil
        }
        return cache
    }

    func loadFreshSignalCache(
        accountMID: Int?,
        isSignedIn: Bool,
        now: Date = Date(),
        ttl: TimeInterval = DailyPicksSignalCache.defaultTTLSeconds
    ) -> DailyPicksSignalCache? {
        let state = loadState()
        guard let cache = state.signalCache,
            cache.isSignedIn == isSignedIn,
            cache.accountMID == accountMID,
            cache.isFresh(now: now, ttl: ttl)
        else {
            return nil
        }
        return cache
    }

    func loadNegativeFeedback() -> DailyPicksNegativeFeedback {
        loadState().negativeFeedback
    }

    func loadUserPreferences() -> DailyPicksUserPreferences {
        loadState().userPreferences
    }

    func loadStatSnapshots() -> [String: [DailyPicksStatSample]] {
        loadState().statSnapshots
    }

    func loadVideoTagCache() -> [String: [String]] {
        loadState().videoTagCache
    }

    func loadArchivedHistorySignals() -> [DailyPicksSignalEntry] {
        lock.lock()
        defer { lock.unlock() }
        return loadHistorySignalsUnlocked()
    }

    func loadArchivedDailySnapshots(accountMID: Int?, isSignedIn: Bool) -> [DailyPicksSnapshot] {
        loadState().archivedDailySnapshots
            .filter { $0.accountMID == accountMID && $0.isSignedIn == isSignedIn && !$0.isEmpty }
            .sorted { $0.dayKey > $1.dayKey }
    }

    @discardableResult
    func recordLocalWatchSignals(
        _ entries: [DailyPicksSignalEntry],
        accountMID: Int?,
        calendar: Calendar = .current,
        now: Date = Date()
    ) -> [DailyPicksWeeklyReport] {
        guard !entries.isEmpty else { return loadWeeklyReports(accountMID: accountMID) }
        return mergeHistoryAndReconcileWeeklyReports(
            incomingSignals: entries, accountMID: accountMID, calendar: calendar, now: now)
    }

    /// Throttled global playback reflow called whenever any video plays in the app (outside incognito mode),
    /// keeping local 90-day history, weekly viewing digests, and profile insights fresh in real time.
    func recordGlobalPlaybackProgress(
        video: DailyPicksStoredVideo,
        progress: TimeInterval,
        duration: TimeInterval?,
        accountMID: Int?,
        calendar: Calendar = .current,
        now: Date = Date()
    ) {
        let bvid = video.bvid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bvid.isEmpty, progress.isFinite, progress >= 3 else { return }
        let effectiveDuration = duration ?? video.duration.map(TimeInterval.init)
        let completionRatio: Double? = {
            guard let total = effectiveDuration, total > 0 else { return nil }
            return min(max(progress / total, 0), 1)
        }()
        let trackedRatio = completionRatio ?? 0.35

        lock.lock()
        if let prev = lastGlobalPlaybackByBVID[bvid],
            now.timeIntervalSince(prev.recordedAt) < 20,
            trackedRatio - prev.completionRatio < 0.15
        {
            lock.unlock()
            return
        }
        lastGlobalPlaybackByBVID[bvid] = (now, trackedRatio)
        if lastGlobalPlaybackByBVID.count > 200 {
            let cutoff = now.addingTimeInterval(-3600)
            lastGlobalPlaybackByBVID = lastGlobalPlaybackByBVID.filter { $0.value.recordedAt >= cutoff }
        }
        lock.unlock()

        let inferredRegion = DailyPicksRegion.resolve(tid: nil, tname: video.title)
        let entry = DailyPicksSignalEntry(
            bvid: bvid,
            aid: video.aid,
            title: video.title,
            ownerMID: video.ownerMID,
            ownerName: video.ownerName,
            tid: inferredRegion.id > 0 ? inferredRegion.id : nil,
            tname: inferredRegion.id > 0 ? inferredRegion.title : nil,
            duration: effectiveDuration.map { Int($0.rounded()) } ?? video.duration,
            timestamp: now,
            completionRatio: completionRatio,
            kind: .history)
        lock.lock()
        defer { lock.unlock() }
        let existingHistory = loadHistorySignalsUnlocked()
        let tagCache = hasLoadedFromDisk ? (cachedState?.videoTagCache ?? [:]) : [:]
        let mergedHistory = Self.mergeHistorySignals(
            existing: existingHistory,
            incoming: [entry],
            tagCache: tagCache,
            now: now)
        cachedHistorySignals = mergedHistory
        hasLoadedHistoryFromDisk = true
        if hasLoadedFromDisk {
            cachedState?.archivedHistorySignals = mergedHistory
        }
        hasPendingWeeklyReportReconciliation = true
        scheduleWriteUnlocked(.history, debounceInterval: Self.globalPlaybackWriteDebounceSeconds)
    }

    func loadWeeklyReports(accountMID: Int?) -> [DailyPicksWeeklyReport] {
        lock.lock()
        defer { lock.unlock() }
        var state = loadStateUnlocked()
        if hasPendingWeeklyReportReconciliation {
            reconcilePendingWeeklyReportsUnlocked(&state, accountMID: accountMID, now: Date())
        }
        return state.weeklyReports
            .filter { !$0.isInProgressPreview && $0.accountMID == accountMID }
            .sorted { $0.startDate > $1.startDate }
    }

    func hasUnreadWeeklyReport(accountMID: Int?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var state = loadStateUnlocked()
        if hasPendingWeeklyReportReconciliation {
            reconcilePendingWeeklyReportsUnlocked(&state, accountMID: accountMID, now: Date())
        }
        guard let latest = state.weeklyReports
            .filter({ !$0.isInProgressPreview && $0.accountMID == accountMID })
            .sorted(by: { $0.startDate > $1.startDate })
            .first
        else {
            return false
        }
        return state.lastViewedWeeklyReportKey != latest.weekKey
    }

    private func reconcilePendingWeeklyReportsUnlocked(
        _ state: inout DailyPicksPersistedState,
        accountMID: Int?,
        calendar: Calendar = .current,
        now: Date
    ) {
        hasPendingWeeklyReportReconciliation = false
        let reconciled = DailyPicksWeeklyReportBuilder.reconcileArchivedReports(
            existingReports: state.weeklyReports,
            signals: state.archivedHistorySignals,
            accountMID: accountMID,
            calendar: calendar,
            now: now)
        if reconciled != state.weeklyReports {
            state.weeklyReports = reconciled
            writeStateUnlocked(state)
        }
    }

    func markWeeklyReportViewed(weekKey: String) {
        lock.lock()
        defer { lock.unlock() }
        var state = loadStateUnlocked()
        guard state.lastViewedWeeklyReportKey != weekKey else { return }
        state.lastViewedWeeklyReportKey = weekKey
        writeStateUnlocked(state)
    }

    @discardableResult
    func mergeHistoryAndReconcileWeeklyReports(
        incomingSignals: [DailyPicksSignalEntry],
        accountMID: Int?,
        calendar: Calendar = .current,
        now: Date = Date(),
        writeDebounceInterval: TimeInterval = DailyPicksDiskStore.defaultWriteDebounceSeconds
    ) -> [DailyPicksWeeklyReport] {
        lock.lock()
        defer { lock.unlock() }
        var state = loadStateUnlocked()
        let mergedHistory = Self.mergeHistorySignals(
            existing: state.archivedHistorySignals,
            incoming: incomingSignals.filter { $0.kind == .history },
            tagCache: state.videoTagCache,
            now: now)
        state.archivedHistorySignals = mergedHistory
        cachedHistorySignals = mergedHistory
        hasLoadedHistoryFromDisk = true
        hasPendingWeeklyReportReconciliation = false

        let combinedForWeekly = mergedHistory + incomingSignals.filter { $0.kind == .following }
        let reconciled = DailyPicksWeeklyReportBuilder.reconcileArchivedReports(
            existingReports: state.weeklyReports,
            signals: combinedForWeekly,
            accountMID: accountMID,
            calendar: calendar,
            now: now)
        state.weeklyReports = reconciled
        writeStateUnlocked(state, debounceInterval: writeDebounceInterval)
        return reconciled
            .filter { !$0.isInProgressPreview && $0.accountMID == accountMID }
            .sorted { $0.startDate > $1.startDate }
    }

    /// Merges newly fetched candidate engagement stats into the 7-day rolling snapshot table.
    /// Keeps the earliest retained baseline plus the most recent sample per BVID so 24h deltas stay accurate.
    @discardableResult
    func recordStatSnapshots(
        from candidates: [DailyPicksCandidate],
        now: Date = Date()
    ) -> [String: [DailyPicksStatSample]] {
        lock.lock()
        defer { lock.unlock() }
        var state = loadStateUnlocked()
        let cutoff = now.addingTimeInterval(-Self.statSnapshotRetentionSeconds)

        var updated: [String: [DailyPicksStatSample]] = [:]
        for (bvid, samples) in state.statSnapshots {
            let valid = samples.filter { $0.capturedAt >= cutoff }.sorted { $0.capturedAt < $1.capturedAt }
            if !valid.isEmpty {
                updated[bvid] = valid
            }
        }

        for candidate in candidates {
            let bvid = candidate.bvid.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !bvid.isEmpty, let view = candidate.video.view, view > 0 else { continue }
            let sample = DailyPicksStatSample(
                bvid: bvid,
                capturedAt: now,
                view: view,
                favorite: max(candidate.video.favorite ?? 0, 0),
                reply: max(candidate.video.reply ?? 0, 0),
                coin: max(candidate.video.coin ?? 0, 0),
                like: max(candidate.video.like ?? 0, 0))
            var existing = updated[bvid] ?? []
            if let last = existing.last, now.timeIntervalSince(last.capturedAt) < Self.minimumSampleSpacingSeconds {
                if existing.count == 1 {
                    if sample.view > last.view || sample.favorite > last.favorite {
                        existing[0] = DailyPicksStatSample(
                            bvid: bvid, capturedAt: last.capturedAt,
                            view: max(last.view, sample.view), favorite: max(last.favorite, sample.favorite),
                            reply: max(last.reply, sample.reply), coin: max(last.coin, sample.coin),
                            like: max(last.like, sample.like))
                    }
                } else {
                    existing[existing.count - 1] = sample
                }
            } else {
                existing.append(sample)
                if existing.count > 4 {
                    existing = [existing[0]] + Array(existing.suffix(3))
                }
            }
            updated[bvid] = existing
        }

        if updated.count > Self.maxTrackedStatBVIDs {
            let kept = updated
                .sorted { lhs, rhs in
                    let lDate = lhs.value.last?.capturedAt ?? .distantPast
                    let rDate = rhs.value.last?.capturedAt ?? .distantPast
                    return lDate > rDate
                }
                .prefix(Self.maxTrackedStatBVIDs)
            updated = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        }

        state.statSnapshots = updated
        writeStateUnlocked(state)
        return updated
    }

    @discardableResult
    func mergeVideoTags(_ newEntries: [String: [String]]) -> [String: [String]] {
        lock.lock()
        defer { lock.unlock() }
        var state = loadStateUnlocked()
        guard !newEntries.isEmpty else { return state.videoTagCache }
        for (bvid, tags) in newEntries where !bvid.isEmpty && !tags.isEmpty {
            state.videoTagCache[bvid] = tags
        }
        if state.videoTagCache.count > Self.maxCachedTagBVIDs {
            let overflow = state.videoTagCache.count - Self.maxCachedTagBVIDs
            for key in state.videoTagCache.keys.sorted().prefix(overflow) {
                state.videoTagCache.removeValue(forKey: key)
            }
        }
        writeStateUnlocked(state)
        return state.videoTagCache
    }

    func exportBackupArchive(appVersion: String, now: Date = Date()) -> DailyPicksBackupArchive {
        lock.lock()
        defer { lock.unlock() }
        let state = loadStateUnlocked()
        return DailyPicksBackupArchive(
            exportedAt: now,
            appVersion: appVersion,
            negativeFeedback: state.negativeFeedback,
            userPreferences: state.userPreferences,
            statSnapshots: state.statSnapshots,
            videoTagCache: state.videoTagCache,
            archivedHistorySignals: state.archivedHistorySignals,
            weeklyReports: state.weeklyReports,
            lastViewedWeeklyReportKey: state.lastViewedWeeklyReportKey)
    }

    @discardableResult
    func importBackupArchive(_ archive: DailyPicksBackupArchive, now: Date = Date()) -> DailyPicksBackupImportSummary {
        lock.lock()
        defer { lock.unlock() }
        var state = loadStateUnlocked()

        // Merge negative feedback (dislikes + max weights).
        var mergedFeedback = state.negativeFeedback
        var seenDislikes = Set(mergedFeedback.dislikedBVIDs)
        for bvid in archive.negativeFeedback.dislikedBVIDs where seenDislikes.insert(bvid).inserted {
            mergedFeedback.dislikedBVIDs.append(bvid)
        }
        if mergedFeedback.dislikedBVIDs.count > DailyPicksNegativeFeedback.maxDislikedBVIDs {
            mergedFeedback.dislikedBVIDs = Array(mergedFeedback.dislikedBVIDs.prefix(DailyPicksNegativeFeedback.maxDislikedBVIDs))
        }
        for (rid, weight) in archive.negativeFeedback.penalizedRegionWeights {
            mergedFeedback.penalizedRegionWeights[rid] = max(mergedFeedback.penalizedRegionWeights[rid] ?? 0, weight)
        }
        for (mid, weight) in archive.negativeFeedback.penalizedOwnerWeights {
            mergedFeedback.penalizedOwnerWeights[mid] = max(mergedFeedback.penalizedOwnerWeights[mid] ?? 0, weight)
        }
        for (kw, weight) in archive.negativeFeedback.penalizedKeywordWeights {
            mergedFeedback.penalizedKeywordWeights[kw] = max(mergedFeedback.penalizedKeywordWeights[kw] ?? 0, weight)
        }
        state.negativeFeedback = mergedFeedback

        // Merge pinned regions and custom boosted keywords preserving existing order up to caps.
        var mergedPins = state.userPreferences.pinnedRegionIDs
        for regionID in archive.userPreferences.pinnedRegionIDs where !mergedPins.contains(regionID) {
            mergedPins.append(regionID)
        }
        var mergedKeywords = state.userPreferences.boostedKeywords
        for keyword in archive.userPreferences.boostedKeywords
        where !mergedKeywords.contains(where: { $0.lowercased() == keyword.lowercased() })
        {
            mergedKeywords.append(keyword)
        }
        state.userPreferences = DailyPicksUserPreferences(
            pinnedRegionIDs: mergedPins, boostedKeywords: mergedKeywords)

        // Merge video tags.
        for (bvid, tags) in archive.videoTagCache where !bvid.isEmpty && !tags.isEmpty {
            state.videoTagCache[bvid] = tags
        }
        if state.videoTagCache.count > Self.maxCachedTagBVIDs {
            let overflow = state.videoTagCache.count - Self.maxCachedTagBVIDs
            for key in state.videoTagCache.keys.sorted().prefix(overflow) {
                state.videoTagCache.removeValue(forKey: key)
            }
        }

        // Merge stat snapshots retaining recent 7 days.
        let statCutoff = now.addingTimeInterval(-Self.statSnapshotRetentionSeconds)
        for (bvid, incomingSamples) in archive.statSnapshots {
            let combined = ((state.statSnapshots[bvid] ?? []) + incomingSamples)
                .filter { $0.capturedAt >= statCutoff }
                .sorted { $0.capturedAt < $1.capturedAt }
            if !combined.isEmpty {
                state.statSnapshots[bvid] =
                    combined.count > 4 ? ([combined[0]] + Array(combined.suffix(3))) : combined
            }
        }

        // Merge 90-day history archive.
        state.archivedHistorySignals = Self.mergeHistorySignals(
            existing: state.archivedHistorySignals,
            incoming: archive.archivedHistorySignals,
            tagCache: state.videoTagCache,
            now: now)

        // Merge weekly reports keyed by (accountMID, weekKey).
        var reportMap: [String: DailyPicksWeeklyReport] = [:]
        for report in state.weeklyReports where !report.isInProgressPreview {
            reportMap["\(report.accountMID ?? 0)|\(report.weekKey)"] = report
        }
        for report in archive.weeklyReports where !report.isInProgressPreview {
            let key = "\(report.accountMID ?? 0)|\(report.weekKey)"
            if let existing = reportMap[key] {
                if report.generatedAt > existing.generatedAt || report.watchedVideoCount > existing.watchedVideoCount {
                    reportMap[key] = report
                }
            } else {
                reportMap[key] = report
            }
        }
        state.weeklyReports = reportMap.values.sorted { $0.startDate > $1.startDate }
        if state.lastViewedWeeklyReportKey == nil {
            state.lastViewedWeeklyReportKey = archive.lastViewedWeeklyReportKey
        }

        writeStateUnlocked(state)
        return DailyPicksBackupImportSummary(
            weeklyReportCount: state.weeklyReports.count,
            historySignalCount: state.archivedHistorySignals.count,
            snapshotBVIDCount: state.statSnapshots.count,
            tagBVIDCount: state.videoTagCache.count,
            negativeAdjustmentCount: state.negativeFeedback.totalAdjustmentCount)
    }

    func save(
        snapshot: DailyPicksSnapshot?,
        poolCache: DailyPicksDailyPoolCache?,
        signalCache: DailyPicksSignalCache? = nil,
        negativeFeedback: DailyPicksNegativeFeedback? = nil,
        userPreferences: DailyPicksUserPreferences? = nil,
        statSnapshots: [String: [DailyPicksStatSample]]? = nil,
        videoTagCache: [String: [String]]? = nil
    ) {
        lock.lock()
        defer { lock.unlock() }
        let existing = loadStateUnlocked()
        var updatedDailyArchives = existing.archivedDailySnapshots
        if let snapshot, !snapshot.isEmpty {
            updatedDailyArchives = Self.upsertArchivedDailySnapshot(snapshot, into: updatedDailyArchives)
        }
        let next = DailyPicksPersistedState(
            snapshot: snapshot,
            poolCache: poolCache,
            signalCache: signalCache ?? existing.signalCache,
            negativeFeedback: negativeFeedback ?? existing.negativeFeedback,
            userPreferences: userPreferences ?? existing.userPreferences,
            statSnapshots: statSnapshots ?? existing.statSnapshots,
            videoTagCache: videoTagCache ?? existing.videoTagCache,
            archivedHistorySignals: existing.archivedHistorySignals,
            weeklyReports: existing.weeklyReports,
            lastViewedWeeklyReportKey: existing.lastViewedWeeklyReportKey,
            archivedDailySnapshots: updatedDailyArchives)
        writeStateUnlocked(next)
    }

    func saveNegativeFeedback(_ feedback: DailyPicksNegativeFeedback) {
        lock.lock()
        defer { lock.unlock() }
        var existing = loadStateUnlocked()
        existing.negativeFeedback = feedback
        writeStateUnlocked(existing)
    }

    func saveUserPreferences(_ preferences: DailyPicksUserPreferences) {
        lock.lock()
        defer { lock.unlock() }
        var existing = loadStateUnlocked()
        existing.userPreferences = preferences
        writeStateUnlocked(existing)
    }

    func clearDailyCachesPreservingFeedback() {
        lock.lock()
        defer { lock.unlock() }
        let existing = loadStateUnlocked()
        writeStateUnlocked(
            DailyPicksPersistedState(
                negativeFeedback: existing.negativeFeedback,
                userPreferences: existing.userPreferences,
                statSnapshots: existing.statSnapshots,
                videoTagCache: existing.videoTagCache,
                archivedHistorySignals: existing.archivedHistorySignals,
                weeklyReports: existing.weeklyReports,
                lastViewedWeeklyReportKey: existing.lastViewedWeeklyReportKey,
                archivedDailySnapshots: existing.archivedDailySnapshots))
    }

    func clearAll() {
        lock.lock()
        cachedState = DailyPicksPersistedState()
        hasLoadedFromDisk = true
        cachedHistorySignals = []
        hasLoadedHistoryFromDisk = true
        hasPendingWeeklyReportReconciliation = false
        scheduleWriteUnlocked(.clear, debounceInterval: 0)
        lock.unlock()
    }

    private static func mergeHistorySignals(
        existing: [DailyPicksSignalEntry],
        incoming: [DailyPicksSignalEntry],
        tagCache: [String: [String]],
        now: Date
    ) -> [DailyPicksSignalEntry] {
        let cutoff = now.addingTimeInterval(-historyArchiveRetentionSeconds)
        var byKey: [String: DailyPicksSignalEntry] = [:]
        for item in (existing + incoming) where item.kind == .history && item.timestamp >= cutoff {
            let dayKey = DailyPicksDayKey.string(for: item.timestamp)
            let bvid = item.bvid?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let dedupKey = bvid.isEmpty ? "\(dayKey)|\(item.title)" : "\(dayKey)|\(bvid)"
            let enrichedTags =
                !item.tags.isEmpty ? item.tags : (!bvid.isEmpty ? (tagCache[bvid] ?? []) : [])
            let candidate = enrichedTags.isEmpty ? item : item.withTags(enrichedTags)
            if let prev = byKey[dedupKey] {
                let mergedCompletion: Double? = switch (prev.completionRatio, candidate.completionRatio) {
                case (let lhs?, let rhs?): max(lhs, rhs)
                case (let lhs?, nil): lhs
                case (nil, let rhs?): rhs
                case (nil, nil): nil
                }
                let mergedTags = !candidate.tags.isEmpty ? candidate.tags : prev.tags
                let newer = candidate.timestamp >= prev.timestamp ? candidate : prev
                let resolvedTID = (newer.tid ?? 0) > 0 ? newer.tid : (prev.tid ?? candidate.tid)
                let resolvedTName =
                    (newer.tname?.isEmpty == false) ? newer.tname : (prev.tname ?? candidate.tname)
                byKey[dedupKey] = DailyPicksSignalEntry(
                    bvid: newer.bvid, aid: newer.aid ?? prev.aid ?? candidate.aid, title: newer.title,
                    ownerMID: newer.ownerMID ?? prev.ownerMID ?? candidate.ownerMID,
                    ownerName: newer.ownerName ?? prev.ownerName ?? candidate.ownerName,
                    tid: resolvedTID, tname: resolvedTName,
                    duration: newer.duration ?? prev.duration ?? candidate.duration,
                    timestamp: max(prev.timestamp, candidate.timestamp),
                    completionRatio: mergedCompletion,
                    kind: .history,
                    tags: mergedTags)
            } else {
                byKey[dedupKey] = candidate
            }
        }
        return Array(
            byKey.values
                .sorted { $0.timestamp > $1.timestamp }
                .prefix(maxArchivedHistorySignals))
    }

    private static func upsertArchivedDailySnapshot(
        _ snapshot: DailyPicksSnapshot,
        into existing: [DailyPicksSnapshot]
    ) -> [DailyPicksSnapshot] {
        let sameAccount: (DailyPicksSnapshot) -> Bool = {
            $0.accountMID == snapshot.accountMID && $0.isSignedIn == snapshot.isSignedIn
        }
        var currentAccount = existing.filter { sameAccount($0) && $0.dayKey != snapshot.dayKey }
        currentAccount.append(snapshot)
        let keptCurrent = Array(
            currentAccount
                .sorted { $0.dayKey > $1.dayKey }
                .prefix(maxArchivedDailySnapshotsPerAccount))
        let others = existing.filter { !sameAccount($0) }
        return keptCurrent + others
    }

    private func loadHistorySignalsUnlocked() -> [DailyPicksSignalEntry] {
        if hasLoadedHistoryFromDisk {
            return cachedHistorySignals ?? []
        }
        if hasLoadedFromDisk {
            let loaded = cachedState?.archivedHistorySignals ?? []
            cachedHistorySignals = loaded
            hasLoadedHistoryFromDisk = true
            return loaded
        }
        if let data = try? Data(contentsOf: historyFileURL) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .secondsSince1970
            if let decoded = try? decoder.decode([DailyPicksSignalEntry].self, from: data) {
                cachedHistorySignals = decoded
                hasLoadedHistoryFromDisk = true
                return decoded
            }
        }
        if FileManager.default.fileExists(atPath: stateFileURL.path) {
            return loadStateUnlocked().archivedHistorySignals
        }
        cachedHistorySignals = []
        hasLoadedHistoryFromDisk = true
        return []
    }

    private func loadStateUnlocked() -> DailyPicksPersistedState {
        if hasLoadedFromDisk {
            if var state = cachedState {
                if hasLoadedHistoryFromDisk, let history = cachedHistorySignals {
                    state.archivedHistorySignals = history
                }
                return state
            }
            return DailyPicksPersistedState()
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        var decoded: DailyPicksPersistedState
        if let data = try? Data(contentsOf: stateFileURL) {
            _diskDecodeCount += 1
            if let parsed = try? decoder.decode(DailyPicksPersistedState.self, from: data),
                parsed.schemaVersion >= 1,
                parsed.schemaVersion <= DailyPicksPersistedState.currentSchemaVersion
            {
                decoded = parsed
            } else {
                decoded = DailyPicksPersistedState()
            }
        } else {
            decoded = DailyPicksPersistedState()
        }

        if hasLoadedHistoryFromDisk, let cachedHistory = cachedHistorySignals {
            decoded.archivedHistorySignals = cachedHistory
        } else if let historyData = try? Data(contentsOf: historyFileURL),
            let splitHistory = try? decoder.decode([DailyPicksSignalEntry].self, from: historyData)
        {
            decoded.archivedHistorySignals = splitHistory
            cachedHistorySignals = splitHistory
            hasLoadedHistoryFromDisk = true
        } else {
            cachedHistorySignals = decoded.archivedHistorySignals
            hasLoadedHistoryFromDisk = true
        }

        cachedState = decoded
        hasLoadedFromDisk = true
        return decoded
    }

    private func writeStateUnlocked(
        _ payload: DailyPicksPersistedState,
        debounceInterval: TimeInterval = DailyPicksDiskStore.defaultWriteDebounceSeconds
    ) {
        cachedState = payload
        hasLoadedFromDisk = true
        cachedHistorySignals = payload.archivedHistorySignals
        hasLoadedHistoryFromDisk = true
        scheduleWriteUnlocked(.state, debounceInterval: debounceInterval)
    }

    // One deadline and revision for both files. A history update must also carry any
    // pending full-state change (including a clear followed by fresh playback).
    private func scheduleWriteUnlocked(_ scope: WriteScope, debounceInterval: TimeInterval) {
        stateRevision &+= 1
        let revision = stateRevision
        pendingWrite = scope == .history && (pendingWrite == .state || pendingWrite == .clear) ? .state : scope
        if writesSynchronously {
            // Synchronous stores have no queued writers. The caller holds the store lock.
            let write = takePendingWriteUnlocked()
            write?()
            return
        }

        let target = DispatchTime.now() + max(debounceInterval, 0)
        let deadline = min(scheduledFlushDeadline ?? target, target)
        flushWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.drainPendingDiskWrite(revision: revision)
        }
        flushWorkItem = workItem
        scheduledFlushDeadline = deadline
        writeQueue.asyncAfter(deadline: deadline, execute: workItem)
    }

    private func takePendingWriteUnlocked() -> (() -> Void)? {
        guard let scope = pendingWrite else { return nil }
        pendingWrite = nil
        flushWorkItem?.cancel()
        flushWorkItem = nil
        scheduledFlushDeadline = nil
        // Snapshot at drain time, never when the delayed work was scheduled.
        switch scope {
        case .history:
            guard let history = cachedHistorySignals else { return nil }
            return { self.persistHistoryToDisk(history) }
        case .state:
            guard let state = cachedState else { return nil }
            return { self.persistPayloadToDisk(state) }
        case .clear:
            return {
                try? FileManager.default.removeItem(at: self.stateFileURL)
                try? FileManager.default.removeItem(at: self.historyFileURL)
            }
        }
    }

    private func drainPendingDiskWrite(revision: UInt64? = nil) {
        lock.lock()
        guard revision == nil || revision == stateRevision, let write = takePendingWriteUnlocked() else {
            lock.unlock()
            return
        }
        inFlightWriteCount += 1
        lock.unlock()
        defer {
            lock.lock()
            inFlightWriteCount -= 1
            lock.unlock()
        }
        beforeAsyncPersist?()
        write()
    }

    private func persistPayloadToDisk(_ payload: DailyPicksPersistedState) {
        do {
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .secondsSince1970
            let slimmed = Self.slimmedStateForDisk(payload)
            let data = try encoder.encode(slimmed)
            try data.write(to: stateFileURL, options: [.atomic])
            if !payload.archivedHistorySignals.isEmpty || FileManager.default.fileExists(atPath: historyFileURL.path) {
                let historyData = try encoder.encode(payload.archivedHistorySignals)
                try historyData.write(to: historyFileURL, options: [.atomic])
            }
        } catch {
            // Best-effort local cache write; never crash UI on disk errors.
        }
    }

    private func persistHistoryToDisk(_ history: [DailyPicksSignalEntry]) {
        do {
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .secondsSince1970
            let data = try encoder.encode(history)
            try data.write(to: historyFileURL, options: [.atomic])
        } catch {
            // Best-effort local cache write; never crash UI on disk errors.
        }
    }

    private static func slimmedStateForDisk(_ state: DailyPicksPersistedState) -> DailyPicksPersistedState {
        DailyPicksPersistedState(
            schemaVersion: state.schemaVersion,
            snapshot: state.snapshot.map(slimmedSnapshot),
            poolCache: state.poolCache.map(slimmedPoolCache),
            signalCache: state.signalCache,
            negativeFeedback: state.negativeFeedback,
            userPreferences: state.userPreferences,
            statSnapshots: state.statSnapshots,
            videoTagCache: state.videoTagCache,
            archivedHistorySignals: [],
            weeklyReports: state.weeklyReports,
            lastViewedWeeklyReportKey: state.lastViewedWeeklyReportKey,
            archivedDailySnapshots: state.archivedDailySnapshots.map(slimmedSnapshot))
    }

    private static func slimmedSnapshot(_ snapshot: DailyPicksSnapshot) -> DailyPicksSnapshot {
        DailyPicksSnapshot(
            dayKey: snapshot.dayKey,
            generatedAt: snapshot.generatedAt,
            batchIndex: snapshot.batchIndex,
            isSignedIn: snapshot.isSignedIn,
            accountMID: snapshot.accountMID,
            profileSummary: snapshot.profileSummary,
            todayPicks: snapshot.todayPicks.map(slimmedScoredVideo),
            growthPicks: snapshot.growthPicks.map(slimmedScoredVideo),
            hasMeasuredGrowthSnapshots: snapshot.hasMeasuredGrowthSnapshots,
            regionSections: snapshot.regionSections.map { section in
                DailyPicksSection(
                    regionID: section.regionID,
                    title: section.title,
                    systemImage: section.systemImage,
                    affinityScore: section.affinityScore,
                    isPinned: section.isPinned,
                    items: section.items.map(slimmedScoredVideo))
            },
            degradedSources: snapshot.degradedSources,
            shownBVIDsToday: snapshot.shownBVIDsToday,
            hasRemainingCandidates: snapshot.hasRemainingCandidates)
    }

    private static func slimmedPoolCache(_ pool: DailyPicksDailyPoolCache) -> DailyPicksDailyPoolCache {
        DailyPicksDailyPoolCache(
            dayKey: pool.dayKey,
            fetchedAt: pool.fetchedAt,
            isSignedIn: pool.isSignedIn,
            accountMID: pool.accountMID,
            signals: pool.signals,
            candidates: pool.candidates.map { candidate in
                DailyPicksCandidate(
                    video: slimmedStoredVideo(candidate.video),
                    tid: candidate.tid,
                    tname: candidate.tname,
                    sources: candidate.sources,
                    rankPosition: candidate.rankPosition,
                    weeklyIssueTitle: candidate.weeklyIssueTitle,
                    tags: candidate.tags)
            },
            degradedSources: pool.degradedSources)
    }

    private static func slimmedScoredVideo(_ scored: DailyPicksScoredVideo) -> DailyPicksScoredVideo {
        DailyPicksScoredVideo(
            video: slimmedStoredVideo(scored.video),
            primaryRegionID: scored.primaryRegionID,
            primaryRegionTitle: scored.primaryRegionTitle,
            score: scored.score,
            reasonText: scored.reasonText,
            sourceLabels: scored.sourceLabels,
            growthMetric: scored.growthMetric,
            scoreBreakdown: scored.scoreBreakdown)
    }

    private static func slimmedStoredVideo(_ video: DailyPicksStoredVideo) -> DailyPicksStoredVideo {
        guard video.desc != nil else { return video }
        let item = video.toVideoItem()
        return DailyPicksStoredVideo(
            video: VideoItem(
                bvid: item.bvid, aid: item.aid, title: item.title, pic: item.pic, desc: nil,
                duration: item.duration, pubdate: item.pubdate, owner: item.owner, stat: item.stat,
                cid: item.cid, pages: nil, dimension: nil, recommendReason: nil,
                isChargingExclusive: item.isChargingExclusive))
    }
}
