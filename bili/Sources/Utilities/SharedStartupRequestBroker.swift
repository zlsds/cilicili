import Foundation

/// Identity of a media request, never a display title, URL or serialized cache key.
/// nil CID is reserved for a desktop package that still must resolve authoritative detail.
nonisolated struct PlaybackRequestIdentity<Scope: Hashable & Sendable>: Hashable, Sendable {
    let bvid: String
    let cid: Int?
    let page: Int?
    let preferredQuality: Int?
    let codecPolicy: String
    let scope: Scope
    var isAdmissible: Bool { !bvid.isEmpty && (cid.map { $0 > 0 } ?? true) }

    init(bvid: String, cid: Int?, page: Int?, preferredQuality: Int?, codecPolicy: String, scope: Scope) {
        self.bvid = bvid
        self.cid = cid
        self.page = (page ?? 0) > 1 ? page : nil
        self.preferredQuality = preferredQuality
        self.codecPolicy = codecPolicy
        self.scope = scope
    }
}

/// Prepared media is specific to this request, target and preparation kind.
nonisolated struct PlaybackWarmupIdentity<Scope: Hashable & Sendable>: Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case startup(targetQuality: Int?, cdnKey: String, routePlanOnly: Bool, source: String)
        case variant(quality: Int, source: String)
        case seek(bucket: Int, quality: Int, source: String)
        case manual(quality: Int, source: String)
    }
    let request: PlaybackRequestIdentity<Scope>
    let kind: Kind
}
/// Both platforms keep this value inside their existing isolated owner (VideoPreloadCenter
/// or MainActor DesktopCatalog). No second actor hop between scope validation and mutation.
/// Each key has at most one pending owner; an older ready value can coexist until replaced.
nonisolated struct SharedStartupRequestBroker<Key: Hashable & Sendable, Result: Sendable, Value: Sendable, Failure: Error, Context: Sendable> {
    struct Pending: Sendable {
        let ownerID: UUID
        let task: Task<Result, Failure>
        let beganAt: Date
        fileprivate let order: UInt64
        var demand: Bool
        var context: Context?
    }
    struct Ready: Sendable {
        let ownerID: UUID
        let value: Value
        let date, expiresAt: Date

        init(ownerID: UUID = UUID(), value: Value, date: Date, expiresAt: Date) {
            self.ownerID = ownerID
            self.value = value
            self.date = date
            self.expiresAt = expiresAt
        }
        func isReusable(now: Date) -> Bool {
            PlayURLMediaExpiration.isReusable(expirationDate: expiresAt, now: now)
        }
        func receipt(key: Key) -> SharedPlaybackCacheReceipt<Key> {
            .init(key: key, ownerID: ownerID, expiresAt: expiresAt)
        }
    }
    enum Claim {
        case ready(Ready), pending(Pending), miss
    }
    private struct Record {
        var pending: Pending?
        var ready: Ready?
    }
    private var records: [Key: Record] = [:]
    private var sequence: UInt64 = 0

    var pendingKeys: [Key] { records.compactMap { $0.value.pending == nil ? nil : $0.key } }
    var readyEntries: [(key: Key, value: Ready)] {
        records.compactMap { key, record in record.ready.map { (key, $0) } }
    }
    var allKeys: [Key] { Array(records.keys) }

    func pending(for key: Key) -> Pending? { records[key]?.pending }
    func ready(for key: Key) -> Ready? { records[key]?.ready }
    func owns(_ key: Key, owner: UUID) -> Bool { records[key]?.pending?.ownerID == owner }

    mutating func start(key: Key, owner: UUID, task: Task<Result, Failure>, demand: Bool, beganAt: Date = Date(), context: Context? = nil) {
        removePending(key, cancel: true)
        sequence &+= 1
        var record = records[key] ?? Record()
        record.pending = Pending(ownerID: owner, task: task, beganAt: beganAt, order: sequence, demand: demand, context: context)
        records[key] = record
    }
    @discardableResult mutating func promote(_ key: Key) -> Bool {
        guard records[key]?.pending?.demand == false else { return false }
        records[key]?.pending?.demand = true
        return true
    }
    mutating func setContext(_ context: Context, for key: Key) {
        records[key]?.pending?.context = context
    }
    mutating func takeContext(for key: Key, owner: UUID) -> Context? {
        guard owns(key, owner: owner) else { return nil }
        let value = records[key]?.pending?.context
        records[key]?.pending?.context = nil
        return value
    }
    mutating func finish(_ key: Key, owner: UUID? = nil) {
        removePending(key, owner: owner, cancel: false)
    }
    mutating func cancel(_ key: Key) { removePending(key, cancel: true) }
    private mutating func removePending(_ key: Key, owner: UUID? = nil, cancel: Bool) {
        guard var record = records[key], let pending = record.pending,
              owner == nil || pending.ownerID == owner else { return }
        if cancel { pending.task.cancel() }
        record.pending = nil
        records[key] = record.ready == nil ? nil : record
    }
    mutating func cancelAllPending() {
        for key in pendingKeys { cancel(key) }
    }
    /// A cache prefetch must never evict an accepted request. If all owners
    /// are demand, admission declines and ordinary playback retains its direct API fallback.
    @discardableResult mutating func trimPendingForAdmission(capacity: Int) -> Bool {
        let limit = max(1, capacity)
        while pendingKeys.count >= limit {
            guard let oldest = records.filter({ $0.value.pending?.demand == false }).min(by: {
                ($0.value.pending?.order ?? 0) < ($1.value.pending?.order ?? 0)
            })?.key else { return false }
            cancel(oldest)
        }
        return true
    }
    mutating func store(_ value: Ready, for key: Key) {
        var record = records[key] ?? Record()
        record.ready = value
        records[key] = record
    }
    /// Pending completion publishes only for the owner that is still installed. Desktop
    /// detaches a claim first, so completion cannot repopulate the speculative slot.
    @discardableResult mutating func publish(_ value: Ready, for key: Key, owner: UUID, now: Date) -> Bool {
        guard owns(key, owner: owner), value.ownerID == owner else { return false }
        let reusable = value.isReusable(now: now)
        if reusable { store(value, for: key) }
        finish(key, owner: owner)
        return reusable
    }
    func eligible(_ key: Key, now: Date, maximumPendingAge: TimeInterval? = nil) -> Claim {
        if let ready = ready(for: key), ready.isReusable(now: now) { return .ready(ready) }
        if let pending = pending(for: key),
           maximumPendingAge.map({ now.timeIntervalSince(pending.beganAt) >= 0 && now.timeIntervalSince(pending.beganAt) <= $0 }) ?? true {
            return .pending(pending)
        }
        return .miss
    }
    /// Desktop claim transfers ownership, never leaves a cancellable speculative entry behind.
    mutating func claim(_ key: Key, now: Date, maximumPendingAge: TimeInterval? = nil) -> Claim {
        let result = eligible(key, now: now, maximumPendingAge: maximumPendingAge)
        let record = records.removeValue(forKey: key)
        if case .pending = result {} else { record?.pending?.task.cancel() }
        return result
    }
    mutating func removeReady(_ key: Key) {
        guard var record = records[key] else { return }
        record.ready = nil
        records[key] = record.pending == nil ? nil : record
    }
    mutating func clearReady() {
        for key in readyEntries.map(\.key) { removeReady(key) }
    }
    mutating func remove(_ key: Key) {
        cancel(key)
        removeReady(key)
    }
    mutating func trimReady(now: Date, ttl: TimeInterval, capacity: Int? = nil) {
        let cutoff = now.addingTimeInterval(-ttl)
        let candidates = readyEntries
        let fresh = candidates.filter { $0.value.date >= cutoff && $0.value.isReusable(now: now) }
        let kept = Set(fresh.count > (capacity ?? Int.max)
            ? fresh.sorted { $0.value.date > $1.value.date }.prefix(capacity ?? 0).map(\.key) : fresh.map(\.key))
        for (key, _) in candidates where !kept.contains(key) { removeReady(key) }
    }
}
