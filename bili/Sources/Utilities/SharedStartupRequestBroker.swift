import Foundation
import os

/// Per-process ordering of admitted cache writes. Wall timestamps are solely
/// freshness/expiry evidence; completion order must not reorder requests.
nonisolated enum SharedStartupCacheWriteOrder {
    private static let counter = OSAllocatedUnfairLock(initialState: UInt64(0))
    static func next() -> UInt64 { counter.withLock { value in value &+= 1; return value } }
}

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
/// Retention class is independent of request provenance: a prediction that
/// actually served a committed open becomes opened without changing its receipt.
nonisolated enum StartupReadyRetentionClass:String,Sendable {
    case other, unopenedPrediction, openedStartup
    static let predictionCapacity=2
    static let openedCapacity=3
}
nonisolated enum StartupReadyEvictionReason:String,Sendable {
    case ttl, expirySafetyMargin, predictionCapacity, openedCapacity, globalCapacity
}
/// Both platforms keep this value inside their existing isolated owner (VideoPreloadCenter
/// or MainActor DesktopCatalog). No second actor hop between scope validation and mutation.
/// Each key has at most one pending owner; an older ready value can coexist until replaced.
nonisolated struct SharedStartupRequestBroker<Key: Hashable & Sendable, Result: Sendable, Value: Sendable, Failure: Error, Context: Sendable> {
    struct Pending: Sendable {
        let ownerID: UUID
        let task: Task<Result, Failure>
        let beganAt: Date
        let admissionOrder: UInt64
        var demand: Bool
        var context: Context?
    }
    struct Ready: Sendable {
        let ownerID: UUID
        let value: Value
        let date, expiresAt: Date
        let retentionClass:StartupReadyRetentionClass
        // Actual application recency is separate from immutable request freshness.
        let openedAt:Date?
        let admissionOrder: UInt64?

        init(ownerID: UUID = UUID(), value: Value, date: Date, expiresAt: Date, retentionClass:StartupReadyRetentionClass = .other,openedAt:Date?=nil,
            admissionOrder: UInt64? = nil) {
            self.ownerID = ownerID
            self.value = value
            self.date = date
            self.expiresAt = expiresAt
            self.retentionClass=retentionClass
            self.openedAt=retentionClass == .openedStartup ? openedAt ?? date:nil
            self.admissionOrder = admissionOrder
        }
        func assigningOrder(_ order: UInt64) -> Self {
            .init(ownerID:ownerID,value:value,date:date,expiresAt:expiresAt,retentionClass:retentionClass,openedAt:openedAt,admissionOrder:order)
        }
        func markingOpened(at now:Date)->Self{
            .init(ownerID:ownerID,value:value,date:date,expiresAt:expiresAt,retentionClass:.openedStartup,openedAt:now,admissionOrder:admissionOrder)
        }
        func isReusable(now: Date) -> Bool {
            PlayURLMediaExpiration.isReusable(expirationDate: expiresAt, now: now)
        }
        func receipt(key: Key) -> SharedPlaybackCacheReceipt<Key> {
            .init(key: key, ownerID: ownerID, expiresAt: expiresAt)
        }
        func freshnessFailure(now: Date, otherTTL: TimeInterval) -> StartupReadyEvictionReason? {
            let ttl = retentionClass == .other ? otherTTL : StartupSpeculationPolicy.readyTTL
            let age = now.timeIntervalSince(date)
            guard age >= 0, age <= ttl else { return .ttl }
            return isReusable(now: now) ? nil : .expirySafetyMargin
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
        var record = records[key] ?? Record()
        record.pending = Pending(ownerID: owner, task: task, beganAt: beganAt,
            admissionOrder: SharedStartupCacheWriteOrder.next(), demand: demand, context: context)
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
                ($0.value.pending?.admissionOrder ?? 0) < ($1.value.pending?.admissionOrder ?? 0)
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
    /// A response keeps its admission order, owner and timestamps. The primary
    /// key must still be writable; a newer response may protect an optional alias
    /// without preventing this response's disjoint exact-quality key from being
    /// stored. The whole decision and mutation happen in one owner turn.
    @discardableResult mutating func storeFreshReady(_ value: Ready, for keys: [Key],
        now: Date, otherTTL: TimeInterval = .infinity) -> Bool {
        guard let primary = keys.first, value.freshnessFailure(now: now, otherTTL: otherTTL) == nil else { return false }
        let sameOwner = readyEntries.filter { $0.value.ownerID == value.ownerID }
        let knownOrder = sameOwner.compactMap { $0.value.admissionOrder }.first
        guard sameOwner.allSatisfy({ $0.value.date == value.date && $0.value.expiresAt == value.expiresAt
            && ($0.value.admissionOrder == nil || $0.value.admissionOrder == knownOrder) }),
            knownOrder == nil || value.admissionOrder == nil || knownOrder == value.admissionOrder else { return false }
        let order = value.admissionOrder ?? knownOrder ?? SharedStartupCacheWriteOrder.next()
        guard !readyEntries.contains(where: { $0.value.ownerID != value.ownerID && $0.value.admissionOrder == order }) else { return false }
        let ordered = value.assigningOrder(order)
        func canWrite(_ key: Key) -> Bool {
            guard let existing = ready(for: key) else { return true }
            if existing.ownerID == ordered.ownerID { return true } // immutable identity proved above
            if let current = existing.admissionOrder { return current < order }
            // Only legacy raw stores have no order. Never use equality as evidence
            // that an unordered different owner is older.
            return existing.date < ordered.date
        }
        guard canWrite(primary) else { return false }
        let writable = Set(keys.filter(canWrite))
        for key in writable { store(ordered, for: key) }
        return true
    }
    /// A pending completion must use the original admission order, irrespective
    /// of which quality alias completed first or how long the network took.
    @discardableResult mutating func publish(_ value: Ready, for key: Key, owner: UUID, now: Date,
        aliases: [Key] = [], otherTTL: TimeInterval = .infinity) -> Bool {
        guard let pending = pending(for: key), pending.ownerID == owner, value.ownerID == owner,
            value.admissionOrder == nil || value.admissionOrder == pending.admissionOrder else { return false }
        let published = storeFreshReady(value.assigningOrder(pending.admissionOrder),
            for: [key] + aliases, now: now, otherTTL: otherTTL)
        finish(key, owner: owner)
        return published
    }
    /// A warm-only hit can preserve an already proved exact-quality alias, but
    /// must never refresh or overwrite an existing/waiting owner for that key.
    @discardableResult mutating func addReadyAlias(_ alias: Key, from receipt: SharedPlaybackCacheReceipt<Key>,
        now: Date, otherTTL: TimeInterval = .infinity, matches: (Key, Key) -> Bool) -> Bool {
        guard alias != receipt.key, pending(for: alias) == nil, ready(for: alias) == nil,
            matches(receipt.key, alias), let source = reopenReady(receipt, now: now, otherTTL: otherTTL) else { return false }
        return storeFreshReady(source, for: [alias], now: now, otherTTL: otherTTL)
    }
    func freshReady(for key: Key, now: Date, otherTTL: TimeInterval = .infinity) -> Ready? {
        guard let value = ready(for: key), value.freshnessFailure(now: now, otherTTL: otherTTL) == nil else { return nil }
        return value
    }
    /// Reopen only the original immutable response, never another alias/owner/expiry.
    func reopenReady(_ receipt: SharedPlaybackCacheReceipt<Key>, now: Date,
        otherTTL: TimeInterval = .infinity) -> Ready? {
        guard let entry = freshReady(for: receipt.key, now: now, otherTTL: otherTTL),
              receipt.canReopen(current: entry.receipt(key: receipt.key), expected: receipt.key, now: now) else { return nil }
        return entry
    }
    func eligible(_ key: Key, now: Date, maximumPendingAge: TimeInterval? = nil) -> Claim {
        if let ready = freshReady(for: key, now: now) { return .ready(ready) }
        if let pending = pending(for: key),
           maximumPendingAge.map({ now.timeIntervalSince(pending.beganAt) >= 0 && now.timeIntervalSince(pending.beganAt) <= $0 }) ?? true {
            return .pending(pending)
        }
        return .miss
    }
    /// Mutable in-flight and not-yet-opened speculative packages transfer
    /// ownership. An already committed opened READY package is immutable:
    /// a confirmed route can borrow it before UI assignment, but an obsolete
    /// pending route may not evict that existing cache merely by preparing.
    /// No freshness/recency renewal occurs until the actual opened commit.
    mutating func claim(_ key: Key, now: Date, maximumPendingAge: TimeInterval? = nil) -> Claim {
        let result = eligible(key, now: now, maximumPendingAge: maximumPendingAge)
        if case .ready(let ready) = result, ready.retentionClass == .openedStartup {
            // Cancel the unrelated speculative in-flight owner just as a
            // detached READY claim did; retain only the original immutable
            // committed owner/order/date/expiry, never promote its borrower.
            removePending(key, cancel: true)
            return result
        }
        let record = records.removeValue(forKey: key)
        if case .pending = result {} else { record?.pending?.task.cancel() }
        return result
    }
    /// Explicit parts may claim only an already authoritative ready package.
    /// A mismatched/default-unknown pending entry remains undisturbed.
    mutating func claimMatchingReadyPart(_ key: Key, now: Date, matches: (Value) -> Bool) -> Claim {
        guard let ready = freshReady(for: key, now: now), matches(ready.value) else { return .miss }
        return claim(key, now: now)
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
    /// Apply only after the exact receipt actually served confirmed playback.
    /// Alias keys may be promoted together, but only for the same actual package
    /// owner and caller-verified logical scope/identity. No timestamp renewal.
    @discardableResult mutating func markReadyOpened(_ receipt:SharedPlaybackCacheReceipt<Key>,now:Date,
        aliasMatches:(Key)->Bool)->Bool {
        guard let entry = reopenReady(receipt, now: now), aliasMatches(receipt.key) else { return false }
        let aliases = readyEntries.filter { $0.value.ownerID == entry.ownerID }
        guard aliases.allSatisfy({ aliasMatches($0.key) && $0.value.date == entry.date
            && $0.value.expiresAt == entry.expiresAt }) else { return false }
        return commitOpened(entry, for: aliases.map(\.key), now: now)
    }
    /// Called only after an actual foreground commit by either a detached-claim
    /// owner (desktop) or an exact READY receipt (mobile). The opened lane uses
    /// the common startup TTL; committing never renews a response's freshness.
    @discardableResult mutating func commitOpened(_ value: Ready, for keys: [Key], now: Date) -> Bool {
        // Claimed packages must carry their original order. Direct foreground
        // commits supply their authority-issued ticket; this cannot be changed
        // merely by reopening a cached response. An untagged legacy value
        // may only mark an existing exact owner, never re-admit a detached one.
        guard value.admissionOrder != nil || keys.allSatisfy({ key in
            guard let current = ready(for: key) else { return false }
            return current.ownerID == value.ownerID && current.date == value.date && current.expiresAt == value.expiresAt
        }) else { return false }
        return storeFreshReady(value.markingOpened(at: now), for: keys, now: now)
    }
    struct RetentionEviction:Sendable {
        let key:Key
        let retentionClass:StartupReadyRetentionClass
        let reason:StartupReadyEvictionReason
    }
    /// Ordinary startup lanes count logical response owners, not alias keys.
    /// The old absolute storage cap still bounds *keys* (including other data).
    /// Pending owners are never cancelled here. Other-data TTL remains caller-owned.
    @discardableResult mutating func trimStartupReady(now:Date,otherTTL:TimeInterval,absoluteCapacity:Int?=nil)->[RetentionEviction] {
        var evictions=[RetentionEviction]()
        for (key,entry) in readyEntries {
            if let reason = entry.freshnessFailure(now: now, otherTTL: otherTTL) {
                removeReady(key);evictions.append(.init(key:key,retentionClass:entry.retentionClass,reason:reason))
            }
        }
        func groups(_ entries:[(key:Key,value:Ready)])->[[(key:Key,value:Ready)]] {
            Dictionary(grouping:entries,by:{$0.value.ownerID}).values.sorted{
                let a=$0[0].value,b=$1[0].value
                let aOrder=a.openedAt ?? a.date,bOrder=b.openedAt ?? b.date
                return aOrder==bOrder ? a.ownerID.uuidString<b.ownerID.uuidString:aOrder<bOrder
            }
        }
        for (lane,limit,reason) in [(StartupReadyRetentionClass.unopenedPrediction,StartupReadyRetentionClass.predictionCapacity,StartupReadyEvictionReason.predictionCapacity),
            (.openedStartup,StartupReadyRetentionClass.openedCapacity,.openedCapacity)]{
            let laneGroups=groups(readyEntries.filter{$0.value.retentionClass==lane})
            for group in laneGroups.prefix(max(0,laneGroups.count-limit)){
                for (key,entry) in group {removeReady(key);evictions.append(.init(key:key,retentionClass:entry.retentionClass,reason:reason))}
            }
        }
        if let capacity=absoluteCapacity {
            // Expire or evict whole aliases of nonordinary data before encroaching
            // on reserved lanes. Keep the historic absolute key bound unchanged.
            var ordered=groups(readyEntries.filter{$0.value.retentionClass == .other})
            ordered += groups(readyEntries.filter{$0.value.retentionClass != .other})
            for group in ordered where readyEntries.count>max(0,capacity) {
                for (key,entry) in group {removeReady(key);evictions.append(.init(key:key,retentionClass:entry.retentionClass,reason:.globalCapacity))}
            }
        }
        return evictions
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
