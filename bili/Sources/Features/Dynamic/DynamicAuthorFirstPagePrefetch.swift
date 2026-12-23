import Foundation
import UIKit

nonisolated enum DynamicAuthorPrefetchDirection: Equatable, Sendable {
    case forward
    case backward
}

/// Pure eligibility and neighbor selection policy for lightweight adjacent-author first-page JSON prefetch.
nonisolated enum DynamicAuthorFirstPagePrefetchPolicy {
    static let maxAdjacentCount = 2
    static let stabilityDelayNanoseconds: UInt64 = 160_000_000
    static let prefetchNetworkPriority: Float = URLSessionTask.lowPriority

    static func isEligible(
        isPhoneIdiom: Bool = true,
        isLoggedIn: Bool,
        feedKind: DynamicFeedKind,
        hostMID: Int?,
        isCurrentFirstPageLoaded: Bool,
        isRefreshing: Bool
    ) -> Bool {
        _ = isPhoneIdiom
        guard isLoggedIn, feedKind == .up, let hostMID, hostMID > 0 else {
            return false
        }
        return isCurrentFirstPageLoaded && !isRefreshing
    }

    static func inferredDirection(
        previousMID: Int?,
        nextMID: Int,
        entries: [DynamicFollowingEntry]
    ) -> DynamicAuthorPrefetchDirection {
        guard let previousMID, previousMID > 0, previousMID != nextMID,
            let previousIndex = entries.firstIndex(where: { $0.mid == previousMID }),
            let nextIndex = entries.firstIndex(where: { $0.mid == nextMID })
        else {
            return .forward
        }
        return nextIndex < previousIndex ? .backward : .forward
    }

    /// Selects at most two immediate visible neighbors of `selectedMID` (non-wrapping, no full-list scan).
    static func adjacentMIDs(
        for selectedMID: Int,
        entries: [DynamicFollowingEntry],
        preferredDirection: DynamicAuthorPrefetchDirection = .forward,
        excludingMIDs: Set<Int> = []
    ) -> [Int] {
        guard selectedMID > 0 else { return [] }
        let validEntries = entries.filter { $0.mid > 0 }
        guard let currentIndex = validEntries.firstIndex(where: { $0.mid == selectedMID }) else {
            return []
        }

        let neighborIndices: [Int] =
            switch preferredDirection {
            case .forward:
                [currentIndex + 1, currentIndex - 1]
            case .backward:
                [currentIndex - 1, currentIndex + 1]
            }

        var result: [Int] = []
        result.reserveCapacity(maxAdjacentCount)
        var seen = excludingMIDs
        seen.insert(selectedMID)
        for index in neighborIndices where validEntries.indices.contains(index) {
            let mid = validEntries[index].mid
            if seen.insert(mid).inserted {
                result.append(mid)
                if result.count >= maxAdjacentCount { break }
            }
        }
        return result
    }
}

/// Bounded, account-isolated, JSON-only first-page cache + in-flight request deduplicator for UP dynamic feeds.
/// Never triggers image/video preloading and never mutates unread/red-dot state.
actor DynamicAuthorFirstPagePrefetchCache {
    static let shared = DynamicAuthorFirstPagePrefetchCache()

    struct Key: Hashable, Sendable {
        let identityKey: String
        let hostMID: Int
    }

    private struct CacheEntry {
        let page: DynamicFeedData
        let cachedAt: Date
        var lastAccessedAt: Date
    }

    private struct InFlightEntry {
        let token: UUID
        let generation: UInt64
        let task: Task<DynamicFeedData, Error>
        var isBackgroundPrefetch: Bool
    }

    private let freshnessInterval: TimeInterval
    private let maximumEntryCount: Int
    private let now: @Sendable () -> Date
    private var entries: [Key: CacheEntry] = [:]
    private var inFlight: [Key: InFlightEntry] = [:]
    private var keyGeneration: [Key: UInt64] = [:]
    private var clearEpoch: UInt64 = 0
    private var accountClearEpoch: [String: UInt64] = [:]

    init(
        freshnessInterval: TimeInterval = 90,
        maximumEntryCount: Int = 12,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.freshnessInterval = max(freshnessInterval, 0)
        self.maximumEntryCount = max(maximumEntryCount, 1)
        self.now = now
    }

    func cachedPage(identityKey: String, hostMID: Int) -> DynamicFeedData? {
        guard !identityKey.isEmpty, hostMID > 0 else { return nil }
        let key = Key(identityKey: identityKey, hostMID: hostMID)
        guard var entry = entries[key] else { return nil }
        let current = now()
        guard current.timeIntervalSince(entry.cachedAt) < freshnessInterval else {
            entries.removeValue(forKey: key)
            return nil
        }
        entry.lastAccessedAt = current
        entries[key] = entry
        return entry.page
    }

    func page(api: BiliAPIClient, identityKey: String, hostMID: Int) async throws -> DynamicFeedData {
        let isIdentityValid: @Sendable () -> Bool = {
            let snapshot = api.dynamicFeedAuthSnapshot()
            return snapshot.isLoggedIn && snapshot.identityKey == identityKey
        }
        return try await page(identityKey: identityKey, hostMID: hostMID, isIdentityValid: isIdentityValid) {
            try await api.fetchDynamicFeed(
                kind: .up, hostMID: hostMID, expectedAccountIdentityKey: identityKey)
        }
    }

    func page(
        identityKey: String,
        hostMID: Int,
        isIdentityValid: @escaping @Sendable () -> Bool = { true },
        fetcher: @escaping @Sendable () async throws -> DynamicFeedData
    ) async throws -> DynamicFeedData {
        guard !identityKey.isEmpty, hostMID > 0 else {
            return try await fetcher()
        }
        guard isIdentityValid() else { throw CancellationError() }
        if let cached = cachedPage(identityKey: identityKey, hostMID: hostMID) {
            guard isIdentityValid() else { throw CancellationError() }
            return cached
        }
        let key = Key(identityKey: identityKey, hostMID: hostMID)
        let startClearEpoch = clearEpoch
        let startAccountEpoch = accountClearEpoch[identityKey, default: 0]

        if var existing = inFlight[key], !existing.task.isCancelled {
            existing.isBackgroundPrefetch = false
            inFlight[key] = existing
            let joinedGeneration = existing.generation
            let page = try await existing.task.value
            try Task.checkCancellation()
            guard isIdentityValid(),
                keyGeneration[key, default: 0] == joinedGeneration,
                clearEpoch == startClearEpoch,
                accountClearEpoch[identityKey, default: 0] == startAccountEpoch
            else {
                throw CancellationError()
            }
            return page
        }

        let token = UUID()
        let startGeneration = keyGeneration[key, default: 0]
        let task = Task<DynamicFeedData, Error> {
            guard isIdentityValid() else { throw CancellationError() }
            return try await fetcher()
        }
        inFlight[key] = InFlightEntry(
            token: token, generation: startGeneration, task: task, isBackgroundPrefetch: false)
        do {
            let page = try await task.value
            let canCommit =
                inFlight[key]?.token == token
                && keyGeneration[key, default: 0] == startGeneration
                && clearEpoch == startClearEpoch
                && accountClearEpoch[identityKey, default: 0] == startAccountEpoch
                && isIdentityValid()
            if inFlight[key]?.token == token {
                inFlight.removeValue(forKey: key)
            }
            guard canCommit else { throw CancellationError() }
            store(page, identityKey: identityKey, hostMID: hostMID)
            try Task.checkCancellation()
            return page
        } catch {
            if inFlight[key]?.token == token {
                inFlight.removeValue(forKey: key)
            }
            throw error
        }
    }

    func prefetch(api: BiliAPIClient, identityKey: String, hostMID: Int) async {
        let isIdentityValid: @Sendable () -> Bool = {
            let snapshot = api.dynamicFeedAuthSnapshot()
            return snapshot.isLoggedIn && snapshot.identityKey == identityKey
        }
        await prefetch(identityKey: identityKey, hostMID: hostMID, isIdentityValid: isIdentityValid) {
            try await api.fetchDynamicFeed(
                kind: .up, hostMID: hostMID,
                priority: DynamicAuthorFirstPagePrefetchPolicy.prefetchNetworkPriority,
                expectedAccountIdentityKey: identityKey)
        }
    }

    /// Quietly prefetches first-page JSON at low task + low network priority when not already cached or in flight.
    func prefetch(
        identityKey: String,
        hostMID: Int,
        isIdentityValid: @escaping @Sendable () -> Bool = { true },
        fetcher: @escaping @Sendable () async throws -> DynamicFeedData
    ) async {
        guard !identityKey.isEmpty, hostMID > 0, isIdentityValid() else { return }
        if cachedPage(identityKey: identityKey, hostMID: hostMID) != nil { return }
        let key = Key(identityKey: identityKey, hostMID: hostMID)
        if let existing = inFlight[key], !existing.task.isCancelled { return }

        let token = UUID()
        let startGeneration = keyGeneration[key, default: 0]
        let startClearEpoch = clearEpoch
        let startAccountEpoch = accountClearEpoch[identityKey, default: 0]
        let task = Task<DynamicFeedData, Error>(priority: .utility) {
            try Task.checkCancellation()
            guard isIdentityValid() else { throw CancellationError() }
            return try await fetcher()
        }
        inFlight[key] = InFlightEntry(
            token: token, generation: startGeneration, task: task, isBackgroundPrefetch: true)
        do {
            let page = try await task.value
            let canCommit =
                inFlight[key]?.token == token
                && keyGeneration[key, default: 0] == startGeneration
                && clearEpoch == startClearEpoch
                && accountClearEpoch[identityKey, default: 0] == startAccountEpoch
                && isIdentityValid()
            if inFlight[key]?.token == token {
                inFlight.removeValue(forKey: key)
            }
            if canCommit {
                store(page, identityKey: identityKey, hostMID: hostMID)
            }
        } catch {
            if inFlight[key]?.token == token {
                inFlight.removeValue(forKey: key)
            }
        }
    }

    /// Advances the key generation and cancels any prior in-flight request so an older prefetch can never
    /// overwrite a forced pull-to-refresh response.
    @discardableResult
    func beginForcedRefresh(identityKey: String, hostMID: Int) -> UInt64 {
        guard !identityKey.isEmpty, hostMID > 0 else { return 0 }
        let key = Key(identityKey: identityKey, hostMID: hostMID)
        let nextGeneration = keyGeneration[key, default: 0] &+ 1
        keyGeneration[key] = nextGeneration
        inFlight.removeValue(forKey: key)?.task.cancel()
        return nextGeneration
    }

    /// Stores a forced refresh response only if no newer refresh or account clear invalidated its generation.
    @discardableResult
    func completeForcedRefresh(
        _ page: DynamicFeedData,
        identityKey: String,
        hostMID: Int,
        generation: UInt64,
        isIdentityValid: @Sendable () -> Bool = { true }
    ) -> Bool {
        guard !identityKey.isEmpty, hostMID > 0, isIdentityValid() else { return false }
        let key = Key(identityKey: identityKey, hostMID: hostMID)
        guard keyGeneration[key, default: 0] == generation else { return false }
        store(page, identityKey: identityKey, hostMID: hostMID)
        return true
    }

    func store(_ page: DynamicFeedData, identityKey: String, hostMID: Int) {
        guard !identityKey.isEmpty, hostMID > 0 else { return }
        let key = Key(identityKey: identityKey, hostMID: hostMID)
        let current = now()
        entries[key] = CacheEntry(page: page, cachedAt: current, lastAccessedAt: current)
        evictOverflowIfNeeded()
    }

    func cancelPrefetches(keepingHostMID: Int? = nil) {
        let keysToCancel = inFlight.compactMap { key, entry -> Key? in
            guard entry.isBackgroundPrefetch, key.hostMID != keepingHostMID else { return nil }
            return key
        }
        for key in keysToCancel {
            inFlight.removeValue(forKey: key)?.task.cancel()
        }
    }

    func clear(forAccountIdentityKey identityKey: String) {
        guard !identityKey.isEmpty else { return }
        accountClearEpoch[identityKey, default: 0] &+= 1
        let inFlightKeys = inFlight.keys.filter { $0.identityKey == identityKey }
        for key in inFlightKeys {
            keyGeneration[key, default: 0] &+= 1
            inFlight.removeValue(forKey: key)?.task.cancel()
        }
        let cachedKeys = entries.keys.filter { $0.identityKey == identityKey }
        for key in cachedKeys {
            keyGeneration[key, default: 0] &+= 1
            entries.removeValue(forKey: key)
        }
    }

    func clearAll() {
        clearEpoch &+= 1
        for key in inFlight.keys {
            keyGeneration[key, default: 0] &+= 1
        }
        for entry in inFlight.values {
            entry.task.cancel()
        }
        inFlight.removeAll()
        entries.removeAll()
    }

    func inFlightCount() -> Int { inFlight.count }
    func cachedCount() -> Int { entries.count }

    private func evictOverflowIfNeeded() {
        while entries.count > maximumEntryCount {
            guard let oldestKey = entries.min(by: { $0.value.lastAccessedAt < $1.value.lastAccessedAt })?.key else {
                break
            }
            entries.removeValue(forKey: oldestKey)
        }
    }
}

@MainActor final class DynamicAuthorFirstPagePrefetchController {
    private let cache: DynamicAuthorFirstPagePrefetchCache
    private let stabilityDelayNanoseconds: UInt64
    private var debounceTask: Task<Void, Never>?
    private var activePrefetchTask: Task<Void, Never>?
    private var activeScheduleSignature: String?
    private var lastSelectedMID: Int?
    private var preferredDirection: DynamicAuthorPrefetchDirection = .forward

    init(
        cache: DynamicAuthorFirstPagePrefetchCache = .shared,
        stabilityDelayNanoseconds: UInt64 = DynamicAuthorFirstPagePrefetchPolicy.stabilityDelayNanoseconds
    ) {
        self.cache = cache
        self.stabilityDelayNanoseconds = stabilityDelayNanoseconds
    }

    deinit {
        debounceTask?.cancel()
        activePrefetchTask?.cancel()
    }

    func noteSelection(
        kind: DynamicFeedKind,
        hostMID: Int?,
        entries: [DynamicFollowingEntry]
    ) {
        debounceTask?.cancel()
        debounceTask = nil
        activePrefetchTask?.cancel()
        activePrefetchTask = nil
        activeScheduleSignature = nil

        if kind == .up, let hostMID, hostMID > 0 {
            preferredDirection = DynamicAuthorFirstPagePrefetchPolicy.inferredDirection(
                previousMID: lastSelectedMID, nextMID: hostMID, entries: entries)
            lastSelectedMID = hostMID
            let targetCache = cache
            Task { await targetCache.cancelPrefetches(keepingHostMID: hostMID) }
        } else {
            lastSelectedMID = nil
            preferredDirection = .forward
            let targetCache = cache
            Task { await targetCache.cancelPrefetches(keepingHostMID: nil) }
        }
    }

    func scheduleIfEligible(
        isPhoneIdiom: Bool = UIDevice.current.userInterfaceIdiom == .phone,
        isLoggedIn: Bool,
        accountIdentityKey: String,
        feedKind: DynamicFeedKind,
        hostMID: Int?,
        isCurrentFirstPageLoaded: Bool,
        isRefreshing: Bool,
        entries: [DynamicFollowingEntry],
        excludingMIDs: Set<Int> = [],
        api: BiliAPIClient
    ) {
        scheduleIfEligible(
            isPhoneIdiom: isPhoneIdiom,
            isLoggedIn: isLoggedIn,
            accountIdentityKey: accountIdentityKey,
            feedKind: feedKind,
            hostMID: hostMID,
            isCurrentFirstPageLoaded: isCurrentFirstPageLoaded,
            isRefreshing: isRefreshing,
            entries: entries,
            excludingMIDs: excludingMIDs,
            isIdentityValid: {
                let snapshot = api.dynamicFeedAuthSnapshot()
                return snapshot.isLoggedIn && snapshot.identityKey == accountIdentityKey
            },
            fetcher: { mid in
                try await api.fetchDynamicFeed(
                    kind: .up, hostMID: mid,
                    priority: DynamicAuthorFirstPagePrefetchPolicy.prefetchNetworkPriority,
                    expectedAccountIdentityKey: accountIdentityKey)
            })
    }

    func scheduleIfEligible(
        isPhoneIdiom: Bool = UIDevice.current.userInterfaceIdiom == .phone,
        isLoggedIn: Bool,
        accountIdentityKey: String,
        feedKind: DynamicFeedKind,
        hostMID: Int?,
        isCurrentFirstPageLoaded: Bool,
        isRefreshing: Bool,
        entries: [DynamicFollowingEntry],
        excludingMIDs: Set<Int> = [],
        isIdentityValid: @escaping @Sendable () -> Bool = { true },
        fetcher: @escaping @Sendable (Int) async throws -> DynamicFeedData
    ) {
        guard !accountIdentityKey.isEmpty,
            isIdentityValid(),
            DynamicAuthorFirstPagePrefetchPolicy.isEligible(
                isPhoneIdiom: isPhoneIdiom,
                isLoggedIn: isLoggedIn,
                feedKind: feedKind,
                hostMID: hostMID,
                isCurrentFirstPageLoaded: isCurrentFirstPageLoaded,
                isRefreshing: isRefreshing),
            let selectedMID = hostMID
        else {
            cancel(keepingHostMID: feedKind == .up ? hostMID : nil)
            return
        }

        let targetMIDs = DynamicAuthorFirstPagePrefetchPolicy.adjacentMIDs(
            for: selectedMID,
            entries: entries,
            preferredDirection: preferredDirection,
            excludingMIDs: excludingMIDs)
        let signature = "\(accountIdentityKey)|\(selectedMID)|\(targetMIDs.map(String.init).joined(separator: ","))"
        if activeScheduleSignature == signature, debounceTask != nil || activePrefetchTask != nil {
            return
        }
        debounceTask?.cancel()
        debounceTask = nil
        activePrefetchTask?.cancel()
        activePrefetchTask = nil
        activeScheduleSignature = nil
        guard !targetMIDs.isEmpty else { return }

        activeScheduleSignature = signature
        let delay = stabilityDelayNanoseconds
        let targetCache = cache
        debounceTask = Task { @MainActor [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: delay)
            }
            guard let self, !Task.isCancelled, isIdentityValid() else { return }
            self.debounceTask = nil
            self.activePrefetchTask = Task(priority: .utility) {
                await withTaskGroup(of: Void.self) { group in
                    for mid in targetMIDs {
                        guard !Task.isCancelled, isIdentityValid() else {
                            group.cancelAll()
                            break
                        }
                        group.addTask(priority: .utility) {
                            guard !Task.isCancelled, isIdentityValid() else { return }
                            await targetCache.prefetch(
                                identityKey: accountIdentityKey,
                                hostMID: mid,
                                isIdentityValid: isIdentityValid
                            ) {
                                try await fetcher(mid)
                            }
                        }
                    }
                }
                await MainActor.run { [weak self] in
                    if self?.activeScheduleSignature == signature {
                        self?.activePrefetchTask = nil
                        self?.activeScheduleSignature = nil
                    }
                }
            }
        }
    }

    func cancel(keepingHostMID: Int? = nil) {
        debounceTask?.cancel()
        debounceTask = nil
        activePrefetchTask?.cancel()
        activePrefetchTask = nil
        activeScheduleSignature = nil
        let targetCache = cache
        Task { await targetCache.cancelPrefetches(keepingHostMID: keepingHostMID) }
    }

    func resetForAccountChange(previousAccountIdentityKey: String?) {
        debounceTask?.cancel()
        debounceTask = nil
        activePrefetchTask?.cancel()
        activePrefetchTask = nil
        activeScheduleSignature = nil
        lastSelectedMID = nil
        preferredDirection = .forward
        let targetCache = cache
        Task {
            if let previousAccountIdentityKey, !previousAccountIdentityKey.isEmpty {
                await targetCache.clear(forAccountIdentityKey: previousAccountIdentityKey)
            } else {
                await targetCache.clearAll()
            }
        }
    }
}
