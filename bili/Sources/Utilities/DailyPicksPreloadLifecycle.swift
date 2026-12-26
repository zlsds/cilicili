import Foundation

nonisolated enum DailyPicksPreloadLifecycle {
    static func maySpeculate(active: Bool, atRoot: Bool, refreshing: Bool, snapshotMatches: Bool) -> Bool {
        active && atRoot && !refreshing && snapshotMatches
    }

    static func mayAdmit(cancelled: Bool, owner: UUID, liveOwner: UUID, active: Bool,
        currentScope: String?, requestedScope: String?, currentQuality: Int?, requestedQuality: Int?,
        currentCDN: String, requestedCDN: String) -> Bool {
        !cancelled && active && owner == liveOwner && currentScope == requestedScope &&
            currentQuality == requestedQuality && currentCDN == requestedCDN
    }

    static func ownsCancellableCandidate(candidateOwner: UUID?, requestedOwner: UUID,
        candidateBVID: String, preserving bvid: String?) -> Bool {
        candidateOwner == requestedOwner && candidateBVID != bvid
    }

    static func mayCancel(candidateOwner: UUID?, requestedOwner: UUID?) -> Bool {
        requestedOwner == nil || candidateOwner == requestedOwner
    }
}

// Admission budget, not cache state. Pausing a retained page never refunds admitted work.
nonisolated struct StableVisiblePreloadBudget {
    static let dwellNanoseconds: UInt64 = 350_000_000
    private static let limit = 5
    private var attempted = Set<String>()
    func canRecord(_ bvid: String) -> Bool { attempted.count < Self.limit && !attempted.contains(bvid) }
    @discardableResult mutating func record(_ bvid: String) -> Bool {
        guard canRecord(bvid) else { return false }
        attempted.insert(bvid)
        return true
    }
    mutating func invalidate(resetsBudget: Bool) {
        if resetsBudget { attempted.removeAll() }
    }
}
