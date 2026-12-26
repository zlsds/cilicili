import Foundation

// Raw recommendation metadata only. UI filtering is applied using live settings at
// consumption; caching filtered rows would incorrectly split/reuse requests on filter changes.
nonisolated struct SharedRelatedScope: Hashable, Sendable {
    let purpose: String
    let identity: String
    let credentialVersion: Int
    let guest: Bool
    let networkGeneration: UInt64
    let cacheable: Bool
}
nonisolated struct SharedRelatedKey: Hashable, Sendable {
    let scope: SharedRelatedScope
    let mediaID: String
}

actor SharedRelatedVideoBroker<Item: Sendable> {
    private struct Entry: Sendable { let items: [Item]; let date: Date }
    // onCancel marks synchronously, before its asynchronous actor cleanup. A
    // new force-retry must not attach to a previous force whose last caller
    // has already cancelled, even if the cleanup message is still queued.
    private nonisolated final class CancellationMark: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        func cancel() { lock.withLock { cancelled = true } }
        var isCancelled: Bool { lock.withLock { cancelled } }
    }
    private struct Waiter {
        let continuation: CheckedContinuation<[Item], Error>
        let cancellation: CancellationMark
    }
    private struct Pending {
        let task: Task<Void, Never>
        let forceRefresh: Bool
        var waiters: [UUID: Waiter]
    }
    private struct Epochs {
        // Only the current epoch may accept new waiters or update the cache.
        // Superseded epochs keep their existing callers, never their write right.
        var current: UUID?
        var works: [UUID: Pending] = [:]
    }
    private var cache: [SharedRelatedKey: Entry] = [:]
    private var pending: [SharedRelatedKey: Epochs] = [:]
    private let identity: @Sendable (Item) -> String
    private let now: @Sendable () -> Date
    private let maxAge: TimeInterval = 600
    static var freshTTL: TimeInterval { 90 }
    private let maximumEntries: Int
    init(maximumEntries: Int = 64, now: @escaping @Sendable () -> Date = { Date() },
        identity: @escaping @Sendable (Item) -> String) {
        self.maximumEntries = max(1, maximumEntries)
        self.now = now
        self.identity = identity
    }

    func cached(_ key: SharedRelatedKey, limit: Int? = nil) -> [Item]? {
        prune()
        guard key.scope.cacheable, let entry = cache[key], !entry.items.isEmpty else { return nil }
        return Self.limited(entry.items, limit)
    }
    func isFresh(_ key: SharedRelatedKey, maxAge: TimeInterval = 90) -> Bool {
        prune()
        guard key.scope.cacheable, let entry = cache[key], !entry.items.isEmpty else { return false }
        return now().timeIntervalSince(entry.date) <= maxAge
    }
    func fallback(scope: SharedRelatedScope, excluding mediaID: String, limit: Int? = nil) -> [Item] {
        prune()
        guard scope.cacheable else { return [] }
        var seen = Set<String>()
        let candidates = cache.filter { $0.key.scope == scope }.sorted(by: { $0.value.date > $1.value.date })
            .flatMap { entry in entry.value.items.filter { identity($0) != entry.key.mediaID } }
            .filter { let id = identity($0); return !id.isEmpty && id != mediaID && seen.insert(id).inserted }
        return Self.limited(Array(candidates.prefix(24)), limit)
    }

    func store(_ items: [Item], for key: SharedRelatedKey) {
        guard key.scope.cacheable, !key.mediaID.isEmpty else { return }
        let items = dedup(items)
        guard !items.isEmpty else { return }
        cache[key] = Entry(items: items, date: now())
        prune()
        if cache.count > maximumEntries {
            for key in cache.sorted(by: { $0.value.date < $1.value.date }).prefix(cache.count - maximumEntries).map(\.key) {
                cache.removeValue(forKey: key)
            }
        }
    }

    func load(_ key: SharedRelatedKey, forceRefresh: Bool = false, limit: Int? = nil,
        priority: TaskPriority = .utility, isCurrent: @escaping @Sendable () -> Bool,
        fetch: @escaping @Sendable () async throws -> [Item]) async throws -> [Item] {
        try Task.checkCancellation()
        guard isCurrent(), !key.mediaID.isEmpty else { throw CancellationError() }
        discardCancelledWaiters(for: key)
        if !forceRefresh, currentWork(for: key)?.forceRefresh != true,
            let items = cached(key, limit: limit) { return items }
        let waiter = UUID()
        let cancellation = CancellationMark()
        let items: [Item] = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled, !cancellation.isCancelled, isCurrent() else {
                    continuation.resume(throwing: CancellationError());return
                }
                discardCancelledWaiters(for: key)
                var epochs = pending[key] ?? Epochs()
                let entry = Waiter(continuation: continuation, cancellation: cancellation)
                if let owner = epochs.current, var work = epochs.works[owner],
                    !forceRefresh || work.forceRefresh {
                    // Ordinary loads join an active force refresh; simultaneous
                    // force requests join that refresh, never an ordinary epoch.
                    work.waiters[waiter] = entry
                    epochs.works[owner] = work
                    pending[key] = epochs
                    return
                }
                let owner = UUID()
                let task = Task(priority: priority) {
                    let outcome: Result<[Item], Error>
                    do {
                        let items = try await fetch()
                        try Task.checkCancellation()
                        guard isCurrent() else { throw CancellationError() }
                        outcome = .success(items)
                    } catch { outcome = .failure(error) }
                    self.finish(key, owner: owner, outcome: outcome, isCurrent: isCurrent)
                }
                epochs.current = owner
                epochs.works[owner] = Pending(task: task, forceRefresh: forceRefresh, waiters: [waiter: entry])
                pending[key] = epochs
            }
        } onCancel: {
            cancellation.cancel()
            Task { await self.cancelWaiter(key, waiter: waiter) }
        }
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
        return Self.limited(items, limit)
    }

    private func currentWork(for key: SharedRelatedKey) -> Pending? {
        guard let epochs = pending[key], let owner = epochs.current else { return nil }
        return epochs.works[owner]
    }
    private func saveEpochs(_ epochs: Epochs, for key: SharedRelatedKey) {
        pending[key] = epochs.works.isEmpty ? nil : epochs
    }
    private func finish(_ key: SharedRelatedKey, owner: UUID, outcome: Result<[Item], Error>,
        isCurrent: @Sendable () -> Bool) {
        discardCancelledWaiters(for: key)
        guard var epochs = pending[key], let work = epochs.works.removeValue(forKey: owner) else { return }
        let mayStore = epochs.current == owner
        if mayStore { epochs.current = nil }
        saveEpochs(epochs, for: key)
        switch outcome {
        case .success(let items) where isCurrent() && !Task.isCancelled:
            let result = dedup(items)
            if mayStore && work.waiters.values.contains(where: { !$0.cancellation.isCancelled }) {
                store(result, for: key)
            }
            for waiter in work.waiters.values {
                if waiter.cancellation.isCancelled { waiter.continuation.resume(throwing: CancellationError()) }
                else { waiter.continuation.resume(returning: result) }
            }
        case .success:
            for waiter in work.waiters.values { waiter.continuation.resume(throwing: CancellationError()) }
        case .failure(let error):
            for waiter in work.waiters.values {
                waiter.continuation.resume(throwing: waiter.cancellation.isCancelled ? CancellationError() : error)
            }
        }
    }
    private func discardCancelledWaiters(for key: SharedRelatedKey) {
        guard let epochs = pending[key] else { return }
        let cancelled = epochs.works.values.flatMap { work in
            work.waiters.compactMap { $0.value.cancellation.isCancelled ? $0.key : nil }
        }
        for waiter in cancelled { cancelWaiter(key, waiter: waiter) }
    }
    private func cancelWaiter(_ key: SharedRelatedKey, waiter: UUID) {
        guard var epochs = pending[key],
            let owner = epochs.works.first(where: { $0.value.waiters[waiter] != nil })?.key,
            var work = epochs.works[owner], let removed = work.waiters.removeValue(forKey: waiter) else { return }
        if work.waiters.isEmpty {
            epochs.works[owner] = nil
            if epochs.current == owner { epochs.current = nil }
            work.task.cancel()
        } else { epochs.works[owner] = work }
        saveEpochs(epochs, for: key)
        removed.continuation.resume(throwing: CancellationError())
    }
    /// User cache management must not cancel active callers or remove their
    /// authorization. New completed requests may populate this cache again.
    func clearReadyCache() { cache.removeAll() }
    func readyCacheCount() -> Int { prune(); return cache.count }
    func invalidate(mediaID: String? = nil) {
        let keys = pending.keys.filter { mediaID == nil || $0.mediaID == mediaID }
        for key in keys {
            guard let epochs = pending.removeValue(forKey: key) else { continue }
            for work in epochs.works.values {
                work.task.cancel()
                for waiter in work.waiters.values { waiter.continuation.resume(throwing: CancellationError()) }
            }
        }
        cache = mediaID.map { id in cache.filter { $0.key.mediaID != id } } ?? [:]
    }
    #if DEBUG
        func pendingWaiterCount(for key: SharedRelatedKey) -> Int {
            pending[key]?.works.values.reduce(0) { $0 + $1.waiters.count } ?? 0
        }
    #endif
    private func prune() {
        let date = now()
        cache = cache.filter { let age = date.timeIntervalSince($0.value.date); return age >= 0 && age < maxAge }
    }
    private func dedup(_ items: [Item]) -> [Item] {
        var seen = Set<String>()
        return items.filter { let id = identity($0).trimmingCharacters(in: .whitespacesAndNewlines);return !id.isEmpty && seen.insert(id).inserted }
    }
    private static func limited(_ items: [Item], _ limit: Int?) -> [Item] {
        guard let limit else { return items }
        return Array(items.prefix(max(0, limit)))
    }
}
