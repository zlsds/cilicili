import Foundation
import QuartzCore
import Combine
import os

// A persisted presentation snapshot, not a second service model. Older v3 history remains decodable.
nonisolated struct Movie: Codable, Identifiable, Hashable, Sendable {
    let bvid: String
    let title: String
    let pic: String?
    let owner: Owner?
    let duration: Int?
    let pubdate: Int?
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
    init(bvid:String,title:String,pic:String?,owner:Owner?,duration:Int?=nil,pubdate:Int?=nil,viewCount:Int?=nil,aid:Int?=nil,reason:String?=nil,startupCID:Int?=nil,pgcSeasonID:Int?=nil,pgcEpisodeID:Int?=nil){
        self.bvid=bvid;self.title=title;self.pic=pic;self.owner=owner;self.duration=duration;self.pubdate=pubdate;self.viewCount=viewCount;self.aid=aid;self.reason=reason;self.startupCID=startupCID
        self.pgcSeasonID=pgcSeasonID;self.pgcEpisodeID=pgcEpisodeID
    }
    init(_ video:VideoItem){self.init(bvid:video.bvid,title:video.title,pic:video.pic,owner:video.owner.map(Owner.init),duration:video.duration,pubdate:video.pubdate,viewCount:video.stat?.view,aid:video.aid,reason:video.recommendReason,startupCID:video.cid ?? video.pages?.first?.cid,pgcSeasonID:video.pgcSeasonID,pgcEpisodeID:video.pgcEpisodeID)}
}
// Desktop-specific projection of rich dynamic feed cards. Unsupported cards remain omitted.
nonisolated struct MacDynamicVideoPage:Decodable,Sendable{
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
        let bvid,title,cover,desc:String?;let aid,cid:Int?;let durationText:String?
        enum CodingKeys:String,CodingKey{case bvid,title,cover,desc,aid,cid,durationText="duration_text"}
        init(from decoder:Decoder)throws{let c=try decoder.container(keyedBy:CodingKeys.self);bvid=c.lossyStr(.bvid);title=c.lossyStr(.title);cover=c.lossyStr(.cover);desc=c.lossyStr(.desc);aid=c.lossyInt(.aid);cid=c.lossyInt(.cid).flatMap{$0>0 ? $0:nil};durationText=c.lossyStr(.durationText)}
    }
    func movies()->[Movie]{
        var seen=Set<String>()
        return (items ?? []).compactMap{item in
            guard let a=item.modules?.dynamic?.major?.archive,let b=a.bvid,let t=a.title,
                BiliVideoID.extractBVID(from:b)==b,seen.insert(b).inserted else{return nil}
            return Movie(bvid:b,title:t,pic:a.cover,owner:item.modules?.author.map(Movie.Owner.init),duration:parseColonDurationSeconds(a.durationText),aid:a.aid,startupCID:a.cid)
        }
    }
}
// The AppKit row projects the fields used by the mobile Web comment row.
nonisolated struct MacCommentPreview: Decodable, Identifiable, Equatable, Sendable {
    let rpid: Int
    let rootID, parentID, dialogID: Int?
    let member: CommentMember?
    var replies: [MacCommentPreview]
    let content: CommentContent?
    var like: Int?
    var rcount: Int?
    let ctime: Int?
    var likeState: Int?
    var isPinned: Bool
    var id: Int { rpid }
    var isLiked: Bool { likeState == 1 }

    init(_ comment: Comment) {
        rpid = comment.rpid
        rootID = comment.rootID; parentID = comment.parentID; dialogID = comment.dialogID
        member = comment.member; content = comment.content
        replies = (comment.replies ?? []).filter { $0.id > 0 }.map(Self.init)
        like = comment.like; rcount = comment.replyCount; ctime = comment.ctime
        likeState = comment.likeState; isPinned = comment.isPinned
    }
    init(from decoder: Decoder) throws {
        self.init(try Comment(from: decoder, toleratingMalformedRows: true))
    }
    init(placeholderID: Int, rootID: Int, parentID: Int, dialogID: Int, author: String?, time: Int) {
        self.init(Comment(rpid: placeholderID, rootID: rootID, parentID: parentID, dialogID: dialogID,
            member: author.map { CommentMember(mid: nil, uname: $0, avatar: nil) }, ctime: time))
    }
    mutating func confirmLike(_ liked: Bool) {
        if isLiked != liked, let like {
            self.like = liked ? (like == Int.max ? like : max(like + 1, 0)) : max(like, 1) - 1
        }
        likeState = liked ? 1 : 0
    }
}
private nonisolated struct MacContentRow<Value:Decodable>:Decodable{
    let value:Value?
    init(from decoder:Decoder)throws{value=try? Value(from:decoder)}
}
typealias MacCommentTarget = CommentSubjectIdentity
nonisolated struct MacCommentPage: Decodable, Sendable {
    private let page: CommentPage
    private let policy: BiliCommentFilterPolicy
    init(_ page: CommentPage, policy: BiliCommentFilterPolicy = CommentFilterStorage.stored()) {
        self.page = page
        self.policy = policy
    }
    init() { self.init(CommentPage(replies: [], topReplies: [], cursor: nil)) }
    init(from decoder: Decoder) throws {
        self.init(try CommentPage(from: decoder, toleratingMalformedRows: true))
    }
    var replies: [MacCommentPreview]? { page.replies.map { policy.filter($0).map(MacCommentPreview.init) } }
    var root: MacCommentPreview? {
        page.root.map { row in
            MacCommentPreview(row.withReplies(row.replies.map { policy.filter($0) }))
        }
    }
    var inputDisabled: Bool { page.subjectControl?.inputDisable ?? false }
    var nextOffset: String? { CommentRootPaginationPolicy.cursor(after: page).next.trimmedNil }
    var items: [MacCommentPreview] { items(isInitialPage: true) }
    func items(isInitialPage: Bool) -> [MacCommentPreview] {
        var seen = Set<Int>()
        return policy.filter(CommentRootPaginationPolicy.mainRows(page, isInitialPage: isInitialPage))
            .filter { seen.insert($0.id).inserted }.map(MacCommentPreview.init)
    }
    func withPolicy(_ policy: BiliCommentFilterPolicy) -> Self { Self(page, policy: policy) }
    func hasMoreReplies(requestedPage: Int, mergedCount: Int, addedCount: Int) -> Bool {
        guard addedCount > 0 else { return false }
        if let total = page.root?.replyCount, total >= 0, mergedCount >= total { return false }
        return CommentThreadPaginationPolicy.hasMoreNumberedReplies(page: page, requestedPage: requestedPage)
    }
}
private nonisolated struct MacRelatedPage:Decodable,Sendable{
    let items:[VideoItem]
    init(_ items:[VideoItem]){self.items=items}
    init(from decoder:Decoder)throws{
        let rows=try decoder.singleValueContainer().decode([MacContentRow<VideoItem>].self)
        items=rows.compactMap(\.value)
        if !rows.isEmpty && items.isEmpty{throw CatalogError.rejected}
    }
}
nonisolated enum CatalogError: LocalizedError {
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
nonisolated struct MacHistoryEntry:Codable,Hashable,Identifiable{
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
nonisolated final class MacAPIRedirectFence:NSObject,URLSessionTaskDelegate,@unchecked Sendable {
    func urlSession(_ session:URLSession,task:URLSessionTask,willPerformHTTPRedirection response:HTTPURLResponse,newRequest request:URLRequest,completionHandler:@escaping @Sendable (URLRequest?)->Void){
        completionHandler(nil)
    }
}
/// Existing startup receipt provenance; full fallback can return retained
/// data, so do not claim which individual endpoint won that transaction.
nonisolated enum MacStartupResponseOrigin: String, Sendable {
    case wbi, webpage, fallbackTransactionUnknown, pgc, unknown
    init(route: StartupPlayURLRoute?) {
        switch route { case .wbi: self = .wbi; case .webpage: self = .webpage; case nil: self = .unknown }
    }
}
/// Attribution scope for the observed WBI network window. Only `"winningAttempt"`
/// guarantees the recorded window came from the exact winning `.wbi` attempt.
nonisolated enum MacStartupWBIWindowScope: String, Equatable, Sendable {
    case winningAttempt
    case lastAttempt
    case nonWinningAttempt
    case unknown
}
/// Desktop route handoff: ownership, signed URLs and representation come from actual shared
/// Cilicili planner + audio recovery. No URL rewriting or fresh host invention by desktop transport.
nonisolated struct MacDeclaredPlaybackPlan:Sendable {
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
    var networkSelection:SharedDeclaredPlaybackNetworkSelection = .automatic
    var streamSource:PlaybackStreamSourcePreference = .defaultValue
    var targetDASHCandidateCount:Int? = nil
    var targetProgressiveCandidateCount:Int? = nil
    // Only the exact observed cold authenticated foreground response can
    // populate this tap-bound optimization capability. Never stored in cache.
    var confirmedColdAudioCapability:MacReadyAudioHandoffPolicy.ColdCapability? = nil
    // A fresh confirmed owner of the actual unopened READY package, never
    // cold HTTP evidence. Only its first physical preparation may bind it.
    var confirmedReadyStartupProof:DesktopCatalog.ReferenceReadyStartupProof? = nil
    // Diagnostic of the ranking actually used, not part of request/cache key.
    var effectiveRegionalRoutePreference:PlaybackCDNRegionalPreference?=nil
    func retaining(_ source:MacRenditionManifest) -> Self { var copy=self;copy.manualManifest=source;return copy }
    static func resolve(data:PlayURLData,scope:PlaybackCDNRouteHealthScope,credentialVersion:Int,accountMID:Int?,
        codec:VideoCodecPreference,preferredQuality:Int=SharedPlaybackQualityPreference.defaultPreferred,
        requiresHardwareDecode:Bool=PlaybackHardwareDecodePolicy.defaultValue,
        prefersBackupAudioURL:Bool=PlaybackAudioURLPolicy.defaultValue,shouldPreferEfficientVideo:Bool=false,
        isCellularNetwork:Bool=CellularBiliTrafficCompatibility.currentState.isCellularNetwork,
        exactRendition: MacRenditionKey? = nil, networkSelection:SharedDeclaredPlaybackNetworkSelection = .automatic, streamSource:PlaybackStreamSourcePreference = .defaultValue, probeEvidence:SharedPlaybackCDNLiveProbeOwner.Evidence = .empty, health:((String,PlaybackCDNRouteHealthScope)->PlaybackCDNRouteHealthSummary)?=nil,
        preferredAudioVideoHost:String?=nil) -> Self? {
        // Same variant/quality/codec/HFR policy as mobile; only native admission differs.
        // Do not treat one fragment of a multipart durl as the entire video.
        let rankedRegion=networkSelection.isAutomatic ? SharedPlaybackVariantSelection.effectiveRegionalPreference(
            in:data,configured:networkSelection.regionalPreference,scope:scope):.automatic
        var variants=SharedPlaybackVariantSelection.variants(from:data,usesDeclaredAutomaticMPV:networkSelection.isAutomatic,
            cdnPreference:networkSelection.preference,codecPreference:codec,requiresHardwareDecode:requiresHardwareDecode,
            prefersBackupAudioURL:prefersBackupAudioURL,hint:probeEvidence.hint,scope:scope,avoidedAudioHosts:probeEvidence.failedHosts,health:health,isCellularNetwork:isCellularNetwork,
            declaredNetwork:networkSelection,effectiveRegionalPreferenceOverride:rankedRegion)
            .filter(\.isPlayable)
        // Count the candidates already built by selection; no repeat planner or probe.
        let targetDASHCount=variants.filter{$0.quality==preferredQuality && $0.videoStream != nil}.count
        let targetProgressiveCount=variants.filter{$0.quality==preferredQuality && $0.isProgressiveFastStart}.count
        if let key=exactRendition { variants=variants.filter { MacRenditionKey($0) == key } }
        while let v = exactRendition != nil ? variants.first
            : SharedPlaybackVariantSelection.preferredDefaultVariant(in:variants,requestedQuality:preferredQuality,
                shouldPreferEfficientVideo:shouldPreferEfficientVideo) {
            // A renderer-rejected candidate is skipped, never replaced by a higher quality than requested.
            variants.removeAll{$0.id==v.id}
            guard let selected=v.videoURL,BiliDeclaredMediaPolicy.acceptsRelay(selected),networkSelection.permitsDeclaredMediaURL(selected) else{continue}
            if let stream=v.videoStream {
                let declared=Set([URL(string:stream.baseURL)].compactMap{$0}+stream.backupPlayURLs)
                guard networkSelection.isAutomatic || declared.contains(selected) else{continue}
                let video:[URL]
                if networkSelection.isAutomatic {
                    let route=MPVDeclaredAutoRoutePlan.resolve(primary:URL(string:stream.baseURL),backups:stream.backupPlayURLs,
                        requestedPreference:.automatic,hint:probeEvidence.hint,scope:scope,liveFailedHosts:probeEvidence.failedHosts,healthSummary:health,isCellularNetwork:isCellularNetwork,excludeBiliMCDN:networkSelection.excludeBiliMCDN,regionalPreference:rankedRegion,allowSameOriginEstgMirrorAcceleration:networkSelection.allowSameOriginEstgMirrorAcceleration)
                    video=([selected]+route.orderedURLs).removingDuplicates().filter{BiliDeclaredMediaPolicy.acceptsRelay($0) && networkSelection.permitsDeclaredMediaURL($0)}
                } else { video=[selected] }
                guard let audio=v.audioURL,let audioStream=v.audioStream,networkSelection.permitsDeclaredMediaURL(audio) else{continue}
                let plan=MPVDeclaredAudioCandidatePlanner.plan(selectedStream:audioStream,selectedURL:audio,advertised:data.dash?.audio ?? [],isAutomaticSelection:networkSelection.isAutomatic,scope:scope,
                    knownFailedHosts:MPVExternalAudioHostAvoidance.shared.confirmedTransportFailedHosts(scope:scope).union(probeEvidence.failedHosts),softDemotedHosts:MPVExternalAudioHostAvoidance.shared.softAvoidedHosts(scope:scope),preferredHealthyVideoHost:preferredAudioVideoHost ?? selected.host,prefersBackupAudioURL:prefersBackupAudioURL,hint:probeEvidence.hint,healthSummary:health,isCellularNetwork:isCellularNetwork,excludeBiliMCDN:networkSelection.excludeBiliMCDN,regionalPreference:rankedRegion,allowSameOriginEstgMirrorAcceleration:networkSelection.allowSameOriginEstgMirrorAcceleration)
                guard !video.isEmpty,plan.hasDeclaredCandidates else{continue}
                let prefix=MPVAudioStartupPrecheck.initializationProbeLimit(selectedStream:audioStream,advertised:data.dash?.audio ?? [],runnableURLs:plan.runnableURLs)
                return .init(scope:scope,credentialVersion:credentialVersion,accountMID:accountMID,videoCandidates:Array(video.prefix(3)),audioCandidates:plan.runnableURLs,knownFailedAudioCandidates:plan.knownFailedURLs,audioProbePrefixBytes:prefix,requiresHardwareDecode:requiresHardwareDecode,variant:v,
                    redirectTrapContext:exactRendition == nil && networkSelection.isAutomatic ? MacRedirectTrapContext(data:data,codec:codec,isCellularNetwork:isCellularNetwork,probeEvidence:probeEvidence) : nil,audioCompatibilityFallbackStreamIDs:plan.compatibilityFallbackStreamIDs,networkSelection:networkSelection,streamSource:streamSource,targetDASHCandidateCount:targetDASHCount,targetProgressiveCandidateCount:targetProgressiveCount,effectiveRegionalRoutePreference:rankedRegion)
            } else if data.durl?.count==1,let d=data.durl?.first {
                let video=BiliDeclaredMediaPolicy.candidates(primary:URL(string:d.url),backups:(d.backupURL ?? []).compactMap(URL.init(string:)))
                guard video.contains(selected) else{continue}
                return .init(scope:scope,credentialVersion:credentialVersion,accountMID:accountMID,
                    videoCandidates:networkSelection.isAutomatic ? Array(([selected]+video).removingDuplicates().filter{BiliDeclaredMediaPolicy.acceptsRelay($0) && networkSelection.permitsDeclaredMediaURL($0)}.prefix(3)):[selected],audioCandidates:[],knownFailedAudioCandidates:[],audioProbePrefixBytes:1,requiresHardwareDecode:requiresHardwareDecode,variant:v,networkSelection:networkSelection,streamSource:streamSource,targetDASHCandidateCount:targetDASHCount,targetProgressiveCandidateCount:targetProgressiveCount,effectiveRegionalRoutePreference:rankedRegion)
            }
        }
        return nil
    }
}
/// Held in memory by the single native recovery owner, not a cache or a
/// second player. Exact signed URLs never enter diagnostics.
nonisolated struct MacEarlyAudioFreshResult: Sendable, CustomStringConvertible {
    fileprivate let key: DesktopCatalog.StartupWarmKey
    fileprivate let originalVariant: PlayVariant
    fileprivate let manifest: MacRenditionManifest
    var description: String { "MacEarlyAudioFreshResult(redacted)" }
    var exactAudioURLs: Set<URL> {
        guard let old = originalVariant.audioStream else { return [] }
        return Set((manifest.data.dash?.audio ?? []).filter {
            MPVAudioCompatibilityPolicy.sameSpec($0, old)
        }.flatMap { BiliDeclaredMediaPolicy.candidates(primary: URL(string:$0.baseURL), backups:$0.backupPlayURLs) }
            .filter(DASHAudioRecovery.accepts))
    }
    fileprivate func matches(key: DesktopCatalog.StartupWarmKey, original:MacDeclaredPlaybackPlan,
        bvid:String,cid:Int,now:Date=Date()) -> Bool {
        self.key==key && originalVariant==original.variant && manifest.bvid==bvid && manifest.cid==cid
            && PlayURLMediaExpiration.isReusable(expirationDate:manifest.expiresAt,now:now)
    }
    static func sameVideoSpec(_ a:DASHStream,_ b:DASHStream)->Bool {
        a.id != nil && a.id==b.id && a.videoCodecFamily==b.videoCodecFamily
            && a.codecs?.lowercased()==b.codecs?.lowercased() && a.codecid==b.codecid
            && a.width==b.width && a.height==b.height && a.frameRate==b.frameRate
            && a.bandwidth==b.bandwidth && a.mimeType?.lowercased()==b.mimeType?.lowercased()
    }
}

/// Per-purpose immutable credential owner; WBI keys and URLSession tasks are isolated.
/// Risk cooldown remains catalog-wide, like the mobile API client, so a different purpose cannot bypass it.
nonisolated final class DesktopCredentialEpoch: @unchecked Sendable {
    let scope:BiliRequestAccountScope
    @MainActor var signingKeys:WBIKeys?
    @MainActor var keysDate:Date?
    @MainActor var lastRiskRefreshAt:Date?
    @MainActor var lastRiskRefreshEpoch:UInt64=0
    private let taskLock=OSAllocatedUnfairLock(initialState:(retired:false,tasks:[UUID:URLSessionDataTask]()))
    nonisolated init(_ scope:BiliRequestAccountScope){self.scope=scope}
    nonisolated var isRetired:Bool{taskLock.withLock{$0.retired}}
    nonisolated func add(_ task:URLSessionDataTask,id:UUID){
        let retired=taskLock.withLock{state -> Bool in
            guard !state.retired else{return true}
            state.tasks[id]=task;return false
        }
        if retired{task.cancel()}
    }
    nonisolated func addIfLive(_ task:URLSessionDataTask,id:UUID)->Bool{
        taskLock.withLock{state in
            guard !state.retired else{return false}
            state.tasks[id]=task;return true
        }
    }
    nonisolated func remove(_ id:UUID){_=taskLock.withLock{$0.tasks.removeValue(forKey:id)}}
    nonisolated func cancelAll(){
        let pending=taskLock.withLock{state -> [URLSessionDataTask] in
            state.retired=true
            let values=Array(state.tasks.values)
            state.tasks.removeAll()
            return values
        }
        for task in pending{task.cancel()}
    }
}
private nonisolated final class DesktopRequestCancellation: @unchecked Sendable{
    private let lock=NSLock()
    private var task:URLSessionDataTask?
    private var cancelled=false
    func start(_ work:URLSessionDataTask){
        lock.lock();task=work
        if cancelled{work.cancel()}else{work.resume()};lock.unlock()
    }
    func cancel(){lock.lock();cancelled=true;task?.cancel();lock.unlock()}
}
/// The reference catalog's account/preferences are owned by the caller's
/// actual app account store. Desktop keeps its original standard defaults;
/// iOS passes its already existing LibraryStore/SessionStore and risk owner.
/// Exact confirmed reference route lifetime. Thread-safe for the existing
/// relay/native queue's cancellation fence; it cannot prove a credential or
/// authorize a URL by itself.
nonisolated final class SharedReferenceOwnerAuthority:@unchecked Sendable {
    let id:UUID
    private let lock=NSLock()
    private var live=true
    init(id:UUID){self.id=id}
    var isLive:Bool{lock.withLock{live}}
    /// Linearize a tiny, non-suspending ownership transition against the
    /// actual logical route retirement; the closure must not re-enter this
    /// authority, access UI, validate credentials, or execute native work.
    func withLive<T>(_ operation:()->T)->T? {lock.withLock{live ? operation():nil}}
    func retire(){lock.withLock{live=false}}
}
nonisolated struct SharedReferenceCatalogAuthority:@unchecked Sendable {
    struct AccountPolicy:Equatable,Sendable {
        let multiAccountEnabled:Bool
        let guestModeEnabled:Bool
        let privacyGeneration:Int
        var incognitoModeEnabled:Bool=false
    }
    let defaults:UserDefaults
    let accountPolicy:@Sendable ()->AccountPolicy
    static let desktop=Self(defaults:.standard,accountPolicy:{
        .init(multiAccountEnabled:true,guestModeEnabled:false,privacyGeneration:0)
    })
}

/// A non-consuming witness that the real common Catalog broker already owns
/// one reusable response. This authorizes no foreground demand, native
/// submission, media recovery or second PlayURL request. Store in memory
/// under the speculative presentation owner only.
nonisolated struct SharedSpeculativePlaybackPlanReceipt:Sendable,CustomStringConvertible {
    let key:DesktopCatalog.StartupWarmKey
    let producerID:UUID
    let producerOrder:UInt64
    let movie:Movie
    let cid:Int
    let details:DesktopCatalog.Details
    let plan:MacDeclaredPlaybackPlan
    let completedDate:Date
    let expiresAt:Date
    let retentionClass:StartupReadyRetentionClass
    fileprivate let cacheReceipt:SharedPlaybackCacheReceipt<DesktopCatalog.StartupWarmKey>
    var description:String{"SharedSpeculativePlaybackPlanReceipt(redacted)"}

    func matchesExactSpeculativeReceipt(_ other:SharedSpeculativePlaybackPlanReceipt)->Bool {
        key==other.key && producerID==other.producerID && producerOrder==other.producerOrder
            && cacheReceipt==other.cacheReceipt && movie.bvid==other.movie.bvid && cid==other.cid
            && details.bvid==other.details.bvid && details.cid==other.details.cid && details.aid==other.details.aid
            && completedDate==other.completedDate && expiresAt==other.expiresAt && retentionClass==other.retentionClass
            && MacEarlyAudioRefreshOwnership.matchesPlanIdentity(plan,other.plan,compatibility:plan.usesAudioCompatibilityFallback)
    }

    /// The actual foreground claim may have consumed the unopened READY
    /// package. Match the original producer and order, not a new same-key
    /// response, and never synthesize a cold startup capability.
    fileprivate func matchesForeground(plan candidate:MacDeclaredPlaybackPlan,trace:DesktopCatalog.ReferenceTrace,
        key currentKey:DesktopCatalog.StartupWarmKey,ownerID:UUID,now:Date=Date())->Bool {
        guard currentKey==key,trace.ownerID==ownerID,trace.producerOwnerID==producerID,
              trace.producerOrder==producerOrder,trace.cacheDisposition=="ready" || trace.cacheDisposition=="joined",
              trace.coldStartupProof==nil,trace.cid==cid,
              trace.requestedQuality==(key.preferredQuality ?? SharedPlaybackQualityPreference.defaultPreferred),
              trace.selectedQuality==candidate.variant.quality,
              trace.networkEpoch==key.scope.network.networkGeneration,
              candidate.confirmedColdAudioCapability==nil,
              candidate.manualManifest?.bvid==movie.bvid,candidate.manualManifest?.cid==cid,
              candidate.manualManifest?.expiresAt==expiresAt,
              now.timeIntervalSince(completedDate)>=0,now.timeIntervalSince(completedDate)<=StartupSpeculationPolicy.readyTTL,
              PlayURLMediaExpiration.isReusable(expirationDate:expiresAt,now:now) else{return false}
        return MacEarlyAudioRefreshOwnership.matchesPlanIdentity(plan,candidate,
            compatibility:plan.usesAudioCompatibilityFallback)
    }
}

@MainActor final class DesktopCatalog {
    #if os(macOS)
    static let shared=DesktopCatalog()
    #endif
    let account:SessionStore
    private let referenceAuthority:SharedReferenceCatalogAuthority
    private let ownsRiskEpoch:Bool
    private let session:URLSession
    private let credentialEpochs=BiliRequestEpochTable<DesktopCredentialEpoch>()
    private lazy var webpageStreamingSession:BiliWebPagePlayInfoStreamingSession={
        let config=SharedPlaybackTransport.makeEphemeralConfig(maxConnections:2,
            serviceType:.responsiveData,requestTimeout:8,resourceTimeout:20)
        config.httpShouldSetCookies=false;config.httpCookieStorage=nil
        return BiliWebPagePlayInfoStreamingSession(configuration:config,strictPageResponse:true,
            maxReceivedBytes:4*1024*1024,allowsRedirects:false)
    }()
    private let risk:BiliAPIRiskControl
    private var riskAccountConfigurationVersion:Int?
    private var riskEpochSyncTask:Task<UInt64,Never>?
    private let relatedBroker=SharedRelatedVideoBroker<VideoItem>(identity:{$0.bvid})
    private var accountObserver:AnyCancellable?
    private let apiBase=URL(string:"https://api.bilibili.com")!
    private let appRecommendBase=URL(string:"https://app.bilibili.com")!
    private let recommendationDefaults:UserDefaults
    private let historyDefaults: UserDefaults
    private var observedHistoryIncognito: Bool
    private var observedHistoryAccountPolicy:SharedReferenceCatalogAuthority.AccountPolicy
    private var historyPrivacyGeneration = 0
    let referenceHistoryFinalization=SharedReferenceHistoryFinalizationLease()
    private var historyReadLease=StartupPlayURLRequestLease()
    private var cloudHistoryBroker=SharedCloudHistoryReadBroker()
    private let passportBase=URL(string:"https://passport.bilibili.com")!
    nonisolated struct Details: Decodable, Sendable {
        let cid: Int
        let bvid: String?
        let desc: String?
        let pages: [VideoPage]?
        let dimension: VideoDimension?
        let aid: Int?
        let ugcSeason: UgcSeason?
        let pgcEpisodes: [VideoItem]
        let title: String?
        let owner: VideoOwner?
        let stat: VideoStat?
        let pubdate: Int?

        enum CodingKeys: String, CodingKey {
            case bvid, cid, desc, pages, dimension, aid, ugcSeason = "ugc_season", title, owner, stat, pubdate, ctime
        }

        init(cid: Int, desc: String?, pages: [VideoPage]?, dimension: VideoDimension?, aid: Int?,
             ugcSeason: UgcSeason? = nil, title: String? = nil, owner: VideoOwner? = nil, stat: VideoStat? = nil, bvid: String? = nil, pgcEpisodes: [VideoItem] = [], pubdate: Int? = nil) {
            self.cid = cid; self.bvid = bvid; self.desc = desc; self.pages = pages; self.dimension = dimension; self.aid = aid
            self.ugcSeason = ugcSeason; self.title = title; self.owner = owner; self.stat = stat; self.pgcEpisodes = pgcEpisodes
            self.pubdate = pubdate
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
            pgcEpisodes = []
            title = c.lossyStr(.title)
            owner = c.soft(.owner)
            stat = c.soft(.stat)
            pubdate = CatalogMetadata.publication(c.lossyInt(.pubdate)) ?? CatalogMetadata.publication(c.lossyInt(.ctime))
        }
    }
    // One speculative ordinary startup package. Never retains a player, URL
    // rewrite, or second transport. The actual open resolves routes from raw PlayURL.
    nonisolated struct StartupWarmScope: Hashable, Sendable {
        let accountVersion: Int
        let accountMID: Int?
        let loggedIn, purposeEnabled: Bool
        let network: PlaybackCDNRouteHealthScope
        let codec: VideoCodecPreference
        let backupAudio, requiresHardwareDecode, isCellularNetwork: Bool
        let networkSelection:SharedDeclaredPlaybackNetworkSelection
        let streamSource:PlaybackStreamSourcePreference
        let fallbackDeadlineEnabled:Bool
        var privacyGeneration:Int=0
    }
    typealias StartupWarmKey = PlaybackRequestIdentity<StartupWarmScope>
    /// Network epoch/class are intentionally absent. Every account, privacy,
    /// stream, codec and persisted route policy (both network lanes) remains
    /// exact across a real offline→online terminal reconnect.
    nonisolated struct ReferenceReconnectIdentity:Equatable,Sendable {
        let auth:BiliAccountCredentialSnapshot
        let privacyGeneration:Int
        let incognitoModeEnabled:Bool
        let codec:VideoCodecPreference
        let backupAudio:Bool,requiresHardwareDecode:Bool,fallbackDeadlineEnabled:Bool
        let wifiSelection:SharedDeclaredPlaybackNetworkSelection,cellularSelection:SharedDeclaredPlaybackNetworkSelection
        let streamSource:PlaybackStreamSourcePreference
        let preferredQuality:Int?,cellularQuality:Int?
    }
    func referenceReconnectIdentity()->ReferenceReconnectIdentity {
        let auth=snapshot(),scope=referenceStartupScopeIdentity().scope,defaults=referenceAuthority.defaults
        return .init(auth:auth,privacyGeneration:scope.privacyGeneration,incognitoModeEnabled:referenceAuthority.accountPolicy().incognitoModeEnabled,codec:scope.codec,
            backupAudio:scope.backupAudio,requiresHardwareDecode:scope.requiresHardwareDecode,fallbackDeadlineEnabled:scope.fallbackDeadlineEnabled,
            wifiSelection:.current(defaults:defaults,isCellularNetwork:false),cellularSelection:.current(defaults:defaults,isCellularNetwork:true),
            streamSource:scope.streamSource,preferredQuality:SharedPlaybackQualityPreference.read(SharedPlaybackQualityPreference.preferredKey,
                default:SharedPlaybackQualityPreference.defaultPreferred,in:defaults),cellularQuality:SharedPlaybackQualityPreference.read(
                    SharedPlaybackQualityPreference.cellularKey,default:SharedPlaybackQualityPreference.defaultCellular,in:defaults))
    }
    func permitsReconnect(_ plan:MacDeclaredPlaybackPlan,identity:ReferenceReconnectIdentity)->Bool {
        referenceReconnectIdentity()==identity && plan.credentialVersion==identity.auth.version && plan.accountMID==identity.auth.accountMID
            && plan.requiresHardwareDecode==identity.requiresHardwareDecode && plan.streamSource==identity.streamSource
            && (plan.networkSelection==identity.wifiSelection || plan.networkSelection==identity.cellularSelection)
    }
    nonisolated final class PreloadedSearchWBI: @unchecked Sendable {
        typealias OffMainWBIHTTPOutcome = (result:Result<PlayURLData,Error>,requestStartedAt:UInt64,networkWindow:(start:Double,end:Double)?)
        typealias OffMainWBIFlight = SharedPlaybackTransportFlight<OffMainWBIHTTPOutcome,Never>
        typealias PreflightResult = (suppression:StartupWBISuppressionStatus?,hint:StartupWBIRouteHint?,decision:StartupPlayURLSchedulingDecision,
            inFlight:(startedAt:CFTimeInterval,task:OffMainWBIFlight)?)
        let cid:Int
        let queryQuality:Int
        let keys:WBIKeys
        let key:StartupWarmKey
        let rawOwnerID:UUID?
        private let state=OSAllocatedUnfairLock(initialState:(cancelled:false,
            preflight:Optional<Task<PreflightResult,Never>>.none,
            httpCancel:Optional<@Sendable () -> Void>.none))
        init(cid:Int,queryQuality:Int,keys:WBIKeys,key:StartupWarmKey,rawOwnerID:UUID?=nil) {
            self.cid=cid;self.queryQuality=queryQuality;self.keys=keys;self.key=key;self.rawOwnerID=rawOwnerID
        }
        nonisolated static func makeCompleted(
            cid:Int,
            queryQuality:Int,
            keys:WBIKeys,
            key:StartupWarmKey,
            startedAt:CFTimeInterval,
            outcome:OffMainWBIHTTPOutcome,
            suppression:StartupWBISuppressionStatus?,
            hint:StartupWBIRouteHint?,
            decision:StartupPlayURLSchedulingDecision
        )->PreloadedSearchWBI {
            let handle=PreloadedSearchWBI(cid:cid,queryQuality:queryQuality,keys:keys,key:key)
            let flight=OffMainWBIFlight(task:Task{outcome})
            handle.attachHTTP(flight)
            handle.attachPreflight(Task{
                (suppression:suppression,hint:hint,decision:decision,inFlight:(startedAt:startedAt,task:flight))
            })
            return handle
        }
        func attachPreflight(_ task:Task<PreflightResult,Never>) {
            let shouldCancel=state.withLock{s -> Bool in
                if s.cancelled{return true}
                s.preflight=task;return false
            }
            if shouldCancel{task.cancel()}
        }
        func attachHTTP(_ flight:OffMainWBIFlight) {
            if let rawOwnerID,flight.id != rawOwnerID { flight.retire();cancel();return }
            let shouldCancel=state.withLock{s -> Bool in
                if s.cancelled{return true}
                s.httpCancel={flight.retire()};return false
            }
            if shouldCancel{flight.retire()}
        }
        func attachHTTP(_ task:Task<(result:Result<PlayURLData,Error>,requestStartedAt:UInt64),Never>) {
            let flight=SharedPlaybackTransportFlight(id:rawOwnerID ?? UUID(),task:task)
            let shouldCancel=state.withLock{s -> Bool in
                if s.cancelled{return true}
                s.httpCancel={flight.retire()};return false
            }
            if shouldCancel{flight.retire()}
        }
        func awaitPreflight() async -> PreflightResult? {
            let task=state.withLock{s in s.cancelled ? nil : s.preflight}
            guard let task else{return nil}
            let value=await withTaskCancellationHandler {
                await task.value
            } onCancel: { self.cancel() }
            if state.withLock({$0.cancelled}) {
                value.inFlight?.task.retire()
                return nil
            }
            return value
        }
        func cancel() {
            let tasks=state.withLock{s -> (Task<PreflightResult,Never>?,(@Sendable () -> Void)?) in
                s.cancelled=true
                let p=s.preflight,h=s.httpCancel
                s.preflight=nil;s.httpCancel=nil
                return (p,h)
            }
            tasks.0?.cancel()
            tasks.1?()
        }
        deinit { cancel() }
    }
    /// One-shot authoritative /view handoff from the accepted search action.
    /// No PlayURL or global cache. The exact caller consumes it at most once.
    @MainActor final class ResolvedSearchDetailReceipt {
        private let key:StartupWarmKey
        private let account:BiliAccountCredentialSnapshot
        private let requestedCID:Int?
        private let expiresAt:Date
        private var details:Details?
        private var preflightReservation:SharedExplicitLinkRawReservation<StartupWarmKey,PreloadedSearchWBI>?
        private var completedOffMainWBI:PreloadedSearchWBI?
        private var viewNetworkWindow:(start:Double,end:Double)?
        init(details:Details,key:StartupWarmKey,account:BiliAccountCredentialSnapshot,
             requestedCID:Int?,expiresAt:Date,
             preflightReservation:SharedExplicitLinkRawReservation<StartupWarmKey,PreloadedSearchWBI>?=nil,
             completedOffMainWBI:PreloadedSearchWBI?=nil,
             viewNetworkWindow:(start:Double,end:Double)?=nil) {
            self.details=details;self.key=key;self.account=account
            self.requestedCID=requestedCID;self.expiresAt=expiresAt
            self.preflightReservation=preflightReservation
            self.completedOffMainWBI=completedOffMainWBI
            self.viewNetworkWindow=viewNetworkWindow
        }
        deinit { preflightReservation?.retire();completedOffMainWBI?.cancel() }
        func take(expectedKey:StartupWarmKey,account:BiliAccountCredentialSnapshot,selectedCID:Int?,
                  now:Date=Date())->Details? {
            let taken=takeWithPreloadedWBI(expectedKey:expectedKey,account:account,selectedCID:selectedCID,now:now)
            taken?.preloadedWBI?.cancel()
            return taken?.details
        }
        /// Transfers verified metadata and any already-completed post-`/view`
        /// off-main WBI from this same action, while still retiring any
        /// provisional pre-`/view` overlap reservation.
        func takeMetadataWithCompletedOffMainWBI(expectedKey:StartupWarmKey,account:BiliAccountCredentialSnapshot,selectedCID:Int?)
            ->(details:Details,preloadedWBI:PreloadedSearchWBI?,viewNetworkWindow:(start:Double,end:Double)?)? {
            preflightReservation?.retire();preflightReservation=nil
            return takeWithPreloadedWBI(expectedKey:expectedKey,account:account,selectedCID:selectedCID)
        }
        func takeWithPreloadedWBI(expectedKey:StartupWarmKey,account:BiliAccountCredentialSnapshot,
                  selectedCID:Int?,now:Date=Date())->(details:Details,preloadedWBI:PreloadedSearchWBI?,viewNetworkWindow:(start:Double,end:Double)?)? {
            // Invalid consumers cannot retain or replay this receipt.
            let reservation=preflightReservation
            let completedWBI=completedOffMainWBI
            let recordedViewWindow=viewNetworkWindow
            preflightReservation=nil
            completedOffMainWBI=nil
            defer{details=nil;viewNetworkWindow=nil}
            guard key==expectedKey,self.account==account,requestedCID==selectedCID,
                  now<expiresAt,let value=details,value.bvid==key.bvid,
                  selectedCID==nil || selectedCID==value.cid || value.pages?.contains(where:{$0.cid==selectedCID})==true
            else{
                reservation?.retire()
                completedWBI?.cancel()
                return nil
            }
            let expectedQueryQuality=SharedPiliPlusWBIStartupPolicy.primaryProbeQuality(
                requestedQuality:expectedKey.preferredQuality ?? SharedPlaybackQualityPreference.defaultPreferred)
            let actualCID=selectedCID ?? value.cid
            let adoptedWBI:PreloadedSearchWBI?
            if let completedWBI,
               completedWBI.cid==actualCID,completedWBI.key==expectedKey,
               completedWBI.queryQuality==expectedQueryQuality {
                reservation?.retire()
                adoptedWBI=completedWBI
            }else{
                completedWBI?.cancel()
                // Only the exact reserved owner can transfer its real handle;
                // /view is still usable if no raw flight survived verification.
                if let reservation,let selectedCID,let verifiedBVID=value.bvid,
                   let transfer=reservation.take(ownerID:reservation.ownerID,bvid:verifiedBVID,cid:selectedCID,currentScope:expectedKey) {
                    let handle=transfer.handle
                    if handle.cid==selectedCID,handle.key==expectedKey,handle.rawOwnerID==transfer.ownerID,
                       handle.queryQuality==expectedQueryQuality {
                        adoptedWBI=handle
                    }else{handle.cancel();adoptedWBI=nil}
                }else{reservation?.retire();adoptedWBI=nil}
            }
            return (value,adoptedWBI,recordedViewWindow)
        }
    }
    fileprivate nonisolated struct StartupRouteOwner:Sendable{
        let scope:StartupWarmScope
        let health=StartupWBIHealthStore()
        let hints=StartupWBIRouteHintStore()
        let performance=StartupPlayURLRoutePerformanceStore()
    }
    private var startupRouteOwner:StartupRouteOwner?
    private func routeOwner(for scope:StartupWarmScope)->StartupRouteOwner{
        if let owner=startupRouteOwner,owner.scope==scope{return owner}
        let owner=StartupRouteOwner(scope:scope);startupRouteOwner=owner;return owner
    }
    fileprivate nonisolated struct StartupData:Sendable {
        let details:Details
        let cid:Int
        let raw:PlayURLData
        let expiresAt:Date
        let detailWorkMs,playURLWorkMs,completedAt:Double
        let completedDate:Date
        let requestSource:StartupPlayURLRequestSource
        let responseOrigin:MacStartupResponseOrigin
        var networkClock:MacStartupNetworkClock = .init()
        var wbiWindowScope:MacStartupWBIWindowScope = .unknown
    }
    nonisolated struct StartupCacheCommit:Sendable {
        fileprivate let key:StartupWarmKey
        fileprivate let data:StartupData
        fileprivate let ownerID:UUID
        fileprivate let admissionOrder:UInt64
    }
    /// Detail belongs to one pending broker owner, not another global cache.
    /// A detached claim alone may consume the completed authoritative default
    /// part when its original PlayURL join expires.
    @MainActor final class PendingStartupDetail {
        private let key:StartupWarmKey
        private let owner:UUID
        private var completed:(Details,Double,Date)?
        private var consumed=false
        init(key:StartupWarmKey,owner:UUID){self.key=key;self.owner=owner}
        func record(_ details:Details,elapsed:Double,now:Date=Date()){
            guard !consumed,details.bvid==key.bvid,details.cid>0,elapsed.isFinite,elapsed>=0,completed==nil else{return}
            completed=(details,elapsed,now)
        }
        func take(expectedKey:StartupWarmKey,owner:UUID,selectedCID:Int?,now:Date=Date())->(Details,Double)? {
            guard self.key==expectedKey,self.owner==owner,selectedCID==nil,
                  let (details,elapsed,date)=completed,now.timeIntervalSince(date)>=0,
                  now.timeIntervalSince(date)<=StartupSpeculationPolicy.readyTTL else{return nil}
            consumed=true;completed=nil
            return (details,elapsed)
        }
    }
    private typealias StartupBroker = SharedStartupRequestBroker<StartupWarmKey, StartupData, StartupData, Error, PendingStartupDetail>
    private var startupBroker = StartupBroker()
    // One actual bounded native preview per Catalog, never a second virtual
    // playback owner. A promoted relay is detached and belongs to the player.
    private var progressiveStandbyRelay:SharedSpeculativeProgressiveRelayLease?
    private func retireProgressiveStandbyRelay(for bvid:String?=nil) {
        guard let lease=progressiveStandbyRelay,bvid==nil || bvid==lease.receipt.movie.bvid else{return}
        progressiveStandbyRelay=nil;lease.retire()
    }
    // A brief, consume-once metadata handoff from confirmed link lookup, not a
    // signed PlayURL cache. Never persists or crosses credentials/network scope.
    private struct PGCMetadataSeed {
        let video:VideoItem
        let episodes:[VideoItem]
        let auth:BiliAccountCredentialSnapshot
        let network:PlaybackCDNRouteHealthScope
        let expiresAt:Date
    }
    private var pgcMetadataSeed:PGCMetadataSeed?
    private var pressedStartupHold:(bvid:String,startedAt:Date)?
    private func trimReadyStartupPackages(now:Date=Date()){
        let auth=snapshot(), scope=currentStartupWarmScope(auth:auth)
        let quality=SharedPlaybackQualityPreference.storedTarget(in:referenceAuthority.defaults,networkClass:PlaybackEnvironment.current.networkClass)
        for key in startupBroker.allKeys where key.scope != scope || key.preferredQuality != quality {
            if startupBroker.pending(for:key) != nil {
                MacPreloadTelemetry.shared.recordCancelled(bvid:key.bvid)
                logStartupCandidate(key.bvid,event:"cancelled",reason:"scopeChanged")
            }
            if startupBroker.ready(for:key) != nil{logStartupCandidate(key.bvid,event:"evicted",reason:"scopeChanged")}
            startupBroker.remove(key)
        }
        let evictions=startupBroker.trimStartupReady(now:now,otherTTL:StartupSpeculationPolicy.readyTTL,absoluteCapacity:5)
        for eviction in evictions {
            logStartupCandidate(eviction.key.bvid,event:"evicted",reason:eviction.reason.rawValue,retentionClass:eviction.retentionClass)
        }
        if let lease=progressiveStandbyRelay,
           !lease.isAlive || (lease.needsReadyBrokerEntry && !isCurrentSpeculativeReceipt(lease.receipt,now:now)) {
            retireProgressiveStandbyRelay()
        }
    }
    private var liveCDNProbe = SharedPlaybackCDNLiveProbeOwner()
    private var liveCDNProbeTask:Task<Void,Never>?
    private var liveCDNProbeTaskID:UUID?
    private var liveCDNProbeSource:UUID?
    private var liveCDNProbeTaskContext:SharedPlaybackCDNLiveProbeOwner.Context?
    private var lastLiveCDNProbeAttempt:(context:SharedPlaybackCDNLiveProbeOwner.Context,at:Date)?

    private func currentLiveProbeContext()->SharedPlaybackCDNLiveProbeOwner.Context{
        let auth=snapshot(),network=SharedDeclaredPlaybackNetworkSelection.current(defaults:referenceAuthority.defaults)
        let accountScope="\(auth.version)|\(auth.accountMID.map(String.init) ?? "guest")|\(auth.isLoggedIn)|\(auth.isPurposeEnabled)"
        let settings=[network.mode,network.customHost ?? "-",network.protocolFamily,network.excludeBiliMCDN ? "excludeMCDN1":"excludeMCDN0",network.allowSameOriginEstgMirrorAcceleration ? "estgMirror1":"estgMirror0",PlaybackStreamSourcePreference.stored(in:referenceAuthority.defaults).rawValue,
            VideoCodecPreference.stored(in:referenceAuthority.defaults).rawValue,PlaybackHardwareDecodePolicy.stored(in:referenceAuthority.defaults) ? "hw1":"hw0",
            PlaybackAudioURLPolicy.stored(in:referenceAuthority.defaults) ? "backup1":"backup0"].joined(separator:"|")
        return .init(scope:.current(),accountScope:accountScope,settingsConfigToken:settings,usesAutomaticCDN:network.isAutomatic,
            excludeBiliMCDN:network.excludeBiliMCDN)
    }
    private var liveProbeFreshness:TimeInterval{
        let minutes=referenceAuthority.defaults.object(forKey:"cc.bili.playback.cdnProbeRefreshIntervalMinutes.v1") as? Int ?? 60
        return TimeInterval(min(max(minutes,15),1440)*60)
    }
    private func currentLiveProbeEvidence()->SharedPlaybackCDNLiveProbeOwner.Evidence{
        let context=currentLiveProbeContext(),freshness=liveProbeFreshness
        guard context.usesAutomaticCDN,!context.scope.isUnknown else{return .empty}
        return liveCDNProbe.evidence(context:context,now:Date(),freshnessInterval:freshness)
    }
    private func retireLiveCDNProbe(invalidateEvidence:Bool){
        liveCDNProbeTask?.cancel();liveCDNProbeTask=nil;liveCDNProbeTaskID=nil
        liveCDNProbeSource=nil;liveCDNProbeTaskContext=nil
        if invalidateEvidence{liveCDNProbe.invalidate();lastLiveCDNProbeAttempt=nil}
    }
    func cancelLiveCDNProbe(source:UUID){
        guard liveCDNProbeSource==source else{return}
        let hadInFlight = liveCDNProbeTask != nil
        retireLiveCDNProbe(invalidateEvidence:false)
        // Canceling an unfinished background probe on quick navigation must not
        // lock out CDN speed probing for the next 15 minutes.
        if hadInFlight { lastLiveCDNProbeAttempt = nil }
    }
    func refreshLiveCDNProbeAfterPresentation(plan:MacDeclaredPlaybackPlan,source:UUID,bvid:String,cid:Int){
        guard liveCDNProbeTask==nil,isCurrentSelection(plan),plan.networkSelection.isAutomatic,
              let manifest=plan.manualManifest,manifest.bvid==bvid,manifest.cid==cid,
              PlayURLMediaExpiration.isReusable(expirationDate:manifest.expiresAt),
              NetworkPathSnapshot.shared.networkUnavailable != true,
              !PlaybackEnvironment.current.shouldPreferConservativePlayback else{return}
        let context=currentLiveProbeContext(), now=Date(), freshness=liveProbeFreshness
        guard !context.scope.isUnknown,context.scope==plan.scope else{return}
        // Avoid repeated partial/failed background runs during rapid feed navigation.
        if let last=lastLiveCDNProbeAttempt,last.context==context,now.timeIntervalSince(last.at)<15*60{return}
        let declared=manifest.data.playbackMediaURLStrings
        let urls=SharedCDNPlaybackProbeCandidates.urls(for:plan.variant,excludeBiliMCDN:context.excludeBiliMCDN).filter{
            declared.contains($0.absoluteString) && BiliDeclaredMediaPolicy.acceptsRelay($0)
        }
        let declaredAudioURLs = plan.audioCandidates.filter {
            declared.contains($0.absoluteString) && BiliDeclaredMediaPolicy.acceptsRelay($0)
        }
        guard !urls.isEmpty || !declaredAudioURLs.isEmpty else{return}
        let unobservedDeclaredURLs = Self.unobservedUniqueHostDeclaredURLs(
            from: urls, audioURLs: declaredAudioURLs, scope: context.scope, now: now)
        let verified=liveCDNProbe.verifiedHint(context:context,now:now,freshnessInterval:freshness) != nil
        let degraded=verified && liveCDNProbe.automaticHint(context:context,now:now,freshnessInterval:freshness).preference==nil
        let due=liveCDNProbe.snapshot?.isExpired(now:now,freshnessInterval:freshness) ?? true
        let runsSnapshotProbe = SharedPlaybackRefreshPolicy.canProbeAfterFirstFrame(usesAutomaticCDN:true,hasPlaybackURLs:true,
            hasVerifiedHint:verified,isHintDegraded:degraded,isRefreshDue:due)
        guard runsSnapshotProbe || !unobservedDeclaredURLs.isEmpty else{return}
        let token=liveCDNProbe.begin(context),id=UUID()
        if runsSnapshotProbe { lastLiveCDNProbeAttempt=(context,now) }
        liveCDNProbeTaskID=id;liveCDNProbeSource=source;liveCDNProbeTaskContext=context
        let family=PlaybackNetworkAddressFamilyPreference(rawValue:context.scope.protocolFamily) ?? .automatic
        let preferences=Set(PlaybackCDNPreference.allCases.filter(SharedDeclaredPlaybackNetworkSelection.supportsMacSelection))
        let expiresAt=manifest.expiresAt
        liveCDNProbeTask=Task(priority:.utility){[weak self] in
            guard let self else{return}
            defer{
                if self.liveCDNProbeTaskID==id {
                    self.liveCDNProbeTask=nil;self.liveCDNProbeTaskID=nil;self.liveCDNProbeSource=nil;self.liveCDNProbeTaskContext=nil
                }
            }
            let authorized:@MainActor @Sendable ()->Bool = {[weak self] in
                guard let self,self.liveCDNProbeTaskID==id,self.liveCDNProbeSource==source,
                      self.currentLiveProbeContext()==context,
                      PlayURLMediaExpiration.isReusable(expirationDate:expiresAt) else{return false}
                return self.liveCDNProbe.isCurrent(token,context:context)
            }
            guard !Task.isCancelled,authorized() else{return}
            let sessionLease=SharedProbeURLSessionLease(
                session:SharedPlaybackTransport.makePlaybackCDNProbeSession(speedTest:true))
            defer{sessionLease.invalidate()}
            if runsSnapshotProbe {
                let result=await PlaybackCDNProbeService.$isAuthorized.withValue(authorized){
                    await PlaybackCDNProbeService.$allowedPreferences.withValue(preferences){
                        await PlaybackCDNProbeService.$prefixReader.withValue({request,count,bare in
                            try Task.checkCancellation()
                            return try await sessionLease.read(request,limit:count,smallBareHostLimit:bare)
                        }){
                            await PlaybackCDNProbeService.recommendedSnapshot(addressFamilyPreference:family,
                                playbackURLs:urls,networkServiceType:.background)
                        }
                    }
                }
                if !Task.isCancelled,authorized(),
                   let committed=self.liveCDNProbe.commit(result,token:token,context:context) {
                    MacPlaybackDiagLogger.write(["event":"liveCDNProbe","bvid":bvid,"resultCount":result.results.count,
                        "verifiedHint":self.liveCDNProbe.activeHint != nil,
                        "recommendation":self.liveCDNProbe.activeHint?.preference.rawValue ?? "-",
                        "displayCandidate":committed.snapshot?.recommendedPreference?.rawValue ?? "-"])
                }
            }
            // Lightweight declared-only 1-byte Range probe for all eligible declared hosts
            // (including audio-only estgoss/estgcos/mirrorbdb/cn-* outside the 20-item static enum)
            // that still have 0 current-generation samples in PlaybackCDNRouteHealthStore.
            let remainingUnobserved = Self.unobservedUniqueHostDeclaredURLs(
                from: urls, audioURLs: declaredAudioURLs, scope: context.scope, now: Date())
            if !remainingUnobserved.isEmpty, !Task.isCancelled, authorized() {
                let probedCount = await Self.probeUnobservedDeclaredHostsToRouteHealth(
                    urls: remainingUnobserved, scope: context.scope, sessionLease: sessionLease, authorized: authorized)
                if probedCount > 0 {
                    MacPlaybackDiagLogger.write(["event":"liveCDNDeclaredRangeProbe","bvid":bvid,"probedCount":probedCount])
                }
            }
        }
    }

    static func unobservedUniqueHostDeclaredURLs(
        from urls: [URL],
        audioURLs: [URL] = [],
        scope: PlaybackCDNRouteHealthScope,
        now: Date,
        limit: Int = 6,
        healthSummary: ((String, PlaybackCDNRouteHealthScope) -> PlaybackCDNRouteHealthSummary)? = nil
    ) -> [URL] {
        guard limit > 0 else { return [] }
        var seenHosts = Set<String>()
        func filterUnobserved(_ candidates: [URL]) -> [URL] {
            var unique: [URL] = []
            for url in candidates {
                guard let host = PlaybackCDNRouteEndpoint.hostOnly(url.host),
                      seenHosts.insert(host).inserted
                else { continue }
                let summary = healthSummary?(host, scope)
                    ?? PlaybackCDNRouteHealthStore.shared.summary(host: host, scope: scope, now: now)
                guard summary.trustedSamples == 0 else { continue }
                unique.append(url)
            }
            return unique
        }
        // Interleave unobserved declared video and audio hosts so audio-only commercial
        // hosts (e.g. estgoss / mirrorbdb) get measured within the bounded cap.
        let audioSet = Set(audioURLs.map(\.absoluteString))
        let primaryURLs = filterUnobserved(urls.filter { !audioSet.contains($0.absoluteString) })
        let secondaryAudioURLs = filterUnobserved(audioURLs + urls.filter { audioSet.contains($0.absoluteString) })
        var result: [URL] = []
        result.reserveCapacity(min(primaryURLs.count + secondaryAudioURLs.count, limit))
        var i = 0
        var j = 0
        while result.count < limit && (i < primaryURLs.count || j < secondaryAudioURLs.count) {
            if i < primaryURLs.count {
                result.append(primaryURLs[i])
                i += 1
            }
            if result.count < limit && j < secondaryAudioURLs.count {
                result.append(secondaryAudioURLs[j])
                j += 1
            }
        }
        return result
    }

    private nonisolated static func probeUnobservedDeclaredHostsToRouteHealth(
        urls: [URL],
        scope: PlaybackCDNRouteHealthScope,
        sessionLease: SharedProbeURLSessionLease,
        authorized: @escaping @MainActor @Sendable () -> Bool
    ) async -> Int {
        guard !urls.isEmpty, !scope.isUnknown else { return 0 }
        let maxConcurrency = 2
        var recordedCount = 0
        await withTaskGroup(of: (URL, Int)?.self) { group in
            var nextIndex = 0
            func enqueueNext() {
                guard !Task.isCancelled, nextIndex < urls.count else { return }
                let targetURL = urls[nextIndex]
                nextIndex += 1
                group.addTask {
                    guard !Task.isCancelled, await authorized() else { return nil }
                    var request = URLRequest(url: targetURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
                    request.httpShouldHandleCookies = false
                    request.networkServiceType = .background
                    request.setValue("https://www.bilibili.com/", forHTTPHeaderField: "Referer")
                    request.setValue(BiliSharedPlayURLQuery.userAgent(for: .web), forHTTPHeaderField: "User-Agent")
                    request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
                    let startedAt = CACurrentMediaTime()
                    do {
                        try Task.checkCancellation()
                        let (http, byteCount) = try await sessionLease.read(
                            request, limit: 1, smallBareHostLimit: 0)
                        guard http.statusCode == 206, byteCount == 1 else { return nil }
                        let rttMs = max(1, Int(((CACurrentMediaTime() - startedAt) * 1_000).rounded()))
                        return (targetURL, rttMs)
                    } catch {
                        return nil
                    }
                }
            }
            for _ in 0..<min(maxConcurrency, urls.count) { enqueueNext() }
            for await outcome in group {
                guard !Task.isCancelled else {
                    group.cancelAll()
                    break
                }
                enqueueNext()
                guard let (probedURL, rttMs) = outcome,
                      !Task.isCancelled,
                      scope.isCurrent(),
                      await authorized()
                else { continue }
                PlaybackCDNRouteHealthStore.shared.record(
                    url: probedURL,
                    scope: scope,
                    succeeded: true,
                    isStartup: true,
                    slowStartup: rttMs >= MPVStableVideoRangeRelayPolicy.slowStartupPreflightMilliseconds,
                    startupMilliseconds: rttMs)
                MPVSlowStartupHostAvoidance.shared.recordVerifiedStartup(
                    host: probedURL.host, startupMilliseconds: rttMs, scope: scope)
                recordedCount += 1
            }
        }
        return recordedCount
    }

    private var startupPressureUntil:Date?
    #if os(macOS)
    private var startupPressureMonitor:DispatchSourceMemoryPressure?
    #endif
    private nonisolated(unsafe) var networkObserver:NSObjectProtocol?

    deinit {
        if let networkObserver { NotificationCenter.default.removeObserver(networkObserver) }
    }

    init(account injectedAccount:SessionStore?=nil,configuration injectedConfiguration:URLSessionConfiguration?=nil,
        recommendationDefaults:UserDefaults = .standard, historyDefaults:UserDefaults = .standard,
        referenceAuthority:SharedReferenceCatalogAuthority = .desktop,
        risk injectedRisk:BiliAPIRiskControl?=nil){
        self.referenceAuthority=referenceAuthority
        self.risk=injectedRisk ?? BiliAPIRiskControl()
        self.ownsRiskEpoch=injectedRisk==nil
        self.recommendationDefaults=recommendationDefaults
        self.historyDefaults=historyDefaults
        observedHistoryAccountPolicy=referenceAuthority.accountPolicy()
        observedHistoryIncognito=historyDefaults.bool(forKey:CiliPrivacyStorage.incognito) || observedHistoryAccountPolicy.incognitoModeEnabled
        // Persistent macOS file-based login Keychain (TN3137/TN3125), isolated service namespace,
        // non-syncable, zero UserDefaults/DP fallback. Fail-closed to in-memory for any fixture or
        // non-official bundle ID so ad-hoc QA/test builds can NEVER trigger login Keychain ACL prompts.
        #if os(macOS)
        let isFixtureLaunch = ProcessInfo.processInfo.arguments.contains { $0.hasPrefix("--fixture") }
        let isOfficialDesktopBundle = Bundle.main.bundleIdentifier == "local.cilicili.desktop.development"
        let defaultKeychain: KeychainStore = (isFixtureLaunch || !isOfficialDesktopBundle)
            ? KeychainStore.inMemoryOnly(service: "cc.bili.desktop.FixtureInMemory.v1")
            : KeychainStore.macLoginKeychain(service: "cc.bili.desktop.LocalSession.v1")
        account = injectedAccount ?? SessionStore(keychain: defaultKeychain)
        #else
        // Reference mode must never create a second mobile login or Keychain.
        guard let injectedAccount else{preconditionFailure("Reference backend requires existing mobile SessionStore")}
        account=injectedAccount
        #endif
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
            Task{@MainActor [weak self] in self?.cancelStartupWarmup();self?.retireLiveCDNProbe(invalidateEvidence:true)}
        }
        #if os(macOS)
        let pressure=DispatchSource.makeMemoryPressureSource(eventMask:[.warning,.critical],queue:.main)
        pressure.setEventHandler{[weak self] in
            Task{@MainActor in
                guard let self else{return}
                self.startupPressureUntil=Date().addingTimeInterval(StartupSpeculationPolicy.pressureCooldown)
                self.cancelStartupWarmup()
            }
        }
        startupPressureMonitor=pressure;pressure.resume()
        #endif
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
        let policy=referenceAuthority.accountPolicy()
        return account.requestAccountScope(for:purpose,multiAccountEnabled:policy.multiAccountEnabled,
            guestModeEnabled:policy.guestModeEnabled)
    }
    /// All in-app privacy mutations go through this synchronous main-actor setter.
    /// Also catch a direct persisted-state change on the next admission/validation.
    func setHistoryIncognito(_ enabled: Bool) {
        _ = refreshHistoryIncognito()
        guard enabled != observedHistoryIncognito else { return }
        historyDefaults.set(enabled, forKey: CiliPrivacyStorage.incognito)
        _ = refreshHistoryIncognito()
    }
    private func refreshHistoryIncognito() -> Bool {
        let policy=referenceAuthority.accountPolicy()
        let current = historyDefaults.bool(forKey: CiliPrivacyStorage.incognito) || policy.incognitoModeEnabled
        // The mobile LibraryStore increments its generation synchronously on
        // privacy transitions; comparing only the persisted Boolean misses ABA.
        if current != observedHistoryIncognito || policy != observedHistoryAccountPolicy {
            observedHistoryIncognito = current
            observedHistoryAccountPolicy=policy
            historyPrivacyGeneration &+= 1
            referenceHistoryFinalization.retire()
            historyReadLease.invalidate();historyReadLease=StartupPlayURLRequestLease()
            cloudHistoryBroker.cancelAll()
            credentialEpochs.invalidate(.historyWrite, retire: { $0.cancelAll() })
        }
        return current
    }
    var historySyncThreshold: Int {
        BiliSharedHistoryPolicy.normalizedThreshold(historyDefaults.object(forKey: BiliSharedHistoryPolicy.thresholdKey) as? Int)
    }
    func cloudHistoryReadRequest()->CloudHistoryReadRequest? {
        let incognito=refreshHistoryIncognito()
        return CloudHistoryReadRequest.make(scope:requestScope(.historyRead),
            privacyGeneration:historyPrivacyGeneration,incognito:incognito)
    }
    /// Native runtime may recheck the captured read identity immediately before
    /// executing a deferred seek, without entering the main actor.
    func cloudHistoryNativeAuthorization(_ request:CloudHistoryReadRequest)->(@Sendable ()->Bool)? {
        guard cloudHistoryReadRequest()==request else{return nil}
        let lease=historyReadLease,account=self.account,authority=referenceAuthority
        let capturedPolicy=authority.accountPolicy()
        return {
            // Mobile's thread-safe privacy epoch is checked at the exact
            // native command, even before the main-actor cache sees its ABA.
            let policy=authority.accountPolicy()
            guard lease.isActive,policy==capturedPolicy,!policy.incognitoModeEnabled,
                  policy.multiAccountEnabled==request.identity.multiAccountEnabled else{return false}
            let current=account.threadSafeCredentialSnapshot(for:.historyRead,
                multiAccountEnabled:policy.multiAccountEnabled)
            return current.isLoggedIn && current.isPurposeEnabled &&
                current.accountMID==request.identity.accountMID && current.version==request.identity.credentialVersion &&
                current.cookieHeader==request.cookieHeader
        }
    }
    func cachedCloudHistory(aid:Int,request:CloudHistoryReadRequest)->VideoHistoryProgress? {
        guard cloudHistoryReadRequest()==request else{return nil}
        return cloudHistoryBroker.cached(aid:aid,identity:request.identity,now:CACurrentMediaTime())
    }
    @discardableResult func prefetchCloudHistory(aid:Int,request:CloudHistoryReadRequest)->Task<VideoHistoryProgress?,Never>?{
        guard aid>0,cloudHistoryReadRequest()==request else{return nil}
        let auth=snapshot(.historyRead)
        let current:@MainActor @Sendable ()->Bool = {[weak self] in self?.cloudHistoryReadRequest()==request}
        return cloudHistoryBroker.claim(aid:aid,identity:request.identity,now:CACurrentMediaTime()){id in
            Task(priority:.userInitiated){[weak self] in
                guard let self else{return nil}
                let value:VideoHistoryProgress?
                if current(){
                    value=try? await self.get("/x/v2/history",["aid":String(aid),"type":"3"],VideoHistoryProgress.self,
                        auth:auth,purpose:.historyRead,referer:"https://www.bilibili.com/video/av\(aid)",extraFence:current).0
                }else{value=nil}
                let stillCurrent = !Task.isCancelled && current()
                return self.cloudHistoryBroker.finish(aid:aid,identity:request.identity,id:id,progress:value,
                    isCurrent:stillCurrent,now:CACurrentMediaTime())
            }
        }
    }
    func cloudHistoryProgress(aid:Int,request:CloudHistoryReadRequest) async->VideoHistoryProgress?{
        if let cached=cachedCloudHistory(aid:aid,request:request){return cached}
        let task=prefetchCloudHistory(aid:aid,request:request)
        let result=await task?.value
        return !Task.isCancelled && cloudHistoryReadRequest()==request ? result:nil
    }
    func historyWriteOwner() -> SharedPlaybackHistoryWriteOwner? {
        let incognito = refreshHistoryIncognito()
        return SharedPlaybackHistoryWriteOwner(scope: requestScope(.historyWrite),
            privacyGeneration: historyPrivacyGeneration, incognito: incognito)
    }
    private func validateHistoryWriteOwner(_ owner: SharedPlaybackHistoryWriteOwner,
        playbackIsCurrent: @MainActor @Sendable () -> Bool) throws {
        try Task.checkCancellation()
        guard historyWriteOwner() == owner, playbackIsCurrent() else { throw CancellationError() }
    }
    func reportVideoHistory(_ report: SharedPlaybackHistoryReport, owner: SharedPlaybackHistoryWriteOwner,
        playbackIsCurrent: @escaping @MainActor @Sendable () -> Bool) async throws {
        guard BiliSharedHistoryPolicy.isEligible(progress: report.progress, threshold: historySyncThreshold,
            incognito: refreshHistoryIncognito()) else { throw CancellationError() }
        try await report.submit(owner: owner,
            validate: { [self] in try await validateHistoryWriteOwner(owner, playbackIsCurrent: playbackIsCurrent) },
            send: { [self] submission in try await submitHistoryForm(submission, owner: owner, playbackIsCurrent: playbackIsCurrent) })
    }
    private func submitHistoryForm(_ submission: SharedPlaybackHistorySubmission,
        owner: SharedPlaybackHistoryWriteOwner, playbackIsCurrent: @escaping @MainActor @Sendable () -> Bool) async throws {
        try validateHistoryWriteOwner(owner, playbackIsCurrent: playbackIsCurrent)
        let auth = owner.scope.credential
        let epoch = try context(for: auth, purpose: .historyWrite)
        let url = try BiliContentEndpoint.resolvedURL(base: apiBase, path: submission.path, query: [:])
        guard url.scheme == "https", url.host == apiBase.host else { throw CatalogError.rejected }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        req.httpMethod = "POST"; req.httpShouldHandleCookies = false
        req.setValue(auth.cookieHeader, forHTTPHeaderField: "Cookie")
        req.setValue(submission.referer, forHTTPHeaderField: "Referer")
        req.setValue(submission.profile?.userAgent ?? BiliSharedPlayURLQuery.webUserAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("https://www.bilibili.com", forHTTPHeaderField: "Origin")
        req.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        req.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        if let profile = submission.profile {
            for (key, value) in BiliAppRecommendRequestPolicy.headers(cookieHeader: auth.cookieHeader, profile: profile).headers {
                req.setValue(value, forHTTPHeaderField: key)
            }
        }
        req.httpBody = try submission.encodedBody()
        req.networkServiceType = .background
        await synchronizeRiskEpoch()
        let fence = await risk.checkCooldownAndEpoch(for: req)
        try validateHistoryWriteOwner(owner, playbackIsCurrent: playbackIsCurrent); try validate(epoch)
        if fence.decision.isCoolingDown {
            throw BiliAPIError.api(code: fence.decision.reasonCode == 0 ? -412 : fence.decision.reasonCode, message: nil)
        }
        do {
            let (bytes, response) = try await send(req, epoch: epoch, extraFence: { [self] in
                historyWriteOwner() == owner && playbackIsCurrent()
            })
            guard let http = response as? HTTPURLResponse else { throw CatalogError.unavailable }
            await risk.recordHTTPResponse(http, for: req, expectedEpoch: fence.epoch)
            try validateHistoryWriteOwner(owner, playbackIsCurrent: playbackIsCurrent); try validate(epoch)
            guard http.statusCode == 200 else { throw BiliAPIError.api(code: http.statusCode, message: nil) }
            try JSONDecoder.bili.decode(BiliResponse<EmptyBiliPayload>.self, from: bytes).checkCode()
        } catch {
            try validateHistoryWriteOwner(owner, playbackIsCurrent: playbackIsCurrent)
            throw error
        }
    }
    private func scheduleRiskEpochSync(){
        // An injected mobile risk tracker already has the app's canonical
        // epoch lifecycle. Never reset another owner's active cooldown.
        guard ownsRiskEpoch else{return}
        let version=account.accountConfigurationVersion
        guard riskAccountConfigurationVersion != version else{return}
        riskAccountConfigurationVersion=version
        let prior=riskEpochSyncTask
        riskEpochSyncTask=Task.detached(priority:.userInitiated) { [risk] in
            _ = await prior?.value
            return await risk.advanceSessionEpoch()
        }
    }
    private func synchronizeRiskEpoch() async {
        scheduleRiskEpochSync()
        _ = await riskEpochSyncTask?.value
    }
    private func invalidateChangedAccountScopes(previousPlayback:BiliRequestAccountScope?=nil){
        scheduleRiskEpochSync()
        let currentPlayback=requestScope(.playback)
        let probeContext=currentLiveProbeContext()
        if let running=liveCDNProbeTaskContext,running != probeContext{retireLiveCDNProbe(invalidateEvidence:true)}
        liveCDNProbe.synchronize(probeContext)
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
        if !currentPlayback.credential.isLoggedIn { MacPersistedWBIKeyStore.clear(userDefaults:referenceAuthority.defaults) }
        Task{await relatedBroker.invalidate()}
        credentialEpochs.invalidateChanged(current:{self.requestScope($0)},retire:{$0.cancelAll()})
    }
    /// The one existing exact signed request path for manual expiry, audio
    /// recovery, and a terminal/expired current declared playback plan.
    private func freshExactDeclaredManifest(movie:Movie,cid:Int,auth:BiliAccountCredentialSnapshot,
        key:StartupWarmKey,quality:Int,codec:VideoCodecPreference,
        ownerIsCurrent:@escaping @MainActor @Sendable ()->Bool) async throws -> MacRenditionManifest {
        let fence:@MainActor @Sendable ()->Bool={[self] in
            ownerIsCurrent() && isPlayURLRequestCurrent(movie,auth:auth,key:key)
        }
        try Task.checkCancellation();guard fence() else{throw CatalogError.changedScope}
        let raw:PlayURLData
        if movie.isPGC {
            raw=try await fetchPGCPlaybackRaw(movie,cid:cid,auth:auth,key:key,quality:quality,
                codec:codec,exactRendition:true,extraFence:fence)
        }else{
            raw=try await fetchExactUGCPlaybackRaw(movie,cid:cid,auth:auth,key:key,quality:quality,extraFence:fence)
        }
        try Task.checkCancellation();guard fence() else{throw CatalogError.changedScope}
        let expiry=PlayURLMediaExpiration.expirationDate(for:raw,storedAt:Date(),fallbackTTL:StartupSpeculationPolicy.readyTTL)
        return MacRenditionManifest(bvid:movie.bvid,cid:cid,data:raw,expiresAt:expiry,backup:key.scope.backupAudio,cellular:key.scope.isCellularNetwork)
    }

    /// Typed external presentation projection, not a replacement for the
    /// current DASH plan or its recovery budget. No signed URL synthesis.
    nonisolated struct CastProjection:Sendable,CustomStringConvertible {
        let url:URL
        let backups:[URL]
        let quality:Int
        let data:PlayURLData
        let expiresAt:Date
        let requiresHeaderProxy:Bool
        var description:String {"CastProjection(redacted)"}
    }
    nonisolated static func declaredCastProjection(data:PlayURLData,expiresAt:Date,requestedQuality:Int,
        original:MacDeclaredPlaybackPlan,requiresHeaderProxy:Bool)->CastProjection? {
        guard PlayURLMediaExpiration.isReusable(expirationDate:expiresAt),
              data.code.map({$0==0}) ?? true,data.durl?.count==1,
              let actual=data.quality,actual>0,actual<=requestedQuality else{return nil}
        // Never mistake a DASH video representation or one segment of a
        // multipart declaration for a complete externally playable movie.
        let integrated=PlayURLData(code:data.code,message:data.message,durl:data.durl,dash:nil,
            quality:actual,acceptQuality:data.acceptQuality,acceptDescription:data.acceptDescription,
            supportFormats:data.supportFormats,lastPlayTime:nil,lastPlayCID:nil)
        guard let source=original.manualManifest,
              let projected=MacDeclaredPlaybackPlan.resolve(data:integrated,scope:original.scope,
                credentialVersion:original.credentialVersion,accountMID:original.accountMID,codec:.auto,
                preferredQuality:actual,requiresHardwareDecode:false,networkSelection:original.networkSelection,
                streamSource:original.streamSource) else{return nil}
        // The existing progressive validator requires the exact manifest. This
        // temporary cast declaration is local-only, never adopts into playback.
        let plan=projected.retaining(.init(bvid:source.bvid,cid:source.cid,data:integrated,
            expiresAt:expiresAt,backup:source.backup,cellular:source.cellular))
        guard plan.variant.quality==actual,let primary=plan.variant.videoURL,
              SharedReferenceDASHPreparation.progressiveDeclaredURL(primary,plan:plan) != nil else{return nil}
        return .init(url:primary,backups:plan.videoCandidates.filter{$0 != primary},quality:actual,
            data:integrated,expiresAt:expiresAt,requiresHeaderProxy:requiresHeaderProxy)
    }
    /// An explicit external format request uses the same Catalog credential,
    /// risk, signed declaration, network and current-owner fences as playback.
    /// TV projection remains first; only typed compatibility/empty-format
    /// failure can enter the existing HTML5 WBI single-DURL fallback.
    func castProjection(movie:Movie,cid:Int,original:MacDeclaredPlaybackPlan,requestedQuality:Int,
        forceFresh:Bool=false,ownerIsCurrent:@escaping @MainActor @Sendable ()->Bool) async throws->CastProjection {
        try Task.checkCancellation()
        guard requestedQuality>0,cid>0,ownerIsCurrent(),isCurrentSelection(original),
              let manifest=original.manualManifest,manifest.bvid==movie.bvid,manifest.cid==cid else{throw CatalogError.changedScope}
        let auth=snapshot(),key=startupKey(movie,auth:auth)
        let fence:@MainActor @Sendable ()->Bool={[weak self] in
            guard let self else{return false}
            return ownerIsCurrent() && self.isCurrentSelection(original) && self.isPlayURLRequestCurrent(movie,auth:auth,key:key)
        }
        try Task.checkCancellation();guard fence() else{throw CatalogError.changedScope}
        // A currently declared complete progressive movie can be reused without
        // another HTTP request. Do not mistake normal DASH data for a cast URL.
        if !forceFresh,manifest.data.quality==requestedQuality,
           let existing=Self.declaredCastProjection(data:manifest.data,expiresAt:manifest.expiresAt,
                requestedQuality:requestedQuality,original:original,requiresHeaderProxy:true) {return existing}
        let referer="https://www.bilibili.com/video/\(BiliVideoID.canonicalPlayableID(movie.bvid))"
        func freshProjection(_ data:PlayURLData,proxy:Bool)throws->CastProjection? {
            try Task.checkCancellation();guard fence() else{throw CatalogError.changedScope}
            if let code=data.code,code != 0{throw BiliAPIError.api(code:code,message:data.message)}
            let expiry=PlayURLMediaExpiration.expirationDate(for:data,storedAt:Date(),fallbackTTL:StartupSpeculationPolicy.readyTTL)
            return Self.declaredCastProjection(data:data,expiresAt:expiry,requestedQuality:requestedQuality,
                original:original,requiresHeaderProxy:proxy)
        }
        if let objectID=movie.pgcEpisodeID ?? movie.aid ?? BiliVideoID.bvToAV(movie.bvid),objectID>0 {
            let profile=BiliAppSigner.Profile.androidLogin
            var query=["actionKey":"appkey","cid":String(cid),"fourk":"1","is_proj":"1",
                "object_id":String(objectID),"mobi_app":"android","platform":"android",
                "playurl_type":movie.isPGC ? "2":"1","protocol":"0","qn":String(requestedQuality)]
            if let accessKey=auth.accessKey,!accessKey.isEmpty {
                query["access_key"]=accessKey;query["mobile_access_key"]=accessKey
            }
            do {
                let data=try await get("/x/tv/playurl",BiliAppSigner.sign(query,profile:profile),PlayURLData.self,
                    auth:auth,purpose:.playback,referer:referer,userAgent:profile.userAgent,extraFence:fence).0
                if let projection=try freshProjection(data,proxy:false){return projection}
            }catch {
                try Task.checkCancellation();guard fence() else{throw CatalogError.changedScope}
                guard SharedFullPlayURLFallbackTransaction.permitsAuthenticatedContinuation(after:error) else{throw error}
            }
        }
        // PGC identity cannot be reinterpreted as another UGC request when the
        // typed TV projection fails. Keep the current native player intact.
        guard !movie.isPGC else{throw CatalogError.unsupported}
        let keys=try await wbi(auth,purpose:.playback,extraFence:fence)
        let identifier=BiliVideoID.playURLIdentifierQueryItem(for:movie.bvid)
        let params=[identifier.key:identifier.value,"cid":String(cid),"qn":String(requestedQuality),
            "fnval":"1","fnver":"0","fourk":"1","platform":"html5","high_quality":"1"]
        let data=try await get("/x/player/wbi/playurl",WBISigner.sign(params,keys:keys),PlayURLData.self,
            auth:auth,purpose:.playback,referer:referer,userAgent:BiliSharedPlayURLQuery.userAgent(for:.web),extraFence:fence).0
        guard let projection=try freshProjection(data,proxy:true) else{throw CatalogError.unsupported}
        return projection
    }

    /// Refresh a current declaration, not an audio failure. The exact selected
    /// video and audio spec (or single integrated DURL) must survive; an expired
    /// address or an AV/HLS transport terminal cannot authorize a codec/quality/
    /// audio downgrade. This method does not reserve a budget; its shared owner
    /// must already have reserved the one exact fresh request.
    func freshDeclaredRecoveryPlan(movie:Movie,cid:Int,original:MacDeclaredPlaybackPlan,
        reconnectIdentity:ReferenceReconnectIdentity?=nil,
        ownerIsCurrent:@escaping @MainActor @Sendable ()->Bool) async throws -> MacDeclaredPlaybackPlan {
        try Task.checkCancellation()
        let priorScopeAuthorized:@MainActor @Sendable ()->Bool = {[self] in
            if let reconnectIdentity{return permitsReconnect(original,identity:reconnectIdentity)}
            return isCurrentSelection(original)
        }
        let requested=MacRenditionKey(original.variant)
        let progressive=SharedReferenceDASHPreparation.isSingleProgressive(original)
        guard ownerIsCurrent(),priorScopeAuthorized(),NetworkPathSnapshot.shared.networkUnavailable != true,
              original.manualManifest?.bvid==movie.bvid,original.manualManifest?.cid==cid,
              requested != nil || progressive else{throw CatalogError.changedScope}
        let auth=snapshot(),key=startupKey(movie,auth:auth)
        let codec=requested.map{VideoCodecPreference(codecOrder:[$0.codec])} ?? .auto
        let source=try await freshExactDeclaredManifest(movie:movie,cid:cid,auth:auth,key:key,
            quality:original.variant.quality,codec:codec,ownerIsCurrent:{[self] in
                ownerIsCurrent() && priorScopeAuthorized() && startupKey(movie,auth:snapshot())==key && NetworkPathSnapshot.shared.networkUnavailable != true
            })
        try Task.checkCancellation()
        guard ownerIsCurrent(),priorScopeAuthorized(),startupKey(movie,auth:snapshot())==key,
              PlayURLMediaExpiration.isReusable(expirationDate:source.expiresAt) else{throw CatalogError.changedScope}
        let data:PlayURLData
        if let requested,let oldVideo=original.variant.videoStream,let oldAudio=original.variant.audioStream,
           let exact=source.exactData(for:requested,matchingAudio:oldAudio),
           let same=MacRenditionManifest.withDeclaredVideo((exact.dash?.video ?? []).filter{MacEarlyAudioFreshResult.sameVideoSpec($0,oldVideo)},in:exact) {
            data=same
        }else if progressive,source.data.quality==original.variant.quality,source.data.durl?.count==1 {
            let raw=source.data
            data=PlayURLData(code:raw.code,message:raw.message,durl:raw.durl,dash:nil,quality:raw.quality,
                acceptQuality:raw.acceptQuality,acceptDescription:raw.acceptDescription,supportFormats:raw.supportFormats,lastPlayTime:raw.lastPlayTime,lastPlayCID:raw.lastPlayCID)
        }else{throw CatalogError.unsupported}
        guard var next=MacDeclaredPlaybackPlan.resolve(data:data,scope:key.scope.network,credentialVersion:auth.version,accountMID:auth.accountMID,
            codec:codec,preferredQuality:original.variant.quality,requiresHardwareDecode:key.scope.requiresHardwareDecode,
            prefersBackupAudioURL:key.scope.backupAudio,isCellularNetwork:key.scope.isCellularNetwork,exactRendition:requested,
            networkSelection:key.scope.networkSelection,streamSource:key.scope.streamSource,probeEvidence:currentLiveProbeEvidence()),
            next.variant.quality==original.variant.quality,next.variant.dynamicRange==original.variant.dynamicRange,
            next.variant.codec==original.variant.codec else{throw CatalogError.unsupported}
        next=next.retaining(source)
        if let requested {
            guard MacRenditionKey(next.variant)==requested,let freshVideo=next.variant.videoStream,let oldVideo=original.variant.videoStream,
                  MacEarlyAudioFreshResult.sameVideoSpec(freshVideo,oldVideo),let freshAudio=next.variant.audioStream,
                  let oldAudio=original.variant.audioStream,MPVAudioCompatibilityPolicy.sameSpec(freshAudio,oldAudio) else{throw CatalogError.unsupported}
            if original.usesAudioCompatibilityFallback {
                let candidates=MPVDeclaredAudioCandidatePlanner.Plan(runnableURLs:next.audioCandidates,knownFailedURLs:next.knownFailedAudioCandidates)
                guard let retained=next.replacingRecoveryAudio(stream:freshAudio,candidates:candidates,excluded:[],
                    compatibility:true,continuity:reconnectIdentity==nil ? original.audioContinuitySettings:nil) else{throw CatalogError.unsupported}
                next=retained
            }
        }else{guard SharedReferenceDASHPreparation.isSingleProgressive(next) else{throw CatalogError.unsupported}}
        guard ownerIsCurrent(),priorScopeAuthorized(),isCurrentSelection(next),startupKey(movie,auth:snapshot())==key else{throw CatalogError.changedScope}
        return next
    }

    /// Existing advertised decoder compatibility order, on the same exact
    /// owned manifest. The platform supplies native capability only; no new
    /// request, URL rewriting, selected audio-family change or quality drop.
    func advertisedDecoderFallbackPlan(movie:Movie,cid:Int,original:MacDeclaredPlaybackPlan,
        ownerIsCurrent:()->Bool,canPrepare:(MacDeclaredPlaybackPlan)->Bool)->MacDeclaredPlaybackPlan? {
        guard ownerIsCurrent(),isCurrentSelection(original),let manifest=original.manualManifest,
              manifest.bvid==movie.bvid,manifest.cid==cid,PlayURLMediaExpiration.isReusable(expirationDate:manifest.expiresAt),
              let oldAudio=original.variant.audioStream,!original.usesAudioCompatibilityFallback else{return nil}
        let auth=snapshot(),key=startupKey(movie,auth:auth),codec=key.scope.codec
        let probeEvidence=currentLiveProbeEvidence()
        func resolve(_ data:PlayURLData,exact:MacRenditionKey?)->MacDeclaredPlaybackPlan? {
            guard ownerIsCurrent(),startupKey(movie,auth:auth)==key,
                  let resolved=MacDeclaredPlaybackPlan.resolve(data:data,scope:key.scope.network,credentialVersion:auth.version,
                    accountMID:auth.accountMID,codec:codec,preferredQuality:original.variant.quality,
                    requiresHardwareDecode:key.scope.requiresHardwareDecode,prefersBackupAudioURL:key.scope.backupAudio,
                    isCellularNetwork:key.scope.isCellularNetwork,exactRendition:exact,networkSelection:key.scope.networkSelection,
                    streamSource:key.scope.streamSource,probeEvidence:probeEvidence),
                  resolved.variant.quality==original.variant.quality,resolved.variant.dynamicRange==original.variant.dynamicRange,
                  resolved.variant.id != original.variant.id else{return nil}
            if exact != nil {
                guard let audio=resolved.variant.audioStream,MPVAudioCompatibilityPolicy.sameSpec(audio,oldAudio) else{return nil}
            }
            let next=resolved.retaining(manifest)
            guard isCurrentSelection(next),canPrepare(next),ownerIsCurrent() else{return nil}
            return next
        }
        // Same order as the old HLS recovery selector. A muxed single DURL
        // can be used only when actually advertised at this quality, not
        // under a forced codec preference whose DURL codec is unproven.
        if codec.forcedCodecFamily==nil,manifest.data.quality==original.variant.quality,manifest.data.durl?.count==1 {
            let raw=manifest.data
            let progressive=PlayURLData(code:raw.code,message:raw.message,durl:raw.durl,dash:nil,quality:raw.quality,
                acceptQuality:raw.acceptQuality,acceptDescription:raw.acceptDescription,supportFormats:raw.supportFormats,
                lastPlayTime:raw.lastPlayTime,lastPlayCID:raw.lastPlayCID)
            if let candidate=resolve(progressive,exact:nil),SharedReferenceDASHPreparation.isSingleProgressive(candidate),
               HLSVideoRenditionSelection.progressiveFallbackVariant(startupVariant:original.variant,playURLData:raw,
                    variants:{_ in [candidate.variant]}) != nil{return candidate}
        }
        let renditions=HLSVideoRenditionSelection.codecFallbackRenditions(startupVariant:original.variant,
            playURLData:manifest.data,codecPreference:codec,limit:manifest.data.dash?.video?.count ?? 0,
            allowsHDRStartupFallback:false) {
                {stream in ([URL(string:stream.baseURL)].compactMap{$0}+stream.backupPlayURLs).first {
                    BiliDeclaredMediaPolicy.acceptsRelay($0) && key.scope.networkSelection.permitsDeclaredMediaURL($0)
                }}
            }
        for rendition in renditions {
            guard let v=HLSVideoRenditionSelection.codecFallbackVariant(startupVariant:original.variant,rendition:rendition),
                  let requested=MacRenditionKey(v),let data=manifest.exactData(for:requested,matchingAudio:oldAudio),
                  let next=resolve(data,exact:requested),MacRenditionKey(next.variant)==requested else{continue}
            return next
        }
        return nil
    }

    func exactManualPlan(movie:Movie, cid:Int, original:MacDeclaredPlaybackPlan, requested:MacRenditionKey,
        retainedAudio:MacAudioContinuityReceipt?=nil,
        ownerIsCurrent:@escaping @MainActor @Sendable ()->Bool={true}) async throws -> MacDeclaredPlaybackPlan {
        try Task.checkCancellation()
        guard ownerIsCurrent(),isCurrentSelection(original), let stored=original.manualManifest, stored.bvid==movie.bvid,stored.cid==cid else { throw CatalogError.changedScope }
        let auth=snapshot(), key=startupKey(movie,auth:auth)
        // Use the currently advertised same-CID result, or refresh through the authenticated normal path.
        var source=stored
        if !PlayURLMediaExpiration.isReusable(expirationDate:source.expiresAt) {
            source=try await freshExactDeclaredManifest(movie:movie,cid:cid,auth:auth,key:key,quality:requested.quality,
                codec:VideoCodecPreference(codecOrder:[requested.codec]),ownerIsCurrent:{ownerIsCurrent() && self.isCurrentSelection(original)})
        }
        try Task.checkCancellation()
        guard ownerIsCurrent(),source.cid==cid,isCurrentSelection(original),startupKey(movie,auth:auth)==key else { throw CatalogError.changedScope }
        // A video rendition switch does not request a new audio spec. Reuse the exact
        // verified signed address only if this fresh or retained manifest still declares it.
        if let receipt=retainedAudio,receipt.matchesContext(plan:original,bvid:movie.bvid,cid:cid),
            key.scope.networkSelection.permitsDeclaredMediaURL(receipt.url),
            let stream=receipt.matchingStream(in:source),let data=source.exactData(for:requested,matchingAudio:stream),
            let base=MacDeclaredPlaybackPlan.resolve(data:data,scope:key.scope.network,credentialVersion:auth.version,accountMID:auth.accountMID,
                codec:.init(codecOrder:[requested.codec]),preferredQuality:requested.quality,requiresHardwareDecode:key.scope.requiresHardwareDecode,
                prefersBackupAudioURL:key.scope.backupAudio,isCellularNetwork:key.scope.isCellularNetwork,exactRendition:requested,networkSelection:key.scope.networkSelection,streamSource:key.scope.streamSource,probeEvidence:currentLiveProbeEvidence()) {
            let probeEvidence = currentLiveProbeEvidence()
            let plan=MPVDeclaredAudioCandidatePlanner.plan(selectedStream:stream,selectedURL:receipt.url,advertised:[stream],
                isAutomaticSelection:true,scope:key.scope.network,
                knownFailedHosts:MPVExternalAudioHostAvoidance.shared.confirmedTransportFailedHosts(scope:key.scope.network),
                softDemotedHosts:MPVExternalAudioHostAvoidance.shared.softAvoidedHosts(scope:key.scope.network),
                preferredHealthyVideoHost:base.variant.videoURL?.host,prefersBackupAudioURL:key.scope.backupAudio,hint:probeEvidence.hint,isCellularNetwork:key.scope.isCellularNetwork,excludeBiliMCDN:key.scope.networkSelection.excludeBiliMCDN,allowSameOriginEstgMirrorAcceleration:key.scope.networkSelection.allowSameOriginEstgMirrorAcceleration)
            if plan.runnableURLs.contains(receipt.url) {
                let preferred=MPVDeclaredAudioCandidatePlanner.Plan(runnableURLs:([receipt.url]+plan.runnableURLs).removingDuplicates(),knownFailedURLs:plan.knownFailedURLs)
                if let retained=base.retaining(source).replacingRecoveryAudio(stream:stream,candidates:preferred,excluded:[],compatibility:true,continuity:receipt.settings){return retained}
            }
        }
        guard let data=source.exactData(for:requested),PlayURLMediaExpiration.isReusable(expirationDate:source.expiresAt),
              var next=MacDeclaredPlaybackPlan.resolve(data:data,scope:key.scope.network,credentialVersion:auth.version,accountMID:auth.accountMID,
            codec:.init(codecOrder:[requested.codec]),preferredQuality:requested.quality,requiresHardwareDecode:key.scope.requiresHardwareDecode,
            prefersBackupAudioURL:key.scope.backupAudio,isCellularNetwork:key.scope.isCellularNetwork,exactRendition:requested,networkSelection:key.scope.networkSelection,streamSource:key.scope.streamSource,probeEvidence:currentLiveProbeEvidence()) else { throw CatalogError.unsupported }
        next.redirectTrapContext = nil
        return next.retaining(source)
    }
    /// Explicit audio rendition selection shares the same exact signed
    /// manifest and representation planner as the Mac video quality menu.
    /// No independent listen endpoint, track fallback, or URL rewriting.
    nonisolated static func declaredManualListenAudioPlan(original:MacDeclaredPlaybackPlan,
        source:MacRenditionManifest,selected:DASHStream?,probeEvidence:SharedPlaybackCDNLiveProbeOwner.Evidence = .empty)->MacDeclaredPlaybackPlan? {
        guard let key=MacRenditionKey(original.variant),let oldVideo=original.variant.videoStream,
              source.bvid==original.manualManifest?.bvid,source.cid==original.manualManifest?.cid,
              PlayURLMediaExpiration.isReusable(expirationDate:source.expiresAt) else{return nil}
        let data:PlayURLData?
        if let selected {
            guard selected.isHardwareDecodingCompatibleAudio else{return nil}
            data=source.exactData(for:key,matchingAudio:selected)
        }else{data=source.exactData(for:key)}
        guard let data,var plan=MacDeclaredPlaybackPlan.resolve(data:data,scope:original.scope,
              credentialVersion:original.credentialVersion,accountMID:original.accountMID,
              codec:.init(codecOrder:[key.codec]),preferredQuality:key.quality,requiresHardwareDecode:original.requiresHardwareDecode,
              prefersBackupAudioURL:source.backup,isCellularNetwork:source.cellular,exactRendition:key,
              networkSelection:original.networkSelection,streamSource:original.streamSource,probeEvidence:probeEvidence),
              MacRenditionKey(plan.variant)==key,let video=plan.variant.videoStream,
              MacEarlyAudioFreshResult.sameVideoSpec(video,oldVideo),let audio=plan.variant.audioStream,
              audio.isHardwareDecodingCompatibleAudio,
              selected.map({MPVAudioCompatibilityPolicy.sameSpec(audio,$0)}) ?? true else{return nil}
        plan.redirectTrapContext=nil
        return plan.retaining(source)
    }
    nonisolated static func listenAudioOptions(plan:MacDeclaredPlaybackPlan)->[VideoListenAudioVariant] {
        guard let manifest=plan.manualManifest else{return []}
        var seen=Set<String>()
        let result=(manifest.data.dash?.audio ?? []).compactMap { stream -> VideoListenAudioVariant? in
            guard let selected=declaredManualListenAudioPlan(original:plan,source:manifest,selected:stream),
                  let audio=selected.variant.audioStream,let url=selected.audioCandidates.first,
                  let restricted=audio.restrictingDeclaredURLs(to:selected.audioCandidates) else{return nil}
            let choice=VideoListenAudioVariant(stream:restricted,url:url)
            return seen.insert(choice.id).inserted ? choice:nil
        }
        return result.sorted { a,b in a.kind.sortRank != b.kind.sortRank ? a.kind.sortRank < b.kind.sortRank : (a.stream.bandwidth ?? 0) > (b.stream.bandwidth ?? 0) }
    }
    func exactManualListenAudioPlan(movie:Movie,cid:Int,original:MacDeclaredPlaybackPlan,selected:DASHStream?,
        ownerIsCurrent:@escaping @MainActor @Sendable ()->Bool) async throws -> MacDeclaredPlaybackPlan {
        try Task.checkCancellation()
        guard ownerIsCurrent(),isCurrentSelection(original),let manifest=original.manualManifest,
              manifest.bvid==movie.bvid,manifest.cid==cid,let key=MacRenditionKey(original.variant),
              selected.map({ wanted in (manifest.data.dash?.audio ?? []).contains{MPVAudioCompatibilityPolicy.sameSpec($0,wanted)} }) ?? true else{throw CatalogError.changedScope}
        let auth=snapshot(),startup=startupKey(movie,auth:auth)
        var source=manifest
        if !PlayURLMediaExpiration.isReusable(expirationDate:source.expiresAt) {
            source=try await freshExactDeclaredManifest(movie:movie,cid:cid,auth:auth,key:startup,quality:key.quality,
                codec:.init(codecOrder:[key.codec]),ownerIsCurrent:{ownerIsCurrent() && self.isCurrentSelection(original)})
        }
        try Task.checkCancellation()
        guard ownerIsCurrent(),isCurrentSelection(original),startupKey(movie,auth:auth)==startup,
              let next=Self.declaredManualListenAudioPlan(original:original,source:source,selected:selected,
                probeEvidence:currentLiveProbeEvidence()) else{throw CatalogError.unsupported}
        return next
    }
    /// One early, authenticated exact request for the existing recovery budget.
    /// The original MCDN native attempt owns the player until terminal/ready;
    /// successful metadata alone cannot change a representation or audio gate.
    /// UGC only: the PGC API may have a separate retry policy.
    func earlySameSpecAudioRecovery(movie: Movie, cid: Int, original:MacDeclaredPlaybackPlan,
        receipt:SharedAudioAttemptReceipt,cdnConfiguration:MacAudioRecoveryCDNConfiguration,
        ownerIsCurrent:@escaping @MainActor @Sendable ()->Bool) async throws -> MacEarlyAudioFreshResult {
        guard !movie.isPGC,receipt.qualifiesEarlySameSpecRefresh(stream:original.variant.audioStream),
              receipt.admittedURLs==Set(original.audioCandidates),
              original.networkSelection.isAutomatic,cdnConfiguration.permits(.current()),
              isCurrentSelection(original),ownerIsCurrent(),
              let originalManifest=original.manualManifest,originalManifest.bvid==movie.bvid,originalManifest.cid==cid,
              PlayURLMediaExpiration.isReusable(expirationDate:originalManifest.expiresAt),
              let requested=MacRenditionKey(original.variant),let originalVideo=original.variant.videoStream,
              NetworkPathSnapshot.shared.networkUnavailable != true else{throw CatalogError.changedScope}
        let auth=snapshot(),key=startupKey(movie,auth:auth)
        let fence:@MainActor @Sendable ()->Bool = {[self] in
            ownerIsCurrent() && isCurrentSelection(original) && startupKey(movie,auth:auth)==key
                && cdnConfiguration.permits(.current()) && NetworkPathSnapshot.shared.networkUnavailable != true
        }
        // Existing configured signed WBI path, one request. No new webpage/API
        // retry and no route rewrite if it cannot supply the exact rendition.
        let raw=try await PendingTaskDeadline.value(within:2_500_000_000){[self] in
            try await fetchExactUGCPlaybackRaw(movie,cid:cid,auth:auth,key:key,
                quality:requested.quality,extraFence:fence)
        }
        try Task.checkCancellation();guard fence() else{throw CatalogError.changedScope}
        guard let raw else{throw URLError(.timedOut)}
        let expiry=PlayURLMediaExpiration.expirationDate(for:raw,storedAt:Date(),fallbackTTL:StartupSpeculationPolicy.readyTTL)
        let manifest=MacRenditionManifest(bvid:movie.bvid,cid:cid,data:raw,expiresAt:expiry,
            backup:key.scope.backupAudio,cellular:key.scope.isCellularNetwork)
        guard PlayURLMediaExpiration.isReusable(expirationDate:expiry),
              manifest.exactData(for:requested)?.dash?.video?.contains(where:{
                MacEarlyAudioFreshResult.sameVideoSpec($0,originalVideo)
              }) == true else{throw CatalogError.unsupported}
        return .init(key:key,originalVariant:original.variant,manifest:manifest)
    }

    /// Audio exhaustion is allowed one fresh request by the window owner. Ask
    /// for the exact current representation, not the global default quality.
    func freshAudioRecoveryPlan(movie: Movie, cid: Int, original: MacDeclaredPlaybackPlan,
        excludedAudioURLs: Set<URL>, cdnConfiguration: MacAudioRecoveryCDNConfiguration,
        entryIntent: PlaybackLoadEntryIntent, audioHasConfirmedExhaustion:Bool,
        prefetched:MacEarlyAudioFreshResult?=nil,preferredAudioVideoHost:String?=nil,
        ownerIsCurrent:@escaping @MainActor @Sendable ()->Bool={true}) async throws -> MacDeclaredPlaybackPlan {
        // Recovery uses an authoritative fresh signed PlayURL for this exact representation.
        try Task.checkCancellation()
        guard ownerIsCurrent(),entryIntent == .recovery, !entryIntent.allowsStartupCache, isCurrentSelection(original), let stored = original.manualManifest,
              stored.bvid == movie.bvid, stored.cid == cid,
              let requested = MacRenditionKey(original.variant),
              cdnConfiguration.permits(.current(defaults:referenceAuthority.defaults)) else { throw CatalogError.changedScope }
        let auth = snapshot(), key = startupKey(movie, auth: auth)
        let source:MacRenditionManifest
        if let prefetched {
            // Commit a held result only after the same caller's native owner settles.
            // This branch does not execute another API request, even for empty/exhausted
            // candidate sets. Scope mismatch/expiry is terminal for this lease.
            // A terminal yet inconclusive native receipt may still retry the
            // SAME exact audio. The compatibility branches below continue to
            // require confirmed exhaustion; an inconclusive failure never downgrades.
            guard prefetched.matches(key:key,original:original,bvid:movie.bvid,cid:cid)
            else{throw CatalogError.changedScope}
            source=prefetched.manifest
        }else{
            source=try await freshExactDeclaredManifest(movie:movie,cid:cid,auth:auth,key:key,quality:requested.quality,
                codec:VideoCodecPreference(codecOrder:[requested.codec]),ownerIsCurrent:{
                    ownerIsCurrent() && self.isCurrentSelection(original) && cdnConfiguration.permits(.current(defaults:self.referenceAuthority.defaults))
                })
        }
        try Task.checkCancellation()
        guard ownerIsCurrent(),isCurrentSelection(original),startupKey(movie,auth:auth)==key,cdnConfiguration.permits(.current(defaults:referenceAuthority.defaults)) else{throw CatalogError.changedScope}
        func scopedExactVideo(_ candidate:PlayURLData?) -> PlayURLData? {
            guard let candidate else{return nil}
            guard prefetched != nil else{return candidate}
            guard let old=original.variant.videoStream else{return nil}
            let video=(candidate.dash?.video ?? []).filter{MacEarlyAudioFreshResult.sameVideoSpec($0,old)}
            return MacRenditionManifest.withDeclaredVideo(video,in:candidate)
        }
        guard PlayURLMediaExpiration.isReusable(expirationDate:source.expiresAt),
              let originalAudio=original.variant.audioStream,
              let exactVideoData=scopedExactVideo(source.exactData(for:requested)),
              let advertised=exactVideoData.dash?.audio,!advertised.isEmpty else{throw CatalogError.unsupported}
        if MPVAudioCompatibilityPolicy.firstPermittedSameSpecAudio(in:advertised,matching:originalAudio,
            excludeBiliMCDN:key.scope.networkSelection.excludeBiliMCDN) != nil {
            // Preserve the selected audio spec whenever it has a permitted declared URL.
            guard let sameData=scopedExactVideo(source.exactData(for:requested,matchingAudio:originalAudio)),
                  let base=MacDeclaredPlaybackPlan.resolve(data:sameData,scope:key.scope.network,
                    credentialVersion:auth.version,accountMID:auth.accountMID,codec:.init(codecOrder:[requested.codec]),
                    preferredQuality:requested.quality,requiresHardwareDecode:key.scope.requiresHardwareDecode,
                    prefersBackupAudioURL:key.scope.backupAudio,isCellularNetwork:key.scope.isCellularNetwork,exactRendition:requested,networkSelection:key.scope.networkSelection,streamSource:key.scope.streamSource,probeEvidence:currentLiveProbeEvidence(),preferredAudioVideoHost:preferredAudioVideoHost),
                  let freshAudio=base.variant.audioStream,MPVAudioCompatibilityPolicy.sameSpec(freshAudio,originalAudio) else{throw CatalogError.unsupported}
            let declared=MPVDeclaredAudioCandidatePlanner.Plan(runnableURLs:base.audioCandidates,knownFailedURLs:base.knownFailedAudioCandidates)
                .recheckingOneFreshExactURL(previous:originalAudio,current:freshAudio,
                    excludeBiliMCDN:key.scope.networkSelection.excludeBiliMCDN)
            let freshBase=base.retaining(source)
            if let exact=freshBase.replacingRecoveryAudio(stream:freshAudio,candidates:declared,excluded:excludedAudioURLs,
                compatibility:original.usesAudioCompatibilityFallback,continuity:original.audioContinuitySettings){return exact}
            // Fresh signed exact URLs are all confirmed excluded (or known transport failures);
            // a nil renderer plan alone must never be treated as proof of failed audio.
            guard declared.hasDeclaredCandidates,
                  Set(declared.runnableURLs).isSubset(of:excludedAudioURLs) else{throw CatalogError.unsupported}
            if audioHasConfirmedExhaustion,let compatible=compatibilityAudioPlan(source:source,videoPlan:freshBase,failed:originalAudio,
                requested:requested,excluded:excludedAudioURLs,cdnConfiguration:cdnConfiguration,preferredAudioVideoHost:preferredAudioVideoHost){return compatible}
            throw CatalogError.unsupported
        }
        // The original spec is not advertised with a permitted declared URL.
        // Only confirmed exhaustion may choose compatible audio, preserving video.
        guard audioHasConfirmedExhaustion,let candidate=MPVAudioCompatibilityPolicy.candidate(in:source.data,excluding:originalAudio,
            scope:key.scope.network,knownFailedHosts:MPVExternalAudioHostAvoidance.shared.confirmedTransportFailedHosts(scope:key.scope.network),
            softDemotedHosts:MPVExternalAudioHostAvoidance.shared.softAvoidedHosts(scope:key.scope.network),
            preferredVideoHost:preferredAudioVideoHost ?? original.variant.videoURL?.host,prefersBackupAudioURL:key.scope.backupAudio,isCellularNetwork:key.scope.isCellularNetwork,excludeBiliMCDN:key.scope.networkSelection.excludeBiliMCDN,
            excludedExactURLs:excludedAudioURLs),
            let candidateData=scopedExactVideo(source.exactData(for:requested,matchingAudio:candidate.stream)),
            let base=MacDeclaredPlaybackPlan.resolve(data:candidateData,scope:key.scope.network,credentialVersion:auth.version,
                accountMID:auth.accountMID,codec:.init(codecOrder:[requested.codec]),preferredQuality:requested.quality,
                requiresHardwareDecode:key.scope.requiresHardwareDecode,prefersBackupAudioURL:key.scope.backupAudio,
                isCellularNetwork:key.scope.isCellularNetwork,exactRendition:requested,networkSelection:key.scope.networkSelection,streamSource:key.scope.streamSource,probeEvidence:currentLiveProbeEvidence(),preferredAudioVideoHost:preferredAudioVideoHost),
            let selectedAudio=base.variant.audioStream,MPVAudioCompatibilityPolicy.sameSpec(selectedAudio,candidate.stream),
            let compatible=compatibilityAudioPlan(source:source,videoPlan:base.retaining(source),failed:originalAudio,
                requested:requested,excluded:excludedAudioURLs,cdnConfiguration:cdnConfiguration,preferredAudioVideoHost:preferredAudioVideoHost) else{throw CatalogError.unsupported}
        return compatible
    }

    /// Exactly one distinct, authenticated request after the owner reserved
    /// the complete pre-native redirect-exhaustion receipt. No full fallback
    /// transaction, codec loop, risk retry, alternate identity, or cache.
    func alternateExhaustedAudioPlan(movie:Movie,cid:Int,original:MacDeclaredPlaybackPlan,
        reservation:MPVExhaustedAudioLaneRecovery.Reservation,cdnConfiguration:MacAudioRecoveryCDNConfiguration,
        preferredAudioVideoHost:String?,ownerIsCurrent:@escaping @MainActor @Sendable ()->Bool) async throws -> MacDeclaredPlaybackPlan {
        guard !movie.isPGC,isCurrentSelection(original),cdnConfiguration.permits(.current()),
            reservation.configuredSource==original.streamSource,
            original.manualManifest?.bvid==movie.bvid,original.manualManifest?.cid==cid,
            let requested=MacRenditionKey(original.variant) else{throw CatalogError.changedScope}
        let auth=snapshot(),key=startupKey(movie,auth:auth)
        let fence:@MainActor @Sendable ()->Bool = {[weak self] in
            self?.isPlayURLRequestCurrent(movie,auth:auth,key:key)==true
                && self?.isCurrentSelection(original)==true && cdnConfiguration.permits(.current())
                && ownerIsCurrent()
        }
        try Task.checkCancellation()
        guard fence(),let proofScope=MPVExhaustedAudioLaneRecovery.OriginScope(bvid:movie.bvid,cid:cid,
            accountMID:auth.accountMID,credentialVersion:auth.version,networkGeneration:key.scope.network.networkGeneration,
            configured:key.scope.streamSource,authenticated:auth.isLoggedIn),proofScope==reservation.originScope
        else{throw CatalogError.changedScope}
        let lane=reservation.lane
        var query=BiliSharedPlayURLQuery.standard(bvid:movie.bvid,cid:cid,qn:requested.quality,
            streamSource:lane.source,codecPreference:.automatic,tryLook:false)
        if lane.requiresWBI {
            let keys=try await wbi(auth,purpose:.playback,extraFence:fence)
            try Task.checkCancellation();guard fence() else{throw CatalogError.changedScope}
            query=WBISigner.sign(query,keys:keys)
        }
        let raw=try await get(lane.path,query,PlayURLData.self,auth:auth,purpose:.playback,
            referer:"https://www.bilibili.com/video/\(BiliVideoID.canonicalPlayableID(movie.bvid))",
            userAgent:BiliSharedPlayURLQuery.userAgent(for:lane.source),extraFence:fence).0
        try Task.checkCancellation();guard fence() else{throw CatalogError.changedScope}
        let known=MPVExternalAudioHostAvoidance.shared.confirmedTransportFailedHosts(scope:key.scope.network)
            .union(currentLiveProbeEvidence().failedHosts)
        let soft=MPVExternalAudioHostAvoidance.shared.softAvoidedHosts(scope:key.scope.network)
        guard let selection=MPVExhaustedAudioLaneRecovery.selection(data:raw,previous:original.variant,reservation:reservation,
              scope:key.scope.network,knownFailedHosts:known,softDemotedHosts:soft,
              preferredVideoHost:preferredAudioVideoHost,prefersBackupAudioURL:key.scope.backupAudio,
              isCellularNetwork:key.scope.isCellularNetwork,network:key.scope.networkSelection) else{throw CatalogError.unsupported}
        let expiry=PlayURLMediaExpiration.expirationDate(for:selection.data,storedAt:Date(),fallbackTTL:StartupSpeculationPolicy.readyTTL)
        let manifest=MacRenditionManifest(bvid:movie.bvid,cid:cid,data:selection.data,expiresAt:expiry,
            backup:key.scope.backupAudio,cellular:key.scope.isCellularNetwork)
        guard PlayURLMediaExpiration.isReusable(expirationDate:expiry),
            let base=MacDeclaredPlaybackPlan.resolve(data:selection.data,scope:key.scope.network,
                credentialVersion:auth.version,accountMID:auth.accountMID,codec:.init(codecOrder:[requested.codec]),
                preferredQuality:requested.quality,requiresHardwareDecode:key.scope.requiresHardwareDecode,
                prefersBackupAudioURL:key.scope.backupAudio,isCellularNetwork:key.scope.isCellularNetwork,
                exactRendition:requested,networkSelection:key.scope.networkSelection,streamSource:key.scope.streamSource,
                probeEvidence:currentLiveProbeEvidence(),preferredAudioVideoHost:preferredAudioVideoHost),
            MPVExhaustedAudioLaneRecovery.preservesVideo(base.variant,previous:original.variant),
            base.audioCandidates.contains(selection.firstAudioURL),
            let selected=base.retaining(manifest).replacingRecoveryAudio(stream:selection.audio,
                candidates:.init(runnableURLs:([selection.firstAudioURL]+base.audioCandidates).removingDuplicates(),
                    knownFailedURLs:base.knownFailedAudioCandidates),excluded:reservation.failedURLs,compatibility:true)
        else{throw CatalogError.unsupported}
        return selected
    }

    /// Pure planning can also prepare a compatible prefix while an owned fresh
    /// same-spec attempt is pending. Only the exhaustion-gated media owner may
    /// commit this plan. No network, PlayURL refresh, or active video mutation here.
    func compatibilityAudioRecoveryPlan(movie:Movie,cid:Int,original:MacDeclaredPlaybackPlan,
        excludedAudioURLs:Set<URL>,cdnConfiguration:MacAudioRecoveryCDNConfiguration,
        excludedSpecs:Set<MPVAudioCompatibilityPolicy.SpecKey>=[],allowSecond:Bool=false,preferredAudioVideoHost:String?=nil,
        reportEligibility:((String)->Void)?=nil)->MacDeclaredPlaybackPlan? {
        guard (!original.usesAudioCompatibilityFallback || original.audioContinuitySettings != nil || allowSecond),isCurrentSelection(original),let source=original.manualManifest,
              source.bvid==movie.bvid,source.cid==cid,let failed=original.variant.audioStream,
              let requested=MacRenditionKey(original.variant) else{return nil}
        return compatibilityAudioPlan(source:source,videoPlan:original,failed:failed,requested:requested,
            excluded:excludedAudioURLs,cdnConfiguration:cdnConfiguration,preferredAudioVideoHost:preferredAudioVideoHost,
            excludedSpecs:excludedSpecs,allowSecond:allowSecond,reportEligibility:reportEligibility)
    }

    private func compatibilityAudioPlan(source:MacRenditionManifest,videoPlan:MacDeclaredPlaybackPlan,failed:DASHStream,
        requested:MacRenditionKey,excluded:Set<URL>,cdnConfiguration:MacAudioRecoveryCDNConfiguration,
        preferredAudioVideoHost:String?=nil,excludedSpecs:Set<MPVAudioCompatibilityPolicy.SpecKey>=[],
        allowSecond:Bool=false,reportEligibility:((String)->Void)?=nil)->MacDeclaredPlaybackPlan? {
        guard isCurrentSelection(videoPlan),cdnConfiguration.permits(.current()),MacRenditionKey(videoPlan.variant)==requested,
              PlayURLMediaExpiration.isReusable(expirationDate:source.expiresAt) else{return nil}
        let scope=videoPlan.scope
        let knownFailed=MPVExternalAudioHostAvoidance.shared.confirmedTransportFailedHosts(scope:scope)
        let soft=MPVExternalAudioHostAvoidance.shared.softAvoidedHosts(scope:scope)
        let videoHost=preferredAudioVideoHost ?? videoPlan.variant.videoURL?.host
        guard let candidate=MPVAudioCompatibilityPolicy.candidate(in:source.data,excluding:failed,scope:scope,
            knownFailedHosts:knownFailed,softDemotedHosts:soft,preferredVideoHost:videoHost,
            prefersBackupAudioURL:source.backup,isCellularNetwork:source.cellular,excludeBiliMCDN:videoPlan.networkSelection.excludeBiliMCDN,
            excludedExactURLs:excluded,excludedSpecs:excludedSpecs,requireDisjointFailedAddresses:allowSecond,reportEligibility:reportEligibility),
            !MPVAudioCompatibilityPolicy.sameSpec(candidate.stream,failed) else{return nil}
        let plan=MPVDeclaredAudioCandidatePlanner.plan(selectedStream:candidate.stream,selectedURL:candidate.url,
            advertised:[candidate.stream],isAutomaticSelection:true,scope:scope,knownFailedHosts:knownFailed,
            softDemotedHosts:soft,preferredHealthyVideoHost:videoHost,prefersBackupAudioURL:source.backup,hint:currentLiveProbeEvidence().hint,isCellularNetwork:source.cellular,excludeBiliMCDN:videoPlan.networkSelection.excludeBiliMCDN,allowSameOriginEstgMirrorAcceleration:videoPlan.networkSelection.allowSameOriginEstgMirrorAcceleration)
        return videoPlan.replacingRecoveryAudio(stream:candidate.stream,candidates:plan,excluded:excluded,compatibility:true)
    }
    func isCurrent(_ plan:MacDeclaredPlaybackPlan)->Bool{
        let auth=snapshot(), current=PlaybackCDNRouteHealthScope.current()
        // A probe-family preference is not a change to the active media socket.
        // Existing media still terminates on real account/network transitions.
        return auth.version==plan.credentialVersion && auth.accountMID==plan.accountMID
            && plan.scope.networkGeneration==current.networkGeneration && plan.scope.networkClass==current.networkClass
    }
    func isCurrentSelection(_ plan:MacDeclaredPlaybackPlan)->Bool{
        isCurrent(plan) && plan.scope.isCurrent() && plan.networkSelection == .current(defaults:referenceAuthority.defaults)
            && plan.streamSource == .stored(in:referenceAuthority.defaults)
    }
    /// Call synchronously on a settings edit; no requests, no active playback restart.
    func setPlaybackCDNPreference(_ preference:PlaybackCDNPreference){
        guard SharedDeclaredPlaybackNetworkSelection.supportsMacSelection(preference),
            SharedDeclaredPlaybackNetworkSelection.current().preference != preference else{return}
        UserDefaults.standard.set(preference.rawValue,forKey:SharedDeclaredPlaybackNetworkSelection.storageKey)
        cancelStartupWarmup();retireLiveCDNProbe(invalidateEvidence:true)
    }
    func setRegionalCDNPreference(_ preference:PlaybackCDNRegionalPreference,for lane:PlaybackCDNRegionalPreference.NetworkLane){
        guard PlaybackCDNRegionalPreference.stored(for:lane) != preference else{return}
        preference.save(for:lane)
        if lane == .current(isCellularNetwork:CellularBiliTrafficCompatibility.currentState.isCellularNetwork),
           SharedDeclaredPlaybackNetworkSelection.current().isAutomatic {
            // New startup selection owns the new preference. Real route
            // evidence from this network remains valid and outranks region.
            cancelStartupWarmup()
        }
    }
    func setExcludeBiliMCDN(_ enabled:Bool){
        guard SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN() != enabled else{return}
        UserDefaults.standard.set(enabled,forKey:SharedDeclaredPlaybackNetworkSelection.excludeBiliMCDNStorageKey)
        cancelStartupWarmup();retireLiveCDNProbe(invalidateEvidence:true)
    }
    func setAllowSameOriginEstgMirrorAcceleration(_ enabled:Bool){
        guard SharedDeclaredPlaybackNetworkSelection.allowsSameOriginEstgMirrorAcceleration() != enabled else{return}
        UserDefaults.standard.set(enabled,forKey:SharedDeclaredPlaybackNetworkSelection.sameOriginEstgMirrorStorageKey)
        cancelStartupWarmup()
    }
    func setPlaybackNetworkAddressFamilyPreference(_ preference:PlaybackNetworkAddressFamilyPreference){
        guard SharedDeclaredPlaybackNetworkSelection.current().protocolFamily != preference.rawValue else{return}
        UserDefaults.standard.set(preference.rawValue,forKey:SharedDeclaredPlaybackNetworkSelection.protocolStorageKey)
        PlaybackCDNRouteHealthScope.invalidateAddressFamilyCache()
        cancelStartupWarmup();retireLiveCDNProbe(invalidateEvidence:true)
    }
    private func context(for auth:BiliAccountCredentialSnapshot,purpose:BiliAccountPurpose)throws->DesktopCredentialEpoch{
        try Task.checkCancellation()
        let policy=referenceAuthority.accountPolicy()
        let expected=BiliRequestAccountScope(purpose:purpose,credential:auth,
            multiAccountEnabled:policy.multiAccountEnabled,guestModeEnabled:policy.guestModeEnabled)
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
    private func send(_ req:URLRequest,epoch:DesktopCredentialEpoch,extraFence:(@MainActor @Sendable ()->Bool)?=nil,
        onRequestStarted:(@MainActor @Sendable ()->Void)?=nil,
        onNetworkWindow:(@Sendable (Double,Double)->Void)?=nil) async throws->(Data,URLResponse){
        let cancellation=DesktopRequestCancellation()
        let taskID=UUID()
        defer{epoch.remove(taskID)}
        return try await withTaskCancellationHandler{
            try await withCheckedThrowingContinuation{ (continuation:CheckedContinuation<(Data,URLResponse),Error>) in
                do{
                    try validate(epoch)
                    guard extraFence?() ?? true else{throw CatalogError.changedScope}
                }catch{continuation.resume(throwing:error);return}
                let networkStartBox=OSAllocatedUnfairLock<Double?>(initialState:nil)
                let task=session.dataTask(with:req){data,response,error in
                    let networkEnd=CACurrentMediaTime()
                    if let start=networkStartBox.withLock({$0}) {
                        onNetworkWindow?(start,networkEnd)
                    }
                    if let error{continuation.resume(throwing:error)}
                    else if let data,let response{continuation.resume(returning:(data,response))}
                    else{continuation.resume(throwing:CatalogError.unavailable)}
                }
                epoch.add(task,id:taskID)
                networkStartBox.withLock{$0=CACurrentMediaTime()}
                cancellation.start(task)
                onRequestStarted?()
            }
        }onCancel:{cancellation.cancel()}
    }
    /// The protected Catalog API request construction is identical whether the
    /// current actor or the exact startup owner runs the transport.
    private func protectedGETRequest(_ route:String,_ params:[String:String],auth:BiliAccountCredentialSnapshot,purpose:BiliAccountPurpose,
        base:URL?=nil,anonymous:Bool=false,referer:String?=nil,userAgent:String?=nil,
        appRecommendHeaders:[String:String]=[:]) throws ->URLRequest {
        let url=try BiliContentEndpoint.resolvedURL(base:base ?? apiBase,path:route,query:params)
        let appRecommendation=base==appRecommendBase && route==BiliAppRecommendRequestPolicy.path && purpose == .main
        guard url.scheme=="https",["api.bilibili.com","passport.bilibili.com"].contains(url.host ?? "") ||
            (appRecommendation && url.host=="app.bilibili.com"),
            appRecommendHeaders.isEmpty || appRecommendation else{throw CatalogError.rejected}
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
        if appRecommendation {
            for (name,value) in appRecommendHeaders{req.setValue(value,forHTTPHeaderField:name)}
            req.setValue("no-cache",forHTTPHeaderField:"Cache-Control")
            req.setValue("no-cache",forHTTPHeaderField:"Pragma")
        }
        return req
    }
    private static let offMainDecodeByteThreshold = 8_192

    private nonisolated struct DecodedTransferBox<Value>: @unchecked Sendable {
        let value: Value
    }

    private nonisolated static func decodeOffMainIfLarge<Payload: Decodable>(
        _ type: Payload.Type, from bytes: Data
    ) async throws -> Payload {
        if bytes.count < offMainDecodeByteThreshold {
            return try JSONDecoder.bili.decode(type, from: bytes)
        }
        return try await Task.detached(priority: .userInitiated) {
            DecodedTransferBox(value: try JSONDecoder.bili.decode(type, from: bytes))
        }.value.value
    }

    private func get<T:Decodable>(_ route:String,_ params:[String:String],_:T.Type,auth:BiliAccountCredentialSnapshot,purpose:BiliAccountPurpose,
            base:URL?=nil,anonymous:Bool=false,allowGuestNav:Bool=false,emptyPayload:T?=nil,
            referer:String?=nil,userAgent:String?=nil,
            appRecommendHeaders:[String:String]=[:],extraFence:(@MainActor @Sendable ()->Bool)?=nil,
            onRequestStarted:(@MainActor @Sendable ()->Void)?=nil,
            demandDetailObserver:MacDemandDetailObserver?=nil,
            onNetworkWindow:(@Sendable (Double,Double)->Void)?=nil) async throws -> (T,HTTPURLResponse){
        let req=try protectedGETRequest(route,params,auth:auth,purpose:purpose,base:base,anonymous:anonymous,
            referer:referer,userAgent:userAgent,appRecommendHeaders:appRecommendHeaders)
        let epoch=try context(for:auth,purpose:purpose)
        #if DEBUG
        demandDetailObserver?(.requestBuilt,CACurrentMediaTime())
        #endif
        await synchronizeRiskEpoch()
        #if DEBUG
        demandDetailObserver?(.riskEpochSynced,CACurrentMediaTime())
        #endif
        let fence=await risk.checkCooldownAndEpoch(for:req)
        #if DEBUG
        demandDetailObserver?(.cooldownReturned,CACurrentMediaTime())
        #endif
        try validate(epoch)
        guard extraFence?() ?? true else{throw CatalogError.changedScope}
        if fence.decision.isCoolingDown{throw BiliAPIError.api(code:fence.decision.reasonCode,message:"接口冷却中，请稍后重试。")}
        let (bytes,response)=try await send(req,epoch:epoch,extraFence:extraFence,onRequestStarted:onRequestStarted,onNetworkWindow:onNetworkWindow)
        try validate(epoch)
        guard extraFence?() ?? true else{throw CatalogError.changedScope}
        guard let http=response as? HTTPURLResponse else{throw CatalogError.unavailable}
        await risk.recordHTTPResponse(http,for:req,expectedEpoch:fence.epoch)
        try validate(epoch)
        guard extraFence?() ?? true else{throw CatalogError.changedScope}
        guard http.statusCode==200 else{throw BiliAPIError.api(code:http.statusCode,message:nil)}
        let envelope=try await Self.decodeOffMainIfLarge(BiliResponse<T>.self,from:bytes)
        try validate(epoch)
        guard extraFence?() ?? true else{throw CatalogError.changedScope}
        if allowGuestNav,route=="/x/web-interface/nav",!auth.isLoggedIn,envelope.code == -101,let payload=envelope.payload {return(payload,http)}
        if envelope.code==0,envelope.payload==nil,let emptyPayload{return(emptyPayload,http)}
        return (try envelope.unwrap(),http)
    }
    /// Literal protected WBI transport, now also used for the authoritative
    /// explicit-link /view GET. It owns one task, rejects stale scope before
    /// socket resume and after bytes/decoding, and applies the existing risk
    /// tracker before request and after response. No independent retry policy.
    nonisolated private static func readProtectedOffMain<Payload:Decodable & Sendable>(_ type:Payload.Type,
        request:URLRequest,session:URLSession,epoch:DesktopCredentialEpoch,risk:BiliAPIRiskControl,
        ownerCurrent:@escaping @Sendable ()->Bool,onNetworkWindow:(@Sendable (Double,Double)->Void)?=nil)
        async throws ->(payload:Payload,response:HTTPURLResponse,decodedAt:Double) {
        try Task.checkCancellation()
        guard ownerCurrent() else{throw CatalogError.changedScope}
        let fence=await risk.checkCooldownAndEpoch(for:request)
        try Task.checkCancellation()
        guard ownerCurrent() else{throw CatalogError.changedScope}
        if fence.decision.isCoolingDown {
            throw BiliAPIError.api(code:fence.decision.reasonCode,message:"接口冷却中，请稍后重试。")
        }
        let cancellation=DesktopRequestCancellation()
        let taskID=UUID()
        defer{epoch.remove(taskID)}
        let (bytes,response):(Data,URLResponse)=try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let resumed=OSAllocatedUnfairLock(initialState:false)
                let finish:@Sendable (Result<(Data,URLResponse),Error>)->Void = { outcome in
                    guard resumed.withLock({done in guard !done else{return false};done=true;return true}) else{return}
                    continuation.resume(with:outcome)
                }
                guard ownerCurrent() else{finish(.failure(CatalogError.changedScope));return}
                let networkStartBox=OSAllocatedUnfairLock<Double?>(initialState:nil)
                let dataTask=session.dataTask(with:request){data,response,error in
                    let networkEnd=CACurrentMediaTime()
                    if let start=networkStartBox.withLock({$0}) {
                        onNetworkWindow?(start,networkEnd)
                    }
                    if let error{finish(.failure(error))}
                    else if let data,let response{finish(.success((data,response)))}
                    else{finish(.failure(CatalogError.unavailable))}
                }
                guard ownerCurrent(),epoch.addIfLive(dataTask,id:taskID) else{
                    dataTask.cancel();finish(.failure(CatalogError.changedScope));return
                }
                networkStartBox.withLock{$0=CACurrentMediaTime()}
                cancellation.start(dataTask)
            }
        } onCancel: { cancellation.cancel() }
        try Task.checkCancellation()
        guard ownerCurrent() else{throw CatalogError.changedScope}
        guard let http=response as? HTTPURLResponse else{throw CatalogError.unavailable}
        await risk.recordHTTPResponse(http,for:request,expectedEpoch:fence.epoch)
        try Task.checkCancellation()
        guard ownerCurrent() else{throw CatalogError.changedScope}
        guard http.statusCode==200 else{throw BiliAPIError.api(code:http.statusCode,message:nil)}
        let envelope=try JSONDecoder.bili.decode(BiliResponse<Payload>.self,from:bytes)
        let value=try envelope.unwrap()
        let decodedAt=CACurrentMediaTime()
        try Task.checkCancellation()
        guard ownerCurrent() else{throw CatalogError.changedScope}
        return (value,http,decodedAt)
    }

    private func resolveSearchDetailOffMain(_ query:[String:String],auth:BiliAccountCredentialSnapshot,
        expectedScope:StartupWarmScope,expectedQuality:Int,referenceOwner:SharedReferenceOwnerAuthority?,
        onNetworkWindow:@escaping @Sendable (Double,Double)->Void) async throws ->(item:VideoItem,decodedAt:Double,actorReturnedAt:Double) {
        let request=try protectedGETRequest(BiliContentEndpoint.detailPath,query,auth:auth,purpose:.playback)
        let epoch=try context(for:auth,purpose:.playback)
        scheduleRiskEpochSync()
        let pendingRiskSync=riskEpochSyncTask
        let account=self.account,authority=referenceAuthority,session=self.session,risk=self.risk
        let ownerCurrent:@Sendable ()->Bool={
            guard !epoch.isRetired,referenceOwner?.isLive ?? true else{return false}
            let policy=authority.accountPolicy()
            let live=account.requestAccountScope(for:.playback,multiAccountEnabled:policy.multiAccountEnabled,
                guestModeEnabled:policy.guestModeEnabled)
            guard live==epoch.scope,live.credential==auth else{return false}
            // A typed confirmed reference owner includes the startup scope.
            // Older/native search callers still own cancellation and exact
            // playback credential; they retain the existing ability to use
            // verified metadata after a network/profile change (but never an
            // old raw WBI or the old startup receipt).
            if referenceOwner != nil {
                let current=Self.buildStartupKey(bvid:"",auth:auth,authority:authority)
                return current.scope==expectedScope && current.preferredQuality==expectedQuality
            }
            return true
        }
        guard ownerCurrent() else{throw CatalogError.changedScope}
        let task=Task.detached(priority:PlaybackEntryIntent.confirmedDemand.priority) {
            if let pendingRiskSync {_ = await pendingRiskSync.value}
            return try await Self.readProtectedOffMain(VideoItem.self,request:request,session:session,epoch:epoch,risk:risk,
                ownerCurrent:ownerCurrent,onNetworkWindow:onNetworkWindow)
        }
        let read=try await withTaskCancellationHandler {try await task.value} onCancel:{task.cancel()}
        let actorReturnedAt=CACurrentMediaTime()
        try validate(epoch)
        guard ownerCurrent() else{throw CatalogError.changedScope}
        return (read.payload,read.decodedAt,actorReturnedAt)
    }
    /// Same signed metadata endpoint and DTO as iOS. All credential-bearing traffic
    /// stays on the existing protected API path, never the returned subtitle/mask URLs.
    func fetchVideoShot(bvid: String, cid: Int, auth: BiliAccountCredentialSnapshot,
        scope: PlaybackCDNRouteHealthScope) async throws -> VideoShotMetadata {
        let purpose = BiliRequestAccountUse.commentWeb.purpose
        let request = try VideoShotRequest.query(bvid: bvid, cid: cid)
        func validate() throws {
            try Task.checkCancellation()
            guard snapshot(purpose) == auth, scope.isCurrent() else { throw CatalogError.changedScope }
        }
        try validate()
        let (metadata, _) = try await get(VideoShotRequest.path, request.query, VideoShotMetadata.self,
            auth: auth, purpose: purpose, referer: request.referer)
        try validate()
        guard metadata.isUsable else { throw BiliAPIError.missingPayload }
        return metadata
    }
    func fetchVideoSupplemental(aid:Int?,cid:Int,bvid:String?,auth:BiliAccountCredentialSnapshot,
        scope:PlaybackCDNRouteHealthScope) async throws -> VideoPlayerSupplementalInfo {
        let purpose=BiliRequestAccountUse.commentWeb.purpose
        let query=try VideoSupplementalRequest.query(aid:aid,cid:cid,bvid:bvid)
        func validate()throws{
            try Task.checkCancellation()
            guard snapshot(purpose)==auth,scope.isCurrent() else{throw CatalogError.changedScope}
        }
        try validate()
        let keys=try await wbi(auth,purpose:purpose)
        try validate()
        let (value,_)=try await get(VideoSupplementalRequest.path,WBISigner.sign(query,keys:keys),
            VideoPlayerSubtitlePayload.self,auth:auth,purpose:purpose)
        try validate()
        return VideoSupplementalRequest.payload(value)
    }
    private func playableVideos(_ videos:[VideoItem])->[VideoItem]{
        var seen=Set<String>();return videos.filter{Self.watchPage(Movie($0)) != nil && seen.insert($0.bvid).inserted}
    }
    private func movies(_ videos:[VideoItem])->[Movie]{playableVideos(videos).map(Movie.init)}
    func popular(page:Int=1,expectedAuth:BiliAccountCredentialSnapshot?=nil) async throws->[Movie]{
        let auth=expectedAuth ?? snapshot(.main)
        let (data,_)=try await get(BiliContentEndpoint.popularPath,BiliContentEndpoint.popularQuery(page:page),BiliPage<VideoItem>.self,auth:auth,purpose:.main)
        return movies(data.list ?? [])
    }
    struct RecommendationPage:Sendable {
        let videos:[VideoItem]
        let actualSource:HomeRecommendFeedSourcePreference
        let cursor:BiliAppRecommendCursor
    }
    /// Each WindowState owns its server cursor. A stale/cancelled response cannot
    /// mutate another window or the next recommendation source/account.
    func recommendedPage(index:Int,cursor startingCursor:BiliAppRecommendCursor,
        expectedAuth:BiliAccountCredentialSnapshot,expectedSource:HomeRecommendFeedSourcePreference,
        ownerIsCurrent:@escaping @MainActor @Sendable ()->Bool) async throws->RecommendationPage{
        let purpose=BiliRequestAccountUse.content.purpose,auth=expectedAuth
        let current:@MainActor @Sendable ()->Bool={self.snapshot(purpose)==auth &&
            HomeRecommendFeedSourcePreference.stored(defaults:self.recommendationDefaults)==expectedSource && ownerIsCurrent()}
        guard current(),!Task.isCancelled else{throw CatalogError.changedScope}
        var cursor=startingCursor
        // Global guest mode isn't advertised/activated on Mac until all account
        // consumers support it; never partially apply a privacy setting.
        let credential=BiliAppRecommendRequestPolicy.credentials(auth,guestMode:false)
        if expectedSource == .app {
            if index<=0{cursor.setIndex(nil)}
            let requested=cursor.index(defaulting:index)
            for profile in BiliAppRecommendRequestPolicy.profiles {
                guard current(),!Task.isCancelled else{throw CatalogError.changedScope}
                do{
                    let query=BiliAppRecommendRequestPolicy.query(freshIndex:requested,accessKey:credential.accessKey,
                        limit:nil,profile:profile)
                    let headers=BiliAppRecommendRequestPolicy.headers(cookieHeader:credential.cookie,profile:profile)
                    let (data,_)=try await get(BiliAppRecommendRequestPolicy.path,BiliAppSigner.sign(query,profile:profile),
                        RecommendFeedData.self,auth:auth,purpose:purpose,base:appRecommendBase,
                        referer:"https://www.bilibili.com",userAgent:profile.userAgent,
                        appRecommendHeaders:headers.headers,extraFence:current)
                    guard current(),!Task.isCancelled else{throw CatalogError.changedScope}
                    cursor.setIndex(data.appNextIndexResult(after:requested).value)
                    let videos=playableVideos(data.feedItems.compactMap{$0.asVideoItem()})
                    if !videos.isEmpty {
                        NSLog("Cilicili recommendation requested=app actual=app profile=%@ count=%d",profile.displayName,videos.count)
                        return .init(videos:videos,actualSource:.app,cursor:cursor)
                    }
                }catch{
                    guard current(),BiliAppRecommendRequestPolicy.mayFallback(after:error) else{throw error}
                }
            }
        }
        let webIndex=expectedSource == .app ? cursor.nextFallbackWebIndex(for:index):index
        guard current(),!Task.isCancelled else{throw CatalogError.changedScope}
        let keys=try await wbi(auth,purpose:purpose)
        guard current(),!Task.isCancelled else{throw CatalogError.changedScope}
        let (data,_)=try await get(BiliContentEndpoint.recommendPath,
            WBISigner.sign(BiliContentEndpoint.recommendQuery(freshIndex:webIndex,pageSize:20),keys:keys),
            RecommendFeedData.self,auth:auth,purpose:purpose,extraFence:current)
        guard current(),!Task.isCancelled else{throw CatalogError.changedScope}
        let videos=playableVideos(data.feedItems.compactMap{$0.asVideoItem()})
        NSLog("Cilicili recommendation requested=%@ actual=web count=%d",expectedSource.rawValue,videos.count)
        return .init(videos:videos,actualSource:.web,cursor:cursor)
    }
    func recommendedVideos(index:Int=0,expectedAuth:BiliAccountCredentialSnapshot?=nil) async throws->[VideoItem]{
        try await recommendedPage(index:index,cursor:.init(),expectedAuth:expectedAuth ?? snapshot(.main),
            expectedSource:HomeRecommendFeedSourcePreference.stored(defaults:recommendationDefaults),ownerIsCurrent:{true}).videos
    }
    func recommended(index:Int=0) async throws->[Movie]{
        try await recommendedVideos(index:index).map(Movie.init)
    }
    // A web fallback is not stored under an app source key.
    func recommendationSnapshotContext(expectedAuth:BiliAccountCredentialSnapshot?=nil,
        expectedSource:HomeRecommendFeedSourcePreference?=nil)->HomeFeedSnapshotContext?{
        let current=snapshot(BiliRequestAccountUse.content.purpose)
        let source=HomeRecommendFeedSourcePreference.stored(defaults:recommendationDefaults)
        guard expectedAuth==nil || expectedAuth==current, current.isLoggedIn==account.isLoggedIn,
            expectedSource==nil || expectedSource==source else{return nil}
        let identity=account.recommendCacheIdentityKey(guestModeEnabled:false)
        guard RecommendationSnapshotIdentity.mayPersist(guestModeEnabled:false,key:identity) else{return nil}
        return HomeFeedSnapshotContext(mode:.recommend,guestModeEnabled:false,recommendSource:source,
            accountIdentityKey:identity)
    }
    func searchVideos(_ keyword:String,page:Int=1,expectedAuth:BiliAccountCredentialSnapshot?=nil) async throws->[VideoItem]{
        let purpose=BiliRequestAccountUse.content.purpose,auth=expectedAuth ?? snapshot(purpose);let keys=try await wbi(auth,purpose:purpose)
        let (data,_)=try await get(BiliContentEndpoint.searchPath,WBISigner.sign(BiliContentEndpoint.searchQuery(keyword:keyword,searchType:"video",page:page,order:nil),keys:keys),SearchTypeData<SearchVideoItem>.self,auth:auth,purpose:purpose)
        return playableVideos((data.result ?? []).map{$0.asVideoItem()})
    }
    func search(_ keyword:String,page:Int=1) async throws->[Movie]{
        let videos=try await searchVideos(keyword,page:page)
        return VideoRecommendationFilter.filteredSearch(videos,
            blocksChargingVideos:VideoRecommendationFilterConfiguration.stored().blocksChargingVideos).map(Movie.init)
    }
    #if os(macOS)
    func followingPage(number:Int,auth:BiliAccountCredentialSnapshot) async throws -> MacFollowingPage {
        #if DEBUG
        if MacDynamicRailFixture.enabled { return MacDynamicRailFixture.page(number) }
        #endif
        guard let query=BiliContentEndpoint.dynamicFollowingsQuery(isLoggedIn:auth.isLoggedIn,
            accountMID:auth.accountMID,page:number) else { throw BiliAPIError.missingSESSDATA }
        return try await get(BiliContentEndpoint.dynamicFollowingsPath,query,MacFollowingPage.self,
            auth:auth,purpose:BiliRequestAccountUse.dynamic.purpose).0
    }
    #endif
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
        let query = try CommentWebRequest.mainQuery(oid: target.oid, type: target.type, cursor: cursor, sort: sort)
        return try await get(CommentWebRequest.mainPath, query, MacCommentPage.self,
            auth: auth, purpose: .interaction, emptyPayload: MacCommentPage()).0
    }
    func commentBatch(target: MacCommentTarget, sort: CommentSort, cursor: String?,
        existingIDs: Set<Int>, expectedAuth: BiliAccountCredentialSnapshot)
        async throws -> (items: [MacCommentPreview], next: String?, inputDisabled: Bool, needsContinue: Bool) {
        let policy = CommentFilterStorage.stored()
        var current = cursor ?? ""
        var remaining = CommentRootPaginationPolicy.emptyPageSkipLimit
        var inputDisabled = false
        var visited: Set<String> = [current]
        while true {
            try Task.checkCancellation()
            guard snapshot(.interaction) == expectedAuth else { throw CatalogError.changedScope }
            let page = try await commentsPage(target: target, sort: sort, cursor: current, expectedAuth: expectedAuth)
                .withPolicy(policy)
            try Task.checkCancellation()
            guard snapshot(.interaction) == expectedAuth else { throw CatalogError.changedScope }
            inputDisabled = inputDisabled || page.inputDisabled
            let added = page.items(isInitialPage: current.isEmpty).filter { !existingIDs.contains($0.id) }
            let next = page.nextOffset.flatMap { visited.contains($0) ? nil : $0 }
            if CommentRootPaginationPolicy.shouldSkipEmptyPage(didAppend: !added.isEmpty,
                isEnd: next == nil, next: next ?? "", previous: current, remaining: remaining), let next {
                current = next; visited.insert(next); remaining -= 1
                continue
            }
            return (added, next, inputDisabled, added.isEmpty && next != nil)
        }
    }
    func comments(aid: Int, hot: Bool, expectedAuth: BiliAccountCredentialSnapshot? = nil) async throws -> [MacCommentPreview] {
        try await commentsPage(aid: aid, sort: hot ? .hot : .time, expectedAuth: expectedAuth).items
    }

    func commentReplies(aid: Int, rootID: Int, page: Int, sort: CommentSort,
                        expectedAuth: BiliAccountCredentialSnapshot) async throws -> MacCommentPage {
        guard let target = MacCommentTarget.video(aid) else { throw CatalogError.rejected }
        return try await commentReplies(target: target, rootID: rootID, page: page, sort: sort, expectedAuth: expectedAuth)
    }
    func commentReplies(target: MacCommentTarget, rootID: Int, page: Int, sort: CommentSort,
                        expectedAuth: BiliAccountCredentialSnapshot) async throws -> MacCommentPage {
        try Task.checkCancellation()
        guard rootID > 0, page > 0 else { throw CatalogError.rejected }
        let query = CommentWebRequest.repliesQuery(oid: target.oid, type: target.type, root: rootID, page: page, sort: sort)
        return try await get(CommentWebRequest.repliesPath, query, MacCommentPage.self,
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

    func addToWatchLater(aid: Int?, bvid: String?, expectedAuth auth: BiliAccountCredentialSnapshot) async throws {
        var body: [String: String] = ["cross_domain": "true", "source": "web_normal"]
        if let aid, aid > 0 {
            body["aid"] = String(aid)
        } else if let trimmed = bvid?.trimmedNil {
            body["bvid"] = trimmed
        } else {
            throw CatalogError.rejected
        }
        try await postInteraction("/x/v2/history/toview/add", body, EmptyBiliPayload.self, auth: auth).checkCode()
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
        await synchronizeRiskEpoch()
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
        let decoded = try await Self.decodeOffMainIfLarge(BiliResponse<T>.self, from: bytes)
        try validate(epoch)
        return decoded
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
    private func wbi(_ auth:BiliAccountCredentialSnapshot,purpose:BiliAccountPurpose,forcesNetworkRefresh:Bool=false,
        extraFence:(@MainActor @Sendable ()->Bool)?=nil) async throws->WBIKeys{
        try Task.checkCancellation();guard extraFence?() ?? true else{throw CatalogError.changedScope}
        let epoch=try context(for:auth,purpose:purpose)
        if !forcesNetworkRefresh,let keys=epoch.signingKeys,let date=epoch.keysDate,WBISigner.isKeyFresh(storedAt:date){return keys}
        let scopeKey=MacPersistedWBIKeyStore.accountScopeKey(isLoggedIn:auth.isLoggedIn,accountMID:auth.accountMID)
        if !forcesNetworkRefresh, (!auth.isLoggedIn || (auth.accountMID ?? 0) > 0), let persisted=MacPersistedWBIKeyStore.load(accountScopeKey:scopeKey,userDefaults:referenceAuthority.defaults){
            epoch.signingKeys=persisted.keys;epoch.keysDate=persisted.storedAt
            return persisted.keys
        }
        let (nav,_)=try await get("/x/web-interface/nav",[:],NavUserInfo.self,auth:auth,purpose:purpose,allowGuestNav:true,extraFence:extraFence)
        try validate(epoch);guard extraFence?() ?? true else{throw CatalogError.changedScope}
        guard let image=nav.wbiImg else{throw BiliAPIError.missingPayload}
        let img=URL(string:image.imgURL)?.deletingPathExtension().lastPathComponent ?? ""
        let sub=URL(string:image.subURL)?.deletingPathExtension().lastPathComponent ?? ""
        guard img.count==32,sub.count==32 else{throw BiliAPIError.missingPayload}
        let keys=WBIKeys(imgKey:img,subKey:sub)
        let now=Date()
        try validate(epoch);epoch.signingKeys=keys;epoch.keysDate=now
        if !auth.isLoggedIn || (auth.accountMID ?? 0) > 0 { MacPersistedWBIKeyStore.save(keys:keys,storedAt:now,accountScopeKey:scopeKey,userDefaults:referenceAuthority.defaults) }
        return keys
    }
    /// Same five-second risk refresh budget as the existing mobile WBI policy.
    /// Account epoch ownership prevents a new fallback lane from refreshing keys
    /// repeatedly or retrying a denial under a different role.
    private func refreshPlaybackWBIKeysAfterRiskControl(_ auth:BiliAccountCredentialSnapshot,
        fence:@escaping @MainActor @Sendable ()->Bool) async throws->WBIKeys{
        let owner=try context(for:auth,purpose:.playback)
        await synchronizeRiskEpoch()
        let riskEpoch=await risk.currentEpoch
        try validate(owner);guard fence() else{throw CatalogError.changedScope}
        let now=Date()
        guard SharedWBIRefreshPolicy.canRefresh(epoch:riskEpoch,lastEpoch:owner.lastRiskRefreshEpoch,
            lastRefresh:owner.lastRiskRefreshAt,now:now) else{
            throw BiliAPIError.api(code:-352,message:"WBI 签名刷新冷却中")
        }
        owner.lastRiskRefreshEpoch=riskEpoch;owner.lastRiskRefreshAt=now
        return try await wbi(auth,purpose:.playback,forcesNetworkRefresh:true,extraFence:fence)
    }
    nonisolated private static func buildStartupWarmScope(auth:BiliAccountCredentialSnapshot,
        authority:SharedReferenceCatalogAuthority)->StartupWarmScope{
        let environment=PlaybackEnvironment.current,defaults=authority.defaults
        let codec=VideoCodecPreference.stored(in:defaults)
        return StartupWarmScope(accountVersion:auth.version,accountMID:auth.accountMID,
            loggedIn:auth.isLoggedIn,purposeEnabled:auth.isPurposeEnabled,
            network:.current(networkClass:environment.networkClass),codec:codec,
            backupAudio:PlaybackAudioURLPolicy.stored(in:defaults),requiresHardwareDecode:PlaybackHardwareDecodePolicy.stored(in:defaults),
            isCellularNetwork:CellularBiliTrafficCompatibility.currentState.isCellularNetwork,
            networkSelection:.current(defaults:defaults),streamSource:.stored(in:defaults),
            fallbackDeadlineEnabled:PlayableFallbackDeadlineExperiment.stored(in:defaults),
            privacyGeneration:authority.accountPolicy().privacyGeneration)
    }
    nonisolated private static func buildStartupKey(bvid:String,auth:BiliAccountCredentialSnapshot,
        authority:SharedReferenceCatalogAuthority)->StartupWarmKey{
        let scope=buildStartupWarmScope(auth:auth,authority:authority)
        let environment=PlaybackEnvironment.current
        return StartupWarmKey(bvid:bvid,cid:nil,page:nil,
            preferredQuality:SharedPlaybackQualityPreference.storedTarget(in:authority.defaults,networkClass:environment.networkClass),
            codecPolicy:scope.codec.rawValue,scope:scope)
    }
    nonisolated static func referenceStartupKeyIsCurrent(bvid:String,auth:BiliAccountCredentialSnapshot,
        key:StartupWarmKey,authority:SharedReferenceCatalogAuthority)->Bool {
        Self.buildStartupKey(bvid:bvid,auth:auth,authority:authority)==key
    }
    private func currentStartupWarmScope(auth:BiliAccountCredentialSnapshot)->StartupWarmScope{
        Self.buildStartupWarmScope(auth:auth,authority:referenceAuthority)
    }
    private func startupKey(_ movie:Movie,auth:BiliAccountCredentialSnapshot)->StartupWarmKey{
        // A package describes the default part. The speculative seed is not the
        // request identity; startupData.cid is validated against authoritative /view before publication.
        Self.buildStartupKey(bvid:movie.bvid,auth:auth,authority:referenceAuthority)
    }
    /// Existing typed broker scope, captured by native pointer/viewport dwell.
    func startupSpeculationIdentity(_ movie:Movie)->StartupWarmKey{
        startupKey(movie,auth:snapshot())
    }
    /// Same literal selection and cached fallback rule used by stream().
    /// Speculative presentation uses the ready response, never a second API
    /// request or an independent mobile rendition planner.
    private func resolveStartupReadyPlan(_ data:StartupData,key:StartupWarmKey,
        auth:BiliAccountCredentialSnapshot,now:Date=Date())->MacDeclaredPlaybackPlan? {
        guard PlayURLMediaExpiration.isReusable(expirationDate:data.expiresAt,now:now) else{return nil}
        let quality=key.preferredQuality ?? SharedPlaybackQualityPreference.defaultPreferred
        return MacDeclaredPlaybackPlan.resolve(data:data.raw,scope:key.scope.network,credentialVersion:auth.version,
            accountMID:auth.accountMID,codec:key.scope.codec,preferredQuality:quality,
            requiresHardwareDecode:key.scope.requiresHardwareDecode,prefersBackupAudioURL:key.scope.backupAudio,
            shouldPreferEfficientVideo:PlaybackEnvironment.current.shouldPreferConservativePlayback,isCellularNetwork:key.scope.isCellularNetwork,
            networkSelection:key.scope.networkSelection,streamSource:key.scope.streamSource,probeEvidence:currentLiveProbeEvidence())
    }
    private func acceptsStartupReadyPlan(_ data:StartupData,plan:MacDeclaredPlaybackPlan,key:StartupWarmKey,movie:Movie)->Bool {
        let quality=key.preferredQuality ?? SharedPlaybackQualityPreference.defaultPreferred
        if plan.variant.satisfiesPreferredQuality(quality){return true}
        guard key.scope.networkSelection.isAutomatic else{return false}
        let projection=data.raw.canonicalVariantProjection(policy:Self.startupProjectionPolicy(for:key))
        guard !projection.shouldRefetchForPreferredQuality(quality),
            let proof=data.raw.verifiedStartupFallback,
            let page=SharedStartupWebpageIdentity.resolve(bvid:movie.bvid,cid:data.cid,
                authoritativeBVID:data.details.bvid,pages:data.details.pages) else{return false}
        return proof.permitsCachedFallback(data:data.raw,bvid:movie.bvid,cid:data.cid,page:page.page,
            requestedQuality:quality,networkGeneration:key.scope.network.networkGeneration,
            cachePlatform:Self.startupProofPlatform(key),requiresHardwareDecode:key.scope.requiresHardwareDecode,
            prefersBackupAudioURL:key.scope.backupAudio,selected:plan.variant,projection:projection,
            excludeBiliMCDN:key.scope.networkSelection.excludeBiliMCDN)
    }
    /// Non-consuming current READY only; the speculative path must neither
    /// join unknown part pending work nor renew, trim, publish or claim cache.
    func speculativePlanReceipt(for movie:Movie,expectedCID:Int?=nil,now:Date=Date())->SharedSpeculativePlaybackPlanReceipt? {
        guard !Task.isCancelled,!movie.isPGC,Self.watchPage(movie) != nil,
              allowsOrdinaryStartupSpeculation(activePlaybackBandwidthConstrained:false,isFocusedOtherPlayback:false) else{return nil}
        let auth=snapshot(),key=startupKey(movie,auth:auth)
        guard key.scope.network.isCurrent(),
              let ready=startupBroker.freshReady(for:key,now:now),ready.retentionClass != .other,
              let order=ready.admissionOrder,ready.value.cid>0,
              ready.value.details.bvid==movie.bvid,ready.value.cid==ready.value.details.cid,
              expectedCID==nil || expectedCID==ready.value.cid,
              movie.aid==nil || ready.value.details.aid==movie.aid,
              ready.value.completedDate==ready.date,ready.value.expiresAt==ready.expiresAt,
              let plan=resolveStartupReadyPlan(ready.value,key:key,auth:auth,now:now),
              acceptsStartupReadyPlan(ready.value,plan:plan,key:key,movie:movie),
              startupKey(movie,auth:snapshot())==key,isCurrentSelection(plan) else{return nil}
        let retained=plan.retaining(.init(bvid:movie.bvid,cid:ready.value.cid,data:ready.value.raw,
            expiresAt:ready.expiresAt,backup:key.scope.backupAudio,cellular:key.scope.isCellularNetwork))
        return .init(key:key,producerID:ready.ownerID,producerOrder:order,movie:movie,cid:ready.value.cid,
            details:ready.value.details,plan:retained,completedDate:ready.date,expiresAt:ready.expiresAt,
            retentionClass:ready.retentionClass,cacheReceipt:ready.receipt(key:key))
    }
    /// Before any speculative native preparation/publication, require that
    /// this exact READY and its current selected plan still exist. The native
    /// presentation owner also supplies its own cancellable eligibility.
    func isCurrentSpeculativeReceipt(_ receipt:SharedSpeculativePlaybackPlanReceipt,now:Date=Date())->Bool {
        guard !Task.isCancelled,startupSpeculationIdentity(receipt.movie)==receipt.key,
              let ready=startupBroker.reopenReady(receipt.cacheReceipt,now:now),
              ready.ownerID==receipt.producerID,ready.admissionOrder==receipt.producerOrder,
              ready.retentionClass==receipt.retentionClass,
              ready.date==receipt.completedDate,ready.expiresAt==receipt.expiresAt,
              ready.value.cid==receipt.cid,ready.value.details.bvid==receipt.movie.bvid,
              let current=speculativePlanReceipt(for:receipt.movie,expectedCID:receipt.cid,now:now) else{return false}
        return receipt.matchesExactSpeculativeReceipt(current)
    }
    /// Nonisolated actual account/key/environment witness for the already
    /// validated READY receipt. The presentation lease separately owns the
    /// broker/viewport admission and retirement. This never grants foreground
    /// native ownership or queries the network.
    func makeSpeculativeSecurityOwner(_ receipt:SharedSpeculativePlaybackPlanReceipt)->(@Sendable ()->Bool)? {
        guard isCurrentSpeculativeReceipt(receipt) else{return nil}
#if os(iOS)
        guard PlaybackEnginePreference.stored(in:referenceAuthority.defaults) == .avPlayer else{return nil}
#endif
        let account=self.account,authority=referenceAuthority,expectedAuth=snapshot()
        let key=receipt.key,bvid=receipt.movie.bvid,expiresAt=receipt.expiresAt,completedDate=receipt.completedDate
        return {
#if os(iOS)
            guard PlaybackEnginePreference.stored(in:authority.defaults) == .avPlayer else{return false}
#endif
            let policy=authority.accountPolicy()
            let current=account.requestAccountScope(for:.playback,multiAccountEnabled:policy.multiAccountEnabled,
                guestModeEnabled:policy.guestModeEnabled).credential
            let now=Date(),environment=PlaybackEnvironment.current
            return current==expectedAuth &&
                DesktopCatalog.referenceStartupKeyIsCurrent(bvid:bvid,auth:current,key:key,authority:authority) &&
                now.timeIntervalSince(completedDate)>=0 && now.timeIntervalSince(completedDate)<=StartupSpeculationPolicy.readyTTL &&
                PlayURLMediaExpiration.isReusable(expirationDate:expiresAt,now:now) &&
                StartupSpeculationPolicy.allowsMetadata(wifi:environment.networkClass == .wifi,
                    lowPower:environment.isLowPowerModeEnabled,thermal:environment.isThermallyConstrained,
                    focusedOther:false,pressureUntil:nil,lowDataMode:environment.isLowDataModeEnabled,now:now)
        }
    }
    /// A single DURL may be prepared only through the actual bounded shared
    /// relay. Never start an unowned AVURLAsset against the signed remote URL.
    func prepareSpeculativeProgressiveRelay(_ receipt:SharedSpeculativePlaybackPlanReceipt,viewportOwnerID:UUID,
        ownerIsCurrent:@escaping @MainActor @Sendable ()->Bool,
        previewSecurityOwner:@escaping @Sendable ()->Bool,
        sessionPool:MPVRelaySharedSessionPool = .shared) async throws->SharedSpeculativeProgressiveRelayLease {
        guard ownerIsCurrent(),previewSecurityOwner(),
              let security=makeSpeculativeSecurityOwner(receipt),
              let scope=MPVStableVideoRangeRelayScope.resolveDeclaredProgressive(plan:receipt.plan,sessionID:UUID().uuidString),
              let selected=scope.approvedURLs.first else{throw CancellationError()}
        // A repeat signal for the same preview is not a second media producer.
        if let existing=progressiveStandbyRelay,existing.isAlive,
           existing.viewportOwnerID==viewportOwnerID,existing.receipt.matchesExactSpeculativeReceipt(receipt) {
            guard existing.allowsPreviewReuse else{retireProgressiveStandbyRelay();throw CancellationError()}
            guard existing.localURL != nil else{throw CancellationError()}
            return existing
        }
        retireProgressiveStandbyRelay()
        let lease=try SharedSpeculativeProgressiveRelayLease(receipt:receipt,viewportOwnerID:viewportOwnerID,
            signedURL:selected,authorization:{security() && previewSecurityOwner()})
        progressiveStandbyRelay=lease
        do {
            try await lease.start(scope:scope,sessionPool:sessionPool)
            guard !Task.isCancelled,progressiveStandbyRelay===lease,lease.isAlive,ownerIsCurrent(),
                  security(),previewSecurityOwner(),isCurrentSpeculativeReceipt(receipt) else{throw CancellationError()}
            return lease
        } catch {
            if progressiveStandbyRelay===lease{progressiveStandbyRelay=nil}
            lease.retire();throw error
        }
    }
    /// Foreground handoff matches the real consumed READY producer, exact
    /// current signed media and owner. Nothing here authorizes a new player.
    func promoteSpeculativeProgressiveRelay(_ lease:SharedSpeculativeProgressiveRelayLease,
        plan:MacDeclaredPlaybackPlan,trace:ReferenceTrace,ownerID:UUID,
        securityOwner:@escaping @Sendable ()->Bool)->Bool {
        guard progressiveStandbyRelay===lease else{return false}
        guard securityOwner(),matchesForegroundSpeculativeReceipt(lease.receipt,plan:plan,trace:trace,ownerID:ownerID),
              SharedReferenceDASHPreparation.progressiveDeclaredURL(lease.signedURL,plan:plan)==lease.signedURL,
              lease.promote(ownerID:ownerID,authorization:securityOwner) else {
            retireProgressiveStandbyRelay();return false
        }
        progressiveStandbyRelay=nil;return true
    }
    private func bindProgressiveStandbyClaim(_ claim:StartupBroker.Claim,key:StartupWarmKey,
        foregroundOwnerID:UUID?,demand:ReferenceConfirmedDemand?) {
        guard let lease=progressiveStandbyRelay else{return}
        let receipt=lease.receipt
        guard case .ready(let ready)=claim,let foregroundOwnerID,let demand,
              demand.ownerID==foregroundOwnerID,demand.ownerIsCurrent(),demand.startupScope==key.scope,
              demand.bvid==nil || demand.bvid==receipt.movie.bvid,
              demand.aid==nil || demand.aid==receipt.details.aid,
              demand.cid==nil || demand.cid==receipt.cid,
              key==receipt.key,ready.ownerID==receipt.producerID,ready.admissionOrder==receipt.producerOrder,
              ready.date==receipt.completedDate,ready.expiresAt==receipt.expiresAt,
              ready.value.cid==receipt.cid,ready.value.details.bvid==receipt.movie.bvid,
              lease.bindConfirmedClaim(ownerID:foregroundOwnerID) else {
            retireProgressiveStandbyRelay();return
        }
    }

    /// The actual foreground stream already made its exact claim. Its owner
    /// must still be current; only the adapter may transfer a matching native
    /// standby object once. No old speculative cache is kept alive here.
    func matchesForegroundSpeculativeReceipt(_ receipt:SharedSpeculativePlaybackPlanReceipt,
        plan:MacDeclaredPlaybackPlan,trace:ReferenceTrace,ownerID:UUID,now:Date=Date())->Bool {
        guard !Task.isCancelled,isCurrentSelection(plan) else{return false}
        return receipt.matchesForeground(plan:plan,trace:trace,key:startupSpeculationIdentity(receipt.movie),
            ownerID:ownerID,now:now)
    }
    /// Settings/credential scope only; empty BVID never authorizes or
    /// issues media work. The actual /view result still binds the real key.
    func referenceStartupScopeIdentity()->StartupWarmKey {
        Self.buildStartupKey(bvid:"",auth:snapshot(),authority:referenceAuthority)
    }
    func visibleStartupCoverage(now:Date=Date())->(ready:Set<String>,predictions:Set<String>){
        trimReadyStartupPackages(now:now)
        let entries=startupBroker.readyEntries
        return (Set(entries.map{$0.key.bvid}),Set(entries.filter{$0.value.retentionClass == .unopenedPrediction}.map{$0.key.bvid}))
    }
    func allowsOrdinaryStartupSpeculation(activePlaybackBandwidthConstrained:Bool,isFocusedOtherPlayback:Bool)->Bool{
        let env=PlaybackEnvironment.current
        return !activePlaybackBandwidthConstrained && StartupSpeculationPolicy.allowsMetadata(
            wifi:env.networkClass == .wifi,lowPower:env.isLowPowerModeEnabled,
            thermal:env.isThermallyConstrained,focusedOther:isFocusedOtherPlayback,
            pressureUntil:startupPressureUntil,lowDataMode:env.isLowDataModeEnabled)
    }
    #if DEBUG
    /// Observed environment at a denied scheduler decision; does not change
    /// the existing eligibility predicate or wake/reschedule the candidate.
    func viewportStartupEnvironmentObservation()->[String:Any] {
        let env=PlaybackEnvironment.current
        return ["observedNetworkClass":env.networkClass.rawValue,"observedLowPower":env.isLowPowerModeEnabled,
            "observedThermalElevated":env.isThermallyElevated,"observedLowDataMode":env.isLowDataModeEnabled,
            "observedPressureCooldown":startupPressureUntil.map{$0 > Date()} ?? false]
    }
    #endif
    func resourceMetadataCacheCounts() async -> (ready: Int, pending: Int, related: Int) {
        trimReadyStartupPackages()
        let related = await relatedBroker.readyCacheCount()
        return (startupBroker.readyEntries.count, startupBroker.pendingKeys.count, related)
    }
    func clearResourceMetadataCaches() async {
        // Claimed playback is detached from the broker. Preserve demand owners,
        // active plan, account credentials, history and unrelated API requests.
        for key in startupBroker.pendingKeys where startupBroker.pending(for:key)?.demand == false {
            MacPreloadTelemetry.shared.recordCancelled(bvid:key.bvid)
            startupBroker.cancel(key)
        }
        startupBroker.clearReady()
        retireProgressiveStandbyRelay()
        pressedStartupHold=nil
        await relatedBroker.clearReadyCache()
    }
    func cancelStartupWarmup(for bvid:String?=nil){
        retireProgressiveStandbyRelay(for:bvid)
        for key in startupBroker.allKeys where bvid==nil || bvid==key.bvid {
            if startupBroker.pending(for:key) != nil {
                MacPreloadTelemetry.shared.recordCancelled(bvid:key.bvid)
                logStartupCandidate(key.bvid,event:"cancelled",reason:"scopeOrPressureInvalidated")
            }
            if startupBroker.ready(for:key) != nil{logStartupCandidate(key.bvid,event:"evicted",reason:"scopeOrPressureInvalidated")}
            startupBroker.remove(key)
        }
        pressedStartupHold=nil
    }
    /// Cancels only in-flight speculative tasks while keeping scope-valid ready cache entries reusable.
    func cancelPendingStartupWarmup(for bvid:String?=nil,preservingPressed:Bool=false,preserving keptBVID:String?=nil){
        let now=Date()
        for key in startupBroker.pendingKeys where (bvid==nil || bvid==key.bvid) && key.bvid != keptBVID && startupBroker.pending(for:key)?.demand != true {
            if preservingPressed,let hold=pressedStartupHold,hold.bvid==key.bvid,
                !StartupSpeculationPolicy.mayReplace(currentIsPressed:true,nextIsPressed:false,
                    currentAge:now.timeIntervalSince(hold.startedAt)){continue}
            MacPreloadTelemetry.shared.recordCancelled(bvid:key.bvid)
            logStartupCandidate(key.bvid,event:"cancelled",reason:"speculativeOwnerRetired")
            startupBroker.cancel(key)
        }
    }
    private func logStartupCandidate(_ bvid:String,event:String,reason:String,source:String="-",retentionClass:StartupReadyRetentionClass?=nil){
        var fields:[String:Any]=["event":"preloadCandidateV1","bvid":bvid,"phase":event,"reason":reason,"source":source]
        if let retentionClass{fields["retentionClass"]=retentionClass.rawValue}
        MacPlaybackDiagLogger.write(fields)
    }
    @discardableResult func prewarmStartup(_ movie:Movie,intent:PlaybackEntryIntent,activePlaybackBandwidthConstrained:Bool=false,isFocusedOtherPlayback:Bool=false,source:String="unknown",sequential:Bool=false)->StartupSpeculativeAdmission{
        guard intent.isSpeculative, !movie.isPGC, Self.watchPage(movie) != nil else{return .declined}
        guard allowsOrdinaryStartupSpeculation(activePlaybackBandwidthConstrained:activePlaybackBandwidthConstrained,
            isFocusedOtherPlayback:isFocusedOtherPlayback) else{
            logStartupCandidate(movie.bvid,event:"skipped",reason:"environmentOrPlayback",source:source)
            cancelPendingStartupWarmup();return .declined
        }
        let auth=snapshot(),key=startupKey(movie,auth:auth),now=Date()
        trimReadyStartupPackages(now:now)
        if let hold=pressedStartupHold,hold.bvid != movie.bvid,
            startupBroker.pendingKeys.contains(where:{$0.bvid==hold.bvid}),
            !StartupSpeculationPolicy.mayReplace(currentIsPressed:true,nextIsPressed:intent.isPressed,
                currentAge:now.timeIntervalSince(hold.startedAt)){
                logStartupCandidate(movie.bvid,event:"skipped",reason:"pressedHold",source:source);return .declined
            }
        if intent.isPressed {pressedStartupHold=(movie.bvid,now)}
        switch startupBroker.eligible(key,now:now,maximumPendingAge:StartupSpeculationPolicy.maximumPendingAge) {
        case .ready:logStartupCandidate(movie.bvid,event:"coalesced",reason:"ready",source:source);return .ready
        case .pending:logStartupCandidate(movie.bvid,event:"coalesced",reason:"pending",source:source);return .joined
        case .miss:break
        }
        // Passive advancement never evicts a running candidate. Press/hover and
        // confirmed demand retain their existing, independent priority rules.
        if sequential,!startupBroker.pendingKeys.isEmpty{
            logStartupCandidate(movie.bvid,event:"skipped",reason:"sequentialBusy",source:source);return .declined
        }
        cancelPendingStartupWarmup()
        MacPreloadTelemetry.shared.recordTop1Selected(bvid:movie.bvid)
        logStartupCandidate(movie.bvid,event:"admitted",reason:"newOwner",source:source)
        let id=UUID()
        let pendingDetail=MacStartupMetadataExperiment.enabled(MacStartupMetadataExperiment.pendingDetailKey,defaults:referenceAuthority.defaults)
            ? PendingStartupDetail(key:key,owner:id):nil
        let task=Task(priority:intent.priority){[weak self] () throws -> StartupData in
            guard let self else{throw CancellationError()}
            do{
                let value=try await self.fetchStartupData(movie,selectedCID:nil,auth:auth,key:key,requestSource:.preload,
                    pendingDetail:pendingDetail)
                try Task.checkCancellation()
                guard self.snapshot()==auth,self.startupKey(movie,auth:auth)==key else{throw CatalogError.changedScope}
                let completed=Date()
                if self.startupBroker.publish(.init(ownerID:id,value:value,date:value.completedDate,expiresAt:value.expiresAt,retentionClass:.unopenedPrediction),
                    for:key,owner:id,now:completed){
                    MacPreloadTelemetry.shared.recordReadyPublished()
                    self.logStartupCandidate(movie.bvid,event:"ready",reason:"published",source:source,retentionClass:.unopenedPrediction)
                    self.trimReadyStartupPackages(now:completed)
                }
                return value
            }catch{
                if self.startupBroker.owns(key,owner:id){
                    self.logStartupCandidate(movie.bvid,event:"finished",reason:Task.isCancelled ? "cancelled":"failed",source:source)
                }
                self.startupBroker.finish(key,owner:id)
                throw error
            }
        }
        startupBroker.start(key:key,owner:id,task:task,demand:false,beganAt:now,context:pendingDetail)
        return .admitted
    }
    /// Viewport adapters retain the exact actual broker producer, not just
    /// the BVID. An obsolete UI owner must never cancel a newer same-key task.
    func startupSpeculationProducerID(for key:StartupWarmKey)->UUID? {
        guard let pending=startupBroker.pending(for:key),!pending.demand else{return nil}
        return pending.ownerID
    }
    func cancelExactStartupSpeculation(key:StartupWarmKey,ownerID:UUID) {
        guard let pending=startupBroker.pending(for:key),pending.ownerID==ownerID,!pending.demand else{return}
        MacPreloadTelemetry.shared.recordCancelled(bvid:key.bvid)
        logStartupCandidate(key.bvid,event:"cancelled",reason:"exactViewportOwnerRetired")
        startupBroker.cancel(key)
    }
    /// Wait on the actual broker task, not a timer or a second request. A
    /// cancelled/claimed/stale owner cannot advance a passive candidate.
    func awaitVisibleStartupReady(_ movie:Movie,identity:StartupWarmKey) async->Bool{
        guard !Task.isCancelled,startupSpeculationIdentity(movie)==identity else{return false}
        let pending=startupBroker.pending(for:identity)
        if let pending{
            guard !pending.demand else{return false}
            _=try? await pending.task.value
        }
        guard !Task.isCancelled,startupSpeculationIdentity(movie)==identity else{return false}
        trimReadyStartupPackages()
        guard case .ready(let ready)=startupBroker.eligible(identity,now:Date()),
            pending.map({$0.ownerID==ready.ownerID}) ?? true else{return false}
        return true
    }
    private func fetchStartupData(_ movie:Movie,selectedCID:Int?,auth:BiliAccountCredentialSnapshot,
        key:StartupWarmKey,requestSource:StartupPlayURLRequestSource = .foreground,
        resolvedSearchDetails:Details?=nil,preloadedSearchWBI:PreloadedSearchWBI?=nil,
        resolvedSearchViewNetworkWindow:(start:Double,end:Double)?=nil,
        onDetailRequestStarted:(@MainActor @Sendable ()->Void)?=nil,
        reusedDetailWorkMs:Double=0,pendingDetail:PendingStartupDetail?=nil,immediateAdmission:Bool=false,
        demandDetailObserver:MacDemandDetailObserver?=nil) async throws -> StartupData {
        let scope=key.scope.network
        if movie.isPGC{return try await fetchPGCStartupData(movie,selectedCID:selectedCID,auth:auth,key:key)}
        let hintedCID=resolvedSearchDetails == nil
            ? SharedStartupSeedCID.requestHint(bvid:movie.bvid,seedCID:movie.startupCID,selectedCID:selectedCID)
            : nil
        let detailStart=CACurrentMediaTime()
        let viewNetworkWindowBox=OSAllocatedUnfairLock<(start:Double,end:Double)?>(initialState:nil)
        let detailWork:@MainActor @Sendable () async throws -> (Details,Double) = {[self] in
            if let resolvedSearchDetails {
                try Task.checkCancellation()
                guard isPlayURLRequestCurrent(movie,auth:auth,key:key) else{throw CatalogError.changedScope}
                if let resolvedSearchViewNetworkWindow {
                    viewNetworkWindowBox.withLock{$0=resolvedSearchViewNetworkWindow}
                }
                return (resolvedSearchDetails,reusedDetailWorkMs)
            }
            let fence:@MainActor @Sendable ()->Bool = {[weak self] in
                self?.isPlayURLRequestCurrent(movie,auth:auth,key:key)==true
            }
            #if DEBUG
            demandDetailObserver?(.taskEntered,CACurrentMediaTime())
            #endif
            let (details,_)=try await get(BiliContentEndpoint.detailPath,["bvid":movie.bvid],Details.self,
                auth:auth,purpose:.playback,extraFence:fence,onRequestStarted:onDetailRequestStarted,
                demandDetailObserver:demandDetailObserver,
                onNetworkWindow:{start,end in viewNetworkWindowBox.withLock{$0=(start,end)}})
            let elapsed=(CACurrentMediaTime()-detailStart)*1000
            if let pendingDetail{
                try Task.checkCancellation()
                guard isPlayURLRequestCurrent(movie,auth:auth,key:key) else{throw CatalogError.changedScope}
                pendingDetail.record(details,elapsed:elapsed)
            }
            return (details,elapsed)
        }
        let detailTask:Task<(Details,Double),Error>
        if #available(macOS 26.0,*),immediateAdmission,requestSource == .foreground {
            detailTask=Task.immediate(priority:.userInitiated,operation:detailWork)
        }else{detailTask=Task(operation:detailWork)}
        let hintedTask:Task<(PlayURLData,Double,MacStartupResponseOrigin,(start:Double,end:Double)?,MacStartupWBIWindowScope),Error>?=hintedCID.map{cid in
            let work:@MainActor @Sendable () async throws -> (PlayURLData,Double,MacStartupResponseOrigin,(start:Double,end:Double)?,MacStartupWBIWindowScope) = {[self] in
                try await fetchStartupRaw(movie,cid:cid,auth:auth,key:key,requestSource:requestSource,
                    knownPage:nil,pageAuthority:{
                        let (details,_)=try await detailTask.value
                        return SharedStartupWebpageIdentity.resolve(bvid:movie.bvid,cid:cid,
                            authoritativeBVID:details.bvid,pages:details.pages)
                    })
            }
            if #available(macOS 26.0,*),immediateAdmission,requestSource == .foreground {
                return Task.immediate(priority:.userInitiated,operation:work)
            }
            return Task(operation:work)
        }
        defer{hintedTask?.cancel();detailTask.cancel()}
        return try await withTaskCancellationHandler{
            let (details,detailWorkMs)=try await detailTask.value
            let cid=selectedCID ?? details.cid
            guard cid>0,cid==details.cid || details.pages?.contains(where:{$0.cid==cid})==true else{throw CatalogError.rejected}
            if let actualBVID=details.bvid,actualBVID != movie.bvid{throw CatalogError.rejected}
            try Task.checkCancellation()
            guard snapshot()==auth,scope.isCurrent(),startupKey(movie,auth:auth)==key else{throw CatalogError.changedScope}
            let raw:PlayURLData,playURLWorkMs:Double,responseOrigin:MacStartupResponseOrigin,wbiNetworkWindow:(start:Double,end:Double)?,wbiWindowScope:MacStartupWBIWindowScope
            let reuseHint=SharedStartupSeedCID.canConsume(hint:hintedCID,bvid:movie.bvid,
                authoritativeBVID:details.bvid,authoritativeCID:cid)
            if reuseHint,let hintedTask{
                (raw,playURLWorkMs,responseOrigin,wbiNetworkWindow,wbiWindowScope)=try await hintedTask.value
            }else{
                hintedTask?.cancel()
                let page=SharedStartupWebpageIdentity.resolve(bvid:movie.bvid,cid:cid,authoritativeBVID:details.bvid,pages:details.pages)
                let authority:(@Sendable () async throws->SharedStartupWebpageIdentity?)?
                if let page{authority={page}}else{authority=nil}
                if resolvedSearchDetails==nil,requestSource == .foreground,
                    SharedColdForegroundDemandAdmission.allows(bvid:movie.bvid,seedCID:hintedCID,
                        selectedCID:selectedCID,isPGC:movie.isPGC),
                    let sharedOwner=SharedAuthoritativeDemandOwner(bvid:movie.bvid,authoritativeBVID:details.bvid,
                        defaultCID:details.cid,selectedCID:cid,pages:details.pages,scope:key) {
                    do {
                        (raw,playURLWorkMs,responseOrigin,wbiNetworkWindow,wbiWindowScope)=try await sharedOwner.request(current:{
                            (.init(bvid:movie.bvid,cid:cid,page:page?.page),
                             self.isPlayURLRequestCurrent(movie,auth:auth,key:key) ? key:nil)
                        },operation:{
                            try await self.fetchStartupRaw(movie,cid:cid,auth:auth,key:key,requestSource:requestSource,
                                knownPage:page,pageAuthority:authority,preloadedSearchWBI:preloadedSearchWBI)
                        })
                    } catch is CancellationError where !Task.isCancelled && !isPlayURLRequestCurrent(movie,auth:auth,key:key) {
                        throw CatalogError.changedScope
                    }
                } else {
                    (raw,playURLWorkMs,responseOrigin,wbiNetworkWindow,wbiWindowScope)=try await fetchStartupRaw(movie,cid:cid,auth:auth,key:key,requestSource:requestSource,
                        knownPage:page,pageAuthority:authority,preloadedSearchWBI:preloadedSearchWBI)
                }
            }
            try Task.checkCancellation()
            guard snapshot()==auth,scope.isCurrent(),startupKey(movie,auth:auth)==key else{throw CatalogError.changedScope}
            SharedRelayMetrics.record(.manifestStage,metricsID:movie.bvid,
                message:"startupCIDPath=\(reuseHint ? "verifiedParallel":hintedCID == nil ? "serialNoSeed":"seedRejected")")
            let viewNet=viewNetworkWindowBox.withLock{$0}
            let networkClock=MacStartupNetworkClock(
                viewNetworkStartAt:viewNet?.start,
                viewNetworkEndAt:viewNet?.end,
                wbiNetworkStartAt:wbiNetworkWindow?.start,
                wbiNetworkEndAt:wbiNetworkWindow?.end)
            return StartupData(details:details,cid:cid,raw:raw,
                expiresAt:PlayURLMediaExpiration.expirationDate(for:raw,storedAt:Date(),fallbackTTL:StartupSpeculationPolicy.readyTTL),
                detailWorkMs:detailWorkMs,playURLWorkMs:playURLWorkMs,completedAt:CACurrentMediaTime(),completedDate:Date(),
                requestSource:requestSource,responseOrigin:responseOrigin,networkClock:networkClock,wbiWindowScope:wbiWindowScope)
        }onCancel:{hintedTask?.cancel();detailTask.cancel()}
    }
    nonisolated static func startupProjectionPolicy(for key:StartupWarmKey)->PlayURLData.CanonicalVariantProjection.Policy {
        .init(
            cdnPreference:.automatic,
            codecPreference:key.scope.codec,
            requiresHardwareDecode:key.scope.requiresHardwareDecode,
            prefersBackupAudioURL:key.scope.backupAudio,
            declaredNetwork:nil,
            isCellularNetwork:key.scope.isCellularNetwork,
            excludeBiliMCDN:key.scope.networkSelection.excludeBiliMCDN)
    }
    nonisolated static func resolveWBIWindowObservation(
        responseOrigin:MacStartupResponseOrigin,
        winningAttemptWindow:(start:Double,end:Double)?,
        lastAttemptWindow:(start:Double,end:Double)?
    )->(window:(start:Double,end:Double)?,scope:MacStartupWBIWindowScope) {
        if responseOrigin == .wbi {
            if let win=winningAttemptWindow { return (win,.winningAttempt) }
            if let last=lastAttemptWindow { return (last,.lastAttempt) }
            return (nil,.unknown)
        }
        if let observed=lastAttemptWindow ?? winningAttemptWindow {
            return (observed,.nonWinningAttempt)
        }
        return (nil,.unknown)
    }
    nonisolated static func startupNetworkEvidence(
        clock:MacStartupNetworkClock,
        wbiWindowScope:MacStartupWBIWindowScope,
        tapAt:Double,
        cache:String
    )->[String:String] {
        let isCachedReuse = cache == "ready" || cache == "networkFailureDeferredCache"
        guard !isCachedReuse else {
            var fields=MacStartupNetworkClock().evidenceFields(tapAt:tapAt)
            fields["wbiWindowScope"]=MacStartupWBIWindowScope.unknown.rawValue
            return fields
        }
        var sanitized=clock
        if let start=clock.viewNetworkStartAt,let end=clock.viewNetworkEndAt,
           start.isFinite,end.isFinite,tapAt.isFinite,start>=tapAt,end>=start {
            sanitized.viewNetworkStartAt=start
            sanitized.viewNetworkEndAt=end
        } else {
            sanitized.viewNetworkStartAt=nil
            sanitized.viewNetworkEndAt=nil
        }
        let effectiveScope:MacStartupWBIWindowScope
        if let start=clock.wbiNetworkStartAt,let end=clock.wbiNetworkEndAt,
           start.isFinite,end.isFinite,tapAt.isFinite,end>=start,end>=tapAt {
            sanitized.wbiNetworkStartAt=start
            sanitized.wbiNetworkEndAt=end
            effectiveScope=wbiWindowScope
        } else {
            sanitized.wbiNetworkStartAt=nil
            sanitized.wbiNetworkEndAt=nil
            effectiveScope = .unknown
        }
        var fields=sanitized.evidenceFields(tapAt:tapAt)
        fields["wbiWindowScope"]=effectiveScope.rawValue
        return fields
    }
    nonisolated static func startupPlayURLSource(cache:String,requestSource:StartupPlayURLRequestSource)->String {
        switch cache {
        case "ready":
            return requestSource == .preload ? "pendingCache" : "playableCache"
        case "joined":
            return "pendingCache"
        case "networkFailureDeferredCache":
            return "playableCacheFallbackAfterNetworkFailure"
        case "miss","unusableFallback":
            return "network"
        default:
            return requestSource == .preload ? "pendingCache" : "network"
        }
    }
    private func isPlayURLRequestCurrent(_ movie:Movie,auth:BiliAccountCredentialSnapshot,key:StartupWarmKey)->Bool{
        snapshot()==auth && key.scope.network.isCurrent() && startupKey(movie,auth:auth)==key
    }
    private func fetchPiliPlusWBIQualityAttempt(_ movie:Movie,cid:Int,auth:BiliAccountCredentialSnapshot,
        key:StartupWarmKey,queryQuality:Int,requestedQuality:Int,keys:WBIKeys,
        preloaded:PreloadedSearchWBI.OffMainWBIFlight?=nil,
        preloadedStartedAt:CFTimeInterval?=nil,
        onNetworkWindow:(@Sendable (Double,Double)->Void)?=nil) async -> PiliPlusWBIQualityAttempt {
        let started=preloadedStartedAt ?? CACurrentMediaTime()
        var raw:PlayURLData?
        var selectionElapsed:Double?
        let fence:@MainActor @Sendable ()->Bool = {[weak self] in
            self?.isPlayURLRequestCurrent(movie,auth:auth,key:key) == true
        }
        do{
            try Task.checkCancellation();guard fence() else{throw CatalogError.changedScope}
            let requestStartedAt:UInt64
            let response:PlayURLData
            if let preloaded {
                let completed=await preloaded.exclusiveValue()
                try Task.checkCancellation();guard fence(),preloaded.authority.permitsConsumption else{throw CatalogError.changedScope}
                if let window=completed.networkWindow {
                    onNetworkWindow?(window.start,window.end)
                }
                requestStartedAt=completed.requestStartedAt
                response=try completed.result.get()
            } else {
                let params=BiliSharedPlayURLQuery.piliPlusStyle(bvid:movie.bvid,cid:cid,qn:queryQuality,tryLook:!auth.isLoggedIn)
                requestStartedAt=DispatchTime.now().uptimeNanoseconds
                response=try await get("/x/player/wbi/playurl",WBISigner.sign(params,keys:keys),PlayURLData.self,
                    auth:auth,purpose:.playback,referer:"https://www.bilibili.com/video/\(BiliVideoID.canonicalPlayableID(movie.bvid))",
                    userAgent:BiliSharedPlayURLQuery.userAgent(for:.web),extraFence:fence,
                    onNetworkWindow:onNetworkWindow).0
            }
            raw=response
            let selectionStart=CACurrentMediaTime()
            let prepared=try SharedPlayURLCodecPolicy.preparePiliPlusResponse(response,
                policy:Self.startupProjectionPolicy(for:key),requestedQuality:requestedQuality)
            selectionElapsed=(CACurrentMediaTime()-selectionStart)*1000
            let validated=try SharedPlayURLCodecPolicy.validatedPiliPlusResponse(prepared.data,projection:prepared.projection,
                selectedQuality:prepared.selectedQuality,requestedQuality:requestedQuality,bvid:movie.bvid,cid:cid)
            try Task.checkCancellation();guard fence() else{throw CatalogError.changedScope}
            var proven=validated.data
            if let scope=MPVExhaustedAudioLaneRecovery.OriginScope(bvid:movie.bvid,cid:cid,accountMID:auth.accountMID,
                credentialVersion:auth.version,networkGeneration:key.scope.network.networkGeneration,
                configured:key.scope.streamSource,authenticated:auth.isLoggedIn) {
                proven.audioRecoveryLaneOrigin = .init(scope:scope,profile:.piliPlusWBI,requestStartedAt:requestStartedAt)
            }
            return .init(queryQuality:queryQuality,selectedQuality:validated.quality,data:proven,
                elapsedMilliseconds:(CACurrentMediaTime()-started)*1000,selectionElapsedMilliseconds:selectionElapsed,
                responseDiagnostic:nil,error:nil)
        }catch{
            return .init(queryQuality:queryQuality,selectedQuality:nil,data:raw,
                elapsedMilliseconds:(CACurrentMediaTime()-started)*1000,selectionElapsedMilliseconds:selectionElapsed,
                responseDiagnostic:nil,error:error)
        }
    }
    private func fetchWBIStartupRaceAttempt(_ movie:Movie,cid:Int,auth:BiliAccountCredentialSnapshot,
        key:StartupWarmKey,quality:Int,
        preloadedInitial:(queryQuality:Int,keys:WBIKeys,startedAt:CFTimeInterval,task:PreloadedSearchWBI.OffMainWBIFlight)?=nil,
        onAttemptWindow:(@Sendable (Double,Double)->Void)?=nil,
        onWinningAttemptWindow:(@Sendable (Double,Double)->Void)?=nil) async -> StartupPlayURLAttempt {
        let started=preloadedInitial?.startedAt ?? CACurrentMediaTime()
        var candidate:PlayURLData?
        var authoritative=false
        var failure:Error?
        let fence:@MainActor @Sendable ()->Bool = {[weak self] in
            self?.isPlayURLRequestCurrent(movie,auth:auth,key:key)==true
        }
        do{
            try Task.checkCancellation();guard fence() else{throw CatalogError.changedScope}
            let keys:WBIKeys
            if let preloadedInitial{keys=preloadedInitial.keys}
            else{keys=try await wbi(auth,purpose:.playback,extraFence:fence)}
            let consumedPreload=OSAllocatedUnfairLock(initialState:false)
            let stageBox=OSAllocatedUnfairLock<String>(initialState:"baseRequest")
            let attemptWindows=OSAllocatedUnfairLock<(initial:(start:Double,end:Double)?,rescue:(start:Double,end:Double)?)>(initialState:(nil,nil))
            let outcome=try await SharedPiliPlusWBIStartupPolicy.run(requestedQuality:quality,keys:keys,
                request:{[self] q,activeKeys in
                    let preloaded:PreloadedSearchWBI.OffMainWBIFlight?
                    let preloadedStartedAt:CFTimeInterval?
                    if let initial=preloadedInitial,initial.queryQuality==q,
                       consumedPreload.withLock({used in guard !used else{return false};used=true;return true}) {
                        preloaded=initial.task
                        preloadedStartedAt=initial.startedAt
                    } else { preloaded=nil; preloadedStartedAt=nil }
                    let currentStage=stageBox.withLock{$0}
                    let isRescue = currentStage == "rescueRequest"
                    attemptWindows.withLock{windows in
                        if isRescue { windows.rescue = nil } else { windows.initial = nil }
                    }
                    return await fetchPiliPlusWBIQualityAttempt(movie,cid:cid,auth:auth,key:key,
                        queryQuality:q,requestedQuality:quality,keys:activeKeys,
                        preloaded:preloaded,preloadedStartedAt:preloadedStartedAt,
                        onNetworkWindow:{start,end in
                            attemptWindows.withLock{windows in
                                if isRescue { windows.rescue = (start,end) } else { windows.initial = (start,end) }
                            }
                            onAttemptWindow?(start,end)
                        })
                },refreshKeys:{[self] in
                    try await refreshPlaybackWBIKeysAfterRiskControl(auth,fence:fence)
                },onStage:{stage in
                    stageBox.withLock{$0=stage}
                })
            try Task.checkCancellation();guard fence() else{throw CatalogError.changedScope}
            if outcome.selected.isSuccessful,let data=outcome.selected.data{
                candidate=data;authoritative=true
                let windows=attemptWindows.withLock{$0}
                let matchedWindow = outcome.rescue?.isSuccessful == true ? windows.rescue : windows.initial
                if let matchedWindow {
                    onWinningAttemptWindow?(matchedWindow.start,matchedWindow.end)
                }
                SharedRelayMetrics.record(.manifestStage,metricsID:movie.bvid,message:
                    "playURLSelection=sharedWBIv18 target=\(quality) query=\(outcome.initial.queryQuality) rescue=\(outcome.rescue.map{String($0.queryQuality)} ?? "-") selected=\(outcome.selected.selectedQuality.map(String.init) ?? "-")")
            }else{
                failure=outcome.finalError
                guard SharedPiliPlusWBIStartupPolicy.shouldRescue(after:outcome.finalError) else{throw outcome.finalError}
                let candidates=[outcome.initial,outcome.rescue].compactMap{$0}.compactMap{
                    ($0.error as? SharedPlayURLTargetUnavailableError)?.fallbackData
                }
                candidate=candidates.reduce(nil as PlayURLData?){SharedPlayURLCodecPolicy.preferredStartupCandidate($0,$1,requestedQuality:quality)}
                // Keep AB's signed compatibility candidate, never promote it
                // ahead of the actual webpage fallback or mint unavailable proof.
            }
        }catch{candidate=nil;authoritative=false;failure=error}
        return .init(stage:"startupWBI",route:.wbi,elapsedMilliseconds:max(1,Int(((CACurrentMediaTime()-started)*1000).rounded())),
            data:candidate,error:failure,isAuthoritativePlayURLSource:authoritative)
    }
    private func fetchStartupWebpage(_ identity:SharedStartupWebpageIdentity, movie:Movie,
        auth:BiliAccountCredentialSnapshot,key:StartupWarmKey) async throws->PlayURLData{
        guard let url=identity.url,url.scheme=="https",url.host=="www.bilibili.com",
            identity.bvid==movie.bvid else{throw CatalogError.rejected}
        let fence:@MainActor @Sendable ()->Bool = {[weak self] in
            self?.isPlayURLRequestCurrent(movie,auth:auth,key:key)==true
        }
        try Task.checkCancellation();guard fence() else{throw CatalogError.changedScope}
        var request=URLRequest(url:url,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:8)
        request.httpShouldHandleCookies=false
        request.setValue(auth.cookieHeader,forHTTPHeaderField:"Cookie")
        request.setValue(BiliSharedPlayURLQuery.webUserAgent,forHTTPHeaderField:"User-Agent")
        request.setValue("https://www.bilibili.com/video/\(identity.bvid)",forHTTPHeaderField:"Referer")
        request.setValue("https://www.bilibili.com",forHTTPHeaderField:"Origin")
        request.setValue("application/json, text/plain, */*",forHTTPHeaderField:"Accept")
        request.setValue("zh-CN,zh;q=0.9",forHTTPHeaderField:"Accept-Language")
        request.setValue(SharedBiliImageTransport.responseCompressionHeader,forHTTPHeaderField:"Accept-Encoding")
        let epoch=try context(for:auth,purpose:.playback)
        await synchronizeRiskEpoch()
        let riskFence=await risk.checkCooldownAndEpoch(for:request)
        try validate(epoch);guard fence() else{throw CatalogError.changedScope}
        if riskFence.decision.isCoolingDown{throw BiliAPIError.api(code:riskFence.decision.reasonCode,message:"接口冷却中，请稍后重试。")}
        let cancellation=DesktopRequestCancellation(),id=UUID()
        defer{epoch.remove(id)}
        let result:BiliWebPagePlayInfoStreamResult=try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation{(continuation:CheckedContinuation<BiliWebPagePlayInfoStreamResult,Error>) in
                do{try validate(epoch);guard fence() else{throw CatalogError.changedScope}}
                catch{continuation.resume(throwing:error);return}
                let task=webpageStreamingSession.makeSuspendedTask(request:request,continuation:continuation)
                epoch.add(task,id:id);cancellation.start(task)
            }
        }onCancel:{cancellation.cancel()}
        try validate(epoch);guard fence(),let response=result.response,response.url==url else{throw CatalogError.changedScope}
        await risk.recordHTTPResponse(response,for:request,expectedEpoch:riskFence.epoch)
        try validate(epoch);guard fence() else{throw CatalogError.changedScope}
        guard response.statusCode==200 else{throw BiliAPIError.api(code:response.statusCode,message:nil)}
        guard let json=result.json else{throw result.receivedByteCount==0 ? BiliAPIError.emptyData:BiliAPIError.missingPayload}
        let envelope=try await Self.decodeOffMainIfLarge(BiliResponse<PlayURLData>.self,from:Data(json.utf8))
        try validate(epoch);guard fence() else{throw CatalogError.changedScope}
        let data=try SharedPlayURLCodecPolicy.requirePlayablePayload(envelope.unwrap())
        try Task.checkCancellation();guard fence() else{throw CatalogError.changedScope}
        SharedRelayMetrics.record(.manifestStage,metricsID:movie.bvid,message:
            "playURLWebpage=sharedIncremental bytes=\(result.receivedByteCount) ms=\(result.elapsedMilliseconds)")
        // HTML does not carry signed-request CID proof. Only the exact page
        // mapping supplied by authoritative /view fenced this request.
        return data
    }
    nonisolated private static func makeSignedOffMainWBIURLRequest(
        bvid:String,cid:Int,queryQuality:Int,keys:WBIKeys,
        auth:BiliAccountCredentialSnapshot,apiBase:URL
    )->URLRequest? {
        let params=BiliSharedPlayURLQuery.piliPlusStyle(bvid:bvid,cid:cid,qn:queryQuality,tryLook:!auth.isLoggedIn)
        guard let url=try? BiliContentEndpoint.resolvedURL(base:apiBase,path:"/x/player/wbi/playurl",query:WBISigner.sign(params,keys:keys)),
              url.scheme=="https",url.host=="api.bilibili.com" else{return nil}
        var req=URLRequest(url:url,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:12)
        req.httpShouldHandleCookies=false
        req.setValue(auth.cookieHeader,forHTTPHeaderField:"Cookie")
        req.setValue("https://www.bilibili.com/video/\(BiliVideoID.canonicalPlayableID(bvid))",forHTTPHeaderField:"Referer")
        req.setValue(BiliSharedPlayURLQuery.userAgent(for:.web),forHTTPHeaderField:"User-Agent")
        req.setValue("https://www.bilibili.com",forHTTPHeaderField:"Origin")
        req.setValue("application/json, text/plain, */*",forHTTPHeaderField:"Accept")
        req.setValue("zh-CN,zh;q=0.9",forHTTPHeaderField:"Accept-Language")
        return req
    }
    private func cachedOffMainWBIKeys(for auth:BiliAccountCredentialSnapshot,epoch:DesktopCredentialEpoch)->WBIKeys? {
        if let keys=epoch.signingKeys,let date=epoch.keysDate,WBISigner.isKeyFresh(storedAt:date) {
            return keys
        }
        if !auth.isLoggedIn || (auth.accountMID ?? 0) > 0,
           let persisted=MacPersistedWBIKeyStore.load(
               accountScopeKey:MacPersistedWBIKeyStore.accountScopeKey(isLoggedIn:auth.isLoggedIn,accountMID:auth.accountMID),
               userDefaults:referenceAuthority.defaults) {
            epoch.signingKeys=persisted.keys;epoch.keysDate=persisted.storedAt
            return persisted.keys
        }
        return nil
    }
    private typealias OffMainStartupWBIRequest = (bvid:String,auth:BiliAccountCredentialSnapshot,key:StartupWarmKey,req:URLRequest,account:SessionStore,epoch:DesktopCredentialEpoch,session:URLSession,risk:BiliAPIRiskControl,pendingRiskSync:Task<UInt64,Never>?,authority:SharedReferenceCatalogAuthority)
    private func buildOffMainStartupWBIRequest(bvid:String,cid:Int,queryQuality:Int,
        auth:BiliAccountCredentialSnapshot,key:StartupWarmKey)->(keys:WBIKeys,request:OffMainStartupWBIRequest)? {
        guard let epoch=try? context(for:auth,purpose:.playback),
              let keys=cachedOffMainWBIKeys(for:auth,epoch:epoch),
              let req=Self.makeSignedOffMainWBIURLRequest(bvid:bvid,cid:cid,queryQuality:queryQuality,keys:keys,auth:auth,apiBase:apiBase)
        else{return nil}
        scheduleRiskEpochSync()
        return (keys,(bvid,auth,key,req,account,epoch,session,risk,riskEpochSyncTask,referenceAuthority))
    }

    /// Runs route-policy lookup off MainActor and spawns an overlapping off-MainActor
    /// WBI HTTP task without blocking `webpageHedge` creation or losing elapsed timing.
    nonisolated private static func executeOffMainStartupPreflight(
        routeOwner:StartupRouteOwner,hintKey:StartupWBIRouteHintKey,canSuppressWBI:Bool,
        networkClass:PlaybackEnvironment.NetworkClass,
        initialRequest:OffMainStartupWBIRequest?,rawOwnerID:UUID?=nil,
        rawAdmissionCurrent:(@Sendable ()->Bool)?=nil,
        onHTTPTask:(@Sendable (PreloadedSearchWBI.OffMainWBIFlight)->Void)?=nil
    ) async -> PreloadedSearchWBI.PreflightResult {
        let suppression=await routeOwner.health.suppressionStatus()
        let hint=await routeOwner.hints.hint(for:hintKey)
        let shouldRaceWBI = !canSuppressWBI || (suppression==nil && hint != .webpageOnly)
        let decision=await routeOwner.performance.decision(networkClass:networkClass,wbiAvailable:shouldRaceWBI)
            .preferringWBIForPiliPlus(piliPlusStyleEnabled:true,wbiAvailable:shouldRaceWBI)
        guard shouldRaceWBI,let initial=initialRequest,rawAdmissionCurrent?() ?? true else {
            return (suppression,hint,decision,nil)
        }
        let startedAt=CACurrentMediaTime()
        let task=Task.detached(priority:PlaybackEntryIntent.confirmedDemand.priority) { () -> PreloadedSearchWBI.OffMainWBIHTTPOutcome in
            let isScopeCurrent:@Sendable ()->Bool = {
                guard !initial.epoch.isRetired,rawAdmissionCurrent?() ?? true else{return false}
                let policy=initial.authority.accountPolicy()
                let liveScope=initial.account.requestAccountScope(for:.playback,multiAccountEnabled:policy.multiAccountEnabled,
                    guestModeEnabled:policy.guestModeEnabled)
                let liveAuth=liveScope.credential
                guard liveAuth==initial.auth,liveScope==initial.epoch.scope,initial.key.scope.network.isCurrent() else{return false}
                return Self.buildStartupKey(bvid:initial.bvid,auth:liveAuth,authority:initial.authority)==initial.key
            }
            if let pendingRiskSync=initial.pendingRiskSync { _ = await pendingRiskSync.value }
            let requestStartedAt=DispatchTime.now().uptimeNanoseconds
            let networkWindowBox=OSAllocatedUnfairLock<(start:Double,end:Double)?>(initialState:nil)
            let result:Result<PlayURLData,Error>
            do {
                let read=try await Self.readProtectedOffMain(PlayURLData.self,request:initial.req,
                    session:initial.session,epoch:initial.epoch,risk:initial.risk,ownerCurrent:isScopeCurrent,
                    onNetworkWindow:{start,end in networkWindowBox.withLock{$0=(start,end)}})
                result = .success(read.payload)
            } catch {
                result = .failure(error)
            }
            return (result,requestStartedAt,networkWindowBox.withLock{$0})
        }
        let flight=PreloadedSearchWBI.OffMainWBIFlight(id:rawOwnerID ?? UUID(),task:task)
        onHTTPTask?(flight)
        return (suppression,hint,decision,(startedAt,flight))
    }

    private func fetchStartupRaw(_ movie:Movie,cid:Int,auth:BiliAccountCredentialSnapshot,key:StartupWarmKey,
        requestSource:StartupPlayURLRequestSource,knownPage:SharedStartupWebpageIdentity?,
        pageAuthority:(@Sendable () async throws->SharedStartupWebpageIdentity?)?,
        preloadedSearchWBI:PreloadedSearchWBI?=nil) async throws->(PlayURLData,Double,MacStartupResponseOrigin,(start:Double,end:Double)?,MacStartupWBIWindowScope){
        defer { preloadedSearchWBI?.cancel() }
        let started=CACurrentMediaTime(),quality=key.preferredQuality ?? SharedPlaybackQualityPreference.defaultPreferred
        let wbiWindowsBox=OSAllocatedUnfairLock<(winning:(start:Double,end:Double)?,last:(start:Double,end:Double)?)>(initialState:(nil,nil))
        let projectionPolicy=Self.startupProjectionPolicy(for:key)
        try Task.checkCancellation();guard isPlayURLRequestCurrent(movie,auth:auth,key:key) else{throw CatalogError.changedScope}
        let routeOwner=routeOwner(for:key.scope)
        let hintKey=StartupWBIRouteHintKey(bvid:movie.bvid,cid:cid,requestedQuality:quality,accountMID:auth.accountMID,credentialVersion:auth.version)
        // Do not expand speculative metadata bandwidth or skip WBI on an
        // unverified page. The confirmed slow WBI may share authoritative /view.
        let foreground=requestSource.recordsSchedulerFeedback
        let canSuppressWBI=foreground && knownPage != nil
        let environment=PlaybackEnvironment.current
        let initialQueryQuality=SharedPiliPlusWBIStartupPolicy.primaryProbeQuality(requestedQuality:quality)
        var cachedWBIKeys:WBIKeys?
        let preflight:PreloadedSearchWBI.PreflightResult
        if let preloadedSearchWBI,
           preloadedSearchWBI.cid==cid,
           preloadedSearchWBI.queryQuality==initialQueryQuality,
           preloadedSearchWBI.key==key,
           let adopted=await preloadedSearchWBI.awaitPreflight() {
            cachedWBIKeys=preloadedSearchWBI.keys
            preflight=adopted
        } else {
            preloadedSearchWBI?.cancel()
            // Synchronously prepare cached WBI request BEFORE the first await so the off-MainActor
            // task opens the PlayURL socket immediately in parallel with SwiftUI detail mount.
            let prepared=buildOffMainStartupWBIRequest(bvid:movie.bvid,cid:cid,queryQuality:initialQueryQuality,auth:auth,key:key)
            cachedWBIKeys=prepared?.keys
            let offMainRequest=prepared?.request
            let offMainTask=Task.detached(priority:PlaybackEntryIntent.confirmedDemand.priority) {
                await Self.executeOffMainStartupPreflight(
                    routeOwner:routeOwner,hintKey:hintKey,canSuppressWBI:canSuppressWBI,
                    networkClass:environment.networkClass,initialRequest:offMainRequest)
            }
            preflight=await withTaskCancellationHandler {
                await offMainTask.value
            } onCancel: { offMainTask.cancel() }
        }
        defer { preflight.inFlight?.task.retire() }
        let suppression=preflight.suppression
        let hint=preflight.hint
        let shouldRaceWBI = !canSuppressWBI || (suppression==nil && hint != .webpageOnly)
        let decision=preflight.decision
        let preloadedInitial:(queryQuality:Int,keys:WBIKeys,startedAt:CFTimeInterval,task:PreloadedSearchWBI.OffMainWBIFlight)? =
            preflight.inFlight.flatMap { live in cachedWBIKeys.map { (initialQueryQuality,$0,live.startedAt,live.task) } }
        let routing=StartupPlayURLRoutingPlan(schedulingDecision:decision,shouldRaceWBI:shouldRaceWBI,piliPlusStyleEnabled:true,
            allowsWebpage:foreground && pageAuthority != nil,allowsDelayedHedge:foreground && !environment.shouldPreferConservativePlayback)
        let webpage:@Sendable () async throws->PlayURLData = {[self] in
            try Task.checkCancellation()
            guard let pageAuthority,let identity=try await pageAuthority(),identity.cid==cid,identity.bvid==movie.bvid else{throw SharedStartupWebpageIdentityUnavailableError()}
            try Task.checkCancellation()
            return try await fetchStartupWebpage(identity,movie:movie,auth:auth,key:key)
        }
        let hedge=routing.startsWebpageHedge ? SharedStartupPlayURLRace.makeHedge(
            delayNanoseconds:SharedStartupPlayURLRace.webpageHedgeDelayNanoseconds,requestedQuality:quality,request:webpage):nil
        let result=await SharedStartupPlayURLRace.run(routingPlan:routing,requestedQuality:quality,
            startupGrace:environment.preferredPlayURLStartupGrace,webpageHedge:hedge,
            projectionPolicy:projectionPolicy,request:{[self] route,hedge in
                if route == .wbi{return await fetchWBIStartupRaceAttempt(movie,cid:cid,auth:auth,key:key,quality:quality,preloadedInitial:preloadedInitial,
                    onAttemptWindow:{start,end in wbiWindowsBox.withLock{$0.last=(start,end)}},
                    onWinningAttemptWindow:{start,end in wbiWindowsBox.withLock{$0.winning=(start,end)}})}
                let pageStarted=CACurrentMediaTime()
                do{
                    let data:PlayURLData
                    if let hedge{
                        await hedge.triggerImmediately()
                        data=try await hedge.task.value
                    }else{data=try await webpage()}
                    try Task.checkCancellation()
                    return .init(stage:"startupWebpage",route:.webpage,elapsedMilliseconds:max(1,Int(((CACurrentMediaTime()-pageStarted)*1000).rounded())),
                        data:data,error:nil,isAuthoritativePlayURLSource:true)
                }catch{
                    return .init(stage:"startupWebpage",route:.webpage,elapsedMilliseconds:max(1,Int(((CACurrentMediaTime()-pageStarted)*1000).rounded())),
                        data:nil,error:error,isAuthoritativePlayURLSource:true)
                }
            },onObservation:{[weak self] observation in
                guard let self,foreground,knownPage != nil,!Task.isCancelled,
                    await self.isPlayURLRequestCurrent(movie,auth:auth,key:key) else{return}
                let attempt=observation.attempt
                if let error=attempt.error,case CatalogError.changedScope=error{return}
                if let route=attempt.route,let ms=attempt.elapsedMilliseconds{
                    if !(attempt.error is CancellationError),(attempt.error as? URLError)?.code != .cancelled {
                        _=await routeOwner.performance.record(route:route,networkClass:environment.networkClass,elapsedMilliseconds:ms,accepted:observation.accepted)
                    }
                }
                if attempt.route == .wbi{
                    if attempt.error==nil,attempt.data != nil{_=await routeOwner.health.recordSuccess()}
                    else if let error=attempt.error{
                        if SharedPiliPlusWBIStartupPolicy.shouldRescue(after:error){await routeOwner.hints.store(.webpageOnly,for:hintKey)}
                        else if let reason=SharedStartupPlayURLRace.wbiHealthFailureReason(for:error){_=await routeOwner.health.recordFailure(reason:reason)}
                    }
                }
            })
        try Task.checkCancellation();guard isPlayURLRequestCurrent(movie,auth:auth,key:key) else{throw CatalogError.changedScope}
        func resolvedWBIWindow(for origin:MacStartupResponseOrigin)->((start:Double,end:Double)?,MacStartupWBIWindowScope) {
            let captured=wbiWindowsBox.withLock{$0}
            return Self.resolveWBIWindowObservation(
                responseOrigin:origin,winningAttemptWindow:captured.winning,lastAttemptWindow:captured.last)
        }
        if let best=result.best {
            let decision=best.resolveDecision(requestedQuality:quality,currentPolicy:Self.startupProjectionPolicy(for:key))
            if decision.hasRequestedMedia || decision.isVerifiedUnavailablePreferredFallback {
                var data=best.data
                if decision.isVerifiedUnavailablePreferredFallback,
                   let fallback=decision.verifiedFallbackCandidate {
                    let selectedQuality=fallback.selectedQuality
                    let video=fallback.videoStream
                    let audio=fallback.audioStream
                    let page:SharedStartupWebpageIdentity?
                    if let knownPage{page=knownPage}else if let pageAuthority{page=try? await pageAuthority()}else{page=nil}
                    try Task.checkCancellation();guard isPlayURLRequestCurrent(movie,auth:auth,key:key) else{throw CatalogError.changedScope}
                    if let page,page.bvid==movie.bvid,page.cid==cid {
                        data.verifiedStartupFallback = .init(bvid:movie.bvid,cid:cid,page:page.page,
                            requestedQuality:quality,selectedQuality:selectedQuality,networkGeneration:key.scope.network.networkGeneration,
                            cachePlatform:Self.startupProofPlatform(key),requiresHardwareDecode:key.scope.requiresHardwareDecode,
                            prefersBackupAudioURL:key.scope.backupAudio,verifiedVideoStream:video,verifiedAudioStream:audio,
                            isCIDBound:data.startupCIDBoundIdentity?.matches(bvid:movie.bvid,cid:cid)==true,
                            excludeBiliMCDN:key.scope.networkSelection.excludeBiliMCDN)
                    }
                }
                let origin=MacStartupResponseOrigin(route:best.responseRoute)
                let (wbiWindow,wbiScope)=resolvedWBIWindow(for:origin)
                return (data,(CACurrentMediaTime()-started)*1000,origin,wbiWindow,wbiScope)
            }
        }
        let terminalErrors=result.observedErrors.filter{!SharedFullPlayURLFallbackTransaction.permitsAuthenticatedContinuation(after:$0)}
        if let unsafe=terminalErrors.first(where:{!SharedFullPlayURLFallbackTransaction.permitsRetainingAuthenticatedCandidate(after:$0)}){
            throw unsafe
        }
        if let transportFailure=terminalErrors.first{
            // The authenticated race already selected a playable, current-scope
            // result. Do not throw it away solely because the optional route
            // timed out; do not launch a further fallback request.
            guard let best=result.best else{throw transportFailure}
            let origin=MacStartupResponseOrigin(route:best.responseRoute)
            let (wbiWindow,wbiScope)=resolvedWBIWindow(for:origin)
            return (best.data,(CACurrentMediaTime()-started)*1000,origin,wbiWindow,wbiScope)
        }
        if !foreground{
            guard let best=result.best else{throw result.lastError ?? BiliAPIError.emptyPlayURL}
            let origin=MacStartupResponseOrigin(route:best.responseRoute)
            let (wbiWindow,wbiScope)=resolvedWBIWindow(for:origin)
            return (best.data,(CACurrentMediaTime()-started)*1000,origin,wbiWindow,wbiScope)
        }
        let retained=result.best?.data
        let operation:@Sendable () async throws->PlayURLData = {[self] in
            try await SharedFullPlayURLFallbackTransaction.run(source:key.scope.streamSource,requestedQuality:quality,
                admission:.authenticatedOnly,initialBest:retained,request:{[self] stage in
                    try await fetchAuthenticatedFullFallbackStage(movie,cid:cid,auth:auth,key:key,quality:quality,stage:stage)
                })
        }
        let data:PlayURLData
        if let deadline=PlayableFallbackDeadlineExperiment.effectiveFullFallbackDeadlineNanoseconds(
            isEnabled:key.scope.fallbackDeadlineEnabled,hasPlayableFallback:retained != nil),let retained{
            data=try await PendingTaskDeadline.value(within:deadline,operation:operation) ?? retained
        }else{data=try await operation()}
        try Task.checkCancellation();guard isPlayURLRequestCurrent(movie,auth:auth,key:key) else{throw CatalogError.changedScope}
        let (wbiWindow,wbiScope)=resolvedWBIWindow(for:.fallbackTransactionUnknown)
        return (data.withoutAudioRecoveryLaneOrigin(),(CACurrentMediaTime()-started)*1000,.fallbackTransactionUnknown,wbiWindow,wbiScope)
    }
    /// The existing configured/explicit web WBI and authenticated legacy lanes.
    /// No alternate identity, app access key, cross-cookie merge or webpage GET.
    private func fetchAuthenticatedFullFallbackStage(_ movie:Movie,cid:Int,auth:BiliAccountCredentialSnapshot,
        key:StartupWarmKey,quality:Int,stage:SharedFullPlayURLFallbackTransaction.Stage) async throws->PlayURLData{
        guard stage == .configuredWBI || stage == .webWBI || stage == .configuredLegacy else{throw CatalogError.rejected}
        let source=stage.source(configured:key.scope.streamSource),configured=key.scope.codec
        let ordered=PlayURLCodecPreference.playbackOrder(for:configured,requestedQuality:quality)
        let fence:@MainActor @Sendable ()->Bool = {[weak self] in
            self?.isPlayURLRequestCurrent(movie,auth:auth,key:key)==true
        }
        try Task.checkCancellation();guard fence() else{throw CatalogError.changedScope}
        let referer="https://www.bilibili.com/video/\(BiliVideoID.canonicalPlayableID(movie.bvid))"
        if stage == .configuredLegacy{
            return try await SharedPlayURLCodecFallbackTransaction.run(requestedQuality:quality,codecPreference:configured,
                ordered:ordered,initialState:(),terminalErrorsStayTerminal:true){[self] codec,_ in
                    let query=BiliSharedPlayURLQuery.standard(bvid:movie.bvid,cid:cid,qn:quality,streamSource:source,codecPreference:codec)
                    let response=try await get(BiliContentEndpoint.playURLPath,query,PlayURLData.self,auth:auth,purpose:.playback,
                        referer:referer,userAgent:BiliSharedPlayURLQuery.userAgent(for:source),extraFence:fence).0
                    if let code=response.code,code != 0 {throw BiliAPIError.api(code:code,message:response.message)}
                    let projection=response.canonicalVariantProjection(policy:Self.startupProjectionPolicy(for:key))
                    let requested=try SharedPlayURLCodecPolicy.requireRequestedQualityIfNeeded(
                        SharedPlayURLCodecPolicy.requirePlayablePayload(response,projection:projection),
                        projection:projection,requestedQuality:quality)
                    guard codec.accepts(requested) else{throw BiliAPIError.emptyPlayURL}
                    return(requested,())
                }
        }
        let keys=try await wbi(auth,purpose:.playback,extraFence:fence)
        return try await SharedPlayURLCodecFallbackTransaction.run(requestedQuality:quality,codecPreference:configured,
            ordered:ordered,initialState:SharedPlayURLCodecFallbackTransaction.WBIState(keys:keys),terminalErrorsStayTerminal:true){[self] codec,current in
                let query=BiliSharedPlayURLQuery.standard(bvid:movie.bvid,cid:cid,qn:quality,streamSource:source,codecPreference:codec)
                var next=current
                let raw:PlayURLData
                let rawProjection:PlayURLData.CanonicalVariantProjection
                do{
                    let response=try await get("/x/player/wbi/playurl",WBISigner.sign(query,keys:current.keys),PlayURLData.self,
                        auth:auth,purpose:.playback,referer:referer,userAgent:BiliSharedPlayURLQuery.userAgent(for:source),extraFence:fence).0
                    if let code=response.code,code != 0 {throw BiliAPIError.api(code:code,message:response.message)}
                    let projection=response.canonicalVariantProjection(policy:Self.startupProjectionPolicy(for:key))
                    let playable=try SharedPlayURLCodecPolicy.requirePlayablePayload(response,projection:projection)
                    raw=playable;rawProjection=projection
                }catch where !current.didRefreshRiskControl && SharedWBIRefreshPolicy.isRiskControlError(error){
                    next.keys=try await refreshPlaybackWBIKeysAfterRiskControl(auth,fence:fence)
                    next.didRefreshRiskControl=true
                    let response=try await get("/x/player/wbi/playurl",WBISigner.sign(query,keys:next.keys),PlayURLData.self,
                        auth:auth,purpose:.playback,referer:referer,userAgent:BiliSharedPlayURLQuery.userAgent(for:source),extraFence:fence).0
                    if let code=response.code,code != 0 {throw BiliAPIError.api(code:code,message:response.message)}
                    let projection=response.canonicalVariantProjection(policy:Self.startupProjectionPolicy(for:key))
                    let playable=try SharedPlayURLCodecPolicy.requirePlayablePayload(response,projection:projection)
                    raw=playable;rawProjection=projection
                }
                let requested=try SharedPlayURLCodecPolicy.requireRequestedQualityIfNeeded(raw,projection:rawProjection,requestedQuality:quality)
                guard codec.accepts(requested) else{throw BiliAPIError.emptyPlayURL}
                return(requested,next)
            }
    }
    /// Manual exact rendition and audio recovery remain one fresh signed request.
    /// No speculative target-quality substitution or automatic codec downgrade.
    private func fetchExactUGCPlaybackRaw(_ movie:Movie,cid:Int,auth:BiliAccountCredentialSnapshot,
        key:StartupWarmKey,quality:Int,extraFence:@escaping @MainActor @Sendable ()->Bool) async throws->PlayURLData {
        let fence:@MainActor @Sendable ()->Bool = {[weak self] in
            self?.isPlayURLRequestCurrent(movie,auth:auth,key:key) == true && extraFence()
        }
        try Task.checkCancellation();guard fence() else{throw CatalogError.changedScope}
        let keys=try await wbi(auth,purpose:.playback,extraFence:fence)
        let params=BiliSharedPlayURLQuery.standard(bvid:movie.bvid,cid:cid,qn:quality,streamSource:key.scope.streamSource,
            codecPreference:.automatic,tryLook:!auth.isLoggedIn)
        let requestStartedAt=DispatchTime.now().uptimeNanoseconds
        let response=try await get("/x/player/wbi/playurl",WBISigner.sign(params,keys:keys),PlayURLData.self,
            auth:auth,purpose:.playback,referer:"https://www.bilibili.com/video/\(BiliVideoID.canonicalPlayableID(movie.bvid))",
            userAgent:BiliSharedPlayURLQuery.userAgent(for:key.scope.streamSource),extraFence:fence).0
        try Task.checkCancellation();guard fence() else{throw CatalogError.changedScope}
        var verified=try SharedPlayURLCodecPolicy.requirePlayablePayload(response,required:false)
        if let scope=MPVExhaustedAudioLaneRecovery.OriginScope(bvid:movie.bvid,cid:cid,accountMID:auth.accountMID,
            credentialVersion:auth.version,networkGeneration:key.scope.network.networkGeneration,
            configured:key.scope.streamSource,authenticated:auth.isLoggedIn) {
            // Catalog.get owns one actual credential-epoch URLSession task; no
            // generic read coalescer is used in this exact recovery endpoint.
            verified.audioRecoveryLaneOrigin = .init(scope:scope,profile:.standardWBI(key.scope.streamSource),
                requestStartedAt:requestStartedAt,transportUncoalesced:true)
        }
        return verified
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
    /// Completion only: reuse the normal authenticated PGC metadata path.
    func completionPGCSeason(_ movie:Movie,plan:MacDeclaredPlaybackPlan) async throws -> PgcSeasonInfo {
        guard let ep=movie.pgcEpisodeID,ep>0,isCurrent(plan) else{throw CatalogError.changedScope}
        let auth=snapshot()
        let route=PgcSeasonRoute(episodeID:ep,seasonID:movie.pgcSeasonID,title:movie.title,cover:movie.pic)
        let season=try await fetchPGCSeason(route:route,auth:auth,scope:plan.scope)
        try Task.checkCancellation()
        guard isCurrent(plan),snapshot()==auth else{throw CatalogError.changedScope}
        return season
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
        pgcMetadataSeed=PGCMetadataSeed(video:video,episodes:Self.fullscreenPGCEpisodes(season),auth:auth,network:scope,expiresAt:Date().addingTimeInterval(20))
        return (Movie(video),cid)
    }
    private static func fullscreenPGCEpisodes(_ season:PgcSeasonInfo)->[VideoItem] {
        season.allPlayableEpisodes.compactMap { $0.videoItem(in:season) }.filter { ($0.pgcEpisodeID ?? 0)>0 }
    }
    private func fetchPGCStartupData(_ movie:Movie,selectedCID:Int?,auth:BiliAccountCredentialSnapshot,
        key:StartupWarmKey) async throws -> StartupData {
        guard let ep=movie.pgcEpisodeID,ep>0,snapshot()==auth,key.scope.network.isCurrent(),
              startupKey(movie,auth:auth)==key else{throw CatalogError.changedScope}
        let start=CACurrentMediaTime()
        let video:VideoItem
        let episodes:[VideoItem]
        if let seed=pgcMetadataSeed,seed.auth==auth,seed.network==key.scope.network,
           seed.expiresAt>Date(),seed.video.pgcEpisodeID==ep,seed.video.pgcSeasonID==movie.pgcSeasonID,
           seed.video.bvid==movie.bvid,seed.video.cid==movie.startupCID {
            pgcMetadataSeed=nil
            video=seed.video
            episodes=seed.episodes
        }else{
            let route=PgcSeasonRoute(episodeID:ep,seasonID:movie.pgcSeasonID,title:movie.title,cover:movie.pic)
            let season=try await fetchPGCSeason(route:route,auth:auth,scope:key.scope.network)
            video=try selectedPGCVideo(route:route,season:season)
            episodes=Self.fullscreenPGCEpisodes(season)
        }
        try Task.checkCancellation()
        guard snapshot()==auth,key.scope.network.isCurrent(),startupKey(movie,auth:auth)==key else{throw CatalogError.changedScope}
        guard let cid=video.cid,cid>0,video.bvid==movie.bvid,video.pgcEpisodeID==ep,
              selectedCID==nil || selectedCID==cid,
              movie.startupCID==nil || movie.startupCID==cid else{throw PgcEpisodePlaybackError.unavailable}
        let details=Details(cid:cid,desc:video.desc,pages:video.pages,dimension:video.dimension,aid:video.aid,
            title:video.title,owner:video.owner,stat:video.stat,bvid:video.bvid,pgcEpisodes:episodes)
        let detailWorkMs=(CACurrentMediaTime()-start)*1000
        let playStart=CACurrentMediaTime()
        let raw=try await fetchPGCPlaybackRaw(movie,cid:cid,auth:auth,key:key,
            quality:key.preferredQuality ?? SharedPlaybackQualityPreference.defaultPreferred,codec:key.scope.codec)
        return StartupData(details:details,cid:cid,raw:raw,
            expiresAt:PlayURLMediaExpiration.expirationDate(for:raw,storedAt:Date(),fallbackTTL:StartupSpeculationPolicy.readyTTL),
            detailWorkMs:detailWorkMs,playURLWorkMs:(CACurrentMediaTime()-playStart)*1000,completedAt:CACurrentMediaTime(),completedDate:Date(),requestSource:.foreground,responseOrigin:.pgc)
    }
    /// The existing account-owned WBI transport and shared codec policy, with the
    /// dedicated PGC endpoint. Explicit API denial is terminal; no alternative API.
    private func fetchPGCPlaybackRaw(_ movie:Movie,cid:Int,auth:BiliAccountCredentialSnapshot,key:StartupWarmKey,
        quality:Int,codec:VideoCodecPreference,exactRendition:Bool=false,extraFence:(@MainActor @Sendable ()->Bool)?=nil) async throws -> PlayURLData {
        guard let ep=movie.pgcEpisodeID,ep>0,cid>0 else{throw PgcEpisodePlaybackError.unavailable}
        let fence:@MainActor @Sendable ()->Bool = {[weak self] in
            self?.isPlayURLRequestCurrent(movie,auth:auth,key:key) == true && (extraFence?() ?? true)
        }
        func validate()throws{
            try Task.checkCancellation()
            guard fence() else{throw CatalogError.changedScope}
        }
        try validate()
        var keys=try await wbi(auth,purpose:.playback,extraFence:fence)
        try validate()
        var refreshedKeys=false,lastError:Error?,best:PlayURLData?
        let referer=BiliSharedPGCRequest.referer(seasonID:movie.pgcSeasonID,epID:ep)
        for preference in PlayURLCodecPreference.playbackOrder(for:codec,requestedQuality:quality){
            try validate()
            let query=BiliSharedPGCRequest.playQuery(bvid:movie.bvid,cid:cid,seasonID:movie.pgcSeasonID,epID:ep,
                requestedQuality:quality,platform:key.scope.streamSource.playURLPlatform,codec:preference)
            do{
                let response:PgcPlayURLResult
                do{
                    response=try await get(BiliSharedPGCRequest.playURLPath,WBISigner.sign(query,keys:keys),PgcPlayURLResult.self,
                        auth:auth,purpose:.playback,referer:referer,userAgent:BiliSharedPlayURLQuery.userAgent(for:key.scope.streamSource),extraFence:fence).0
                }catch where !refreshedKeys && SharedWBIRefreshPolicy.isRiskControlError(error){
                    refreshedKeys=true
                    try validate()
                    keys=try await refreshPlaybackWBIKeysAfterRiskControl(auth,fence:fence)
                    try validate()
                    response=try await get(BiliSharedPGCRequest.playURLPath,WBISigner.sign(query,keys:keys),PgcPlayURLResult.self,
                        auth:auth,purpose:.playback,referer:referer,userAgent:BiliSharedPlayURLQuery.userAgent(for:key.scope.streamSource),extraFence:fence).0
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
        expectedAuth auth: BiliAccountCredentialSnapshot,permitsExplicitRawOverlap:Bool=true,
        referenceOwner:SharedReferenceOwnerAuthority?=nil,referenceConfirmedAt:Double?=nil) async throws -> (Movie, Int?, ResolvedSearchDetailReceipt?) {
        try Task.checkCancellation()
        guard snapshot() == auth,referenceOwner?.isLive ?? true else { throw CatalogError.changedScope }
        // Ordinary BV opens already fetch detail through the playback pipeline.
        let admission=BiliPlaybackLinkAdmission(bvid:bvid,aid:aid,page:page,cid:cid)
        let query:[String:String]
        switch admission.lookup {
        case .deferred(let bvid): return (Movie(bvid:bvid,title:bvid,pic:nil,owner:nil),nil,nil)
        case .bvid(let value): query=["bvid":value]
        case .aid(let value): query=["aid":String(value)]
        case .invalid: throw CatalogError.rejected
        }
        let scope=currentStartupWarmScope(auth:auth)
        let quality=SharedPlaybackQualityPreference.storedTarget(in:referenceAuthority.defaults,networkClass:PlaybackEnvironment.current.networkClass)
        // When the search link already carries an explicit (bvid, cid), start the audited
        // off-MainActor WBI PlayURL request in parallel with /view and adopt it ONLY after
        // /view confirms exact (bvid, cid), non-PGC, and unchanged scope.
        let viewNetworkWindowBox=OSAllocatedUnfairLock<(start:Double,end:Double)?>(initialState:nil)
        let resolved=try await admission.resolve(begin:{ candidate -> BiliPlaybackLinkAdmission.Pending<SharedExplicitLinkRawReservation<StartupWarmKey,PreloadedSearchWBI>>? in
            guard permitsExplicitRawOverlap,scope.network.isCurrent(),referenceOwner?.isLive ?? true else{return nil}
            let bvid=candidate.bvid, explicitCID=candidate.cid
            let provisionalKey=Self.buildStartupKey(bvid:bvid,auth:auth,authority:referenceAuthority)
            // Exact immutable committed READY already carries a current
            // signed PlayURL. The actual /view still validates link part and
            // presentation metadata, but do not issue redundant speculative
            // WBI. If READY expires/evicts in the meantime, the ordinary
            // authoritative stream claim starts one foreground fallback.
            if let ready=startupBroker.freshReady(for:provisionalKey,now:Date()),
               ready.retentionClass == .openedStartup,ready.value.cid==explicitCID,
               ready.value.details.bvid==bvid,
               let verified=try? admission.verifiedPart(actualBVID:bvid,actualAID:ready.value.details.aid,
                   defaultCID:ready.value.details.cid,pages:ready.value.details.pages),
               verified==candidate,
               ready.value.raw.canonicalVariantProjection(policy:Self.startupProjectionPolicy(for:provisionalKey))
                   .hasPlayableMediaQuality(quality) {
                return nil
            }
            let initialQueryQuality=SharedPiliPlusWBIStartupPolicy.primaryProbeQuality(requestedQuality:quality)
            if let prepared=buildOffMainStartupWBIRequest(bvid:bvid,cid:explicitCID,queryQuality:initialQueryQuality,auth:auth,key:provisionalKey),
               let reservation=SharedExplicitLinkRawReservation<StartupWarmKey,PreloadedSearchWBI>(part:candidate,scope:provisionalKey) {
                let handle=PreloadedSearchWBI(cid:explicitCID,queryQuality:initialQueryQuality,keys:prepared.keys,key:provisionalKey,
                    rawOwnerID:reservation.ownerID)
                guard reservation.attach(handle,cancel:{handle.cancel()}) else{return nil}
                let routeOwner=routeOwner(for:provisionalKey.scope)
                let hintKey=StartupWBIRouteHintKey(bvid:bvid,cid:explicitCID,requestedQuality:quality,accountMID:auth.accountMID,credentialVersion:auth.version)
                let networkClass=PlaybackEnvironment.current.networkClass
                let rawOwnerID=reservation.ownerID
                let preflightTask=Task.detached(priority:PlaybackEntryIntent.confirmedDemand.priority) {
                    await Self.executeOffMainStartupPreflight(
                        routeOwner:routeOwner,hintKey:hintKey,canSuppressWBI:true,
                        networkClass:networkClass,initialRequest:prepared.request,rawOwnerID:rawOwnerID,
                        rawAdmissionCurrent:{(referenceOwner?.isLive ?? true) && reservation.permitsProducer(ownerID:rawOwnerID)},
                        onHTTPTask:{ handle.attachHTTP($0) })
                }
                handle.attachPreflight(preflightTask)
                return .init(handle:reservation,cancel:{reservation.retire()})
            }
            return nil
        },fetch:{
            let read=try await self.resolveSearchDetailOffMain(query,auth:auth,expectedScope:scope,expectedQuality:quality,
                referenceOwner:referenceOwner,onNetworkWindow:{start,end in viewNetworkWindowBox.withLock{$0=(start,end)}})
            if let owner=referenceOwner,let confirmedAt=referenceConfirmedAt,
               let window=viewNetworkWindowBox.withLock({$0}),window.start>=confirmedAt,window.end>=window.start,
               read.decodedAt>=window.end,read.actorReturnedAt>=read.decodedAt {
                func ms(_ value:Double)->String{String(format:"%.1f",(value-confirmedAt)*1000)}
                SharedRelayMetrics.record(.manifestStage,metricsID:read.item.bvid,message:
                    "referenceDetailTimingV1 owner=\(owner.id.uuidString) viewStartMs=\(ms(window.start)) viewEndMs=\(ms(window.end)) decodedMs=\(ms(read.decodedAt)) actorReturnedMs=\(ms(read.actorReturnedAt))")
            }
            return (item:read.item,movie:Movie(read.item))
        },verify:{ detail in
            let item=detail.item
            guard self.snapshot()==auth,referenceOwner?.isLive ?? true else{throw CatalogError.changedScope}
            guard Self.watchPage(detail.movie) != nil else{throw CatalogError.rejected}
            do { return try admission.verifiedPart(actualBVID:item.bvid,actualAID:item.aid,defaultCID:item.cid,pages:item.pages) }
            catch is BiliPlaybackLinkAdmission.IdentityMismatch { throw CatalogError.rejected }
        })
        let item=resolved.detail.item, movie=resolved.detail.movie, selected=resolved.part?.cid
        let parallelReservation=resolved.pending?.handle
        var adoptedParallelWBI=false
        defer { if !adoptedParallelWBI { parallelReservation?.retire() } }
        let key=startupKey(movie,auth:auth)
        // A changed environment, absent default CID, or PGC route is not
        // eligible for this UGC receipt; preserve the normal fetch path.
        guard !movie.isPGC,key.scope==scope,key.preferredQuality==quality,scope.network.isCurrent(),
              let defaultCID=item.cid,defaultCID>0 else{return(movie,selected,nil)}
        let details=Details(cid:defaultCID,desc:item.desc,pages:item.pages,dimension:item.dimension,aid:item.aid,
            ugcSeason:item.ugcSeason,title:item.title,owner:item.owner,stat:item.stat,bvid:item.bvid)
        let verifiedReservation:SharedExplicitLinkRawReservation<StartupWarmKey,PreloadedSearchWBI>?
        if let parallelReservation,let selected,parallelReservation.part.cid==selected,
           parallelReservation.verify(admission:admission,authoritativeBVID:item.bvid,
               authoritativeAID:item.aid,defaultCID:item.cid,pages:item.pages,currentScope:key) {
            adoptedParallelWBI=true
            verifiedReservation=parallelReservation
        }else{verifiedReservation=nil}
        return (movie,selected,ResolvedSearchDetailReceipt(details:details,key:key,account:auth,
            requestedCID:selected,expiresAt:Date().addingTimeInterval(20),
            preflightReservation:verifiedReservation,viewNetworkWindow:viewNetworkWindowBox.withLock{$0}))
    }
    nonisolated struct OffMainColdDemandContext:Sendable {
        let ownerID:UUID
        let bvid:String?
        let aid,page,cid:Int?
        let confirmedAt:Double
        let issuedAt:UInt64
        let scope:SharedForegroundLinkScope?
        let startupScope:StartupWarmScope
        let wantsPlayback:Bool
        let coldScopeIsCurrent:@Sendable ()->Bool
    }
    nonisolated static func admitColdStartupProof(
        demand:OffMainColdDemandContext,
        ownerCurrent:Bool,
        movie:Movie,
        details:Details,
        cid:Int,
        raw:PlayURLData,
        completedAt:Double,
        entryIntent:PlaybackLoadEntryIntent,
        selectedCID:Int?,
        resolvedSearchDetailsUsed:Bool,
        key:StartupWarmKey,
        quality:Int,
        cacheDisposition:String,
        requestSource:StartupPlayURLRequestSource,
        responseOrigin:MacStartupResponseOrigin
    )->ReferenceColdStartupProof? {
        guard ownerCurrent,demand.wantsPlayback,demand.coldScopeIsCurrent(),
              let authenticatedScope=demand.scope,demand.startupScope==key.scope,
              let actualOrigin=raw.audioRecoveryLaneOrigin,
              details.bvid==movie.bvid,
              actualOrigin.requestStartedAt>=demand.issuedAt,
              authenticatedScope.requestedQuality==quality,
              authenticatedScope.matches(actualOrigin.scope,bvid:movie.bvid,cid:cid)
        else{return nil}
        let exactInput=(demand.bvid==nil || demand.bvid==movie.bvid)
            && (demand.aid==nil || demand.aid==details.aid)
            && (demand.bvid != nil || demand.aid != nil)
        let explicitRequestedPart=(demand.cid==cid || (demand.cid==nil && demand.page != nil &&
            details.pages?.contains(where:{$0.page==demand.page && $0.cid==cid})==true))
        let entryAllowed=entryIntent == .newOpen && demand.cid==nil && demand.page==nil
            || entryIntent == .manualPage && resolvedSearchDetailsUsed && selectedCID==cid && explicitRequestedPart
        let decision=SharedForegroundStartupAdmission.disposition(entryAllowed:entryAllowed,
            cacheMiss:cacheDisposition=="miss",foreground:requestSource == .foreground,
            responseIsWBI:responseOrigin == .wbi,
            identityMatches:exactInput && cid>0 && completedAt.isFinite &&
                completedAt>=demand.confirmedAt && completedAt-demand.confirmedAt<=30)
        guard decision == .admitted else{return nil}
        return ReferenceColdStartupProof(ownerID:demand.ownerID,entry:entryIntent,bvid:movie.bvid,
            cid:cid,requestedQuality:quality,origin:actualOrigin)
    }

    /// Authorizes target-position-independent transport optimizations
    /// (`EarlyDASHReservation`, single-open `localAudio`, and video
    /// `MPVVideoOpenRangeHandoff`) off `@MainActor` for foreground confirmed-demand
    /// WBI opens including `.historyContinuation` and `resume > 0`, without
    /// minting a zero-start `ReferenceColdStartupProof`.
    nonisolated static func permitsOffMainTransportOptimization(
        demand:OffMainColdDemandContext,
        ownerCurrent:Bool,
        movie:Movie,
        cid:Int,
        raw:PlayURLData,
        completedAt:Double,
        entryIntent:PlaybackLoadEntryIntent,
        key:StartupWarmKey,
        quality:Int,
        responseOrigin:MacStartupResponseOrigin
    )->Bool {
        guard ownerCurrent,demand.wantsPlayback,demand.coldScopeIsCurrent(),!movie.isPGC,
              let authenticatedScope=demand.scope,demand.startupScope==key.scope,
              let actualOrigin=raw.audioRecoveryLaneOrigin,
              cid>0,
              responseOrigin == .wbi,
              actualOrigin.requestStartedAt>=demand.issuedAt,
              authenticatedScope.requestedQuality==quality,
              authenticatedScope.matches(actualOrigin.scope,bvid:movie.bvid,cid:cid),
              entryIntent == .newOpen || entryIntent == .historyContinuation || entryIntent == .manualPage,
              completedAt.isFinite,completedAt>=demand.confirmedAt,completedAt-demand.confirmedAt<=30
        else{return false}
        return (demand.bvid==nil || demand.bvid==movie.bvid)
            && (demand.aid==nil || movie.aid==nil || demand.aid==movie.aid)
            && (demand.bvid != nil || demand.aid != nil)
    }

    /// Immutable snapshot captured synchronously on `@MainActor` at `t=0` for a
    /// guaranteed startup-cache MISS. Executing the resulting pipeline requires
    /// zero `@MainActor` hops through `/view` decode, WBI `playurl` adoption or
    /// fetch, `MacDeclaredPlaybackPlan` construction, and optional early DASH
    /// reservation launch.
    nonisolated struct OffMainMissPreparation:@unchecked Sendable {
        let targetBVID:String
        let admission:BiliPlaybackLinkAdmission
        let seed:Movie?
        let explicitCID:Int?
        let requestedEntry:PlaybackLoadEntryIntent?
        let entryDecision:SharedPlaybackEntryDecision?
        let requestedResume:Double?
        let wantsPlayback:Bool
        let auth:BiliAccountCredentialSnapshot
        let key:StartupWarmKey
        let epoch:DesktopCredentialEpoch
        fileprivate let routeOwner:StartupRouteOwner
        let liveProbeEvidence:SharedPlaybackCDNLiveProbeOwner.Evidence
        let wbiKeys:WBIKeys?
        let pendingRiskSync:Task<UInt64,Never>?
        let detailRequest:URLRequest
        let apiBase:URL
        let account:SessionStore
        let authority:SharedReferenceCatalogAuthority
        let session:URLSession
        let risk:BiliAPIRiskControl
        let environment:PlaybackEnvironment
        let demandOrder:UInt64
        let confirmedAt:Double
        let ownerAuthority:SharedReferenceOwnerAuthority
        let coldDemand:OffMainColdDemandContext
        let extraOwnerCurrent:@Sendable ()->Bool
        let permitsExplicitRawOverlap:Bool
        let startedAt:Double
        let scopeEndAt:Double
        let cacheEndAt:Double

        func ownerCurrentOffMain()->Bool {
            guard !Task.isCancelled,!epoch.isRetired,ownerAuthority.isLive,extraOwnerCurrent() else{return false}
            let policy=authority.accountPolicy()
            let liveScope=account.requestAccountScope(for:.playback,multiAccountEnabled:policy.multiAccountEnabled,
                guestModeEnabled:policy.guestModeEnabled)
            guard liveScope==epoch.scope,liveScope.credential==auth,key.scope.network.isCurrent() else{return false}
            return DesktopCatalog.referenceStartupKeyIsCurrent(bvid:targetBVID,auth:liveScope.credential,key:key,authority:authority)
        }
    }

    nonisolated struct OffMainMissCompleted:Sendable {
        let movie:Movie
        let details:Details
        let selectedCID:Int?
        let actualCID:Int
        let decision:SharedPlaybackEntryDecision
        let plan:MacDeclaredPlaybackPlan
        fileprivate let startupData:StartupData
        let coldProof:ReferenceColdStartupProof?
        let searchReturnedAt:Double
        let streamRequestedAt:Double
        let offMainPreReturnAt:Double
        let readyAt:Double
        let viewDecodedAt:Double
        let confirmedAt:Double
        let reuseHintLabel:String
        let demandOrder:UInt64
        let foregroundTiming:SharedForegroundPlayURLTiming
    }

    nonisolated struct OffMainMissFallback:Sendable {
        let movie:Movie
        let selectedCID:Int?
        let details:Details?
        let viewNetworkWindow:(start:Double,end:Double)?
        let searchReturnedAt:Double
        let offMainPreReturnAt:Double
        let completedWBI:PreloadedSearchWBI?
        init(movie:Movie,selectedCID:Int?,details:Details?,
             viewNetworkWindow:(start:Double,end:Double)?,searchReturnedAt:Double,
             offMainPreReturnAt:Double=CACurrentMediaTime(),
             completedWBI:PreloadedSearchWBI?=nil) {
            self.movie=movie;self.selectedCID=selectedCID;self.details=details
            self.viewNetworkWindow=viewNetworkWindow;self.searchReturnedAt=searchReturnedAt
            self.offMainPreReturnAt=offMainPreReturnAt
            self.completedWBI=completedWBI
        }
    }

    nonisolated enum OffMainMissResult:Sendable {
        case ready(OffMainMissCompleted)
        case fallbackToMainActorStream(OffMainMissFallback)
    }

    /// Synchronously checks that the startup broker has neither a READY nor a
    /// pending JOINED entry for this `bvid` and snapshots all immutable inputs
    /// needed to run the hot MISS path completely off `@MainActor`.
    /// Returns `nil` for READY/JOINED hits, PGC routes, or inputs without a
    /// known `bvid`, preserving the existing `@MainActor` `stream()` path 100%.
    func prepareOffMainMissStartup(
        bvid:String?,aid:Int?,page:Int?,cid:Int?,seed:Movie?,
        requestedEntry:PlaybackLoadEntryIntent?,entryDecision:SharedPlaybackEntryDecision?,
        requestedResume:Double?,wantsPlayback:Bool,expectedAuth auth:BiliAccountCredentialSnapshot,
        ownerAuthority:SharedReferenceOwnerAuthority,coldDemand:OffMainColdDemandContext,
        extraOwnerCurrent:@escaping @Sendable ()->Bool
    ) throws -> OffMainMissPreparation? {
        try Task.checkCancellation()
        guard snapshot()==auth,ownerAuthority.isLive else{throw CatalogError.changedScope}
        let targetBVID=seed?.bvid ?? bvid
        guard let targetBVID,!targetBVID.isEmpty else{return nil}
        if let seed {
            guard !seed.isPGC,Self.watchPage(seed) != nil else{return nil}
        }
        let admission=BiliPlaybackLinkAdmission(bvid:bvid,aid:aid,page:page,cid:cid)
        let detailQuery:[String:String]
        if let seed {
            detailQuery=["bvid":seed.bvid]
        }else{
            switch admission.lookup {
            case .deferred(let value),.bvid(let value):detailQuery=["bvid":value]
            case .aid,.invalid:return nil
            }
        }
        let startedAt=CACurrentMediaTime()
        let key=Self.buildStartupKey(bvid:targetBVID,auth:auth,authority:referenceAuthority)
        guard key.scope.network.isCurrent() else{throw CatalogError.changedScope}
        let scopeEndAt=CACurrentMediaTime()
        trimReadyStartupPackages()
        // Never intercept READY or JOINED (pending) broker entries: the existing
        // stream() path owns READY proofs, pending joins, and standby bindings.
        guard startupBroker.ready(for:key)==nil,startupBroker.pending(for:key)==nil else{return nil}
        cancelPendingStartupWarmup()
        let cacheEndAt=CACurrentMediaTime()
        let epoch=try context(for:auth,purpose:.playback)
        let wbiKeys=cachedOffMainWBIKeys(for:auth,epoch:epoch)
        scheduleRiskEpochSync()
        let detailRequest=try protectedGETRequest(BiliContentEndpoint.detailPath,detailQuery,auth:auth,purpose:.playback)
        let resolvedRequestedEntry=entryDecision?.entry ?? requestedEntry
        let hasExplicitResumeCID:Bool = {
            guard resolvedRequestedEntry == .historyContinuation else { return false }
            if let cid, cid > 0 { return true }
            if let seed, let seedCID = seed.startupCID, seedCID > 0 { return true }
            return false
        }()
        let permitsExplicitRawOverlap=resolvedRequestedEntry == nil
            || resolvedRequestedEntry == .newOpen
            || resolvedRequestedEntry == .manualPage
            || hasExplicitResumeCID
        return OffMainMissPreparation(
            targetBVID:targetBVID,admission:admission,seed:seed,explicitCID:cid,
            requestedEntry:requestedEntry,entryDecision:entryDecision,requestedResume:requestedResume,
            wantsPlayback:wantsPlayback,auth:auth,key:key,epoch:epoch,
            routeOwner:routeOwner(for:key.scope),liveProbeEvidence:currentLiveProbeEvidence(),
            wbiKeys:wbiKeys,pendingRiskSync:riskEpochSyncTask,detailRequest:detailRequest,
            apiBase:apiBase,account:account,authority:referenceAuthority,session:session,risk:risk,
            environment:PlaybackEnvironment.current,demandOrder:SharedStartupCacheWriteOrder.next(),
            confirmedAt:coldDemand.confirmedAt,ownerAuthority:ownerAuthority,coldDemand:coldDemand,
            extraOwnerCurrent:extraOwnerCurrent,permitsExplicitRawOverlap:permitsExplicitRawOverlap,
            startedAt:startedAt,scopeEndAt:scopeEndAt,cacheEndAt:cacheEndAt)
    }

    nonisolated static func executeOffMainMissStartup(
        _ prep:OffMainMissPreparation,
        onColdPlanReady:(@Sendable (MacDeclaredPlaybackPlan,ReferenceColdStartupProof?,Movie,Int,PlaybackLoadEntryIntent,Int?)->Void)?=nil
    ) async throws -> OffMainMissResult {
        try Task.checkCancellation()
        guard prep.ownerCurrentOffMain() else{throw CatalogError.changedScope}
        let quality=prep.key.preferredQuality ?? SharedPlaybackQualityPreference.defaultPreferred
        let initialQueryQuality=SharedPiliPlusWBIStartupPolicy.primaryProbeQuality(requestedQuality:quality)
        let detailStart=CACurrentMediaTime()
        var foregroundTiming=SharedForegroundPlayURLTiming(startedAt:prep.startedAt)
        foregroundTiming.scopeBegin=prep.startedAt
        foregroundTiming.scopeEnd=prep.scopeEndAt
        foregroundTiming.cacheBegin=prep.scopeEndAt
        foregroundTiming.cacheEnd=prep.cacheEndAt
        foregroundTiming.requestBegin=detailStart

        // 1) Launch optional parallel off-main WBI overlap (explicit link CID or card seed CID).
        var linkReservation:SharedExplicitLinkRawReservation<StartupWarmKey,PreloadedSearchWBI>?
        var cardHintedCID:Int?
        var cardHintedWBI:PreloadedSearchWBI?
        if let keys=prep.wbiKeys {
            if prep.seed == nil,prep.permitsExplicitRawOverlap,
               let candidate=prep.admission.overlapCandidate,
               let req=makeSignedOffMainWBIURLRequest(bvid:candidate.bvid,cid:candidate.cid,queryQuality:initialQueryQuality,
                   keys:keys,auth:prep.auth,apiBase:prep.apiBase),
               let reservation=SharedExplicitLinkRawReservation<StartupWarmKey,PreloadedSearchWBI>(part:candidate,scope:prep.key) {
                let handle=PreloadedSearchWBI(cid:candidate.cid,queryQuality:initialQueryQuality,keys:keys,key:prep.key,
                    rawOwnerID:reservation.ownerID)
                if reservation.attach(handle,cancel:{handle.cancel()}) {
                    let rawOwnerID=reservation.ownerID
                    let initialReq:OffMainStartupWBIRequest=(candidate.bvid,prep.auth,prep.key,req,prep.account,prep.epoch,
                        prep.session,prep.risk,prep.pendingRiskSync,prep.authority)
                    let hintKey=StartupWBIRouteHintKey(bvid:candidate.bvid,cid:candidate.cid,requestedQuality:quality,
                        accountMID:prep.auth.accountMID,credentialVersion:prep.auth.version)
                    let preflightTask=Task.detached(priority:PlaybackEntryIntent.confirmedDemand.priority) {
                        await Self.executeOffMainStartupPreflight(
                            routeOwner:prep.routeOwner,hintKey:hintKey,canSuppressWBI:true,
                            networkClass:prep.environment.networkClass,initialRequest:initialReq,rawOwnerID:rawOwnerID,
                            rawAdmissionCurrent:{prep.ownerCurrentOffMain() && reservation.permitsProducer(ownerID:rawOwnerID)},
                            onHTTPTask:{handle.attachHTTP($0)})
                    }
                    handle.attachPreflight(preflightTask)
                    linkReservation=reservation
                }
            } else if prep.permitsExplicitRawOverlap,let seed=prep.seed,
                      let hinted=SharedStartupSeedCID.requestHint(bvid:seed.bvid,seedCID:seed.startupCID,selectedCID:prep.explicitCID),
                      let req=makeSignedOffMainWBIURLRequest(bvid:seed.bvid,cid:hinted,queryQuality:initialQueryQuality,
                          keys:keys,auth:prep.auth,apiBase:prep.apiBase) {
                let handle=PreloadedSearchWBI(cid:hinted,queryQuality:initialQueryQuality,keys:keys,key:prep.key)
                let initialReq:OffMainStartupWBIRequest=(seed.bvid,prep.auth,prep.key,req,prep.account,prep.epoch,
                    prep.session,prep.risk,prep.pendingRiskSync,prep.authority)
                let hintKey=StartupWBIRouteHintKey(bvid:seed.bvid,cid:hinted,requestedQuality:quality,
                    accountMID:prep.auth.accountMID,credentialVersion:prep.auth.version)
                let preflightTask=Task.detached(priority:PlaybackEntryIntent.confirmedDemand.priority) {
                    await Self.executeOffMainStartupPreflight(
                        routeOwner:prep.routeOwner,hintKey:hintKey,canSuppressWBI:false,
                        networkClass:prep.environment.networkClass,initialRequest:initialReq,
                        rawAdmissionCurrent:{prep.ownerCurrentOffMain()},
                        onHTTPTask:{handle.attachHTTP($0)})
                }
                handle.attachPreflight(preflightTask)
                cardHintedCID=hinted
                cardHintedWBI=handle
            }
        }
        defer {
            linkReservation?.retire()
            cardHintedWBI?.cancel()
        }

        // 2) Fetch & decode authoritative /view completely off @MainActor.
        let viewNetworkWindowBox=OSAllocatedUnfairLock<(start:Double,end:Double)?>(initialState:nil)
        let viewRead=try await withTaskCancellationHandler {
            if let pendingRiskSync=prep.pendingRiskSync { _ = await pendingRiskSync.value }
            return try await Self.readProtectedOffMain(VideoItem.self,request:prep.detailRequest,
                session:prep.session,epoch:prep.epoch,risk:prep.risk,
                ownerCurrent:{prep.ownerCurrentOffMain()},
                onNetworkWindow:{start,end in viewNetworkWindowBox.withLock{$0=(start,end)}})
        } onCancel: {
            linkReservation?.retire()
            cardHintedWBI?.cancel()
        }
        try Task.checkCancellation()
        guard prep.ownerCurrentOffMain() else{throw CatalogError.changedScope}
        let item=viewRead.payload
        let viewWindow=viewNetworkWindowBox.withLock{$0}
        let searchReturnedAt=CACurrentMediaTime()

        let movie:Movie
        let selectedCID:Int?
        if let seed=prep.seed {
            movie=seed;selectedCID=prep.explicitCID
        }else{
            let resolvedMovie=Movie(item)
            guard Self.watchPage(resolvedMovie) != nil else{throw CatalogError.rejected}
            let part:BiliPlaybackLinkAdmission.ExactPart?
            do {
                part=try prep.admission.verifiedPart(actualBVID:item.bvid,actualAID:item.aid,defaultCID:item.cid,pages:item.pages)
            } catch is BiliPlaybackLinkAdmission.IdentityMismatch {
                throw CatalogError.rejected
            }
            movie=resolvedMovie;selectedCID=part?.cid
        }
        if movie.isPGC {
            return .fallbackToMainActorStream(.init(movie:movie,selectedCID:selectedCID,details:nil,
                viewNetworkWindow:viewWindow,searchReturnedAt:searchReturnedAt,
                offMainPreReturnAt:CACurrentMediaTime()))
        }
        guard item.bvid==prep.targetBVID,let defaultCID=item.cid,defaultCID>0 else{throw CatalogError.rejected}
        let actualCID=selectedCID ?? defaultCID
        guard actualCID>0,actualCID==defaultCID || item.pages?.contains(where:{$0.cid==actualCID})==true else{
            throw CatalogError.rejected
        }
        let details=Details(cid:defaultCID,desc:item.desc,pages:item.pages,dimension:item.dimension,aid:item.aid,
            ugcSeason:item.ugcSeason,title:item.title,owner:item.owner,stat:item.stat,bvid:item.bvid)
        let decision=prep.entryDecision ?? SharedPlaybackEntryDecision.resolve(
            requestedEntry:prep.requestedEntry,explicitResume:prep.requestedResume != nil,
            preferredCID:selectedCID,previousBVID:nil,nextBVID:movie.bvid,
            previousWantsPlayback:false,autoplay:prep.wantsPlayback,playbackIntentOverride:nil)
        let entry=decision.entry
        let streamRequestedAt=CACurrentMediaTime()
        let detailWorkMs=prep.seed != nil ? (searchReturnedAt-detailStart)*1000 : 0

        // 3) Adopt parallel WBI OR run serial WBI completely off @MainActor.
        let playURLStartedAt=CACurrentMediaTime()
        var wbiOutcome:PreloadedSearchWBI.OffMainWBIHTTPOutcome?
        var wbiKeysUsed:WBIKeys?
        var wbiStartedAt:CFTimeInterval=playURLStartedAt
        var wbiSuppression:StartupWBISuppressionStatus?
        var wbiHint:StartupWBIRouteHint?
        var wbiDecision:StartupPlayURLSchedulingDecision?
        var adoptedParallelWBI=false
        var reuseHintLabel="serialNoSeed"

        func fallback(reusingCompletedWBI:Bool=false) async -> OffMainMissResult {
            let reusableWBI:PreloadedSearchWBI?
            if reusingCompletedWBI,let outcome=wbiOutcome,let keys=wbiKeysUsed {
                let schedulingDecision:StartupPlayURLSchedulingDecision
                if let wbiDecision { schedulingDecision=wbiDecision }
                else { schedulingDecision=await prep.routeOwner.performance.decision(networkClass:prep.environment.networkClass,wbiAvailable:true) }
                reusableWBI=PreloadedSearchWBI.makeCompleted(
                    cid:actualCID,queryQuality:initialQueryQuality,keys:keys,key:prep.key,
                    startedAt:wbiStartedAt,outcome:outcome,
                    suppression:wbiSuppression,hint:wbiHint,decision:schedulingDecision)
            } else {
                reusableWBI=nil
            }
            return .fallbackToMainActorStream(.init(movie:movie,selectedCID:selectedCID,details:details,
                viewNetworkWindow:viewWindow,searchReturnedAt:searchReturnedAt,
                offMainPreReturnAt:CACurrentMediaTime(),completedWBI:reusableWBI))
        }

        if prep.seed == nil {
            if (entry == .newOpen || entry == .manualPage || entry == .historyContinuation),
               let reservation=linkReservation,let selectedCID,reservation.part.cid==selectedCID,
               reservation.verify(admission:prep.admission,authoritativeBVID:item.bvid,
                   authoritativeAID:item.aid,defaultCID:item.cid,pages:item.pages,currentScope:prep.key),
               let transfer=reservation.take(ownerID:reservation.ownerID,bvid:item.bvid,cid:selectedCID,currentScope:prep.key) {
                let handle=transfer.handle
                defer { handle.cancel() }
                if handle.cid==selectedCID,handle.key==prep.key,handle.rawOwnerID==transfer.ownerID,
                   handle.queryQuality==initialQueryQuality,
                   let preflight=await handle.awaitPreflight() {
                    let suppressed=preflight.suppression != nil || preflight.hint == .webpageOnly
                    if !suppressed,let live=preflight.inFlight {
                        defer { live.task.retire() }
                        let completed=await live.task.exclusiveValue()
                        try Task.checkCancellation()
                        guard prep.ownerCurrentOffMain(),live.task.authority.permitsConsumption else{throw CatalogError.changedScope}
                        wbiOutcome=completed
                        wbiKeysUsed=handle.keys
                        wbiStartedAt=live.startedAt
                        wbiSuppression=preflight.suppression
                        wbiHint=preflight.hint
                        wbiDecision=preflight.decision
                        adoptedParallelWBI=true
                        reuseHintLabel="verifiedParallel"
                    }
                }
            }
            if !adoptedParallelWBI { linkReservation?.retire();linkReservation=nil }
        } else if let hinted=cardHintedCID,let handle=cardHintedWBI {
            if SharedStartupSeedCID.canConsume(hint:hinted,bvid:movie.bvid,
                authoritativeBVID:details.bvid,authoritativeCID:actualCID) {
                if let preflight=await handle.awaitPreflight(),let live=preflight.inFlight {
                    defer { live.task.retire() }
                    let completed=await live.task.exclusiveValue()
                    try Task.checkCancellation()
                    guard prep.ownerCurrentOffMain(),live.task.authority.permitsConsumption else{throw CatalogError.changedScope}
                    wbiOutcome=completed
                    wbiKeysUsed=handle.keys
                    wbiStartedAt=live.startedAt
                    wbiSuppression=preflight.suppression
                    wbiHint=preflight.hint
                    wbiDecision=preflight.decision
                    adoptedParallelWBI=true
                    reuseHintLabel="verifiedParallel"
                }
            } else {
                reuseHintLabel="seedRejected"
            }
            if !adoptedParallelWBI { handle.cancel();cardHintedWBI=nil }
        }

        let hintKey=StartupWBIRouteHintKey(bvid:movie.bvid,cid:actualCID,requestedQuality:quality,
            accountMID:prep.auth.accountMID,credentialVersion:prep.auth.version)
        let knownPage=SharedStartupWebpageIdentity.resolve(bvid:movie.bvid,cid:actualCID,
            authoritativeBVID:details.bvid,pages:details.pages)
        let canSuppressWBI=knownPage != nil

        if !adoptedParallelWBI {
            guard let keys=prep.wbiKeys,
                  let req=makeSignedOffMainWBIURLRequest(bvid:movie.bvid,cid:actualCID,queryQuality:initialQueryQuality,
                      keys:keys,auth:prep.auth,apiBase:prep.apiBase)
            else{return await fallback()}
            let suppression=await prep.routeOwner.health.suppressionStatus()
            let hint=await prep.routeOwner.hints.hint(for:hintKey)
            guard !canSuppressWBI || (suppression == nil && hint != .webpageOnly) else{return await fallback()}
            try Task.checkCancellation()
            guard prep.ownerCurrentOffMain() else{throw CatalogError.changedScope}

            func runSerialWBI() async throws -> PreloadedSearchWBI.OffMainWBIHTTPOutcome {
                let requestStartedAt=DispatchTime.now().uptimeNanoseconds
                let wbiWindowBox=OSAllocatedUnfairLock<(start:Double,end:Double)?>(initialState:nil)
                do {
                    let read=try await Self.readProtectedOffMain(PlayURLData.self,request:req,
                        session:prep.session,epoch:prep.epoch,risk:prep.risk,
                        ownerCurrent:{prep.ownerCurrentOffMain()},
                        onNetworkWindow:{start,end in wbiWindowBox.withLock{$0=(start,end)}})
                    return (.success(read.payload),requestStartedAt,wbiWindowBox.withLock{$0})
                } catch {
                    return (.failure(error),requestStartedAt,wbiWindowBox.withLock{$0})
                }
            }

            wbiKeysUsed=keys
            wbiStartedAt=playURLStartedAt
            wbiSuppression=suppression
            wbiHint=hint
            if prep.seed != nil,
               SharedColdForegroundDemandAdmission.allows(bvid:movie.bvid,seedCID:cardHintedCID,
                   selectedCID:selectedCID,isPGC:movie.isPGC),
               let sharedOwner=SharedAuthoritativeDemandOwner(bvid:movie.bvid,authoritativeBVID:details.bvid,
                   defaultCID:details.cid,selectedCID:actualCID,pages:details.pages,scope:prep.key) {
                do {
                    wbiOutcome=try await sharedOwner.request(current:{
                        (.init(bvid:movie.bvid,cid:actualCID,page:knownPage?.page),
                         prep.ownerCurrentOffMain() ? prep.key:nil)
                    },operation:{
                        try await runSerialWBI()
                    })
                } catch is CancellationError where !Task.isCancelled && !prep.ownerCurrentOffMain() {
                    throw CatalogError.changedScope
                }
            } else {
                wbiOutcome=try await runSerialWBI()
            }
        }

        try Task.checkCancellation()
        guard prep.ownerCurrentOffMain(),let completedWBI=wbiOutcome else{throw CatalogError.changedScope}
        let rawPayload:PlayURLData
        do {
            rawPayload=try completedWBI.result.get()
        } catch let error as CancellationError {
            throw error
        } catch CatalogError.changedScope {
            throw CatalogError.changedScope
        } catch {
            // Let @MainActor stream() run WBI key-refresh / webpage hedge / fallback transaction
            // while reusing this already-completed WBI outcome without re-issuing the same initial request.
            return await fallback(reusingCompletedWBI:true)
        }

        // 4) Codec projection, quality validation, and verified-unavailable proof off @MainActor.
        let projectionPolicy=Self.startupProjectionPolicy(for:prep.key)
        let prepared:SharedPlayURLCodecPolicy.PreparedPiliPlusResponse
        let validatedData:PlayURLData
        do {
            prepared=try SharedPlayURLCodecPolicy.preparePiliPlusResponse(rawPayload,
                policy:projectionPolicy,requestedQuality:quality)
            let validated=try SharedPlayURLCodecPolicy.validatedPiliPlusResponse(prepared.data,
                projection:prepared.projection,selectedQuality:prepared.selectedQuality,
                requestedQuality:quality,bvid:movie.bvid,cid:actualCID)
            validatedData=validated.data
        } catch {
            // Quality target advertised-but-missing or needs rescue query / webpage fallback.
            // Pass the already-completed WBI outcome so @MainActor stream() does not fire a duplicate initial WBI request.
            return await fallback(reusingCompletedWBI:true)
        }
        try Task.checkCancellation()
        guard prep.ownerCurrentOffMain() else{throw CatalogError.changedScope}

        let hasRequestedMedia=prepared.projection.hasPlayableMediaQuality(quality)
        let isVerifiedUnavailable = !hasRequestedMedia
            && prepared.projection.canUseUnavailablePreferredStartupFallback(
                requestedQuality:quality,isAuthoritativeSource:true)

        var proven=validatedData
        if let originScope=MPVExhaustedAudioLaneRecovery.OriginScope(bvid:movie.bvid,cid:actualCID,
            accountMID:prep.auth.accountMID,credentialVersion:prep.auth.version,
            networkGeneration:prep.key.scope.network.networkGeneration,
            configured:prep.key.scope.streamSource,authenticated:prep.auth.isLoggedIn) {
            proven.audioRecoveryLaneOrigin = .init(scope:originScope,profile:.piliPlusWBI,
                requestStartedAt:completedWBI.requestStartedAt)
        }
        if isVerifiedUnavailable,
           let fallbackCandidate=prepared.projection.verifiedUnavailableFallbackCandidate(requestedQuality:quality),
           let page=knownPage,page.bvid==movie.bvid,page.cid==actualCID {
            proven.verifiedStartupFallback = .init(
                bvid:movie.bvid,cid:actualCID,page:page.page,
                requestedQuality:quality,selectedQuality:fallbackCandidate.selectedQuality,
                networkGeneration:prep.key.scope.network.networkGeneration,
                cachePlatform:Self.startupProofPlatform(prep.key),
                requiresHardwareDecode:prep.key.scope.requiresHardwareDecode,
                prefersBackupAudioURL:prep.key.scope.backupAudio,
                verifiedVideoStream:fallbackCandidate.videoStream,
                verifiedAudioStream:fallbackCandidate.audioStream,
                isCIDBound:proven.startupCIDBoundIdentity?.matches(bvid:movie.bvid,cid:actualCID)==true,
                excludeBiliMCDN:prep.key.scope.networkSelection.excludeBiliMCDN)
        }

        // 5) Build MacDeclaredPlaybackPlan + ColdStartupProof off @MainActor.
        let expiresAt=PlayURLMediaExpiration.expirationDate(for:proven,storedAt:Date(),fallbackTTL:StartupSpeculationPolicy.readyTTL)
        guard PlayURLMediaExpiration.isReusable(expirationDate:expiresAt) else{return await fallback(reusingCompletedWBI:true)}
        guard var plan=MacDeclaredPlaybackPlan.resolve(
            data:proven,scope:prep.key.scope.network,credentialVersion:prep.auth.version,
            accountMID:prep.auth.accountMID,codec:prep.key.scope.codec,preferredQuality:quality,
            requiresHardwareDecode:prep.key.scope.requiresHardwareDecode,prefersBackupAudioURL:prep.key.scope.backupAudio,
            shouldPreferEfficientVideo:prep.environment.shouldPreferConservativePlayback,
            isCellularNetwork:prep.key.scope.isCellularNetwork,networkSelection:prep.key.scope.networkSelection,
            streamSource:prep.key.scope.streamSource,probeEvidence:prep.liveProbeEvidence),
              plan.variant.satisfiesPreferredQuality(quality) ||
                  (isVerifiedUnavailable && prepared.selectedQuality == plan.variant.quality),
              (plan.variant.videoStream != nil && plan.variant.audioStream != nil) ||
                  SharedReferenceDASHPreparation.isSingleProgressive(plan)
        else{return await fallback(reusingCompletedWBI:true)}

        let wbiCompletedAt=CACurrentMediaTime()
        let playURLWorkMs=max(0,(wbiCompletedAt-playURLStartedAt)*1000)
        if canSuppressWBI {
            let elapsedMs=max(1,Int(playURLWorkMs.rounded()))
            _=await prep.routeOwner.performance.record(route:.wbi,networkClass:prep.environment.networkClass,
                elapsedMilliseconds:elapsedMs,accepted:true)
            _=await prep.routeOwner.health.recordSuccess()
        }
        try Task.checkCancellation()
        guard prep.ownerCurrentOffMain() else{throw CatalogError.changedScope}

        plan=plan.retaining(.init(bvid:movie.bvid,cid:actualCID,data:proven,expiresAt:expiresAt,
            backup:prep.key.scope.backupAudio,cellular:prep.key.scope.isCellularNetwork))

        let completedAt=CACurrentMediaTime()
        let (wbiWindow,wbiScope)=Self.resolveWBIWindowObservation(
            responseOrigin:.wbi,winningAttemptWindow:completedWBI.networkWindow,lastAttemptWindow:completedWBI.networkWindow)
        let networkClock=MacStartupNetworkClock(
            viewNetworkStartAt:viewWindow?.start,viewNetworkEndAt:viewWindow?.end,
            wbiNetworkStartAt:wbiWindow?.start,wbiNetworkEndAt:wbiWindow?.end)
        let startupData=StartupData(details:details,cid:actualCID,raw:proven,expiresAt:expiresAt,
            detailWorkMs:detailWorkMs,playURLWorkMs:playURLWorkMs,completedAt:completedAt,completedDate:Date(),
            requestSource:.foreground,responseOrigin:.wbi,networkClock:networkClock,wbiWindowScope:wbiScope)
        let coldProof=Self.admitColdStartupProof(
            demand:prep.coldDemand,ownerCurrent:prep.ownerCurrentOffMain(),
            movie:movie,details:details,cid:actualCID,raw:proven,completedAt:completedAt,
            entryIntent:entry,selectedCID:selectedCID,resolvedSearchDetailsUsed:prep.seed == nil,
            key:prep.key,quality:quality,cacheDisposition:"miss",
            requestSource:.foreground,responseOrigin:.wbi)

        foregroundTiming.resultAt=completedAt
        let readyAt=CACurrentMediaTime()

        // 6) Launch EarlyDASHReservation RIGHT HERE off @MainActor before returning!
        try Task.checkCancellation()
        guard prep.ownerCurrentOffMain() else{throw CatalogError.changedScope}
        onColdPlanReady?(plan,coldProof,movie,actualCID,entry,selectedCID)

        let offMainPreReturnAt=CACurrentMediaTime()
        return .ready(.init(
            movie:movie,details:details,selectedCID:selectedCID,actualCID:actualCID,
            decision:decision,plan:plan,startupData:startupData,coldProof:coldProof,
            searchReturnedAt:prep.seed == nil ? searchReturnedAt : prep.startedAt,
            streamRequestedAt:streamRequestedAt,offMainPreReturnAt:offMainPreReturnAt,readyAt:readyAt,viewDecodedAt:viewRead.decodedAt,
            confirmedAt:prep.confirmedAt,reuseHintLabel:reuseHintLabel,
            demandOrder:prep.demandOrder,foregroundTiming:foregroundTiming))
    }

    func finalizeOffMainMissStartup(
        _ completed:OffMainMissCompleted,
        auth:BiliAccountCredentialSnapshot,
        key:StartupWarmKey,
        referenceOwnerID:UUID
    ) throws -> (MacDeclaredPlaybackPlan,Details,Int,StartupCacheCommit?,ReferenceTrace) {
        try Task.checkCancellation()
        let movie=completed.movie,actualCID=completed.actualCID,entryIntent=completed.decision.entry
        guard snapshot()==auth,key.scope.network.isCurrent(),startupKey(movie,auth:auth)==key,
              isCurrentSelection(completed.plan),
              completed.selectedCID==nil || actualCID==completed.selectedCID
        else{throw CatalogError.changedScope}
        let quality=key.preferredQuality ?? SharedPlaybackQualityPreference.defaultPreferred
        let value=completed.startupData
        let canCache = !movie.isPGC && entryIntent.allowsStartupCache &&
            (completed.selectedCID==nil || completed.selectedCID==value.details.cid)
        let commit:StartupCacheCommit?
        if canCache,acceptsStartupReadyPlan(value,plan:completed.plan,key:key,movie:movie),
           Date().timeIntervalSince(value.completedDate)<=StartupSpeculationPolicy.readyTTL {
            commit = .init(key:key,data:value,ownerID:UUID(),admissionOrder:completed.demandOrder)
        } else { commit = nil }
        if let start=value.networkClock.viewNetworkStartAt,let end=value.networkClock.viewNetworkEndAt,
           start>=completed.confirmedAt,end>=start,completed.viewDecodedAt>=end {
            func ms(_ v:Double)->String{String(format:"%.1f",(v-completed.confirmedAt)*1000)}
            SharedRelayMetrics.record(.manifestStage,metricsID:movie.bvid,message:
                "referenceDetailTimingV1 owner=\(referenceOwnerID.uuidString) viewStartMs=\(ms(start)) viewEndMs=\(ms(end)) decodedMs=\(ms(completed.viewDecodedAt)) actorReturnedMs=\(ms(completed.viewDecodedAt))")
        }
        SharedRelayMetrics.record(.manifestStage,metricsID:movie.bvid,
            message:"startupCIDPath=\(completed.reuseHintLabel)")
        if entryIntent == .newOpen {
            SharedRelayMetrics.record(.manifestStage,metricsID:movie.bvid,
                message:"foregroundPlayURLTimingV1 platform=mac outcome=miss requestScope=detailAndPlayURL " +
                    completed.foregroundTiming.fields(readyAt:completed.readyAt))
        }
        SharedRelayMetrics.record(.manifestStage,metricsID:movie.bvid,message:"startupWarm consume=miss")
        let referenceTrace=ReferenceTrace(
            ownerID:referenceOwnerID,coldStartupProof:completed.coldProof,
            producerOrder:completed.demandOrder,producerOwnerID:commit?.ownerID,
            cacheDisposition:"miss",origin:value.responseOrigin,requestSource:value.requestSource,
            cid:value.cid,requestedQuality:quality,selectedQuality:completed.plan.variant.quality,
            networkEpoch:key.scope.network.networkGeneration,
            joinBudgetNanoseconds:SharedStartupSeedCID.maximumSpeculativeJoinNanoseconds,
            detailsWorkMs:value.detailWorkMs,playURLWorkMs:value.playURLWorkMs,
            networkClock:value.networkClock,wbiWindowScope:value.wbiWindowScope,
            readyAt:completed.readyAt,readyStartupProof:nil)
        SharedRelayMetrics.record(.manifestStage,metricsID:movie.bvid,
            message:"backend=macReferenceShared phase=apiReady owner=\(referenceTrace.ownerID?.uuidString ?? "unknown") producer=\(referenceTrace.producerOrder) cache=miss origin=\(referenceTrace.origin.rawValue) cid=\(value.cid) q=\(quality) selectedQ=\(completed.plan.variant.quality) networkEpoch=\(referenceTrace.networkEpoch) joinBudgetNs=\(referenceTrace.joinBudgetNanoseconds)")
        return (completed.plan,completed.details,value.cid,commit,referenceTrace)
    }

    /// Non-measurement confirmed route authority. Minted by the actual
    /// platform adapter before creating its single foreground Catalog task.
    /// It is not a tap and never grants a native handoff on its own.
    @MainActor struct ReferenceConfirmedDemand {
        let ownerID:UUID
        let bvid:String?
        let aid,page,cid:Int?
        let confirmedAt:Double
        let issuedAt:UInt64
        let scope:SharedForegroundLinkScope?
        let startupScope:StartupWarmScope
        let ownerIsCurrent:@MainActor @Sendable ()->Bool
        var wantsPlayback=true
        var coldScopeIsCurrent:@MainActor @Sendable ()->Bool={true}
    }
    nonisolated struct ReferenceColdStartupProof:Sendable {
        let ownerID:UUID
        let entry:PlaybackLoadEntryIntent
        let bvid:String
        let cid,requestedQuality:Int
        let origin:MPVExhaustedAudioLaneRecovery.ResponseOrigin
        fileprivate init(ownerID:UUID,entry:PlaybackLoadEntryIntent,bvid:String,cid:Int,requestedQuality:Int,
            origin:MPVExhaustedAudioLaneRecovery.ResponseOrigin) {
            self.ownerID=ownerID;self.entry=entry;self.bvid=bvid;self.cid=cid;self.requestedQuality=requestedQuality;self.origin=origin
        }
    }
    /// A separately typed optimization authority for an actual unopened
    /// READY response already present at confirmed demand. It is not a cold
    /// startup response, never a new HTTP owner, and cannot authorize cold
    /// diagnostics, early audio recovery, or subsequent native attempts.
    nonisolated final class ReferenceReadyStartupProof:@unchecked Sendable {
        let ownerID,producerID:UUID
        let producerOrder:UInt64
        let bvid:String
        let cid:Int
        let key:StartupWarmKey
        let completedDate,expiresAt:Date
        let entry:PlaybackLoadEntryIntent
        private let confirmedAt:Double
        private let origin:MPVExhaustedAudioLaneRecovery.ResponseOrigin
        // The original exact plan contains no proof; retaining this copy
        // gives exact signed candidate/spec comparison without a retain cycle.
        private let original:MacDeclaredPlaybackPlan
        private struct Binding:Equatable,Sendable {
            let attempt:MPVDirectVideoOpenReceipt.Attempt
            let producerID:UUID
        }
        private struct State:Sendable {
            var bound:Binding?
            var retired=false
        }
        private let state=OSAllocatedUnfairLock(initialState:State())
        fileprivate init(ownerID:UUID,producerID:UUID,producerOrder:UInt64,key:StartupWarmKey,
            bvid:String,cid:Int,completedDate:Date,expiresAt:Date,entry:PlaybackLoadEntryIntent,
            confirmedAt:Double,origin:MPVExhaustedAudioLaneRecovery.ResponseOrigin,original:MacDeclaredPlaybackPlan) {
            self.ownerID=ownerID;self.producerID=producerID;self.producerOrder=producerOrder;self.key=key
            self.bvid=bvid;self.cid=cid;self.completedDate=completedDate;self.expiresAt=expiresAt
            self.entry=entry;self.confirmedAt=confirmedAt;self.origin=origin;self.original=original
        }
        /// Caller must already have accepted the same READY through the
        /// existing Catalog cache-selection rule. This does not choose or
        /// downgrade a stream; it requires the actual authoritative lower
        /// quality proof if requested target was genuinely unavailable.
        static func hasExactAcceptedQualityWitness(plan:MacDeclaredPlaybackPlan,key:StartupWarmKey)->Bool {
            let requested=key.preferredQuality ?? SharedPlaybackQualityPreference.defaultPreferred
            if plan.variant.satisfiesPreferredQuality(requested){return true}
            guard let manifest=plan.manualManifest,let fallback=manifest.data.verifiedStartupFallback,
                  fallback.isCIDBound,fallback.bvid==manifest.bvid,fallback.cid==manifest.cid,
                  fallback.requestedQuality==requested,fallback.selectedQuality<requested,
                  fallback.networkGeneration==key.scope.network.networkGeneration,
                  fallback.matchesRepresentation(plan.variant) else{return false}
            return true
        }
        func matches(ownerID:UUID,plan:MacDeclaredPlaybackPlan,now:Date=Date())->Bool {
            let elapsed=CACurrentMediaTime()-confirmedAt
            return ownerID==self.ownerID && plan.confirmedReadyStartupProof===self && !state.withLock{$0.retired}
                && elapsed.isFinite && elapsed>=0 && elapsed<=30
                && now.timeIntervalSince(completedDate)>=0 && now.timeIntervalSince(completedDate)<=StartupSpeculationPolicy.readyTTL
                && PlayURLMediaExpiration.isReusable(expirationDate:expiresAt,now:now)
                && plan.manualManifest?.bvid==bvid && plan.manualManifest?.cid==cid
                && plan.manualManifest?.data.audioRecoveryLaneOrigin==origin
                && plan.manualManifest?.data.startupCIDBoundIdentity?.matches(bvid:bvid,cid:cid)==true
                && plan.confirmedColdAudioCapability==nil
                && Self.hasExactAcceptedQualityWitness(plan:plan,key:key)
                && MacEarlyAudioRefreshOwnership.matchesPlanIdentity(original,plan,compatibility:false)
        }
        func claimPreparation(ownerID:UUID,plan:MacDeclaredPlaybackPlan,attempt:MPVDirectVideoOpenReceipt.Attempt,
            producerID:UUID)->Bool {
            guard matches(ownerID:ownerID,plan:plan) else{return false}
            if case .mobile(let generation)=attempt, generation != 1{return false}
            return state.withLock{
                guard !$0.retired,$0.bound==nil else{return false}
                $0.bound = .init(attempt:attempt,producerID:producerID);return true
            }
        }
        func permitsPreparation(ownerID:UUID,plan:MacDeclaredPlaybackPlan,attempt:MPVDirectVideoOpenReceipt.Attempt,
            producerID:UUID?=nil)->Bool {
            guard matches(ownerID:ownerID,plan:plan) else{return false}
            return state.withLock{
                guard !$0.retired,let bound=$0.bound,bound.attempt==attempt else{return false}
                return producerID==nil || producerID==bound.producerID
            }
        }
        func retirePreparation(ownerID:UUID,attempt:MPVDirectVideoOpenReceipt.Attempt,producerID:UUID?=nil) {
            guard ownerID==self.ownerID else{return}
            state.withLock{
                guard let bound=$0.bound,bound.attempt==attempt,producerID==nil || producerID==bound.producerID else{return}
                $0.retired=true
            }
        }
    }

    /// Current shared scope for optional confirmed READY optimization only.
    /// Ordinary playback and cache hit remain authorized by their existing
    /// playback credential even if the main role or guest mode differs.
    func referenceReadyForegroundScope(for key:StartupWarmKey)->SharedForegroundLinkScope? {
        let playback=snapshot(),main=snapshot(.main)
        guard playback.isLoggedIn,playback.isPurposeEnabled,main.isLoggedIn,main.isPurposeEnabled,
              let mid=playback.accountMID,mid>0,main.accountMID==mid,main.version==playback.version,
              Self.referenceStartupKeyIsCurrent(bvid:key.bvid,auth:playback,key:key,authority:referenceAuthority) else{return nil}
        return .init(accountMID:mid,credentialVersion:playback.version,
            networkGeneration:key.scope.network.networkGeneration,configured:key.scope.streamSource,
            requestedQuality:key.preferredQuality ?? SharedPlaybackQualityPreference.defaultPreferred)
    }

    /// Native queue/preflight checks the exact captured key and the same
    /// already-bound READY proof without a MainActor hop. Actual platform
    /// media owner, presentation and cancellation fences are still required.
    func makeConfirmedReadyStartupSecurityOwner(_ proof:ReferenceReadyStartupProof,ownerID:UUID,
        plan:MacDeclaredPlaybackPlan,attempt:MPVDirectVideoOpenReceipt.Attempt)->(@Sendable ()->Bool)? {
        guard referenceReadyForegroundScope(for:proof.key) != nil,
              proof.permitsPreparation(ownerID:ownerID,plan:plan,attempt:attempt) else{return nil}
        let account=self.account,authority=referenceAuthority,key=proof.key
        let expectedPlayback=snapshot(),expectedMain=snapshot(.main)
        return {
            let policy=authority.accountPolicy()
            let playback=account.requestAccountScope(for:.playback,multiAccountEnabled:policy.multiAccountEnabled,
                guestModeEnabled:policy.guestModeEnabled).credential
            let main=account.requestAccountScope(for:.main,multiAccountEnabled:policy.multiAccountEnabled,
                guestModeEnabled:policy.guestModeEnabled).credential
            return playback==expectedPlayback && main==expectedMain &&
                Self.referenceStartupKeyIsCurrent(bvid:key.bvid,auth:playback,key:key,authority:authority) &&
                proof.permitsPreparation(ownerID:ownerID,plan:plan,attempt:attempt)
        }
    }
    nonisolated struct ReferenceTrace:Sendable {
        let ownerID:UUID?
        let coldStartupProof:ReferenceColdStartupProof?
        let producerOrder:UInt64
        /// Exact original response owner, distinct from the confirmed route.
        let producerOwnerID:UUID?
        let cacheDisposition:String
        let origin:MacStartupResponseOrigin
        let requestSource:StartupPlayURLRequestSource
        let cid,requestedQuality,selectedQuality:Int
        let networkEpoch:UInt64
        let joinBudgetNanoseconds:UInt64
        let detailsWorkMs,playURLWorkMs:Double
        let networkClock:MacStartupNetworkClock
        let wbiWindowScope:MacStartupWBIWindowScope
        let readyAt:Double
        var readyStartupProof:ReferenceReadyStartupProof?=nil
    }
    func stream(_ movie:Movie,selectedCID:Int? = nil,entryIntent:PlaybackLoadEntryIntent = .newOpen,expectedAuth:BiliAccountCredentialSnapshot?=nil,startupTapIntent:StartupTapIntent?=nil,
        resolvedSearchReceipt:ResolvedSearchDetailReceipt?=nil,
        onDetailRequestStarted:(@MainActor @Sendable ()->Void)?=nil,immediateAdmission:Bool=false,
        demandDetailObserver:MacDemandDetailObserver?=nil,referenceOwnerID:UUID?=nil,
        referenceDemand:ReferenceConfirmedDemand?=nil,
        referenceReadyDemand:ReferenceConfirmedDemand?=nil,
        onReferenceReady:(@MainActor @Sendable (ReferenceTrace)->Void)?=nil) async throws->(MacDeclaredPlaybackPlan,Details,Int,StartupCacheCommit?){
        try Task.checkCancellation()
        guard Self.watchPage(movie) != nil else{throw CatalogError.rejected}
        var foregroundTiming = SharedForegroundPlayURLTiming(startedAt:CACurrentMediaTime())
        foregroundTiming.scopeBegin = CACurrentMediaTime()
        let auth=expectedAuth ?? snapshot(),key=startupKey(movie,auth:auth)
        guard snapshot()==auth else{throw CatalogError.changedScope}
        foregroundTiming.scopeEnd = CACurrentMediaTime()
        var prepared:StartupData?
        var reclaimedDetail:(Details,Double)?
        var warmUse="miss"
        var reusedOwner:UUID?,predictionAtClaim=false
        // Capture authority before any pending join or network suspension. A
        // claimed warm response retains its earlier request order instead.
        let demandOrder = SharedStartupCacheWriteOrder.next()
        var responseOrder:UInt64?
        // Consume exactly this package; all other speculative owners become cancellable.
        foregroundTiming.cacheBegin = CACurrentMediaTime()
        trimReadyStartupPackages()
        let claimed: StartupBroker.Claim
        let claimTime=Date()
        if !movie.isPGC, entryIntent.allowsStartupCache {
            if selectedCID==nil {
                claimed=startupBroker.claim(key,now:claimTime,maximumPendingAge:StartupSpeculationPolicy.maximumPendingAge)
            } else {
                // Only an already resolved authoritative part may be claimed.
                // Never consume or wait for an unknown-part pending package.
                claimed=startupBroker.claimMatchingReadyPart(key,now:claimTime,
                    matches:{$0.cid==selectedCID && $0.details.bvid==movie.bvid})
            }
        } else { claimed = .miss }
        bindProgressiveStandbyClaim(claimed,key:key,foregroundOwnerID:referenceOwnerID,demand:referenceDemand)
        cancelPendingStartupWarmup()
        switch claimed {
        case .ready(let ready): prepared=ready.value;warmUse="ready";reusedOwner=ready.ownerID
            responseOrder=ready.admissionOrder
            predictionAtClaim=ready.retentionClass == .unopenedPrediction
        case .pending(let entry):
            do{
                foregroundTiming.pendingBegin = CACurrentMediaTime()
                let completed = try await withTaskCancellationHandler {
                    try await PendingTaskDeadline.result(of:entry.task,within:SharedStartupSeedCID.maximumSpeculativeJoinNanoseconds)
                } onCancel: { entry.task.cancel() }
                foregroundTiming.pendingEnd = CACurrentMediaTime()
                if let completed {
                    try Task.checkCancellation()
                    let value=try completed.get()
                    if PlayURLMediaExpiration.isReusable(expirationDate:value.expiresAt){
                        prepared=value;warmUse="joined";reusedOwner=entry.ownerID
                        responseOrder=entry.admissionOrder;predictionAtClaim = !entry.demand
                    }
                } else {
                    // Claim already detached this exact pending owner, so viewport
                    // cancellation cannot kill it. Retain only completed detail,
                    // never a speculative signed PlayURL result after the deadline.
                    if MacStartupMetadataExperiment.enabled(MacStartupMetadataExperiment.pendingDetailKey,defaults:referenceAuthority.defaults),
                       !Task.isCancelled,isPlayURLRequestCurrent(movie,auth:auth,key:key) {
                        reclaimedDetail=entry.context?.take(expectedKey:key,owner:entry.ownerID,selectedCID:selectedCID)
                    }
                    entry.task.cancel()
                    MacPreloadTelemetry.shared.recordCancelled(bvid:movie.bvid)
                    logStartupCandidate(movie.bvid,event:"cancelled",reason:reclaimedDetail == nil ? "joinDeadline":"joinDeadlineDetailReused")
                    try Task.checkCancellation()
                    SharedRelayMetrics.record(.manifestStage,metricsID:movie.bvid,message:"startupWarm join=\(reclaimedDetail == nil ? "deadlineCancelled":"deadlineDetailReused")")
                }
            }catch{try Task.checkCancellation()}
        case .miss:break
        }
        foregroundTiming.cacheEnd = CACurrentMediaTime()
        try Task.checkCancellation()
        guard snapshot()==auth,key.scope.network.isCurrent() else{throw CatalogError.changedScope}
        // Preference changes fence pending and cold results alike; never select using a different profile from the query.
        guard startupKey(movie,auth:auth)==key else{throw CatalogError.changedScope}
        let takenSearchReceipt:(details:Details,preloadedWBI:PreloadedSearchWBI?,viewNetworkWindow:(start:Double,end:Double)?)?
        if entryIntent == .newOpen || entryIntent == .manualPage
            || (entryIntent == .historyContinuation && selectedCID != nil) {
            takenSearchReceipt=resolvedSearchReceipt?.takeWithPreloadedWBI(expectedKey:key,account:auth,selectedCID:selectedCID)
        }else if entryIntent == .historyContinuation || entryIntent == .recovery || entryIntent == .evictedReturn {
            // Already-verified exact part metadata is not a warm PlayURL or
            // recovery exemption. Do not throw away /view (or an already-completed
            // post-/view off-main WBI from this same action) and issue another request.
            takenSearchReceipt=resolvedSearchReceipt?.takeMetadataWithCompletedOffMainWBI(expectedKey:key,account:auth,selectedCID:selectedCID)
        }else{
            _ = resolvedSearchReceipt?.take(expectedKey:key,account:auth,selectedCID:selectedCID)
            takenSearchReceipt=nil
        }
        let resolvedDetails=takenSearchReceipt?.details
        let preloadedSearchWBI=takenSearchReceipt?.preloadedWBI
        let resolvedSearchViewNetworkWindow=takenSearchReceipt?.viewNetworkWindow
        defer { preloadedSearchWBI?.cancel() }
        let quality=key.preferredQuality ?? SharedPlaybackQualityPreference.defaultPreferred
        func resolve(_ data:StartupData)->MacDeclaredPlaybackPlan? {
            resolveStartupReadyPlan(data,key:key,auth:auth)
        }
        func acceptable(_ data:StartupData,_ plan:MacDeclaredPlaybackPlan)->Bool {
            acceptsStartupReadyPlan(data,plan:plan,key:key,movie:movie)
        }
        var value:StartupData,plan:MacDeclaredPlaybackPlan
        if let prepared,let cached=resolve(prepared),acceptable(prepared,cached){
            value=prepared;plan=cached
        }else{
            let deferred=prepared.flatMap{candidate in resolve(candidate).map{(candidate,$0)}}
            if prepared != nil{
                logStartupCandidate(movie.bvid,event:"refetch",reason:deferred == nil ? "unusable":"targetNotProven")
                warmUse="unusableFallback"
            }
            do{
                foregroundTiming.requestBegin = CACurrentMediaTime()
                value=try await fetchStartupData(movie,selectedCID:selectedCID,auth:auth,key:key,
                    resolvedSearchDetails:resolvedDetails ?? reclaimedDetail?.0,
                    preloadedSearchWBI:preloadedSearchWBI,
                    resolvedSearchViewNetworkWindow:resolvedDetails != nil ? resolvedSearchViewNetworkWindow : nil,
                    onDetailRequestStarted:onDetailRequestStarted,
                    reusedDetailWorkMs:resolvedDetails == nil ? reclaimedDetail?.1 ?? 0:0,immediateAdmission:immediateAdmission,
                    demandDetailObserver:demandDetailObserver)
                foregroundTiming.resultAt = CACurrentMediaTime()
                try Task.checkCancellation()
                guard snapshot()==auth,key.scope.network.isCurrent(),startupKey(movie,auth:auth)==key else{throw CatalogError.changedScope}
                guard let resolved=resolve(value) else{throw CatalogError.unsupported}
                plan=resolved
                reusedOwner=nil;responseOrder=demandOrder;predictionAtClaim=false
            }catch{
                try Task.checkCancellation()
                guard snapshot()==auth,key.scope.network.isCurrent(),startupKey(movie,auth:auth)==key,
                    entryIntent.allowsNetworkFailureCacheFallback,key.scope.networkSelection.isAutomatic,
                    SharedFullPlayURLFallbackTransaction.permitsRetainingAuthenticatedCandidate(after:error),
                    let (candidate,_)=deferred,let currentPlan=resolve(candidate) else{throw error}
                value=candidate;plan=currentPlan;warmUse="networkFailureDeferredCache"
            }
        }
        try Task.checkCancellation()
        guard snapshot()==auth,key.scope.network.isCurrent(),startupKey(movie,auth:auth)==key,
              selectedCID==nil || value.cid==selectedCID else{throw CatalogError.changedScope}
        let canCache = !movie.isPGC && entryIntent.allowsStartupCache &&
            (selectedCID==nil || selectedCID==value.details.cid)
        // Only the current WindowState owner may commit this capability after
        // native drain and exact plan assignment. A cancelled open never promotes.
        let commit:StartupCacheCommit?
        if canCache, acceptable(value,plan), Date().timeIntervalSince(value.completedDate)<=StartupSpeculationPolicy.readyTTL,
            let responseOrder {
            commit = .init(key:key,data:value,ownerID:reusedOwner ?? UUID(),admissionOrder:responseOrder)
        } else { commit = nil }
        if entryIntent == .newOpen {
            SharedRelayMetrics.record(.manifestStage,metricsID:movie.bvid,
                message:"foregroundPlayURLTimingV1 platform=mac outcome=\(warmUse) requestScope=detailAndPlayURL " +
                    foregroundTiming.fields(readyAt:CACurrentMediaTime()))
        }
        SharedRelayMetrics.record(.manifestStage,metricsID:movie.bvid,message:"startupWarm consume=\(warmUse)")
        let measuredCache:String
        if let intent=startupTapIntent,warmUse=="ready" || warmUse=="joined"{
            measuredCache=value.completedAt<=intent.at ? "ready":"joined"
        }else{measuredCache=warmUse}
        recordPreloadOutcome(startupTapIntent,movie:movie,cache:measuredCache,requestSource:value.requestSource,predictionAtClaim:predictionAtClaim)
        recordStartupTapData(startupTapIntent,movie:movie,value:value,cache:measuredCache,plan:plan,requestedQuality:quality,
            prefersBackupAudioURL:key.scope.backupAudio)
        if MPVAudioStartupPrecheck.strictReadyAudioHandoffEnabled,let tap=startupTapIntent,!tap.measurementOnly {
            let decision=MacReadyAudioHandoffPolicy.coldDemandDisposition(entry:entryIntent,cache:measuredCache,
                source:value.requestSource,response:value.responseOrigin,completedAt:value.completedAt,tap:tap,
                bvid:movie.bvid,cid:value.cid,requestedCID:selectedCID,consumedSearchReceipt:resolvedDetails != nil)
            var reason=decision.rawValue
            if decision == .admitted {
                if let expectedScope=MPVExhaustedAudioLaneRecovery.OriginScope(
                    bvid:movie.bvid,cid:value.cid,accountMID:auth.accountMID,credentialVersion:auth.version,
                    networkGeneration:key.scope.network.networkGeneration,configured:key.scope.streamSource,
                    authenticated:auth.isLoggedIn && auth.isPurposeEnabled),
                   value.raw.audioRecoveryLaneOrigin?.scope==expectedScope,
                   StartupTapMeasurementLedger.shared.matches(tap,bvid:movie.bvid,cid:value.cid) {
                    plan.confirmedColdAudioCapability = .init(tapID:tap.id,entry:entryIntent,bvid:movie.bvid,cid:value.cid)
                }else{reason="authenticatedOriginOrClaimIneligible"}
            }
            StartupTapMeasurementLedger.shared.evidence(tap,values:["macReadyAudioCapability":reason])
        }
        var referenceProof:ReferenceColdStartupProof?
        if let demand=referenceDemand,referenceOwnerID==demand.ownerID {
            let offMainDemand=OffMainColdDemandContext(
                ownerID:demand.ownerID,bvid:demand.bvid,aid:demand.aid,page:demand.page,cid:demand.cid,
                confirmedAt:demand.confirmedAt,issuedAt:demand.issuedAt,scope:demand.scope,
                startupScope:demand.startupScope,wantsPlayback:demand.wantsPlayback,
                coldScopeIsCurrent:{MainActor.assumeIsolated{demand.coldScopeIsCurrent()}})
            referenceProof=Self.admitColdStartupProof(
                demand:offMainDemand,ownerCurrent:demand.ownerIsCurrent(),
                movie:movie,details:value.details,cid:value.cid,raw:value.raw,completedAt:value.completedAt,
                entryIntent:entryIntent,selectedCID:selectedCID,resolvedSearchDetailsUsed:resolvedDetails != nil,
                key:key,quality:quality,cacheDisposition:measuredCache,
                requestSource:value.requestSource,responseOrigin:value.responseOrigin)
        }
        // Retain the actual exact signed declaration first, then bind a
        // typed confirmed READY proof to that plan. Never store it in raw
        // StartupData or cacheCommit. Repeated cache claims must mint a new
        // real foreground owner; a previous object's token cannot replay.
        plan=plan.retaining(.init(bvid:movie.bvid,cid:value.cid,data:value.raw,expiresAt:value.expiresAt,
            backup:key.scope.backupAudio,cellular:key.scope.isCellularNetwork))
        var readyProof:ReferenceReadyStartupProof?
        let optimizationDemand=referenceReadyDemand ?? referenceDemand
        if let demand=optimizationDemand,
           (referenceReadyDemand != nil || referenceOwnerID==demand.ownerID),
           case .ready(let ready)=claimed,warmUse=="ready",measuredCache=="ready",
           ready.retentionClass == .unopenedPrediction,
           ready.ownerID==reusedOwner,let producerOrder=ready.admissionOrder,producerOrder==responseOrder,
           producerOrder<demandOrder,ready.date==value.completedDate,ready.expiresAt==value.expiresAt,
           value.completedDate==ready.value.completedDate,value.completedAt==ready.value.completedAt,
           value.completedAt.isFinite,value.completedAt<=demand.confirmedAt,
           let scope=demand.scope,scope==referenceReadyForegroundScope(for:key),
           demand.ownerIsCurrent(),demand.coldScopeIsCurrent(),demand.wantsPlayback,demand.startupScope==key.scope,
           !movie.isPGC,value.cid>0,value.cid==value.details.cid,value.details.bvid==movie.bvid,
           scope.requestedQuality==quality,value.requestSource == .preload,value.responseOrigin == .wbi,
           let origin=value.raw.audioRecoveryLaneOrigin,scope.matches(origin.scope,bvid:movie.bvid,cid:value.cid),
           value.raw.startupCIDBoundIdentity?.bvid==movie.bvid,value.raw.startupCIDBoundIdentity?.cid==value.cid,
           let video=plan.variant.videoStream,let audio=plan.variant.audioStream,
           value.raw.dash?.video?.contains(video)==true,value.raw.dash?.audio?.contains(audio)==true,
           !plan.usesAudioCompatibilityFallback,plan.confirmedColdAudioCapability==nil,
           ReferenceReadyStartupProof.hasExactAcceptedQualityWitness(plan:plan,key:key),
           Date().timeIntervalSince(ready.date)>=0,Date().timeIntervalSince(ready.date)<=StartupSpeculationPolicy.readyTTL,
           PlayURLMediaExpiration.isReusable(expirationDate:value.expiresAt) {
            let exactInput=(demand.bvid==nil || demand.bvid==movie.bvid)
                && (demand.aid==nil || demand.aid==value.details.aid)
                && (demand.bvid != nil || demand.aid != nil)
            // Initial measured cohort is ordinary default-part demand only.
            // Explicit part changes and history/resume stay on the ordinary
            // existing route until their own actual controlled evidence.
            let entryAllowed=entryIntent == .newOpen && demand.cid==nil && demand.page==nil && selectedCID==nil
            let elapsed=CACurrentMediaTime()-demand.confirmedAt
            if exactInput,entryAllowed,elapsed.isFinite,elapsed>=0,elapsed<=30 {
                let proof=ReferenceReadyStartupProof(ownerID:demand.ownerID,producerID:ready.ownerID,
                    producerOrder:producerOrder,key:key,bvid:movie.bvid,cid:value.cid,completedDate:ready.date,
                    expiresAt:value.expiresAt,entry:entryIntent,confirmedAt:demand.confirmedAt,origin:origin,original:plan)
                plan.confirmedReadyStartupProof=proof
                readyProof=proof
            }
        }
        let referenceTrace=ReferenceTrace(ownerID:referenceOwnerID ?? startupTapIntent?.id ?? reusedOwner ?? commit?.ownerID,
            coldStartupProof:referenceProof,producerOrder:responseOrder ?? demandOrder,
            producerOwnerID:reusedOwner ?? commit?.ownerID,cacheDisposition:warmUse,origin:value.responseOrigin,
            requestSource:value.requestSource,cid:value.cid,requestedQuality:quality,selectedQuality:plan.variant.quality,
            networkEpoch:key.scope.network.networkGeneration,joinBudgetNanoseconds:SharedStartupSeedCID.maximumSpeculativeJoinNanoseconds,
            detailsWorkMs:value.detailWorkMs,playURLWorkMs:value.playURLWorkMs,networkClock:value.networkClock,
            wbiWindowScope:value.wbiWindowScope,readyAt:CACurrentMediaTime(),readyStartupProof:readyProof)
        SharedRelayMetrics.record(.manifestStage,metricsID:movie.bvid,
            message:"backend=macReferenceShared phase=apiReady owner=\(referenceTrace.ownerID?.uuidString ?? "unknown") producer=\(referenceTrace.producerOrder) cache=\(warmUse) origin=\(referenceTrace.origin.rawValue) cid=\(value.cid) q=\(quality) selectedQ=\(plan.variant.quality) networkEpoch=\(referenceTrace.networkEpoch) joinBudgetNs=\(referenceTrace.joinBudgetNanoseconds)")
        onReferenceReady?(referenceTrace)
        return(plan,value.details,value.cid,commit)
    }
    func commitOpenedStartup(_ commit:StartupCacheCommit?,movie:Movie,cid:Int){
        guard !Task.isCancelled,let commit,commit.data.cid==cid,startupSpeculationIdentity(movie)==commit.key else{return}
        let now = Date()
        guard startupBroker.commitOpened(.init(ownerID:commit.ownerID,value:commit.data,date:commit.data.completedDate,
            expiresAt:commit.data.expiresAt,admissionOrder:commit.admissionOrder),for:[commit.key],now:now) else{return}
        logStartupCandidate(movie.bvid,event:"retained",reason:"committedOpen",retentionClass:.openedStartup)
        trimReadyStartupPackages()
    }
    nonisolated private static func startupProofPlatform(_ key:StartupWarmKey)->String{
        "mac-startup-wbi-v18-\(key.scope.streamSource.cachePlatform)-\(key.codecPolicy)"
    }
    private func recordPreloadOutcome(_ intent:StartupTapIntent?,movie:Movie,cache:String,requestSource:StartupPlayURLRequestSource,predictionAtClaim:Bool){
        // Only measured user taps belong to the hit-rate denominator. API/byte counters are not observed here.
        guard let intent,!intent.measurementOnly else{return}
        // Exact links and search-submit are measured, but are not card predictions.
        let predictionHit=predictionAtClaim && (cache=="ready" || cache=="joined")
        let telemetry=intent.source=="macCard" ? MacPreloadTelemetry.shared.recordOpen(bvid:movie.bvid,cacheOutcome:cache,speculativeHit:predictionHit)
            : MacPreloadTelemetry.shared.snapshot()
        MacPlaybackDiagLogger.write([
            "event":"preloadOutcome","bvid":movie.bvid,"cache":cache,"source":intent.source,"responseOrigin":requestSource.rawValue,
            "cacheHitClass":predictionHit ? "prediction":(cache=="ready" || cache=="joined" ? "return":"none"),
            "speculativeAdmissions":telemetry.top1SelectedCount,"warmClickHits":telemetry.top1ClickHitCount,
            "warmClickHitRate":telemetry.top1ClickHitRate,"readyCount":telemetry.readyCount,
            "joinedCount":telemetry.joinedCount,"missCount":telemetry.missCount,
            "cancelledCount":telemetry.cancelledCount,"readyPublished":telemetry.readyPublishedCount,
            "cancelRate":telemetry.cancelRate,"extraAPICount":"unobserved","unusedPrefetchBytes":"unobserved"
        ])
    }
    private func recordStartupTapData(_ intent:StartupTapIntent?,movie:Movie,value:StartupData,cache:String,
        plan:MacDeclaredPlaybackPlan,requestedQuality:Int,prefersBackupAudioURL:Bool){
        guard let intent,StartupTapMeasurementLedger.shared.bind(intent,bvid:movie.bvid,cid:value.cid) else{return}
        var fields=[
            "cache":cache,"detailWorkMs":String(format:"%.1f",value.detailWorkMs),
            "playURLWorkMs":String(format:"%.1f",value.playURLWorkMs),
            "tapToAPIReadyMs":String(format:"%.1f",(CACurrentMediaTime()-intent.at)*1000),
            "playURLWinningRoute":value.responseOrigin.rawValue,"playURLRequestSource":value.requestSource.rawValue,
            "playURLSource":Self.startupPlayURLSource(cache:cache,requestSource:value.requestSource),
            "requestedQuality":String(requestedQuality),"selectedQuality":String(plan.variant.quality),
            "selectedDeclaredCodecFamily":plan.variant.videoStream?.videoCodecFamily.storageToken ?? "unknown",
            "selectedDeclaredRange":plan.variant.dynamicRange.rawValue,
            "selectedManifestKind":plan.variant.isProgressiveFastStart ? "singleDURL" : "dash",
            "declaredDASHVideoCount":String(value.raw.dash?.video?.count ?? 0),
            "declaredDASHAudioCount":String(value.raw.dash?.audio?.count ?? 0),
            "declaredDURLCount":String(value.raw.durl?.count ?? 0),
            "declaredTargetDASHVideoCount":String(value.raw.dash?.video?.filter{$0.id==requestedQuality}.count ?? 0)
        ]
        if let count=plan.targetDASHCandidateCount{fields["builtTargetDASHCandidateCount"]=String(count)}
        if let count=plan.targetProgressiveCandidateCount{fields["builtTargetProgressiveCandidateCount"]=String(count)}
        for (k,v) in Self.startupNetworkEvidence(
            clock:value.networkClock,wbiWindowScope:value.wbiWindowScope,tapAt:intent.at,cache:cache) { fields[k]=v }
        StartupTapMeasurementLedger.shared.initialRegionalEvidence(intent,
            values:(plan.effectiveRegionalRoutePreference ?? plan.networkSelection.regionalPreference).diagnosticFields(data:value.raw,
                videoStream:plan.variant.videoStream,audioStream:plan.variant.audioStream,
                progressiveVideo:plan.variant.isProgressiveFastStart,
                plannedVideoURL:plan.videoCandidates.first,plannedAudioURL:plan.audioCandidates.first,
                excludeBiliMCDN:plan.networkSelection.excludeBiliMCDN,videoPolicyApplies:plan.networkSelection.isAutomatic,
                audioPolicyApplies:plan.networkSelection.isAutomatic && !prefersBackupAudioURL))
        StartupTapMeasurementLedger.shared.evidence(intent,values:fields)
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
