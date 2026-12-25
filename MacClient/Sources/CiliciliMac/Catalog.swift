import Foundation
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
    var id: String { bvid }
    struct Owner: Codable, Hashable, Sendable { let name: String? }
    init(bvid:String,title:String,pic:String?,owner:Owner?,duration:Int?=nil,viewCount:Int?=nil,aid:Int?=nil,reason:String?=nil){
        self.bvid=bvid;self.title=title;self.pic=pic;self.owner=owner;self.duration=duration;self.viewCount=viewCount;self.aid=aid;self.reason=reason
    }
    init(_ video:VideoItem){self.init(bvid:video.bvid,title:video.title,pic:video.pic,owner:video.owner.map{Owner(name:$0.name)},duration:video.duration,viewCount:video.stat?.view,aid:video.aid,reason:video.recommendReason)}
}
// Desktop-specific read-only projections of rich iPad feed/comment models. They are
// deliberately not an independent transport or playback policy: unsupported cards remain omitted.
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
            return Movie(bvid:b,title:t,pic:a.cover,owner:item.modules?.author.map{.init(name:$0.name)},duration:parseColonDurationSeconds(a.durationText),aid:a.aid)
        }
    }
}
struct MacCommentPreview:Decodable,Identifiable,Sendable{
    let rpid:Int;let member:Member?;let content:Content?;let like:Int?;let rcount:Int?;let ctime:Int?
    var id:Int{rpid}
    struct Member:Decodable,Sendable{let uname,avatar:String?}
    struct Content:Decodable,Sendable{let message:String?}
}
struct MacCommentPage:Decodable,Sendable{
    let replies,topReplies:[MacCommentPreview]?
    enum CodingKeys:String,CodingKey{case replies,topReplies="top_replies"}
    var items:[MacCommentPreview]{var seen=Set<Int>();return ((topReplies ?? [])+(replies ?? [])).filter{seen.insert($0.id).inserted}}
}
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
    var expectsExternalAudio:Bool{variant.audioStream != nil}
    let variant:PlayVariant
    static func resolve(data:PlayURLData,scope:PlaybackCDNRouteHealthScope,credentialVersion:Int,accountMID:Int?,codec:VideoCodecPreference,health:((String,PlaybackCDNRouteHealthScope)->PlaybackCDNRouteHealthSummary)?=nil) -> Self? {
        // Do not treat one fragment of a multipart durl as the entire video.
        let variants=MPVDeclaredAutoVariantBuilder.playVariants(from:data,hint:.none,scope:scope,codecPreference:codec,
            requiresHardwareDecode:true,prefersBackupAudioURL:PlaybackAudioURLPolicy.stored(),avoidedAudioHosts:[],healthSummary:health,isCellularNetwork:scope.networkClass=="cellular")
        for v in variants.filter({$0.isPlayable}).sorted(by:{$0.quality>$1.quality}){
            guard let selected=v.videoURL,BiliDeclaredMediaPolicy.acceptsRelay(selected) else{continue}
            if let stream=v.videoStream {
                let route=MPVDeclaredAutoRoutePlan.resolve(primary:URL(string:stream.baseURL),backups:stream.backupPlayURLs,
                    requestedPreference:.automatic,hint:.none,scope:scope,healthSummary:health,isCellularNetwork:scope.networkClass=="cellular")
                let video=([selected]+route.orderedURLs).removingDuplicates().filter(BiliDeclaredMediaPolicy.acceptsRelay)
                guard let audio=v.audioURL,let audioStream=v.audioStream else{continue}
                let plan=MPVDeclaredAudioCandidatePlanner.plan(selectedStream:audioStream,selectedURL:audio,advertised:data.dash?.audio ?? [],isAutomaticSelection:true,scope:scope,
                    knownFailedHosts:MPVExternalAudioHostAvoidance.shared.confirmedTransportFailedHosts(scope:scope),softDemotedHosts:MPVExternalAudioHostAvoidance.shared.softAvoidedHosts(scope:scope),preferredHealthyVideoHost:selected.host,prefersBackupAudioURL:PlaybackAudioURLPolicy.stored(),healthSummary:health,isCellularNetwork:scope.networkClass=="cellular")
                guard !video.isEmpty,!plan.runnableURLs.isEmpty || !plan.knownFailedURLs.isEmpty else{continue}
                return .init(scope:scope,credentialVersion:credentialVersion,accountMID:accountMID,videoCandidates:Array(video.prefix(3)),audioCandidates:plan.runnableURLs,knownFailedAudioCandidates:plan.knownFailedURLs,variant:v)
            } else if data.durl?.count==1,let d=data.durl?.first {
                let video=BiliDeclaredMediaPolicy.candidates(primary:URL(string:d.url),backups:(d.backupURL ?? []).compactMap(URL.init(string:)))
                guard video.contains(selected) else{continue}
                return .init(scope:scope,credentialVersion:credentialVersion,accountMID:accountMID,
                    videoCandidates:Array(([selected]+video).removingDuplicates().filter(BiliDeclaredMediaPolicy.acceptsRelay).prefix(3)),audioCandidates:[],knownFailedAudioCandidates:[],variant:v)
            }
        }
        return nil
    }
}
/// Each immutable account credential epoch has a distinct risk actor and WBI cache.
/// Old responses have no path to another epoch's mutable state.
@MainActor final class DesktopCredentialEpoch {
    let snapshot:BiliAccountCredentialSnapshot
    let risk=BiliAPIRiskControl()
    var signingKeys:WBIKeys?
    var keysDate:Date?
    private var tasks:[UUID:URLSessionDataTask]=[:]
    init(_ snapshot:BiliAccountCredentialSnapshot){self.snapshot=snapshot}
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
    private var credentialEpoch:DesktopCredentialEpoch?
    private var accountObserver:AnyCancellable?
    private let apiBase=URL(string:"https://api.bilibili.com")!
    private let passportBase=URL(string:"https://passport.bilibili.com")!
    struct Details:Decodable,Sendable{let cid:Int; let desc:String?; let pages:[VideoPage]?; let dimension:VideoDimension?;let aid:Int?}
    init(account injectedAccount:SessionStore?=nil,configuration injectedConfiguration:URLSessionConfiguration?=nil){
        // Persistent macOS file-based login Keychain (TN3137/TN3125), isolated service namespace,
        // non-syncable, zero UserDefaults/DP fallback. Not memory-only.
        account=injectedAccount ?? SessionStore(keychain:KeychainStore.macLoginKeychain(service:"cc.bili.desktop.LocalSession.v1"))
        let config=injectedConfiguration ?? URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies=false;config.httpCookieStorage=nil
        config.urlCache=nil;config.httpMaximumConnectionsPerHost=4
        config.timeoutIntervalForRequest=12;config.timeoutIntervalForResource=20
        session=URLSession(configuration:config,delegate:MacAPIRedirectFence(),delegateQueue:nil)
        accountObserver=account.$playbackAccountCredentialVersion.dropFirst().sink{ [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,let epoch=self.credentialEpoch,epoch.snapshot != self.snapshot() else{return}
                epoch.cancelAll();self.credentialEpoch=nil
            }
        }
    }
    nonisolated static func watchPage(_ movie:Movie)->URL?{
        guard BiliVideoID.extractBVID(from:movie.bvid)==movie.bvid else{return nil}
        return URL(string:"https://www.bilibili.com/video/"+movie.bvid)
    }
    func snapshot(_ purpose:BiliAccountPurpose = .playback)->BiliAccountCredentialSnapshot{
        account.threadSafeCredentialSnapshot(for:purpose,multiAccountEnabled:true)
    }
    func isCurrent(_ plan:MacDeclaredPlaybackPlan)->Bool{
        let auth=snapshot();return auth.version==plan.credentialVersion && auth.accountMID==plan.accountMID && plan.scope.isCurrent()
    }
    private func context(for auth:BiliAccountCredentialSnapshot)throws->DesktopCredentialEpoch{
        try Task.checkCancellation()
        guard snapshot()==auth else{throw CatalogError.changedScope}
        if let epoch=credentialEpoch,epoch.snapshot==auth{return epoch}
        credentialEpoch?.cancelAll()
        let epoch=DesktopCredentialEpoch(auth)
        credentialEpoch=epoch
        return epoch
    }
    private func validate(_ epoch:DesktopCredentialEpoch)throws{
        try Task.checkCancellation()
        guard credentialEpoch === epoch,snapshot()==epoch.snapshot else{throw CatalogError.changedScope}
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
    private func get<T:Decodable>(_ route:String,_ params:[String:String],_:T.Type,auth:BiliAccountCredentialSnapshot,
            base:URL?=nil,anonymous:Bool=false,allowGuestNav:Bool=false) async throws -> (T,HTTPURLResponse){
        let url=try BiliContentEndpoint.resolvedURL(base:base ?? apiBase,path:route,query:params)
        guard url.scheme=="https",["api.bilibili.com","passport.bilibili.com"].contains(url.host ?? "") else{throw CatalogError.rejected}
        var req=URLRequest(url:url,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:12)
        req.httpShouldHandleCookies=false
        req.setValue(anonymous ? auth.anonymousCookieHeader : auth.cookieHeader,forHTTPHeaderField:"Cookie")
        req.setValue(base==passportBase ? "https://passport.bilibili.com/login" : "https://www.bilibili.com/",forHTTPHeaderField:"Referer")
        req.setValue("https://www.bilibili.com",forHTTPHeaderField:"Origin")
        req.setValue("application/json, text/plain, */*",forHTTPHeaderField:"Accept")
        req.setValue("zh-CN,zh;q=0.9",forHTTPHeaderField:"Accept-Language")
        let epoch=try context(for:auth)
        let fence=await epoch.risk.checkCooldownAndEpoch(for:req)
        try validate(epoch)
        if fence.decision.isCoolingDown{throw BiliAPIError.api(code:fence.decision.reasonCode,message:"接口冷却中，请稍后重试。")}
        let (bytes,response)=try await send(req,epoch:epoch)
        try validate(epoch)
        guard let http=response as? HTTPURLResponse else{throw CatalogError.unavailable}
        await epoch.risk.recordHTTPResponse(http,for:req,expectedEpoch:fence.epoch)
        try validate(epoch)
        guard http.statusCode==200 else{throw BiliAPIError.api(code:http.statusCode,message:nil)}
        let envelope=try JSONDecoder.bili.decode(BiliResponse<T>.self,from:bytes)
        if allowGuestNav,route=="/x/web-interface/nav",!auth.isLoggedIn,envelope.code == -101,let payload=envelope.payload {return(payload,http)}
        return (try envelope.unwrap(),http)
    }
    private func movies(_ videos:[VideoItem])->[Movie]{
        var seen=Set<String>();return videos.filter{Self.watchPage(Movie($0)) != nil && seen.insert($0.bvid).inserted}.map(Movie.init)
    }
    func popular(page:Int=1) async throws->[Movie]{
        let (data,_)=try await get(BiliContentEndpoint.popularPath,BiliContentEndpoint.popularQuery(page:page),BiliPage<VideoItem>.self,auth:snapshot())
        return movies(data.list ?? [])
    }
    func recommended(index:Int=0) async throws->[Movie]{
        let auth=snapshot();let keys=try await wbi(auth)
        let (data,_)=try await get(BiliContentEndpoint.recommendPath,WBISigner.sign(BiliContentEndpoint.recommendQuery(freshIndex:index,pageSize:20),keys:keys),RecommendFeedData.self,auth:auth)
        return movies(data.feedItems.compactMap{$0.asVideoItem()})
    }
    func search(_ keyword:String,page:Int=1) async throws->[Movie]{
        let auth=snapshot();let keys=try await wbi(auth)
        let (data,_)=try await get(BiliContentEndpoint.searchPath,WBISigner.sign(BiliContentEndpoint.searchQuery(keyword:keyword,searchType:"video",page:page,order:nil),keys:keys),SearchTypeData<SearchVideoItem>.self,auth:auth)
        return movies((data.result ?? []).map{$0.asVideoItem()})
    }
    func dynamic(offset:String?=nil) async throws -> MacDynamicVideoPage {
        let auth=snapshot();guard auth.isLoggedIn else{throw BiliAPIError.missingSESSDATA}
        return try await get(BiliContentEndpoint.dynamicPath,BiliContentEndpoint.dynamicQuery(type:"video",hostMID:nil,offset:offset),MacDynamicVideoPage.self,auth:auth).0
    }
    func comments(aid:Int,hot:Bool,expectedAuth:BiliAccountCredentialSnapshot?=nil) async throws -> [MacCommentPreview] {
        guard aid>0 else{throw CatalogError.rejected}
        let auth=expectedAuth ?? snapshot()
        let query=["oid":String(aid),"type":"1","mode":hot ? "3":"2","plat":"1","pagination_str":#"{"offset":""}"#]
        return try await get(BiliContentEndpoint.commentsPath,query,MacCommentPage.self,auth:auth).0.items
    }
    func related(_ movie:Movie,expectedAuth:BiliAccountCredentialSnapshot?=nil) async throws->[Movie]{
        let auth=expectedAuth ?? snapshot();guard Self.watchPage(movie) != nil else{throw CatalogError.rejected}
        let (data,_)=try await get(BiliContentEndpoint.relatedPath,["bvid":movie.bvid,"pn":"1","ps":"40"],[VideoItem].self,auth:auth)
        return movies(data)
    }
    func profile() async throws->NavUserInfo{
        let auth=snapshot();let (user,_)=try await get("/x/web-interface/nav",[:],NavUserInfo.self,auth:auth,allowGuestNav:true)
        guard snapshot()==auth, user.mid==auth.accountMID || !auth.isLoggedIn else{throw CatalogError.changedScope}
        if auth.isLoggedIn,user.isLogin==true,let mid=auth.accountMID{account.updateAccountUser(mid:mid,user:user)}
        return user
    }
    private func wbi(_ auth:BiliAccountCredentialSnapshot) async throws->WBIKeys{
        let epoch=try context(for:auth)
        if let keys=epoch.signingKeys,let date=epoch.keysDate,WBISigner.isKeyFresh(storedAt:date){return keys}
        let (nav,_)=try await get("/x/web-interface/nav",[:],NavUserInfo.self,auth:auth,allowGuestNav:true)
        try validate(epoch)
        guard let image=nav.wbiImg else{throw BiliAPIError.missingPayload}
        let img=URL(string:image.imgURL)?.deletingPathExtension().lastPathComponent ?? ""
        let sub=URL(string:image.subURL)?.deletingPathExtension().lastPathComponent ?? ""
        guard img.count==32,sub.count==32 else{throw BiliAPIError.missingPayload}
        let keys=WBIKeys(imgKey:img,subKey:sub)
        try validate(epoch);epoch.signingKeys=keys;epoch.keysDate=Date();return keys
    }
    func stream(_ movie:Movie,selectedCID:Int? = nil,expectedAuth:BiliAccountCredentialSnapshot?=nil) async throws->(MacDeclaredPlaybackPlan,Details,Int){
        guard Self.watchPage(movie) != nil else{throw CatalogError.rejected}
        let auth=expectedAuth ?? snapshot();let scope=PlaybackCDNRouteHealthScope.current()
        let (details,_)=try await get(BiliContentEndpoint.detailPath,["bvid":movie.bvid],Details.self,auth:auth)
        let cid=selectedCID ?? details.cid
        guard cid==details.cid || details.pages?.contains(where:{$0.cid==cid})==true else{throw CatalogError.rejected}
        let keys=try await wbi(auth)
        var params=BiliSharedPlayURLQuery.base(bvid:movie.bvid,cid:cid,qn:126,tryLook:!auth.isLoggedIn)
        params["platform"]="pc"
        let (data,_)=try await get("/x/player/wbi/playurl",WBISigner.sign(params,keys:keys),PlayURLData.self,auth:auth)
        guard snapshot()==auth,scope.isCurrent() else{throw CatalogError.changedScope}
        guard let plan=MacDeclaredPlaybackPlan.resolve(data:data,scope:scope,credentialVersion:auth.version,accountMID:auth.accountMID,codec:VideoCodecPreference.stored()) else{throw CatalogError.unsupported}
        return (plan,details,cid)
    }
    func generateLogin(expectedAuth:BiliAccountCredentialSnapshot) async throws->QRCodeLoginInfo{
        try await get("/x/passport-login/web/qrcode/generate",[:],QRCodeLoginInfo.self,auth:expectedAuth,base:passportBase,anonymous:true).0
    }
    func pollLogin(_ key:String,expectedAuth:BiliAccountCredentialSnapshot) async throws->QRCodeLoginPollStatus{
        let epoch=try context(for:expectedAuth)
        let (data,http)=try await get("/x/passport-login/web/qrcode/poll",["qrcode_key":key],QRCodeLoginPollData.self,auth:expectedAuth,base:passportBase,anonymous:true)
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
            try account.saveLoginCookies(credentials,credentialKind:.web)
            epoch.cancelAll();credentialEpoch=nil
        }
        return data.status
    }
}
