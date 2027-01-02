import Foundation
import os

private nonisolated final class MacLocalHistoryWriter: Sendable {
    private let queue = DispatchQueue(label: "cc.bili.local-history", qos: .utility)
    // Bind writes to the original defaults instance. Only this queue accesses it.
    private nonisolated(unsafe) let defaults: UserDefaults
    private let key: String
    private let state = OSAllocatedUnfairLock(initialState: (generation: UInt64(0), pending: false))

    init(defaults: UserDefaults, key: String) {
        self.defaults = defaults
        self.key = key
    }

    func write(_ records: [MacHistoryEntry], persistence: MacLocalHistory.Persistence) -> Bool {
        let generation = state.withLock {
            $0.generation &+= 1
            $0.pending = true
            return $0.generation
        }
        let work: @Sendable () -> Bool = { self.persist(records, generation: generation) }
        switch persistence {
        case .immediate:
            return queue.sync(execute: work)
        case .offMainImmediate:
            queue.async { _ = work() }
        case .debounced:
            queue.asyncAfter(deadline: .now() + .seconds(2)) { _ = work() }
        }
        return true
    }

    func flush(_ records: [MacHistoryEntry]) {
        guard let generation = state.withLock({ $0.pending ? $0.generation : nil }) else { return }
        queue.sync { _ = persist(records, generation: generation) }
    }

    private func persist(_ records: [MacHistoryEntry], generation: UInt64) -> Bool {
        guard state.withLock({ $0.pending && $0.generation == generation }) else { return false }
        defer { state.withLock { if $0.generation == generation { $0.pending = false } } }
        guard let data = try? JSONEncoder().encode(records),
              state.withLock({ $0.generation == generation })
        else { return false }
        defaults.set(data, forKey: key)
        return true
    }
}

@MainActor
private final class MacLocalHistoryMemoryCache {
    static let shared = MacLocalHistoryMemoryCache()

    struct Key: Hashable {
        let defaultsID: ObjectIdentifier
        let storageKey: String
    }

    private var entriesByKey: [Key: [MacHistoryEntry]] = [:]
    private var writers: [Key: MacLocalHistoryWriter] = [:]

    func entries(for key: String, defaults: UserDefaults) -> [MacHistoryEntry] {
        let cacheKey = Key(defaultsID: ObjectIdentifier(defaults), storageKey: key)
        if let cached = entriesByKey[cacheKey] {
            return cached
        }
        guard let data = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode([MacHistoryEntry].self, from: data)
        else {
            entriesByKey[cacheKey] = []
            return []
        }
        entriesByKey[cacheKey] = decoded
        return decoded
    }

    func update(
        _ records: [MacHistoryEntry], for key: String, defaults: UserDefaults,
        persistence: MacLocalHistory.Persistence
    ) -> Bool {
        let cacheKey = Key(defaultsID: ObjectIdentifier(defaults), storageKey: key)
        entriesByKey[cacheKey] = records
        if defaults !== UserDefaults.standard {
            guard let data = try? JSONEncoder().encode(records) else { return false }
            defaults.set(data, forKey: key)
            return true
        }
        let writer = writers[cacheKey] ?? MacLocalHistoryWriter(defaults: defaults, key: key)
        writers[cacheKey] = writer
        return writer.write(records, persistence: persistence)
    }

    func flush(defaults: UserDefaults) {
        let targetID = ObjectIdentifier(defaults)
        for (key, writer) in writers where key.defaultsID == targetID {
            if let latest = entriesByKey[key] {
                writer.flush(latest)
            }
        }
    }
}

@MainActor struct MacLocalHistory {
    nonisolated enum Persistence {
        case immediate
        case offMainImmediate
        case debounced
    }

    private let catalog: DesktopCatalog
    private let defaults: UserDefaults

    init(catalog: DesktopCatalog, defaults: UserDefaults = .standard) {
        self.catalog = catalog
        self.defaults = defaults
    }

    var entries: [MacHistoryEntry] {
        read(key(for: catalog.snapshot(.historyRead).accountMID))
    }

    var writeScope: BiliRequestAccountScope? {
        guard !defaults.bool(forKey: CiliPrivacyStorage.incognito) else { return nil }
        let scope = catalog.requestScope(.historyWrite)
        let auth = scope.credential
        guard auth.isPurposeEnabled, auth.isLoggedIn, let mid = auth.accountMID, mid > 0 else { return nil }
        return scope
    }

    func record(
        movie: Movie, cid: Int, playbackID: UUID, scope: BiliRequestAccountScope,
        persistence: Persistence = .offMainImmediate
    ) -> Bool {
        guard let key = writeKey(for: scope) else { return false }
        var records = read(key)
        let prior = records.first { $0.id == movie.bvid && $0.cid == cid }
        records.removeAll { $0.id == movie.bvid }
        records.insert(.init(movie: movie, cid: cid, playbackID: playbackID, elapsed: prior?.elapsed,
                             duration: prior?.duration), at: 0)
        return save(Array(records.prefix(100)), key: key, persistence: persistence)
    }

    func saveProgress(bvid: String, cid: Int, playbackID: UUID, elapsed: Double, duration: Double,
                      scope: BiliRequestAccountScope, persistence: Persistence = .debounced) -> Bool {
        guard let key = writeKey(for: scope) else { return false }
        var records = read(key)
        guard let index = records.firstIndex(where: { $0.id == bvid && $0.cid == cid && $0.playbackID == playbackID })
        else { return false }
        records[index].updateResume(elapsed: elapsed, duration: duration)
        return save(records, key: key, persistence: persistence)
    }

    func flushPendingWrites() {
        MacLocalHistoryMemoryCache.shared.flush(defaults: defaults)
    }

    static func flushStandardPendingWrites() {
        MacLocalHistoryMemoryCache.shared.flush(defaults: .standard)
    }

    private func writeKey(for scope: BiliRequestAccountScope) -> String? {
        guard scope == writeScope, let mid = scope.credential.accountMID else { return nil }
        return key(for: mid)
    }

    private func key(for mid: Int?) -> String {
        // v3 keys identify the owner by MID, even when the playback role selected it.
        "mac.viewingHistory.v3." + (mid.map(String.init) ?? "guest")
    }

    private func read(_ key: String) -> [MacHistoryEntry] {
        MacLocalHistoryMemoryCache.shared.entries(for: key, defaults: defaults)
    }

    private func save(_ records: [MacHistoryEntry], key: String, persistence: Persistence) -> Bool {
        MacLocalHistoryMemoryCache.shared.update(records, for: key, defaults: defaults, persistence: persistence)
    }
}
