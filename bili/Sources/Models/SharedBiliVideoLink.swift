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
    case pgcEpisode(Int)
    case pgcSeason(Int)
    case pgcMedia(Int)
    case invalidPart
    case short(URL)

    static func classify(_ text: String) -> Self { classifyInput(text).submission }

    static func classifyInput(_ text: String) -> (submission: Self, sourceURL: URL?) {
        let q = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedID = q.count == 12 && q.prefix(2).caseInsensitiveCompare("BV") == .orderedSame
            ? "BV" + q.dropFirst(2) : q
        if BiliVideoID.extractBVID(from: normalizedID) == normalizedID {
            return (.video(bvid: normalizedID, aid: nil, page: nil, cid: nil), nil)
        }
        if let aid = BiliVideoID.parseSyntheticAVID(q), BiliVideoID.avToBV(aid) != nil {
            return (.video(bvid: nil, aid: aid, page: nil, cid: nil), nil)
        }
        for match in SharedBiliTextLinkExtractor.matches(in: q) {
            // Reject partial host suffix matches from malicious URLs/emails.
            if let range = Range(match.range, in: q), range.lowerBound != q.startIndex {
                let preceding = q[q.index(before: range.lowerBound)]
                if preceding.isASCII && (preceding.isLetter || preceding.isNumber || ".@/_-".contains(preceding)) { continue }
            }
            if let candidate = classifyURL(match.url) { return (candidate, match.url) }
        }
        return (.keyword, nil)
    }

    static func classifyURL(_ url: URL) -> Self? {
        guard url.scheme?.lowercased() == "https" || url.scheme?.lowercased() == "http",
              url.user == nil, url.password == nil, url.port == nil else { return nil }
        if SharedBiliURLPolicy.isShortBiliHost(url.host), !url.path.split(separator: "/").isEmpty {
            return .short(url)
        }
        guard let host = url.host?.lowercased(),
              ["bilibili.com", "www.bilibili.com", "m.bilibili.com"].contains(host) else { return nil }
        if let episode = BiliSharedPGCRoute.routeID(in: url, prefix: "ep") { return .pgcEpisode(episode) }
        if let season = BiliSharedPGCRoute.routeID(in: url, prefix: "ss") { return .pgcSeason(season) }
        let parts=url.path.split(separator: "/")
        if parts.count==3,parts[0]=="bangumi",parts[1]=="media",parts[2].hasPrefix("md") {
            let digits=parts[2].dropFirst(2)
            if !digits.isEmpty,digits.allSatisfy({$0.isASCII && $0.isNumber}),let id=Int(digits),id>0{return .pgcMedia(id)}
        }
        guard url.pathComponents.count == 3, url.pathComponents[1].lowercased() == "video",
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
        func positive(_ key:String) throws -> Int? {
            let matches=query.filter{$0.name.caseInsensitiveCompare(key) == .orderedSame}
            guard !matches.isEmpty else{return nil}
            guard matches.count==1,let raw=matches.first?.value,let value=Int(raw),value>0 else{throw BiliPlaybackLinkPartError.invalid}
            return value
        }
        do{return try .video(bvid:bvid,aid:bvid==nil ? aid:nil,page:positive("p"),cid:positive("cid"))}
        catch{return .invalidPart}
    }
}

nonisolated enum BiliPlaybackLinkPartError:LocalizedError{
    case invalid
    var errorDescription:String?{"链接指定的分P或 CID 与视频不符。"}
}
/// The user-selected link, before /view has vouched for its identity. Constructing a
/// plan does not start IO. An explicit part is never inferred from history or page 1.
nonisolated struct BiliPlaybackLinkAdmission: Sendable {
    enum Lookup {
        case deferred(bvid: String)
        case bvid(String)
        case aid(Int)
        case invalid
    }
    struct IdentityMismatch: Error {}
    struct ExactPart: Equatable, Sendable {
        let bvid: String
        let cid: Int
    }

    let bvid: String?
    let aid: Int?
    let page: Int?
    let cid: Int?

    var lookup: Lookup {
        if let bvid {
            return aid == nil && page == nil && cid == nil ? .deferred(bvid: bvid) : .bvid(bvid)
        }
        if let aid { return .aid(aid) }
        return .invalid
    }

    /// Nomination only, never authority for playback. Early network work also requires
    /// the transport's account/network/policy and cancellation fences.
    var overlapCandidate: ExactPart? {
        guard let bvid, !bvid.isEmpty, let cid, cid > 0 else { return nil }
        return ExactPart(bvid: bvid, cid: cid)
    }

    /// Existing platform IO, not a cache. Only an exact, verified consumer may own the
    /// operation after this call. Cancel must be idempotent, including after completion.
    struct Pending<Handle: Sendable>: Sendable {
        let handle: Handle
        let cancel: @Sendable () -> Void
    }

    /// A single demand-scoped ordering rule for both clients. An adapter without a
    /// provisional transport supplies nil and still uses the same authoritative lookup.
    /// Inline begin/verify preserve the caller's isolation and all of its transport fences.
    func resolve<Detail: Sendable, Handle: Sendable>(
        isolation: isolated (any Actor)? = #isolation,
        begin: (ExactPart) -> Pending<Handle>?,
        fetch: () async throws -> Detail,
        verify: (Detail) throws -> ExactPart?
    ) async throws -> (detail: Detail, part: ExactPart?, pending: Pending<Handle>?) {
        try Task.checkCancellation()
        let candidate=overlapCandidate
        let provisional=candidate.flatMap(begin)
        var transferred=false
        defer { if !transferred { provisional?.cancel() } }
        let detail=try await withTaskCancellationHandler {
            try await fetch()
        } onCancel: { provisional?.cancel() }
        try Task.checkCancellation()
        let part=try verify(detail)
        if let provisional, let part, part == candidate {
            transferred=true
            return (detail,part,provisional)
        }
        return (detail,part,nil)
    }

    /// The only link-part result allowed through navigation. A nil result is intentional:
    /// the caller still owns its ordinary default/history behavior.
    func verifiedPart(actualBVID: String, actualAID: Int?, defaultCID: Int?, pages: [VideoPage]?) throws -> ExactPart? {
        guard bvid == nil || bvid == actualBVID, aid == nil || aid == actualAID else {
            throw IdentityMismatch()
        }
        return try BiliPlaybackLinkPartSelection.selectedCID(page: page, cid: cid, defaultCID: defaultCID, pages: pages)
            .map { ExactPart(bvid: actualBVID, cid: $0) }
    }
}

/// Common one-shot authority for an explicit, /view-verified part and the
/// exact transport scope retained by each adapter. It owns no HTTP, URL,
/// credential or player; a provisional operation is never authority here.
nonisolated final class SharedVerifiedLinkPartClaim<Scope: Equatable & Sendable>: @unchecked Sendable {
    let part: BiliPlaybackLinkAdmission.ExactPart
    let scope: Scope
    let verifiedAt: UInt64
    private let lock = NSLock()
    private var spent = false
    private init(part: BiliPlaybackLinkAdmission.ExactPart, scope: Scope, verifiedAt: UInt64) {
        self.part = part; self.scope = scope; self.verifiedAt = verifiedAt
    }
    static func verified(admission:BiliPlaybackLinkAdmission,authoritativeBVID:String,authoritativeAID:Int?,
        defaultCID:Int?,pages:[VideoPage]?,capturedScope:Scope?,currentScope:Scope?,
        now:UInt64 = DispatchTime.now().uptimeNanoseconds) -> SharedVerifiedLinkPartClaim? {
        guard !Task.isCancelled,let capturedScope,currentScope==capturedScope,
              now<=UInt64.max-20_000_000_000,
              let part=try? admission.verifiedPart(actualBVID:authoritativeBVID,actualAID:authoritativeAID,
                defaultCID:defaultCID,pages:pages),
              part.bvid==authoritativeBVID,part.cid>0 else{return nil}
        return .init(part:part,scope:capturedScope,verifiedAt:now)
    }
    /// A claim is irrevocably spent even on a stale/mismatched attempt.
    /// The adapter still validates real request ownership and policy.
    func take(bvid:String,cid:Int,currentScope:Scope?,now:UInt64 = DispatchTime.now().uptimeNanoseconds)->Bool {
        lock.withLock {
            guard !spent else{return false}
            spent=true
            return !Task.isCancelled && part.bvid==bvid && part.cid==cid && currentScope==scope
                && now>=verifiedAt && now-verifiedAt<=20_000_000_000
        }
    }
}

/// Real explicit-foreground transport reservation. The intent clock and
/// transport identity are minted before /view, never from a measurement tap.
/// A handle may complete while awaiting verification, but it remains private
/// until the exact part, current scope, and one-shot owner claim all agree.
nonisolated final class SharedExplicitLinkRawReservation<Scope:Equatable & Sendable,Handle:Sendable>: @unchecked Sendable {
    struct Transfer:Sendable {
        let handle:Handle
        let ownerID:UUID
        let part:BiliPlaybackLinkAdmission.ExactPart
        let scope:Scope
        let intentAt,verifiedAt:UInt64
    }
    private enum Phase {case reserved,verified,transferred,retired}
    let ownerID:UUID
    let part:BiliPlaybackLinkAdmission.ExactPart
    let scope:Scope
    let intentAt:UInt64
    private let lock=NSLock()
    private var phase:Phase = .reserved
    private var pending:BiliPlaybackLinkAdmission.Pending<Handle>?
    private var verifiedClaim:SharedVerifiedLinkPartClaim<Scope>?
    init?(part:BiliPlaybackLinkAdmission.ExactPart,scope:Scope,ownerID:UUID=UUID(),
        intentAt:UInt64=DispatchTime.now().uptimeNanoseconds) {
        guard !part.bvid.isEmpty,part.cid>0,intentAt<=UInt64.max-20_000_000_000 else{return nil}
        self.part=part;self.scope=scope;self.ownerID=ownerID;self.intentAt=intentAt
    }
    /// The adapter registers its actual owner before starting transport. Late
    /// attachment after cancellation retires the incoming transport immediately.
    @discardableResult func attach(_ handle:Handle,cancel:@escaping @Sendable ()->Void)->Bool {
        let attached=lock.withLock {
            guard (phase == .reserved || phase == .verified),pending==nil else{return false}
            pending = .init(handle:handle,cancel:cancel)
            return true
        }
        if !attached{cancel()}
        return attached
    }
    var isReserved:Bool { lock.withLock{phase == .reserved || phase == .verified} }
    /// Before launch or during the adapter's actual owner checks, reject an
    /// expired/canceled reservation. A transferred owner retains its authority;
    /// its adapter's own cancellation lifetime then governs the raw flight.
    func permitsProducer(ownerID:UUID,now:UInt64=DispatchTime.now().uptimeNanoseconds)->Bool {
        lock.withLock {
            ownerID==self.ownerID && phase != .retired && now>=intentAt && now-intentAt<=20_000_000_000
                && !Task.isCancelled && (pending != nil || phase == .transferred)
        }
    }
    func verify(admission:BiliPlaybackLinkAdmission,authoritativeBVID:String,authoritativeAID:Int?,
        defaultCID:Int?,pages:[VideoPage]?,currentScope:Scope?,
        now:UInt64=DispatchTime.now().uptimeNanoseconds)->Bool {
        let claim=SharedVerifiedLinkPartClaim.verified(admission:admission,authoritativeBVID:authoritativeBVID,
            authoritativeAID:authoritativeAID,defaultCID:defaultCID,pages:pages,capturedScope:scope,
            currentScope:currentScope,now:now)
        let accepted=lock.withLock {
            guard phase == .reserved,now>=intentAt,now-intentAt<=20_000_000_000,
                  let claim,claim.part==part else{return false}
            verifiedClaim=claim;phase = .verified
            return true
        }
        if !accepted{retire()}
        return accepted
    }
    /// Only the registered actual owner may consume the verified reservation.
    /// Rejection retires an untransferred handle; retiring an old route after
    /// transfer cannot cancel the new transport consumer.
    func take(ownerID:UUID,bvid:String,cid:Int,currentScope:Scope?,
        now:UInt64=DispatchTime.now().uptimeNanoseconds)->Transfer? {
        let result:(Transfer?,BiliPlaybackLinkAdmission.Pending<Handle>?)=lock.withLock {
            guard phase == .reserved || phase == .verified else{return (nil,nil)}
            guard phase == .verified,ownerID==self.ownerID,now>=intentAt,now-intentAt<=20_000_000_000,
                  let claim=verifiedClaim,let pending,
                  claim.take(bvid:bvid,cid:cid,currentScope:currentScope,now:now) else {
                let discarded=pending
                pending=nil;verifiedClaim=nil;phase = .retired
                return (nil,discarded)
            }
            self.pending=nil;verifiedClaim=nil;phase = .transferred
            return (.init(handle:pending.handle,ownerID:ownerID,part:part,scope:scope,
                intentAt:intentAt,verifiedAt:claim.verifiedAt),nil)
        }
        result.1?.cancel()
        return result.0
    }
    func retire() {
        let discarded:BiliPlaybackLinkAdmission.Pending<Handle>?=lock.withLock {
            guard phase == .reserved || phase == .verified else{return nil}
            let old=pending
            pending=nil;verifiedClaim=nil;phase = .retired
            return old
        }
        discarded?.cancel()
    }
    deinit { retire() }
}

nonisolated enum BiliPlaybackLinkPartSelection {
    /// Both platforms validate the exact selected part against authoritative detail.
    static func selectedCID(page:Int?,cid:Int?,defaultCID:Int?,pages:[VideoPage]?) throws -> Int? {
        let mapped=page.flatMap{number in pages?.first(where:{$0.page==number})?.cid ?? (number==1 ? defaultCID:nil)}
        if page != nil,mapped==nil{throw BiliPlaybackLinkPartError.invalid}
        if let cid {
            guard cid>0,(defaultCID==cid || pages?.contains(where:{$0.cid==cid})==true),
                  mapped==nil || mapped==cid else{throw BiliPlaybackLinkPartError.invalid}
        }
        return cid ?? mapped
    }
}

nonisolated private final class BiliSearchStopRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
extension BiliSearchSubmission {
    /// Never follow an arbitrary redirect or carry login cookies to short URLs.
    static func resolveShort(_ initial: URL) async throws -> Self {
        let url=try await resolveShortDestinationURL(initial)
        guard let target=classifyURL(url) else{throw URLError(.badURL)}
        if case .short = target {throw URLError(.badURL)}
        return target
    }

    /// Resolve only the allowlisted short-hop hosts. Never fetch the final page;
    /// the app's existing typed route validates it and owns any API request.
    static func resolveShortDestinationURL(_ initial:URL) async throws -> URL {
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
            request.httpShouldHandleCookies=false
            request.setValue(SharedPlaybackTransport.mobileUserAgent,forHTTPHeaderField:"User-Agent")
            let (bytes,rawResponse)=try await session.bytes(for:request)
            bytes.task.cancel()
            guard let response=rawResponse as? HTTPURLResponse,(300...399).contains(response.statusCode),
                  let location=response.value(forHTTPHeaderField:"Location"),
                  let nextURL=URL(string:location,relativeTo:secure)?.absoluteURL,
                  nextURL.user==nil,nextURL.password==nil,nextURL.port==nil,
                  ["https","http"].contains(nextURL.scheme?.lowercased() ?? "") else{break}
            if case .short = classifyURL(nextURL) {url=nextURL;continue}
            if SharedBiliURLPolicy.isBiliHost(nextURL.host){return nextURL}
            break
        }
        throw URLError(.badURL)
    }
}
