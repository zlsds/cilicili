import Combine
import Foundation

nonisolated enum CommentVisibilityCheckResult: Sendable, Equatable {
    case visible
    case shadowbanned
    case deletedOrPending
    case checkFailed(String)
}

actor CommentShadowbanChecker {
    private let session: URLSession
    private let defaultDelay: Duration

    init(
        session: URLSession = CommentShadowbanChecker.makeAnonymousSession(),
        defaultDelay: Duration = .milliseconds(800)
    ) {
        self.session = session
        self.defaultDelay = defaultDelay
    }

    nonisolated static func makeAnonymousSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        return URLSession(configuration: configuration)
    }

    func checkVisibility(
        oid: Int64,
        type: Int,
        rpid: Int64,
        presentInAuthenticatedView: Bool = true,
        delay: Duration? = nil
    ) async -> CommentVisibilityCheckResult {
        do {
            try await Task.sleep(for: delay ?? defaultDelay)
        } catch {
            return .checkFailed("Cancelled")
        }

        guard let url = Self.makeURL(oid: oid, type: type) else {
            return .checkFailed("Invalid request URL")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            return .checkFailed(error.localizedDescription)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            return .checkFailed("Non-HTTP response")
        }
        guard (200...299).contains(httpResponse.statusCode) else {
            return .checkFailed("HTTP \(httpResponse.statusCode)")
        }

        let payload: ReplyMainResponse
        do {
            payload = try JSONDecoder().decode(ReplyMainResponse.self, from: data)
        } catch {
            return .checkFailed("Decode failed: \(error.localizedDescription)")
        }

        guard payload.code == 0 else {
            return .checkFailed("API code \(payload.code): \(payload.message ?? "")")
        }

        if let replyData = payload.data, replyData.contains(rpid: rpid) {
            return .visible
        }

        return presentInAuthenticatedView ? .shadowbanned : .deletedOrPending
    }

    private nonisolated static func makeURL(oid: Int64, type: Int) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.bilibili.com"
        components.path = "/x/v2/reply/main"
        components.queryItems = [
            URLQueryItem(name: "type", value: String(type)),
            URLQueryItem(name: "oid", value: String(oid)),
            URLQueryItem(name: "mode", value: "2"),
            URLQueryItem(name: "ps", value: "20")
        ]
        return components.url
    }
}

nonisolated private struct ReplyMainResponse: Decodable, Sendable {
    let code: Int
    let message: String?
    let data: ReplyMainData?
}

nonisolated private struct ReplyMainData: Decodable, Sendable {
    let replies: [ReplyNode]?
    let topReplies: [ReplyNode]?

    enum CodingKeys: String, CodingKey {
        case replies
        case topReplies = "top_replies"
    }

    func contains(rpid: Int64) -> Bool {
        if let topReplies, topReplies.contains(where: { $0.contains(rpid: rpid) }) {
            return true
        }
        if let replies, replies.contains(where: { $0.contains(rpid: rpid) }) {
            return true
        }
        return false
    }
}

nonisolated private struct ReplyNode: Decodable, Sendable {
    let rpid: Int64
    let replies: [ReplyNode]?

    func contains(rpid target: Int64) -> Bool {
        if rpid == target {
            return true
        }
        return replies?.contains(where: { $0.contains(rpid: target) }) ?? false
    }
}

nonisolated enum NestedReplySortOrder: String, CaseIterable, Codable, Sendable {
    case hot
    case newest
    case oldest
}

nonisolated protocol NestedReplySortable: Sendable {
    var likeCount: Int { get }
    var ctime: Int64 { get }
}

nonisolated func sortNestedReplies<Reply: NestedReplySortable>(
    _ replies: [Reply],
    order: NestedReplySortOrder
) -> [Reply] {
    switch order {
    case .hot:
        return replies.sorted { lhs, rhs in
            if lhs.likeCount != rhs.likeCount {
                return lhs.likeCount > rhs.likeCount
            }
            return lhs.ctime > rhs.ctime
        }
    case .newest:
        return replies.sorted { $0.ctime > $1.ctime }
    case .oldest:
        return replies.sorted { $0.ctime < $1.ctime }
    }
}

nonisolated enum CommentUpExemptionPolicy {
    static func isExempt(
        isUpLiked: Bool,
        isUpReplied: Bool,
        isAuthorUP: Bool
    ) -> Bool {
        isUpLiked || isUpReplied || isAuthorUP
    }

    static func shouldFilter(
        isUpLiked: Bool,
        isUpReplied: Bool,
        isAuthorUP: Bool,
        matchesFilter: Bool
    ) -> Bool {
        if isExempt(isUpLiked: isUpLiked, isUpReplied: isUpReplied, isAuthorUP: isAuthorUP) {
            return false
        }
        return matchesFilter
    }
}

nonisolated struct FeedQualityFilterConfig: Codable, Equatable, Sendable {
    var isEnabled: Bool
    var minLikeToViewRatio: Double
    var minCoinToLikeRatio: Double
    var exemptsFollowedUPs: Bool
    var hidesAdCards: Bool
    var hidesLivePromoCards: Bool
    var hidesChargingExclusiveCards: Bool
    var minViewsForRatioCheck: Int

    init(
        isEnabled: Bool = false,
        minLikeToViewRatio: Double = 0.02,
        minCoinToLikeRatio: Double = 0.0,
        exemptsFollowedUPs: Bool = true,
        hidesAdCards: Bool = true,
        hidesLivePromoCards: Bool = false,
        hidesChargingExclusiveCards: Bool = false,
        minViewsForRatioCheck: Int = 1000
    ) {
        self.isEnabled = isEnabled
        self.minLikeToViewRatio = minLikeToViewRatio
        self.minCoinToLikeRatio = minCoinToLikeRatio
        self.exemptsFollowedUPs = exemptsFollowedUPs
        self.hidesAdCards = hidesAdCards
        self.hidesLivePromoCards = hidesLivePromoCards
        self.hidesChargingExclusiveCards = hidesChargingExclusiveCards
        self.minViewsForRatioCheck = minViewsForRatioCheck
    }
}

nonisolated struct FeedQualityFilterCandidate: Equatable, Sendable {
    let viewCount: Int
    let likeCount: Int
    let coinCount: Int
    let uploaderMID: Int64?
    let isAd: Bool
    let isLivePromo: Bool
    let isChargingExclusive: Bool

    init(
        viewCount: Int,
        likeCount: Int,
        coinCount: Int,
        uploaderMID: Int64? = nil,
        isAd: Bool = false,
        isLivePromo: Bool = false,
        isChargingExclusive: Bool = false
    ) {
        self.viewCount = viewCount
        self.likeCount = likeCount
        self.coinCount = coinCount
        self.uploaderMID = uploaderMID
        self.isAd = isAd
        self.isLivePromo = isLivePromo
        self.isChargingExclusive = isChargingExclusive
    }
}

nonisolated enum FeedQualityFilterEngine {
    static func shouldHide(
        _ candidate: FeedQualityFilterCandidate,
        config: FeedQualityFilterConfig,
        followedMIDs: Set<Int64>
    ) -> Bool {
        guard config.isEnabled else {
            return false
        }

        if config.hidesAdCards && candidate.isAd {
            return true
        }
        if config.hidesLivePromoCards && candidate.isLivePromo {
            return true
        }
        if config.hidesChargingExclusiveCards && candidate.isChargingExclusive {
            return true
        }

        if config.exemptsFollowedUPs,
           let uploaderMID = candidate.uploaderMID,
           followedMIDs.contains(uploaderMID) {
            return false
        }

        guard candidate.viewCount >= config.minViewsForRatioCheck else {
            return false
        }

        if config.minLikeToViewRatio > 0 {
            let likeToView = candidate.viewCount > 0
                ? Double(candidate.likeCount) / Double(candidate.viewCount)
                : 0
            if likeToView < config.minLikeToViewRatio {
                return true
            }
        }

        if config.minCoinToLikeRatio > 0 {
            let coinToLike = candidate.likeCount > 0
                ? Double(candidate.coinCount) / Double(candidate.likeCount)
                : 0
            if coinToLike < config.minCoinToLikeRatio {
                return true
            }
        }

        return false
    }
}

@MainActor
final class UploaderLocalRemarkStore: ObservableObject {
    static let remarksStorageKey = "cc.bili.uploader.localRemarks.v1"
    static let globalReplaceStorageKey = "cc.bili.uploader.localRemarksGlobalReplace.v1"

    @Published private(set) var remarks: [String: String]
    @Published var replacesNicknameGlobally: Bool {
        didSet {
            userDefaults.set(replacesNicknameGlobally, forKey: Self.globalReplaceStorageKey)
        }
    }

    private let userDefaults: UserDefaults

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        self.remarks = userDefaults.dictionary(forKey: Self.remarksStorageKey) as? [String: String] ?? [:]
        self.replacesNicknameGlobally = userDefaults.bool(forKey: Self.globalReplaceStorageKey)
    }

    func remark(forMID mid: Int64) -> String? {
        remarks[String(mid)]
    }

    func setRemark(_ remark: String, forMID mid: Int64) {
        let key = String(mid)
        let trimmed = remark.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            remarks.removeValue(forKey: key)
        } else {
            remarks[key] = trimmed
        }
        persistRemarks()
    }

    func displayName(forMID mid: Int64, originalName: String) -> String {
        guard let stored = remark(forMID: mid), !stored.isEmpty else {
            return originalName
        }
        return replacesNicknameGlobally ? stored : "\(originalName)（\(stored)）"
    }

    func exportJSON() -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try? encoder.encode(remarks)
    }

    @discardableResult
    func importJSON(_ data: Data) throws -> Int {
        let decoded = try JSONDecoder().decode([String: String].self, from: data)
        var importedCount = 0
        var updated = remarks

        for (rawKey, rawValue) in decoded {
            let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
            let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, !value.isEmpty else {
                continue
            }
            updated[key] = value
            importedCount += 1
        }

        remarks = updated
        persistRemarks()
        return importedCount
    }

    private func persistRemarks() {
        userDefaults.set(remarks, forKey: Self.remarksStorageKey)
    }
}
