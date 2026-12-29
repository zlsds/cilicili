import Foundation
import QuartzCore
import os

/// The entry signal, not the visible card's UI state, decides resource priority.
/// Confirmed navigation alone may promote a request or warm media.
nonisolated enum PlaybackEntryIntent: Equatable, Sendable {
    case visibleCandidate, pressedCandidate, confirmedDemand
    var isSpeculative: Bool { self != .confirmedDemand }
    var isPressed: Bool { self == .pressedCandidate }
    var priority: TaskPriority { isSpeculative ? .utility : .userInitiated }
    var warmsMedia: Bool { !isSpeculative }
}

// Completion of a speculative admission, distinct from merely selecting a row.
nonisolated enum StartupSpeculativeAdmission: String, Sendable {
    case admitted, ready, joined, declined
}

/// Bounded rolling admission budget, not cache state. Pausing does not refund work.
nonisolated struct StableVisiblePreloadBudget {
    static let dwellNanoseconds: UInt64 = 350_000_000
    static let admissionWindow: TimeInterval = 30
    static let perCandidateWindow: TimeInterval = 90
    static let retryCooldown: TimeInterval = 2
    // Ready can have been published long before this admission. Recheck only on
    // a later viewport event; the broker decides actual expiry.
    static let readyRecheckInterval: TimeInterval = 5
    private static let limit = 5
    private static let perCandidateLimit = 2
    private var admissions: [TimeInterval] = []
    private struct Candidate {
        var admissions: [TimeInterval] = []
        var skipUntil: TimeInterval = 0
    }
    private var candidates: [String: Candidate] = [:]

    func canRecord(_ bvid: String, now: TimeInterval = CACurrentMediaTime()) -> Bool {
        guard admissions.filter({ now - $0 < Self.admissionWindow }).count < Self.limit else { return false }
        guard let candidate = candidates[bvid] else { return true }
        return now >= candidate.skipUntil &&
            candidate.admissions.filter({ now - $0 < Self.perCandidateWindow }).count < Self.perCandidateLimit
    }

    mutating func recordAdmission(_ outcome: StartupSpeculativeAdmission, for bvid: String,
        now: TimeInterval = CACurrentMediaTime()) {
        prune(now: now)
        switch outcome {
        case .admitted:
            admissions.append(now)
            candidates[bvid, default: Candidate()].admissions.append(now)
            let cooldown = max(candidates[bvid]?.skipUntil ?? 0, now + Self.retryCooldown)
            candidates[bvid, default: Candidate()].skipUntil = cooldown
        case .ready:
            candidates[bvid, default: Candidate()].skipUntil = now + Self.readyRecheckInterval
        case .joined, .declined:
            candidates[bvid, default: Candidate()].skipUntil = now + Self.retryCooldown
        }
    }

    /// Completion must be fenced by exact viewport ticket/generation.
    mutating func recordCompletion(for bvid: String, completed: Bool,
        now: TimeInterval = CACurrentMediaTime()) {
        guard var candidate = candidates[bvid] else { return }
        prune(now: now)
        candidate.admissions.removeAll { now - $0 >= Self.perCandidateWindow }
        candidate.skipUntil = now + (completed ? Self.readyRecheckInterval : Self.retryCooldown)
        candidates[bvid] = candidate
    }

    @discardableResult mutating func record(_ bvid: String, now: TimeInterval = CACurrentMediaTime()) -> Bool {
        guard canRecord(bvid, now: now) else { return false }
        recordAdmission(.admitted, for: bvid, now: now)
        return true
    }

    mutating func invalidate(resetsBudget: Bool) {
        if resetsBudget { admissions.removeAll(); candidates.removeAll() }
    }

    private mutating func prune(now: TimeInterval) {
        admissions.removeAll { now - $0 >= Self.admissionWindow }
        for key in Array(candidates.keys) {
            candidates[key]?.admissions.removeAll { now - $0 >= Self.perCandidateWindow }
            if let item = candidates[key], item.admissions.isEmpty, now >= item.skipUntil {
                candidates.removeValue(forKey: key)
            }
        }
    }
}

/// Rank is provided by the platform; constrain the actual passive window before
/// filtering already admitted candidates so completion cannot drain the whole list.
nonisolated enum StableVisiblePreloadWindow {
    static let maximumCandidates = 2
    static let minimumVisibleRatio = 0.55
    static func topTwo<T:Hashable>(_ ranked:[T])->[T] {
        var seen=Set<T>(),result=[T]()
        for key in ranked where seen.insert(key).inserted {
            result.append(key)
            if result.count==maximumCandidates{break}
        }
        return result
    }
}

/// Fixed dwell selection shared by mobile visible rows and desktop viewport geometry.
/// A same-key geometry update never restarts the timer. The existing platform owner
/// schedules one task; this value only fences completion against replacement/reset.
nonisolated struct StableVisiblePreloadSelection<Key: Equatable & Sendable>: Sendable {
    struct Ticket: Equatable, Sendable {
        let key: Key
        let id: UUID
    }
    private(set) var active: Ticket?
    private(set) var awaitingCompletion: Ticket?
    mutating func select(_ key: Key) -> Ticket? {
        guard awaitingCompletion == nil, active?.key != key else { return nil }
        let ticket = Ticket(key: key, id: UUID())
        active = ticket
        return ticket
    }
    func owns(_ ticket: Ticket) -> Bool { active == ticket }
    @discardableResult mutating func markAwaitingCompletion(_ ticket:Ticket)->Bool {
        guard owns(ticket),awaitingCompletion==nil else{return false}
        awaitingCompletion=ticket;return true
    }
    mutating func finish(_ ticket: Ticket) -> Bool {
        guard owns(ticket) else { return false }
        active = nil;awaitingCompletion=nil
        return true
    }
    mutating func clear() { active = nil;awaitingCompletion=nil }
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

/// Original Mac open policy; one physical source compiled by both targets.
/// UI and native controls remain adapters; intent/history/rate decisions do not.
nonisolated struct SharedPlaybackEntryDecision:Equatable,Sendable {
    let entry:PlaybackLoadEntryIntent
    let readsHistory:Bool
    let wantsPlayback:Bool
    let retainsRate:Bool
    static func resolve(requestedEntry:PlaybackLoadEntryIntent?,explicitResume:Bool,
        preferredCID:Int?,previousBVID:String?,nextBVID:String,previousWantsPlayback:Bool,
        autoplay:Bool,playbackIntentOverride:Bool?)->Self {
        let entry=requestedEntry ?? (explicitResume ? .historyContinuation : preferredCID != nil ? .manualPage:.newOpen)
        let readsHistory=entry == .historyContinuation && explicitResume
        let keepsIntent=entry == .recovery || (entry == .manualPage && previousBVID==nextBVID)
        return .init(entry:entry,readsHistory:readsHistory,
            wantsPlayback:playbackIntentOverride ?? (keepsIntent ? previousWantsPlayback:autoplay),
            retainsRate:entry == .recovery || playbackIntentOverride != nil)
    }
}

/// Small owner gate for automatic detail sidecars, not a new task scheduler.
/// Manual panel/refresh actions are never blocked; stale releases do nothing.
nonisolated struct MacStartupSidecarGate {
    static let deadlineNanoseconds:UInt64=1_200_000_000
    private(set) var owner:UUID?
    mutating func begin(_ mediaID:UUID){owner=mediaID}
    mutating func cancel(){owner=nil}
    func permits(_ mediaID:UUID,explicit:Bool)->Bool{explicit || owner != mediaID}
    @discardableResult mutating func release(_ mediaID:UUID)->Bool{
        guard owner==mediaID else{return false}
        owner=nil;return true
    }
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

/// Ordinary confirmed BV demand without any seed or selected part uses authoritative
/// detail followed by foreground PlayURL, not a newly-created speculative PlayURL.
/// Existing pending/ready prediction owners can still be adopted by each platform.
/// Admission facts have the same meaning on both platforms. A measurement tap
/// is deliberately not an admission fact; adapters prove the logical owner.
nonisolated enum SharedForegroundStartupAdmission {
    enum Disposition: String, Equatable, Sendable {
        case admitted, entryIneligible, cacheNotCold, sourceNotForeground, responseNotWBI, identityMismatch
    }
    static func disposition(entryAllowed: Bool, cacheMiss: Bool, foreground: Bool,
        responseIsWBI: Bool, identityMatches: Bool) -> Disposition {
        guard entryAllowed else { return .entryIneligible }
        guard cacheMiss else { return .cacheNotCold }
        guard foreground else { return .sourceNotForeground }
        guard responseIsWBI else { return .responseNotWBI }
        return identityMatches ? .admitted : .identityMismatch
    }
}

/// Exact authenticated content/playback scope captured across a link's real /view.
nonisolated struct SharedForegroundLinkScope: Equatable, Sendable {
    let accountMID: Int
    let credentialVersion: Int
    let networkGeneration: UInt64
    let configured: PlaybackStreamSourcePreference
    let requestedQuality: Int
    func matches(_ origin: MPVExhaustedAudioLaneRecovery.OriginScope, bvid: String, cid: Int) -> Bool {
        origin.bvid == bvid && origin.cid == cid && origin.accountMID == accountMID
            && origin.credentialVersion == credentialVersion && origin.networkGeneration == networkGeneration
            && origin.configured == configured
    }
}

/// A link receipt is not a tap and cannot be replayed by a later in-player
/// part selection. It is issued only from authoritative, unambiguous /view.
nonisolated final class SharedForegroundLinkReceipt: Hashable, @unchecked Sendable {
    private let id = UUID()
    private let verifiedPart: SharedVerifiedLinkPartClaim<SharedForegroundLinkScope>
    var bvid: String { verifiedPart.part.bvid }
    var cid: Int { verifiedPart.part.cid }
    var scope: SharedForegroundLinkScope { verifiedPart.scope }
    private var verifiedAt: UInt64 { verifiedPart.verifiedAt }
    private let lock = NSLock()
    private var boundOwner: UUID?
    private var boundLoadID: UInt64?
    private var spent = false
    private init(verifiedPart: SharedVerifiedLinkPartClaim<SharedForegroundLinkScope>) {
        self.verifiedPart = verifiedPart
    }
    static func == (lhs: SharedForegroundLinkReceipt, rhs: SharedForegroundLinkReceipt) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
    static func verified(admission: BiliPlaybackLinkAdmission, authoritativeBVID: String, authoritativeAID: Int?,
        defaultCID: Int?, pages: [VideoPage]?, capturedScope: SharedForegroundLinkScope?,
        currentScope: SharedForegroundLinkScope?, now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> SharedForegroundLinkReceipt? {
        guard let scope = capturedScope, scope.accountMID > 0, scope.requestedQuality > 0,
              let verified = SharedVerifiedLinkPartClaim.verified(admission:admission,
                authoritativeBVID:authoritativeBVID,authoritativeAID:authoritativeAID,defaultCID:defaultCID,
                pages:pages,capturedScope:scope,currentScope:currentScope,now:now),
              BiliVideoID.extractBVID(from: verified.part.bvid) == verified.part.bvid,
              let pages, let selected = pages.first(where: { $0.cid == verified.part.cid }),
              let number = selected.page, number > 0,
              pages.filter({ $0.cid == verified.part.cid }).count == 1,
              pages.filter({ $0.page == number }).count == 1 else { return nil }
        return .init(verifiedPart: verified)
    }
    /// Bind the first logical load only. A later same-CID part control, recovery
    /// or replacement cannot obtain the initial link's privilege, even if its
    /// previous request never reached commit.
    func bind(owner: UUID, loadID: UInt64, bvid: String, cid: Int, entry: PlaybackLoadEntryIntent) {
        lock.withLock {
            guard !spent else { return }
            if boundOwner != nil {
                if boundOwner != owner || boundLoadID != loadID { spent = true }
                return
            }
            guard loadID != 0, bvid == self.bvid, cid == self.cid, entry == .manualPage else {
                spent = true; return
            }
            boundOwner = owner; boundLoadID = loadID
        }
    }
    /// /view authority may have been obtained through its existing scoped cache
    /// or coalescer. Freshness of the selected signed media is instead proved by
    /// the actual current foreground WBI transport owner after that observation.
    /// Must be called at the exact final committed manifest, not while pending.
    func take(owner: UUID, loadID: UInt64, bvid: String, cid: Int, entry: PlaybackLoadEntryIntent,
        cacheMiss: Bool, foreground: Bool, currentScope: SharedForegroundLinkScope?,
        requestedQuality: Int, transportOwnerID: UUID?, response: MPVExhaustedAudioLaneRecovery.ResponseOrigin?,
        now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> SharedForegroundStartupGrant? {
        lock.withLock {
            guard !spent, boundOwner == owner, boundLoadID == loadID else { return nil }
            spent = true
            guard verifiedPart.take(bvid:bvid,cid:cid,currentScope:currentScope,now:now),
                  requestedQuality == scope.requestedQuality, let response,
                  let transportOwnerID, let proof = response.foregroundTransportOwner,
                  proof.ownerID == transportOwnerID, proof.startedAt >= verifiedAt,
                  proof.startedAt <= now else { return nil }
            let wbi: Bool
            switch response.profile { case .piliPlusWBI, .standardWBI: wbi = true; case .legacy: wbi = false }
            guard SharedForegroundStartupAdmission.disposition(entryAllowed: entry == .manualPage,
                cacheMiss: cacheMiss, foreground: foreground, responseIsWBI: wbi,
                identityMatches: bvid == self.bvid && cid == self.cid && scope.matches(response.scope, bvid: bvid, cid: cid)) == .admitted
            else { return nil }
            return .init(bvid: bvid, cid: cid, expiresAt: verifiedAt + 20_000_000_000)
        }
    }
}

/// Startup-only admission lifetime. Security and accepted media-body ownership
/// remain with the existing relay, so retiring this grant cannot cut a healthy
/// already-playing audio/video stream.
nonisolated final class SharedForegroundStartupGrant: @unchecked Sendable {
    let bvid: String
    let cid: Int
    private let expiresAt: UInt64
    private let lock = NSLock()
    private var retired = false
    fileprivate init(bvid: String, cid: Int, expiresAt: UInt64) {
        self.bvid = bvid; self.cid = cid; self.expiresAt = expiresAt
    }
    func permits(bvid: String, cid: Int, now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Bool {
        lock.withLock { !retired && bvid == self.bvid && cid == self.cid && now <= expiresAt }
    }
    func retire() { lock.withLock { retired = true } }
}

/// Keep startup optimization authority separate from the signed media owner.
/// In particular, retiring an optional startup grant is not evidence that a
/// valid original CDN audio URL has failed or lost its account authority.
nonisolated struct SharedForegroundAudioAuthorization: Sendable {
    let securityOwner: @Sendable () -> Bool
    let startupAdmission: @Sendable () -> Bool
    func permitsRawFallback() -> Bool { securityOwner() }
    func permitsLocalStartup() -> Bool { securityOwner() && startupAdmission() }
}

nonisolated enum SharedColdForegroundDemandAdmission {
    static func allows(bvid:String,seedCID:Int?,selectedCID:Int?,isPGC:Bool)->Bool {
        !isPGC && seedCID==nil && selectedCID==nil && BiliVideoID.extractBVID(from:bvid)==bvid
    }
}

/// One same-tap foreground operation authorized by authoritative ordinary UGC detail.
/// Does not start a task, cache, new transport, or speculative request.
nonisolated final class SharedAuthoritativeDemandOwner<Scope: Equatable & Sendable>: @unchecked Sendable {
    let identity: StartupPlayURLLookupIdentity
    let scope: Scope
    private let issuedAt: TimeInterval
    private let lock=NSLock()
    private var spent=false

    /// Only the canonical no-seed default, with exact BVID. Noncanonical or
    /// ambiguous existing selectors keep their platform's compatibility path.
    init?(bvid:String,authoritativeBVID:String?,defaultCID:Int?,selectedCID:Int?,pages:[VideoPage]?,
        scope:Scope,now:TimeInterval=ProcessInfo.processInfo.systemUptime) {
        guard authoritativeBVID==bvid,BiliVideoID.extractBVID(from:bvid)==bvid,
              let cid=defaultCID,cid>0,selectedCID==cid,now.isFinite else{return nil}
        let page=SharedStartupWebpageIdentity.resolve(bvid:bvid,cid:cid,authoritativeBVID:authoritativeBVID,pages:pages)
        identity = .init(bvid:bvid,cid:cid,page:page?.page)
        self.scope=scope
        issuedAt=now
    }

    func isEligible(identity expected:StartupPlayURLLookupIdentity?,scope current:Scope?,
        now:TimeInterval=ProcessInfo.processInfo.systemUptime)->Bool {
        lock.withLock { !spent && expected==identity && current==scope && now>=issuedAt && now-issuedAt<=20 && !Task.isCancelled }
    }
    private func take(identity expected:StartupPlayURLLookupIdentity?,scope current:Scope?,now:TimeInterval)->Bool {
        lock.withLock {
            guard !spent else{return false}
            spent=true
            return expected==identity && current==scope && now>=issuedAt && now-issuedAt<=20 && !Task.isCancelled
        }
    }

    /// Inline in the preexisting foreground task. The adapter supplies its real
    /// account/network/risk-fenced request and the current identity/scope.
    /// Neither the proof nor the operation can be replayed by a later owner.
    func request<Result:Sendable>(
        isolation: isolated (any Actor)? = #isolation,
        current: () -> (StartupPlayURLLookupIdentity?,Scope?),
        // Existing platform post-response validators may have narrower purpose
        // scope than authority detail. They must still fence their playback epoch.
        resultScope: (() -> Scope?)? = nil,
        now:TimeInterval=ProcessInfo.processInfo.systemUptime,
        operation: () async throws -> Result
    ) async throws -> Result {
        let before=current()
        guard take(identity:before.0,scope:before.1,now:now) else{throw CancellationError()}
        let result=try await operation()
        try Task.checkCancellation()
        let after=current()
        let finalScope:Scope?
        if let resultScope {finalScope=resultScope()} else {finalScope=after.1}
        guard after.0==identity,finalScope==scope else{throw CancellationError()}
        return result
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

nonisolated enum PlaybackStartupRequestSchedulingPolicy {
    static let staggeredFallbackDelayNanoseconds: UInt64 = 180_000_000
    static let wbiFailureThreshold = 2
    static let wbiFailureWindow: TimeInterval = 20
    static let wbiSuppressionDuration: TimeInterval = 30
    static let wbiRouteHintDuration: TimeInterval = 2 * 60
}

nonisolated final class StartupPlayURLRequestLease: @unchecked Sendable {
    /// Existing logical foreground request owner, independent of diagnostics.
    @TaskLocal static var foregroundTransportOwner: StartupPlayURLRequestLease?
    let ownerID = UUID()
    private let lock = NSLock()
    private var active = true
    var isActive: Bool { lock.withLock { active } }
    func invalidate() { lock.withLock { active = false } }
}

nonisolated enum StartupPlayURLFeedbackEligibility {
    static func allows(_ lease: StartupPlayURLRequestLease?) -> Bool { lease?.isActive ?? true }
}

nonisolated enum StartupPlayURLRequestSource: String, Sendable {
    case foreground, preload
    var recordsSchedulerFeedback: Bool { self == .foreground }
}

nonisolated struct StartupWBISuppressionStatus: Equatable, Sendable {
    let reason: String
    let remainingMilliseconds: Int
}

nonisolated enum StartupWBIHealthUpdate: Equatable, Sendable {
    case observed(consecutiveFailures: Int)
    case suppressed(StartupWBISuppressionStatus)
}

actor StartupWBIHealthStore {
    private let failureThreshold: Int
    private let failureWindow, suppressionDuration: TimeInterval
    private var consecutiveFailures = 0
    private var lastFailureAt, suppressionUntil: TimeInterval?
    private var suppressionReason: String?
    init(failureThreshold: Int = PlaybackStartupRequestSchedulingPolicy.wbiFailureThreshold,
        failureWindow: TimeInterval = PlaybackStartupRequestSchedulingPolicy.wbiFailureWindow,
        suppressionDuration: TimeInterval = PlaybackStartupRequestSchedulingPolicy.wbiSuppressionDuration) {
        self.failureThreshold = max(failureThreshold, 1)
        self.failureWindow = max(failureWindow, 0)
        self.suppressionDuration = max(suppressionDuration, 1)
    }
    func suppressionStatus(now: TimeInterval = Date().timeIntervalSinceReferenceDate) -> StartupWBISuppressionStatus? {
        guard let suppressionUntil, now < suppressionUntil else {
            self.suppressionUntil = nil
            suppressionReason = nil
            return nil
        }
        return StartupWBISuppressionStatus(reason: suppressionReason ?? "unknown",
            remainingMilliseconds: max(Int(((suppressionUntil - now) * 1000).rounded()), 1))
    }
    @discardableResult func recordSuccess() -> Bool {
        let didReset = consecutiveFailures > 0
        consecutiveFailures = 0
        lastFailureAt = nil
        return didReset
    }
    func recordFailure(reason: String, now: TimeInterval = Date().timeIntervalSinceReferenceDate)
        -> StartupWBIHealthUpdate {
        if let status = suppressionStatus(now: now) { return .suppressed(status) }
        if let lastFailureAt, now - lastFailureAt > failureWindow { consecutiveFailures = 0 }
        consecutiveFailures += 1
        lastFailureAt = now
        guard consecutiveFailures >= failureThreshold else {
            return .observed(consecutiveFailures: consecutiveFailures)
        }
        consecutiveFailures = 0
        lastFailureAt = nil
        suppressionUntil = now + suppressionDuration
        suppressionReason = reason
        return .suppressed(
            StartupWBISuppressionStatus(
                reason: reason, remainingMilliseconds: Int((suppressionDuration * 1000).rounded())))
    }
}

nonisolated struct StartupWBIRouteHintKey: Hashable, Sendable {
    let bvid: String
    let cid, requestedQuality: Int
    let accountMID: Int?
    let credentialVersion: Int
}

nonisolated enum StartupWBIRouteHint: String, Equatable, Sendable {
    case compatibilityWBI, webpageOnly
}

actor StartupWBIRouteHintStore {
    private struct Entry: Sendable {
        let hint: StartupWBIRouteHint
        let expiresAt: TimeInterval
    }
    private let duration: TimeInterval
    private let limit: Int
    private var entries = [StartupWBIRouteHintKey: Entry]()
    init(duration: TimeInterval = PlaybackStartupRequestSchedulingPolicy.wbiRouteHintDuration, limit: Int = 64) {
        self.duration = max(duration, 1)
        self.limit = max(limit, 1)
    }
    func hint(for key: StartupWBIRouteHintKey, now: TimeInterval = Date().timeIntervalSinceReferenceDate)
        -> StartupWBIRouteHint? {
        guard let entry = entries[key] else { return nil }
        guard entry.expiresAt > now else {
            entries[key] = nil
            return nil
        }
        return entry.hint
    }
    func store(_ hint: StartupWBIRouteHint, for key: StartupWBIRouteHintKey,
        now: TimeInterval = Date().timeIntervalSinceReferenceDate) {
        entries[key] = Entry(hint: hint, expiresAt: now + duration)
        guard entries.count > limit else { return }
        entries.sorted { $0.value.expiresAt < $1.value.expiresAt }.prefix(entries.count - limit).forEach {
            entries[$0.key] = nil
        }
    }
    func clear(containing bvid: String, cid: Int? = nil) {
        entries.keys.filter { $0.bvid == bvid && (cid == nil || $0.cid == cid) }.forEach { entries[$0] = nil }
    }
    func clear() { entries.removeAll() }
}

nonisolated enum StartupPlayURLRoute: String, CaseIterable, Hashable, Sendable {
    case webpage, wbi
}

nonisolated struct StartupPlayURLSchedulingDecision: Equatable, Sendable {
    let primaryRoute, fallbackRoute: StartupPlayURLRoute?
    static let race = StartupPlayURLSchedulingDecision(primaryRoute: nil, fallbackRoute: nil)
    var usesStaggeredFallback: Bool { primaryRoute != nil && fallbackRoute != nil }
    func preferringWBIForPiliPlus(piliPlusStyleEnabled: Bool, wbiAvailable: Bool) -> StartupPlayURLSchedulingDecision {
        piliPlusStyleEnabled && wbiAvailable
            ? StartupPlayURLSchedulingDecision(primaryRoute: .wbi, fallbackRoute: .webpage) : self
    }
    var diagnosticMessage: String {
        guard let primaryRoute, let fallbackRoute else { return "startupScheduler=adaptive mode=race learning" }
        let delayMilliseconds = PlaybackStartupRequestSchedulingPolicy.staggeredFallbackDelayNanoseconds / 1_000_000
        return
            "startupScheduler=adaptive mode=staggered primary=\(primaryRoute.rawValue) fallback=\(fallbackRoute.rawValue) delay=\(delayMilliseconds)ms"
    }
    func defersWebpageFallbackUntilWBIFailure(piliPlusStyleEnabled: Bool) -> Bool {
        piliPlusStyleEnabled && primaryRoute == .wbi && fallbackRoute == .webpage
    }
    func diagnosticMessage(piliPlusStyleEnabled: Bool) -> String {
        guard defersWebpageFallbackUntilWBIFailure(piliPlusStyleEnabled: piliPlusStyleEnabled) else {
            return diagnosticMessage
        }
        let delayMilliseconds = SharedStartupPlayURLRace.webpageHedgeDelayNanoseconds / 1_000_000
        let startMode = delayMilliseconds == 0 ? "immediate" : "delayed"
        return
            "startupScheduler=adaptive mode=hedged primary=wbi fallback=webpage delay=\(delayMilliseconds)ms start=\(startMode) cancel=promptWaiter+underlying"
    }
}

nonisolated struct StartupPlayURLRoutingPlan: Equatable, Sendable {
    let schedulingDecision: StartupPlayURLSchedulingDecision
    let shouldRaceWBI, defersWebpageFallbackUntilWBIFailure: Bool
    let allowsWebpage, allowsDelayedHedge:Bool
    init(schedulingDecision: StartupPlayURLSchedulingDecision, shouldRaceWBI: Bool, piliPlusStyleEnabled: Bool,
        allowsWebpage:Bool=true,allowsDelayedHedge:Bool=true) {
        // On conservative/speculative requests, do not race a large HTML response
        // against WBI. If WBI is suppressed, retain the existing webpage-only path.
        let serialWebpage = !allowsDelayedHedge && shouldRaceWBI && allowsWebpage
        let decision = serialWebpage ? StartupPlayURLSchedulingDecision(primaryRoute: .wbi, fallbackRoute: .webpage)
            : schedulingDecision
        self.schedulingDecision = decision
        self.shouldRaceWBI = shouldRaceWBI
        self.allowsWebpage=allowsWebpage;self.allowsDelayedHedge=allowsDelayedHedge
        defersWebpageFallbackUntilWBIFailure = allowsWebpage && decision.defersWebpageFallbackUntilWBIFailure(
            piliPlusStyleEnabled: piliPlusStyleEnabled || serialWebpage)
    }
    var usesStaggeredFallback: Bool { allowsWebpage && schedulingDecision.usesStaggeredFallback }
    var startsWebpageHedge: Bool { allowsDelayedHedge && defersWebpageFallbackUntilWBIFailure }
    func deferredFallbackRoute(forUnacceptableResultFrom route: StartupPlayURLRoute?) -> StartupPlayURLRoute? {
        defersWebpageFallbackUntilWBIFailure && route == .wbi ? schedulingDecision.fallbackRoute : nil
    }
}

actor StartupPlayURLFallbackTracker {
    enum Status: String, Equatable, Sendable {
        case waiting, deferred, started, startedAfterWBIFailure, cancelledBeforeStart, notNeeded
    }
    private var status: Status
    init(initialStatus: Status = .waiting) { status = initialStatus }
    func markStarted() { if status == .waiting { status = .started } }
    func markCancelledBeforeStart() { if status == .waiting { status = .cancelledBeforeStart } }
    func markStartedAfterWBIFailure() { if status == .deferred { status = .startedAfterWBIFailure } }
    func markNotNeeded() { if status == .deferred { status = .notNeeded } }
    func currentStatus() -> Status { status }
}

actor StartupPlayURLRoutePerformanceStore {
    static let shared = StartupPlayURLRoutePerformanceStore()
    private struct RouteStatistics: Sendable {
        var acceptedSamples = [Int]()
        var rejectedCount = 0
        mutating func record(elapsedMilliseconds: Int, accepted: Bool, sampleLimit: Int) {
            if accepted {
                acceptedSamples.append(max(elapsedMilliseconds, 1))
                rejectedCount = max(rejectedCount - 1, 0)
                if acceptedSamples.count > sampleLimit {
                    acceptedSamples.removeFirst(acceptedSamples.count - sampleLimit)
                }
            } else { rejectedCount = min(rejectedCount + 1, sampleLimit) }
        }
        func medianElapsedMilliseconds() -> Int? {
            guard !acceptedSamples.isEmpty else { return nil }
            let sorted = acceptedSamples.sorted()
            return sorted[sorted.count / 2]
        }
    }
    private let sampleLimit, minimumAcceptedSamples, minimumMedianAdvantageMilliseconds: Int
    private var statisticsByNetwork = [String: [StartupPlayURLRoute: RouteStatistics]]()
    init(sampleLimit: Int = 8, minimumAcceptedSamples: Int = 3, minimumMedianAdvantageMilliseconds: Int = 35) {
        self.sampleLimit = max(sampleLimit, 1)
        self.minimumAcceptedSamples = max(minimumAcceptedSamples, 1)
        self.minimumMedianAdvantageMilliseconds = max(minimumMedianAdvantageMilliseconds, 0)
    }
    func decision(networkClass: PlaybackEnvironment.NetworkClass, wbiAvailable: Bool)
        -> StartupPlayURLSchedulingDecision {
        guard wbiAvailable, let statistics = statisticsByNetwork[networkClass.rawValue] else { return .race }
        let webpage = statistics[.webpage]
        let wbi = statistics[.wbi]
        switch ((webpage?.acceptedSamples.count ?? 0) >= minimumAcceptedSamples,
            (wbi?.acceptedSamples.count ?? 0) >= minimumAcceptedSamples) {
        case (false, false): return .race
        case (true, false): return StartupPlayURLSchedulingDecision(primaryRoute: .webpage, fallbackRoute: .wbi)
        case (false, true): return StartupPlayURLSchedulingDecision(primaryRoute: .wbi, fallbackRoute: .webpage)
        case (true, true): break
        }
        guard let webpage, let wbi, let webpageMedian = webpage.medianElapsedMilliseconds(),
            let wbiMedian = wbi.medianElapsedMilliseconds()
        else { return .race }
        let webpageScore = webpageMedian + webpage.rejectedCount * minimumMedianAdvantageMilliseconds
        let wbiScore = wbiMedian + wbi.rejectedCount * minimumMedianAdvantageMilliseconds
        guard abs(webpageScore - wbiScore) >= minimumMedianAdvantageMilliseconds else { return .race }
        return wbiScore < webpageScore ? StartupPlayURLSchedulingDecision(primaryRoute: .wbi, fallbackRoute: .webpage)
            : StartupPlayURLSchedulingDecision(primaryRoute: .webpage, fallbackRoute: .wbi)
    }
    @discardableResult func record(route: StartupPlayURLRoute, networkClass: PlaybackEnvironment.NetworkClass,
        elapsedMilliseconds: Int, accepted: Bool, requestLease: StartupPlayURLRequestLease? = nil) -> Bool {
        guard StartupPlayURLFeedbackEligibility.allows(requestLease) else { return false }
        statisticsByNetwork[networkClass.rawValue, default: [:]][route, default: RouteStatistics()].record(
            elapsedMilliseconds: elapsedMilliseconds, accepted: accepted, sampleLimit: sampleLimit)
        return true
    }
    func reset() { statisticsByNetwork.removeAll() }
}

nonisolated struct PiliPlusWebpageHedgeReadyState: Equatable, Sendable {
    let elapsedMilliseconds: Int
    let selectedQuality: Int?
    let hasTarget: Bool
}

nonisolated struct StartupPlayURLAttempt: Sendable {
    let stage: String
    let route: StartupPlayURLRoute?
    let elapsedMilliseconds: Int?
    let data: PlayURLData?
    let error: Error?
    let isAuthoritativePlayURLSource: Bool
}

nonisolated struct StartupPlayURLRaceResult: Sendable {
    nonisolated struct ResolvedDecision: Sendable {
        let hasRequestedMedia: Bool
        let candidateQuality: Int?
        let isVerifiedUnavailablePreferredFallback: Bool
        let verifiedFallbackCandidate: PlayURLData.CanonicalVariantProjection.VerifiedFallbackCandidate?
        let didReuseProjection: Bool
    }

    let data: PlayURLData
    let isVerifiedUnavailablePreferredFallback: Bool
    var responseRoute: StartupPlayURLRoute? = nil
    var projectionPolicy: PlayURLData.CanonicalVariantProjection.Policy? = nil
    var hasRequestedMedia: Bool? = nil
    var candidateQuality: Int? = nil
    var verifiedFallbackCandidate: PlayURLData.CanonicalVariantProjection.VerifiedFallbackCandidate? = nil

    /// Reuses the race's single-pass projection result strictly when the policy scope
    /// is unchanged; otherwise recomputes synchronously under `currentPolicy` and
    /// recomputes/invalidates `verifiedFallbackCandidate` cleanly.
    func resolveDecision(
        requestedQuality: Int,
        currentPolicy: PlayURLData.CanonicalVariantProjection.Policy = .currentDefault(),
        buildVariants: ((PlayURLData, PlayURLData.CanonicalVariantProjection.Policy) -> [PlayVariant])? = nil
    ) -> ResolvedDecision {
        if let projectionPolicy, projectionPolicy == currentPolicy, let hasRequestedMedia {
            return ResolvedDecision(
                hasRequestedMedia: hasRequestedMedia,
                candidateQuality: candidateQuality,
                isVerifiedUnavailablePreferredFallback: isVerifiedUnavailablePreferredFallback,
                verifiedFallbackCandidate: isVerifiedUnavailablePreferredFallback ? verifiedFallbackCandidate : nil,
                didReuseProjection: true)
        }
        let projection = data.canonicalVariantProjection(policy: currentPolicy, buildVariants: buildVariants)
        let recomputedHasRequested = projection.hasPlayableMediaQuality(requestedQuality)
        let recomputedCandidateQuality = projection.startupCandidateQuality(requestedQuality: requestedQuality)
        let recomputedIsVerifiedFallback = isVerifiedUnavailablePreferredFallback
            && !recomputedHasRequested
            && projection.canUseUnavailablePreferredStartupFallback(
                requestedQuality: requestedQuality, isAuthoritativeSource: true)
        let recomputedVerifiedFallback = recomputedIsVerifiedFallback
            ? projection.verifiedUnavailableFallbackCandidate(requestedQuality: requestedQuality)
            : nil
        return ResolvedDecision(
            hasRequestedMedia: recomputedHasRequested,
            candidateQuality: recomputedCandidateQuality,
            isVerifiedUnavailablePreferredFallback: recomputedIsVerifiedFallback,
            verifiedFallbackCandidate: recomputedVerifiedFallback,
            didReuseProjection: false)
    }
}

nonisolated final class NonBlockingAsyncRaceQueue<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: [Task<Void, Never>] = []
    private var buffered: [Element] = []
    private var waiter: CheckedContinuation<Element?, Never>?
    private var activeCount = 0
    private var isClosed = false
    func spawn(priority: TaskPriority = .userInitiated, _ operation: @escaping @Sendable () async -> Element) {
        lock.lock()
        guard !isClosed else {
            lock.unlock()
            return
        }
        activeCount += 1
        lock.unlock()
        let task = Task(priority: priority) { [weak self] in
            let value = await operation()
            self?.finishTask(producing: value)
        }
        lock.lock()
        if isClosed {
            lock.unlock()
            task.cancel()
            return
        }
        tasks.append(task)
        lock.unlock()
    }
    func next() async -> Element? {
        await withCheckedContinuation { continuation in
            lock.lock()
            if !buffered.isEmpty {
                let first = buffered.removeFirst()
                lock.unlock()
                continuation.resume(returning: first)
                return
            }
            if isClosed || activeCount == 0 {
                lock.unlock()
                continuation.resume(returning: nil)
                return
            }
            waiter = continuation
            lock.unlock()
        }
    }
    func finishAndCancelRemaining() {
        let tasksToCancel: [Task<Void, Never>]
        let pendingWaiter: CheckedContinuation<Element?, Never>?
        lock.lock()
        isClosed = true
        tasksToCancel = tasks
        tasks.removeAll()
        buffered.removeAll()
        pendingWaiter = waiter
        waiter = nil
        lock.unlock()
        pendingWaiter?.resume(returning: nil)
        for task in tasksToCancel { task.cancel() }
    }
    private func finishTask(producing value: Element) {
        let pendingWaiter: CheckedContinuation<Element?, Never>?
        lock.lock()
        activeCount = max(activeCount - 1, 0)
        if isClosed {
            lock.unlock()
            return
        }
        if let waiter {
            self.waiter = nil
            pendingWaiter = waiter
        } else {
            buffered.append(value)
            pendingWaiter = nil
        }
        lock.unlock()
        pendingWaiter?.resume(returning: value)
    }
}

actor PiliPlusWebpageHedgeDelayGate {
    private var triggered = false
    private var cancelled = false
    private var continuation: CheckedContinuation<Void, Error>?
    private var timerTask: Task<Void, Never>?
    func wait(nanoseconds: UInt64) async throws {
        guard nanoseconds > 0 else { return }
        try Task.checkCancellation()
        if triggered { return }
        if cancelled { throw CancellationError() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                if triggered {
                    cont.resume()
                    return
                }
                if cancelled || Task.isCancelled {
                    cont.resume(throwing: CancellationError())
                    return
                }
                continuation = cont
                timerTask = Task.detached(priority: .userInitiated) { [weak self] in
                    try? await Task.sleep(nanoseconds: nanoseconds)
                    await self?.trigger()
                }
            }
        } onCancel: {
            Task { await self.cancel() }
        }
    }
    func trigger() {
        guard !triggered else { return }
        triggered = true
        timerTask?.cancel()
        timerTask = nil
        let pending = continuation
        continuation = nil
        pending?.resume()
    }
    private func cancel() {
        guard !cancelled else { return }
        cancelled = true
        timerTask?.cancel()
        timerTask = nil
        let pending = continuation
        continuation = nil
        pending?.resume(throwing: CancellationError())
    }
}

nonisolated struct PiliPlusWebpageHedge: Sendable {
    let scheduledAt: CFTimeInterval
    let delayNanoseconds: UInt64
    let delayGate: PiliPlusWebpageHedgeDelayGate
    let task: Task<PlayURLData, Error>
    let readyBox: OSAllocatedUnfairLock<PiliPlusWebpageHedgeReadyState?>
    var readyState: PiliPlusWebpageHedgeReadyState? { readyBox.withLock { $0 } }
    func triggerImmediately() async { await delayGate.trigger() }
}

/// Shared existing startup scheduler: one WBI+one webpage hedge, 280ms
/// delayed start, 220ms promotion grace, immediate promotion on WBI miss.
/// The caller owns transport, account/page authority and diagnostic policy.
nonisolated enum SharedStartupPlayURLRace {
    static let webpageHedgeDelayNanoseconds:UInt64 = 280_000_000
    static let webpageHedgePromotionGraceNanoseconds:UInt64 = 220_000_000
    struct Outcome:Sendable {
        let best:StartupPlayURLRaceResult?
        let lastError:Error?
        var observedErrors:[Error] = []
    }
    struct Observation:Sendable {
        let attempt:StartupPlayURLAttempt
        let hasRequestedMedia:Bool
        let accepted:Bool
        let fallbackStatus:String
    }
    enum HedgeEvent:Sendable {
        case beforeStartCancelled,start,ready(PiliPlusWebpageHedgeReadyState),failed(cancelled:Bool,requestElapsedMilliseconds:Double)
    }
    static func makeHedge(delayNanoseconds:UInt64,requestedQuality:Int?,
        request:@escaping @Sendable () async throws->PlayURLData,
        onEvent:@escaping @Sendable (HedgeEvent,CFTimeInterval) async->Void={_,_ in}) -> PiliPlusWebpageHedge {
        let scheduledAt=CACurrentMediaTime()
        let gate=PiliPlusWebpageHedgeDelayGate()
        let ready=OSAllocatedUnfairLock<PiliPlusWebpageHedgeReadyState?>(initialState:nil)
        let task=Task<PlayURLData,Error>(priority:.userInitiated){
            if delayNanoseconds>0{
                do{try await gate.wait(nanoseconds:delayNanoseconds)}
                catch{await onEvent(.beforeStartCancelled,scheduledAt);throw error}
            }
            let requestStart=CACurrentMediaTime()
            await onEvent(.start,scheduledAt)
            do{
                try Task.checkCancellation()
                let data=try await request()
                try Task.checkCancellation()
                let projection=requestedQuality != nil ? data.canonicalVariantProjection() : nil
                let state=PiliPlusWebpageHedgeReadyState(
                    elapsedMilliseconds:Int(((CACurrentMediaTime()-scheduledAt)*1000).rounded()),
                    selectedQuality:requestedQuality.flatMap{projection?.startupCandidateQuality(requestedQuality:$0)},
                    hasTarget:requestedQuality.map{projection?.hasPlayableMediaQuality($0) ?? false} ?? false)
                ready.withLock{$0=state}
                await onEvent(.ready(state),scheduledAt)
                return data
            }catch{
                let cancelled=Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled
                await onEvent(.failed(cancelled:cancelled,requestElapsedMilliseconds:(CACurrentMediaTime()-requestStart)*1000),scheduledAt)
                throw error
            }
        }
        return .init(scheduledAt:scheduledAt,delayNanoseconds:delayNanoseconds,delayGate:gate,task:task,readyBox:ready)
    }
    private static func prefer(_ lhs:StartupPlayURLRaceResult?,_ rhs:StartupPlayURLRaceResult,
                               requestedQuality:Int,rhsQualityOverride:Int??=nil)->StartupPlayURLRaceResult?{
        let rhsQuality:Int?
        if let override=rhsQualityOverride{rhsQuality=override}
        else if rhs.projectionPolicy != nil{rhsQuality=rhs.candidateQuality}
        else{rhsQuality=SharedPlayURLCodecPolicy.startupCandidateQuality(in:rhs.data,requestedQuality:requestedQuality)}
        guard let rhsQuality else{return lhs}
        guard let lhs else{return rhs}
        let lhsQuality:Int?
        if lhs.projectionPolicy != nil{lhsQuality=lhs.candidateQuality}
        else{lhsQuality=SharedPlayURLCodecPolicy.startupCandidateQuality(in:lhs.data,requestedQuality:requestedQuality)}
        guard let lhsQuality else{return rhs}
        if rhsQuality != lhsQuality{return rhsQuality>lhsQuality ? rhs:lhs}
        return rhs.isVerifiedUnavailablePreferredFallback ? rhs:lhs
    }
    static func wbiHealthFailureReason(for error: Error) -> String? {
        guard !(error is CancellationError), (error as? URLError)?.code != .cancelled,
            !(error is SharedPlayURLTargetUnavailableError)
        else { return nil }
        if let urlError = error as? URLError { return "network.\(urlError.code.rawValue)" }
        guard let apiError = SharedFullPlayURLFallbackTransaction.serviceDenial(error) ?? (error as? BiliAPIError) else { return "unknown" }
        switch apiError {
        case .unsupportedHardwarePlayback, .emptyPlayURL: return nil
        case .invalidURL: return "invalidURL"
        case .emptyData: return "emptyData"
        case .api(let code, _): return "api.\(code)"
        case .missingPayload: return "missingPayload"
        case .missingSESSDATA: return "missingSESSDATA"
        case .missingCSRF: return "missingCSRF"
        }
    }

    static func run(routingPlan:StartupPlayURLRoutingPlan,requestedQuality:Int,
        startupGrace:UInt64,webpageHedge:PiliPlusWebpageHedge?,
        hedgePromotionGraceNanoseconds:UInt64=webpageHedgePromotionGraceNanoseconds,
        waitForHedgePromotionGrace:@escaping @Sendable (UInt64) async throws->Void={try await Task.sleep(nanoseconds:$0)},
        staggeredDelayNanoseconds:UInt64=PlaybackStartupRequestSchedulingPolicy.staggeredFallbackDelayNanoseconds,
        projectionPolicy:PlayURLData.CanonicalVariantProjection.Policy?=nil,
        buildVariants:(@Sendable (PlayURLData,PlayURLData.CanonicalVariantProjection.Policy)->[PlayVariant])?=nil,
        request:@escaping @Sendable (StartupPlayURLRoute,PiliPlusWebpageHedge?) async->StartupPlayURLAttempt,
        onObservation:@escaping @Sendable (Observation) async->Void={_ in},
        onGraceExpired:@escaping @Sendable ()->Void={},
        onCancellation:@escaping @Sendable (String)->Void={_ in}) async->Outcome {
        let decision=routingPlan.schedulingDecision
        let fallbackTracker=routingPlan.usesStaggeredFallback
            ? StartupPlayURLFallbackTracker(initialStatus:routingPlan.defersWebpageFallbackUntilWBIFailure ? .deferred:.waiting):nil
        let queue=NonBlockingAsyncRaceQueue<StartupPlayURLAttempt>()
        let startedDeferred=OSAllocatedUnfairLock(initialState:false)
        defer{webpageHedge?.task.cancel();queue.finishAndCancelRemaining()}
        let cancelled=StartupPlayURLAttempt(stage:"startupFallbackCancelled",route:nil,elapsedMilliseconds:nil,data:nil,error:nil,isAuthoritativePlayURLSource:false)
        func status() async->String {
            guard let route=decision.fallbackRoute else{return "notScheduled"}
            guard let fallbackTracker else{return "\(route.rawValue):unknown"}
            return "\(route.rawValue):\(await fallbackTracker.currentStatus().rawValue)"
        }
        return await withTaskCancellationHandler{
            guard !Task.isCancelled else{return Outcome(best:nil,lastError:CancellationError())}
            // Only the fixed parallel real routes are counted, not the diagnostic timer.
            // Deferred/staggered routes retain their existing dynamic scheduling.
            var parallelRemaining: Int?
            if routingPlan.usesStaggeredFallback,let primary=decision.primaryRoute,let fallback=decision.fallbackRoute{
                queue.spawn(priority:.userInitiated){await request(primary,nil)}
                if let hedge=webpageHedge,routingPlan.defersWebpageFallbackUntilWBIFailure{
                    queue.spawn(priority:.utility){
                        do{
                            let data=try await hedge.task.value
                            let elapsed=max(Int(((CACurrentMediaTime()-hedge.scheduledAt)*1000).rounded()),1)
                            // The real deferred route already owns this same hedge once the
                            // flag is set. The duplicate observer cannot promote its result;
                            // do not keep the race alive merely to wait out its grace timer.
                            guard !Task.isCancelled,!startedDeferred.withLock({$0}) else{return cancelled}
                            if hedgePromotionGraceNanoseconds>0{try await waitForHedgePromotionGrace(hedgePromotionGraceNanoseconds)}
                            guard !Task.isCancelled,!startedDeferred.withLock({$0}) else{return cancelled}
                            return StartupPlayURLAttempt(stage:"startupWebpageHedge",route:.webpage,elapsedMilliseconds:elapsed,
                                data:data,error:nil,isAuthoritativePlayURLSource:true)
                        }catch{
                            guard let denial = SharedFullPlayURLFallbackTransaction.serviceDenial(error) else {return cancelled}
                            return StartupPlayURLAttempt(stage:"startupWebpageHedge",route:.webpage,elapsedMilliseconds:nil,
                                data:nil,error:denial,isAuthoritativePlayURLSource:true)
                        }
                    }
                }
                if !routingPlan.defersWebpageFallbackUntilWBIFailure{
                    queue.spawn(priority:.utility){
                        do{try await Task.sleep(nanoseconds:staggeredDelayNanoseconds)}
                        catch{await fallbackTracker?.markCancelledBeforeStart();return cancelled}
                        guard !Task.isCancelled else{await fallbackTracker?.markCancelledBeforeStart();return cancelled}
                        await fallbackTracker?.markStarted()
                        return await request(fallback,nil)
                    }
                }
            }else{
                parallelRemaining=(routingPlan.allowsWebpage ? 1:0)+(routingPlan.shouldRaceWBI ? 1:0)
                if startupGrace>0 && routingPlan.allowsWebpage{
                    queue.spawn(priority:.userInitiated){
                        try? await Task.sleep(nanoseconds:startupGrace)
                        return StartupPlayURLAttempt(stage:"startupRaceTimeout",route:nil,elapsedMilliseconds:nil,
                            data:nil,error:nil,isAuthoritativePlayURLSource:false)
                    }
                }
                if routingPlan.allowsWebpage{queue.spawn(priority:.userInitiated){await request(.webpage,nil)}}
                if routingPlan.shouldRaceWBI{queue.spawn(priority:.userInitiated){await request(.wbi,nil)}}
            }
            var best:StartupPlayURLRaceResult?,lastError:Error?
            var observedErrors:[Error]=[]
            while let attempt=await queue.next(){
                guard !Task.isCancelled else{onCancellation("raceLoop");return Outcome(best:nil,lastError:CancellationError())}
                if attempt.stage=="startupRaceTimeout"{onGraceExpired();continue}
                if let remaining=parallelRemaining {parallelRemaining=max(0,remaining-1)}
                if attempt.stage=="startupFallbackCancelled"{
                    if parallelRemaining==0{break}
                    continue
                }
                if attempt.stage=="startupWebpageHedge",startedDeferred.withLock({$0}){continue}
                var startDeferred=false
                if let data=attempt.data{
                    let resolvedPolicy=projectionPolicy ?? .currentDefault()
                    let projection=data.canonicalVariantProjection(policy:resolvedPolicy,buildVariants:buildVariants)
                    let isVerifiedUnavailable=projection.canUseUnavailablePreferredStartupFallback(
                        requestedQuality:requestedQuality,isAuthoritativeSource:attempt.isAuthoritativePlayURLSource)
                    let hasRequested=projection.hasPlayableMediaQuality(requestedQuality)
                    let candidateQuality=projection.startupCandidateQuality(requestedQuality:requestedQuality)
                    let verifiedFallback=isVerifiedUnavailable
                        ? projection.verifiedUnavailableFallbackCandidate(requestedQuality:requestedQuality)
                        : nil
                    let result=StartupPlayURLRaceResult(
                        data:data,
                        isVerifiedUnavailablePreferredFallback:isVerifiedUnavailable,
                        responseRoute:attempt.route,
                        projectionPolicy:projection.policy,
                        hasRequestedMedia:hasRequested,
                        candidateQuality:candidateQuality,
                        verifiedFallbackCandidate:verifiedFallback)
                    let accepted=hasRequested || result.isVerifiedUnavailablePreferredFallback
                    best=prefer(best,result,requestedQuality:requestedQuality,
                        rhsQualityOverride:.some(candidateQuality))
                    if accepted{
                        if routingPlan.defersWebpageFallbackUntilWBIFailure,attempt.route == .wbi{
                            await fallbackTracker?.markNotNeeded()
                            webpageHedge?.task.cancel()
                        }
                        queue.finishAndCancelRemaining()
                        let fallbackStatus=attempt.stage=="startupWebpageHedge" ? "webpage:hedgePromoted":await status()
                        await onObservation(.init(attempt:attempt,hasRequestedMedia:hasRequested,accepted:true,fallbackStatus:fallbackStatus))
                        return Outcome(best:result,lastError:lastError,observedErrors:observedErrors)
                    }
                    await onObservation(.init(attempt:attempt,hasRequestedMedia:hasRequested,accepted:false,fallbackStatus:await status()))
                    startDeferred=attempt.route == .wbi
                }
                if let error=attempt.error{
                    lastError=error;observedErrors.append(error)
                    if let denial = SharedFullPlayURLFallbackTransaction.serviceDenial(error) {
                        if let held = error as? SharedFullPlayURLFallbackTransaction.ServiceDeniedWithCandidate {
                            best = prefer(best, .init(data:held.candidate,isVerifiedUnavailablePreferredFallback:false,
                                responseRoute:attempt.route),requestedQuality:requestedQuality)
                        }
                        webpageHedge?.task.cancel()
                        queue.finishAndCancelRemaining()
                        await onObservation(.init(attempt:attempt,hasRequestedMedia:false,accepted:false,fallbackStatus:await status()))
                        return Outcome(best:best,lastError:denial,observedErrors:observedErrors)
                    }
                    if attempt.data==nil{await onObservation(.init(attempt:attempt,hasRequestedMedia:false,accepted:false,fallbackStatus:await status()))}
                    startDeferred=attempt.route == .wbi
                }
                if startDeferred,let fallback=routingPlan.deferredFallbackRoute(forUnacceptableResultFrom:attempt.route){
                    let first=startedDeferred.withLock{value->Bool in if value{return false};value=true;return true}
                    if first{
                        await fallbackTracker?.markStartedAfterWBIFailure()
                        queue.spawn(priority:.userInitiated){await request(fallback,webpageHedge)}
                    }
                }
                // All scheduled real parallel routes have delivered their outcome.
                // The diagnostic sleep cannot produce a playable result.
                if parallelRemaining==0{break}
            }
            guard !Task.isCancelled else{return Outcome(best:nil,lastError:CancellationError())}
            return Outcome(best:best,lastError:lastError,observedErrors:observedErrors)
        }onCancel:{
            onCancellation("onCancel")
            webpageHedge?.task.cancel();queue.finishAndCancelRemaining()
        }
    }
}

/// Webpage fallback requires a server-confirmed CID-to-page mapping, not a
/// speculative card CID or history guess. No proof is minted from HTML alone.
nonisolated struct SharedStartupWebpageIdentity:Equatable,Sendable{
    let bvid:String
    let cid:Int
    let page:Int?
    static func resolve(bvid:String,cid:Int,authoritativeBVID:String?,pages:[VideoPage]?)->Self?{
        guard BiliVideoID.extractBVID(from:bvid)==bvid,authoritativeBVID==bvid,cid>0,
            let pages else{return nil}
        let matches=pages.filter{$0.cid==cid}
        guard matches.count==1,let index=matches.first?.page,index>0,
            pages.filter({$0.page==index}).count==1 else{return nil}
        return Self(bvid:bvid,cid:cid,page:index>1 ? index:nil)
    }
    var url:URL?{
        guard var components=URLComponents(string:"https://www.bilibili.com/video/\(BiliVideoID.canonicalPlayableID(bvid))/") else{return nil}
        if let page{components.queryItems=[.init(name:"p",value:String(page))]}
        return components.url
    }
}

nonisolated enum PlayableFallbackDeadlineExperiment {
    static let storageKey = "cc.bili.playback.playableFallbackDeadlineExperimentEnabled.v1"
    static let defaultIsEnabled = false
    static let strategyKey = "piliPlusPlayableFallbackDeadlineV1"
    static let fullFallbackGraceNanoseconds: UInt64 = 650_000_000
    static func stored(in userDefaults: UserDefaults = .standard) -> Bool {
        userDefaults.object(forKey: storageKey) as? Bool ?? defaultIsEnabled
    }
    enum FallbackReason: String, Sendable, Equatable {
        case verifiedUnavailable
        case experimentTimeout
        case automaticCompatibilityFallback
    }
    static func allowsEarlyReturn(isEnabled: Bool, hasPlayableFallback: Bool) -> Bool {
        isEnabled && hasPlayableFallback
    }
    static func effectiveFullFallbackDeadlineNanoseconds(isEnabled: Bool, hasPlayableFallback: Bool) -> UInt64? {
        guard allowsEarlyReturn(isEnabled: isEnabled, hasPlayableFallback: hasPlayableFallback) else { return nil }
        return fullFallbackGraceNanoseconds
    }
}

/// A local missing /view page mapping is not a transport or entitlement denial.
nonisolated struct SharedStartupWebpageIdentityUnavailableError:Error,Sendable {}
