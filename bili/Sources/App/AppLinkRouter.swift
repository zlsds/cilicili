import Foundation
import SafariServices
import SwiftUI

struct InAppBrowserItem: Identifiable {
    let id = UUID()
    let url: URL
}

struct InAppBrowserView: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context _: Context) -> SFSafariViewController {
        let configuration = SFSafariViewController.Configuration()
        configuration.entersReaderIfAvailable = false
        return SFSafariViewController(url: url, configuration: configuration)
    }
    func updateUIViewController(_: SFSafariViewController, context _: Context) {}
}

enum AppLinkDestination {
    case video(VideoItem)
    case videoPart(PlaybackLinkVideoPartRoute)
    case referencePending(VideoItem,MobileMacReferencePending,VideoCommentAnchor?)
    case videoComment(VideoCommentRoute)
    case pgc(PgcSeasonRoute)
    case playbackUnavailable(String)
    case liveRoom(LiveRoom)
    case user(VideoOwner)
    case article(ArticleRoute)
    case browser(URL)
}

/// A validated deep-link part is an explicit user selection, never history.
nonisolated struct PlaybackLinkVideoPartRoute:Hashable,Sendable {
    let video:VideoItem
    let selectedCID:Int
    let commentAnchor:VideoCommentAnchor?
    var foregroundReceipt: SharedForegroundLinkReceipt? = nil
    var macReferenceReceipt:MobileMacReferencePlaybackReceipt?=nil
}

nonisolated struct VideoCommentAnchor: Hashable, Sendable {
    let rootID: Int
    let secondaryID: Int?
    init?(rootID: Int?, secondaryID: Int? = nil) {
        guard let rootID, rootID > 0 else { return nil }
        self.rootID = rootID
        self.secondaryID = secondaryID.flatMap { $0 > 0 ? $0 : nil }
    }
    init?(url: URL) {
        let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        self.init(
            rootID: queryItems.firstValue(named: "comment_root_id").flatMap(Int.init),
            secondaryID: queryItems.firstValue(named: "comment_secondary_id").flatMap(Int.init))
    }
}

nonisolated struct VideoCommentRoute: Hashable, Sendable {
    let video: VideoItem
    let anchor: VideoCommentAnchor
}

nonisolated enum AppLinkRouter {
    private static let rawURLTextRegex = try? NSRegularExpression(
        pattern:
            #"(?i)^(?:(?:https?:)?//|www\.|b23\.tv/|bili2233\.cn/|bili22\.cn/|bili23\.cn/|bili33\.cn/|bilibili\.com/|m\.bilibili\.com/|live\.bilibili\.com/)"#
    )
    static func destination(for url: URL, api: BiliAPIClient) async -> AppLinkDestination {
        let unwrappedURL = unwrappedExternalURL(url)
        let normalizedURL = normalizedHTTPURL(unwrappedURL) ?? unwrappedURL
        if let submission=BiliSearchSubmission.classifyURL(normalizedURL) {
            if case .short(let short)=submission {
                if let resolved=try? await BiliSearchSubmission.resolveShortDestinationURL(short) {
                    if let typed=BiliSearchSubmission.classifyURL(resolved) {
                        return await playbackDestination(for:typed,sourceURL:resolved,api:api)
                    }
                    if let destination=await internalDestination(for:resolved,api:api){return destination}
                    return .browser(resolved)
                }
                return .playbackUnavailable("短链接无法解析，请复制完整视频或番剧播放页链接。")
            }
            return await playbackDestination(for:submission,sourceURL:normalizedURL,api:api)
        }
        if let internalDest = await internalDestination(for: normalizedURL, api: api) { return internalDest }
        return .browser(normalizedURL)
    }
    /// Search and in-app links use one typed playback resolver. Exact part/CID
    /// is verified against authoritative detail; it is never replaced by another part.
    static func referencePGCDestination(_ route:PgcSeasonRoute,api:BiliAPIClient) async->AppLinkDestination {
        do {
            let reference=try await api.macReferenceCoordinator.openPGC(route)
            return await MainActor.run{
                .videoPart(.init(video:reference.video,selectedCID:reference.cid,
                    commentAnchor:nil,macReferenceReceipt:reference))
            }
        }catch is CancellationError{return .playbackUnavailable("参考后端请求已取消")}
        catch{return .playbackUnavailable("Mac 参考后端番剧请求失败：\(error.localizedDescription)")}
    }
    static func playbackDestination(for submission:BiliSearchSubmission,sourceURL:URL?,api:BiliAPIClient) async -> AppLinkDestination {
        do {
            if case .short(let short)=submission {
                let resolved=try await BiliSearchSubmission.resolveShortDestinationURL(short)
                guard let target=BiliSearchSubmission.classifyURL(resolved) else{return .playbackUnavailable("短链接不是可播放的视频或番剧。")}
                if case .short=target{return .playbackUnavailable("短链接无法解析。")}
                return await playbackDestination(for:target,sourceURL:resolved,api:api)
            }
            switch submission {
            case .pgcEpisode(let id):
                let route=PgcSeasonRoute(episodeID:id,seasonID:nil,title:"番剧",cover:nil)
                if MacReferencePlaybackMode.isEnabled {return await referencePGCDestination(route,api:api)}
                return .pgc(route)
            case .pgcSeason(let id):
                let route=PgcSeasonRoute(seasonID:id,title:"番剧",cover:nil)
                if MacReferencePlaybackMode.isEnabled {return await referencePGCDestination(route,api:api)}
                return .pgc(route)
            case .pgcMedia:
                return .playbackUnavailable("此链接仅包含番剧媒体编号，请复制该番剧的播放页或具体分集链接。")
            case .invalidPart:
                return .playbackUnavailable("链接指定的分P或 CID 无效。")
            case .video(let bvid,let aid,let page,let cid):
                if MacReferencePlaybackMode.isEnabled {
                    do {
                        let earlyDestination:AppLinkDestination?=try await MainActor.run {
                            try Task.checkCancellation()
                            let anchor=sourceURL.flatMap(VideoCommentAnchor.init(url:))
                            let resume=sourceURL.flatMap(BiliVideoLink.init(url:))?.resumeTime ?? 0
                            // Only an exact current retained shared context may
                            // bypass a new Catalog owner. An explicit time/page
                            // must first resolve through the genuine shared backend.
                            if page==nil,resume<=0.25,
                               let retained=SystemMiniPlayerCoordinator.currentReferenceSession(bvid:bvid,aid:aid,explicitCID:cid),
                               let retainedCID=retained.selectedCID {
                                return .videoPart(.init(video:retained.video,selectedCID:retainedCID,commentAnchor:anchor))
                            }
                            guard let bvid,!bvid.isEmpty else{return nil}
                            let pending=try api.macReferenceCoordinator.beginLink(bvid:bvid,aid:aid,page:page,cid:cid,sourceURL:sourceURL)
                            // No unverified CID/aid metadata is exposed; the route
                            // holds the nomination solely in the owned pending.
                            let seed=VideoItem(bvid:bvid,aid:nil,title:"正在加载",pic:nil,desc:nil,duration:nil,pubdate:nil,
                                owner:nil,stat:nil,cid:nil,pages:nil,dimension:nil)
                            return .referencePending(seed,pending,anchor)
                        }
                        if let earlyDestination{return earlyDestination}
                        // Numeric AV with no known BVID first resolves identity.
                        let reference=try await api.macReferenceCoordinator.open(bvid:bvid,aid:aid,page:page,cid:cid,sourceURL:sourceURL)
                        return await MainActor.run {
                            .videoPart(.init(video:reference.video,selectedCID:reference.cid,
                                commentAnchor:sourceURL.flatMap(VideoCommentAnchor.init(url:)),macReferenceReceipt:reference))
                        }
                    }catch is CancellationError {return .playbackUnavailable("参考后端请求已取消")}
                    catch {return .playbackUnavailable("Mac 参考后端请求失败：\(error.localizedDescription)")}
                }
                let resume=sourceURL.flatMap(BiliVideoLink.init(url:))?.resumeTime
                let video:VideoItem
                let explicitCID:Int?
                var foregroundReceipt: SharedForegroundLinkReceipt? = nil
                let admission=BiliPlaybackLinkAdmission(bvid:bvid,aid:aid,page:page,cid:cid)
                if case .invalid=admission.lookup { return .playbackUnavailable("视频编号无效。") }
                if case .deferred(let bvid)=admission.lookup {
                    explicitCID=nil
                    video=VideoItem(bvid:bvid,aid:nil,title:"正在加载",pic:nil,desc:nil,duration:nil,pubdate:nil,
                        owner:nil,stat:nil,cid:nil,pages:nil,dimension:nil,historyResumeTime:resume)
                }else{
                    do {
                        let originalScope = api.foregroundLinkScope()
                        let resolved=try await admission.resolve(begin:{ _ -> BiliPlaybackLinkAdmission.Pending<Never>? in
                            // The cold route has no proof of UGC and no transport lease.
                            // Do not start a general player/preload request in its place.
                            nil
                        },fetch:{ () async throws -> VideoItem in
                            switch admission.lookup {
                            case .bvid(let value): return try await api.fetchVideoDetail(bvid:value)
                            case .aid(let value): return try await api.fetchVideoDetail(aid:value)
                            case .invalid,.deferred: throw URLError(.badURL)
                            }
                        },verify:{ item in
                            try admission.verifiedPart(actualBVID:item.bvid,actualAID:item.aid,defaultCID:item.cid,pages:item.pages)
                        })
                        let item=resolved.detail, selected=resolved.part?.cid
                        explicitCID=selected
                        if selected != nil, resume == nil || (resume ?? 0) <= 0.25, !item.isPGCEpisode {
                            foregroundReceipt = SharedForegroundLinkReceipt.verified(admission: admission,
                                authoritativeBVID: item.bvid, authoritativeAID: item.aid, defaultCID: item.cid,
                                pages: item.pages, capturedScope: originalScope, currentScope: api.foregroundLinkScope())
                        }
                        video=VideoItem(bvid:item.bvid,aid:item.aid,title:item.title,pic:item.pic,desc:item.desc,duration:item.duration,
                            pubdate:item.pubdate,owner:item.owner,stat:item.stat,cid:selected ?? item.cid,pages:item.pages,dimension:item.dimension,
                            historyResumeTime:resume,historyCID:selected == nil ? item.historyCID:nil,recommendReason:item.recommendReason,
                            recommendationFeedback:item.recommendationFeedback,pgcSeasonID:item.pgcSeasonID,pgcEpisodeID:item.pgcEpisodeID,
                            ugcSeason:item.ugcSeason,isChargingExclusive:item.isChargingExclusive,contentNotice:item.contentNotice,
                            prefersPGCPlaceholder:item.prefersPGCPlaceholder,staff:item.staff)
                    } catch is BiliPlaybackLinkAdmission.IdentityMismatch {
                        return .playbackUnavailable("视频编号与返回内容不符。")
                    }
                }
                let anchor=sourceURL.flatMap(VideoCommentAnchor.init(url:))
                if let explicitCID{return .videoPart(.init(video:video,selectedCID:explicitCID,commentAnchor:anchor,foregroundReceipt:foregroundReceipt))}
                if let anchor{return .videoComment(.init(video:video,anchor:anchor))}
                return .video(video)
            case .keyword,.short:return .playbackUnavailable("无法识别此播放链接。")
            }
        } catch is CancellationError {return .playbackUnavailable("已取消")}
        catch {return .playbackUnavailable("无法打开视频："+error.localizedDescription)}
    }

    static func isHomeDeepLink(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "cilicili",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              (components.host ?? "").lowercased() == "home"
        else { return false }
        return url.pathComponents.filter { $0 != "/" && !$0.isEmpty }.isEmpty
    }
    static func canHandle(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return ["http", "https", "bilibili", "cilicili"].contains(scheme)
    }
    static func unwrappedExternalURL(_ url: URL) -> URL {
        guard let scheme = url.scheme?.lowercased(), scheme == "bilibili" || scheme == "cilicili" else { return url }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let queryItems = components?.queryItems ?? []
        for key in ["url", "target", "jump_url", "link"] {
            if let raw = queryItems.firstValue(named: key), let http = normalizedHTTPURLString(raw),
                let resolved = URL(string: http)
            {
                return resolved
            }
        }
        let host = (components?.host ?? "").lowercased()
        let pathSegments = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
        let queryString = components?.percentEncodedQuery.map { "?\($0)" } ?? ""
        guard let first = pathSegments.first, !first.isEmpty else { return url }
        switch host {
        case "video":
            let normalized =
                (first.uppercased().hasPrefix("BV") || first.lowercased().hasPrefix("av"))
                ? first : (first.allSatisfy(\.isNumber) ? "av\(first)" : first)
            return URL(string: "https://www.bilibili.com/video/\(normalized)\(queryString)") ?? url
        case "bangumi", "pgc":
            if pathSegments.count >= 2 {
                let kind = pathSegments[0].lowercased()
                let id = pathSegments[1]
                if !id.isEmpty, kind == "season" || kind == "ep" || kind == "episode" {
                    let prefixTag = kind == "season" ? "ss" : "ep"
                    let prefix = id.lowercased().hasPrefix(prefixTag) ? id : "\(prefixTag)\(id)"
                    return URL(string: "https://www.bilibili.com/bangumi/play/\(prefix)\(queryString)") ?? url
                }
            } else {
                let prefix =
                    first.lowercased().hasPrefix("ss") || first.lowercased().hasPrefix("ep") ? first : "ss\(first)"
                return URL(string: "https://www.bilibili.com/bangumi/play/\(prefix)\(queryString)") ?? url
            }
        case "article", "read":
            let cv = first.lowercased().hasPrefix("cv") ? first : "cv\(first)"
            return URL(string: "https://www.bilibili.com/read/\(cv)\(queryString)") ?? url
        case "opus": return URL(string: "https://www.bilibili.com/opus/\(first)\(queryString)") ?? url
        case "space", "author": return URL(string: "https://space.bilibili.com/\(first)\(queryString)") ?? url
        case "live": return URL(string: "https://live.bilibili.com/\(first)\(queryString)") ?? url
        default: break
        }
        return url
    }
    static func displayTitle(for url: URL) -> String {
        let normalizedURL = normalizedHTTPURL(url) ?? url
        if let target=BiliSearchSubmission.classifyURL(normalizedURL) {
            switch target {
            case .pgcEpisode,.pgcSeason,.pgcMedia:return "打开番剧"
            default:break
            }
        }
        if BiliVideoLink(url: normalizedURL) != nil { return "打开视频" }
        if liveRoom(from: normalizedURL) != nil { return "打开直播间" }
        if userOwner(from: normalizedURL) != nil { return "打开用户" }
        if isShortBiliHost(normalizedURL.host) { return "打开链接" }
        guard let host = normalizedURL.host else { return "查看链接" }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
    static func inlineTitle(for url: URL, title rawTitle: String? = nil) -> String {
        let trimmed = rawTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmed.isEmpty, normalizedHTTPURLString(trimmed) == nil, !looksLikeRawURLText(trimmed) { return trimmed }
        return displayTitle(for: url)
    }
    static func normalizedHTTPURL(_ url: URL) -> URL? { SharedBiliURLPolicy.normalizedHTTPURL(url) }
    static func normalizedHTTPURLString(_ rawValue: String) -> String? { SharedBiliURLPolicy.normalizedHTTPURLString(rawValue) }
    static func commentAnchor(for url: URL) -> VideoCommentAnchor? {
        let normalizedURL = normalizedHTTPURL(url) ?? url
        return BiliVideoLink(url: normalizedURL) != nil ? VideoCommentAnchor(url: normalizedURL) : nil
    }
    static func userOwner(from url: URL) -> VideoOwner? {
        let url = normalizedHTTPURL(url) ?? url
        guard isBiliHost(url.host), url.host?.lowercased() == "space.bilibili.com",
            let mid = url.pathComponents.dropFirst().compactMap({
                Int($0.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
            }).first, mid > 0
        else { return nil }
        let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let name = queryItems.firstValue(named: "name") ?? queryItems.firstValue(named: "uname") ?? "用户主页"
        return VideoOwner(mid: mid, name: name, face: queryItems.firstValue(named: "face")?.normalizedBiliURL())
    }
    private static func internalDestination(for normalizedURL: URL, api: BiliAPIClient) async -> AppLinkDestination? {
        if let videoLink = BiliVideoLink(url: normalizedURL), let video = await videoItem(for: videoLink, api: api) {
            return commentAnchor(for: normalizedURL).map { .videoComment(VideoCommentRoute(video: video, anchor: $0)) }
                ?? .video(video)
        }
        if let room = liveRoom(from: normalizedURL) { return .liveRoom(room) }
        if let owner = userOwner(from: normalizedURL) { return .user(owner) }
        let source = ArticleRoute.parseSource(from: normalizedURL)
        if case .url = source { return nil }
        return .article(ArticleRoute(source: source, title: "专栏", webURL: normalizedURL))
    }
    private static func videoItem(for link: BiliVideoLink, api: BiliAPIClient) async -> VideoItem? {
        if let bvid = link.bvid {
            return VideoItem(
                bvid: bvid, aid: link.aid, title: "正在加载", pic: nil, desc: nil, duration: nil, pubdate: nil, owner: nil,
                stat: nil, cid: nil, pages: nil, dimension: nil, historyResumeTime: link.resumeTime, historyCID: nil)
        }
        guard let aid = link.aid, let item = try? await api.fetchVideoDetail(aid: aid) else { return nil }
        guard let resumeTime = link.resumeTime, resumeTime > 0.25 else { return item }
        return VideoItem(
            bvid: item.bvid, aid: item.aid, title: item.title, pic: item.pic, desc: item.desc, duration: item.duration,
            pubdate: item.pubdate, owner: item.owner, stat: item.stat, cid: item.cid, pages: item.pages,
            dimension: item.dimension, historyResumeTime: resumeTime, historyCID: item.historyCID)
    }
    private static func liveRoom(from url: URL) -> LiveRoom? {
        guard isBiliHost(url.host), url.host?.lowercased().contains("live.bilibili.com") == true,
            url.pathComponents.count >= 2,
            let roomID = url.pathComponents.dropFirst().compactMap({
                Int($0.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
            }).first, roomID > 0
        else { return nil }
        return LiveRoom(
            roomID: roomID, title: "正在进入直播间", uname: "直播间", uid: nil, face: nil, cover: nil, keyframe: nil, online: nil,
            areaName: nil, parentAreaName: nil, liveStatus: 1)
    }
    private static func resolvedRedirectURL(from url: URL) async -> URL? {
        try? await BiliSearchSubmission.resolveShortDestinationURL(url)
    }
    static func isShortBiliURL(_ url: URL) -> Bool { isShortBiliHost(url.host) }
    static func resolveShortBiliRedirectURL(from url: URL) async -> URL? {
        guard isShortBiliHost(url.host) else { return nil }
        return await resolvedRedirectURL(from: url)
    }
    fileprivate static func isBiliHost(_ host: String?) -> Bool { SharedBiliURLPolicy.isBiliHost(host) }
    fileprivate static func isShortBiliHost(_ host: String?) -> Bool { SharedBiliURLPolicy.isShortBiliHost(host) }
    private static func looksLikeRawURLText(_ value: String) -> Bool {
        guard let regex = rawURLTextRegex else { return false }
        return regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil
    }
}

extension EnvironmentValues {
    @Entry var openAppURLAction: ((URL) -> Void)? = nil
    @Entry var openVideoAction: ((VideoItem) -> Void)? = nil
    @Entry var openLiveRoomAction: ((LiveRoom) -> Void)? = nil
    @Entry var prewarmVideoRouteAction: ((VideoItem) -> Void)? = nil
    @Entry var speculateVideoRouteAction: ((VideoItem) -> Void)? = nil
    @Entry var openPgcSeasonRouteAction: ((PgcSeasonRoute) -> Void)? = nil
    @Entry var openVideoOwnerRouteAction: ((VideoOwner) -> Void)? = nil
    @Entry var shouldAllowVideoRouteTap: (() -> Bool)? = nil
}

struct AppLinkButton<Label: View>: View {
    let url: URL
    @ViewBuilder let label: () -> Label
    @Environment(\.openAppURLAction) private var openAppURL
    var body: some View {
        if let openAppURL {
            Button(action: { openAppURL(url) }, label: label).buttonStyle(.plain)
        } else {
            Link(destination: url, label: label)
        }
    }
}

enum BiliTextLinkExtractor {
    private static let mediaHints = ["icon", "image", "img", "pic", "cover", "avatar", "face", "gif", "webp"]
    static func matches(in text: String?) -> [BiliTextLinkMatch] { SharedBiliTextLinkExtractor.matches(in: text) }
    static func urls(in content: CommentContent?) -> [URL] {
        guard let content else { return [] }
        return (urls(in: content.message) + urls(in: content.jumpURLs)).removingDuplicateURLs()
    }
    static func urls(in text: String?) -> [URL] { matches(in: text).map(\.url).removingDuplicateURLs() }
    static func urls(in value: DynamicJSONValue?) -> [URL] {
        guard let value else { return [] }
        switch value {
        case .string(let string), .number(let string): return urls(in: string)
        case .array(let values): return values.flatMap { urls(in: $0) }.removingDuplicateURLs()
        case .object(let object):
            let preferredKeys = ["jump_url", "jumpUrl", "url", "uri", "link", "native_url", "raw_url"]
            var result = object.keys.flatMap { urls(in: $0) } + preferredKeys.flatMap { urls(in: object[$0]) }
            for (key, child) in object where !preferredKeys.contains(key) {
                let lower = key.lowercased()
                let isNavKey =
                    (lower.contains("url") || lower.contains("uri") || lower.contains("link"))
                    && !mediaHints.contains(where: lower.contains)
                if isNavKey || child.isContainer { result.append(contentsOf: urls(in: child)) }
            }
            return result.removingDuplicateURLs()
        case .bool, .null: return []
        }
    }
    static func urls(in segments: [DynamicTextSegment]) -> [URL] {
        segments.compactMap { segment -> URL? in
            guard case .link(_, let rawURL) = segment, let normalized = AppLinkRouter.normalizedHTTPURLString(rawURL)
            else { return nil }
            return URL(string: normalized)
        }.removingDuplicateURLs()
    }
}

extension DynamicJSONValue {
    fileprivate var isContainer: Bool {
        switch self {
        case .array, .object: true
        case .string, .number, .bool, .null: false
        }
    }
}

extension Array where Element == URL {
    fileprivate nonisolated func removingDuplicateURLs() -> [URL] {
        var seen = Set<String>()
        return filter { seen.insert($0.absoluteString).inserted }
    }
}

struct VideoOwnerRouteLink<Label: View>: View {
    let owner: VideoOwner
    @ViewBuilder let label: () -> Label
    @Environment(\.openVideoOwnerRouteAction) private var openVideoOwnerRoute
    @Environment(\.shouldAllowVideoRouteTap) private var shouldAllowVideoRouteTap
    var body: some View {
        if let openVideoOwnerRoute {
            Button {
                guard shouldAllowVideoRouteTap?() ?? true else { return }
                openVideoOwnerRoute(owner)
            } label: {
                label()
            }.buttonStyle(.plain)
        } else {
            NavigationLink(value: owner, label: label).buttonStyle(.plain)
        }
    }
}

struct VideoRouteLink<Label: View>: View {
    let video: VideoItem
    let onOpen: (() -> Void)?
    @ViewBuilder let label: () -> Label
    @Environment(\.openVideoAction) private var openVideo
    @Environment(\.prewarmVideoRouteAction) private var prewarmVideoRoute
    @Environment(\.speculateVideoRouteAction) private var speculateVideoRoute
    @Environment(\.shouldAllowVideoRouteTap) private var shouldAllowVideoRouteTap
    init(_ video: VideoItem, onOpen: (() -> Void)? = nil, @ViewBuilder label: @escaping () -> Label) {
        self.video = video
        self.onOpen = onOpen
        self.label = label
    }
    var body: some View {
        if let openVideo {
            Button {
                guard shouldAllowVideoRouteTap?() ?? true else { return }
                let intent=StartupTapMeasurementLedger.shared.begin(bvid:video.bvid,cid:video.cid,source:"routeButton")
                onOpen?()
                prewarmVideoRoute?(video)
                StartupAcceptedActionContext.$intent.withValue(intent){openVideo(video)}
            } label: {
                label()
            }.buttonStyle(VideoRoutePrewarmButtonStyle(animatesPress: false) { speculateVideoRoute?(video) })
        } else {
            NavigationLink(value: video, label: label).buttonStyle(
                VideoRoutePrewarmButtonStyle(animatesPress: true) {
                    onOpen?()
                    speculateVideoRoute?(video)
                })
        }
    }
}

private struct VideoRoutePrewarmButtonStyle: ButtonStyle {
    let animatesPress: Bool
    let onPress: () -> Void
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.contentShape(Rectangle()).opacity(animatesPress && configuration.isPressed ? 0.94 : 1)
            .scaleEffect(animatesPress && configuration.isPressed ? 0.985 : 1).animation(
                animatesPress ? .smooth(duration: 0.12) : nil, value: configuration.isPressed
            ).onChange(of: configuration.isPressed) { _, isPressed in if isPressed { onPress() } }
    }
}
