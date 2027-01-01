import Foundation

@MainActor
private final class MacLocalHistoryMemoryCache {
    static let shared = MacLocalHistoryMemoryCache()

    struct Key: Hashable {
        let defaultsID: ObjectIdentifier
        let storageKey: String
    }

    private var entriesByKey: [Key: [MacHistoryEntry]] = [:]
    private var pendingPersistTasks: [Key: Task<Void, Never>] = [:]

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

    func update(_ records: [MacHistoryEntry], for key: String, defaults: UserDefaults, immediate: Bool) -> Bool {
        let cacheKey = Key(defaultsID: ObjectIdentifier(defaults), storageKey: key)
        entriesByKey[cacheKey] = records
        if immediate || defaults !== UserDefaults.standard {
            pendingPersistTasks[cacheKey]?.cancel()
            pendingPersistTasks[cacheKey] = nil
            guard let data = try? JSONEncoder().encode(records) else { return false }
            defaults.set(data, forKey: key)
            return true
        }
        pendingPersistTasks[cacheKey]?.cancel()
        pendingPersistTasks[cacheKey] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self, let latest = self.entriesByKey[cacheKey] else { return }
            self.pendingPersistTasks[cacheKey] = nil
            if let data = try? JSONEncoder().encode(latest) {
                defaults.set(data, forKey: key)
            }
        }
        return true
    }

    func flush(defaults: UserDefaults) {
        let targetID = ObjectIdentifier(defaults)
        let matchingKeys = pendingPersistTasks.keys.filter { $0.defaultsID == targetID }
        for cacheKey in matchingKeys {
            pendingPersistTasks[cacheKey]?.cancel()
            pendingPersistTasks[cacheKey] = nil
            if let latest = entriesByKey[cacheKey], let data = try? JSONEncoder().encode(latest) {
                defaults.set(data, forKey: cacheKey.storageKey)
            }
        }
    }
}

@MainActor struct MacLocalHistory {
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

    func record(movie: Movie, cid: Int, playbackID: UUID, scope: BiliRequestAccountScope) -> Bool {
        guard let key = writeKey(for: scope) else { return false }
        var records = read(key)
        let prior = records.first { $0.id == movie.bvid && $0.cid == cid }
        records.removeAll { $0.id == movie.bvid }
        records.insert(.init(movie: movie, cid: cid, playbackID: playbackID, elapsed: prior?.elapsed,
                             duration: prior?.duration), at: 0)
        return save(Array(records.prefix(100)), key: key, immediate: true)
    }

    func saveProgress(bvid: String, cid: Int, playbackID: UUID, elapsed: Double, duration: Double,
                      scope: BiliRequestAccountScope, immediate: Bool = false) -> Bool {
        guard let key = writeKey(for: scope) else { return false }
        var records = read(key)
        guard let index = records.firstIndex(where: { $0.id == bvid && $0.cid == cid && $0.playbackID == playbackID })
        else { return false }
        records[index].updateResume(elapsed: elapsed, duration: duration)
        return save(records, key: key, immediate: immediate)
    }

    func flushPendingWrites() {
        MacLocalHistoryMemoryCache.shared.flush(defaults: defaults)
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

    private func save(_ records: [MacHistoryEntry], key: String, immediate: Bool) -> Bool {
        MacLocalHistoryMemoryCache.shared.update(records, for: key, defaults: defaults, immediate: immediate)
    }
}
