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
    init(bvid:String,title:String,pic:String?,owner:Owner?,duration:Int?=nil,viewCount:Int?=nil,aid:Int?=nil,reason:String?=nil,startupCID:Int?=nil){
        self.bvid=bvid;self.title=title;self.pic=pic;self.owner=owner;self.duration=duration;self.viewCount=viewCount;self.aid=aid;self.reason=reason;self.startupCID=startupCID
    }
    init(_ video:VideoItem){self.init(bvid:video.bvid,title:video.title,pic:video.pic,owner:video.owner.map(Owner.init),duration:video.duration,viewCount:video.stat?.view,aid:video.aid,reason:video.recommendReason,startupCID:video.cid ?? video.pages?.first?.cid)}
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
                    redirectTrapContext:exactRendition == nil ? MacRedirectTrapContext(data:data,codec:codec,isCellularNetwork:isCellularNetwork) : nil)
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
    private var startupPressureUntil:Date?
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
        Task{await relatedBroker.invalidate()}
        credentialEpochs.invalidateChanged(current:{self.requestScope($0)},retire:{$0.cancelAll()})
    }
    func exactManualPlan(movie:Movie, cid:Int, original:MacDeclaredPlaybackPlan, requested:MacRenditionKey) async throws -> MacDeclaredPlaybackPlan {
        guard isCurrent(original), let stored=original.manualManifest, stored.bvid==movie.bvid,stored.cid==cid else { throw CatalogError.changedScope }
        let auth=snapshot(), key=startupKey(movie,auth:auth)
        // Use the currently advertised same-CID result, or refresh through the authenticated normal path.
        var source=stored
        if !PlayURLMediaExpiration.isReusable(expirationDate:source.expiresAt) {
            let fresh=try await fetchStartupData(movie,selectedCID:cid,auth:auth,key:key)
            source=MacRenditionManifest(bvid:movie.bvid,cid:fresh.cid,data:fresh.raw,expiresAt:fresh.expiresAt,backup:key.scope.backupAudio,cellular:key.scope.isCellularNetwork)
        }
        try Task.checkCancellation()
        guard source.cid==cid,isCurrent(original),startupKey(movie,auth:auth)==key else { throw CatalogError.changedScope }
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
        let keys = try await wbi(auth, purpose: .playback)
        try Task.checkCancellation()
        guard isCurrent(original),startupKey(movie,auth:auth)==key,cdnConfiguration.permits(.current()) else { throw CatalogError.changedScope }
        var params = BiliSharedPlayURLQuery.base(bvid: movie.bvid, cid: cid, qn: requested.quality, tryLook: !auth.isLoggedIn)
        params["platform"] = "pc"
        let (raw, _) = try await get("/x/player/wbi/playurl", WBISigner.sign(params, keys: keys),
            PlayURLData.self, auth: auth, purpose: .playback)
        try Task.checkCancellation()
        guard isCurrent(original), startupKey(movie, auth: auth) == key,cdnConfiguration.permits(.current()) else { throw CatalogError.changedScope }
        let expiry = PlayURLMediaExpiration.expirationDate(for: raw, storedAt: Date(), fallbackTTL: StartupSpeculationPolicy.readyTTL)
        let source = MacRenditionManifest(bvid: movie.bvid, cid: cid, data: raw, expiresAt: expiry,
            backup: key.scope.backupAudio, cellular: key.scope.isCellularNetwork)
        guard PlayURLMediaExpiration.isReusable(expirationDate: expiry),
              let data = source.exactData(for: requested),
              let resolved = MacDeclaredPlaybackPlan.resolve(data: data, scope: key.scope.network, credentialVersion: auth.version,
                accountMID: auth.accountMID, codec: .init(codecOrder: [requested.codec]), preferredQuality: requested.quality,
                requiresHardwareDecode: key.scope.requiresHardwareDecode, prefersBackupAudioURL: key.scope.backupAudio,
                isCellularNetwork: key.scope.isCellularNetwork, exactRendition: requested),
              let recovered = resolved.retaining(source).excludingFailedAudioForRecovery(excludedAudioURLs, matching: requested)
        else { throw CatalogError.unsupported }
        return recovered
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
            base:URL?=nil,anonymous:Bool=false,allowGuestNav:Bool=false,emptyPayload:T?=nil) async throws -> (T,HTTPURLResponse){
        let url=try BiliContentEndpoint.resolvedURL(base:base ?? apiBase,path:route,query:params)
        guard url.scheme=="https",["api.bilibili.com","passport.bilibili.com"].contains(url.host ?? "") else{throw CatalogError.rejected}
        var req=URLRequest(url:url,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:12)
        req.httpShouldHandleCookies=false
        req.setValue(anonymous ? auth.anonymousCookieHeader : auth.cookieHeader,forHTTPHeaderField:"Cookie")
        req.setValue(base==passportBase ? "https://passport.bilibili.com/login" : "https://www.bilibili.com/",forHTTPHeaderField:"Referer")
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
        guard aid > 0 else { throw CatalogError.rejected }
        let auth = expectedAuth ?? snapshot(.interaction)
        let pagination = String(decoding: try JSONEncoder().encode(MacCommentPaginationRequest(offset: cursor)), as: UTF8.self)
        let query = ["oid": String(aid), "type": "1", "mode": sort == .hot ? "3" : "2",
                     "plat": "1", "pagination_str": pagination]
        return try await get(BiliContentEndpoint.commentsPath, query, MacCommentPage.self,
            auth: auth, purpose: .interaction, emptyPayload: MacCommentPage()).0
    }
    func comments(aid: Int, hot: Bool, expectedAuth: BiliAccountCredentialSnapshot? = nil) async throws -> [MacCommentPreview] {
        try await commentsPage(aid: aid, sort: hot ? .hot : .time, expectedAuth: expectedAuth).items
    }

    func commentReplies(aid: Int, rootID: Int, page: Int, expectedAuth: BiliAccountCredentialSnapshot)
        async throws -> MacCommentPage {
        guard aid > 0, rootID > 0, page > 0 else { throw CatalogError.rejected }
        let query = ["oid": String(aid), "type": "1", "root": String(rootID), "pn": String(page), "ps": "20"]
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
        guard aid > 0, rpid > 0 else { throw CatalogError.rejected }
        let body = ["oid": String(aid), "type": "1", "rpid": String(rpid), "action": liked ? "1" : "0"]
        try await postInteraction("/x/v2/reply/action", body, EmptyBiliPayload.self, auth: auth).checkCode()
    }

    func addComment(aid: Int, message: String, rootID: Int?, parentID: Int?,
                    expectedAuth auth: BiliAccountCredentialSnapshot) async throws {
        guard aid > 0, let message = message.trimmedNil, (rootID == nil) == (parentID == nil),
              rootID.map({ $0 > 0 }) ?? true, parentID.map({ $0 > 0 }) ?? true
        else { throw CatalogError.rejected }
        var body = ["oid": String(aid), "type": "1", "message": message, "plat": "1"]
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
    private func wbi(_ auth:BiliAccountCredentialSnapshot,purpose:BiliAccountPurpose) async throws->WBIKeys{
        let epoch=try context(for:auth,purpose:purpose)
        if let keys=epoch.signingKeys,let date=epoch.keysDate,WBISigner.isKeyFresh(storedAt:date){return keys}
        let (nav,_)=try await get("/x/web-interface/nav",[:],NavUserInfo.self,auth:auth,purpose:purpose,allowGuestNav:true)
        try validate(epoch)
        guard let image=nav.wbiImg else{throw BiliAPIError.missingPayload}
        let img=URL(string:image.imgURL)?.deletingPathExtension().lastPathComponent ?? ""
        let sub=URL(string:image.subURL)?.deletingPathExtension().lastPathComponent ?? ""
        guard img.count==32,sub.count==32 else{throw BiliAPIError.missingPayload}
        let keys=WBIKeys(imgKey:img,subKey:sub)
        try validate(epoch);epoch.signingKeys=keys;epoch.keysDate=Date();return keys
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
        for key in startupBroker.allKeys where bvid==nil || bvid==key.bvid { startupBroker.remove(key) }
    }
    func cancelStartupWarmup(preserving bvid:String){
        for key in startupBroker.allKeys where key.bvid != bvid { startupBroker.remove(key) }
    }
    func prewarmStartup(_ movie:Movie,intent:PlaybackEntryIntent){
        guard intent.isSpeculative, Self.watchPage(movie) != nil else{return}
        let env=PlaybackEnvironment.current
        guard StartupSpeculationPolicy.allowsMetadata(wifi:env.networkClass == .wifi,
            lowPower:env.isLowPowerModeEnabled,thermal:env.isThermallyElevated,
            focusedOther:false,pressureUntil:startupPressureUntil) else{return}
        let auth=snapshot(),key=startupKey(movie,auth:auth),now=Date()
        switch startupBroker.eligible(key,now:now,maximumPendingAge:StartupSpeculationPolicy.maximumPendingAge) {
        case .ready,.pending:return
        case .miss:break
        }
        cancelStartupWarmup()
        let id=UUID()
        let task=Task(priority:intent.priority){[weak self] () throws -> StartupData in
            guard let self else{throw CancellationError()}
            do{
                let value=try await self.fetchStartupData(movie,selectedCID:nil,auth:auth,key:key)
                try Task.checkCancellation()
                guard self.snapshot()==auth,self.startupKey(movie,auth:auth)==key else{throw CatalogError.changedScope}
                let completed=Date()
                self.startupBroker.publish(.init(ownerID:id,value:value,date:completed,expiresAt:value.expiresAt),
                    for:key,owner:id,now:completed)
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
        guard Self.watchPage(movie) != nil else { throw CatalogError.rejected }
        if let cid {
            guard item.cid == cid || item.pages?.contains(where: { $0.cid == cid }) == true else { throw CatalogError.rejected }
            return (movie, cid)
        }
        if let page {
            guard let selected = item.pages?.first(where: { $0.page == page })?.cid ?? (page == 1 ? item.cid : nil) else { throw CatalogError.rejected }
            return (movie, selected)
        }
        return (movie, nil)
    }
    func stream(_ movie:Movie,selectedCID:Int? = nil,entryIntent:PlaybackLoadEntryIntent = .newOpen,expectedAuth:BiliAccountCredentialSnapshot?=nil,startupTapIntent:StartupTapIntent?=nil) async throws->(MacDeclaredPlaybackPlan,Details,Int){
        try Task.checkCancellation()
        guard Self.watchPage(movie) != nil else{throw CatalogError.rejected}
        let auth=expectedAuth ?? snapshot(),key=startupKey(movie,auth:auth)
        guard snapshot()==auth else{throw CatalogError.changedScope}
        var prepared:StartupData?
        var warmUse="miss"
        // Consume exactly this package; all other speculative owners become cancellable.
        let claimed: StartupBroker.Claim
        if entryIntent.allowsStartupCache, selectedCID==nil {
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
            recordStartupTapData(startupTapIntent,movie:movie,value:fresh,cache:"unusableFallback")
            return(plan.retaining(.init(bvid:movie.bvid,cid:fresh.cid,data:fresh.raw,expiresAt:fresh.expiresAt,backup:key.scope.backupAudio,cellular:key.scope.isCellularNetwork)),fresh.details,fresh.cid)
        }
        SharedRelayMetrics.record(.manifestStage,metricsID:movie.bvid,message:"startupWarm consume=\(warmUse)")
        let measuredCache:String
        if let intent=startupTapIntent,warmUse=="ready" || warmUse=="joined"{
            measuredCache=value.completedAt<=intent.at ? "ready":"joined"
        }else{measuredCache=warmUse}
        recordStartupTapData(startupTapIntent,movie:movie,value:value,cache:measuredCache)
        return(plan.retaining(.init(bvid:movie.bvid,cid:value.cid,data:value.raw,expiresAt:value.expiresAt,backup:key.scope.backupAudio,cellular:key.scope.isCellularNetwork)),value.details,value.cid)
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
