import Foundation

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
        return save(Array(records.prefix(100)), key: key)
    }

    func saveProgress(bvid: String, cid: Int, playbackID: UUID, elapsed: Double, duration: Double,
                      scope: BiliRequestAccountScope) -> Bool {
        guard let key = writeKey(for: scope) else { return false }
        var records = read(key)
        guard let index = records.firstIndex(where: { $0.id == bvid && $0.cid == cid && $0.playbackID == playbackID })
        else { return false }
        records[index].updateResume(elapsed: elapsed, duration: duration)
        return save(records, key: key)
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
        guard let data = defaults.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([MacHistoryEntry].self, from: data)) ?? []
    }

    private func save(_ records: [MacHistoryEntry], key: String) -> Bool {
        guard let data = try? JSONEncoder().encode(records) else { return false }
        defaults.set(data, forKey: key)
        return true
    }
}
