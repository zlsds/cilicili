import Foundation

/// The entry signal, not the visible card's UI state, decides resource priority.
/// Confirmed navigation alone may promote a request or warm media.
nonisolated enum PlaybackEntryIntent: Equatable, Sendable {
    case visibleCandidate, pressedCandidate, confirmedDemand
    var isSpeculative: Bool { self != .confirmedDemand }
    var isPressed: Bool { self == .pressedCandidate }
    var priority: TaskPriority { isSpeculative ? .utility : .userInitiated }
    var warmsMedia: Bool { !isSpeculative }
}

/// Logical playback entry is independent of speculation priority. Only a new
/// open may follow another part's history; recovery/return preserve the page.
nonisolated enum PlaybackLoadEntryIntent: Equatable, Sendable {
    case newOpen, manualPage, evictedReturn, historyContinuation, recovery
    var allowsHistoryCIDRedirect: Bool { self == .newOpen }
    var allowsStartupCache: Bool { self != .recovery }
    var allowsNetworkFailureCacheFallback: Bool { self != .recovery }
    var resetsStartupTiming: Bool { self != .evictedReturn && self != .historyContinuation }
    var startMessage: String { self == .recovery ? "start recovery" : "start" }
}

nonisolated enum PlayURLRestartReason: UInt8, Sendable {
    case pageHydration = 1, scopeChange = 2
}
/// A fresh load replaces the previous owner. Owned continuations carry the same
/// bounded restart budget; no stale caller can start or spend one.
nonisolated struct PlayURLLoadCoordinator: Sendable {
    private(set) var activeLoadID: UInt64 = 0
    private(set) var activeEntryIntent: PlaybackLoadEntryIntent?
    private var spent: UInt8 = 0
    mutating func begin(entryIntent: PlaybackLoadEntryIntent = .newOpen, continuing loadID: UInt64? = nil) -> UInt64? {
        if let loadID {
            guard owns(loadID) else { return nil }
        } else {
            spent = 0
        }
        activeLoadID &+= 1
        if activeLoadID == 0 { activeLoadID = 1 }
        activeEntryIntent = entryIntent
        return activeLoadID
    }
    /// Retire the current load without reusing IDs. A cancelled continuation
    /// cannot consume the budget or overwrite a later playback.
    mutating func invalidate() {
        activeEntryIntent = nil
        spent = 0
    }
    func owns(_ loadID: UInt64) -> Bool {
        loadID != 0 && loadID == activeLoadID && activeEntryIntent != nil
    }
    func owns(_ loadID: UInt64, entryIntent: PlaybackLoadEntryIntent) -> Bool {
        owns(loadID) && activeEntryIntent == entryIntent
    }
    mutating func consumeRestart(_ reason: PlayURLRestartReason, for loadID: UInt64) -> Bool {
        guard owns(loadID), spent & reason.rawValue == 0 else { return false }
        spent |= reason.rawValue
        return true
    }
}

nonisolated struct StartupPlayURLLookupIdentity: Hashable, Sendable {
    let bvid: String
    let cid: Int
    let page: Int?

    init(bvid: String, cid: Int, page: Int?) {
        self.bvid = bvid
        self.cid = cid
        self.page = (page ?? 0) > 1 ? page : nil
    }

    func allowsLookup(
        _ expected: Self, verifiedFallback: Self?, hasCIDBoundProof: Bool,
        exactVerifiedFallback: Bool = false
    ) -> Bool {
        guard bvid == expected.bvid, cid == expected.cid,
              verifiedFallback.map({ $0 == self }) ?? true else { return false }
        return self == expected
            || (page == nil && expected.page != nil && verifiedFallback == nil
                && hasCIDBoundProof && !exactVerifiedFallback)
    }
}

nonisolated struct SharedPlaybackCacheReceipt<Key: Hashable & Sendable>: Hashable, Sendable {
    let key: Key
    let ownerID: UUID
    let expiresAt: Date

    func canReopen(current: Self?, expected: Key, now: Date) -> Bool {
        key == expected && current == self
            && PlayURLMediaExpiration.isReusable(expirationDate: expiresAt, now: now)
    }
}

nonisolated enum SharedWBIRefreshPolicy {
    static func isRiskControlError(_ error: Error) -> Bool {
        if case BiliAPIError.api(let code, _) = error, code == -352 { return true }
        return false
    }

    static func isCoolingDown(
        epoch: UInt64, lastEpoch: UInt64, lastRefresh: Date?, now: Date, cooldown: TimeInterval = 5
    ) -> Bool {
        guard epoch == lastEpoch, let lastRefresh else { return false }
        return now.timeIntervalSince(lastRefresh) < cooldown
    }

    static func canRefresh(
        epoch: UInt64, lastEpoch: UInt64, lastRefresh: Date?, now: Date, cooldown: TimeInterval = 5
    ) -> Bool {
        epoch >= lastEpoch && !isCoolingDown(
            epoch: epoch, lastEpoch: lastEpoch, lastRefresh: lastRefresh, now: now, cooldown: cooldown)
    }
}

/// A speculative seed is only a request hint. It must never select the played CID.
nonisolated enum SharedStartupSeedCID {
    static let maximumSpeculativeJoinNanoseconds: UInt64 = 350_000_000
    static func requestHint(bvid: String, seedCID: Int?, selectedCID: Int?) -> Int? {
        guard BiliVideoID.extractBVID(from: bvid) == bvid,
              let seedCID, seedCID > 0,
              selectedCID.map({ $0 == seedCID }) ?? true else { return nil }
        return seedCID
    }
    static func canConsume(hint: Int?, bvid: String, authoritativeBVID: String?, authoritativeCID: Int) -> Bool {
        hint != nil && hint == authoritativeCID && authoritativeBVID == bvid
    }
}

nonisolated final class RootPlaybackDemandFence: @unchecked Sendable {
    struct Identity: Equatable, Sendable {
        let bvid: String
        let cid: Int?
        let accountScope: String
        let quality: Int?
        let cdnKey: String
    }
    struct Lease: Sendable {
        fileprivate let fence: RootPlaybackDemandFence
        fileprivate let generation: UInt64
        let issuedUptime: TimeInterval
        // The closure must be synchronous: no waiting for another actor while holding this lock.
        @discardableResult func performIfCurrent(_ body: () -> Void) -> Bool {
            fence.lock.withLock {
                guard fence.generation == generation, fence.current != nil, !Task.isCancelled else { return false }
                body()
                return true
            }
        }
    }
    struct Admission: Sendable {
        let lease: Lease
        let isNew: Bool
    }
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var current: Identity?
    private var lastAccepted: Date?
    private var lastAcceptedUptime: TimeInterval = 0

    func begin(_ identity: Identity, now: Date = Date()) -> Admission {
        lock.withLock {
            if current == identity, let lastAccepted, now.timeIntervalSince(lastAccepted) >= 0,
                now.timeIntervalSince(lastAccepted) < 1.2 {
                return Admission(lease: Lease(fence: self, generation: generation, issuedUptime: lastAcceptedUptime), isNew: false)
            }
            generation &+= 1
            current = identity
            lastAccepted = now
            lastAcceptedUptime = ProcessInfo.processInfo.systemUptime
            return Admission(lease: Lease(fence: self, generation: generation, issuedUptime: lastAcceptedUptime), isNew: true)
        }
    }
    func invalidate() {
        lock.withLock {
            generation &+= 1
            current = nil
            lastAccepted = nil
        }
    }
}
