import Foundation

nonisolated struct DynamicFollowingRawItem: Hashable, Sendable {
    let mid: Int
    let name: String
    let face: String?
}

nonisolated struct DynamicFollowingPortalUnreadItem: Hashable, Sendable {
    let mid: Int
    let hasUpdate: Bool?
}

nonisolated struct DynamicFollowingUnreadEventMarker: Equatable, Hashable, Sendable {
    let dynamicID: String
    let pubTS: Int?

    /// Compares two dynamic event markers. Positive ASCII decimal `id_str` values are compared
    /// numerically by length then digits (avoiding 64-bit overflow and ignoring older pinned posts).
    static func isNewer(_ candidate: Self, than baseline: Self) -> Bool {
        let lhs = candidate.dynamicID.trimmingCharacters(in: .whitespacesAndNewlines)
        let rhs = baseline.dynamicID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !lhs.isEmpty, !rhs.isEmpty,
            lhs.allSatisfy({ $0.isASCII && $0.isNumber }),
            rhs.allSatisfy({ $0.isASCII && $0.isNumber })
        {
            let normL = lhs.drop(while: { $0 == "0" })
            let normR = rhs.drop(while: { $0 == "0" })
            if normL.count != normR.count { return normL.count > normR.count }
            return normL > normR
        }
        if let lTS = candidate.pubTS, let rTS = baseline.pubTS, lTS != rTS {
            return lTS > rTS
        }
        return !lhs.isEmpty && !rhs.isEmpty && lhs != rhs
    }

    static func latestByAuthor(
        from items: [(authorMID: Int, dynamicID: String, pubTS: Int?)]
    ) -> [Int: Self] {
        var result: [Int: Self] = [:]
        for item in items {
            guard item.authorMID > 0 else { continue }
            let trimmed = item.dynamicID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let marker = Self(dynamicID: trimmed, pubTS: item.pubTS)
            if let existing = result[item.authorMID] {
                if isNewer(marker, than: existing) {
                    result[item.authorMID] = marker
                }
            } else {
                result[item.authorMID] = marker
            }
        }
        return result
    }
}

nonisolated enum DynamicFollowingUnreadAckBaseline: Equatable, Hashable, Sendable {
    case pending
    case awaitingPersonalFirstPage(fallback: DynamicFollowingUnreadEventMarker?)
    case marker(DynamicFollowingUnreadEventMarker)
}

nonisolated struct DynamicFollowingEntry: Identifiable, Hashable, Sendable {
    let mid: Int
    let name: String
    let face: String?
    let hasUnreadUpdate: Bool

    var id: Int { mid }

    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "UP 主" : trimmed
    }
}

nonisolated enum DynamicFollowingUnreadMergePolicy {
    /// Extracts MIDs where portal explicitly reported `has_update == true`.
    /// Unknown (`nil`), `false`, invalid (`mid <= 0`), or out-of-portal MIDs are never marked unread.
    static func confirmedUnreadMIDs(from portalItems: [DynamicFollowingPortalUnreadItem]?) -> Set<Int> {
        guard let portalItems else { return [] }
        var result = Set<Int>()
        result.reserveCapacity(portalItems.count)
        for item in portalItems where item.mid > 0 && item.hasUpdate == true {
            result.insert(item.mid)
        }
        return result
    }

    /// Merges confirmed portal unread MIDs onto existing entries without adding or removing any entry.
    static func applying(unreadMIDs: Set<Int>, to entries: [DynamicFollowingEntry]) -> [DynamicFollowingEntry] {
        entries.map { entry in
            let nextUnread = unreadMIDs.contains(entry.mid)
            guard nextUnread != entry.hasUnreadUpdate else { return entry }
            return DynamicFollowingEntry(
                mid: entry.mid,
                name: entry.name,
                face: entry.face,
                hasUnreadUpdate: nextUnread)
        }
    }

    /// Applies confirmed portal unread MIDs onto canonical following entries and stably partitions
    /// pinned entries ahead of non-pinned entries while preserving relative following order within each group.
    static func applyingAndSorting(
        unreadMIDs: Set<Int>,
        toCanonicalEntries canonicalEntries: [DynamicFollowingRawItem]
    ) -> [DynamicFollowingEntry] {
        applyingAndSorting(
            pinnedOrderMIDs: unreadMIDs,
            unreadMIDs: unreadMIDs,
            toCanonicalEntries: canonicalEntries)
    }

    static func applyingAndSorting(
        pinnedOrderMIDs: Set<Int>,
        unreadMIDs: Set<Int>,
        toCanonicalEntries canonicalEntries: [DynamicFollowingRawItem]
    ) -> [DynamicFollowingEntry] {
        var pinnedEntries: [DynamicFollowingEntry] = []
        var unpinnedEntries: [DynamicFollowingEntry] = []
        pinnedEntries.reserveCapacity(canonicalEntries.count)
        unpinnedEntries.reserveCapacity(canonicalEntries.count)
        for item in canonicalEntries {
            let hasUnread = unreadMIDs.contains(item.mid)
            let isPinned = pinnedOrderMIDs.contains(item.mid)
            let entry = DynamicFollowingEntry(
                mid: item.mid,
                name: item.name,
                face: item.face,
                hasUnreadUpdate: hasUnread)
            if isPinned {
                pinnedEntries.append(entry)
            } else {
                unpinnedEntries.append(entry)
            }
        }
        return pinnedEntries + unpinnedEntries
    }
}

nonisolated struct DynamicFollowingRequestToken: Equatable, Sendable {
    let generation: UInt64
    let accountIdentityKey: String
    let page: Int
    let replacesExisting: Bool
}

nonisolated struct DynamicFollowingPortalToken: Equatable, Sendable {
    let generation: UInt64
    let accountIdentityKey: String
}

nonisolated enum DynamicFollowingPaginationStopReason: Equatable, Sendable {
    case emptyPage
    case noNewUniqueItems
    case reachedTotal
    case shortPageWithoutTotal
    case reachedMaxPages
}

nonisolated enum DynamicFollowingPageApplyOutcome: Equatable, Sendable {
    case ignoredStale
    case applied(addedCount: Int, hasMore: Bool, stopReason: DynamicFollowingPaginationStopReason?)
}

nonisolated enum DynamicFollowingCountDisplayPolicy {
    static func headerTitle(
        loadedCount: Int,
        totalReported: Int,
        hasMore: Bool,
        isIncompleteTermination: Bool
    ) -> String {
        if isIncompleteTermination {
            return loadedCount > 0 ? "关注（\(loadedCount)）" : "关注"
        }
        if totalReported > 0 {
            let displayCount = hasMore ? totalReported : max(loadedCount, totalReported)
            return "关注（\(displayCount)）"
        }
        return loadedCount > 0 ? "关注（\(loadedCount)）" : "关注"
    }

    static func completionFooterText(
        loadedCount: Int,
        isIncompleteTermination: Bool
    ) -> String? {
        guard loadedCount > 0 else { return nil }
        if isIncompleteTermination {
            return "已加载 \(loadedCount) 位关注"
        }
        return "已加载全部 \(loadedCount) 位关注"
    }
}

nonisolated struct DynamicFollowingPaginationEngine: Equatable, Sendable {
    static let defaultPageSize = 50
    static let defaultMaxPages = 200

    let pageSize: Int
    let maxPages: Int

    private(set) var generation: UInt64 = 0
    private(set) var accountIdentityKey: String
    private(set) var isLoggedIn: Bool
    private(set) var canonicalEntries: [DynamicFollowingRawItem] = []
    private(set) var entries: [DynamicFollowingEntry] = []
    private(set) var seenMIDs: Set<Int> = []
    private(set) var nextPage: Int = 1
    private(set) var totalReported: Int = 0
    private(set) var hasMore: Bool = false
    private(set) var hasLoadedInitialPage: Bool = false
    private(set) var lastStopReason: DynamicFollowingPaginationStopReason? = nil
    private(set) var confirmedUnreadMIDs: Set<Int> = []
    private(set) var pinnedOrderMIDs: Set<Int> = []
    private(set) var locallyAcknowledgedUnread: [Int: DynamicFollowingUnreadAckBaseline] = [:]
    private(set) var latestObservedMarkers: [Int: DynamicFollowingUnreadEventMarker] = [:]
    private(set) var portalUnreadGeneration: UInt64? = nil

    var effectiveUnreadMIDs: Set<Int> {
        confirmedUnreadMIDs.subtracting(Set(locallyAcknowledgedUnread.keys))
    }

    var isIncompleteTermination: Bool {
        guard !hasMore, hasLoadedInitialPage else { return false }
        switch lastStopReason {
        case .reachedMaxPages:
            return true
        case .emptyPage, .noNewUniqueItems:
            return totalReported > 0 && entries.count < totalReported
        case .reachedTotal, .shortPageWithoutTotal, nil:
            return false
        }
    }

    init(
        accountIdentityKey: String = "",
        isLoggedIn: Bool = false,
        pageSize: Int = defaultPageSize,
        maxPages: Int = defaultMaxPages
    ) {
        self.pageSize = max(1, pageSize)
        self.maxPages = max(1, maxPages)
        self.accountIdentityKey = accountIdentityKey
        self.isLoggedIn = isLoggedIn
        self.hasMore = false
    }

    mutating func resetForAccount(accountIdentityKey: String, isLoggedIn: Bool) {
        generation &+= 1
        self.accountIdentityKey = accountIdentityKey
        self.isLoggedIn = isLoggedIn
        canonicalEntries = []
        entries = []
        seenMIDs = []
        nextPage = 1
        totalReported = 0
        hasMore = false
        hasLoadedInitialPage = false
        lastStopReason = nil
        confirmedUnreadMIDs = []
        pinnedOrderMIDs = []
        locallyAcknowledgedUnread = [:]
        latestObservedMarkers = [:]
        portalUnreadGeneration = nil
    }

    mutating func beginRefresh() -> (pageToken: DynamicFollowingRequestToken, portalToken: DynamicFollowingPortalToken)? {
        guard isLoggedIn else { return nil }
        generation &+= 1
        let pageToken = DynamicFollowingRequestToken(
            generation: generation,
            accountIdentityKey: accountIdentityKey,
            page: 1,
            replacesExisting: true)
        let portalToken = DynamicFollowingPortalToken(
            generation: generation,
            accountIdentityKey: accountIdentityKey)
        return (pageToken, portalToken)
    }

    func makeNextPageToken() -> DynamicFollowingRequestToken? {
        guard isLoggedIn, hasLoadedInitialPage, hasMore, nextPage <= maxPages else { return nil }
        return DynamicFollowingRequestToken(
            generation: generation,
            accountIdentityKey: accountIdentityKey,
            page: nextPage,
            replacesExisting: false)
    }

    func makePortalToken() -> DynamicFollowingPortalToken? {
        guard isLoggedIn else { return nil }
        return DynamicFollowingPortalToken(generation: generation, accountIdentityKey: accountIdentityKey)
    }

    func isValid(_ token: DynamicFollowingRequestToken, currentAccountIdentityKey: String? = nil) -> Bool {
        guard isLoggedIn,
            token.generation == generation,
            token.accountIdentityKey == accountIdentityKey
        else { return false }
        if let currentAccountIdentityKey, currentAccountIdentityKey != accountIdentityKey {
            return false
        }
        if !token.replacesExisting, token.page != nextPage {
            return false
        }
        return true
    }

    func isValid(_ token: DynamicFollowingPortalToken, currentAccountIdentityKey: String? = nil) -> Bool {
        guard isLoggedIn,
            token.generation == generation,
            token.accountIdentityKey == accountIdentityKey
        else { return false }
        if let currentAccountIdentityKey, currentAccountIdentityKey != accountIdentityKey {
            return false
        }
        return true
    }

    mutating func applyPage(
        token: DynamicFollowingRequestToken,
        rawItems: [DynamicFollowingRawItem],
        total: Int,
        currentAccountIdentityKey: String? = nil
    ) -> DynamicFollowingPageApplyOutcome {
        guard isValid(token, currentAccountIdentityKey: currentAccountIdentityKey) else {
            return .ignoredStale
        }

        if token.replacesExisting {
            canonicalEntries = []
            entries = []
            seenMIDs = []
            nextPage = 1
            totalReported = 0
            pinnedOrderMIDs = effectiveUnreadMIDs
        }

        var addedCount = 0
        for item in rawItems {
            guard item.mid > 0 else { continue }
            guard seenMIDs.insert(item.mid).inserted else { continue }
            canonicalEntries.append(item)
            addedCount += 1
        }
        let unreadMIDs = effectiveUnreadMIDs
        let orderMIDs = token.replacesExisting ? pinnedOrderMIDs : pinnedOrderMIDs.union(unreadMIDs)
        pinnedOrderMIDs = orderMIDs
        entries = DynamicFollowingUnreadMergePolicy.applyingAndSorting(
            pinnedOrderMIDs: orderMIDs,
            unreadMIDs: unreadMIDs,
            toCanonicalEntries: canonicalEntries)

        hasLoadedInitialPage = true
        if total > 0 {
            totalReported = total
        } else if token.replacesExisting {
            totalReported = 0
        }
        let effectiveTotal = total > 0 ? total : totalReported

        let stopReason: DynamicFollowingPaginationStopReason?
        if rawItems.isEmpty {
            stopReason = .emptyPage
        } else if addedCount == 0 {
            stopReason = .noNewUniqueItems
        } else if token.page >= maxPages {
            stopReason = .reachedMaxPages
        } else if effectiveTotal > 0, entries.count >= effectiveTotal {
            stopReason = .reachedTotal
        } else if effectiveTotal <= 0, rawItems.count < pageSize {
            stopReason = .shortPageWithoutTotal
        } else {
            stopReason = nil
        }

        lastStopReason = stopReason
        hasMore = (stopReason == nil)
        nextPage = token.page + 1
        return .applied(addedCount: addedCount, hasMore: hasMore, stopReason: stopReason)
    }

    @discardableResult
    mutating func applyPortal(
        token: DynamicFollowingPortalToken,
        portalItems: [DynamicFollowingPortalUnreadItem]?,
        currentAccountIdentityKey: String? = nil
    ) -> Bool {
        guard isValid(token, currentAccountIdentityKey: currentAccountIdentityKey) else {
            return false
        }
        // Portal failure (`nil`) preserves the same account's last successful unread snapshot & ordering.
        guard let portalItems else {
            return false
        }
        let unread = DynamicFollowingUnreadMergePolicy.confirmedUnreadMIDs(from: portalItems)
        // Once the server drops `has_update == true` for a MID, prune its local tap acknowledgement
        // so any subsequent false -> true transition immediately restores the unread dot.
        locallyAcknowledgedUnread = locallyAcknowledgedUnread.filter { unread.contains($0.key) }
        confirmedUnreadMIDs = unread
        portalUnreadGeneration = token.generation
        let effectiveUnread = effectiveUnreadMIDs
        pinnedOrderMIDs = effectiveUnread
        entries = DynamicFollowingUnreadMergePolicy.applyingAndSorting(
            pinnedOrderMIDs: pinnedOrderMIDs,
            unreadMIDs: effectiveUnread,
            toCanonicalEntries: canonicalEntries)
        return true
    }

    /// Clears the tapped UP's unread dot locally without reordering `entries` or moving scroll position.
    /// Only records local acknowledgement when the UP currently has an active unread dot so read UPs
    /// never suppress future posts.
    @discardableResult
    mutating func acknowledgeUnreadOnTap(mid: Int) -> Bool {
        guard isLoggedIn, mid > 0 else { return false }
        let isCurrentlyUnread =
            effectiveUnreadMIDs.contains(mid)
            || entries.contains(where: { $0.mid == mid && $0.hasUnreadUpdate })
        guard isCurrentlyUnread else { return false }
        if locallyAcknowledgedUnread[mid] == nil {
            locallyAcknowledgedUnread[mid] = .awaitingPersonalFirstPage(fallback: latestObservedMarkers[mid])
        }
        let updated = DynamicFollowingUnreadMergePolicy.applying(
            unreadMIDs: effectiveUnreadMIDs,
            to: entries)
        let changed = updated != entries
        entries = updated
        return changed
    }

    private static func newerMarker(
        _ lhs: DynamicFollowingUnreadEventMarker?,
        _ rhs: DynamicFollowingUnreadEventMarker
    ) -> DynamicFollowingUnreadEventMarker {
        guard let lhs else { return rhs }
        return DynamicFollowingUnreadEventMarker.isNewer(rhs, than: lhs) ? rhs : lhs
    }

    /// Reuses already-loaded dynamic `id_str` markers to lock in tap baselines and detect genuinely
    /// newer posts from locally acknowledged UPs without any extra network calls or server writes.
    /// Non-explicit observations (`isExplicitRefresh == false`) only record/seal baselines and never
    /// clear tap acknowledgements; explicit pull-to-refresh (`isExplicitRefresh == true`) uniformly
    /// revives genuinely newer posts and stably re-partitions unread ahead of read.
    @discardableResult
    mutating func observeEventMarkers(
        _ markers: [Int: DynamicFollowingUnreadEventMarker],
        currentlyViewingMID: Int? = nil,
        reordersIfUnreadChanged: Bool,
        isExplicitRefresh: Bool = false
    ) -> Bool {
        guard isLoggedIn, (!markers.isEmpty || currentlyViewingMID != nil || (isExplicitRefresh && reordersIfUnreadChanged))
        else {
            return false
        }
        var revivedAnyUnread = false
        for (mid, marker) in markers where mid > 0 {
            if let existing = latestObservedMarkers[mid] {
                if DynamicFollowingUnreadEventMarker.isNewer(marker, than: existing) {
                    latestObservedMarkers[mid] = marker
                }
            } else {
                latestObservedMarkers[mid] = marker
            }

            guard let ack = locallyAcknowledgedUnread[mid] else { continue }
            switch ack {
            case .pending:
                locallyAcknowledgedUnread[mid] = .marker(marker)
            case .awaitingPersonalFirstPage(let fallback):
                if currentlyViewingMID == mid {
                    locallyAcknowledgedUnread[mid] = .marker(Self.newerMarker(fallback, marker))
                } else if !isExplicitRefresh {
                    locallyAcknowledgedUnread[mid] = .awaitingPersonalFirstPage(
                        fallback: Self.newerMarker(fallback, marker))
                } else if let fallback, DynamicFollowingUnreadEventMarker.isNewer(marker, than: fallback) {
                    locallyAcknowledgedUnread.removeValue(forKey: mid)
                    revivedAnyUnread = true
                } else {
                    locallyAcknowledgedUnread[mid] = .marker(Self.newerMarker(fallback, marker))
                }
            case .marker(let baseline):
                if DynamicFollowingUnreadEventMarker.isNewer(marker, than: baseline) {
                    if currentlyViewingMID == mid {
                        locallyAcknowledgedUnread[mid] = .marker(marker)
                    } else if isExplicitRefresh {
                        locallyAcknowledgedUnread.removeValue(forKey: mid)
                        revivedAnyUnread = true
                    }
                }
            }
        }
        if let viewingMID = currentlyViewingMID, viewingMID > 0, markers[viewingMID] == nil,
            case .awaitingPersonalFirstPage(let fallback) = locallyAcknowledgedUnread[viewingMID]
        {
            locallyAcknowledgedUnread[viewingMID] = fallback.map { .marker($0) } ?? .pending
        }
        guard isExplicitRefresh else { return false }
        let effectiveUnread = effectiveUnreadMIDs
        if reordersIfUnreadChanged {
            let needsOrderSync = pinnedOrderMIDs != effectiveUnread
            pinnedOrderMIDs = effectiveUnread
            let updated = DynamicFollowingUnreadMergePolicy.applyingAndSorting(
                pinnedOrderMIDs: pinnedOrderMIDs,
                unreadMIDs: effectiveUnread,
                toCanonicalEntries: canonicalEntries)
            let changed = updated != entries
            entries = updated
            return revivedAnyUnread || needsOrderSync || changed
        }
        guard revivedAnyUnread else { return false }
        entries = DynamicFollowingUnreadMergePolicy.applying(
            unreadMIDs: effectiveUnread,
            to: entries)
        return true
    }
}

nonisolated enum DynamicFeedSelectionTarget: Equatable, Hashable, Sendable {
    case all
    case category(String)
    case uploader(mid: Int)
}

nonisolated struct DynamicFeedSelectionToken: Equatable, Sendable {
    let generation: UInt64
    let accountIdentityKey: String
    let target: DynamicFeedSelectionTarget
}

nonisolated struct DynamicFeedSelectionCoordinatorState: Equatable, Sendable {
    private(set) var generation: UInt64 = 0
    private(set) var accountIdentityKey: String
    private(set) var currentTarget: DynamicFeedSelectionTarget = .all

    init(accountIdentityKey: String = "") {
        self.accountIdentityKey = accountIdentityKey
    }

    mutating func select(_ target: DynamicFeedSelectionTarget) -> DynamicFeedSelectionToken? {
        if case .uploader(let mid) = target, mid <= 0 { return nil }
        generation &+= 1
        currentTarget = target
        return DynamicFeedSelectionToken(
            generation: generation,
            accountIdentityKey: accountIdentityKey,
            target: target)
    }

    mutating func resetForAccount(accountIdentityKey: String) -> DynamicFeedSelectionToken {
        generation &+= 1
        self.accountIdentityKey = accountIdentityKey
        currentTarget = .all
        return DynamicFeedSelectionToken(
            generation: generation,
            accountIdentityKey: accountIdentityKey,
            target: .all)
    }

    func accepts(_ token: DynamicFeedSelectionToken, currentAccountIdentityKey: String? = nil) -> Bool {
        guard token.generation == generation,
            token.accountIdentityKey == accountIdentityKey,
            token.target == currentTarget
        else { return false }
        if let currentAccountIdentityKey {
            return currentAccountIdentityKey == accountIdentityKey
        }
        return true
    }
}


// One all-feed plus three recent creator targets, with identical eviction on Apple hosts.
nonisolated enum DynamicRecentCreatorRetention {
    static let maximumRecentCreators=3
    static func touch(_ mid:Int,order:inout [Int])->[Int] {
        guard mid>0 else{return []}
        order.removeAll{$0==mid}
        order.append(mid)
        var evicted=[Int]()
        while order.count>maximumRecentCreators{evicted.append(order.removeFirst())}
        return evicted
    }
}
