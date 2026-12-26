import Foundation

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

nonisolated enum SharedPlaybackStartupPolicy {
    struct Credential: Hashable, Sendable {
        let accountMID: Int?
        let version: Int
        let isLoggedIn: Bool
    }

    struct Scope: Hashable, Sendable {
        let content, playback: Credential
        let accountGeneration, networkGeneration: UInt64
        let networkClass, networkProtocol: String
        let requestedQuality: Int
        let codecPolicy, streamSource, cdnPreference: String
        let prefersBackupAudio, requiresHardwareDecode, usesCellularCompatibility: Bool
    }

    struct Key: Hashable, Sendable {
        let media: StartupPlayURLLookupIdentity
        let scope: Scope

        init?(media: StartupPlayURLLookupIdentity, scope: Scope) {
            guard !media.bvid.isEmpty, media.cid > 0 else { return nil }
            self.media = media
            self.scope = scope
        }
    }

    typealias Receipt = SharedPlaybackCacheReceipt<Key>

    struct Pending: Equatable, Sendable {
        let key: Key
        let ownerID: UUID
        let beganAt: Date

        func join(current: Self?, expected: Key, now: Date) -> JoinReceipt? {
            guard current == self, key == expected,
                  StartupSpeculationPolicy.mayJoinPending(age: now.timeIntervalSince(beganAt)) else { return nil }
            return JoinReceipt(pending: self)
        }

        func promote(current: Self?, expected: Key, expiresAt: Date, now: Date) -> Receipt? {
            guard current == self, key == expected,
                  PlayURLMediaExpiration.isReusable(expirationDate: expiresAt, now: now) else { return nil }
            return Receipt(key: key, ownerID: ownerID, expiresAt: expiresAt)
        }
    }

    struct JoinReceipt: Sendable {
        fileprivate let pending: Pending

        func canClaim(_ result: Receipt, current: Receipt?, expected: Key, now: Date) -> Bool {
            result.key == pending.key && result.ownerID == pending.ownerID
                && result.canReopen(current: current, expected: expected, now: now)
        }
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

    func begin(_ identity: Identity, now: Date = Date()) -> Admission {
        lock.withLock {
            if current == identity, let lastAccepted, now.timeIntervalSince(lastAccepted) >= 0,
                now.timeIntervalSince(lastAccepted) < 1.2 {
                return Admission(lease: Lease(fence: self, generation: generation), isNew: false)
            }
            generation &+= 1
            current = identity
            lastAccepted = now
            return Admission(lease: Lease(fence: self, generation: generation), isNew: true)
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
