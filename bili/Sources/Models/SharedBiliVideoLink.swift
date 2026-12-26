import Foundation

nonisolated enum SharedBiliURLPolicy {
    private static let shortHosts: Set<String> = ["b23.tv", "bili2233.cn", "bili22.cn", "bili23.cn", "bili33.cn"]
    private static let bareBiliPrefixes = [
        "www.", "b23.tv/", "bili2233.cn/", "bili22.cn/", "bili23.cn/", "bili33.cn/", "bilibili.com/", "m.bilibili.com/",
        "live.bilibili.com/",
    ]
    static func normalizedHTTPURL(_ url: URL) -> URL? {
        normalizedHTTPURLString(url.absoluteString).flatMap(URL.init(string:))
    }
    static func normalizedHTTPURLString(_ rawValue: String) -> String? {
        var value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        value = value.normalizedBiliURL()
        if bareBiliPrefixes.contains(where: value.hasPrefix) { value = "https://\(value)" }
        guard let components = URLComponents(string: value), let scheme = components.scheme?.lowercased(),
            scheme == "http" || scheme == "https", components.host?.isEmpty == false
        else { return nil }
        return value
    }
    static func isBiliHost(_ host: String?) -> Bool {
        guard let host = host?.lowercased() else { return false }
        return host == "bilibili.com" || host.hasSuffix(".bilibili.com")
    }
    static func isShortBiliHost(_ host: String?) -> Bool {
        host.map { shortHosts.contains($0.lowercased()) } ?? false
    }
}

nonisolated struct BiliVideoLink {
    private static let bvidRegex = try? NSRegularExpression(pattern: #"(?i)\b(BV[0-9A-Za-z]{8,})\b"#)
    private static let aidRegex = try? NSRegularExpression(pattern: #"(?i)(?:^|/|[?&])av(\d+)"#)
    private static let normalizedBVIDRegex = try? NSRegularExpression(pattern: #"(?i)^BV[0-9A-Za-z]{8,}$"#)
    private static let hmsTimeRegex = try? NSRegularExpression(
        pattern: #"(?i)^\s*(?:(\d+(?:\.\d+)?)h)?(?:(\d+(?:\.\d+)?)m)?(?:(\d+(?:\.\d+)?)s?)?\s*$"#)
    let bvid: String?
    let aid: Int?
    let resumeTime: TimeInterval?
    init?(url: URL) {
        guard SharedBiliURLPolicy.normalizedHTTPURL(url) != nil,
            SharedBiliURLPolicy.isBiliHost(url.host) || SharedBiliURLPolicy.isShortBiliHost(url.host)
        else { return nil }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let queryItems = components?.queryItems ?? []
        let resolvedBVID =
            queryItems.firstValue(named: "bvid").flatMap(Self.normalizedBVID) ?? Self.firstCapture(
                of: Self.bvidRegex, in: url.path
            ).flatMap(Self.normalizedBVID)
            ?? Self.firstCapture(of: Self.bvidRegex, in: url.absoluteString).flatMap(Self.normalizedBVID)
        let resolvedAID =
            queryItems.firstValue(named: "aid").flatMap(Int.init)
            ?? Self.firstCapture(of: Self.aidRegex, in: url.path).flatMap(Int.init)
        guard resolvedBVID != nil || resolvedAID != nil else { return nil }
        bvid = resolvedBVID
        aid = resolvedAID
        resumeTime = Self.resumeTime(queryItems: queryItems, fragment: components?.fragment)
    }
    private static func firstCapture(of regex: NSRegularExpression?, in value: String) -> String? {
        guard let regex,
            let match = regex.firstMatch(in: value, range: NSRange(value.startIndex..<value.endIndex, in: value)),
            let range = Range(match.range(at: 1), in: value)
        else { return nil }
        return String(value[range])
    }
    private static func normalizedBVID(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let regex = normalizedBVIDRegex,
            regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)) != nil
        else { return nil }
        return "BV\(trimmed.dropFirst(2))"
    }
    private static func resumeTime(queryItems: [URLQueryItem], fragment: String?) -> TimeInterval? {
        for key in ["t", "start", "time"] {
            if let parsed = parseTime(queryItems.firstValue(named: key)) { return parsed }
        }
        if let startProgress = queryItems.firstValue(named: "start_progress").flatMap(Double.init), startProgress > 0 {
            return startProgress / 1000
        }
        if let fragment, fragment.hasPrefix("t="), let parsed = parseTime(String(fragment.dropFirst(2))) {
            return parsed
        }
        return nil
    }
    private static func parseTime(_ value: String?) -> TimeInterval? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        if let seconds = Double(value), seconds > 0 { return seconds }
        guard let regex = hmsTimeRegex,
            let match = regex.firstMatch(in: value, range: NSRange(value.startIndex..<value.endIndex, in: value))
        else { return nil }
        func num(_ index: Int) -> Double {
            guard match.numberOfRanges > index, match.range(at: index).location != NSNotFound,
                let range = Range(match.range(at: index), in: value)
            else { return 0 }
            return Double(value[range]) ?? 0
        }
        let total = num(1) * 3600 + num(2) * 60 + num(3)
        return total > 0 ? total : nil
    }
}

extension Array where Element == URLQueryItem {
    nonisolated func firstValue(named name: String) -> String? {
        first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

nonisolated enum SharedBiliTextLinkExtractor {
    private static let linkMatchRegex = try? NSRegularExpression(
        pattern:
            #"(?i)(?:(?:https?:)?//|www\.|b23\.tv/|bili2233\.cn/|bili22\.cn/|bili23\.cn/|bili33\.cn/|bilibili\.com/|m\.bilibili\.com/|live\.bilibili\.com/)[^\s<>"']+"#
    )
    private static let trailingPunctuation = CharacterSet(charactersIn: ".,，。!！?？;；:：、)]}）】》\"'")
    private static let mediaHints = ["icon", "image", "img", "pic", "cover", "avatar", "face", "gif", "webp"]
    private static func containsPotentialLinkPrefix(_ text: String) -> Bool {
        var prev3: UInt8 = 0
        var prev2: UInt8 = 0
        var prev1: UInt8 = 0
        for byte in text.utf8 {
            if byte == 0x2F { return true } // '/' covers "//", "b23.tv/", "bilibili.com/", etc.
            if byte == 0x2E, (prev3 | 0x20) == 0x77, (prev2 | 0x20) == 0x77, (prev1 | 0x20) == 0x77 {
                return true // case-insensitive "www."
            }
            prev3 = prev2
            prev2 = prev1
            prev1 = byte
        }
        return false
    }
    static func matches(in text: String?) -> [BiliTextLinkMatch] {
        guard let text, !text.isEmpty, containsPotentialLinkPrefix(text), let regex = linkMatchRegex else {
            return []
        }
        return regex.matches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)).compactMap { match in
            guard let textRange = Range(match.range, in: text) else { return nil }
            var trimmed = String(text[textRange])
            while let last = trimmed.last, let scalar = String(last).unicodeScalars.first,
                trailingPunctuation.contains(scalar)
            { trimmed.removeLast() }
            guard !trimmed.isEmpty, let normalized = SharedBiliURLPolicy.normalizedHTTPURLString(trimmed),
                let url = URL(string: normalized)
            else { return nil }
            return BiliTextLinkMatch(
                range: NSRange(location: match.range.location, length: (trimmed as NSString).length), url: url)
        }
    }
}

nonisolated struct BiliTextLinkMatch: Hashable {
    let range: NSRange
    let url: URL
}


nonisolated enum BiliSearchSubmission: Equatable {
    case keyword
    case video(bvid: String?, aid: Int?, page: Int?, cid: Int?)
    case short(URL)

    static func classify(_ text: String) -> Self {
        let q = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedID = q.count == 12 && q.prefix(2).caseInsensitiveCompare("BV") == .orderedSame
            ? "BV" + q.dropFirst(2) : q
        if BiliVideoID.extractBVID(from: normalizedID) == normalizedID {
            return .video(bvid: normalizedID, aid: nil, page: nil, cid: nil)
        }
        if let aid = BiliVideoID.parseSyntheticAVID(q), BiliVideoID.avToBV(aid) != nil {
            return .video(bvid: nil, aid: aid, page: nil, cid: nil)
        }
        for match in SharedBiliTextLinkExtractor.matches(in: q) {
            // Reject partial host suffix matches from malicious URLs/emails.
            if let range = Range(match.range, in: q), range.lowerBound != q.startIndex {
                let preceding = q[q.index(before: range.lowerBound)]
                if preceding.isASCII && (preceding.isLetter || preceding.isNumber || ".@/_-".contains(preceding)) { continue }
            }
            if let candidate = classifyURL(match.url) { return candidate }
        }
        return .keyword
    }

    static func classifyURL(_ url: URL) -> Self? {
        guard url.scheme?.lowercased() == "https" || url.scheme?.lowercased() == "http",
              url.user == nil, url.password == nil, url.port == nil else { return nil }
        if SharedBiliURLPolicy.isShortBiliHost(url.host), !url.lastPathComponent.isEmpty {
            return .short(url)
        }
        guard let host = url.host?.lowercased(),
              ["bilibili.com", "www.bilibili.com", "m.bilibili.com"].contains(host),
              url.pathComponents.count == 3, url.pathComponents[1].lowercased() == "video",
              let parsed = BiliVideoLink(url: url) else { return nil }
        let pathID = url.lastPathComponent
        let normalizedID = "BV" + pathID.dropFirst(2)
        let bvid = parsed.bvid.flatMap { id -> String? in
            guard pathID.prefix(2).caseInsensitiveCompare("BV") == .orderedSame,
                  normalizedID == id, BiliVideoID.extractBVID(from: id) == id else { return nil }
            return id
        }
        let aid = BiliVideoID.parseSyntheticAVID(pathID)
        guard bvid != nil || (aid.flatMap(BiliVideoID.avToBV) != nil && aid == parsed.aid) else { return nil }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func positive(_ key: String) -> Int? { query.firstValue(named: key).flatMap(Int.init).flatMap { $0 > 0 ? $0 : nil } }
        return .video(bvid: bvid, aid: bvid == nil ? aid : nil, page: positive("p"), cid: positive("cid"))
    }
}

#if os(macOS)
private final class BiliSearchStopRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
extension BiliSearchSubmission {
    /// Never follow an arbitrary redirect or carry login cookies to short URLs.
    static func resolveShort(_ initial: URL) async throws -> Self {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false; config.httpCookieStorage = nil
        config.urlCredentialStorage = nil; config.timeoutIntervalForRequest = 4
        let session = URLSession(configuration: config, delegate: BiliSearchStopRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var url = initial
        var visited = Set<URL>()
        for _ in 0..<4 {
            try Task.checkCancellation()
            guard case .short = classifyURL(url), visited.insert(url).inserted else { break }
            // Always use HTTPS for allowlisted short hosts.
            guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { break }
            components.scheme = "https"
            guard let secure = components.url else { break }
            var request = URLRequest(url: secure)
            request.httpMethod = "GET"; request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
            let (_, rawResponse) = try await session.data(for: request)
            guard let response = rawResponse as? HTTPURLResponse, (300...399).contains(response.statusCode),
                  let location = response.value(forHTTPHeaderField: "Location"),
                  let nextURL = URL(string: location, relativeTo: secure)?.absoluteURL,
                  let next = classifyURL(nextURL) else { break }
            if case .video = next { return next }
            url = nextURL
        }
        throw URLError(.badURL)
    }
}
#endif
