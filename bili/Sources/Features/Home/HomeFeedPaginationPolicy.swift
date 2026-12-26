import Foundation

// A LazyVGrid may instantiate any number of cells without the user scrolling. Grant
// one automatic page per real downward gesture, not per cell appearance or content-size update.
@MainActor final class HomeFeedScrollPaginationGate {
    private var gestureActive = false
    private var usedGesture = false
    private var lastOffset: Double?
    private var startOffset: Double?

    func setUserMotion(_ active: Bool) {
        if active && !gestureActive {
            usedGesture = false
            startOffset = lastOffset
        }
        if !active { startOffset = nil }
        gestureActive = active
    }

    func reset() {
        gestureActive = false
        usedGesture = false
        startOffset = nil
        lastOffset = nil
    }

    func observe(offset: Double, nearBottom: Bool, enabled: Bool) -> Bool {
        guard offset.isFinite else { return false }
        let previous = lastOffset
        lastOffset = offset
        guard enabled, gestureActive, !usedGesture else { return false }
        if startOffset == nil { startOffset = previous ?? offset }
        guard let startOffset, let previous, offset > previous,
            offset - startOffset >= 24, nearBottom else { return false }
        usedGesture = true
        return true
    }
}

// Separate model-level guard: even a duplicate UI trigger/gesture cannot start two
// requests for the same tail. A no-growth page or error requires explicit retry.
nonisolated struct HomeFeedTailAdmission {
    private var active: UUID?
    private var consumedTail: String?

    mutating func begin(tail: String, explicitRetry: Bool) -> UUID? {
        guard !tail.isEmpty, active == nil, explicitRetry || consumedTail != tail else { return nil }
        let id = UUID()
        active = id
        consumedTail = tail
        return id
    }

    func isCurrent(_ id: UUID) -> Bool { active == id }
    mutating func finish(_ id: UUID, consumeTail: Bool = true) {
        guard active == id else { return }
        active = nil
        if !consumeTail { consumedTail = nil }
    }
    mutating func reset() { active = nil; consumedTail = nil }
}

nonisolated enum HomeFeedIncrementalPolicy {
    static func uniqueAppend<T>(more: [T], existing: [T], id: (T) -> String) -> [T] {
        var seen = Set(existing.map(id))
        return more.filter { let key = id($0); return !key.isEmpty && seen.insert(key).inserted }
    }
}

// Value-only cursor plans. A request can calculate a future position without changing
// the currently displayed feed's cursor; only its surviving owner may commit it.
nonisolated struct HomeFeedPaginationCursor: Equatable, Sendable {
    var freshIndex: Int
    var popularPage: Int
    func next(isRecommend: Bool, guestFloor: Int? = nil) -> Self {
        var value = self
        if isRecommend {
            value.freshIndex = max(freshIndex + 1, guestFloor ?? 0)
        } else {
            value.popularPage += 1
        }
        return value
    }
}
