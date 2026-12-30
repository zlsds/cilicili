import Foundation

/// Pure local pagination over the current BVID's genuine `/x/web-interface/archive/related` response:
/// shows 6 items on first screen, appends 6 per batch without issuing extra network requests,
/// and stops cleanly once the current video's real response pool is exhausted.
/// Global fallback items are never admitted into this pool.
nonisolated struct VideoDetailRelatedPaginationEngine: Sendable {
    static let defaultInitialBatchSize = 6
    static let defaultPageBatchSize = 6

    let initialBatchSize: Int
    let pageBatchSize: Int

    private(set) var currentBVID: String = ""
    private(set) var displayed: [VideoItem] = []
    private(set) var bufferedPool: [VideoItem] = []
    private(set) var seenBVIDs: Set<String> = []

    var hasMore: Bool { !displayed.isEmpty && !bufferedPool.isEmpty }
    var isExhausted: Bool { !displayed.isEmpty && bufferedPool.isEmpty }

    init(
        initialBatchSize: Int = defaultInitialBatchSize,
        pageBatchSize: Int = defaultPageBatchSize
    ) {
        self.initialBatchSize = max(1, initialBatchSize)
        self.pageBatchSize = max(1, pageBatchSize)
    }

    mutating func reset() {
        currentBVID = ""
        displayed = []
        bufferedPool = []
        seenBVIDs = []
    }

    mutating func applyInitialPool(_ candidates: [VideoItem], currentBVID bvid: String) {
        let normalizedCurrent = bvid.trimmingCharacters(in: .whitespacesAndNewlines)
        if !currentBVID.isEmpty, currentBVID != normalizedCurrent {
            reset()
        }
        currentBVID = normalizedCurrent
        if !normalizedCurrent.isEmpty { seenBVIDs.insert(normalizedCurrent) }

        if displayed.isEmpty {
            var unique: [VideoItem] = []
            unique.reserveCapacity(candidates.count)
            for video in candidates {
                let id = video.bvid.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !id.isEmpty, seenBVIDs.insert(id).inserted else { continue }
                unique.append(video)
            }
            displayed = Array(unique.prefix(initialBatchSize))
            bufferedPool = unique.count > initialBatchSize ? Array(unique.dropFirst(initialBatchSize)) : []
            return
        }

        // Preserve displayed prefix & scroll position; buffer only newly discovered items for the same BVID.
        for video in candidates {
            let id = video.bvid.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, seenBVIDs.insert(id).inserted else { continue }
            bufferedPool.append(video)
        }
        // If an earlier partial/short cache (< initialBatchSize) was displayed first, top up to a full
        // first screen without jumping already-visible cards.
        if displayed.count < initialBatchSize, !bufferedPool.isEmpty {
            let needed = min(initialBatchSize - displayed.count, bufferedPool.count)
            displayed.append(contentsOf: bufferedPool.prefix(needed))
            bufferedPool.removeFirst(needed)
        }
    }

    /// Non-destructively merges background-refreshed candidates into `bufferedPool` without
    /// replacing or shifting already-visible `displayed` rows. Returns the number of newly
    /// buffered items added.
    @discardableResult
    mutating func mergeIntoBufferedPool(
        _ candidates: [VideoItem],
        currentBVID bvid: String,
        visibleDisplayed: [VideoItem] = []
    ) -> Int {
        let normalizedCurrent = bvid.trimmingCharacters(in: .whitespacesAndNewlines)
        if !currentBVID.isEmpty, currentBVID != normalizedCurrent {
            return 0
        }
        if currentBVID.isEmpty {
            currentBVID = normalizedCurrent
        }
        if !normalizedCurrent.isEmpty { seenBVIDs.insert(normalizedCurrent) }
        if displayed.isEmpty, !visibleDisplayed.isEmpty {
            displayed = visibleDisplayed
            for video in visibleDisplayed {
                let id = video.bvid.trimmingCharacters(in: .whitespacesAndNewlines)
                if !id.isEmpty { seenBVIDs.insert(id) }
            }
        }
        var added = 0
        for video in candidates {
            let id = video.bvid.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, seenBVIDs.insert(id).inserted else { continue }
            bufferedPool.append(video)
            added += 1
        }
        return added
    }

    @discardableResult
    mutating func loadNextBatch() -> Int {
        guard !displayed.isEmpty, !bufferedPool.isEmpty else { return 0 }
        let count = min(pageBatchSize, bufferedPool.count)
        displayed.append(contentsOf: bufferedPool.prefix(count))
        bufferedPool.removeFirst(count)
        return count
    }
}
