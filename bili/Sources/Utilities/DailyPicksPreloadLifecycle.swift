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
