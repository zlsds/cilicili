import Foundation
import QuartzCore
import Combine

// A persisted presentation snapshot, not a second service model. Older v3 history remains decodable.
struct Movie: Codable, Identifiable, Hashable, Sendable {
    let bvid: String
    let title: String
    let pic: String?
    let owner: Owner?
    let duration: Int?
    let viewCount: Int?
    let aid: Int?
    let reason: String?
    let startupCID: Int?
    let pgcSeasonID:Int?
    let pgcEpisodeID:Int?
    var isPGC:Bool{(pgcEpisodeID ?? 0)>0}
    var id: String { bvid }
    struct Owner: Codable, Hashable, Sendable {
        let name: String?
        var mid: Int? = nil
        var face: String? = nil

        init(name: String?, mid: Int? = nil, face: String? = nil) {
            self.name = name; self.mid = mid; self.face = face
        }

        init(_ owner: VideoOwner) {
            self.init(name: owner.name, mid: owner.mid > 0 ? owner.mid : nil, face: owner.face)
        }
    }
    init(bvid:String,title:String,pic:String?,owner:Owner?,duration:Int?=nil,viewCount:Int?=nil,aid:Int?=nil,reason:String?=nil,startupCID:Int?=nil,pgcSeasonID:Int?=nil,pgcEpisodeID:Int?=nil){
        self.bvid=bvid;self.title=title;self.pic=pic;self.owner=owner;self.duration=duration;self.viewCount=viewCount;self.aid=aid;self.reason=reason;self.startupCID=startupCID
        self.pgcSeasonID=pgcSeasonID;self.pgcEpisodeID=pgcEpisodeID
    }
    init(_ video:VideoItem){self.init(bvid:video.bvid,title:video.title,pic:video.pic,owner:video.owner.map(Owner.init),duration:video.duration,viewCount:video.stat?.view,aid:video.aid,reason:video.recommendReason,startupCID:video.cid ?? video.pages?.first?.cid,pgcSeasonID:video.pgcSeasonID,pgcEpisodeID:video.pgcEpisodeID)}
}
// Desktop-specific projection of rich dynamic feed cards. Unsupported cards remain omitted.
struct MacDynamicVideoPage:Decodable,Sendable{
    let items:[Item]?; let offset:String?; let hasMore:Bool?
    enum CodingKeys:String,CodingKey{case items,offset,hasMore="has_more"}
    struct Item:Decodable,Sendable{let modules:Modules?}
    struct Modules:Decodable,Sendable{
        let author:VideoOwner?;let dynamic:Dynamic?
        enum CodingKeys:String,CodingKey{case author="module_author",dynamic="module_dynamic"}
    }
    struct Dynamic:Decodable,Sendable{let major:Major?}
    struct Major:Decodable,Sendable{let archive:Archive?}
    struct Archive:Decodable,Sendable{
        let bvid,title,cover,desc:String?;let aid:Int?;let durationText:String?
        enum CodingKeys:String,CodingKey{case bvid,title,cover,desc,aid,durationText="duration_text"}
        init(from decoder:Decoder)throws{let c=try decoder.container(keyedBy:CodingKeys.self);bvid=c.lossyStr(.bvid);title=c.lossyStr(.title);cover=c.lossyStr(.cover);desc=c.lossyStr(.desc);aid=c.lossyInt(.aid);durationText=c.lossyStr(.durationText)}
    }
    func movies()->[Movie]{
        var seen=Set<String>()
        return (items ?? []).compactMap{item in
            guard let a=item.modules?.dynamic?.major?.archive,let b=a.bvid,let t=a.title,
                BiliVideoID.extractBVID(from:b)==b,seen.insert(b).inserted else{return nil}
            return Movie(bvid:b,title:t,pic:a.cover,owner:item.modules?.author.map(Movie.Owner.init),duration:parseColonDurationSeconds(a.durationText),aid:a.aid)
        }
    }
}
// The AppKit row projects the fields used by the mobile Web comment row.
nonisolated struct MacCommentPreview: Decodable, Identifiable, Equatable, Sendable {
    let rpid: Int
    let rootID, parentID, dialogID: Int?
    let member: Member?
    var replies: [MacCommentPreview]
    let content: Content?
    var like: Int?
    var rcount: Int?
    let ctime: Int?
    var likeState: Int?
    var isPinned: Bool
    var id: Int { rpid }
    var isLiked: Bool { likeState == 1 }

    enum CodingKeys: String, CodingKey {
        case rootID = "root", parentID = "parent", dialogID = "dialog"
        case rpid, rpidString = "rpid_str", member, replies, content, like, rcount, ctime
        case action, likeState = "like_state", isPinned = "is_pinned"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let id = c.lossyInt(.rpid, .rpidString), id > 0 else { throw CatalogError.rejected }
        rpid = id
        rootID = c.lossyInt(.rootID); parentID = c.lossyInt(.parentID); dialogID = c.lossyInt(.dialogID)
        replies = ((try? c.decode([MacContentRow<MacCommentPreview>].self, forKey: .replies)) ?? []).compactMap(\.value)
        member = c.soft(.member)
        content = c.soft(.content)
        like = c.lossyInt(.like)
        rcount = c.lossyInt(.rcount)
        ctime = c.lossyInt(.ctime)
        likeState = c.lossyInt(.action, .likeState)
        isPinned = c.lossyBool(.isPinned) ?? false
    }

    init(placeholderID: Int, rootID: Int, parentID: Int, dialogID: Int, author: String?, time: Int) {
        self.rpid = placeholderID; self.rootID = rootID; self.parentID = parentID; self.dialogID = dialogID
        self.member = author.map { Member(name: $0) }; self.content = nil; self.replies = []
        self.ctime = time; self.isPinned = false
    }

    mutating func confirmLike(_ liked: Bool) {
        if isLiked != liked, let like {
            self.like = liked ? (like == Int.max ? like : max(like + 1, 0)) : max(like, 1) - 1
        }
        likeState = liked ? 1 : 0
    }

    struct Member: Decodable, Equatable, Sendable {
        let uname, avatar, mid: String?
        init(name: String) { uname = name; avatar = nil; mid = nil }
        enum CodingKeys: String, CodingKey { case uname, avatar, mid }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            mid = c.lossyStr(.mid)
            uname = c.lossyStr(.uname)
            avatar = c.lossyStr(.avatar)
        }
    }

    struct Content: Decodable, Equatable, Sendable {
        let message: String?
        let pictures: [DynamicImageItem]
        enum CodingKeys: String, CodingKey { case message, pictures, pics, images }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            message = c.lossyStr(.message)
            pictures = c.soft(.pictures) ?? c.soft(.pics) ?? c.soft(.images) ?? []
        }
    }
}
private struct MacContentRow<Value:Decodable>:Decodable{
    let value:Value?
    init(from decoder:Decoder)throws{value=try? Value(from:decoder)}
}
nonisolated struct MacCommentTarget: Hashable, Sendable {
    enum Source: Hashable, Sendable { case video, dynamic }
    let oid: String
    let type: Int
    let source: Source
    init?(oid: String?, type: Int?, source: Source) {
        guard let oid = oid?.trimmedNil, let numeric = UInt64(oid), numeric > 0,
              let type, type > 0 else { return nil }
        self.oid = oid
        self.type = type
        self.source = source
    }
    static func video(_ aid: Int) -> Self? { .init(oid: String(aid), type: 1, source: .video) }
    static func dynamic(_ item: DynamicFeedItem) -> Self? {
        .init(oid: item.commentOID, type: item.commentType, source: .dynamic)
    }
    var query: [String: String] { ["oid": oid, "type": String(type)] }
    var likeReferer: String {
        source == .dynamic ? "https://t.bilibili.com/" : "https://www.bilibili.com/"
    }
}
struct MacCommentPage:Decodable,Sendable{
    let replies,topReplies:[MacCommentPreview]?
    let cursor: CommentCursor?
    let root: MacCommentPreview?
    let page: CommentReplyPagination?
    let inputDisabled: Bool
    enum CodingKeys:String,CodingKey{case replies,cursor,root,page,control,topReplies="top_replies"}
    private struct Control: Decodable {
        let inputDisabled: Bool?
        enum CodingKeys: String, CodingKey { case inputDisabled = "input_disable" }
        init(from decoder: Decoder) throws {
            inputDisabled = try decoder.container(keyedBy: CodingKeys.self).lossyBool(.inputDisabled)
        }
    }
    var nextOffset: String? { cursor?.isEnd == true ? nil : cursor?.effectiveNext }
    init(replies:[MacCommentPreview]?=nil,topReplies:[MacCommentPreview]?=nil,cursor: CommentCursor?=nil){
        self.replies=replies;self.topReplies=topReplies;self.cursor=cursor
        self.root = nil; self.page = nil; self.inputDisabled = false
    }
    init(from decoder:Decoder)throws{
        let c=try decoder.container(keyedBy:CodingKeys.self)
        let rows=try c.decodeIfPresent([MacContentRow<MacCommentPreview>].self,forKey:.replies)
        let tops=try c.decodeIfPresent([MacContentRow<MacCommentPreview>].self,forKey:.topReplies)
        replies = rows?.compactMap(\.value)
        topReplies = tops?.compactMap(\.value).map { reply in
            var pinned = reply
            pinned.isPinned = true
            return pinned
        }
        cursor = c.soft(.cursor)
        root = c.soft(.root)
        page = c.soft(.page)
        inputDisabled = (c.soft(.control) as Control?)?.inputDisabled ?? false
        if (rows?.count ?? 0)+(tops?.count ?? 0)>0, (replies?.isEmpty ?? true) && (topReplies?.isEmpty ?? true){throw CatalogError.rejected}
    }
    var items:[MacCommentPreview]{var seen=Set<Int>();return ((topReplies ?? [])+(replies ?? [])).filter{seen.insert($0.id).inserted}}
    func hasMoreReplies(requestedPage: Int, mergedCount: Int, addedCount: Int) -> Bool {
        guard addedCount > 0 else { return false }
        if let total = root?.rcount, total >= 0, mergedCount >= total { return false }
        if let hasMore = page?.hasMore(requestedPage: requestedPage) { return hasMore }
        return (replies?.count ?? 0) >= 20
    }

}
private struct MacRelatedPage:Decodable{
    let items:[VideoItem]
    init(_ items:[VideoItem]){self.items=items}
    init(from decoder:Decoder)throws{
        let rows=try decoder.singleValueContainer().decode([MacContentRow<VideoItem>].self)
        items=rows.compactMap(\.value)
        if !rows.isEmpty && items.isEmpty{throw CatalogError.rejected}
    }
}
private struct MacCommentPaginationRequest:Encodable{let offset:String}
enum CatalogError: LocalizedError {
    case unavailable, rejected, unsupported, changedScope
    var errorDescription: String? { switch self {
        case .unavailable: "未能连接到视频服务。"
        case .rejected: "服务器未返回可用的视频数据。"
        case .unsupported: "此片源没有可用的声明线路。可在哔哩哔哩打开。"
        case .changedScope: "登录或网络已改变，请重新打开。"
    } }
}
/// Authenticated QR completion may NEVER borrow an existing account's MID or SESSDATA.
nonisolated enum DesktopQRValidation {
    static func confirmedCookies(_ cookies:[HTTPCookie])throws->[String:String]{
        var result:[String:String]=[:]
        for cookie in cookies{
            let host=cookie.domain.trimmingCharacters(in:CharacterSet(charactersIn:".")).lowercased()
            guard host=="bilibili.com" || host.hasSuffix(".bilibili.com") else{continue}
            guard result[cookie.name]==nil,!cookie.value.isEmpty,
                  !cookie.value.utf8.contains(where:{$0<=32 || $0==59 || $0==127}) else{throw CatalogError.rejected}
            result[cookie.name]=cookie.value
        }
        guard let raw=result["DedeUserID"],!raw.isEmpty,raw.utf8.allSatisfy({$0>=48 && $0<=57}),
              let mid=Int(raw),mid>0,let sess=result["SESSDATA"],!sess.isEmpty else{throw CatalogError.rejected}
        return result
    }
}
struct MacHistoryEntry:Codable,Hashable,Identifiable{
    let movie:Movie
    let cid:Int
    let playbackID:UUID
    var elapsed:Double?
    var duration:Double?
    var id:String{movie.bvid}
    mutating func updateResume(elapsed:Double,duration:Double){
        guard elapsed.isFinite,duration.isFinite,duration>0,elapsed>=Double(BiliSharedHistoryPolicy.defaultPlaybackHistorySyncThresholdSeconds),
              duration-elapsed>15,elapsed/duration<0.96 else{self.elapsed=nil;self.duration=nil;return}
        self.elapsed=elapsed;self.duration=duration
    }
}
/// No pooled cookies, no cross-host / scheme redirects, no stored API responses with credentials.
final class MacAPIRedirectFence:NSObject,URLSessionTaskDelegate,@unchecked Sendable {
    func urlSession(_ session:URLSession,task:URLSessionTask,willPerformHTTPRedirection response:HTTPURLResponse,newRequest request:URLRequest,completionHandler:@escaping @Sendable (URLRequest?)->Void){
        completionHandler(nil)
    }
}
/// Desktop route handoff: ownership, signed URLs and representation come from actual shared
/// Cilicili planner + audio recovery. No URL rewriting or fresh host invention by desktop transport.
struct MacDeclaredPlaybackPlan:Sendable {
    let scope:PlaybackCDNRouteHealthScope
    let credentialVersion:Int
    let accountMID:Int?
    let videoCandidates:[URL]
    let audioCandidates:[URL]
    let knownFailedAudioCandidates:[URL]
    let audioProbePrefixBytes:Int
    let requiresHardwareDecode:Bool
    var expectsExternalAudio:Bool{variant.audioStream != nil}
    let variant:PlayVariant
    var redirectTrapContext: MacRedirectTrapContext? = nil
    // Epoch-scoped, memory only. Menu construction is deferred until explicit interaction.
    var manualManifest: MacRenditionManifest? = nil
    var audioCompatibilityFallbackStreamIDs:[URL: Int] = [:]
    var audioContinuitySettings:MacAudioContinuitySettings? = nil
    func retaining(_ source:MacRenditionManifest) -> Self { var copy=self;copy.manualManifest=source;return copy }
    static func resolve(data:PlayURLData,scope:PlaybackCDNRouteHealthScope,credentialVersion:Int,accountMID:Int?,
        codec:VideoCodecPreference,preferredQuality:Int=SharedPlaybackQualityPreference.defaultPreferred,
        requiresHardwareDecode:Bool=PlaybackHardwareDecodePolicy.defaultValue,
        prefersBackupAudioURL:Bool=PlaybackAudioURLPolicy.defaultValue,shouldPreferEfficientVideo:Bool=false,
        isCellularNetwork:Bool=CellularBiliTrafficCompatibility.currentState.isCellularNetwork,
        exactRendition: MacRenditionKey? = nil, health:((String,PlaybackCDNRouteHealthScope)->PlaybackCDNRouteHealthSummary)?=nil) -> Self? {
        // Same variant/quality/codec/HFR policy as mobile; only native admission differs.
        // Do not treat one fragment of a multipart durl as the entire video.
        var variants=SharedPlaybackVariantSelection.variants(from:data,usesDeclaredAutomaticMPV:true,
            cdnPreference:.automatic,codecPreference:codec,requiresHardwareDecode:requiresHardwareDecode,
            prefersBackupAudioURL:prefersBackupAudioURL,scope:scope,health:health,isCellularNetwork:isCellularNetwork)
            .filter(\.isPlayable)
        if let key=exactRendition { variants=variants.filter { MacRenditionKey($0) == key } }
        while let v = exactRendition != nil ? variants.first
            : SharedPlaybackVariantSelection.preferredDefaultVariant(in:variants,requestedQuality:preferredQuality,
                shouldPreferEfficientVideo:shouldPreferEfficientVideo) {
            // A renderer-rejected candidate is skipped, never replaced by a higher quality than requested.
            variants.removeAll{$0.id==v.id}
            guard let selected=v.videoURL,BiliDeclaredMediaPolicy.acceptsRelay(selected) else{continue}
            if let stream=v.videoStream {
                let route=MPVDeclaredAutoRoutePlan.resolve(primary:URL(string:stream.baseURL),backups:stream.backupPlayURLs,
                    requestedPreference:.automatic,hint:.none,scope:scope,healthSummary:health,isCellularNetwork:isCellularNetwork)
                let video=([selected]+route.orderedURLs).removingDuplicates().filter(BiliDeclaredMediaPolicy.acceptsRelay)
                guard let audio=v.audioURL,let audioStream=v.audioStream else{continue}
                let plan=MPVDeclaredAudioCandidatePlanner.plan(selectedStream:audioStream,selectedURL:audio,advertised:data.dash?.audio ?? [],isAutomaticSelection:true,scope:scope,
                    knownFailedHosts:MPVExternalAudioHostAvoidance.shared.confirmedTransportFailedHosts(scope:scope),softDemotedHosts:MPVExternalAudioHostAvoidance.shared.softAvoidedHosts(scope:scope),preferredHealthyVideoHost:selected.host,prefersBackupAudioURL:prefersBackupAudioURL,healthSummary:health,isCellularNetwork:isCellularNetwork)
                guard !video.isEmpty,!plan.runnableURLs.isEmpty || !plan.knownFailedURLs.isEmpty else{continue}
                let prefix=MPVAudioStartupPrecheck.initializationProbeLimit(selectedStream:audioStream,advertised:data.dash?.audio ?? [],runnableURLs:plan.runnableURLs)
                return .init(scope:scope,credentialVersion:credentialVersion,accountMID:accountMID,videoCandidates:Array(video.prefix(3)),audioCandidates:plan.runnableURLs,knownFailedAudioCandidates:plan.knownFailedURLs,audioProbePrefixBytes:prefix,requiresHardwareDecode:requiresHardwareDecode,variant:v,
                    redirectTrapContext:exactRendition == nil ? MacRedirectTrapContext(data:data,codec:codec,isCellularNetwork:isCellularNetwork) : nil,audioCompatibilityFallbackStreamIDs:plan.compatibilityFallbackStreamIDs)
            } else if data.durl?.count==1,let d=data.durl?.first {
                let video=BiliDeclaredMediaPolicy.candidates(primary:URL(string:d.url),backups:(d.backupURL ?? []).compactMap(URL.init(string:)))
                guard video.contains(selected) else{continue}
                return .init(scope:scope,credentialVersion:credentialVersion,accountMID:accountMID,
                    videoCandidates:Array(([selected]+video).removingDuplicates().filter(BiliDeclaredMediaPolicy.acceptsRelay).prefix(3)),audioCandidates:[],knownFailedAudioCandidates:[],audioProbePrefixBytes:1,requiresHardwareDecode:requiresHardwareDecode,variant:v)
            }
        }
        return nil
    }
}
/// Per-purpose immutable credential owner; WBI keys and URLSession tasks are isolated.
/// Risk cooldown remains catalog-wide, like the mobile API client, so a different purpose cannot bypass it.
@MainActor final class DesktopCredentialEpoch {
    let scope:BiliRequestAccountScope
    var signingKeys:WBIKeys?
    var keysDate:Date?
    private var tasks:[UUID:URLSessionDataTask]=[:]
    init(_ scope:BiliRequestAccountScope){self.scope=scope}
    func add(_ task:URLSessionDataTask,id:UUID){tasks[id]=task}
    func remove(_ id:UUID){tasks.removeValue(forKey:id)}
    func cancelAll(){for task in tasks.values{task.cancel()};tasks.removeAll()}
}
private final class DesktopRequestCancellation: @unchecked Sendable{
    private let lock=NSLock()
    private var task:URLSessionDataTask?
    private var cancelled=false
    func start(_ work:URLSessionDataTask){
        lock.lock();task=work
        if cancelled{work.cancel()}else{work.resume()};lock.unlock()
    }
    func cancel(){lock.lock();cancelled=true;task?.cancel();lock.unlock()}
}
@MainActor final class DesktopCatalog {
    static let shared=DesktopCatalog()
    let account:SessionStore
    private let session:URLSession
    private let credentialEpochs=BiliRequestEpochTable<DesktopCredentialEpoch>()
    private let risk=BiliAPIRiskControl()
    private let relatedBroker=SharedRelatedVideoBroker<VideoItem>(identity:{$0.bvid})
    private var accountObserver:AnyCancellable?
    private let apiBase=URL(string:"https://api.bilibili.com")!
    private let passportBase=URL(string:"https://passport.bilibili.com")!
    struct Details: Decodable, Sendable {
        let cid: Int
        let bvid: String?
        let desc: String?
        let pages: [VideoPage]?
        let dimension: VideoDimension?
        let aid: Int?
        let ugcSeason: UgcSeason?
        let title: String?
        let owner: VideoOwner?
        let stat: VideoStat?

        enum CodingKeys: String, CodingKey {
            case bvid, cid, desc, pages, dimension, aid, ugcSeason = "ugc_season", title, owner, stat
        }

        init(cid: Int, desc: String?, pages: [VideoPage]?, dimension: VideoDimension?, aid: Int?,
             ugcSeason: UgcSeason? = nil, title: String? = nil, owner: VideoOwner? = nil, stat: VideoStat? = nil, bvid: String? = nil) {
            self.cid = cid; self.bvid = bvid; self.desc = desc; self.pages = pages; self.dimension = dimension; self.aid = aid
            self.ugcSeason = ugcSeason; self.title = title; self.owner = owner; self.stat = stat
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            cid = try c.decode(Int.self, forKey: .cid)
            bvid = c.lossyStr(.bvid)
            desc = try c.decodeIfPresent(String.self, forKey: .desc)
            pages = try c.decodeIfPresent([VideoPage].self, forKey: .pages)
            dimension = try c.decodeIfPresent(VideoDimension.self, forKey: .dimension)
            aid = try c.decodeIfPresent(Int.self, forKey: .aid)
            ugcSeason = try c.decodeIfPresent(UgcSeason.self, forKey: .ugcSeason)
            title = c.lossyStr(.title)
            owner = c.soft(.owner)
            stat = c.soft(.stat)
        }
    }
    // One speculative ordinary startup package. Never retains a player, URL
    // rewrite, or second transport. The actual open resolves routes from raw PlayURL.
    private struct StartupWarmScope: Hashable, Sendable {
        let accountVersion: Int
        let accountMID: Int?
        let loggedIn, purposeEnabled: Bool
        let network: PlaybackCDNRouteHealthScope
        let codec: VideoCodecPreference
        let backupAudio, requiresHardwareDecode, isCellularNetwork: Bool
        let cdn = PlaybackCDNPreference.automatic.cacheKey
    }
    private typealias StartupWarmKey = PlaybackRequestIdentity<StartupWarmScope>
    private struct StartupData:Sendable {
        let details:Details
        let cid:Int
        let raw:PlayURLData
        let expiresAt:Date
        let detailWorkMs,playURLWorkMs,completedAt:Double
    }
    private typealias StartupBroker = SharedStartupRequestBroker<StartupWarmKey, StartupData, StartupData, Error, Void>
    private var startupBroker = StartupBroker()
    // A brief, consume-once metadata handoff from confirmed link lookup, not a
    // signed PlayURL cache. Never persists or crosses credentials/network scope.
    private struct PGCMetadataSeed {
        let video:VideoItem
        let auth:BiliAccountCredentialSnapshot
        let network:PlaybackCDNRouteHealthScope
        let expiresAt:Date
    }
    private var pgcMetadataSeed:PGCMetadataSeed?
    private var pressedStartupHold:(bvid:String,until:Date)?
    private func trimReadyStartupPackages(now:Date=Date()){
        startupBroker.trimReady(now:now,ttl:StartupSpeculationPolicy.readyTTL,capacity:3)
    }
    private var startupPressureUntil:Date?
    var activeStartupPressureUntil:Date? { startupPressureUntil }
    private var startupPressureMonitor:DispatchSourceMemoryPressure?
    private nonisolated(unsafe) var networkObserver:NSObjectProtocol?

    deinit {
        if let networkObserver { NotificationCenter.default.removeObserver(networkObserver) }
    }

    init(account injectedAccount:SessionStore?=nil,configuration injectedConfiguration:URLSessionConfiguration?=nil){
        // Persistent macOS file-based login Keychain (TN3137/TN3125), isolated service namespace,
        // non-syncable, zero UserDefaults/DP fallback. Fail-closed to in-memory for any fixture or
        // non-official bundle ID so ad-hoc QA/test builds can NEVER trigger login Keychain ACL prompts.
        let isFixtureLaunch = ProcessInfo.processInfo.arguments.contains { $0.hasPrefix("--fixture") }
        let isOfficialDesktopBundle = Bundle.main.bundleIdentifier == "local.cilicili.desktop.development"
        let defaultKeychain: KeychainStore = (isFixtureLaunch || !isOfficialDesktopBundle)
            ? KeychainStore.inMemoryOnly(service: "cc.bili.desktop.FixtureInMemory.v1")
            : KeychainStore.macLoginKeychain(service: "cc.bili.desktop.LocalSession.v1")
        account = injectedAccount ?? SessionStore(keychain: defaultKeychain)
        let config=injectedConfiguration ?? URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies=false;config.httpCookieStorage=nil
        config.urlCache=nil;config.httpMaximumConnectionsPerHost=4
        config.timeoutIntervalForRequest=12;config.timeoutIntervalForResource=20
        session=URLSession(configuration:config,delegate:MacAPIRedirectFence(),delegateQueue:nil)
        accountObserver=account.$accountConfigurationVersion.dropFirst().sink{ [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else{return}
                self.invalidateChangedAccountScopes()
            }
        }
        networkObserver=NotificationCenter.default.addObserver(
            forName:.biliPlaybackNetworkClassDidChange,object:nil,queue:.main
        ){[weak self] _ in
            Task{@MainActor [weak self] in self?.cancelStartupWarmup()}
        }
        let pressure=DispatchSource.makeMemoryPressureSource(eventMask:[.warning,.critical],queue:.main)
        pressure.setEventHandler{[weak self] in
            Task{@MainActor in
                guard let self else{return}
                self.startupPressureUntil=Date().addingTimeInterval(StartupSpeculationPolicy.pressureCooldown)
                self.cancelStartupWarmup()
            }
        }
        startupPressureMonitor=pressure;pressure.resume()
    }
    nonisolated static func watchPage(_ movie:Movie)->URL?{
        if movie.isPGC{
            guard let ep=movie.pgcEpisodeID,ep>0 else{return nil}
            return URL(string:BiliSharedPGCRequest.referer(seasonID:movie.pgcSeasonID,epID:ep))
        }
        guard BiliVideoID.extractBVID(from:movie.bvid)==movie.bvid else{return nil}
        return URL(string:"https://www.bilibili.com/video/"+movie.bvid)
    }
    func snapshot(_ purpose:BiliAccountPurpose = .playback)->BiliAccountCredentialSnapshot{
        requestScope(purpose).credential
    }
    func requestScope(_ purpose:BiliAccountPurpose)->BiliRequestAccountScope{
        account.requestAccountScope(for:purpose,multiAccountEnabled:true,guestModeEnabled:false)
    }
    private func invalidateChangedAccountScopes(previousPlayback:BiliRequestAccountScope?=nil){
        let currentPlayback=requestScope(.playback)
        let playbackChanged=previousPlayback.map{$0 != currentPlayback} ?? false
        let warmStale=startupBroker.allKeys.contains {
            $0.scope.accountVersion != currentPlayback.credential.version
                || $0.scope.accountMID != currentPlayback.credential.accountMID
                || $0.scope.loggedIn != currentPlayback.credential.isLoggedIn
                || $0.scope.purposeEnabled != currentPlayback.credential.isPurposeEnabled
        }
        if playbackChanged || warmStale{
            cancelStartupWarmup()
        }
        if let seed=pgcMetadataSeed,seed.auth != currentPlayback.credential{pgcMetadataSeed=nil}
        if !currentPlayback.credential.isLoggedIn { MacPersistedWBIKeyStore.clear() }
        Task{await relatedBroker.invalidate()}
        credentialEpochs.invalidateChanged(current:{self.requestScope($0)},retire:{$0.cancelAll()})
    }
    func exactManualPlan(movie:Movie, cid:Int, original:MacDeclaredPlaybackPlan, requested:MacRenditionKey,
        retainedAudio:MacAudioContinuityReceipt?=nil) async throws -> MacDeclaredPlaybackPlan {
        guard isCurrent(original), let stored=original.manualManifest, stored.bvid==movie.bvid,stored.cid==cid else { throw CatalogError.changedScope }
        let auth=snapshot(), key=startupKey(movie,auth:auth)
        // Use the currently advertised same-CID result, or refresh through the authenticated normal path.
        var source=stored
        if !PlayURLMediaExpiration.isReusable(expirationDate:source.expiresAt) {
            if movie.isPGC {
                // A manual rendition is not the global default: use the exact
                // selected codec/quality, and revalidate against the fresh manifest.
                let raw=try await fetchPGCPlaybackRaw(movie,cid:cid,auth:auth,key:key,quality:requested.quality,
                    codec:VideoCodecPreference(codecOrder:[requested.codec]),exactRendition:true,extraFence:{self.isCurrent(original)})
                let expiry=PlayURLMediaExpiration.expirationDate(for:raw,storedAt:Date(),fallbackTTL:StartupSpeculationPolicy.readyTTL)
                source=MacRenditionManifest(bvid:movie.bvid,cid:cid,data:raw,expiresAt:expiry,backup:key.scope.backupAudio,cellular:key.scope.isCellularNetwork)
            }else{
                let fresh=try await fetchStartupData(movie,selectedCID:cid,auth:auth,key:key)
                source=MacRenditionManifest(bvid:movie.bvid,cid:fresh.cid,data:fresh.raw,expiresAt:fresh.expiresAt,backup:key.scope.backupAudio,cellular:key.scope.isCellularNetwork)
            }
        }
        try Task.checkCancellation()
        guard source.cid==cid,isCurrent(original),startupKey(movie,auth:auth)==key else { throw CatalogError.changedScope }
        // A video rendition switch does not request a new audio spec. Reuse the exact
        // verified signed address only if this fresh or retained manifest still declares it.
        if let receipt=retainedAudio,receipt.matchesContext(plan:original,bvid:movie.bvid,cid:cid),
            let stream=receipt.matchingStream(in:source),let data=source.exactData(for:requested,matchingAudio:stream),
            let base=MacDeclaredPlaybackPlan.resolve(data:data,scope:key.scope.network,credentialVersion:auth.version,accountMID:auth.accountMID,
                codec:.init(codecOrder:[requested.codec]),preferredQuality:requested.quality,requiresHardwareDecode:key.scope.requiresHardwareDecode,
                prefersBackupAudioURL:key.scope.backupAudio,isCellularNetwork:key.scope.isCellularNetwork,exactRendition:requested) {
            let plan=MPVDeclaredAudioCandidatePlanner.plan(selectedStream:stream,selectedURL:receipt.url,advertised:[stream],
                isAutomaticSelection:true,scope:key.scope.network,
                knownFailedHosts:MPVExternalAudioHostAvoidance.shared.confirmedTransportFailedHosts(scope:key.scope.network),
                softDemotedHosts:MPVExternalAudioHostAvoidance.shared.softAvoidedHosts(scope:key.scope.network),
                preferredHealthyVideoHost:base.variant.videoURL?.host,prefersBackupAudioURL:key.scope.backupAudio,isCellularNetwork:key.scope.isCellularNetwork)
            if plan.runnableURLs.contains(receipt.url) {
                let preferred=MPVDeclaredAudioCandidatePlanner.Plan(runnableURLs:([receipt.url]+plan.runnableURLs).removingDuplicates(),knownFailedURLs:plan.knownFailedURLs)
                if let retained=base.retaining(source).replacingRecoveryAudio(stream:stream,candidates:preferred,excluded:[],compatibility:true,continuity:receipt.settings){return retained}
            }
        }
        guard let data=source.exactData(for:requested),PlayURLMediaExpiration.isReusable(expirationDate:source.expiresAt),
              var next=MacDeclaredPlaybackPlan.resolve(data:data,scope:key.scope.network,credentialVersion:auth.version,accountMID:auth.accountMID,
            codec:.init(codecOrder:[requested.codec]),preferredQuality:requested.quality,requiresHardwareDecode:key.scope.requiresHardwareDecode,
            prefersBackupAudioURL:key.scope.backupAudio,isCellularNetwork:key.scope.isCellularNetwork,exactRendition:requested) else { throw CatalogError.unsupported }
        next.redirectTrapContext = nil
        return next.retaining(source)
    }
    /// Audio exhaustion is allowed one fresh request by the window owner. Ask
    /// for the exact current representation, not the global default quality.
    func freshAudioRecoveryPlan(movie: Movie, cid: Int, original: MacDeclaredPlaybackPlan,
        excludedAudioURLs: Set<URL>, cdnConfiguration: MacAudioRecoveryCDNConfiguration,
        entryIntent: PlaybackLoadEntryIntent) async throws -> MacDeclaredPlaybackPlan {
        // Recovery uses an authoritative fresh signed PlayURL for this exact representation.
        guard entryIntent == .recovery, !entryIntent.allowsStartupCache, isCurrent(original), let stored = original.manualManifest,
              stored.bvid == movie.bvid, stored.cid == cid,
              let requested = MacRenditionKey(original.variant),
              cdnConfiguration.permits(.current()) else { throw CatalogError.changedScope }
        let auth = snapshot(), key = startupKey(movie, auth: auth)
        let raw:PlayURLData
        if movie.isPGC{
            raw=try await fetchPGCPlaybackRaw(movie,cid:cid,auth:auth,key:key,quality:requested.quality,
                codec:VideoCodecPreference(codecOrder:[requested.codec]),exactRendition:true,extraFence:{
                    self.isCurrent(original) && cdnConfiguration.permits(.current())
                })
        }else{
            let keys = try await wbi(auth, purpose: .playback)
            try Task.checkCancellation()
            guard isCurrent(original),startupKey(movie,auth:auth)==key,cdnConfiguration.permits(.current()) else { throw CatalogError.changedScope }
            var params = BiliSharedPlayURLQuery.base(bvid: movie.bvid, cid: cid, qn: requested.quality, tryLook: !auth.isLoggedIn)
            params["platform"] = "pc"
            raw=try await get("/x/player/wbi/playurl", WBISigner.sign(params, keys: keys),
                PlayURLData.self, auth: auth, purpose: .playback).0
        }
        try Task.checkCancellation()
        guard isCurrent(original), startupKey(movie, auth: auth) == key,cdnConfiguration.permits(.current()) else { throw CatalogError.changedScope }
        let expiry = PlayURLMediaExpiration.expirationDate(for: raw, storedAt: Date(), fallbackTTL: StartupSpeculationPolicy.readyTTL)
        let source = MacRenditionManifest(bvid: movie.bvid, cid: cid, data: raw, expiresAt: expiry,
            backup: key.scope.backupAudio, cellular: key.scope.isCellularNetwork)
        guard PlayURLMediaExpiration.isReusable(expirationDate:expiry),
              let originalAudio=original.variant.audioStream,
              let exactVideoData=source.exactData(for:requested),
              let advertised=exactVideoData.dash?.audio,!advertised.isEmpty else{throw CatalogError.unsupported}
        if advertised.contains(where:{MPVAudioCompatibilityPolicy.sameSpec($0,originalAudio)}) {
            // The fresh response still advertises the selected audio spec: preserve it first.
            guard let sameData=source.exactData(for:requested,matchingAudio:originalAudio),
                  let base=MacDeclaredPlaybackPlan.resolve(data:sameData,scope:key.scope.network,
                    credentialVersion:auth.version,accountMID:auth.accountMID,codec:.init(codecOrder:[requested.codec]),
                    preferredQuality:requested.quality,requiresHardwareDecode:key.scope.requiresHardwareDecode,
                    prefersBackupAudioURL:key.scope.backupAudio,isCellularNetwork:key.scope.isCellularNetwork,exactRendition:requested),
                  let freshAudio=base.variant.audioStream,MPVAudioCompatibilityPolicy.sameSpec(freshAudio,originalAudio) else{throw CatalogError.unsupported}
            let declared=MPVDeclaredAudioCandidatePlanner.Plan(runnableURLs:base.audioCandidates,knownFailedURLs:base.knownFailedAudioCandidates)
                .recheckingOneFreshExactURL(previous:originalAudio,current:freshAudio)
            let freshBase=base.retaining(source)
            if let exact=freshBase.replacingRecoveryAudio(stream:freshAudio,candidates:declared,excluded:excludedAudioURLs,
                compatibility:original.usesAudioCompatibilityFallback,continuity:original.audioContinuitySettings){return exact}
            // Fresh signed exact URLs are all confirmed excluded (or known transport failures);
            // a nil renderer plan alone must never be treated as proof of failed audio.
            guard !declared.runnableURLs.isEmpty || !declared.knownFailedURLs.isEmpty,
                  Set(declared.runnableURLs).isSubset(of:excludedAudioURLs) else{throw CatalogError.unsupported}
            if let compatible=compatibilityAudioPlan(source:source,videoPlan:freshBase,failed:originalAudio,
                requested:requested,excluded:excludedAudioURLs,cdnConfiguration:cdnConfiguration){return compatible}
            throw CatalogError.unsupported
        }
        // A valid fresh response explicitly lacks the original spec. Choose one
        // compatible audio stream, but resolve the identical video rendition.
        guard let candidate=MPVAudioCompatibilityPolicy.candidate(in:source.data,excluding:originalAudio,
            scope:key.scope.network,knownFailedHosts:MPVExternalAudioHostAvoidance.shared.confirmedTransportFailedHosts(scope:key.scope.network),
            softDemotedHosts:MPVExternalAudioHostAvoidance.shared.softAvoidedHosts(scope:key.scope.network),
            preferredVideoHost:original.variant.videoURL?.host,prefersBackupAudioURL:key.scope.backupAudio,isCellularNetwork:key.scope.isCellularNetwork),
            let candidateData=source.exactData(for:requested,matchingAudio:candidate.stream),
            let base=MacDeclaredPlaybackPlan.resolve(data:candidateData,scope:key.scope.network,credentialVersion:auth.version,
                accountMID:auth.accountMID,codec:.init(codecOrder:[requested.codec]),preferredQuality:requested.quality,
                requiresHardwareDecode:key.scope.requiresHardwareDecode,prefersBackupAudioURL:key.scope.backupAudio,
                isCellularNetwork:key.scope.isCellularNetwork,exactRendition:requested),
            let selectedAudio=base.variant.audioStream,MPVAudioCompatibilityPolicy.sameSpec(selectedAudio,candidate.stream),
            let compatible=compatibilityAudioPlan(source:source,videoPlan:base.retaining(source),failed:originalAudio,
                requested:requested,excluded:excludedAudioURLs,cdnConfiguration:cdnConfiguration) else{throw CatalogError.unsupported}
        return compatible
    }

    /// Called only by the media owner after the single fresh same-spec attempt is exhausted.
    /// No network, no second PlayURL refresh, and no changes to the active video representation.
    func compatibilityAudioRecoveryPlan(movie:Movie,cid:Int,original:MacDeclaredPlaybackPlan,
        excludedAudioURLs:Set<URL>,cdnConfiguration:MacAudioRecoveryCDNConfiguration)->MacDeclaredPlaybackPlan? {
        guard (!original.usesAudioCompatibilityFallback || original.audioContinuitySettings != nil),isCurrent(original),let source=original.manualManifest,
              source.bvid==movie.bvid,source.cid==cid,let failed=original.variant.audioStream,
              let requested=MacRenditionKey(original.variant) else{return nil}
        return compatibilityAudioPlan(source:source,videoPlan:original,failed:failed,requested:requested,
            excluded:excludedAudioURLs,cdnConfiguration:cdnConfiguration)
    }

    private func compatibilityAudioPlan(source:MacRenditionManifest,videoPlan:MacDeclaredPlaybackPlan,failed:DASHStream,
        requested:MacRenditionKey,excluded:Set<URL>,cdnConfiguration:MacAudioRecoveryCDNConfiguration)->MacDeclaredPlaybackPlan? {
        guard isCurrent(videoPlan),cdnConfiguration.permits(.current()),MacRenditionKey(videoPlan.variant)==requested,
              PlayURLMediaExpiration.isReusable(expirationDate:source.expiresAt) else{return nil}
        let scope=videoPlan.scope
        let knownFailed=MPVExternalAudioHostAvoidance.shared.confirmedTransportFailedHosts(scope:scope)
        let soft=MPVExternalAudioHostAvoidance.shared.softAvoidedHosts(scope:scope)
        let videoHost=videoPlan.variant.videoURL?.host
        guard let candidate=MPVAudioCompatibilityPolicy.candidate(in:source.data,excluding:failed,scope:scope,
            knownFailedHosts:knownFailed,softDemotedHosts:soft,preferredVideoHost:videoHost,
            prefersBackupAudioURL:source.backup,isCellularNetwork:source.cellular),
            !MPVAudioCompatibilityPolicy.sameSpec(candidate.stream,failed) else{return nil}
        let plan=MPVDeclaredAudioCandidatePlanner.plan(selectedStream:candidate.stream,selectedURL:candidate.url,
            advertised:[candidate.stream],isAutomaticSelection:true,scope:scope,knownFailedHosts:knownFailed,
            softDemotedHosts:soft,preferredHealthyVideoHost:videoHost,prefersBackupAudioURL:source.backup,isCellularNetwork:source.cellular)
        return videoPlan.replacingRecoveryAudio(stream:candidate.stream,candidates:plan,excluded:excluded,compatibility:true)
    }
    func isCurrent(_ plan:MacDeclaredPlaybackPlan)->Bool{
        let auth=snapshot();return auth.version==plan.credentialVersion && auth.accountMID==plan.accountMID && plan.scope.isCurrent()
    }
    private func context(for auth:BiliAccountCredentialSnapshot,purpose:BiliAccountPurpose)throws->DesktopCredentialEpoch{
        try Task.checkCancellation()
        let expected=BiliRequestAccountScope(purpose:purpose,credential:auth,multiAccountEnabled:true,guestModeEnabled:false)
        guard let epoch=credentialEpochs.acquire(expected,current:requestScope(purpose),
            make:{DesktopCredentialEpoch(expected)},retire:{$0.cancelAll()}) else{throw CatalogError.changedScope}
        return epoch
    }
    private func validate(_ epoch:DesktopCredentialEpoch)throws{
        try Task.checkCancellation()
        guard credentialEpochs.isCurrent(epoch.scope,owner:epoch,current:requestScope(epoch.scope.purpose)) else{throw CatalogError.changedScope}
    }
    /// The data task is created and resumed synchronously on the main actor
    /// *after* final credential validation, so no old request starts after a switch.
    private func send(_ req:URLRequest,epoch:DesktopCredentialEpoch) async throws->(Data,URLResponse){
        let cancellation=DesktopRequestCancellation()
        let taskID=UUID()
        defer{epoch.remove(taskID)}
        return try await withTaskCancellationHandler{
            try await withCheckedThrowingContinuation{ (continuation:CheckedContinuation<(Data,URLResponse),Error>) in
                do{try validate(epoch)}catch{continuation.resume(throwing:error);return}
                let task=session.dataTask(with:req){data,response,error in
                    if let error{continuation.resume(throwing:error)}
                    else if let data,let response{continuation.resume(returning:(data,response))}
                    else{continuation.resume(throwing:CatalogError.unavailable)}
                }
                epoch.add(task,id:taskID)
                cancellation.start(task)
            }
        }onCancel:{cancellation.cancel()}
    }
    private func get<T:Decodable>(_ route:String,_ params:[String:String],_:T.Type,auth:BiliAccountCredentialSnapshot,purpose:BiliAccountPurpose,
            base:URL?=nil,anonymous:Bool=false,allowGuestNav:Bool=false,emptyPayload:T?=nil,
            referer:String?=nil,userAgent:String?=nil) async throws -> (T,HTTPURLResponse){
        let url=try BiliContentEndpoint.resolvedURL(base:base ?? apiBase,path:route,query:params)
        guard url.scheme=="https",["api.bilibili.com","passport.bilibili.com"].contains(url.host ?? "") else{throw CatalogError.rejected}
        var req=URLRequest(url:url,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:12)
        req.httpShouldHandleCookies=false
        req.setValue(anonymous ? auth.anonymousCookieHeader : auth.cookieHeader,forHTTPHeaderField:"Cookie")
        req.setValue(referer ?? (base==passportBase ? "https://passport.bilibili.com/login" : "https://www.bilibili.com/"),forHTTPHeaderField:"Referer")
        if let userAgent{req.setValue(userAgent,forHTTPHeaderField:"User-Agent")}
        req.setValue("https://www.bilibili.com",forHTTPHeaderField:"Origin")
        req.setValue("application/json, text/plain, */*",forHTTPHeaderField:"Accept")
        req.setValue("zh-CN,zh;q=0.9",forHTTPHeaderField:"Accept-Language")
        if route == BiliContentEndpoint.dynamicPath {
            req.setValue(SharedPlaybackTransport.mobileUserAgent, forHTTPHeaderField: "User-Agent")
            req.setValue(SharedBiliImageTransport.responseCompressionHeader, forHTTPHeaderField: "Accept-Encoding")
        }
        let epoch=try context(for:auth,purpose:purpose)
        let fence=await risk.checkCooldownAndEpoch(for:req)
        try validate(epoch)
        if fence.decision.isCoolingDown{throw BiliAPIError.api(code:fence.decision.reasonCode,message:"接口冷却中，请稍后重试。")}
        let (bytes,response)=try await send(req,epoch:epoch)
        try validate(epoch)
        guard let http=response as? HTTPURLResponse else{throw CatalogError.unavailable}
        await risk.recordHTTPResponse(http,for:req,expectedEpoch:fence.epoch)
        try validate(epoch)
        guard http.statusCode==200 else{throw BiliAPIError.api(code:http.statusCode,message:nil)}
        let envelope=try JSONDecoder.bili.decode(BiliResponse<T>.self,from:bytes)
        if allowGuestNav,route=="/x/web-interface/nav",!auth.isLoggedIn,envelope.code == -101,let payload=envelope.payload {return(payload,http)}
        if envelope.code==0,envelope.payload==nil,let emptyPayload{return(emptyPayload,http)}
        return (try envelope.unwrap(),http)
    }
    private func movies(_ videos:[VideoItem])->[Movie]{
        var seen=Set<String>();return videos.filter{Self.watchPage(Movie($0)) != nil && seen.insert($0.bvid).inserted}.map(Movie.init)
    }
    func popular(page:Int=1) async throws->[Movie]{
        let (data,_)=try await get(BiliContentEndpoint.popularPath,BiliContentEndpoint.popularQuery(page:page),BiliPage<VideoItem>.self,auth:snapshot(.main),purpose:.main)
        return movies(data.list ?? [])
    }
    func recommendedVideos(index:Int=0,expectedAuth:BiliAccountCredentialSnapshot?=nil) async throws->[VideoItem]{
        let purpose=BiliRequestAccountUse.content.purpose,auth=expectedAuth ?? snapshot(purpose);let keys=try await wbi(auth,purpose:purpose)
        let (data,_)=try await get(BiliContentEndpoint.recommendPath,WBISigner.sign(BiliContentEndpoint.recommendQuery(freshIndex:index,pageSize:20),keys:keys),RecommendFeedData.self,auth:auth,purpose:purpose)
        var seen=Set<String>()
        return data.feedItems.compactMap{$0.asVideoItem()}.filter{
            Self.watchPage(Movie($0)) != nil && seen.insert($0.bvid).inserted
        }
    }
    func recommended(index:Int=0) async throws->[Movie]{
        try await recommendedVideos(index:index).map(Movie.init)
    }
    // The actual desktop transport still uses web. Do not key web results as app results.
    func recommendationSnapshotContext(expectedAuth:BiliAccountCredentialSnapshot?=nil)->HomeFeedSnapshotContext?{
        let current=snapshot(BiliRequestAccountUse.content.purpose)
        guard expectedAuth==nil || expectedAuth==current, current.isLoggedIn==account.isLoggedIn else{return nil}
        let identity=account.recommendCacheIdentityKey(guestModeEnabled:false)
        guard RecommendationSnapshotIdentity.mayPersist(guestModeEnabled:false,key:identity) else{return nil}
        return HomeFeedSnapshotContext(mode:.recommend,guestModeEnabled:false,recommendSource:.web,
            accountIdentityKey:identity)
    }
    func search(_ keyword:String,page:Int=1) async throws->[Movie]{
        let purpose=BiliRequestAccountUse.content.purpose,auth=snapshot(purpose);let keys=try await wbi(auth,purpose:purpose)
        let (data,_)=try await get(BiliContentEndpoint.searchPath,WBISigner.sign(BiliContentEndpoint.searchQuery(keyword:keyword,searchType:"video",page:page,order:nil),keys:keys),SearchTypeData<SearchVideoItem>.self,auth:auth,purpose:purpose)
        return movies((data.result ?? []).map{$0.asVideoItem()})
    }
    func followingPage(number:Int,auth:BiliAccountCredentialSnapshot) async throws -> MacFollowingPage {
        #if DEBUG
        if MacDynamicRailFixture.enabled { return MacDynamicRailFixture.page(number) }
        #endif
        guard let query=BiliContentEndpoint.dynamicFollowingsQuery(isLoggedIn:auth.isLoggedIn,
            accountMID:auth.accountMID,page:number) else { throw BiliAPIError.missingSESSDATA }
        return try await get(BiliContentEndpoint.dynamicFollowingsPath,query,MacFollowingPage.self,
            auth:auth,purpose:BiliRequestAccountUse.dynamic.purpose).0
    }
    func dynamic(hostMID:Int?=nil,offset:String?=nil,expectedAuth:BiliAccountCredentialSnapshot?=nil) async throws -> MacDynamicVideoPage {
        let purpose=BiliRequestAccountUse.dynamic.purpose,auth=expectedAuth ?? snapshot(purpose);guard auth.isLoggedIn else{throw BiliAPIError.missingSESSDATA}
        return try await get(BiliContentEndpoint.dynamicPath,BiliContentEndpoint.dynamicQuery(type:"video",hostMID:hostMID,offset:offset),MacDynamicVideoPage.self,auth:auth,purpose:purpose).0
    }
    func dynamicFeed(hostMID:Int?=nil,offset:String?=nil,type:String="all",expectedAuth:BiliAccountCredentialSnapshot?=nil) async throws -> DynamicFeedData {
        let purpose=BiliRequestAccountUse.dynamic.purpose,auth=expectedAuth ?? snapshot(purpose);guard auth.isLoggedIn else{throw BiliAPIError.missingSESSDATA}
        return try await get(BiliContentEndpoint.dynamicPath,BiliContentEndpoint.dynamicQuery(type:type,hostMID:hostMID,offset:offset),DynamicFeedData.self,auth:auth,purpose:purpose).0
    }
    func commentsPage(aid: Int, sort: CommentSort, cursor: String = "",
                      expectedAuth: BiliAccountCredentialSnapshot? = nil) async throws -> MacCommentPage {
        guard let target = MacCommentTarget.video(aid) else { throw CatalogError.rejected }
        return try await commentsPage(target: target, sort: sort, cursor: cursor, expectedAuth: expectedAuth)
    }
    func commentsPage(target: MacCommentTarget, sort: CommentSort, cursor: String = "",
                      expectedAuth: BiliAccountCredentialSnapshot? = nil) async throws -> MacCommentPage {
        try Task.checkCancellation()
        let auth = expectedAuth ?? snapshot(.interaction)
        let pagination = String(decoding: try JSONEncoder().encode(MacCommentPaginationRequest(offset: cursor)), as: UTF8.self)
        var query = target.query
        query["mode"] = sort == .hot ? "3" : "2"
        query["plat"] = "1"; query["pagination_str"] = pagination
        return try await get(BiliContentEndpoint.commentsPath, query, MacCommentPage.self,
            auth: auth, purpose: .interaction, emptyPayload: MacCommentPage()).0
    }
    func comments(aid: Int, hot: Bool, expectedAuth: BiliAccountCredentialSnapshot? = nil) async throws -> [MacCommentPreview] {
        try await commentsPage(aid: aid, sort: hot ? .hot : .time, expectedAuth: expectedAuth).items
    }

    func commentReplies(aid: Int, rootID: Int, page: Int, expectedAuth: BiliAccountCredentialSnapshot)
        async throws -> MacCommentPage {
        guard let target = MacCommentTarget.video(aid) else { throw CatalogError.rejected }
        return try await commentReplies(target: target, rootID: rootID, page: page, expectedAuth: expectedAuth)
    }
    func commentReplies(target: MacCommentTarget, rootID: Int, page: Int,
                        expectedAuth: BiliAccountCredentialSnapshot) async throws -> MacCommentPage {
        try Task.checkCancellation()
        guard rootID > 0, page > 0 else { throw CatalogError.rejected }
        var query = target.query
        query["root"] = String(rootID); query["pn"] = String(page); query["ps"] = "20"
        return try await get("/x/v2/reply/reply", query, MacCommentPage.self,
            auth: expectedAuth, purpose: .interaction, emptyPayload: MacCommentPage()).0
    }

    func videoInteractionState(aid: Int, bvid: String, expectedAuth auth: BiliAccountCredentialSnapshot)
        async throws -> VideoInteractionState {
        guard aid > 0 else { throw CatalogError.rejected }
        guard auth.isLoggedIn else { throw BiliAPIError.missingSESSDATA }
        let query = ["aid": String(aid)]
        do {
            let (relation, _) = try await get("/x/web-interface/archive/relation",
                ["aid": String(aid), "bvid": bvid], VideoArchiveRelationState.self, auth: auth, purpose: .interaction)
            if relation.hasInteractionFields {
                var state = relation.interactionState
                state.isFollowing = false
                return state
            }
        } catch {
            try Task.checkCancellation()
            guard snapshot(.interaction) == auth else { throw CatalogError.changedScope }
        }
        async let like = get("/x/web-interface/archive/has/like", query, Int.self, auth: auth, purpose: .interaction)
        async let coin = get("/x/web-interface/archive/coins", query, VideoCoinState.self, auth: auth, purpose: .interaction)
        async let favorite = get("/x/v2/fav/video/favoured", query, VideoFavoriteState.self, auth: auth, purpose: .interaction)
        let (liked, coins, favorited) = try await (like.0, coin.0, favorite.0)
        guard let count = coins.multiply, let saved = favorited.favoured else { throw BiliAPIError.missingPayload }
        return VideoInteractionState(isLiked: liked == 1, coinCount: count, isFavorited: saved)
    }

    func setVideoLike(aid: Int, liked: Bool, expectedAuth auth: BiliAccountCredentialSnapshot) async throws {
        guard aid > 0 else { throw CatalogError.rejected }
        let body = ["aid": String(aid), "like": liked ? "1" : "2", "cross_domain": "true",
                    "source": "web_normal", "ga": "1"]
        try await postInteraction("/x/web-interface/archive/like", body, EmptyBiliPayload.self, auth: auth).checkCode()
    }

    func addVideoCoin(aid: Int, count: Int, selectLike: Bool, expectedAuth auth: BiliAccountCredentialSnapshot)
        async throws -> Bool? {
        guard aid > 0, (1...2).contains(count) else { throw CatalogError.rejected }
        let body = ["aid": String(aid), "multiply": String(count), "select_like": selectLike ? "1" : "0",
                    "cross_domain": "true", "source": "web_normal", "ga": "1"]
        let response = try await postInteraction("/x/web-interface/coin/add", body, VideoCoinResponseData.self, auth: auth)
        if response.code == -401, response.payload?.requiresVerification == true {
            throw BiliAPIError.api(code: response.code, message: "B站要求安全验证，请在官方页面验证并确认投币状态")
        }
        try response.checkCode()
        return response.payload?.like
    }

    func accountHistory(cursor: AccountHistoryCursor?, auth: BiliAccountCredentialSnapshot) async throws -> AccountVideoEntryPage {
        guard auth.isLoggedIn, auth.isPurposeEnabled else { throw BiliAPIError.missingSESSDATA }
        let (payload, _) = try await get(SharedAccountLibraryRequests.historyPath,
            SharedAccountLibraryRequests.historyQuery(cursor: cursor, pageSize: 20), DynamicJSONValue.self,
            auth: auth, purpose: .historyRead)
        return SharedAccountLibraryRequests.historyPage(payload: payload, cursor: cursor)
    }
    func accountWatchLater(auth: BiliAccountCredentialSnapshot) async throws -> [AccountVideoEntry] {
        guard auth.isLoggedIn, auth.isPurposeEnabled else { throw BiliAPIError.missingSESSDATA }
        let (payload, _) = try await get(SharedAccountLibraryRequests.watchLaterPath, [:], DynamicJSONValue.self,
            auth: auth, purpose: .historyRead)
        return payload.accountVideoEntries
    }
    func accountFavoriteFolders(auth: BiliAccountCredentialSnapshot) async throws -> [FavoriteFolder] {
        guard auth.isLoggedIn, auth.isPurposeEnabled, let mid = auth.accountMID, mid > 0 else {
            throw BiliAPIError.missingSESSDATA
        }
        let (payload, _) = try await get(SharedAccountLibraryRequests.foldersPath,
            ["up_mid": String(mid), "type": "2"], FavoriteFolderListData.self, auth: auth, purpose: .interaction)
        return (payload.list ?? []).filter { $0.id > 0 }
    }
    func accountFavoritePage(folder: Int, page: Int, auth: BiliAccountCredentialSnapshot) async throws -> AccountVideoEntryPage {
        guard auth.isLoggedIn, auth.isPurposeEnabled, folder > 0, page > 0 else { throw BiliAPIError.missingSESSDATA }
        let (payload, _) = try await get(SharedAccountLibraryRequests.folderPath,
            SharedAccountLibraryRequests.folderQuery(folderID: folder, page: page, pageSize: 20),
            DynamicJSONValue.self, auth: auth, purpose: .interaction)
        let entries = payload.accountVideoEntries
        let rawMore = payload.objectValueForDynamicParsing?["has_more"]
        let more = rawMore?.intValueForDynamicParsing.map { $0 != 0 } ??
            rawMore?.textValueForDynamicParsing.map { $0 == "true" || $0 == "1" } ?? (entries.count >= 20)
        return .init(entries: entries, hasMore: more && !entries.isEmpty, nextHistoryCursor: nil)
    }

    func favoriteFolders(aid: Int, expectedAuth auth: BiliAccountCredentialSnapshot) async throws -> [FavoriteFolder] {
        guard aid > 0 else { throw CatalogError.rejected }
        guard auth.isLoggedIn else { throw BiliAPIError.missingSESSDATA }
        guard let mid = auth.accountMID, mid > 0 else { throw BiliAPIError.missingPayload }
        let query = ["up_mid": String(mid), "type": "2", "rid": String(aid)]
        let (data, _) = try await get("/x/v3/fav/folder/created/list-all", query, FavoriteFolderListData.self,
            auth: auth, purpose: .interaction)
        return (data.list ?? []).filter { $0.id > 0 }
    }

    func setVideoFavorite(aid: Int, added: Set<Int>, removed: Set<Int>, expectedAuth auth: BiliAccountCredentialSnapshot)
        async throws {
        guard aid > 0, added.isDisjoint(with: removed), added.union(removed).allSatisfy({ $0 > 0 })
        else { throw CatalogError.rejected }
        guard !added.isEmpty || !removed.isEmpty else { return }
        let body = ["rid": String(aid), "type": "2", "add_media_ids": added.sorted().map(String.init).joined(separator: ","),
                    "del_media_ids": removed.sorted().map(String.init).joined(separator: ","),
                    "platform": "web", "gaia_source": "web_normal", "ga": "1"]
        try await postInteraction("/x/v3/fav/resource/deal", body, EmptyBiliPayload.self, auth: auth).checkCode()
    }

    func setCommentLike(aid: Int, rpid: Int, liked: Bool, expectedAuth auth: BiliAccountCredentialSnapshot) async throws {
        guard let target = MacCommentTarget.video(aid) else { throw CatalogError.rejected }
        try await setCommentLike(target: target, rpid: rpid, liked: liked, expectedAuth: auth)
    }
    func setCommentLike(target: MacCommentTarget, rpid: Int, liked: Bool,
                        expectedAuth auth: BiliAccountCredentialSnapshot) async throws {
        try Task.checkCancellation()
        guard rpid > 0 else { throw CatalogError.rejected }
        var body = target.query
        body["rpid"] = String(rpid); body["action"] = liked ? "1" : "0"
        try await postInteraction("/x/v2/reply/action", body, EmptyBiliPayload.self, auth: auth,
            referer: target.likeReferer).checkCode()
    }

    func addComment(aid: Int, message: String, rootID: Int?, parentID: Int?,
                    expectedAuth auth: BiliAccountCredentialSnapshot) async throws {
        guard let target = MacCommentTarget.video(aid) else { throw CatalogError.rejected }
        try await addComment(target: target, message: message, rootID: rootID, parentID: parentID, expectedAuth: auth)
    }
    func addComment(target: MacCommentTarget, message: String, rootID: Int?, parentID: Int?,
                    expectedAuth auth: BiliAccountCredentialSnapshot) async throws {
        try Task.checkCancellation()
        guard let message = message.trimmedNil, (rootID == nil) == (parentID == nil),
              rootID.map({ $0 > 0 }) ?? true, parentID.map({ $0 > 0 }) ?? true
        else { throw CatalogError.rejected }
        var body = target.query
        body["message"] = message; body["plat"] = "1"
        if let rootID, let parentID {
            body["root"] = String(rootID)
            body["parent"] = String(parentID)
        }
        try await postInteraction("/x/v2/reply/add", body, EmptyBiliPayload.self, auth: auth,
            referer: "https://t.bilibili.com/").checkCode()
    }

    private func postInteraction<T: Decodable>(
        _ route: String, _ body: [String: String], _: T.Type, auth: BiliAccountCredentialSnapshot,
        referer: String = "https://www.bilibili.com/"
    ) async throws -> BiliResponse<T> {
        guard auth.isLoggedIn else { throw BiliAPIError.missingSESSDATA }
        guard let csrf = auth.csrfToken?.trimmedNil else { throw BiliAPIError.missingCSRF }
        let epoch = try context(for: auth, purpose: .interaction)
        let url = try BiliContentEndpoint.resolvedURL(base: apiBase, path: route, query: [:])
        guard url.scheme == "https", url.host == apiBase.host else { throw CatalogError.rejected }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        req.httpMethod = "POST"
        req.httpShouldHandleCookies = false
        req.setValue(auth.cookieHeader, forHTTPHeaderField: "Cookie")
        req.setValue(referer, forHTTPHeaderField: "Referer")
        req.setValue("https://www.bilibili.com", forHTTPHeaderField: "Origin")
        req.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        req.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let fields = body.merging(["csrf": csrf]) { _, verified in verified }
        req.httpBody = try Data(fields.sorted(by: { $0.key < $1.key }).map { key, value in
            guard let encoded = value.addingPercentEncoding(withAllowedCharacters: allowed)
            else { throw CatalogError.rejected }
            return "\(key)=\(encoded)"
        }.joined(separator: "&").utf8)
        let fence = await risk.checkCooldownAndEpoch(for: req)
        try validate(epoch)
        if fence.decision.isCoolingDown {
            throw BiliAPIError.api(code: fence.decision.reasonCode, message: "接口冷却中，请稍后重试。")
        }
        // A timed-out submission may have succeeded. No automatic POST replay.
        let (bytes, response) = try await send(req, epoch: epoch)
        try validate(epoch)
        guard let http = response as? HTTPURLResponse else { throw CatalogError.unavailable }
        await risk.recordHTTPResponse(http, for: req, expectedEpoch: fence.epoch)
        try validate(epoch)
        guard http.statusCode == 200 else { throw BiliAPIError.api(code: http.statusCode, message: nil) }
        return try JSONDecoder.bili.decode(BiliResponse<T>.self, from: bytes)
    }

    func relatedScope(for auth:BiliAccountCredentialSnapshot,purpose:BiliAccountPurpose = .main)->SharedRelatedScope{
        let identifiable = !auth.isLoggedIn || (auth.accountMID ?? 0) > 0
        let identity:String
        if identifiable{
            identity = auth.isLoggedIn ? "mid-\(auth.accountMID!)" : "guest"
        }else{
            identity = "opaque-\(auth.version)"
        }
        return SharedRelatedScope(
            purpose:purpose.rawValue,
            identity:identity,
            credentialVersion:auth.version,
            guest:!auth.isLoggedIn,
            networkGeneration:NetworkPathSnapshot.shared.networkGeneration,
            cacheable:identifiable)
    }
    func cachedRelatedVideos(_ movie:Movie,expectedAuth:BiliAccountCredentialSnapshot?=nil) async -> [VideoItem]?{
        let purpose=BiliRequestAccountUse.content.purpose,auth=expectedAuth ?? snapshot(purpose)
        let canonical=BiliVideoID.canonicalPlayableID(movie.bvid)
        let mediaID = BiliVideoID.extractBVID(from:canonical)==canonical ? canonical : ((movie.aid ?? 0)>0 ? "aid:\(movie.aid!)" : "")
        guard !mediaID.isEmpty else{return nil}
        let key=SharedRelatedKey(scope:relatedScope(for:auth,purpose:purpose),mediaID:mediaID)
        let items=await relatedBroker.cached(key)
        guard snapshot(purpose)==auth else{return nil}
        return items
    }
    func invalidateRelatedCache(){
        Task{await relatedBroker.invalidate()}
    }
    func relatedVideos(_ movie:Movie,forceRefresh:Bool=false,expectedAuth:BiliAccountCredentialSnapshot?=nil) async throws->[VideoItem]{
        let purpose=BiliRequestAccountUse.content.purpose,auth=expectedAuth ?? snapshot(purpose)
        guard snapshot(purpose)==auth else{throw CatalogError.changedScope}
        // The mobile PGC player does not request unrelated UGC recommendations.
        if movie.isPGC{return []}
        let canonical=BiliVideoID.canonicalPlayableID(movie.bvid)
        guard BiliVideoID.extractBVID(from:canonical)==canonical || (movie.aid ?? 0)>0 else{throw CatalogError.rejected}
        let id:(key:String,value:String)
        let mediaID:String
        if BiliVideoID.extractBVID(from:canonical)==canonical{
            id=BiliVideoID.webViewIdentifierQueryItem(for:canonical)
            mediaID=canonical
        }else if let aid=movie.aid,aid>0{
            id=("aid",String(aid))
            mediaID="aid:\(aid)"
        }else{throw CatalogError.rejected}
        let scope=relatedScope(for:auth,purpose:purpose)
        let key=SharedRelatedKey(scope:scope,mediaID:mediaID)
        let items=try await relatedBroker.load(
            key,
            forceRefresh:forceRefresh,
            priority:.utility,
            isCurrent:{true},
            fetch:{[weak self] in
                guard let self else{throw CancellationError()}
                try await MainActor.run{
                    guard self.snapshot(purpose)==auth,self.relatedScope(for:auth,purpose:purpose)==scope else{
                        throw CatalogError.changedScope
                    }
                }
                return try await self.fetchRelatedRaw(id:id,canonical:canonical,auth:auth,purpose:purpose)
            })
        try Task.checkCancellation()
        guard snapshot(purpose)==auth,relatedScope(for:auth,purpose:purpose)==scope else{throw CatalogError.changedScope}
        return items
    }
    private func fetchRelatedRaw(id:(key:String,value:String),canonical:String,auth:BiliAccountCredentialSnapshot,purpose:BiliAccountPurpose) async throws->[VideoItem]{
        let (data,_)=try await get(BiliContentEndpoint.relatedPath,[id.key:id.value,"pn":"1","ps":"40"],MacRelatedPage.self,auth:auth,purpose:purpose,emptyPayload:MacRelatedPage([]))
        var seen=Set<String>()
        let filtered=data.items.filter{
            let m=Movie($0)
            return Self.watchPage(m) != nil && $0.bvid != canonical && seen.insert($0.bvid).inserted
        }
        if !data.items.isEmpty && filtered.isEmpty && data.items.contains(where:{$0.bvid != canonical}){throw CatalogError.rejected}
        return filtered
    }
    func related(_ movie:Movie,forceRefresh:Bool=false,expectedAuth:BiliAccountCredentialSnapshot?=nil) async throws->[Movie]{
        try await relatedVideos(movie,forceRefresh:forceRefresh,expectedAuth:expectedAuth).map(Movie.init)
    }
    func profile() async throws->NavUserInfo{
        let purpose=BiliRequestAccountUse.content.purpose,auth=snapshot(purpose);let (user,_)=try await get("/x/web-interface/nav",[:],NavUserInfo.self,auth:auth,purpose:purpose,allowGuestNav:true)
        guard snapshot(purpose)==auth, user.mid==auth.accountMID || !auth.isLoggedIn else{throw CatalogError.changedScope}
        if auth.isLoggedIn,user.isLogin==true,let mid=auth.accountMID{account.updateAccountUser(mid:mid,user:user)}
        return user
    }
    private func wbi(_ auth:BiliAccountCredentialSnapshot,purpose:BiliAccountPurpose,forcesNetworkRefresh:Bool=false) async throws->WBIKeys{
        let epoch=try context(for:auth,purpose:purpose)
        if !forcesNetworkRefresh,let keys=epoch.signingKeys,let date=epoch.keysDate,WBISigner.isKeyFresh(storedAt:date){return keys}
        let scopeKey=MacPersistedWBIKeyStore.accountScopeKey(isLoggedIn:auth.isLoggedIn,accountMID:auth.accountMID)
        if !forcesNetworkRefresh, (!auth.isLoggedIn || (auth.accountMID ?? 0) > 0), let persisted=MacPersistedWBIKeyStore.load(accountScopeKey:scopeKey){
            epoch.signingKeys=persisted.keys;epoch.keysDate=persisted.storedAt
            return persisted.keys
        }
        let (nav,_)=try await get("/x/web-interface/nav",[:],NavUserInfo.self,auth:auth,purpose:purpose,allowGuestNav:true)
        try validate(epoch)
        guard let image=nav.wbiImg else{throw BiliAPIError.missingPayload}
        let img=URL(string:image.imgURL)?.deletingPathExtension().lastPathComponent ?? ""
        let sub=URL(string:image.subURL)?.deletingPathExtension().lastPathComponent ?? ""
        guard img.count==32,sub.count==32 else{throw BiliAPIError.missingPayload}
        let keys=WBIKeys(imgKey:img,subKey:sub)
        let now=Date()
        try validate(epoch);epoch.signingKeys=keys;epoch.keysDate=now
        if !auth.isLoggedIn || (auth.accountMID ?? 0) > 0 { MacPersistedWBIKeyStore.save(keys:keys,storedAt:now,accountScopeKey:scopeKey) }
        return keys
    }
    private func startupKey(_ movie:Movie,auth:BiliAccountCredentialSnapshot)->StartupWarmKey{
        let environment=PlaybackEnvironment.current
        let codec=VideoCodecPreference.stored()
        let scope=StartupWarmScope(accountVersion:auth.version,accountMID:auth.accountMID,
            loggedIn:auth.isLoggedIn,purposeEnabled:auth.isPurposeEnabled,
            network:.current(networkClass:environment.networkClass),codec:codec,
            backupAudio:PlaybackAudioURLPolicy.stored(),requiresHardwareDecode:PlaybackHardwareDecodePolicy.stored(),
            isCellularNetwork:CellularBiliTrafficCompatibility.currentState.isCellularNetwork)
        // A package describes the default part. The speculative seed is not the
        // request identity; startupData.cid is validated against authoritative /view before publication.
        return StartupWarmKey(bvid:movie.bvid,cid:nil,page:nil,
            preferredQuality:SharedPlaybackQualityPreference.storedTarget(networkClass:environment.networkClass),
            codecPolicy:codec.rawValue,scope:scope)
    }
    func cancelStartupWarmup(for bvid:String?=nil){
        for key in startupBroker.allKeys where bvid==nil || bvid==key.bvid {
            if startupBroker.pending(for:key) != nil { MacPreloadTelemetry.shared.recordCancelled(bvid:key.bvid) }
            startupBroker.remove(key)
        }
    }
    /// Cancels only in-flight speculative tasks while keeping scope-valid ready cache entries reusable.
    func cancelPendingStartupWarmup(for bvid:String?=nil,preservingPressed:Bool=false){
        let now=Date()
        for key in startupBroker.pendingKeys where bvid==nil || bvid==key.bvid {
            if preservingPressed,let hold=pressedStartupHold,hold.bvid==key.bvid,hold.until>now{continue}
            MacPreloadTelemetry.shared.recordCancelled(bvid:key.bvid)
            startupBroker.cancel(key)
        }
    }
    func cancelStartupWarmup(preserving bvid:String){
        for key in startupBroker.allKeys where key.bvid != bvid {
            if startupBroker.pending(for:key) != nil { MacPreloadTelemetry.shared.recordCancelled(bvid:key.bvid) }
            startupBroker.remove(key)
        }
    }
    func prewarmStartup(_ movie:Movie,intent:PlaybackEntryIntent,activePlaybackBandwidthConstrained:Bool=false,isFocusedOtherPlayback:Bool=false){
        guard intent.isSpeculative, !movie.isPGC, Self.watchPage(movie) != nil else{return}
        let env=PlaybackEnvironment.current
        let tier:StartupMediaPrefetchBudgetPolicy.NetworkTier = switch env.networkClass {
        case .wifi: .wifi
        case .cellular: .cellular
        case .constrained: .constrained
        case .unknown: .unknown
        }
        let budget=StartupMediaPrefetchBudgetPolicy.evaluate(
            network:tier,
            isLowPowerModeEnabled:env.isLowPowerModeEnabled,
            isThermallyElevated:env.isThermallyElevated,
            isLowDataModeEnabled:env.isLowDataModeEnabled,
            isActivePlaybackBandwidthConstrained:activePlaybackBandwidthConstrained,
            isFocusedOtherPlayback:isFocusedOtherPlayback,
            pressureUntil:startupPressureUntil)
        guard budget.allowsMetadata else{cancelPendingStartupWarmup();return}
        let auth=snapshot(),key=startupKey(movie,auth:auth),now=Date()
        trimReadyStartupPackages(now:now)
        if intent.isPressed {pressedStartupHold=(movie.bvid,now.addingTimeInterval(StartupSpeculationPolicy.pressedPriorityHold))}
        else if let hold=pressedStartupHold,hold.bvid != movie.bvid,hold.until>now,
            startupBroker.pendingKeys.contains(where:{$0.bvid==hold.bvid}) {return}
        switch startupBroker.eligible(key,now:now,maximumPendingAge:StartupSpeculationPolicy.maximumPendingAge) {
        case .ready,.pending:return
        case .miss:break
        }
        cancelPendingStartupWarmup()
        MacPreloadTelemetry.shared.recordTop1Selected(bvid:movie.bvid)
        let id=UUID()
        let task=Task(priority:intent.priority){[weak self] () throws -> StartupData in
            guard let self else{throw CancellationError()}
            do{
                let value=try await self.fetchStartupData(movie,selectedCID:nil,auth:auth,key:key)
                try Task.checkCancellation()
                guard self.snapshot()==auth,self.startupKey(movie,auth:auth)==key else{throw CatalogError.changedScope}
                let completed=Date()
                if self.startupBroker.publish(.init(ownerID:id,value:value,date:completed,expiresAt:value.expiresAt),
                    for:key,owner:id,now:completed){
                    MacPreloadTelemetry.shared.recordReadyPublished()
                    self.trimReadyStartupPackages(now:completed)
                }
                return value
            }catch{
                self.startupBroker.finish(key,owner:id)
                throw error
            }
        }
        startupBroker.start(key:key,owner:id,task:task,demand:false,beganAt:now)
    }
    private func fetchStartupData(_ movie:Movie,selectedCID:Int?,auth:BiliAccountCredentialSnapshot,
        key:StartupWarmKey) async throws -> StartupData {
        let scope=key.scope.network
        if movie.isPGC{return try await fetchPGCStartupData(movie,selectedCID:selectedCID,auth:auth,key:key)}
        // Only a CID supplied by the exact BV feed/detail projection is admissible.
        // Never infer the CID from AID, another part or playback history alone.
        let hintedCID = SharedStartupSeedCID.requestHint(bvid: movie.bvid,
            seedCID: movie.startupCID, selectedCID: selectedCID)
        let hintedTask: Task<(PlayURLData, Double), Error>? = hintedCID.map { cid in
            Task { try await self.fetchStartupRaw(movie, cid: cid, auth: auth, key: key) }
        }
        defer { hintedTask?.cancel() }
        let detailStart=CACurrentMediaTime()
        return try await withTaskCancellationHandler {
            let (details,_)=try await get(BiliContentEndpoint.detailPath,["bvid":movie.bvid],Details.self,auth:auth,purpose:.playback)
            let detailWorkMs=(CACurrentMediaTime()-detailStart)*1000
            let cid=selectedCID ?? details.cid
            guard cid>0,cid==details.cid || details.pages?.contains(where:{$0.cid==cid})==true else{throw CatalogError.rejected}
            // A malformed authoritative response must not be associated with a different request.
            if let actualBVID=details.bvid, actualBVID != movie.bvid { throw CatalogError.rejected }
            try Task.checkCancellation()
            guard snapshot()==auth,scope.isCurrent(),startupKey(movie,auth:auth)==key else{throw CatalogError.changedScope}
            let raw: PlayURLData, playURLWorkMs: Double
            let reuseHint = SharedStartupSeedCID.canConsume(hint: hintedCID, bvid: movie.bvid,
                authoritativeBVID: details.bvid, authoritativeCID: cid)
            if reuseHint, let hintedTask {
                // Matched confirmed request is demand. Join it; never start a second identical request.
                (raw,playURLWorkMs)=try await hintedTask.value
            } else {
                hintedTask?.cancel()
                (raw,playURLWorkMs)=try await fetchStartupRaw(movie,cid:cid,auth:auth,key:key)
            }
            try Task.checkCancellation()
            guard snapshot()==auth,scope.isCurrent(),startupKey(movie,auth:auth)==key else{throw CatalogError.changedScope}
            SharedRelayMetrics.record(.manifestStage,metricsID:movie.bvid,
                message:"startupCIDPath=\(reuseHint ? "verifiedParallel" : hintedCID == nil ? "serialNoSeed" : "seedRejected")")
            return StartupData(details:details,cid:cid,raw:raw,
                expiresAt:PlayURLMediaExpiration.expirationDate(for:raw,storedAt:Date(),fallbackTTL:StartupSpeculationPolicy.readyTTL),
                detailWorkMs:detailWorkMs,playURLWorkMs:playURLWorkMs,completedAt:CACurrentMediaTime())
        } onCancel: { hintedTask?.cancel() }
    }
    private func fetchStartupRaw(_ movie:Movie,cid:Int,auth:BiliAccountCredentialSnapshot,
        key:StartupWarmKey) async throws -> (PlayURLData, Double) {
        try Task.checkCancellation()
        guard snapshot()==auth,key.scope.network.isCurrent(),startupKey(movie,auth:auth)==key else{throw CatalogError.changedScope}
        let playURLStart=CACurrentMediaTime()
        let keys=try await wbi(auth,purpose:.playback)
        try Task.checkCancellation()
        guard snapshot()==auth,key.scope.network.isCurrent(),startupKey(movie,auth:auth)==key else{throw CatalogError.changedScope}
        var params=BiliSharedPlayURLQuery.base(bvid:movie.bvid,cid:cid,qn:(key.preferredQuality ?? SharedPlaybackQualityPreference.defaultPreferred),tryLook:!auth.isLoggedIn)
        params["platform"]="pc"
        let (data,_)=try await get("/x/player/wbi/playurl",WBISigner.sign(params,keys:keys),PlayURLData.self,auth:auth,purpose:.playback)
        try Task.checkCancellation()
        return (data,(CACurrentMediaTime()-playURLStart)*1000)
    }
    private func fetchPGCSeason(route:PgcSeasonRoute,auth:BiliAccountCredentialSnapshot,
        scope:PlaybackCDNRouteHealthScope) async throws -> PgcSeasonInfo {
        let candidates=BiliSharedPGCRequest.seasonCandidates(seasonID:route.seasonID,epID:route.episodeID)
        guard !candidates.isEmpty else{throw PgcEpisodePlaybackError.unavailable}
        var lastError:Error?
        for candidate in candidates{
            try Task.checkCancellation()
            guard snapshot()==auth,scope.isCurrent() else{throw CatalogError.changedScope}
            do{
                let (raw,_)=try await get(BiliSharedPGCRequest.seasonPath,candidate.query,PgcSeasonInfo.self,
                    auth:auth,purpose:.playback,referer:candidate.referer,userAgent:BiliSharedPGCRequest.webUserAgent)
                try Task.checkCancellation()
                guard snapshot()==auth,scope.isCurrent() else{throw CatalogError.changedScope}
                if let seasonID=route.seasonID {
                    guard raw.seasonID==nil || raw.seasonID==seasonID else{throw PgcEpisodePlaybackError.unavailable}
                    return raw.withFallbackSeasonID(seasonID)
                }
                return raw
            }catch is CancellationError{throw CancellationError()}
            catch{
                guard snapshot()==auth,scope.isCurrent() else{throw CatalogError.changedScope}
                lastError=error
            }
        }
        throw lastError ?? BiliAPIError.missingPayload
    }
    private func selectedPGCVideo(route:PgcSeasonRoute,season:PgcSeasonInfo)throws->VideoItem{
        guard let item=route.playbackEpisode(in:season)?.videoItem(in:season),
              let ep=item.pgcEpisodeID,ep>0,let cid=item.cid,cid>0,
              route.episodeID==nil || route.episodeID==ep else{throw PgcEpisodePlaybackError.unavailable}
        return item
    }
    /// Same native episode/default-season selector as iOS, not an ep→BV guess.
    func resolveSearchPGC(route:PgcSeasonRoute,expectedAuth auth:BiliAccountCredentialSnapshot) async throws -> (Movie,Int){
        let scope=PlaybackCDNRouteHealthScope.current()
        guard snapshot()==auth,scope.isCurrent() else{throw CatalogError.changedScope}
        let season=try await fetchPGCSeason(route:route,auth:auth,scope:scope)
        let video=try selectedPGCVideo(route:route,season:season)
        try Task.checkCancellation()
        guard snapshot()==auth,scope.isCurrent(),let cid=video.cid else{throw CatalogError.changedScope}
        pgcMetadataSeed=PGCMetadataSeed(video:video,auth:auth,network:scope,expiresAt:Date().addingTimeInterval(20))
        return (Movie(video),cid)
    }
    private func fetchPGCStartupData(_ movie:Movie,selectedCID:Int?,auth:BiliAccountCredentialSnapshot,
        key:StartupWarmKey) async throws -> StartupData {
        guard let ep=movie.pgcEpisodeID,ep>0,snapshot()==auth,key.scope.network.isCurrent(),
              startupKey(movie,auth:auth)==key else{throw CatalogError.changedScope}
        let start=CACurrentMediaTime()
        let video:VideoItem
        if let seed=pgcMetadataSeed,seed.auth==auth,seed.network==key.scope.network,
           seed.expiresAt>Date(),seed.video.pgcEpisodeID==ep,seed.video.pgcSeasonID==movie.pgcSeasonID,
           seed.video.bvid==movie.bvid,seed.video.cid==movie.startupCID {
            pgcMetadataSeed=nil
            video=seed.video
        }else{
            let route=PgcSeasonRoute(episodeID:ep,seasonID:movie.pgcSeasonID,title:movie.title,cover:movie.pic)
            let season=try await fetchPGCSeason(route:route,auth:auth,scope:key.scope.network)
            video=try selectedPGCVideo(route:route,season:season)
        }
        try Task.checkCancellation()
        guard snapshot()==auth,key.scope.network.isCurrent(),startupKey(movie,auth:auth)==key else{throw CatalogError.changedScope}
        guard let cid=video.cid,cid>0,video.bvid==movie.bvid,video.pgcEpisodeID==ep,
              selectedCID==nil || selectedCID==cid,
              movie.startupCID==nil || movie.startupCID==cid else{throw PgcEpisodePlaybackError.unavailable}
        let details=Details(cid:cid,desc:video.desc,pages:video.pages,dimension:video.dimension,aid:video.aid,
            title:video.title,owner:video.owner,stat:video.stat,bvid:video.bvid)
        let detailWorkMs=(CACurrentMediaTime()-start)*1000
        let playStart=CACurrentMediaTime()
        let raw=try await fetchPGCPlaybackRaw(movie,cid:cid,auth:auth,key:key,
            quality:key.preferredQuality ?? SharedPlaybackQualityPreference.defaultPreferred,codec:key.scope.codec)
        return StartupData(details:details,cid:cid,raw:raw,
            expiresAt:PlayURLMediaExpiration.expirationDate(for:raw,storedAt:Date(),fallbackTTL:StartupSpeculationPolicy.readyTTL),
            detailWorkMs:detailWorkMs,playURLWorkMs:(CACurrentMediaTime()-playStart)*1000,completedAt:CACurrentMediaTime())
    }
    /// The existing account-owned WBI transport and shared codec policy, with the
    /// dedicated PGC endpoint. Explicit API denial is terminal; no alternative API.
    private func fetchPGCPlaybackRaw(_ movie:Movie,cid:Int,auth:BiliAccountCredentialSnapshot,key:StartupWarmKey,
        quality:Int,codec:VideoCodecPreference,exactRendition:Bool=false,extraFence:(()->Bool)?=nil) async throws -> PlayURLData {
        guard let ep=movie.pgcEpisodeID,ep>0,cid>0 else{throw PgcEpisodePlaybackError.unavailable}
        func validate()throws{
            try Task.checkCancellation()
            guard snapshot()==auth,key.scope.network.isCurrent(),startupKey(movie,auth:auth)==key,
                  extraFence?() ?? true else{throw CatalogError.changedScope}
        }
        try validate()
        var keys=try await wbi(auth,purpose:.playback)
        try validate()
        var refreshedKeys=false,lastError:Error?,best:PlayURLData?
        let referer=BiliSharedPGCRequest.referer(seasonID:movie.pgcSeasonID,epID:ep)
        for preference in PlayURLCodecPreference.playbackOrder(for:codec,requestedQuality:quality){
            try validate()
            let query=BiliSharedPGCRequest.playQuery(bvid:movie.bvid,cid:cid,seasonID:movie.pgcSeasonID,epID:ep,
                requestedQuality:quality,platform:"pc",codec:preference)
            do{
                let response:PgcPlayURLResult
                do{
                    response=try await get(BiliSharedPGCRequest.playURLPath,WBISigner.sign(query,keys:keys),PgcPlayURLResult.self,
                        auth:auth,purpose:.playback,referer:referer,userAgent:BiliSharedPGCRequest.webUserAgent).0
                }catch where !refreshedKeys && SharedWBIRefreshPolicy.isRiskControlError(error){
                    refreshedKeys=true
                    try validate()
                    keys=try await wbi(auth,purpose:.playback,forcesNetworkRefresh:true)
                    try validate()
                    response=try await get(BiliSharedPGCRequest.playURLPath,WBISigner.sign(query,keys:keys),PgcPlayURLResult.self,
                        auth:auth,purpose:.playback,referer:referer,userAgent:BiliSharedPGCRequest.webUserAgent).0
                }
                try validate()
                // The caller validates a manual/recovery's exact representation
                // (quality, codec, fps, range) against this raw signed manifest.
                // Do not let the global default codec hide that rendition.
                if exactRendition{return try BiliSharedPGCRequest.responseData(response)}
                let data=try BiliSharedPGCRequest.validatedData(response,codec:preference,requestedQuality:quality)
                let family=preference == .automatic ? codec.codecOrder.first:preference.selectionCodecFamily
                if SharedPlayURLCodecPolicy.shouldContinueCodecFallback(for:data,requestedQuality:quality,
                    requestedCodecFamily:family,allowsUnavailableQualityFallback:preference.allowsUnavailableQualityFallback){
                    best=SharedPlayURLCodecPolicy.preferredStartupCandidate(best,data,requestedQuality:quality)
                    continue
                }
                return data
            }catch{
                try validate()
                // Account/region/risk/API denial cannot be treated as a codec failure.
                guard !exactRendition,SharedPlayURLCodecPolicy.shouldTryAlternatePlayURLCodec(after:error) else{throw error}
                lastError=error
            }
        }
        try validate()
        if let best{return best}
        throw lastError ?? BiliAPIError.emptyPlayURL
    }
    func resolveSearchVideo(bvid: String?, aid: Int?, page: Int?, cid: Int?,
        expectedAuth auth: BiliAccountCredentialSnapshot) async throws -> (Movie, Int?) {
        guard snapshot() == auth else { throw CatalogError.changedScope }
        // Ordinary BV opens already fetch detail through the playback pipeline.
        if let bvid, page == nil, cid == nil {
            return (Movie(bvid: bvid, title: bvid, pic: nil, owner: nil), nil)
        }
        guard let query = bvid.map({ ["bvid": $0] }) ?? aid.map({ ["aid": String($0)] }) else { throw CatalogError.rejected }
        let (item, _) = try await get(BiliContentEndpoint.detailPath, query, VideoItem.self, auth: auth, purpose: .playback)
        try Task.checkCancellation()
        guard snapshot() == auth else { throw CatalogError.changedScope }
        let movie = Movie(item)
        guard Self.watchPage(movie) != nil,bvid==nil || item.bvid==bvid,aid==nil || item.aid==aid else{throw CatalogError.rejected}
        let selected=try BiliPlaybackLinkPartSelection.selectedCID(page:page,cid:cid,defaultCID:item.cid,pages:item.pages)
        return (movie,selected)
    }
    func stream(_ movie:Movie,selectedCID:Int? = nil,entryIntent:PlaybackLoadEntryIntent = .newOpen,expectedAuth:BiliAccountCredentialSnapshot?=nil,startupTapIntent:StartupTapIntent?=nil) async throws->(MacDeclaredPlaybackPlan,Details,Int){
        try Task.checkCancellation()
        guard Self.watchPage(movie) != nil else{throw CatalogError.rejected}
        let auth=expectedAuth ?? snapshot(),key=startupKey(movie,auth:auth)
        guard snapshot()==auth else{throw CatalogError.changedScope}
        var prepared:StartupData?
        var warmUse="miss"
        // Consume exactly this package; all other speculative owners become cancellable.
        trimReadyStartupPackages()
        let claimed: StartupBroker.Claim
        if !movie.isPGC, entryIntent.allowsStartupCache, selectedCID==nil {
            claimed=startupBroker.claim(key,now:Date(),maximumPendingAge:StartupSpeculationPolicy.maximumPendingAge)
        } else { claimed = .miss }
        cancelStartupWarmup()
        switch claimed {
        case .ready(let ready): prepared=ready.value;warmUse="ready"
        case .pending(let entry):
            do{
                let finished = await withTaskCancellationHandler {
                    await PendingTaskDeadline.finishes(entry.task, within: SharedStartupSeedCID.maximumSpeculativeJoinNanoseconds)
                } onCancel: { entry.task.cancel() }
                if finished {
                    try Task.checkCancellation()
                    let value=try await entry.task.value
                    if PlayURLMediaExpiration.isReusable(expirationDate:value.expiresAt){prepared=value;warmUse="joined"}
                } else {
                    entry.task.cancel()
                    MacPreloadTelemetry.shared.recordCancelled(bvid:movie.bvid)
                    try Task.checkCancellation()
                    SharedRelayMetrics.record(.manifestStage,metricsID:movie.bvid,message:"startupWarm join=deadlineCancelled")
                }
            }catch{try Task.checkCancellation()}
        case .miss:break
        }
        try Task.checkCancellation()
        guard snapshot()==auth,key.scope.network.isCurrent() else{throw CatalogError.changedScope}
        // Preference changes fence pending and cold results alike; never select using a different profile from the query.
        guard startupKey(movie,auth:auth)==key else{throw CatalogError.changedScope}
        // A speculative miss uses exactly the original cold request path.
        let value:StartupData
        if let prepared{value=prepared}
        else{value=try await fetchStartupData(movie,selectedCID:selectedCID,auth:auth,key:key)}
        try Task.checkCancellation()
        guard snapshot()==auth,key.scope.network.isCurrent(),startupKey(movie,auth:auth)==key else{throw CatalogError.changedScope}
        guard let plan=MacDeclaredPlaybackPlan.resolve(data:value.raw,scope:key.scope.network,credentialVersion:auth.version,
            accountMID:auth.accountMID,codec:key.scope.codec,preferredQuality:(key.preferredQuality ?? SharedPlaybackQualityPreference.defaultPreferred),
            requiresHardwareDecode:key.scope.requiresHardwareDecode,prefersBackupAudioURL:key.scope.backupAudio,
            shouldPreferEfficientVideo:PlaybackEnvironment.current.shouldPreferConservativePlayback,isCellularNetwork:key.scope.isCellularNetwork) else{
            // Failed speculative data must not suppress the cold route's original fallback.
            guard prepared != nil else{throw CatalogError.unsupported}
            SharedRelayMetrics.record(.manifestStage,metricsID:movie.bvid,message:"startupWarm consume=unusableFallback")
            let fresh=try await fetchStartupData(movie,selectedCID:selectedCID,auth:auth,key:key)
            guard snapshot()==auth,key.scope.network.isCurrent(),startupKey(movie,auth:auth)==key else{throw CatalogError.changedScope}
            guard let plan=MacDeclaredPlaybackPlan.resolve(data:fresh.raw,scope:key.scope.network,credentialVersion:auth.version,
                accountMID:auth.accountMID,codec:key.scope.codec,preferredQuality:(key.preferredQuality ?? SharedPlaybackQualityPreference.defaultPreferred),
                requiresHardwareDecode:key.scope.requiresHardwareDecode,prefersBackupAudioURL:key.scope.backupAudio,
                shouldPreferEfficientVideo:PlaybackEnvironment.current.shouldPreferConservativePlayback,isCellularNetwork:key.scope.isCellularNetwork) else{throw CatalogError.unsupported}
            recordPreloadOutcome(startupTapIntent,movie:movie,cache:"unusableFallback")
            recordStartupTapData(startupTapIntent,movie:movie,value:fresh,cache:"unusableFallback")
            return(plan.retaining(.init(bvid:movie.bvid,cid:fresh.cid,data:fresh.raw,expiresAt:fresh.expiresAt,backup:key.scope.backupAudio,cellular:key.scope.isCellularNetwork)),fresh.details,fresh.cid)
        }
        SharedRelayMetrics.record(.manifestStage,metricsID:movie.bvid,message:"startupWarm consume=\(warmUse)")
        let measuredCache:String
        if let intent=startupTapIntent,warmUse=="ready" || warmUse=="joined"{
            measuredCache=value.completedAt<=intent.at ? "ready":"joined"
        }else{measuredCache=warmUse}
        recordPreloadOutcome(startupTapIntent,movie:movie,cache:measuredCache)
        recordStartupTapData(startupTapIntent,movie:movie,value:value,cache:measuredCache)
        return(plan.retaining(.init(bvid:movie.bvid,cid:value.cid,data:value.raw,expiresAt:value.expiresAt,backup:key.scope.backupAudio,cellular:key.scope.isCellularNetwork)),value.details,value.cid)
    }
    private func recordPreloadOutcome(_ intent:StartupTapIntent?,movie:Movie,cache:String){
        // Only measured user taps belong to the hit-rate denominator. API/byte counters are not observed here.
        guard intent != nil else{return}
        let telemetry=MacPreloadTelemetry.shared.recordOpen(bvid:movie.bvid,cacheOutcome:cache)
        MacPlaybackDiagLogger.write([
            "event":"preloadOutcome","bvid":movie.bvid,"cache":cache,
            "speculativeAdmissions":telemetry.top1SelectedCount,"warmClickHits":telemetry.top1ClickHitCount,
            "warmClickHitRate":telemetry.top1ClickHitRate,"readyCount":telemetry.readyCount,
            "joinedCount":telemetry.joinedCount,"missCount":telemetry.missCount,
            "cancelledCount":telemetry.cancelledCount,"readyPublished":telemetry.readyPublishedCount,
            "cancelRate":telemetry.cancelRate,"extraAPICount":"unobserved","unusedPrefetchBytes":"unobserved"
        ])
    }
    private func recordStartupTapData(_ intent:StartupTapIntent?,movie:Movie,value:StartupData,cache:String){
        guard let intent,StartupTapMeasurementLedger.shared.bind(intent,bvid:movie.bvid,cid:value.cid) else{return}
        StartupTapMeasurementLedger.shared.evidence(intent,values:[
            "cache":cache,"detailWorkMs":String(format:"%.1f",value.detailWorkMs),
            "playURLWorkMs":String(format:"%.1f",value.playURLWorkMs),
            "tapToAPIReadyMs":String(format:"%.1f",(CACurrentMediaTime()-intent.at)*1000)])
    }
    func generateLogin(expectedAuth:BiliAccountCredentialSnapshot) async throws->QRCodeLoginInfo{
        try await get("/x/passport-login/web/qrcode/generate",[:],QRCodeLoginInfo.self,auth:expectedAuth,purpose:.main,base:passportBase,anonymous:true).0
    }
    func pollLogin(_ key:String,expectedAuth:BiliAccountCredentialSnapshot) async throws->QRCodeLoginPollStatus{
        let epoch=try context(for:expectedAuth,purpose:.main)
        let (data,http)=try await get("/x/passport-login/web/qrcode/poll",["qrcode_key":key],QRCodeLoginPollData.self,auth:expectedAuth,purpose:.main,base:passportBase,anonymous:true)
        try validate(epoch)
        if data.status == .confirmed{
            let headers=http.allHeaderFields.reduce(into:[String:String]()){$0[String(describing:$1.key)]=String(describing:$1.value)}
            guard let url=http.url,url.host=="passport.bilibili.com" else{throw CatalogError.rejected}
            let cookies=HTTPCookie.cookies(withResponseHeaderFields:headers,for:url).filter{
                let host=$0.domain.trimmingCharacters(in:CharacterSet(charactersIn:".")).lowercased()
                return host=="bilibili.com" || host.hasSuffix(".bilibili.com")
            }
            // Never read shared browser cookie storage or the response URL's secret query.
            try validate(epoch)
            let credentials=try DesktopQRValidation.confirmedCookies(cookies)
            let previousPlayback=requestScope(.playback)
            try account.saveLoginCookies(credentials,credentialKind:.web)
            invalidateChangedAccountScopes(previousPlayback:previousPlayback)
        }
        return data.status
    }
}
