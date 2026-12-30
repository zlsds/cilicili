import Foundation
import Combine

nonisolated struct VideoSubtitleTrack: Decodable, Sendable, Equatable, Identifiable {
    let lan, lanDoc: String
    let isAI: Bool
    let subtitleURL, subtitleURLV2: String?
    var id: String { lan }
    enum CodingKeys: String, CodingKey {
        case lan, type, lanDoc = "lan_doc", subtitleURL = "subtitle_url", subtitleURLV2 = "subtitle_url_v2"
    }
    init(lan: String, lanDoc: String? = nil, isAI: Bool = false, subtitleURL: String? = nil,
        subtitleURLV2: String? = nil) {
        self.lan = lan
        self.lanDoc = lanDoc ?? lan
        self.isAI = isAI
        self.subtitleURL = subtitleURL
        self.subtitleURLV2 = subtitleURLV2
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let lanVal: String = try c.req(.lan)
        lan = lanVal
        lanDoc = try c.opt(.lanDoc) ?? lanVal
        isAI = (c.soft(.type) as Int?) == 1
        subtitleURL = try c.opt(.subtitleURL)
        subtitleURLV2 = try c.opt(.subtitleURLV2)
    }
}

nonisolated struct VideoSubtitleCue: Decodable, Sendable, Equatable {
    let from, to: Double
    let content: String
}

nonisolated final class VideoSubtitleCueCache: @unchecked Sendable {
    static let defaultTTL: TimeInterval = 15 * 60
    static let defaultMaxEntries = 64
    static let shared = VideoSubtitleCueCache()

    private struct Entry {
        let cues: [VideoSubtitleCue]
        let storedAt: Date
    }

    private let lock = NSLock()
    private let ttl: TimeInterval
    private let maxEntries: Int
    private let nowProvider: @Sendable () -> Date
    private var entries: [String: Entry] = [:]

    init(
        ttl: TimeInterval = VideoSubtitleCueCache.defaultTTL,
        maxEntries: Int = VideoSubtitleCueCache.defaultMaxEntries,
        nowProvider: @escaping @Sendable () -> Date = Date.init
    ) {
        self.ttl = max(0, ttl)
        self.maxEntries = max(1, maxEntries)
        self.nowProvider = nowProvider
    }

    func cues(for canonicalURL: String, now: Date? = nil) -> [VideoSubtitleCue]? {
        let current = now ?? nowProvider()
        return lock.withLock {
            guard let entry = entries[canonicalURL] else { return nil }
            if current.timeIntervalSince(entry.storedAt) >= ttl {
                entries.removeValue(forKey: canonicalURL)
                return nil
            }
            return entry.cues
        }
    }

    func store(_ cues: [VideoSubtitleCue], for canonicalURL: String, now: Date? = nil) {
        let current = now ?? nowProvider()
        lock.withLock {
            purgeExpiredLocked(now: current)
            entries[canonicalURL] = Entry(cues: cues, storedAt: current)
            if entries.count > maxEntries {
                let overflow = entries.count - maxEntries
                let oldestKeys = entries.sorted { $0.value.storedAt < $1.value.storedAt }
                    .prefix(overflow)
                    .map(\.key)
                for key in oldestKeys { entries.removeValue(forKey: key) }
            }
        }
    }

    func remove(for canonicalURL: String) {
        lock.withLock { entries.removeValue(forKey: canonicalURL) }
    }

    func reset() {
        lock.withLock { entries.removeAll() }
    }

    private func purgeExpiredLocked(now: Date) {
        entries = entries.filter { now.timeIntervalSince($0.value.storedAt) < ttl }
    }
}

nonisolated struct VideoSubtitleCueList: Decodable, Sendable, Equatable { let body: [VideoSubtitleCue]? }
nonisolated struct VideoPlayerSubtitleInfo: Decodable, Sendable, Equatable { let subtitles: [VideoSubtitleTrack]? }
nonisolated struct VideoPlayerDanmakuMaskInfo: Decodable, Sendable, Equatable {
    let cid, plat, fps, time: Int?
    let maskURL: String?
    enum CodingKeys: String, CodingKey {
        case cid, plat, fps, time
        case maskURL = "mask_url"
    }
    var normalizedURL: URL? {
        guard let raw = maskURL?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let absolute: String
        if raw.hasPrefix("//") { absolute = "https:" + raw }
        else if raw.hasPrefix("http://") { absolute = "https://" + raw.dropFirst("http://".count) }
        else if raw.hasPrefix("https://") { absolute = raw }
        else { absolute = "https://" + raw }
        return URL(string: absolute)
    }
}
nonisolated struct VideoViewPoint: Decodable, Sendable, Equatable {
    let from, to: Double
    let content: String
    let type: Int?
    let imgURL: String?
    enum CodingKeys: String, CodingKey {
        case from, to, content, type
        case imgUrl
        case imgURLSnake = "img_url"
    }
    init(from: Double, to: Double, content: String, type: Int? = nil, imgURL: String? = nil) {
        self.from = from
        self.to = to
        self.content = content
        self.type = type
        self.imgURL = Self.normalizedImageURL(imgURL)
    }
    init(from decoder: Decoder) throws {
        // A broken view point must not discard the rest of the subtitle/mask payload.
        guard let c = try? decoder.container(keyedBy: CodingKeys.self) else {
            self.init(from: 0, to: 0, content: "")
            return
        }
        func seconds(_ key: CodingKeys) -> Double? {
            let value = (try? c.decode(Double.self, forKey: key))
                ?? (try? c.decode(String.self, forKey: key)).flatMap(Double.init)
            guard let value, value.isFinite, abs(value) < Double(Int.max) else { return nil }
            return value
        }
        let type = (try? c.decode(Int.self, forKey: .type))
            ?? (try? c.decode(String.self, forKey: .type)).flatMap(Int.init)
        let rawImageURL = Self.normalizedImageURL(try? c.decodeIfPresent(String.self, forKey: .imgUrl))
            ?? Self.normalizedImageURL(try? c.decodeIfPresent(String.self, forKey: .imgURLSnake))
        let start = seconds(.from)
        self.init(from: start ?? 0, to: start == nil ? 0 : (seconds(.to) ?? 0),
            content: (try? c.decode(String.self, forKey: .content)) ?? "", type: type,
            imgURL: rawImageURL)
    }
    private static func normalizedImageURL(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed.normalizedBiliURL()
    }
}
nonisolated struct VideoPlayerSupplementalInfo: Sendable, Equatable {
    let subtitles: [VideoSubtitleTrack]
    let dmMask: VideoPlayerDanmakuMaskInfo?
    let viewPoints: [VideoViewPoint]
    init(subtitles: [VideoSubtitleTrack], dmMask: VideoPlayerDanmakuMaskInfo?, viewPoints: [VideoViewPoint] = []) {
        self.subtitles = subtitles
        self.dmMask = dmMask
        self.viewPoints = viewPoints
    }
}
nonisolated struct VideoPlayerSubtitlePayload: Decodable, Sendable, Equatable {
    let subtitle: VideoPlayerSubtitleInfo?
    let dmMask: VideoPlayerDanmakuMaskInfo?
    let viewPoints: [VideoViewPoint]?
    enum CodingKeys: String, CodingKey {
        case subtitle
        case dmMask = "dm_mask"
        case viewPoints = "view_points"
    }
}

// One authenticated supplemental response owns all three fields for a logical part.
nonisolated enum VideoSupplementalRequest {
    static let path="/x/player/wbi/v2"
    static func query(aid:Int?,cid:Int,bvid:String?) throws -> [String:String] {
        guard cid>0 else{throw BiliAPIError.missingPayload}
        var query=["cid":String(cid)]
        if let aid,aid>0{query["aid"]=String(aid)}
        if let bvid{
            let canonical=BiliVideoID.canonicalPlayableID(bvid)
            if BiliVideoID.extractBVID(from:canonical)==canonical{query["bvid"]=canonical}
        }
        guard query["aid"] != nil || query["bvid"] != nil else{throw BiliAPIError.missingPayload}
        return query
    }
    static func decode(_ response:BiliResponse<VideoPlayerSubtitlePayload>) throws -> VideoPlayerSupplementalInfo {
        payload(try response.unwrap())
    }
    static func payload(_ value:VideoPlayerSubtitlePayload) -> VideoPlayerSupplementalInfo {
        .init(subtitles:value.subtitle?.subtitles ?? [],dmMask:value.dmMask,viewPoints:value.viewPoints ?? [])
    }
}

/// Host owns its key (media/CID and actual auth/network identity); shared token fences
/// one request and denies stale publication. A successful or failed Mac request is
/// one attempt per context unless explicitly invalidated; mobile's existing retry
/// behavior can opt out of completed-key suppression.
nonisolated struct VideoSupplementalLoadOwnership<Key:Equatable> {
    private var active:(key:Key,token:UUID)?
    private var completed:Key?
    mutating func begin(for key:Key,oncePerContext:Bool=false)->UUID? {
        guard active?.key != key,!oncePerContext || completed != key else{return nil}
        let token=UUID()
        active=(key,token)
        return token
    }
    func owns(_ token:UUID)->Bool {active?.token==token}
    @discardableResult mutating func finish(_ token:UUID)->Bool {
        guard let owner=active,owner.token==token else{return false}
        completed=owner.key;active=nil;return true
    }
    @discardableResult mutating func cancel(_ token:UUID)->Bool {
        guard active?.token==token else{return false}
        active=nil;return true
    }
    mutating func invalidate(){active=nil;completed=nil}
}

/// Official segments belong to one part (cid), not the video's page list or SponsorBlock.
@MainActor final class VideoChapterStore: ObservableObject {
    private var cid: Int?
    @Published private var chapters: [VideoChapterTimeline.Chapter] = []

    func reset() {
        cid = nil
        if !chapters.isEmpty { chapters = [] }
    }

    func replace(with points: [VideoViewPoint], forCID cid: Int) {
        self.cid = cid
        var starts = Set<TimeInterval>()
        chapters = points.compactMap { point -> VideoChapterTimeline.Chapter? in
            guard point.type == 2, point.from.isFinite, point.to.isFinite,
                point.from >= 0, point.to > point.from, point.from < Double(Int.max)
            else { return nil }
            let title = point.content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, starts.insert(point.from).inserted else { return nil }
            return .init(start: point.from, end: point.to, title: title, imgURL: point.imgURL)
        }.sorted { $0.start < $1.start }
    }

    func timeline(forCID currentCID: Int?, duration: TimeInterval?) -> VideoChapterTimeline? {
        guard let cid, cid == currentCID, let duration, duration.isFinite, duration > 0,
            let first = chapters.first, first.start < duration
        else { return nil }
        // Bilibili rounds chapter endpoints to whole seconds, e.g. 670 for a 669.482 s video.
        var visible: [VideoChapterTimeline.Chapter] = []
        for (index, chapter) in chapters.enumerated() {
            guard chapter.start < duration else { break }
            let nextStart = index + 1 < chapters.count ? chapters[index + 1].start : duration
            visible.append(.init(start: chapter.start, end: min(chapter.end, nextStart, duration), title: chapter.title,
                imgURL: chapter.imgURL))
        }
        return VideoChapterTimeline(cid: cid, chapters: visible, duration: duration)
    }
}

nonisolated struct VideoChapterTimeline: Sendable {
    nonisolated struct Chapter: Identifiable, Equatable, Sendable {
        let start, end: TimeInterval
        let title: String
        let imgURL: String?
        var id: TimeInterval { start }
        init(start: TimeInterval, end: TimeInterval, title: String, imgURL: String? = nil) {
            self.start = start
            self.end = end
            self.title = title
            self.imgURL = imgURL
        }
    }
    let cid: Int
    let chapters: [Chapter]
    let duration: TimeInterval
    var stops: [Double] { chapters.compactMap { $0.start > 0 ? $0.start / duration : nil } }

    func current(at time: TimeInterval) -> Chapter? {
        chapters.last { $0.start <= time && (time < $0.end || (time == duration && $0.end == duration)) }
    }

    func progress(for chapter: Chapter) -> Double? {
        guard chapters.contains(where: { $0.start == chapter.start && $0.title == chapter.title }),
            chapter.start < duration else { return nil }
        return chapter.start / duration
    }
}


nonisolated enum VideoSubtitlePreference: String, CaseIterable, Identifiable, Sendable {
    case off, preferNonAI, withoutAI, autoWhenMuted
    static let storageKey="cc.bili.playback.videoSubtitlePreference.v1"
    static func readStored(in defaults:UserDefaults = .standard)->Self{
        defaults.string(forKey:storageKey).flatMap(Self.init(rawValue:)) ?? .off
    }
    var id: String { rawValue }
    var title: String {
        switch self {
        case .off: "关闭"
        case .preferNonAI: "优先非AI字幕"
        case .withoutAI: "跳过AI字幕"
        case .autoWhenMuted: "静音时自动"
        }
    }
    var subtitle: String {
        switch self {
        case .off: "默认不显示字幕，可在播放器字幕按钮中手动开启"
        case .preferNonAI: "优先选择非自动生成（AI）字幕"
        case .withoutAI: "跳过自动生成（AI）字幕；首选轨是 AI 时不显示字幕"
        case .autoWhenMuted: "静音时等同「优先非AI」，非静音时等同「跳过AI」"
        }
    }
    var systemImage: String {
        switch self {
        case .off, .withoutAI: "captions.bubble"
        case .preferNonAI: "captions.bubble.fill"
        case .autoWhenMuted: "speaker.slash.fill"
        }
    }
    func preferredTrack(in tracks: [VideoSubtitleTrack], isMuted: Bool) -> VideoSubtitleTrack? {
        guard let first = tracks.first else { return nil }
        return switch self {
        case .off: nil
        case .preferNonAI: first
        case .withoutAI: first.isAI ? nil : first
        case .autoWhenMuted: (!first.isAI || isMuted) ? first : nil
        }
    }
    static func sortedTracks(_ tracks: [VideoSubtitleTrack]) -> [VideoSubtitleTrack] {
        tracks.enumerated().sorted { lhs, rhs in
            let leftIsChinese = lhs.element.lan.contains("zh")
            let rightIsChinese = rhs.element.lan.contains("zh")
            if leftIsChinese != rightIsChinese { return leftIsChinese }
            if lhs.element.isAI != rhs.element.isAI { return !lhs.element.isAI }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }
}

@MainActor final class VideoDetailSubtitleStore: ObservableObject {
    @MainActor final class CueState: ObservableObject { @Published fileprivate(set) var currentCue: VideoSubtitleCue? }
    @Published private(set) var tracks: [VideoSubtitleTrack] = []
    @Published private(set) var selectableTracksCID: Int?
    @Published private(set) var selectedLan: String?
    @Published private(set) var isLoadingTracks = false
    private var supplementalOwnership=VideoSupplementalLoadOwnership<Int>()
    private(set) var supplementalContext:String?
    private(set) var subtitleCueScope:VideoSubtitleCacheScope?
    private(set) var trackContentGeneration = 0
    @Published private(set) var loadErrorMessage: String?
    let cueState = CueState()
    var currentCue: VideoSubtitleCue? { cueState.currentCue }
    private var cuesByLan: [String: [VideoSubtitleCue]] = [:]
    private var activeCues: [VideoSubtitleCue] = []
    private var lastCueIndex = 0
    var hasTracks: Bool { !tracks.isEmpty }
    func setTracks(_ tracks: [VideoSubtitleTrack], forCID cid: Int? = nil) {
        let sortedTracks = VideoSubtitlePreference.sortedTracks(tracks)
        if self.tracks != sortedTracks { self.tracks = sortedTracks }
        let nextSelectableCID = sortedTracks.isEmpty ? nil : cid
        if selectableTracksCID != nextSelectableCID { selectableTracksCID = nextSelectableCID }
        if sortedTracks.isEmpty { setSelectedLan(nil) }
    }
    func beginTrackLoad(forCID cid: Int,oncePerContext:Bool=false) -> UUID? {
        guard let token=supplementalOwnership.begin(for:cid,oncePerContext:oncePerContext) else{return nil}
        if !isLoadingTracks { isLoadingTracks = true }
        return token
    }
    func ownsTrackLoad(_ token: UUID) -> Bool { supplementalOwnership.owns(token) }
    func finishTrackLoad(_ token: UUID,cancelled:Bool=false) {
        let finished=cancelled ? supplementalOwnership.cancel(token) : supplementalOwnership.finish(token)
        if finished,isLoadingTracks {isLoadingTracks=false}
    }
    func setSupplementalContext(_ key:String,cueScope:VideoSubtitleCacheScope?=nil){
        supplementalContext=key;subtitleCueScope=cueScope
    }
    func invalidateTrackLoad() {
        trackContentGeneration &+= 1
        supplementalOwnership.invalidate()
        supplementalContext=nil;subtitleCueScope=nil
        setTracks([])
        cuesByLan.removeAll()
        setLoadErrorMessage(nil)
        if isLoadingTracks {isLoadingTracks=false}
    }
    func setLoadErrorMessage(_ message: String?) { if loadErrorMessage != message { loadErrorMessage = message } }
    func cues(for lan: String) -> [VideoSubtitleCue]? { cuesByLan[lan] }
    var primaryLoadedCuesForSponsorBlock: [VideoSubtitleCue]? {
        if !activeCues.isEmpty { return activeCues }
        return cuesByLan.values.first { !$0.isEmpty }
    }
    func storeCues(_ cues: [VideoSubtitleCue], for lan: String) {
        let normalizedCues = cues.map { cue in
            guard cue.content.contains("\n") else { return cue }
            return VideoSubtitleCue(
                from: cue.from, to: cue.to, content: cue.content.replacingOccurrences(of: "\n", with: " "))
        }
        cuesByLan[lan] = normalizedCues
        if selectedLan == lan {
            activeCues = normalizedCues
            lastCueIndex = 0
            if cueState.currentCue != nil { cueState.currentCue = nil }
        }
    }
    func setSelectedLan(_ lan: String?) {
        if selectedLan != lan { selectedLan = lan }
        activeCues = lan.flatMap { cuesByLan[$0] } ?? []
        lastCueIndex = 0
        if cueState.currentCue != nil { cueState.currentCue = nil }
    }
    func updateCurrentCue(at time: TimeInterval) {
        let cues = activeCues
        guard !cues.isEmpty else {
            if cueState.currentCue != nil { cueState.currentCue = nil }
            return
        }
        let count = cues.count
        let idx = lastCueIndex < count ? lastCueIndex : 0
        let current = cues[idx]
        let match: VideoSubtitleCue?
        if time >= current.from && time < current.to {
            match = current
        } else if time >= current.to {
            let nextIndex = idx + 1
            if nextIndex < count {
                let next = cues[nextIndex]
                if time < next.from {
                    match = nil
                } else if time < next.to {
                    lastCueIndex = nextIndex
                    match = next
                } else {
                    match = binarySearchCue(at: time, in: cues, low: nextIndex + 1, high: count - 1)
                }
            } else {
                match = nil
            }
        } else if idx == 0 {
            match = nil
        } else {
            match = binarySearchCue(at: time, in: cues, low: 0, high: idx - 1)
        }
        if match != cueState.currentCue { cueState.currentCue = match }
    }
    private func binarySearchCue(
        at time: TimeInterval, in cues: [VideoSubtitleCue], low startLow: Int, high startHigh: Int
    ) -> VideoSubtitleCue? {
        var low = startLow
        var high = startHigh
        while low <= high {
            let mid = (low + high) >> 1
            let cue = cues[mid]
            if time < cue.from {
                high = mid - 1
            } else if time >= cue.to {
                low = mid + 1
            } else {
                lastCueIndex = mid
                return cue
            }
        }
        if high >= 0 && high < cues.count { lastCueIndex = high }
        return nil
    }
}



// Only the exact repository-evidenced subtitle origins and path families.
// Never forward an account cookie/credential or follow a redirect to media hosts.
nonisolated enum VideoSubtitleURLPolicy {
    static let allowedHosts:Set<String>=["aisubtitle.hdslb.com","i0.hdslb.com"]
    static func normalized(_ raw:String)->String{
        let trimmed=raw.trimmingCharacters(in:.whitespacesAndNewlines)
        if trimmed.hasPrefix("//"){return "https:"+trimmed}
        if trimmed.hasPrefix("http://"){return "https://"+trimmed.dropFirst(7)}
        return trimmed.hasPrefix("https://") ? trimmed : "https://"+trimmed
    }
    static func declaredURL(raw:String,track:VideoSubtitleTrack,now:Date=Date())->URL?{
        guard [track.subtitleURLV2,track.subtitleURL].compactMap({$0}).contains(raw) else{return nil}
        let candidate=normalized(raw)
        guard !candidate.contains("\\"),!candidate.unicodeScalars.contains(where:{$0.value<32 || $0.value==127}),
              let c=URLComponents(string:candidate),c.scheme=="https",let host=c.host?.lowercased(),
              allowedHosts.contains(host),c.user==nil,c.password==nil,c.fragment==nil,c.port==nil || c.port==443,
              let url=c.url,url.absoluteString==candidate else{return nil}
        let path=c.percentEncodedPath
        guard !path.lowercased().contains("%2f"),!path.lowercased().contains("%5c"),
              !path.lowercased().contains("%2e"),
              !c.path.split(separator:"/").contains(where:{$0=="." || $0==".."}),
              path.hasPrefix("/bfs/ai_subtitle/") || path.hasPrefix("/bfs/subtitle/"),
              path.lowercased().hasSuffix(".json") else{return nil}
        if let expiry=PlayURLMediaExpiration.expirationTimestamp(in:candidate),
           Date(timeIntervalSince1970:expiry)<=now{return nil}
        return url
    }
}
nonisolated final class VideoSubtitleRedirectFence:NSObject,URLSessionTaskDelegate,@unchecked Sendable {
    func urlSession(_ session:URLSession,task:URLSessionTask,willPerformHTTPRedirection response:HTTPURLResponse,
        newRequest request:URLRequest,completionHandler:@escaping @Sendable(URLRequest?)->Void){completionHandler(nil)}
    func urlSession(_ session:URLSession,task:URLSessionTask,didReceive challenge:URLAuthenticationChallenge,
        completionHandler:@escaping @Sendable(URLSession.AuthChallengeDisposition,URLCredential?)->Void){
        if challenge.protectionSpace.authenticationMethod==NSURLAuthenticationMethodServerTrust{
            completionHandler(.performDefaultHandling,nil)
        }else{completionHandler(.cancelAuthenticationChallenge,nil)}
    }
    func urlSession(_ session:URLSession,didReceive challenge:URLAuthenticationChallenge,
        completionHandler:@escaping @Sendable(URLSession.AuthChallengeDisposition,URLCredential?)->Void){
        if challenge.protectionSpace.authenticationMethod==NSURLAuthenticationMethodServerTrust{
            completionHandler(.performDefaultHandling,nil)
        }else{completionHandler(.cancelAuthenticationChallenge,nil)}
    }
}
nonisolated struct VideoSubtitleCacheScope:Equatable,Sendable {
    let accountMID:Int?
    let credentialVersion:Int
    let guestMode:Bool
    let network:PlaybackCDNRouteHealthScope
    let cid:Int
    func cacheKey(url:URL)->String{
        "subtitle|\(accountMID.map(String.init) ?? "guest")|\(credentialVersion)|\(guestMode)|\(network.key)|\(cid)|"+url.absoluteString
    }
}
nonisolated final class VideoSubtitleCueTransport:@unchecked Sendable {
    static let shared=VideoSubtitleCueTransport()
    static let retryPolicy=BiliNetworkRetryPolicy(label:"subtitle",attempts:2,baseDelayNanoseconds:150_000_000,
        maxDelayNanoseconds:300_000_000,jitterNanoseconds:0,retriesEmptyData:true)
    private let session:URLSession
    init(protocolClasses:[AnyClass]?=nil){
        let config=URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies=false;config.httpCookieStorage=nil;config.urlCredentialStorage=nil;config.urlCache=nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpMaximumConnectionsPerHost=2;config.waitsForConnectivity=false
        config.timeoutIntervalForRequest=6;config.timeoutIntervalForResource=12
        if let protocolClasses{config.protocolClasses=protocolClasses}
        session=URLSession(configuration:config,delegate:VideoSubtitleRedirectFence(),delegateQueue:nil)
    }
    static func makeRequest(_ url:URL)->URLRequest{
        var req=URLRequest(url:url,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:6)
        req.httpMethod="GET";req.httpShouldHandleCookies=false
        req.networkServiceType = .default
        req.setValue(SharedPlaybackTransport.mobileUserAgent,forHTTPHeaderField:"User-Agent")
        req.setValue("https://www.bilibili.com/",forHTTPHeaderField:"Referer")
        req.setValue("https://www.bilibili.com",forHTTPHeaderField:"Origin")
        req.setValue("application/json, text/plain, */*",forHTTPHeaderField:"Accept")
        req.setValue("zh-CN,zh;q=0.9",forHTTPHeaderField:"Accept-Language")
        req.setValue(SharedBiliImageTransport.responseCompressionHeader,forHTTPHeaderField:"Accept-Encoding")
        return req
    }
    static func isExactSuccessfulResponse(_ response:URLResponse,url:URL)->Bool{
        guard let http=response as? HTTPURLResponse,(200...299).contains(http.statusCode),
              http.url==url else{return false}
        return true
    }
    func cues(raw:String,track:VideoSubtitleTrack,scope:VideoSubtitleCacheScope,
        cache:VideoSubtitleCueCache = .shared,coalescer:BiliReadRequestCoalescer = .shared,
        retryPolicy:BiliNetworkRetryPolicy = VideoSubtitleCueTransport.retryPolicy,
        isCurrent:@escaping @Sendable () async -> Bool) async throws->[VideoSubtitleCue]{
        guard scope.cid>0,scope.network.isCurrent(),await isCurrent(),
              let url=VideoSubtitleURLPolicy.declaredURL(raw:raw,track:track) else{throw BiliAPIError.invalidURL}
        try Task.checkCancellation()
        let key=scope.cacheKey(url:url)
        if let cached=cache.cues(for:key){return cached}
        let req=Self.makeRequest(url),session=self.session
        let bytes=try await coalescer.data(for:key,priority:URLSessionTask.lowPriority){ priority in
            let (data,response)=try await BiliNetworkRetry.data(session:session,request:req,
                priority:URLSessionTask.lowPriority,priorityHandle:priority,policy:retryPolicy,beforeAttempt:{
                    guard scope.network.isCurrent(),await isCurrent(),
                          VideoSubtitleURLPolicy.declaredURL(raw:raw,track:track) != nil else{throw CancellationError()}
                })
            guard Self.isExactSuccessfulResponse(response,url:url) else{
                throw BiliAPIError.api(code:(response as? HTTPURLResponse)?.statusCode ?? -1,message:nil)
            }
            guard !data.isEmpty,data.count<=4*1024*1024 else{throw BiliAPIError.emptyData}
            return data
        }
        try Task.checkCancellation()
        guard scope.network.isCurrent(),await isCurrent(),
              VideoSubtitleURLPolicy.declaredURL(raw:raw,track:track) != nil else{throw CancellationError()}
        let cues=(try JSONDecoder.bili.decode(VideoSubtitleCueList.self,from:bytes).body ?? [])
            .filter{$0.from.isFinite && $0.to.isFinite && $0.from>=0 && $0.to>$0.from}
            .sorted{$0.from<$1.from}
        if !cues.isEmpty{cache.store(cues,for:key)}
        return cues
    }
    static func load(track:VideoSubtitleTrack,fetch:(String) async throws->[VideoSubtitleCue]) async throws->[VideoSubtitleCue]{
        var seen=Set<String>(),lastError:Error?
        let candidates=[track.subtitleURLV2,track.subtitleURL].compactMap{$0}.filter{!$0.isEmpty}
        guard !candidates.isEmpty else{throw BiliAPIError.missingPayload}
        for raw in candidates{
            if !seen.insert(VideoSubtitleURLPolicy.normalized(raw)).inserted{continue}
            do{
                try Task.checkCancellation()
                let cues=try await fetch(raw)
                if !cues.isEmpty{return cues}
            }catch is CancellationError{throw CancellationError()}catch{lastError=error}
        }
        if let lastError{throw lastError}
        return []
    }
}
