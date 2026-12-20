import Foundation

nonisolated protocol WatchLaterQueueItem: Identifiable, Sendable {
    var progress: Int { get }
    var duration: Int { get }
}

nonisolated struct WatchLaterEntry: WatchLaterQueueItem, Equatable, Sendable {
    let id: Int64
    let progress: Int
    let duration: Int
}

nonisolated enum WatchLaterFilterMode: String, CaseIterable, Sendable {
    case all
    case unwatched
    case inProgress
    case watched
}

nonisolated enum WatchLaterAutoPlayMode: String, CaseIterable, Sendable {
    case sequential
    case reverse
    case random
}

nonisolated enum WatchLaterQueuePlanner {
    static func filter<Item: WatchLaterQueueItem>(
        items: [Item],
        mode: WatchLaterFilterMode
    ) -> [Item] {
        switch mode {
        case .all:
            items
        case .unwatched:
            items.filter { classify($0) == .unwatched }
        case .inProgress:
            items.filter { classify($0) == .inProgress }
        case .watched:
            items.filter { classify($0) == .watched }
        }
    }

    static func classify<Item: WatchLaterQueueItem>(_ item: Item) -> WatchLaterFilterMode {
        if item.progress == -1 {
            return .watched
        }
        if item.progress <= 0 {
            return .unwatched
        }
        if item.duration > 0 {
            if (item.duration > 3 && item.progress >= item.duration - 3) || item.progress >= item.duration {
                return .watched
            }
            return .inProgress
        }
        return .inProgress
    }

    static func nextItem<Item: WatchLaterQueueItem>(
        after currentID: Item.ID,
        in items: [Item],
        mode: WatchLaterAutoPlayMode,
        visitedIDs: Set<Item.ID> = []
    ) -> Item? {
        var generator = SystemRandomNumberGenerator()
        return nextItem(
            after: currentID,
            in: items,
            mode: mode,
            visitedIDs: visitedIDs,
            using: &generator
        )
    }

    static func nextItem<Item: WatchLaterQueueItem, Generator: RandomNumberGenerator>(
        after currentID: Item.ID,
        in items: [Item],
        mode: WatchLaterAutoPlayMode,
        visitedIDs: Set<Item.ID>,
        using generator: inout Generator
    ) -> Item? {
        guard !items.isEmpty else { return nil }

        switch mode {
        case .sequential:
            guard let index = items.firstIndex(where: { $0.id == currentID }) else {
                return items.first
            }
            let nextIndex = index + 1
            return nextIndex < items.count ? items[nextIndex] : nil

        case .reverse:
            guard let index = items.firstIndex(where: { $0.id == currentID }) else {
                return items.last
            }
            let previousIndex = index - 1
            return previousIndex >= 0 ? items[previousIndex] : nil

        case .random:
            let pool = items.filter { $0.id != currentID }
            guard !pool.isEmpty else { return nil }
            let unvisited = pool.filter { !visitedIDs.contains($0.id) }
            let candidates = unvisited.isEmpty ? pool : unvisited
            return candidates.randomElement(using: &generator)
        }
    }

    static func shouldAutoRemoveOnFinish<ID: Hashable>(
        itemID: ID,
        alreadyRemovedIDs: Set<ID>
    ) -> Bool {
        !alreadyRemovedIDs.contains(itemID)
    }
}

nonisolated enum FavoritesBatchChunker {
    static func chunks<T>(of items: [T], chunkSize: Int = 12) -> [[T]] {
        guard !items.isEmpty, chunkSize > 0 else { return [] }
        return stride(from: 0, to: items.count, by: chunkSize).map { start in
            let end = min(start + chunkSize, items.count)
            return Array(items[start..<end])
        }
    }

    static func deduplicatedIDs(_ ids: [Int64]) -> [Int64] {
        var seen = Set<Int64>()
        seen.reserveCapacity(ids.count)
        var result: [Int64] = []
        result.reserveCapacity(ids.count)
        for id in ids where seen.insert(id).inserted {
            result.append(id)
        }
        return result
    }
}

nonisolated enum RecoverySource: String, Codable, Sendable, Equatable {
    case officialUnauth
    case officialAuth
    case biliplus
    case jijidown
}

nonisolated struct RecoveredDeadVideoMetadata: Codable, Sendable, Equatable {
    let aid: Int64?
    let bvid: String?
    let title: String
    let coverURL: URL?
    let authorName: String?
    let source: RecoverySource
}

actor DeadVideoRecoveryService {
    private nonisolated static let maxCacheEntries = 256
    private let session: URLSession
    private let cookieHeader: String?
    private var cache: [String: RecoveredDeadVideoMetadata] = [:]

    init(session: URLSession = .shared, cookieHeader: String? = nil) {
        self.session = session
        let trimmed = cookieHeader?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.cookieHeader = (trimmed?.isEmpty == false) ? trimmed : nil
    }

    func recover(aid: Int64?, bvid: String?) async -> RecoveredDeadVideoMetadata? {
        guard !Task.isCancelled else { return nil }
        let normalizedBvid = Self.trimmedNonEmpty(bvid)
        guard aid != nil || normalizedBvid != nil else { return nil }

        let keys = Self.cacheKeys(aid: aid, bvid: normalizedBvid)
        for key in keys {
            if let cached = cache[key] {
                return cached
            }
        }

        guard !Task.isCancelled else { return nil }
        if let metadata = await fetchOfficial(aid: aid, bvid: normalizedBvid, cookie: nil, source: .officialUnauth) {
            store(metadata, requestAID: aid, requestBvid: normalizedBvid)
            return metadata
        }

        guard !Task.isCancelled else { return nil }
        if let cookieHeader,
           let metadata = await fetchOfficial(aid: aid, bvid: normalizedBvid, cookie: cookieHeader, source: .officialAuth) {
            store(metadata, requestAID: aid, requestBvid: normalizedBvid)
            return metadata
        }

        guard !Task.isCancelled else { return nil }
        if let aid, let metadata = await fetchBiliplus(aid: aid) {
            store(metadata, requestAID: aid, requestBvid: normalizedBvid)
            return metadata
        }

        guard !Task.isCancelled else { return nil }
        if let id = normalizedBvid ?? aid.map(String.init),
           let metadata = await fetchJijidown(id: id) {
            store(metadata, requestAID: aid, requestBvid: normalizedBvid)
            return metadata
        }

        return nil
    }

    private func store(
        _ metadata: RecoveredDeadVideoMetadata,
        requestAID: Int64?,
        requestBvid: String?
    ) {
        if cache.count >= Self.maxCacheEntries {
            cache.removeAll(keepingCapacity: true)
        }
        for key in Self.cacheKeys(aid: requestAID, bvid: requestBvid) {
            cache[key] = metadata
        }
        for key in Self.cacheKeys(aid: metadata.aid, bvid: metadata.bvid) {
            cache[key] = metadata
        }
    }

    private func fetchOfficial(
        aid: Int64?,
        bvid: String?,
        cookie: String?,
        source: RecoverySource
    ) async -> RecoveredDeadVideoMetadata? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.bilibili.com"
        components.path = "/x/web-interface/view"
        if let bvid {
            components.queryItems = [URLQueryItem(name: "bvid", value: bvid)]
        } else if let aid {
            components.queryItems = [URLQueryItem(name: "aid", value: String(aid))]
        }
        guard let url = components.url else { return nil }

        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.httpShouldHandleCookies = false
        if let cookie {
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }

        guard let data = await performRequest(request) else { return nil }
        return Self.parseOfficialResponse(data, source: source)
    }

    private func fetchBiliplus(aid: Int64) async -> RecoveredDeadVideoMetadata? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "www.biliplus.com"
        components.path = "/api/view"
        components.queryItems = [URLQueryItem(name: "id", value: String(aid))]
        guard let url = components.url else { return nil }

        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.httpShouldHandleCookies = false
        guard let data = await performRequest(request) else { return nil }
        return Self.parseBiliplusResponse(data)
    }

    private func fetchJijidown(id: String) async -> RecoveredDeadVideoMetadata? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "www.jijidown.com"
        components.path = "/api/v1/video/get_info"
        components.queryItems = [URLQueryItem(name: "id", value: id)]
        guard let url = components.url else { return nil }

        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.httpShouldHandleCookies = false
        guard let data = await performRequest(request) else { return nil }
        return Self.parseJijidownResponse(data)
    }

    private func performRequest(_ request: URLRequest) async -> Data? {
        guard !Task.isCancelled else { return nil }
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode) else {
                return nil
            }
            return data
        } catch {
            return nil
        }
    }

    nonisolated static func parseOfficialResponse(
        _ data: Data,
        source: RecoverySource
    ) -> RecoveredDeadVideoMetadata? {
        guard let payload = try? JSONDecoder().decode(OfficialEnvelope.self, from: data),
              payload.code == 0,
              let video = payload.data,
              let title = trimmedNonEmpty(video.title) else {
            return nil
        }
        return RecoveredDeadVideoMetadata(
            aid: video.aid,
            bvid: trimmedNonEmpty(video.bvid),
            title: title,
            coverURL: normalizedURL(from: video.pic),
            authorName: trimmedNonEmpty(video.owner?.name),
            source: source
        )
    }

    nonisolated static func parseBiliplusResponse(_ data: Data) -> RecoveredDeadVideoMetadata? {
        guard let payload = try? JSONDecoder().decode(BiliplusEnvelope.self, from: data) else {
            return nil
        }
        if let code = payload.code, code != 0 {
            return nil
        }

        let title = trimmedNonEmpty(payload.title) ?? trimmedNonEmpty(payload.v2AppAPI?.title)
        guard let title else { return nil }

        let cover = payload.pic ?? payload.v2AppAPI?.pic
        let author = trimmedNonEmpty(payload.author) ?? trimmedNonEmpty(payload.v2AppAPI?.owner?.name)
        let aid = payload.aid ?? payload.v2AppAPI?.aid
        let bvid = trimmedNonEmpty(payload.bvid) ?? trimmedNonEmpty(payload.v2AppAPI?.bvid)

        return RecoveredDeadVideoMetadata(
            aid: aid,
            bvid: bvid,
            title: title,
            coverURL: normalizedURL(from: cover),
            authorName: author,
            source: .biliplus
        )
    }

    nonisolated static func parseJijidownResponse(_ data: Data) -> RecoveredDeadVideoMetadata? {
        guard let payload = try? JSONDecoder().decode(JijidownEnvelope.self, from: data) else {
            return nil
        }
        if let code = payload.code, code != 0 {
            return nil
        }

        let video = payload.data
        guard let title = trimmedNonEmpty(video?.title) ?? trimmedNonEmpty(payload.title) else {
            return nil
        }

        let aid = video?.aid ?? payload.aid
        let bvid = trimmedNonEmpty(video?.bvid) ?? trimmedNonEmpty(payload.bvid)
        let cover = video?.pic ?? video?.img ?? payload.pic ?? payload.img
        let author = trimmedNonEmpty(video?.owner?.name)
            ?? trimmedNonEmpty(video?.author)
            ?? trimmedNonEmpty(video?.upName)
            ?? trimmedNonEmpty(payload.author)

        return RecoveredDeadVideoMetadata(
            aid: aid,
            bvid: bvid,
            title: title,
            coverURL: normalizedURL(from: cover),
            authorName: author,
            source: .jijidown
        )
    }

    private nonisolated static func cacheKeys(aid: Int64?, bvid: String?) -> [String] {
        var keys: [String] = []
        if let aid {
            keys.append("aid:\(aid)")
        }
        if let bvid = trimmedNonEmpty(bvid) {
            keys.append("bvid:\(bvid)")
        }
        return keys
    }

    private nonisolated static func trimmedNonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private nonisolated static func normalizedURL(from raw: String?) -> URL? {
        guard let value = trimmedNonEmpty(raw) else { return nil }
        let normalized: String
        if value.hasPrefix("//") {
            normalized = "https:\(value)"
        } else if value.hasPrefix("http://") {
            normalized = "https://" + value.dropFirst("http://".count)
        } else {
            normalized = value
        }
        guard let url = URL(string: normalized),
              url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty else {
            return nil
        }
        return url
    }
}

nonisolated private struct OfficialEnvelope: Decodable {
    let code: Int
    let data: OfficialVideo?
}

nonisolated private struct OfficialVideo: Decodable {
    let aid: Int64?
    let bvid: String?
    let title: String?
    let pic: String?
    let owner: RecoveredVideoOwnerDTO?
}

nonisolated private struct BiliplusEnvelope: Decodable {
    let code: Int?
    let aid: Int64?
    let bvid: String?
    let title: String?
    let pic: String?
    let author: String?
    let v2AppAPI: OfficialVideo?

    enum CodingKeys: String, CodingKey {
        case code, aid, bvid, title, pic, author
        case v2AppAPI = "v2_app_api"
    }
}

nonisolated private struct JijidownEnvelope: Decodable {
    let code: Int?
    let aid: Int64?
    let bvid: String?
    let title: String?
    let pic: String?
    let img: String?
    let author: String?
    let data: JijidownVideo?
}

nonisolated private struct JijidownVideo: Decodable {
    let aid: Int64?
    let bvid: String?
    let title: String?
    let pic: String?
    let img: String?
    let author: String?
    let upName: String?
    let owner: RecoveredVideoOwnerDTO?

    enum CodingKeys: String, CodingKey {
        case aid, bvid, title, pic, img, author, owner
        case upName = "up_name"
    }
}

nonisolated private struct RecoveredVideoOwnerDTO: Decodable {
    let name: String?
}
