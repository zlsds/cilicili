import SwiftUI
import Combine
import AVKit
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreText
import QuartzCore

// Native adapter around the exact shared 1095 planner and classifier. Evidence writes
// are returned to the calling account/generation owner; no detached task changes health.
private struct MacAudioPrecheckResult:Sendable{let outcome:MPVAudioStartupPrecheck.Outcome;let transportFailures:[String:String];let candidates:MacAudioCandidateDiagnostics.Summary;let confirmedFailedURLs:Set<URL>}
private final class MacAudioPrecheckEvidence:@unchecked Sendable{
    private let lock=NSLock();private var failures=[String:String]()
    // ONE raw probe disposition map per precheck attempt, fed by the single probe callback.
    // Pending entries exist only for diagnostics; they never count as confirmed failures.
    private enum Observation{
        case pending,finished(MPVAudioStartupPrecheck.ProbeDisposition,MacAudioCandidateDiagnostics.ProbeDetail)
        var diagnosticState:MacAudioCandidateDiagnostics.ProbeState{
            switch self{case .pending:return .pendingAtSnapshot;case .finished(let disposition,_):return MacAudioCandidateDiagnostics.state(disposition)}
        }
        var isConfirmedFailure:Bool{
            if case .finished(let disposition,_)=self{return MacAudioRefreshFailureEvidence.isConfirmedProbeFailure(disposition)};return false
        }
    }
    private var observations=[URL:Observation]()
    func begin(_ url:URL){lock.withLock{observations[url] = .pending}}
    func finish(_ url:URL,_ disposition:MPVAudioStartupPrecheck.ProbeDisposition,detail:MacAudioCandidateDiagnostics.ProbeDetail){lock.withLock{observations[url] = .finished(disposition,detail)}}
    func observed()->(states:[URL:MacAudioCandidateDiagnostics.ProbeState],details:[URL:MacAudioCandidateDiagnostics.ProbeDetail],confirmedFailed:Set<URL>){
        lock.withLock{
            let details=observations.compactMapValues{observation -> MacAudioCandidateDiagnostics.ProbeDetail? in
                if case .finished(_,let detail)=observation{return detail};return nil
            }
            return (observations.mapValues(\.diagnosticState),details,Set(observations.compactMap{$0.value.isConfirmedFailure ? $0.key:nil}))
        }
    }
    func record(_ host:String,_ reason:String){lock.withLock{failures[host]=reason}}
    func snapshot()->[String:String]{lock.withLock{failures}}
}
private enum MacAudioPrecheckAdapter{
    static func run(_ plan:MacDeclaredPlaybackPlan) async -> MacAudioPrecheckResult{
        let config=SharedPlaybackTransport.makeEphemeralConfig(maxConnections:3,serviceType:.responsiveData,requestTimeout:MPVAudioStartupPrecheck.budgetSeconds,resourceTimeout:MPVAudioStartupPrecheck.budgetSeconds)
        config.httpShouldSetCookies=false;config.httpCookieStorage=nil
        let session=URLSession(configuration:config,delegate:SharedMediaProbeRedirectFence(),delegateQueue:nil)
        let headers=DASHAudioRecovery.mediaHeaders(SharedPlaybackTransport.playbackHeaders(referer:"https://www.bilibili.com/",cookieHeader:nil))
        let evidence=MacAudioPrecheckEvidence()
        let firstByteEvidence=plan.audioProbePrefixBytes>1 ? MPVAudioStartupPrecheck.FirstByteEvidence():nil
        let sameTrackBackupURLs: Set<URL> = {
            guard plan.audioProbePrefixBytes > 1, let audioStream = plan.variant.audioStream else { return [] }
            return Set([URL(string: audioStream.baseURL)].compactMap { $0 } + audioStream.backupPlayURLs)
        }()
        let capturedScope = plan.scope
        let outcome=await MPVAudioStartupPrecheck.run(runnableURLs:plan.audioCandidates,knownFailedURLs:plan.knownFailedAudioCandidates,firstByteEvidence:firstByteEvidence,sameTrackBackupURLs:sameTrackBackupURLs,ownedSession:session,scopeValidator:{capturedScope.isCurrent()},probe:{url in
            evidence.begin(url)
            let req=MPVAudioStartupPrecheck.request(url:url,headers:headers,prefixBytes:plan.audioProbePrefixBytes)
            let disposition:MPVAudioStartupPrecheck.ProbeDisposition
            let detail:MacAudioCandidateDiagnostics.ProbeDetail
            let began=ContinuousClock.now
            func elapsedMs()->Double{let d=ContinuousClock.now-began;return Double(d.components.seconds)*1000+Double(d.components.attoseconds)/1e15}
            do{
                let result=try await SharedBoundedPrefixProbe.read(req,limit:plan.audioProbePrefixBytes,requireExactPrefix:plan.audioProbePrefixBytes>1,onVerifiedFirstByte:{firstByteEvidence?.record(url)},session:session)
                disposition=MPVAudioStartupPrecheck.classify(response:result.response,count:result.count,requestedURL:url,requiredPrefixBytes:plan.audioProbePrefixBytes)
                detail = .response(result.response,requestedURL:url,bytes:result.count,prefix:plan.audioProbePrefixBytes,elapsedMs:elapsedMs())
            }catch{
                disposition=MPVAudioStartupPrecheck.classify(error:error,host:url.host)
                detail = .failure(error,elapsedMs:elapsedMs())
            }
            evidence.finish(url,disposition,detail:detail);return disposition
        },onTransportFailure:{host,reason in evidence.record(host,reason)})
        let observed=evidence.observed()
        let candidates=MacAudioCandidateDiagnostics.summarize(runnable:plan.audioCandidates,knownFailed:plan.knownFailedAudioCandidates,
            observations:observed.states,selected:outcome.deferredInitialPrimary ?? outcome.audioFiles.first,fallback:outcome.fallbackAudio ?? [],details:observed.details)
        return .init(outcome:outcome,transportFailures:evidence.snapshot(),candidates:candidates,confirmedFailedURLs:observed.confirmedFailed)
    }
}
// Redacted playback diagnostics sidecar (zero URLs, cookies, tokens, or account IDs).
enum MacPlaybackDiagLogger{
    private static let queue=DispatchQueue(label:"cc.bili.mac.diaglog",qos:.utility)
    private static let isoFormatter:ISO8601DateFormatter={let f=ISO8601DateFormatter();f.formatOptions=[.withInternetDateTime,.withFractionalSeconds];return f}()
    static let logURL:URL={
        let dir=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/CiliciliDev",isDirectory:true)
        return dir.appendingPathComponent("playback-diag.jsonl")
    }()
    static func write(_ payload:[String:Any]){
        var row=payload
        row["ts"]=isoFormatter.string(from:Date())
        guard JSONSerialization.isValidJSONObject(row),let data=try? JSONSerialization.data(withJSONObject:row) else{return}
        queue.async{
            let dir=logURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
            var line=data;line.append(0x0A)
            if let handle=try? FileHandle(forWritingTo:logURL){
                try? handle.seekToEnd();try? handle.write(contentsOf:line);try? handle.close()
            }else{
                try? line.write(to:logURL,options:.atomic)
            }
        }
    }
}
@MainActor final class Shortcuts: ObservableObject {
    @Published var map = KeyMap(data: UserDefaults.standard.data(forKey:"mac.bindings.v1"))
    func save() { UserDefaults.standard.set(map.data, forKey:"mac.bindings.v1") }
}
@MainActor final class WindowState: ObservableObject {
    let seekUndo = PlayerSeekUndoController()
    enum Section: String, CaseIterable, Identifiable {
        case recommend="推荐", popular="热门", dynamic="动态", search="搜索", history="观看历史", profile="我的"
        var id:Self{self}
        var icon:String{switch self{case .recommend:"house";case .popular:"flame";case .dynamic:"person.2";case .search:"magnifyingglass";case .history:"clock";case .profile:"person.crop.circle"}}
        var isFeed:Bool{self != .history && self != .profile}
    }
    @Published var section:Section = .recommend
    @Published var listing=[Movie]()
    @Published var history=[MacHistoryEntry]()
    @Published var searchText="" { didSet { if oldValue != searchText, searchResolveTask != nil { cancelSearchResolution() } } }
    private var searchResolveTask: Task<Void, Never>?
    private var searchResolveID = UUID()
    @Published var searchResolveIssue: String?
    @Published var submittedSearch=""
    @Published var canLoadMore=false
    @Published var comments=[MacCommentPreview]()
    @Published var selectedCommentSort: CommentSort = CommentSort.readDefault()
    @Published private(set) var commentInputDisabled = false
    @Published private(set) var commentsClosed = false
    @Published private(set) var detailInteractionEpoch = 0
    @Published var commentsLoading=false
    @Published var commentsIssue:String?
    @Published var relatedLoading=false
    @Published var relatedIssue:String?
    @Published var canLoadMoreComments=false
    @Published var canLoadMoreRelated=false
    var panelIssue:String?{shelfPanel == .comments ? commentsIssue:relatedIssue}
    var panelLoading:Bool{shelfPanel == .comments ? commentsLoading:relatedLoading}
    @Published var related=[Movie]()
    @Published var dynamicItems=[DynamicFeedItem]()
    @Published var position:Double=0
    @Published var duration:Double=0
    @Published var playbackPaused=false
    @Published var speed:Double=1
    @Published var speedBoostPhase: PlayerSpeedBoostPhase = .idle
    @Published var speedBoostRate: Double = PlayerSpeedBoostPolicy.defaultBoostRate
    @Published var isSpeedBoostLockHighlighted = false
    @Published var volume:Double=100
    @Published var sliderValue:Double=0
    @Published var editingSeek=false
    @Published var gesturePreviewSeconds:Double?
    private var page=1
    private var recommendIndex=0
    // Raw, display-only snapshot inputs; bounded by the shared disk policy, never a playback URL cache.
    private var recommendSnapshotVideos=[VideoItem]()
    private var relatedRawVideos=[VideoItem]()
    private var relatedPagination=VideoDetailRelatedPaginationEngine()
    private var dynamicOffset:String?
    private var dynamicAllItems=[DynamicFeedItem]()
    private var dynamicVisibleWindow=DynamicFeedVisibleWindow<DynamicFeedItem>()
    private var dynamicVisitedCursors=Set<String>()
    private var dynamicServerHasMore=false
    private var recoveryCoordinator=VideoDetailPlaybackRecoveryCoordinator()
    private var routeRetryBudget=SameRepresentationRouteRetryBudget()
    private var chainFailedVideoURLMemory=MPVChainFailedVideoURLMemory()
    private var recoveryAttemptCount=0
    private let maxRecoveryReloadAttempts=1
    let followingDirectory=MacFollowingDirectory()
    @Published var dynamicHostMID:Int?
    @Published var browseAccountEpoch=0
    var browseFilterKey:String{
        guard section == .dynamic else{return section.rawValue}
        return "\(browseAccountEpoch)|\(section.rawValue)|\(dynamicHostMID.map(String.init) ?? "all")"
    }
    func chooseDynamicCreator(_ mid:Int?){guard dynamicHostMID != mid else{return};clearCardStartup();dynamicHostMID=mid}
    private var controlsPending=false
    private var commentTask:Task<Void,Never>?
    private var relatedTask:Task<Void,Never>?
    private var commentRequestID=UUID()
    private var relatedRequestID=UUID()
    private var commentSubject:Int?
    private var loadedCommentSort: CommentSort?
    private let previewHydrator = CommentReplyPreviewHydrator()
    private var commentCursor:String?
    private var commentsFetched=false
    private var relatedFetched=false
    @Published var selectedRoute: PlaybackCDNRouteEndpoint?
    @Published var current: Movie?
    @Published var currentDetail:DesktopCatalog.Details?
    @Published var currentCID:Int?
    @Published var shelfPanel:ShelfPanel?
    enum ShelfPanel:String {case info, episodes, continued, comments, related}
    @Published var fileTitle: String?
    @Published var listIssue: String?
    @Published var playbackIssue: String?
    @Published var loading = false
    @Published var visibility:NavigationSplitViewVisibility = .all
    // Keep the user's normal split-view visibility even while the player is immersive.
    // Native NSWindow fullscreen is independent; this state never changes the window frame.
    @Published private var playerPresentation=PlayerFullscreenPresentation()
    var isPlayerFullscreen:Bool {playerPresentation.isActive}
    var playerColumnVisibility:Binding<NavigationSplitViewVisibility>{
        Binding(get:{self.playerPresentation.effectiveVisibility(normal:self.visibility,immersive:.detailOnly)},set:{if !self.isPlayerFullscreen{self.visibility=$0}})
    }
    var canTogglePlayerFullscreen:Bool {current != nil || fileTitle != nil}
    func enterPlayerFullscreen(){playerPresentation.enter(hasMedia:canTogglePlayerFullscreen)}
    func togglePlayerFullscreen(){playerPresentation.toggle(hasMedia:canTogglePlayerFullscreen)}
    func exitPlayerFullscreen(){if isPlayerFullscreen{playerPresentation.exit()}}
    #if canImport(Libmpv)
    var playbackInputActivationID:UUID {nativeGeneration ?? generation}
    #else
    var playbackInputActivationID:UUID {generation}
    #endif
    func updateGesturePreview(_ seconds:Double?){
        guard let seconds,seconds.isFinite,ready,duration>0 else{
            if gesturePreviewSeconds != nil{gesturePreviewSeconds=nil}
            return
        }
        gesturePreviewSeconds=max(0,min(seconds,duration))
    }
    @Published var ready = false
    @Published var loadingPlayback = false
    @Published var apiMilliseconds:Double?
    @Published var fileLoadedMilliseconds:Double?
    @Published var restartMilliseconds:Double?
    @Published var rawRestartMilliseconds:Double?
    @Published var drawableMilliseconds:Double?
    @Published var audioReadyMilliseconds:Double?
    private var audioReadySinceSubmitMilliseconds:Double?
    @Published var audioPrecheckMilliseconds:Double?
    @Published var audioSwitchCount=0
    @Published var selectedAudioHost:String?
    @Published private(set) var selectedAudioSpecification:MacObservedAudioSpec?
    @Published private var playbackDiagnostics = MacPlaybackDiagnosticsSnapshot()
    private var lastDiagLogClock:CFTimeInterval=0
    private var mediaOpenClock:CFTimeInterval?
    private var startupTapIntent:StartupTapIntent?
    private var startupTapAttempt:UUID?
    private var startupSubphaseKeys=Set<String>()
    private func noteStartupSubphase(_ key:String, at now:Double=CACurrentMediaTime(), extra:[String:String]=[:]){
        guard let intent=startupTapIntent,now.isFinite,now>=intent.at,startupSubphaseKeys.insert(key).inserted else{return}
        var fields=extra;fields[key]=String(format:"%.1f",(now-intent.at)*1000)
        StartupTapMeasurementLedger.shared.evidence(intent,values:fields)
    }
    private func startupStage(_ name:String){
        guard let startupTapIntent,let startupTapAttempt else{return}
        StartupTapMeasurementLedger.shared.stage(startupTapIntent,attempt:startupTapAttempt,name:name)
    }
    private func invalidateStartupTap(_ reason:String){
        if let startupTapIntent{StartupTapMeasurementLedger.shared.invalidate(startupTapIntent,reason:reason)}
        startupTapIntent=nil;startupTapAttempt=nil;startupSubphaseKeys.removeAll(keepingCapacity:true)
        #if canImport(Libmpv)
        nativeSurface?.metalLayer.cancelQualified()
        #endif
    }
    private var mpvSubmitClock:CFTimeInterval?
    let player = AVPlayer()
#if canImport(Libmpv)
    private let native = MacMPVBackend()
    private weak var nativeSurface:MacMPVMetalHostView?
    private var pendingNativeURL:URL?
    private var audioPrecheckTask:Task<MacAudioPrecheckResult,Never>?
    private var audioRecoveryRefreshTask: Task<Void,Never>?
    private var audioRecoveryFailedURLs = Set<URL>()
    private var audioRecoveryRefreshAttempts = 0
    private var audioRecoveryCompatibilityAttempts = 0
    private var audioRecoveryCDNConfiguration:MacAudioRecoveryCDNConfiguration?
    private var audioLaunchTask:Task<Void,Never>?
    private var activeBackupProbeLease:MPVAudioStartupPrecheck.BackupProbeLease?
    private var nativeResumeTime:Double=0
    private func disposeActiveBackupProbeLease(){
        activeBackupProbeLease?.dispose();activeBackupProbeLease=nil
    }
    private var nativeGeneration:UUID? {nativeSession.attempt}
    private struct PreparedNativeLaunch {
        let url: URL
        let relay: MPVStableVideoRangeRelay?
        let mediaID: UUID
        let attempt: UUID
        let audio: URL?
        let fallback: [URL]?
        let deferredPrimary: URL?
        let lease: MPVAudioStartupPrecheck.BackupProbeLease?
    }
    private var nativeSession = MacNativeLaunchOwnership<PreparedNativeLaunch>()
    private var surfaceWaitTask: Task<Void,Never>?
    private var relayStartTask:Task<Void,Never>?
    private var nativeRelay:MPVStableVideoRangeRelay?
    private var nativeResumePaused=false
    private struct ManualRenditionTrace {
        let id:UUID
        let start:CFTimeInterval
        let to:MacRenditionKey
    }
    private var manualRenditionTrace: ManualRenditionTrace?
    private var manualRestoreControls:(rate:Double,volume:Double)?
    private var manualSwitchTask:Task<Void,Never>?
    @Published private(set) var manualSwitchPending=false
    @Published private(set) var manualVariantIssue:String?
    var currentManualChoice:MacRenditionKey? { activePlan.flatMap { MacRenditionKey($0.variant) } }
    func manualChoices()->[MacRenditionKey] {
        guard let plan=activePlan,catalog.isCurrent(plan),let source=plan.manualManifest,source.bvid==current?.bvid,source.cid==currentCID else {return []}
        return source.options(plan:plan)
    }
    func selectManual(_ requested:MacRenditionKey) {
        guard ready,!editingSeek,speedBoostPhase == .idle, !manualSwitchPending,let original=activePlan,
              let movie=current,let cid=currentCID,requested != currentManualChoice,catalog.isCurrent(original) else{return}
        let mediaID=generation, trace=ManualRenditionTrace(id:UUID(),start:CACurrentMediaTime(),to:requested)
        MacPlaybackDiagLogger.write(["event":"manualRenditionRequested","id":trace.id.uuidString,"to":requested.testIdentifier,"cid":cid])
        manualSwitchPending=true;manualVariantIssue=nil
        manualSwitchTask=Task { @MainActor [weak self] in
            guard let self else{return}
            do {
                let next=try await self.catalog.exactManualPlan(movie:movie,cid:cid,original:original,requested:requested)
                try Task.checkCancellation()
                guard self.generation==mediaID,self.current?.bvid==movie.bvid,self.currentCID==cid,self.ready,
                      self.speedBoostPhase == .idle,!self.editingSeek,self.catalog.isCurrent(next),let url=next.videoCandidates.first else {throw CatalogError.changedScope}
                self.invalidateStartupTap("manualRendition")
                let restore=(rate:self.speed,volume:self.volume)
                let priorPos=self.position,priorPause=self.playbackPaused,oldKey=self.currentManualChoice
                guard let capture=self.nativeSession.beginCapture() else {throw CatalogError.changedScope}
                self.controlsPending=false;self.ready=false;self.loadingPlayback=true
                self.native.snapshotStateAndStop { [weak self] pos,_,paused in
                    Task { @MainActor [weak self] in
                        guard let self,self.generation==mediaID,self.current?.bvid==movie.bvid,self.currentCID==cid,
                              self.nativeSession.ownsCapture(capture) else{return}
                        self.manualSwitchPending=false
                        guard self.catalog.isCurrent(next) else {self.close();return}
                        self.stopRelay()
                        self.nativeResumeTime=pos.flatMap { $0.isFinite && $0>=0 ? $0 : nil } ?? priorPos
                        self.nativeResumePaused=paused ?? priorPause
                        self.manualRestoreControls=restore;self.manualRenditionTrace=trace
                        self.recoveryCoordinator.reset();self.routeRetryBudget.resetForExplicitUserChange();self.chainFailedVideoURLMemory.clear()
                        self.confirmedUnplayableVideoURLs.removeAll();self.recoveryAttemptCount=0
                        self.audioRecoveryRefreshTask?.cancel();self.audioRecoveryRefreshTask=nil
                        self.audioRecoveryFailedURLs.removeAll();self.audioRecoveryRefreshAttempts=0;self.audioRecoveryCompatibilityAttempts=0;self.audioRecoveryCDNConfiguration=nil;self.selectedAudioSpecification=nil
                        self.restartMilliseconds=nil;self.rawRestartMilliseconds=nil;self.drawableMilliseconds=nil
                        self.fileLoadedMilliseconds=nil;self.audioReadyMilliseconds=nil;self.audioReadySinceSubmitMilliseconds=nil;self.playbackIssue=nil
                        self.activePlan=next;self.pendingNativeURL=url;self.selectedRoute = .selected(url:url)
                        MacPlaybackDiagLogger.write(["event":"manualRenditionCommitted","id":trace.id.uuidString,"from":oldKey?.testIdentifier ?? "unknown",
                            "to":requested.testIdentifier,"cid":cid,"resume":self.nativeResumeTime,"paused":self.nativeResumePaused,"rate":restore.rate])
                        self.startNativeIfReady()
                    }
                }
            } catch {
                guard self.generation==mediaID,!Task.isCancelled else{return}
                self.manualSwitchPending=false;self.manualVariantIssue=error.localizedDescription
                MacPlaybackDiagLogger.write(["event":"manualRenditionRejected","id":trace.id.uuidString,"to":requested.testIdentifier,"cid":cid])
            }
        }
    }
    private var confirmedUnplayableVideoURLs=Set<URL>()
    @Published var relayStage=""
    @Published var nativeStage = ""
    func attachNativeSurface(_ view:MacMPVMetalHostView){
        guard view.window != nil else{return}
        noteStartupSubphase("macSurfaceAttachedMs",extra:["macSurfaceReused":nativeSurface === view ? "1":"0"])
        if nativeSurface === view { startNativeIfReady();return }
        nativeSurface?.onDrawableChange = nil
        nativeSurface=view
        view.onDrawableChange = { [weak self, weak view] pixels in
            guard let self, let view, self.nativeSurface === view else { return }
            if let attempt = self.nativeSession.submittedAttempt {
                self.native.drawableSizeChanged(pixels, expected: attempt)
            } else if self.nativeSession.waitingForSurface {
                self.startNativeIfReady()
            } else {
                self.submitPreparedNativeIfReady()
            }
        }
        // Reattachment of the same NSView retains the exact handle/layer; only a truly new
        // layer requires teardown. Preserve current media and paused intent before replacing it.
        if let capture=nativeSession.beginCapture() {
            let oldID=generation
            controlsPending=false
            cancelNativePreparation()
            native.snapshotStateAndStop{ [weak self] pos,_,paused in
                Task{@MainActor [weak self] in
                    guard let self,self.generation==oldID,self.nativeSession.ownsCapture(capture) else{return}
                    self.stopRelay()
                    if let pos,pos.isFinite,pos>=0{self.nativeResumeTime=pos}
                    if let paused{self.nativeResumePaused=paused}
                    self.ready=false;self.loadingPlayback=true;self.startNativeIfReady()
                }
            }
        }else{startNativeIfReady()}
    }
    func detachNativeSurface(_ view:MacMPVMetalHostView){
        // A transient detach (window toolbar/full-screen/layout) does not own media lifetime.
        // Explicit close()/window disappearance owns termination and pending task cancellation.
        guard nativeSurface === view, let attempt = nativeSession.submittedAttempt else { return }
        native.drawableSizeChanged(nil, expected: attempt)
    }
    private func cancelNativePreparation(){
        surfaceWaitTask?.cancel();surfaceWaitTask=nil
        disposeActiveBackupProbeLease()
        relayStartTask?.cancel();relayStartTask=nil;audioPrecheckTask?.cancel();audioPrecheckTask=nil;audioLaunchTask?.cancel();audioLaunchTask=nil
    }
    private func stopRelay(next:MacNativeLaunchOwnership<PreparedNativeLaunch>.RestingPhase = .idle){
        nativeSession.reset(to:next)
        cancelNativePreparation()
        nativeRelay?.stop();nativeRelay=nil
    }
    // A surface may attach after refresh finished; revalidate again at actual start.
    private func validateAudioRecoveryCDN()->Bool{
        guard let configuration=audioRecoveryCDNConfiguration else{return true}
        guard configuration.permits(.current()) else{
            invalidateStartupTap("audioRefreshCDNChanged");pendingNativeURL=nil
            stopRelay(next:.terminal);ready=false;loadingPlayback=false;playbackIssue=CatalogError.changedScope.localizedDescription
            return false
        }
        return true
    }
    private func startNativeIfReady(){
        guard audioRecoveryRefreshTask==nil,nativeSession.canStart else { return }
        // A submitted engine owns its relay until explicit shutdown/replacement.
        // A CDN setting change affects future starts, not same-surface reattachment.
        if nativeSession.submittedAttempt != nil { return }
        guard validateAudioRecoveryCDN() else { return }
        if nativeGeneration != nil {
            submitPreparedNativeIfReady()
            return
        }
        if nativeSession.waitingForSurface {
            guard let view=nativeSurface,view.window != nil else { return }
            let rect=view.convertToBacking(view.bounds)
            guard MacMPVMetalHostView.pixelSize(width:rect.width,height:rect.height) != nil else { return }
        }
        guard let url=pendingNativeURL else { return }
        if let plan=activePlan,!catalog.isCurrent(plan){playbackIssue="登录或网络已改变，请重试。";loadingPlayback=false;nativeSession.reset(to:.terminal);return}
        let mediaID=generation,attempt=UUID()
        guard nativeSession.begin(attempt) else{return};nativeStage="打开媒体"
        if let intent=startupTapIntent{
            startupTapAttempt=StartupTapMeasurementLedger.shared.beginAttempt(intent,bvid:current?.bvid ?? "")
            startupStage("prepareMs")
        }
        if let plan=activePlan,plan.expectsExternalAudio,audioPrecheckTask==nil{audioPrecheckTask=Task.detached(priority:.userInitiated){await MacAudioPrecheckAdapter.run(plan)}}
        guard let plan=activePlan,let stream=plan.variant.videoStream else{
            launchNative(url:url,relay:nil,mediaID:mediaID,attempt:attempt);return
        }
        let eligible=plan.videoCandidates.filter{!confirmedUnplayableVideoURLs.contains($0)}
        guard let preferred=eligible.contains(url) ? url : eligible.first else{
            stopRelay(next:.terminal)
            playbackIssue="没有其他可用的已声明视频线路。";loadingPlayback=false;return
        }
        let resolution=MPVStableVideoRangeRelayScope.resolveDeclaredVideo(
            stream:stream,selectedVideoURL:preferred,sessionID:attempt.uuidString,
            accountScope:(plan.accountMID.map(String.init) ?? "guest")+"|"+String(plan.credentialVersion),
            cdnPreference:.automatic,usesAutomaticSelection:true,approvedDeclaredOrder:eligible)
        guard case .success(let rawScope)=resolution else{
            // Exact shared scope disallowed/foreign source: do not silently bypass it.
            stopRelay(next:.terminal)
            playbackIssue="视频线路未通过中继身份校验。";loadingPlayback=false;return
        }
        guard MPVStableVideoRangeRelayPolicy.stored() else{
            relayStage="中继已关闭 · 直连";launchNative(url:preferred,relay:nil,mediaID:mediaID,attempt:attempt);return
        }
        let scope=MPVStableVideoRangeRelayScope(sessionID:rawScope.sessionID,accountScope:rawScope.accountScope,
            representationID:rawScope.representationID,approvedURLs:rawScope.approvedURLs.filter{!confirmedUnplayableVideoURLs.contains($0)},
            isAutomaticSelection:rawScope.isAutomaticSelection,routeSummary:rawScope.routeSummary)
        let started=CACurrentMediaTime()
        do{
            let relay=try MPVStableVideoRangeRelay(scope:scope,httpHeaders:SharedPlaybackTransport.playbackHeaders(referer:"https://www.bilibili.com/",cookieHeader:nil),metricsID:attempt.uuidString)
            nativeRelay=relay;relayStage="中继探测"
            relayStartTask=Task{@MainActor [weak self] in
                guard let self else{relay.stop();return}
                let localURL:URL?
                do{localURL=try await relay.start()}catch{localURL=nil}
                guard !Task.isCancelled,self.generation==mediaID,self.nativeGeneration==attempt,
                      self.nativeRelay===relay else{relay.stop();return}
                guard self.catalog.isCurrent(plan) else{self.loadingPlayback=false;self.playbackIssue=CatalogError.changedScope.localizedDescription;self.stopRelay(next:.terminal);return}
                let elapsed=Int((CACurrentMediaTime()-started)*1000)
                let observedEvidence=relay.startCandidateEvidenceSnapshot()
                let probeRows=scope.approvedURLs.enumerated().compactMap { index,url -> [String:Any]? in
                    guard let observed=observedEvidence[url] else{return nil}
                    var row:[String:Any]=["index":index,"host":MPVStableVideoRangeRelay.strictCDNHostLabel(for:url.host),
                        "disposition":observed.disposition.rawValue,"reason":observed.reason]
                    if let ms=observed.elapsedMilliseconds { row["ms"]=ms }
                    if let code=observed.statusCode { row["status"]=code }
                    return row
                }
                MacPlaybackDiagLogger.write(["event":"relayPreflightV1","bvid":self.current?.bvid ?? "local",
                    "nativeAttemptID":attempt.uuidString,"tapID":self.startupTapIntent?.id.uuidString ?? "-","tapAttemptID":self.startupTapAttempt?.uuidString ?? "-","totalMs":elapsed,"approvedCount":scope.approvedURLs.count,
                    "probes":probeRows,"relayStarted":localURL != nil])
                if let localURL {
                    self.relayStage="中继已接管 · \(elapsed) ms"
                    self.launchNative(url:localURL,relay:relay,mediaID:mediaID,attempt:attempt)
                    return
                }
                let evidence=observedEvidence
                self.confirmedUnplayableVideoURLs.formUnion(evidence.values.filter{$0.disposition == .confirmedUnplayable}.map(\.url))
                let candidate=MPVStableVideoRangeRelay.selectDirectFallbackURL(primaryURL:preferred,
                    approvedURLs:scope.approvedURLs,evidence:evidence,excludedURLs:self.confirmedUnplayableVideoURLs,isAutomaticSelection:scope.isAutomaticSelection)
                relay.stop();self.nativeRelay=nil
                guard let candidate else{
                    self.stopRelay(next:.terminal)
                    self.relayStage="确认节点不可用";self.playbackIssue="已确认不可播放的线路，未盲目重连。"
                    self.loadingPlayback=false;return
                }
                // Same exact trap policy as mobile. Never speculatively switch for
                // a timeout/validator-only failure, healthy clean URL, or proven MCDN.
                if !self.ready, self.catalog.isCurrent(plan),
                   MPVStableVideoRangeRelay.shouldSkipRedirectMCDNTrap(
                    primaryURL: preferred, directURL: candidate, approvedURLs: scope.approvedURLs,
                    evidence: evidence, excludedURLs: self.confirmedUnplayableVideoURLs,
                    isAutomaticSelection: scope.isAutomaticSelection, hasSameQualityCleanAlternative: true),
                   let replacement = plan.sameQualityCleanRedirectAlternative(),
                   self.catalog.isCurrent(replacement), let alternateURL = replacement.videoCandidates.first
                {
                    // No native handle was submitted for this attempt. Keep the exact
                    // in-flight original audio precheck and current resume/pause/rate.
                    self.relayStartTask = nil
                    self.nativeSession.reset(to:.idle)
                    self.activePlan = replacement
                    self.pendingNativeURL = alternateURL
                    self.selectedRoute = .selected(url: alternateURL)
                    self.relayStage = "重定向受限 · 同清晰度切换编码"
                    MacPlaybackDiagLogger.write(["event":"relayDirectSkipTrap","bvid":self.current?.bvid ?? "unknown",
                        "reason":"disallowedRedirect","decision":"sameQualityCleanAlternate","mediaGeneration":mediaID.uuidString,
                        "fromQuality":plan.variant.quality,"toQuality":replacement.variant.quality,
                        "fromCodec":plan.variant.codec ?? "unknown","toCodec":replacement.variant.codec ?? "unknown",
                        "videoHost":MPVStableVideoRangeRelay.strictCDNHostLabel(for: alternateURL.host)])
                    self.startNativeIfReady()
                    return
                }
                self.relayStage="直连 · \(elapsed) ms";self.pendingNativeURL=candidate
                self.selectedRoute = .selected(url:candidate)
                self.launchNative(url:candidate,relay:nil,mediaID:mediaID,attempt:attempt)
            }
        }catch{
            // Listener construction failure is not evidence the media route is bad. Match
            // shared fallback's unknown-primary behavior, not an independent negative vote.
            relayStage="中继不可用 · 直连";launchNative(url:preferred,relay:nil,mediaID:mediaID,attempt:attempt)
        }
    }
    private func launchNative(url:URL,relay:MPVStableVideoRangeRelay?,mediaID:UUID,attempt:UUID){
        if let plan=activePlan,plan.expectsExternalAudio{
            guard let precheck=audioPrecheckTask else{playbackIssue=DASHAudioRecovery.exhausted;loadingPlayback=false;stopRelay(next:.terminal);return}
            audioLaunchTask=Task{@MainActor [weak self] in
                let result=await withTaskCancellationHandler{await precheck.value}onCancel:{precheck.cancel()}
                guard let self,!Task.isCancelled,self.generation==mediaID,self.nativeGeneration==attempt else{
                    result.outcome.backupProbeLease?.dispose();return
                }
                guard self.catalog.isCurrent(plan) else{
                    result.outcome.backupProbeLease?.dispose()
                    self.loadingPlayback=false;self.playbackIssue=CatalogError.changedScope.localizedDescription;self.stopRelay(next:.terminal);return
                }
                self.audioRecoveryFailedURLs.formUnion(MacAudioRefreshFailureEvidence.eligibleFailures(result.confirmedFailedURLs,declared:plan.audioCandidates))
                audioPrecheckMilliseconds=result.outcome.elapsedMs
                let selectionLabel=result.outcome.allConfirmedUnavailable ? "exhausted" : (result.outcome.deferredInitialPrimary != nil ? "deferredInitialPrimary" : (result.outcome.audioFiles.isEmpty ? "deferred" : (result.outcome.lastFailureReason=="initializerUnconfirmedLegacySync" ? "legacySync":"sync")))
                var fields=result.candidates.payload
                fields.merge(["event":"audioPrecheck","bvid":self.current?.bvid ?? "local","nativeAttemptID":attempt.uuidString,"tapID":self.startupTapIntent?.id.uuidString ?? "-","tapAttemptID":self.startupTapAttempt?.uuidString ?? "-",
                    "prefixBytes":plan.audioProbePrefixBytes,"requestProfile":"declaredGETRangeFromZeroIdentityMobileUABiliOriginRefererNoCredentials","selection":selectionLabel,"elapsedMs":result.outcome.elapsedMs,
                    "probed":result.outcome.probedCount,"skippedDead":result.outcome.skippedDeadCount,
                    "fallbackCount":result.outcome.fallbackAudio?.count ?? 0,"outcomeReason":result.outcome.allConfirmedUnavailable ? "allConfirmedUnavailable" : (selectionLabel == "deferred" ? "unresolved" : "selected")]){_,new in new}
                if let stream=plan.variant.audioStream {
                    fields["plannedAudioStreamID"]=stream.id ?? -1
                    fields["plannedAudioCodec"]=stream.codecs ?? "unknown"
                    fields["plannedAudioBitrate"]=stream.bandwidth ?? 0
                    fields["audioCompatibilityPlan"]=plan.usesAudioCompatibilityFallback
                }
                MacPlaybackDiagLogger.write(fields)
                if !plan.scope.isUnknown,NetworkPathSnapshot.shared.networkUnavailable != true{
                    for (host,reason) in result.transportFailures{MPVExternalAudioHostAvoidance.shared.markAvoided(host:host,scope:plan.scope,reason:reason,isConfirmedTransportFailure:true)}
                }
                let deferredPrimary=result.outcome.deferredInitialPrimary.flatMap(URL.init(string:))
                let audio=result.outcome.audioFiles.first.flatMap(URL.init(string:))
                let fallback=(result.outcome.fallbackAudio ?? []).compactMap(URL.init(string:))
                guard !result.outcome.allConfirmedUnavailable,deferredPrimary != nil || audio != nil || !fallback.isEmpty else{
                    result.outcome.backupProbeLease?.dispose()
                    self.handleExternalAudioExhaustion(plan:plan,mediaID:mediaID,attempt:attempt,source:"precheck",failedURLs:result.confirmedFailedURLs)
                    return
                }
                self.activeBackupProbeLease=result.outcome.backupProbeLease
                // Preserve non-nil fallback sentinel even for a single playable primary: decoded audio must be verified.
                self.stagePreparedNative(url:url,relay:relay,mediaID:mediaID,attempt:attempt,audio:audio,fallback:fallback,deferredInitialPrimary:deferredPrimary,backupProbeLease:result.outcome.backupProbeLease)
            }
        }else{stagePreparedNative(url:url,relay:relay,mediaID:mediaID,attempt:attempt,audio:nil,fallback:nil,deferredInitialPrimary:nil,backupProbeLease:nil)}
    }
    private func stagePreparedNative(url:URL,relay:MPVStableVideoRangeRelay?,mediaID:UUID,attempt:UUID,audio:URL?,fallback:[URL]?,deferredInitialPrimary:URL?,backupProbeLease:MPVAudioStartupPrecheck.BackupProbeLease?){
        guard generation==mediaID,nativeGeneration==attempt,
              nativeSession.prepare(.init(url:url,relay:relay,mediaID:mediaID,attempt:attempt,
                  audio:audio,fallback:fallback,deferredPrimary:deferredInitialPrimary,lease:backupProbeLease),for:attempt)
        else { backupProbeLease?.dispose();return }
        submitPreparedNativeIfReady()
        guard nativeGeneration==attempt,nativeSession.submittedAttempt==nil else { return }
        // Do not keep a ready relay/listener or audio lease indefinitely for a
        // detached/zero-size view. Expiry returns to waiting, not a codec failure.
        surfaceWaitTask=Task { @MainActor [weak self] in
            do { try await Task.sleep(for:.seconds(3)) } catch { return }
            guard let self,self.generation==mediaID,self.nativeGeneration==attempt,
                  self.nativeSession.submittedAttempt==nil else { return }
            self.surfaceWaitTask=nil
            self.stopRelay(next:.waitingForSurface)
            self.startNativeIfReady()
        }
    }
    private func submitPreparedNativeIfReady(){
        guard audioRecoveryRefreshTask==nil,nativeSession.canStart,let attempt=nativeGeneration,
              let view=nativeSurface,view.window != nil else { return }
        let rect=view.convertToBacking(view.bounds)
        guard MacMPVMetalHostView.pixelSize(width:rect.width,height:rect.height) != nil,
              let launch=nativeSession.take(for:attempt,surfaceReady:true) else { return }
        guard generation==launch.mediaID,activePlan.map(catalog.isCurrent) ?? true else {
            stopRelay(next:.terminal);loadingPlayback=false
            playbackIssue=CatalogError.changedScope.localizedDescription;return
        }
        surfaceWaitTask?.cancel();surfaceWaitTask=nil
        launchNativeEngine(url:launch.url,relay:launch.relay,view:view,mediaID:launch.mediaID,attempt:launch.attempt,
            audio:launch.audio,fallback:launch.fallback,deferredInitialPrimary:launch.deferredPrimary,backupProbeLease:launch.lease)
    }
    private func handleExternalAudioExhaustion(plan:MacDeclaredPlaybackPlan,mediaID:UUID,attempt:UUID,source:String,failedURLs:Set<URL>){
        guard generation==mediaID,nativeGeneration==attempt else{return}
        let movie=current,cid=currentCID
        let exact=MacRenditionKey(plan.variant)
        let cdnConfiguration=audioRecoveryCDNConfiguration ?? MacAudioRecoveryCDNConfiguration.current()
        audioRecoveryFailedURLs.formUnion(MacAudioRefreshFailureEvidence.eligibleFailures(failedURLs,declared:plan.audioCandidates))
        let eligible=MacAudioRefreshRecoveryBudget.allows(attempts:audioRecoveryRefreshAttempts,
            isLoading:audioRecoveryRefreshTask != nil,current:catalog.isCurrent(plan),
            automatic:cdnConfiguration.permits(.current()),networkUnavailable:NetworkPathSnapshot.shared.networkUnavailable == true,
            hasExactRepresentation:exact != nil && movie != nil && cid != nil && plan.manualManifest != nil)
        let decision=MacMPVRecoveryPolicy.recoveryDecision(
            message:DASHAudioRecovery.exhausted,reason:MacMPVRecoveryPolicy.externalAudioExhaustedReason(),
            failedVariantID:plan.variant.id,selectedVariantID:activePlan?.variant.id,hasFallbackVariant:false,
            playURLIsLoading:audioRecoveryRefreshTask != nil,recoveryAttemptCount:audioRecoveryRefreshAttempts,
            maxRecoveryReloadAttempts:1,isPlaybackInvalidatedForNavigation:false,hasPendingNavigationInterruption:false,
            canRequestBoundedPlayURLRefresh:eligible,coordinator:&recoveryCoordinator)
        guard decision.shouldHandleFailure else{return}
        let compatible:MacDeclaredPlaybackPlan? = {
            guard decision.action == .exhausted,audioRecoveryRefreshTask==nil,let movie,let cid,
                !plan.usesAudioCompatibilityFallback,MacAudioCompatibilityRecoveryBudget.allows(
                    freshAttempts:audioRecoveryRefreshAttempts,compatibilityAttempts:audioRecoveryCompatibilityAttempts,
                    current:catalog.isCurrent(plan),automatic:cdnConfiguration.permits(.current()),
                    networkUnavailable:NetworkPathSnapshot.shared.networkUnavailable == true,
                    runnable:plan.audioCandidates,attemptedFailures:audioRecoveryFailedURLs,knownFailed:plan.knownFailedAudioCandidates)
            else{return nil}
            return catalog.compatibilityAudioRecoveryPlan(movie:movie,cid:cid,original:plan,
                excludedAudioURLs:audioRecoveryFailedURLs,cdnConfiguration:cdnConfiguration)
        }()
        MacPlaybackDiagLogger.write(["event":"audioExhausted","bvid":movie?.bvid ?? "local",
            "nativeAttemptID":attempt.uuidString,"mediaGeneration":mediaID.uuidString,
            "videoHost":selectedRoute?.displayText ?? "unknown","audioSwitchCount":audioSwitchCount,
            "failureSource":source,"exactFailedCount":failedURLs.intersection(plan.audioCandidates).count,"declaredCandidateCount":plan.audioCandidates.count,
            "failedCandidateIndices":plan.audioCandidates.enumerated().compactMap{failedURLs.contains($0.element) ? $0.offset:nil},
            "chainExcludedExactCount":audioRecoveryFailedURLs.count,
            "decision":decision.action == .reloadPlayURL ? "refreshExactRendition":(compatible != nil ? "compatibleAudio":"terminal")])
        if let compatible,let url=pendingNativeURL.flatMap({compatible.videoCandidates.contains($0) ? $0:nil}) ?? compatible.videoCandidates.first,
            let movie,let cid,cdnConfiguration.permits(.current()),catalog.isCurrent(compatible) {
            audioRecoveryCompatibilityAttempts += 1
            let priorRate=speed,priorVolume=volume
            pendingNativeURL=nil;stopRelay();ready=false;loadingPlayback=true;playbackIssue=nil
            nativeStage="同规格音轨不可用，尝试兼容音轨"
            activePlan=compatible;pendingNativeURL=url;selectedRoute = .selected(url:url)
            audioRecoveryCDNConfiguration=cdnConfiguration;manualRestoreControls=(rate:priorRate,volume:priorVolume)
            MacPlaybackDiagLogger.write(["event":"audioCompatibilityCommitted","bvid":movie.bvid,"cid":cid,
                "mediaGeneration":mediaID.uuidString,"previousNativeAttemptID":attempt.uuidString,
                "fromAudioStreamID":plan.variant.audioStream?.id ?? -1,"toAudioStreamID":compatible.variant.audioStream?.id ?? -1,
                "toCodec":compatible.variant.audioStream?.codecs ?? "unknown","toBitrate":compatible.variant.audioStream?.bandwidth ?? 0,
                "reason":"freshExactExhausted","sameVideoRendition":MacRenditionKey(compatible.variant)==exact])
            startNativeIfReady()
            return
        }
        if decision.action == .reloadPlayURL, let movie,let cid,exact != nil,
           let loadID=playURLLoadCoordinator.begin(entryIntent:.recovery) {
            // Reserve the single budget synchronously, before any suspension.
            audioRecoveryRefreshAttempts += 1
            audioRecoveryCDNConfiguration=cdnConfiguration
            let excluded=audioRecoveryFailedURLs
            let priorRate=speed,priorVolume=volume
            pendingNativeURL=nil
            stopRelay();ready=false;loadingPlayback=true;playbackIssue=nil
            nativeStage="音频线路失败，刷新同画质播放地址"
            let refreshStart=CACurrentMediaTime()
            MacPlaybackDiagLogger.write(["event":"audioRefreshRequested","bvid":movie.bvid,"cid":cid,"attempt":audioRecoveryRefreshAttempts,
                "previousNativeAttemptID":attempt.uuidString,"mediaGeneration":mediaID.uuidString,"excludedExactCount":excluded.count])
            audioRecoveryRefreshTask=Task{@MainActor [weak self] in
                guard let self else{return}
                do{
                    guard self.generation==mediaID,self.playURLLoadCoordinator.owns(loadID,entryIntent:.recovery) else{return}
                    let next=try await self.catalog.freshAudioRecoveryPlan(movie:movie,cid:cid,original:plan,
                        excludedAudioURLs:excluded,cdnConfiguration:cdnConfiguration,entryIntent:.recovery)
                    try Task.checkCancellation()
                    guard self.generation==mediaID,self.playURLLoadCoordinator.owns(loadID,entryIntent:.recovery),
                          self.current?.bvid==movie.bvid,self.currentCID==cid,
                          self.catalog.isCurrent(next),cdnConfiguration.permits(.current()),self.activePlan?.variant.id==plan.variant.id,
                          let url=next.videoCandidates.first else{throw CatalogError.changedScope}
                    self.audioRecoveryRefreshTask=nil;self.audioRecoveryCDNConfiguration=cdnConfiguration
                    if next.usesAudioCompatibilityFallback {
                        self.audioRecoveryCompatibilityAttempts += 1
                        MacPlaybackDiagLogger.write(["event":"audioCompatibilityCommitted","bvid":movie.bvid,"cid":cid,
                            "mediaGeneration":mediaID.uuidString,"previousNativeAttemptID":attempt.uuidString,
                            "fromAudioStreamID":plan.variant.audioStream?.id ?? -1,"toAudioStreamID":next.variant.audioStream?.id ?? -1,
                            "toCodec":next.variant.audioStream?.codecs ?? "unknown","toBitrate":next.variant.audioStream?.bandwidth ?? 0,
                            "reason":"freshExactUnavailable","sameVideoRendition":MacRenditionKey(next.variant)==exact])
                    }
                    self.activePlan=next;self.pendingNativeURL=url;self.selectedRoute = .selected(url:url)
                    self.manualRestoreControls=(rate:priorRate,volume:priorVolume)
                    MacPlaybackDiagLogger.write(["event":"audioRefreshCommitted","bvid":movie.bvid,"cid":cid,"attempt":self.audioRecoveryRefreshAttempts,
                        "previousNativeAttemptID":attempt.uuidString,"mediaGeneration":mediaID.uuidString,
                        "elapsedMs":(CACurrentMediaTime()-refreshStart)*1000,"remainingAudioCandidateCount":next.audioCandidates.count,
                        "compatibilityPlan":next.usesAudioCompatibilityFallback])
                    self.startNativeIfReady()
                }catch{
                    guard !Task.isCancelled,self.generation==mediaID,self.playURLLoadCoordinator.owns(loadID,entryIntent:.recovery),
                          self.current?.bvid==movie.bvid,self.currentCID==cid else{return}
                    self.audioRecoveryRefreshTask=nil;self.nativeSession.reset(to:.terminal);self.invalidateStartupTap("audioRefreshFailed")
                    self.ready=false;self.loadingPlayback=false;self.nativeStage="独立音频不可用";self.playbackIssue=DASHAudioRecovery.exhausted
                    MacPlaybackDiagLogger.write(["event":"audioRefreshFailed","bvid":movie.bvid,"cid":cid,"attempt":self.audioRecoveryRefreshAttempts,
                        "previousNativeAttemptID":attempt.uuidString,"mediaGeneration":mediaID.uuidString,
                        "elapsedMs":(CACurrentMediaTime()-refreshStart)*1000,
                        "reason":(!cdnConfiguration.permits(.current()) || !self.catalog.isCurrent(plan)) ? "scopeChanged":"requestOrExactRenditionUnavailable"])
                }
            }
            return
        }
        invalidateStartupTap("audioExhausted");ready=false;loadingPlayback=false;nativeStage="独立音频不可用"
        playbackIssue=DASHAudioRecovery.exhausted;pendingNativeURL=nil;stopRelay(next:.terminal)
    }

    private func launchNativeEngine(url:URL,relay:MPVStableVideoRangeRelay?,view:MacMPVMetalHostView,mediaID:UUID,attempt:UUID,audio:URL?,fallback:[URL]?,deferredInitialPrimary:URL?,backupProbeLease:MPVAudioStartupPrecheck.BackupProbeLease?){
        guard validateAudioRecoveryCDN() else{backupProbeLease?.dispose();return}
        mpvSubmitClock=CACurrentMediaTime();audioReadyMilliseconds=nil;audioReadySinceSubmitMilliseconds=nil;fileLoadedMilliseconds=nil;view.metalLayer.clear();controlsPending=false
        startupStage("loadSubmittedMs")
        selectedAudioHost=(deferredInitialPrimary ?? audio)?.host
        selectedAudioSpecification=nil
        view.configureDynamicRange(isHDR: activePlan?.variant.dynamicRange.isHDR == true)
        view.synchronizeSurface()
        let drawableSize = view.window == nil ? nil : view.metalLayer.drawableSize
        native.start(url:url,audioURL:audio,fallbackAudio:fallback,deferredInitialPrimary:deferredInitialPrimary,backupProbeLease:backupProbeLease,declaredAudio:activePlan?.audioCandidates ?? [],
                    resumeTime:nativeResumeTime,paused:nativeResumePaused,restoreControls:manualRestoreControls,forceHardwareDecode:activePlan?.requiresHardwareDecode ?? true,relay:relay,layer:view.metalLayer,
                    drawableSize:drawableSize,generation:attempt,observeStartupVideo:startupTapAttempt != nil){[weak self] resultID,status in
            Task { @MainActor [weak self] in
                guard let self,self.generation==mediaID,self.nativeGeneration==resultID else{return}
                if let plan=self.activePlan,!self.catalog.isCurrent(plan){self.close();return}
                switch status {
                case .loaded:
                    self.startupStage("fileLoadedMs")
                    self.nativeStage="媒体已打开，等待播放"
                    if let submitted=self.mpvSubmitClock{self.fileLoadedMilliseconds=(CACurrentMediaTime()-submitted)*1000}
                case .restart:
                    self.startupStage("restartMarkerMs")
                    if let submitted=self.mpvSubmitClock{self.rawRestartMilliseconds=(CACurrentMediaTime()-submitted)*1000}
                case .advancing:
                    self.manualRestoreControls=nil
                    if !self.ready {self.recordHistory()}
                    self.ready=true;self.loadingPlayback=false;self.nativeStage="MPV"
                    if self.restartMilliseconds==nil,let submitted=self.mpvSubmitClock{
                        self.restartMilliseconds=(CACurrentMediaTime()-submitted)*1000
                        // A marker is separate from actual presentation. First callback after
                        // playback restart is conservative and is never attributed to an old generation.
                        view.metalLayer.arm(id:resultID){[weak self] observedID,presentedAt in
                            Task{@MainActor [weak self] in
                                guard let self,self.generation==mediaID,self.nativeGeneration==observedID,
                                      let opened=self.mediaOpenClock,presentedAt>=opened else{return}
                                self.drawableMilliseconds=(presentedAt-opened)*1000
                                if let trace=self.manualRenditionTrace, presentedAt>=trace.start {
                                    self.manualRenditionTrace=nil
                                    MacPlaybackDiagLogger.write(["event":"manualRenditionDrawable","id":trace.id.uuidString,
                                        "scope":"first observed CAMetal drawable after restart (not PTS-verified)","to":trace.to.testIdentifier,
                                        "tapToDrawableMs":(presentedAt-trace.start)*1000,"cid":self.currentCID ?? 0])
                                }
                            }
                        }
                    }
                case .qualifiedVideoAdvancing:
                    guard let intent=self.startupTapIntent,let measurementID=self.startupTapAttempt,
                        StartupTapMeasurementLedger.shared.active(intent,attempt:measurementID),
                        NSApp.isActive,let window=view.window,window.isVisible,window.occlusionState.contains(.visible),
                        !view.isHiddenOrHasHiddenAncestor,view.alphaValue>0.01,!self.playbackPaused,!self.editingSeek,self.gesturePreviewSeconds==nil else{return}
                    let armedAt=CACurrentMediaTime()
                    self.startupStage("videoAdvanceMs")
                    view.metalLayer.armQualified(id:resultID,at:armedAt){[weak self,weak view] observedID,presentedAt,observedAt in
                        Task{@MainActor [weak self,weak view] in
                            guard let self,let view,self.generation==mediaID,self.nativeGeneration==observedID,
                                self.startupTapAttempt==measurementID,self.nativeSurface===view,
                                NSApp.isActive,let window=view.window,window.isVisible,window.occlusionState.contains(.visible),
                                !view.isHiddenOrHasHiddenAncestor,view.alphaValue>0.01,
                                !self.playbackPaused,!self.editingSeek,self.gesturePreviewSeconds==nil else{return}
                            StartupTapMeasurementLedger.shared.complete(intent,attempt:measurementID,
                                presentedAt:presentedAt,armedAt:armedAt,observedAt:observedAt)
                            self.startupTapAttempt=nil
                        }
                    }
                case .ended:
                    self.invalidateStartupTap("endedBeforeQualifiedDrawable")
                    self.ready=false;self.loadingPlayback=false;self.nativeStage="播放结束";self.stopRelay(next:.terminal)
                case .audioTrying(let host):
                    self.selectedAudioHost=host;self.audioSwitchCount+=1;self.nativeStage="切换独立音频"
                case .audioReady(let host, let audioURL):
                    self.disposeActiveBackupProbeLease()
                    self.startupStage("audioReadyMs")
                    self.selectedAudioHost=host
                    if let audioURL,let plan=self.activePlan,plan.audioCandidates.contains(audioURL),let stream=plan.variant.audioStream {
                        self.selectedAudioSpecification=MacObservedAudioSpec(stream:stream,compatibility:plan.usesAudioCompatibilityFallback)
                    }
                    // Keep legacy media-open clock for existing diagnostics consumers.
                    // New attempt metric uses MainActor delivery time, like FILE_LOADED.
                    let deliveredAt=CACurrentMediaTime()
                    if let opened=self.mediaOpenClock{self.audioReadyMilliseconds=(deliveredAt-opened)*1000}
                    if let submitted=self.mpvSubmitClock{
                        let elapsed=(deliveredAt-submitted)*1000
                        self.audioReadySinceSubmitMilliseconds=elapsed
                        let isAudioCompatFallback=self.selectedAudioSpecification?.compatibility ?? false
                        var fields:[String:Any]=["event":"audioReady","bvid":self.current?.bvid ?? "local",
                            "nativeAttemptID":resultID.uuidString,"mediaGeneration":mediaID.uuidString,
                            "audioHost":MPVStableVideoRangeRelay.strictCDNHostLabel(for:host),
                            "audioCompatibilityFallback":isAudioCompatFallback,
                            "audioReadySinceSubmitMs":elapsed,"clockBasis":"mainActorDeliverySinceMPVSubmit",
                            "evidence":"decodedInputGate","audible":"unverified",
                            "refreshAttemptCount":self.audioRecoveryRefreshAttempts,
                            "manualRendition":self.manualRenditionTrace != nil]
                        if let spec=self.selectedAudioSpecification {
                            fields["audioStreamID"]=spec.streamID ?? -1
                            fields["audioCodec"]=spec.codec ?? "unknown"
                            fields["audioBitrate"]=spec.bitrate ?? 0
                        }
                        if let trace=self.manualRenditionTrace{fields["manualRenditionID"]=trace.id.uuidString}
                        if let loaded=self.fileLoadedMilliseconds,elapsed>=loaded{fields["fileLoadedToAudioReadyMs"]=elapsed-loaded}
                        MacPlaybackDiagLogger.write(fields)
                    }
                    if let plan=self.activePlan,plan.scope.isCurrent(),!plan.scope.isUnknown{MPVExternalAudioHostAvoidance.shared.clear(host:host,scope:plan.scope)}
                case .audioFailed(let host,let reason):
                    MacPlaybackDiagLogger.write(["event":"audioFailed","bvid":self.current?.bvid ?? "local","nativeAttemptID":resultID.uuidString,
                        "mediaGeneration":mediaID.uuidString,"audioHost":MPVStableVideoRangeRelay.strictCDNHostLabel(for:host),"reason":reason])
                    if let plan=self.activePlan,plan.scope.isCurrent(),!plan.scope.isUnknown{MPVExternalAudioHostAvoidance.shared.markAvoided(host:host,scope:plan.scope,reason:reason)}
                case .audioExhausted(let failedURLs):
                    guard let exhaustedPlan=self.activePlan else{return}
                    // Atomically consume the terminal attempt's immutable evidence;
                    // independent per-route MainActor callbacks may arrive out of order.
                    self.audioRecoveryFailedURLs.formUnion(MacAudioRefreshFailureEvidence.eligibleFailures(failedURLs,declared:exhaustedPlan.audioCandidates))
                    self.handleExternalAudioExhaustion(plan:exhaustedPlan,mediaID:mediaID,attempt:resultID,source:"native",
                        failedURLs:MacAudioRefreshFailureEvidence.eligibleFailures(failedURLs,declared:exhaustedPlan.audioCandidates))
                case .failed(let code,let reason):
                    let activeVariantID=self.activePlan?.variant.id ?? "local"
                    let decision=MacMPVRecoveryPolicy.recoveryDecision(
                        message:reason.playbackMessage,
                        reason:reason,
                        failedVariantID:activeVariantID,
                        selectedVariantID:activeVariantID,
                        hasFallbackVariant:false,
                        playURLIsLoading:false,
                        recoveryAttemptCount:self.recoveryAttemptCount,
                        maxRecoveryReloadAttempts:self.maxRecoveryReloadAttempts,
                        isPlaybackInvalidatedForNavigation:false,
                        hasPendingNavigationInterruption:false,
                        canRequestBoundedPlayURLRefresh:false,
                        coordinator:&self.recoveryCoordinator)
                    if let plan=self.activePlan,
                       let movie=self.current,
                       let cid=self.currentCID,
                       let failedURL=self.pendingNativeURL,
                       decision.shouldMarkFailedVariant,
                       self.catalog.isCurrent(plan)
                    {
                        let accountScope=(plan.accountMID.map(String.init) ?? "guest")+"|"+String(plan.credentialVersion)
                        let retryKey=SameRepresentationRouteRetryBudget.Key(
                            videoID:movie.bvid,cid:cid,accountScope:accountScope,networkGeneration:plan.scope.networkGeneration)
                        let allowsRetry=VideoDetailPlaybackRecoveryCoordinator.allowsSameRepresentationRouteRetry(
                            reason:reason,
                            hasAttemptedBefore:self.routeRetryBudget.hasSpent(for:retryKey),
                            usesAutomaticCDNSelection:true,
                            isVideoMode:true,
                            isOffline:false,
                            isLiveStream:false,
                            isMPVEngine:true,
                            hasPresentedPlayback:self.ready)
                        if allowsRetry{
                            let memoryKey=MPVChainFailedVideoURLMemory.Key.make(
                                bvid:movie.bvid,cid:cid,videoStream:plan.variant.videoStream,
                                accountScope:accountScope,networkGeneration:plan.scope.networkGeneration)
                            self.chainFailedVideoURLMemory.validate(against:memoryKey)
                            self.chainFailedVideoURLMemory.record([failedURL],for:memoryKey)
                            let excluded=self.confirmedUnplayableVideoURLs.union(self.chainFailedVideoURLMemory.urls(for:memoryKey))
                            let alternate=MacMPVRecoveryPolicy.selectSameRepresentationAlternate(
                                for:plan.variant,
                                usesAutomaticCDNSelection:true,
                                excludedURLs:excluded,
                                healthSummary:{host in PlaybackCDNRouteHealthStore.shared.summary(host:host,scope:plan.scope)})
                            if let alternateURL=alternate?.videoURL,BiliDeclaredMediaPolicy.acceptsRelay(alternateURL){
                                self.routeRetryBudget.markSpent(for:retryKey)
                                self.recoveryAttemptCount += 1
                                self.stopRelay()
                                self.pendingNativeURL=alternateURL
                                self.selectedRoute = .selected(url:alternateURL)
                                self.nativeStage="切换同画质线路"
                                MacPlaybackDiagLogger.write(["event":"sameRepRouteRetry","bvid":movie.bvid,"code":Int(code),"reason":reason.category.rawValue,"videoHost":self.selectedRoute?.displayText ?? "unknown"])
                                self.startNativeIfReady()
                                return
                            }
                        }
                    }
                    self.invalidateStartupTap("engineFailure")
                    MacPlaybackDiagLogger.write(["event":"mpvFailed","bvid":self.current?.bvid ?? "local","code":Int(code),"reason":reason.category.rawValue,"videoHost":self.selectedRoute?.displayText ?? "unknown"])
                    self.ready=false;self.loadingPlayback=false;self.playbackIssue="MPV 打开失败（代码 \(code)）";self.stopRelay(next:.terminal)
                }
            }
        }
    }

#endif
    let catalog = DesktopCatalog.shared
    private var startupHoverTask:Task<Void,Never>?
    private var startupHoverID:String?
    private var visiblePreloadTask:Task<Void,Never>?
    private var feedScrollSettleTask:Task<Void,Never>?
    private(set) var visibleFeedGeneration=UUID()
    private var visibleFeedMovies:[String:Movie]=[:]
    private var visibleFeedCandidates:[String:MacFeedPreloadCandidate]=[:]
    private var feedScrollState:MacFeedPreloadScrollState = .settled
    func prepareCardStartup(_ movie:Movie,intent:PlaybackEntryIntent){
        // During current-source startup the active playback owns resources.
        guard intent.isSpeculative,NSApp.isActive,!loadingPlayback, current?.bvid != movie.bvid else{return}
        startupHoverTask?.cancel();startupHoverTask=nil;startupHoverID=nil
        visiblePreloadTask?.cancel();visiblePreloadTask=nil
        if intent.isPressed{
            // A press is an admission edge, not persistent viewport state. A cancelled press cannot win later ranking.
            catalog.prewarmStartup(movie,intent:intent,
                activePlaybackBandwidthConstrained:loadingPlayback || playbackDiagnostics.pausedForCache,
                isFocusedOtherPlayback:current != nil && !playbackPaused)
            return
        }
        startupHoverID=movie.bvid
        if let existing=visibleFeedCandidates[movie.bvid]{
            visibleFeedCandidates[movie.bvid]=MacFeedPreloadCandidate(bvid:existing.bvid,visibleRatio:existing.visibleRatio,centerDistanceNormalized:existing.centerDistanceNormalized,signedCenterOffsetNormalized:existing.signedCenterOffsetNormalized,firstVisibleAt:existing.firstVisibleAt,isHovered:true,isPressed:false)
        }
        startupHoverTask=Task(priority:intent.priority){[weak self] in
            do{try await Task.sleep(nanoseconds:350_000_000)}catch{return}
            guard let self,!Task.isCancelled,NSApp.isActive,self.startupHoverID==movie.bvid,!self.loadingPlayback else{return}
            self.catalog.prewarmStartup(movie,intent:intent,
                activePlaybackBandwidthConstrained:self.loadingPlayback || self.playbackDiagnostics.pausedForCache,
                isFocusedOtherPlayback:self.current != nil && !self.playbackPaused)
        }
    }
    func endCardStartupHover(_ movie:Movie){
        if let existing=visibleFeedCandidates[movie.bvid]{
            visibleFeedCandidates[movie.bvid]=MacFeedPreloadCandidate(bvid:existing.bvid,visibleRatio:existing.visibleRatio,centerDistanceNormalized:existing.centerDistanceNormalized,signedCenterOffsetNormalized:existing.signedCenterOffsetNormalized,firstVisibleAt:existing.firstVisibleAt,isHovered:false,isPressed:false)
        }
        guard startupHoverID==movie.bvid else{return}
        startupHoverTask?.cancel();startupHoverTask=nil;startupHoverID=nil
        catalog.cancelPendingStartupWarmup(for:movie.bvid)
        scheduleVisibleTop1Preload()
    }
    private var lastFeedScrollOffsetSample:(offsetY:Double,time:CFTimeInterval)?
    func updateVisibleFeedCard(_ movie:Movie,frame:CGRect,viewportHeight:CGFloat,generation:UUID){
        guard generation==visibleFeedGeneration,current==nil,fileTitle==nil,viewportHeight > 1, frame.height > 1 else{return}
        let visibleTop=max(0,min(viewportHeight,frame.minY))
        let visibleBottom=max(0,min(viewportHeight,frame.maxY))
        let visibleHeight=max(0,visibleBottom-visibleTop)
        let ratio=Double(visibleHeight/frame.height)
        if ratio <= 0.01 {
            removeVisibleFeedCard(bvid:movie.bvid,generation:generation)
            return
        }
        let halfViewport=Double(viewportHeight)/2.0
        let signedOffset=max(-1.0,min(1.0,(Double(frame.midY)-halfViewport)/max(1.0,halfViewport)))
        updateVisibleFeedCard(movie,visibleRatio:ratio,centerDistanceNormalized:abs(signedOffset),signedCenterOffsetNormalized:signedOffset)
    }
    func updateVisibleFeedCard(_ movie:Movie,visibleRatio:Double,centerDistanceNormalized:Double,signedCenterOffsetNormalized:Double){
        guard section == .recommend || section == .popular || section == .dynamic else{return}
        guard !loadingPlayback, current?.bvid != movie.bvid else{return}
        let now=CACurrentMediaTime()
        let previous=visibleFeedCandidates[movie.bvid]
        let wasContinuouslyVisible=previous.map{$0.visibleRatio >= MacFeedPreloadRanker.minimumVisibleRatio} == true
        let firstVisibleAt=wasContinuouslyVisible && visibleRatio >= MacFeedPreloadRanker.minimumVisibleRatio ? (previous?.firstVisibleAt ?? now):now
        visibleFeedMovies[movie.bvid]=movie
        visibleFeedCandidates[movie.bvid]=MacFeedPreloadCandidate(
            bvid:movie.bvid,
            visibleRatio:visibleRatio,
            centerDistanceNormalized:centerDistanceNormalized,
            signedCenterOffsetNormalized:signedCenterOffsetNormalized,
            firstVisibleAt:firstVisibleAt,
            isHovered:startupHoverID == movie.bvid,
            isPressed:false)
        scheduleVisibleTop1Preload()
    }
    func removeVisibleFeedCard(bvid:String,generation:UUID){
        guard generation==visibleFeedGeneration else{return}
        visibleFeedCandidates.removeValue(forKey:bvid)
        visibleFeedMovies.removeValue(forKey:bvid)
        catalog.cancelPendingStartupWarmup(for:bvid)
        scheduleVisibleTop1Preload()
    }
    func noteFeedScrollOffset(_ offsetY:Double,generation:UUID){
        guard generation==visibleFeedGeneration,current==nil,fileTitle==nil else{return}
        let now=CACurrentMediaTime()
        if let prev=lastFeedScrollOffsetSample {
            let dt=now - prev.time
            if dt >= 0.012 {
                let velocity=(offsetY - prev.offsetY) / dt
                lastFeedScrollOffsetSample=(offsetY,now)
                noteFeedScrollVelocity(velocity)
            }
        } else {
            lastFeedScrollOffsetSample=(offsetY,now)
        }
    }
    func noteFeedScrollVelocity(_ velocityPointsPerSecond:Double){
        feedScrollState=MacFeedPreloadScrollState(velocityPointsPerSecond:velocityPointsPerSecond,lastChangedAt:CACurrentMediaTime())
        feedScrollSettleTask?.cancel()
        let owner=visibleFeedGeneration
        // The last geometry event can still carry high velocity. Explicitly revisit after silence.
        feedScrollSettleTask=Task(priority:.utility){[weak self] in
            do{try await Task.sleep(nanoseconds:250_000_000)}catch{return}
            guard let self,!Task.isCancelled,self.visibleFeedGeneration==owner else{return}
            self.feedScrollState = .settled
            self.feedScrollSettleTask=nil
            self.scheduleVisibleTop1Preload()
        }
        if abs(velocityPointsPerSecond) > MacFeedPreloadRanker.maximumScrollVelocityPointsPerSecond {
            visiblePreloadTask?.cancel();visiblePreloadTask=nil
            catalog.cancelPendingStartupWarmup(preservingPressed:true)
        } else {
            scheduleVisibleTop1Preload()
        }
    }
    private func scheduleVisibleTop1Preload(){
        guard NSApp.isActive, current==nil, fileTitle==nil, !loadingPlayback, !visibleFeedCandidates.isEmpty else{
            visiblePreloadTask?.cancel();visiblePreloadTask=nil
            return
        }
        let env=PlaybackEnvironment.current
        let tier:StartupMediaPrefetchBudgetPolicy.NetworkTier = switch env.networkClass {
        case .wifi: .wifi
        case .cellular: .cellular
        case .constrained: .constrained
        case .unknown: .unknown
        }
        let activeBandwidthConstrained=loadingPlayback || playbackDiagnostics.pausedForCache
        let focusedOtherPlayback=current != nil && !playbackPaused
        let budget=StartupMediaPrefetchBudgetPolicy.evaluate(
            network:tier,
            isLowPowerModeEnabled:env.isLowPowerModeEnabled,
            isThermallyElevated:env.isThermallyElevated,
            isLowDataModeEnabled:env.isLowDataModeEnabled,
            isActivePlaybackBandwidthConstrained:activeBandwidthConstrained,
            isFocusedOtherPlayback:focusedOtherPlayback,
            pressureUntil:catalog.activeStartupPressureUntil)
        guard budget.allowsMetadata else{
            visiblePreloadTask?.cancel();visiblePreloadTask=nil
            return
        }
        let dwellNs=UInt64((budget.minimumVisibleDwellSeconds * 1_000_000_000).rounded(.up))
        let owner=visibleFeedGeneration
        visiblePreloadTask?.cancel()
        visiblePreloadTask=Task(priority:.utility){[weak self] in
            if dwellNs > 0 { do{try await Task.sleep(nanoseconds:dwellNs)}catch{return} }
            guard let self,!Task.isCancelled,NSApp.isActive,self.visibleFeedGeneration==owner,
                self.current==nil,self.fileTitle==nil,!self.loadingPlayback else{return}
            let now=CACurrentMediaTime()
            let settledScroll=(now - self.feedScrollState.lastChangedAt) > 0.25 ? MacFeedPreloadScrollState.settled : self.feedScrollState
            guard let selection=MacFeedPreloadRanker.selectTop1(
                candidates:Array(self.visibleFeedCandidates.values),
                scrollState:settledScroll,
                minimumDwellSeconds:budget.minimumVisibleDwellSeconds,
                now:now),
                let movie=self.visibleFeedMovies[selection.bvid],
                self.current?.bvid != movie.bvid else{return}
            self.catalog.prewarmStartup(
                movie,
                intent:selection.intent,
                activePlaybackBandwidthConstrained:self.loadingPlayback || self.playbackDiagnostics.pausedForCache,
                isFocusedOtherPlayback:self.current != nil && !self.playbackPaused)
        }
    }
    private func retireViewportStartup(){
        visibleFeedGeneration=UUID()
        startupHoverTask?.cancel();startupHoverTask=nil;startupHoverID=nil
        visiblePreloadTask?.cancel();visiblePreloadTask=nil
        feedScrollSettleTask?.cancel();feedScrollSettleTask=nil
        visibleFeedCandidates.removeAll();visibleFeedMovies.removeAll()
        lastFeedScrollOffsetSample=nil;feedScrollState = .settled
    }
    private func clearCardStartup(){
        retireViewportStartup()
        catalog.cancelPendingStartupWarmup()
    }

    private var activePlan:MacDeclaredPlaybackPlan?
    private var listGeneration=UUID()
    private var closeCompletion:Task<Void,Never>?
    private var loadTask: Task<Void,Never>?
    // The same logical PlayURL owner used by the mobile detail loader. Native
    // generation/session ownership still fences renderer and window callbacks.
    private var playURLLoadCoordinator = PlayURLLoadCoordinator()
    private var requestedPlaybackCID: Int?
    private var observation: NSKeyValueObservation?
    private(set) var generation = UUID() { didSet { seekUndo.reset() } }
    var seekUndoScope: PlayerSeekUndoScope? {
        guard ready, current != nil, duration > 0 else { return nil }
        return .desktop(attempt: playbackInputActivationID, network: NetworkPathSnapshot.shared.networkGeneration)
    }
    private let localHistory = MacLocalHistory(catalog: DesktopCatalog.shared)
    private var historyWriteScope: BiliRequestAccountScope?
    private var accountScopes:[BiliAccountPurpose:BiliAccountCredentialSnapshot]=[:]
    init(){
        accountScopes=Dictionary(uniqueKeysWithValues:BiliAccountPurpose.allCases.map{($0,catalog.snapshot($0))})
        reloadHistory()
        #if DEBUG
        if MacDynamicRailFixture.enabled { section = .dynamic }
        #endif
    }
    func reloadHistory(){history=localHistory.entries}
    private func filteredDynamicPage(_ feed: DynamicFeedData) -> [DynamicFeedItem] {
        DynamicFeedSharedPolicy.filtered((feed.items ?? []).filter(DynamicFeedSharedPolicy.isDisplayable),
            blocksAds: UserDefaults.standard.object(forKey: CiliDynamicFilterStorage.ads) as? Bool ?? true,
            blocksGoods: UserDefaults.standard.object(forKey: CiliDynamicFilterStorage.goods) as? Bool ?? true,
            blocksCharging: UserDefaults.standard.bool(forKey: CiliDynamicFilterStorage.charging),
            blockedKeywords: CiliKeywordPreferencePolicy.dynamicKeywords())
    }
    func refresh(append:Bool=false) async {
        let section=self.section
        if append && (loading || !canLoadMore){return}
        if section == .dynamic && append && dynamicVisibleWindow.hasBacklog {
            _ = dynamicVisibleWindow.revealNext()
            dynamicItems = dynamicVisibleWindow.visible
            canLoadMore = dynamicVisibleWindow.hasBacklog || dynamicServerHasMore
            return
        }
        if !append{
            clearCardStartup()
            listGeneration=UUID();page=1;dynamicOffset=nil;canLoadMore=false
            if section == .dynamic {
                dynamicAllItems=[];dynamicVisibleWindow.reset();dynamicVisitedCursors=[];dynamicServerHasMore=false;dynamicItems=[]
            }
        }
        let purpose:BiliAccountPurpose=section == .dynamic ? .dynamicFeed:.main
        let id=listGeneration,auth=catalog.snapshot(purpose),hostMID=dynamicHostMID;loading=true;listIssue=nil
        let query=submittedSearch
        defer{if listGeneration==id{loading=false}}
        do{
            if section == .profile{_ = try await catalog.profile();return}
            if section == .history{reloadHistory();return}
            if section == .search && query.isEmpty {listing=[];return}
            let result:[Movie];var nextOffset:String?;var more=true
            var rawRecommendation:[VideoItem]?
            var restoredRecommendation=false
            let snapshotContext = section == .recommend ? catalog.recommendationSnapshotContext(expectedAuth:auth) : nil
            switch section{
            case .recommend:
                async let fetched=catalog.recommendedVideos(index:recommendIndex,expectedAuth:auth)
                if let context=snapshotContext,!append,listing.isEmpty,
                    let restored=await HomeFeedSnapshotStorage.shared.loadForColdStart(context:context){
                    try Task.checkCancellation()
                    guard listGeneration==id,self.section==section,catalog.snapshot(purpose)==auth,
                        catalog.recommendationSnapshotContext()==context else{return}
                    let restoredVideos=restored.restore.videos.filter{DesktopCatalog.watchPage(Movie($0)) != nil}
                    listing=restoredVideos.map(Movie.init)
                    recommendSnapshotVideos=restoredVideos
                    restoredRecommendation = !listing.isEmpty
                    if restored.isFromNextLaunchStandby,restoredRecommendation{
                        HomeFeedSnapshotStorage.shared.save(videos:restoredVideos,context:context,lastSeenMarkerIndex:nil)
                        HomeFeedSnapshotStorage.shared.clearNextLaunchStandby(context:context)
                    }
                }
                let videos=try await fetched
                rawRecommendation=videos;result=videos.map(Movie.init)
            case .popular: result=try await catalog.popular(page:page)
            case .search: result=try await catalog.search(query,page:page)
            case .dynamic:
                #if DEBUG
                if MacDynamicRailFixture.enabled {
                    let feed = MacDynamicRailFixture.feedData(hostMID)
                    let eligible = filteredDynamicPage(feed)
                    dynamicAllItems = eligible
                    dynamicVisibleWindow.reset()
                    dynamicVisibleWindow.appendFetched(eligible)
                    _ = dynamicVisibleWindow.revealNext()
                    dynamicItems = dynamicVisibleWindow.visible
                    dynamicServerHasMore = false
                    canLoadMore = dynamicVisibleWindow.hasBacklog
                    return
                }
                #endif
                // Advance past a page containing only filtered or duplicate posts exactly as on iPad.
                // Commit entries and cursor together, after the last validated response.
                let previous = append ? dynamicAllItems : []
                let previousIDs = Set(previous.map(\.id))
                var cursor = dynamicOffset, visited = dynamicVisitedCursors, more = false
                var accumulated = previous
                for _ in 0..<DynamicFeedSharedPolicy.maximumFilteredEmptyPageRequests {
                    let feed = try await catalog.dynamicFeed(hostMID: hostMID, offset: cursor, expectedAuth: auth)
                    try Task.checkCancellation()
                    guard listGeneration == id, self.section == section, catalog.snapshot(purpose) == auth,
                          dynamicHostMID == hostMID else { return }
                    let filtered = filteredDynamicPage(feed)
                    accumulated = DynamicFeedSharedPolicy.uniqueAppendItems(filtered, to: accumulated)
                    let next = DynamicFeedSharedPolicy.advanceCursor(feed, visited: &visited)
                    cursor = next.cursor.isEmpty ? nil : next.cursor
                    more = next.hasMore
                    if accumulated.count > previous.count || !more { break }
                }
                let newlyAdded = accumulated.filter { !previousIDs.contains($0.id) }
                dynamicAllItems = accumulated
                if !append { dynamicVisibleWindow.reset() }
                dynamicVisibleWindow.appendFetched(newlyAdded)
                _ = dynamicVisibleWindow.revealNext()
                dynamicItems = dynamicVisibleWindow.visible
                dynamicVisitedCursors = visited
                dynamicOffset = cursor
                dynamicServerHasMore = more
                canLoadMore = dynamicVisibleWindow.hasBacklog || more
                return
            default:return
            }
            try Task.checkCancellation()
            guard listGeneration==id,self.section==section,catalog.snapshot(purpose)==auth,submittedSearch==query,section != .dynamic || dynamicHostMID==hostMID else{return}
            if let context=snapshotContext,let raw=rawRecommendation {
                guard catalog.recommendationSnapshotContext()==context else{return}
                if restoredRecommendation {
                    // Same shared standby semantics as the iOS cold-start path: do not
                    // replace a restored, readable first screen with a late network result.
                    if !raw.isEmpty {HomeFeedSnapshotStorage.shared.saveNextLaunchStandby(videos:raw,context:context)}
                    recommendIndex+=1
                    canLoadMore = !raw.isEmpty
                    return
                }
                if append{
                    var present=Set(recommendSnapshotVideos.map(\.bvid))
                    recommendSnapshotVideos=Array((recommendSnapshotVideos+raw.filter{present.insert($0.bvid).inserted}).prefix(HomeFeedSnapshotCache.maximumStoredVideos))
                }else{
                    recommendSnapshotVideos=Array(raw.prefix(HomeFeedSnapshotCache.maximumStoredVideos))
                    HomeFeedSnapshotStorage.shared.clearNextLaunchStandby(context:context)
                }
                if !recommendSnapshotVideos.isEmpty{
                    HomeFeedSnapshotStorage.shared.save(videos:recommendSnapshotVideos,context:context,lastSeenMarkerIndex:nil)
                }
            }
            var seen=Set(append ? listing.map(\.id):[])
            let unique=result.filter{seen.insert($0.id).inserted}
            listing=(append ? listing:[])+unique;page+=1;dynamicOffset=nextOffset
            if section == .recommend{recommendIndex+=1}
            canLoadMore=more && (!unique.isEmpty || section == .dynamic)
        }catch{
            if !Task.isCancelled,listGeneration==id,self.section==section,catalog.snapshot(purpose)==auth{listIssue=error.localizedDescription}
        }
    }
    private func cancelSearchResolution() {
        searchResolveTask?.cancel(); searchResolveTask = nil; searchResolveID = UUID()
        searchResolveIssue = nil
    }

    func submitSearch(){
        let q=searchText.trimmingCharacters(in:.whitespacesAndNewlines);guard !q.isEmpty else{return}
        cancelSearchResolution()
        let submission = BiliSearchSubmission.classify(q)
        if submission == .keyword {
            let changed=section != .search;submittedSearch=q
            if changed{browse(.search)}else{close();Task{await refresh()}}
            return
        }
        resolvePlaybackSubmission(submission)
    }
    func openPlaybackURL(_ url:URL)->Bool{
        guard let submission=BiliSearchSubmission.classifyURL(url) else{return false}
        cancelSearchResolution()
        resolvePlaybackSubmission(submission)
        return true
    }
    private func resolvePlaybackSubmission(_ submission:BiliSearchSubmission){
        let requestID = searchResolveID, auth = catalog.snapshot()
        searchResolveTask = Task { [weak self, catalog] in
            do {
                let target: BiliSearchSubmission
                if case .short(let url) = submission { target = try await BiliSearchSubmission.resolveShort(url) }
                else { target = submission }
                switch target {
                case .invalidPart:
                    guard let self,!Task.isCancelled,self.searchResolveID==requestID,self.catalog.snapshot()==auth else{return}
                    self.searchResolveTask=nil;self.searchResolveIssue="链接指定的分P或 CID 无效。"
                    return
                case .pgcEpisode(let ep):
                    let (movie,cid)=try await catalog.resolveSearchPGC(route:PgcSeasonRoute(episodeID:ep,seasonID:nil,title:"番剧",cover:nil),expectedAuth:auth)
                    try Task.checkCancellation()
                    guard let self,self.searchResolveID==requestID,self.catalog.snapshot()==auth else{return}
                    self.searchResolveTask=nil
                    self.open(movie,preferredCID:cid,userTap:true)
                    return
                case .pgcSeason(let seasonID):
                    let (movie,cid)=try await catalog.resolveSearchPGC(route:PgcSeasonRoute(seasonID:seasonID,title:"番剧",cover:nil),expectedAuth:auth)
                    try Task.checkCancellation()
                    guard let self,self.searchResolveID==requestID,self.catalog.snapshot()==auth else{return}
                    self.searchResolveTask=nil
                    self.open(movie,preferredCID:cid,userTap:true)
                    return
                case .pgcMedia:
                    guard let self,!Task.isCancelled,self.searchResolveID==requestID,self.catalog.snapshot()==auth else{return}
                    self.searchResolveTask=nil
                    self.searchResolveIssue="此链接仅包含番剧媒体编号，请复制该番剧的播放页或具体分集链接。"
                    return
                default:break
                }
                guard case .video(let bvid, let aid, let page, let cid) = target else { throw CatalogError.rejected }
                let (movie, selectedCID) = try await catalog.resolveSearchVideo(bvid: bvid, aid: aid,
                    page: page, cid: cid, expectedAuth: auth)
                try Task.checkCancellation()
                guard let self, self.searchResolveID == requestID, self.catalog.snapshot() == auth else { return }
                self.searchResolveTask = nil
                self.open(movie, preferredCID: selectedCID, userTap: true)
            } catch {
                guard let self, !Task.isCancelled, self.searchResolveID == requestID,
                      self.catalog.snapshot() == auth else { return }
                self.searchResolveTask = nil
                self.searchResolveIssue = "无法打开此视频链接：" + error.localizedDescription
            }
        }
    }
    // Independent content lanes. Their lifetimes follow current media/account, not
    // the fullscreen shelf; tab toggles neither cancel nor duplicate valid requests.
    func setPanel(_ selected:ShelfPanel?){
        let refresh=shelfPanel==selected
        shelfPanel=selected
        if selected == .comments{loadComments(force:refresh)}
        if selected == .related{loadRelated(force:refresh)}
    }
    func ensureDetailContentLoaded(){
        loadComments()
        loadRelated()
    }
    var detailAID: Int? {
        currentDetail?.aid.flatMap { $0 > 0 ? $0 : nil } ?? current?.aid.flatMap { $0 > 0 ? $0 : nil }
    }
    var detailInteractionContext: MacDetailInteractionContext? {
        guard let current, let aid = detailAID else { return nil }
        return MacDetailInteractionContext(aid: aid, bvid: current.bvid, auth: catalog.snapshot(.interaction))
    }
    func loadComments(force:Bool=false){
        requestComments(append:false,force:force)
    }
    func hydratePreview(_ row: MacCommentPreview, threshold: Int) {
        guard let context = detailInteractionContext,
              CommentInlineReplyExpandPolicy.needsPreviewHydration(embeddedReplyCount: row.replies.count,
                visibleReplyCount: row.rcount ?? row.replies.count, threshold: threshold) else { return }
        let playbackGeneration = generation, sort = selectedCommentSort
        previewHydrator.enqueue(rootID: row.id) { [weak self] in
            guard let self, !Task.isCancelled, self.detailAID == context.aid,
                  self.catalog.snapshot(.interaction) == context.auth else { return }
            guard let page = try? await self.catalog.commentReplies(aid: context.aid, rootID: row.id,
                page: 1, expectedAuth: context.auth), !Task.isCancelled,
                self.generation == playbackGeneration, self.selectedCommentSort == sort, self.commentSubject == context.aid,
                self.detailAID == context.aid, self.catalog.snapshot(.interaction) == context.auth,
                let index = self.comments.firstIndex(where: { $0.id == row.id }) else { return }
            var seen = Set<Int>()
            let children = (page.replies ?? []).filter { $0.id != row.id && seen.insert($0.id).inserted }
            if children.count > self.comments[index].replies.count {
                self.comments[index].replies = Array(children.prefix(CommentInlineReplyExpandPolicy.maximumEmbeddedPreviewCount))
            }
        }
    }
    func loadMoreComments(){
        guard canLoadMoreComments,commentTask==nil else{return}
        requestComments(append:true,force:false)
    }
    private func requestComments(append:Bool,force:Bool){
        guard current != nil else { return }
        guard let aid = detailAID else {
            // The feed may omit AID. Detail hydration calls ensureDetailContentLoaded;
            // CID is never substituted for the comment subject.
            commentsLoading=loadingPlayback
            if !loadingPlayback{commentsIssue=CatalogError.rejected.localizedDescription}
            return
        }
        let sort = selectedCommentSort
        let changedSubject = commentSubject != aid || loadedCommentSort != sort
        if append && changedSubject{return}
        if !force && !changedSubject{
            if commentTask != nil || (!append && commentsFetched){return}
        }
        let cursor=append ? commentCursor:nil
        if append && cursor==nil{return}
        commentTask?.cancel();commentRequestID=UUID()
        let request=commentRequestID,id=generation,auth=catalog.snapshot(BiliRequestAccountUse.commentWeb.purpose)
        if !append {
            previewHydrator.reset()
            if changedSubject { comments = []; commentInputDisabled = false; commentsClosed = false }
            commentCursor = nil; canLoadMoreComments = false; commentsFetched = false
        }
        commentSubject = aid; loadedCommentSort = sort; commentsIssue = nil; commentsLoading = true
        commentTask=Task(priority:.utility){[weak self] in
            do{
                guard let self else{return}
                let result=try await self.catalog.commentsPage(aid: aid, sort: sort, cursor: cursor ?? "", expectedAuth: auth)
                try Task.checkCancellation()
                guard self.generation==id,self.commentRequestID==request,self.catalog.snapshot(BiliRequestAccountUse.commentWeb.purpose)==auth else{return}
                let existing=append ? self.comments:[]
                var seen=Set(existing.map(\.id))
                let added=result.items.filter{seen.insert($0.id).inserted}
                self.comments = existing + added
                if !append { self.commentInputDisabled = result.inputDisabled; self.commentsClosed = false }
                let next = result.nextOffset
                self.commentCursor=(!added.isEmpty && next != cursor) ? next:nil
                self.canLoadMoreComments=self.commentCursor != nil
                self.commentsFetched=true;self.commentsLoading=false;self.commentTask=nil
            }catch{
                guard let self,!Task.isCancelled,self.generation==id,self.commentRequestID==request,self.catalog.snapshot(BiliRequestAccountUse.commentWeb.purpose)==auth else{return}
                if case BiliAPIError.api(code: 12002, message: let message) = error {
                    self.comments = []; self.canLoadMoreComments = false; self.commentCursor = nil
                    self.commentsClosed = true; self.commentInputDisabled = true; self.commentsFetched = true
                    self.commentsIssue = message?.trimmedNil ?? "UP 主已关闭评论区"
                } else {
                    self.commentsIssue = MacDetailInteractionContext.message(for: error)
                }
                self.commentsLoading = false; self.commentTask = nil
            }
        }
    }
    func loadRelated(force:Bool=false){
        guard let movie=current else{return}
        if !force && (relatedTask != nil || relatedFetched){return}
        relatedTask?.cancel();relatedRequestID=UUID()
        let request=relatedRequestID,id=generation,auth=catalog.snapshot(.main)
        relatedIssue=nil;relatedLoading=true
        if force { relatedRawVideos=[];relatedPagination.reset();related=[];canLoadMoreRelated=false;relatedFetched=false }
        relatedTask=Task(priority:.utility){[weak self] in
            do{
                guard let self else{return}
                let result=try await self.catalog.relatedVideos(movie,forceRefresh:force,expectedAuth:auth)
                try Task.checkCancellation()
                guard self.generation==id,self.relatedRequestID==request,self.catalog.snapshot(.main)==auth else{return}
                self.relatedRawVideos=result
                self.applyRelatedFilter()
                self.relatedFetched=true;self.relatedLoading=false;self.relatedTask=nil
            }catch{
                guard let self,!Task.isCancelled,self.generation==id,self.relatedRequestID==request,self.catalog.snapshot(.main)==auth else{return}
                self.relatedIssue=error.localizedDescription;self.relatedLoading=false;self.relatedTask=nil
            }
        }
    }
    func loadMoreRelated(){
        guard canLoadMoreRelated else{return}
        _ = relatedPagination.loadNextBatch()
        related = relatedPagination.displayed.map(Movie.init)
        canLoadMoreRelated = relatedPagination.hasMore
    }
    func applyRelatedFilter(_ predicate: ((VideoItem) -> Bool)? = nil){
        guard let movie=current else{return}
        let source = predicate.map { relatedRawVideos.filter($0) } ?? relatedRawVideos
        relatedPagination.reset()
        relatedPagination.applyInitialPool(source, currentBVID: BiliVideoID.canonicalPlayableID(movie.bvid))
        related = relatedPagination.displayed.map(Movie.init)
        canLoadMoreRelated = relatedPagination.hasMore
    }
    private func resetComments(){
        selectedCommentSort = CommentSort.readDefault()
        previewHydrator.reset()
        commentTask?.cancel();commentTask=nil;commentRequestID=UUID()
        comments=[];commentsIssue=nil;commentsLoading=false
        commentSubject = nil; loadedCommentSort = nil; commentCursor = nil; canLoadMoreComments = false
        commentsFetched = false; commentInputDisabled = false; commentsClosed = false
    }
    private func resetRelated(){
        relatedTask?.cancel();relatedTask=nil;relatedRequestID=UUID()
        relatedRawVideos=[];relatedPagination.reset()
        related=[];relatedIssue=nil;relatedLoading=false
        canLoadMoreRelated=false;relatedFetched=false
    }
    private func resetDetailContent(){
        resetComments()
        resetRelated()
    }
    func accountDidChange()->Bool{
        cancelSearchResolution()
        let current=Dictionary(uniqueKeysWithValues:BiliAccountPurpose.allCases.map{($0,catalog.snapshot($0))})
        let previous=accountScopes
        accountScopes=current
        let playbackChanged=previous[.playback] != current[.playback]
        let mainChanged=previous[.main] != current[.main]
        let interactionChanged=previous[.interaction] != current[.interaction]
        if interactionChanged { detailInteractionEpoch &+= 1 }
        let activeBrowsePurpose:BiliAccountPurpose?=switch section{
        case .dynamic:.dynamicFeed
        case .history:nil
        case .recommend,.popular,.search,.profile:.main
        }
        let browseChanged=activeBrowsePurpose.map{previous[$0] != current[$0]} ?? false
        if mainChanged{recommendIndex=0;recommendSnapshotVideos=[]}
        if previous[.dynamicFeed] != current[.dynamicFeed]{
            followingDirectory.reset();dynamicHostMID=nil;browseAccountEpoch &+= 1
            dynamicAllItems=[];dynamicVisibleWindow.reset();dynamicVisitedCursors=[];dynamicServerHasMore=false;dynamicItems=[]
        }
        if previous[.historyRead] != current[.historyRead]{reloadHistory()}
        if playbackChanged{clearCardStartup();close()}
        else if mainChanged || interactionChanged{
            if interactionChanged{resetComments()}
            if mainChanged{resetRelated()}
            if self.current != nil{
                if interactionChanged{loadComments()}
                if mainChanged{loadRelated()}
            }
        }
        if browseChanged{
            clearCardStartup()
            listGeneration=UUID();listing=[];listIssue=nil;loading=false;canLoadMore=false
            return true
        }
        return false
    }
    func close() {
        cancelSearchResolution()
        closePlayback(preservingStartupWarmFor: nil)
    }
    private func closePlayback(preservingStartupWarmFor bvid: String?, preservingPlayerFullscreen: Bool = false) {
        invalidateStartupTap("closed")
        playURLLoadCoordinator.invalidate();requestedPlaybackCID=nil
        retireViewportStartup()
        if let bvid {
            catalog.cancelStartupWarmup(preserving: bvid)
        } else {
            catalog.cancelStartupWarmup()
        }
        if !preservingPlayerFullscreen { exitPlayerFullscreen() }
#if canImport(Libmpv)
        audioRecoveryRefreshTask?.cancel();audioRecoveryRefreshTask=nil;audioRecoveryFailedURLs.removeAll();audioRecoveryRefreshAttempts=0;audioRecoveryCompatibilityAttempts=0;audioRecoveryCDNConfiguration=nil
        manualSwitchTask?.cancel();manualSwitchTask=nil;manualRenditionTrace=nil;manualSwitchPending=false;manualRestoreControls=nil;manualVariantIssue=nil
        let closingID=generation
        let closingHistoryScope=historyWriteScope
#endif
        historyWriteScope=nil
        resetDetailContent();shelfPanel=nil;position=0;duration=0;playbackPaused=false;controlsPending=false;editingSeek=false;sliderValue=0;gesturePreviewSeconds=nil
        speedBoostPhase = .idle; speedBoostRate = PlayerSpeedBoostPolicy.defaultBoostRate; isSpeedBoostLockHighlighted = false
#if canImport(Libmpv)
        stopRelay();nativeSurface?.metalLayer.clear()
#endif
        generation=UUID();loadTask?.cancel();observation=nil;player.pause();player.replaceCurrentItem(with:nil)
#if canImport(Libmpv)
        if let plan=activePlan,catalog.isCurrent(plan),let movie=current,let cid=currentCID,
           let scope=closingHistoryScope,scope==localHistory.writeScope{
            // Start the snapshot immediately on runtime queue. The result is tagged with the
            // prior media UUID and will be committed only while that exact scoped entry exists.
            let (result,continuation)=AsyncStream<(Double?,Double?)>.makeStream()
            native.snapshotAndStop {pos,duration in
                continuation.yield((pos,duration));continuation.finish()
            }
            closeCompletion=Task{@MainActor [weak self, catalog, localHistory] in
                for await (pos,duration) in result {
                    guard let pos,let duration,catalog.isCurrent(plan) else{return}
                    if localHistory.saveProgress(bvid:movie.bvid,cid:cid,playbackID:closingID,
                                                 elapsed:pos,duration:duration,scope:scope){self?.reloadHistory()}
                }
            }
        }else{native.stop()}
        pendingNativeURL=nil;nativeResumeTime=0;nativeResumePaused=false;confirmedUnplayableVideoURLs.removeAll();nativeStage="";relayStage=""
#endif
        activePlan=nil;apiMilliseconds=nil;fileLoadedMilliseconds=nil;restartMilliseconds=nil;rawRestartMilliseconds=nil;drawableMilliseconds=nil;audioReadyMilliseconds=nil;audioReadySinceSubmitMilliseconds=nil;audioPrecheckMilliseconds=nil;audioSwitchCount=0;selectedAudioHost=nil;selectedAudioSpecification=nil;playbackDiagnostics = .init();lastDiagLogClock=0;mediaOpenClock=nil;mpvSubmitClock=nil;selectedRoute = nil; currentDetail=nil;currentCID=nil;current = nil; fileTitle = nil; playbackIssue = nil; loadingPlayback = false; ready = false
    }
    func browse(_ s:Section) { cancelSearchResolution();clearCardStartup();if s==section{if current != nil || fileTitle != nil{close()};return};close();listGeneration=UUID();listing=[];dynamicAllItems=[];dynamicVisibleWindow.reset();dynamicVisitedCursors=[];dynamicServerHasMore=false;dynamicItems=[];listIssue=nil;loading=false;recommendSnapshotVideos=[];section=s;if s == .history{reloadHistory()} }
    func retryPlayback() {
        guard let movie=current else { return }
        // Even a request that failed before currentCID was published still
        // owns the explicitly selected part, not the feed's default CID.
        open(movie,preferredCID:currentCID ?? requestedPlaybackCID,entryIntent:.recovery)
    }
    func open(_ movie: Movie, preferredCID: Int? = nil, resume: Bool = false, userTap: Bool = false,
              accountResume: Double? = nil, preservingPlayerFullscreen: Bool = false,
              entryIntent requestedEntry: PlaybackLoadEntryIntent? = nil) {
        let entryIntent=requestedEntry ?? ((resume || accountResume != nil) ? .historyContinuation
            : preferredCID != nil ? .manualPage : .newOpen)
        let readsHistory=entryIntent == .historyContinuation && (resume || accountResume != nil)
        let nextRate = entryIntent == .recovery ? speed : CiliPlaybackPreferenceStorage.readDefaultRate()
        cancelSearchResolution()
        let tapAt=CACurrentMediaTime()
        invalidateStartupTap("navigation")
        closePlayback(preservingStartupWarmFor: entryIntent.allowsStartupCache ? movie.bvid:nil,
                      preservingPlayerFullscreen: preservingPlayerFullscreen)
        guard let loadID=playURLLoadCoordinator.begin(entryIntent:entryIntent) else { return }
        speed = nextRate
#if canImport(Libmpv)
        manualRestoreControls = (rate: nextRate, volume: volume)
#endif
        requestedPlaybackCID=preferredCID
        let closeReturnedAt=CACurrentMediaTime()
        recoveryCoordinator.reset()
        routeRetryBudget.resetForExplicitUserChange()
        chainFailedVideoURLMemory.clear()
        recoveryAttemptCount=0
        current=movie;loadingPlayback=true;mediaOpenClock=CACurrentMediaTime()
        if userTap,entryIntent == .newOpen,preferredCID==nil{
            StartupTapMeasurementLedger.shared.begin(bvid:movie.bvid,cid:nil,source:"macCard",at:tapAt)
            startupTapIntent=StartupTapMeasurementLedger.shared.claim(bvid:movie.bvid,cid:nil)
            noteStartupSubphase("macCloseReturnedMs",at:closeReturnedAt)
        }
        ensureDetailContentLoaded()
        let closing=closeCompletion
        let id=generation
        let auth=catalog.snapshot()
        let historyReadScope=readsHistory ? catalog.snapshot(.historyRead) : nil
        historyWriteScope=localHistory.writeScope
        loadTask = Task(priority: PlaybackEntryIntent.confirmedDemand.priority) { [weak self, catalog] in
            do {
                await closing?.value
                try Task.checkCancellation()
                guard let self,self.generation==id,
                      self.playURLLoadCoordinator.owns(loadID,entryIntent:entryIntent) else{return}
                self.noteStartupSubphase("macCloseAwaitDoneMs")
                guard self.catalog.snapshot()==auth else{self.loadingPlayback=false;self.playbackIssue=CatalogError.changedScope.localizedDescription;return}
                if let historyReadScope, catalog.snapshot(.historyRead) != historyReadScope {throw CatalogError.changedScope}
                let saved=readsHistory && resume ? self.localHistory.entries.first(where:{$0.id==movie.bvid}) : nil
                let requestedCID=preferredCID ?? saved?.cid
                self.requestedPlaybackCID=requestedCID
                let apiStarted=CACurrentMediaTime()
                let (plan,details,cid)=try await catalog.stream(movie,selectedCID:requestedCID,entryIntent:entryIntent,
                    expectedAuth:auth,startupTapIntent:self.startupTapIntent)
                try Task.checkCancellation()
                guard self.generation==id,self.playURLLoadCoordinator.owns(loadID,entryIntent:entryIntent) else{return}
                if let historyReadScope, catalog.snapshot(.historyRead) != historyReadScope {throw CatalogError.changedScope}
                guard self.catalog.isCurrent(plan),let url=plan.videoCandidates.first else{self.loadingPlayback=false;self.playbackIssue=CatalogError.changedScope.localizedDescription;return}
                self.noteStartupSubphase("macAPIResultReceivedMs")
                self.currentDetail=details;self.currentCID=cid;self.activePlan=plan;self.apiMilliseconds=(CACurrentMediaTime()-apiStarted)*1000
                self.noteStartupSubphase("macDetailPublishedMs")
                // A pending or already populated comment lane must follow the authoritative AID.
                self.loadComments()
                self.loadRelated()
                self.noteStartupSubphase("macSidecarsScheduledMs")
#if canImport(Libmpv)
                if readsHistory,let accountResume, accountResume.isFinite, preferredCID == cid { self.nativeResumeTime = accountResume }
                else if let saved,saved.cid==cid {self.nativeResumeTime=saved.elapsed ?? 0}
                self.play(url,generation:id)
#else
                // The dependency-free prototype does not silently play video-only DASH.
                if !plan.expectsExternalAudio{self.play(url,generation:id)}
                else{self.playbackIssue="此开发构建尚未链接 MPV，不能播放独立音轨。";self.loadingPlayback=false}
#endif
            } catch { guard let self,self.generation==id,!Task.isCancelled,
                           self.playURLLoadCoordinator.owns(loadID,entryIntent:entryIntent) else{return}
                self.invalidateStartupTap("openFailure");self.playbackIssue = error.localizedDescription; self.loadingPlayback = false
                if self.commentsLoading && self.commentTask==nil{self.loadComments()} }
        }
    }
    func openFile() {
        clearCardStartup()
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.movie,.mpeg4Movie,.quickTimeMovie]; panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let u = panel.url else { return }
        close(); speed = CiliPlaybackPreferenceStorage.readDefaultRate()
#if canImport(Libmpv)
        manualRestoreControls = (rate: speed, volume: volume)
#endif
        fileTitle = u.lastPathComponent; loadingPlayback = true;mediaOpenClock=CACurrentMediaTime(); play(u,generation:generation)
    }
    private func play(_ u: URL, generation id: UUID) {
        selectedRoute = u.isFileURL ? nil : .selected(url:u)
#if canImport(Libmpv)
        pendingNativeURL=u
        noteStartupSubphase("macPlayRequestedMs",extra:["macSurfaceReadyAtPlay":nativeSurface?.window != nil ? "1":"0"])
        startNativeIfReady()
#else
        let item = AVPlayerItem(url:u)
        observation = item.observe(\.status, options:[.initial,.new]) { [weak self] item,_ in
            let status = item.status
            Task { @MainActor [weak self] in
                guard let self,self.generation==id else{return}
                if let plan=self.activePlan,!self.catalog.isCurrent(plan){self.close();return}
                if status == .readyToPlay {
                    self.ready = true; self.loadingPlayback = false; self.player.playImmediately(atRate: Float(self.speed))
                    self.recordHistory()
                } else if status == .failed { self.loadingPlayback = false; self.ready = false; self.playbackIssue = "播放器无法打开这个片源。" }
            }
        }
        player.replaceCurrentItem(with:item)
#endif
    }
    private func recordHistory(){
        guard let movie=current,let cid=currentCID,let plan=activePlan,catalog.isCurrent(plan),
              let scope=historyWriteScope else{return}
        if localHistory.record(movie:movie,cid:cid,playbackID:generation,scope:scope){reloadHistory()}
    }
    var diagnosticsText:String{
        func ms(_ value:Double?)->String{value.map{String(format:"%.0f ms",$0)} ?? "未观测"}
        let variant=activePlan?.variant
        let audioHost=selectedAudioHost
        let route=selectedRoute?.displayText ?? "未知"
#if canImport(Libmpv)
        let relay=relayStage
#else
        let relay="未链接 MPV"
#endif
        return ["取流 "+ms(apiMilliseconds),"视频线路 "+route,
                "音频线路 "+(audioHost.map{MPVStableVideoRangeRelay.strictCDNHostLabel(for:$0)} ?? "未知"),
                "实际音轨（解码） "+(selectedAudioSpecification?.label ?? "未观测"),
                "画质 "+(variant.map{BiliVideoQuality.title(for:$0.quality)} ?? "未知"),
                "编码 "+(variant?.codec ?? "未知"),relay,
                "音频 precheck "+ms(audioPrecheckMilliseconds),"音频就绪（已解码输入，非可闻输出） "+ms(audioReadyMilliseconds),"音轨切换 \(audioSwitchCount)","FILE_LOADED "+ms(fileLoadedMilliseconds),"PLAYBACK_RESTART 原始引擎标记 "+ms(rawRestartMilliseconds),"引擎重启且音频门控通过 "+ms(restartMilliseconds),
                "Restart 后首次观测展示（非视频PTS） "+ms(drawableMilliseconds),
                "掉帧(VO/解码) \(playbackDiagnostics.voDrop.map(String.init) ?? "未观测") / \(playbackDiagnostics.decDrop.map(String.init) ?? "未观测")",
                "缓冲暂停 \(playbackDiagnostics.pausedForCache ? "是":"否")（累计 \(playbackDiagnostics.cacheStallCount) 次）",
                "缓存 \(playbackDiagnostics.cacheBuffering.map{String(format:"%.0f%%",$0)} ?? "未观测") / \(playbackDiagnostics.cacheDuration.map{String(format:"%.1fs",$0)} ?? "未观测")",
                "avsync \(ms(playbackDiagnostics.avsyncMs))（峰值 \(ms(playbackDiagnostics.maxAvsyncMs))）",
                "硬解 \(playbackDiagnostics.hwdecCurrent ?? "未观测") · 源/渲染fps \(playbackDiagnostics.containerFps.map{String(format:"%.2f",$0)} ?? "-") / \(playbackDiagnostics.estimatedVfFps.map{String(format:"%.2f",$0)} ?? "-")",
                "展示fps/p50/p95/max/g40/g60 "+(playbackDiagnostics.presentStats.map{String(format:"%.1f / %@ / %@ / %@ / %d / %d",$0.fps,ms($0.p50Ms),ms($0.p95Ms),ms($0.maxMs),$0.ge40,$0.ge60)} ?? "未观测")].joined(separator:"\n")
    }
    func togglePlayback(){
        invalidateStartupTap("manualPlaybackToggle")
        guard ready else{return}
#if canImport(Libmpv)
        native.command(["cycle","pause"])
#else
        if player.timeControlStatus == .paused {player.play()} else {player.pause()}
#endif
    }
    func seek(_ delta:Double) {
        invalidateStartupTap("seek")
#if canImport(Libmpv)
        disposeActiveBackupProbeLease()
        guard ready, delta.isFinite else{return}
        native.command(["seek",String(max(-120,min(120,delta))),"relative+exact"])
#else
        guard ready, let item = player.currentItem else {return}
        let now = player.currentTime().seconds; guard now.isFinite else {return}
        let dur = item.duration.seconds
        let end = dur.isFinite ? dur : Double.greatestFiniteMagnitude
        player.seek(to:CMTime(seconds:min(end,max(0,now+delta)),preferredTimescale:600))
#endif
    }
    func readControls(){
#if canImport(Libmpv)
        guard ready,!controlsPending,let attempt=nativeGeneration else{return};controlsPending=true
        native.readControls(expected:attempt){[weak self] observed,values in Task{@MainActor [weak self] in
            guard let self,self.nativeGeneration==observed else{return};self.controlsPending=false
            guard let values else{return}
            if let v=values.position,abs(v-self.position)>0.08 {self.position=max(0,v)};if let v=values.duration,abs(v-self.duration)>0.01 {self.duration=max(0,v)}
            if let v=values.speed,self.speedBoostPhase != .boosting,v != self.speed {self.speed=v};if let v=values.volume,v != self.volume {self.volume=v};if let v=values.paused,v != self.playbackPaused {self.playbackPaused=v}
            let stats=self.nativeSurface?.metalLayer.snapshot(for:observed)
            var snapshot=self.playbackDiagnostics
            snapshot.voDrop=values.voDrop;snapshot.decDrop=values.decDrop
            if let pfc=values.pausedForCache {
                if pfc && !snapshot.pausedForCache { snapshot.cacheStallCount += 1 }
                snapshot.pausedForCache=pfc
            }
            snapshot.cacheBuffering=values.cacheBuffering;snapshot.cacheDuration=values.cacheDuration
            snapshot.avsyncMs=values.avsyncMs
            if let av=values.avsyncMs {
                let absAv=abs(av)
                if snapshot.maxAvsyncMs==nil || absAv>(snapshot.maxAvsyncMs ?? 0) { snapshot.maxAvsyncMs=absAv }
            }
            snapshot.containerFps=values.containerFps;snapshot.estimatedVfFps=values.estimatedVfFps
            snapshot.hwdecCurrent=values.hwdecCurrent;snapshot.presentStats=stats
            if snapshot != self.playbackDiagnostics {self.playbackDiagnostics=snapshot}
            let now=CACurrentMediaTime()
            if now-self.lastDiagLogClock>=1.0 {
                self.lastDiagLogClock=now
                let variant=self.activePlan?.variant
                var payload:[String:Any]=[
                    "event":"sample",
                    "bvid":self.current?.bvid ?? "local",
                    "quality":variant?.quality ?? -1,
                    "codec":variant?.codec ?? "unknown",
                    "videoHost":self.selectedRoute?.displayText ?? "unknown",
                    "audioHost":self.selectedAudioHost.map{MPVStableVideoRangeRelay.strictCDNHostLabel(for:$0)} ?? "unknown",
                    "relay":self.relayStage,
                    "pos":self.position,"dur":self.duration,"speed":self.speed,"paused":self.playbackPaused,
                    "cacheStallCount":self.playbackDiagnostics.cacheStallCount,"pausedForCache":self.playbackDiagnostics.pausedForCache
                ]
                if let v=self.apiMilliseconds{payload["apiMs"]=v}
                if let v=self.audioPrecheckMilliseconds{payload["audioPrecheckMs"]=v}
                if let v=self.audioReadyMilliseconds{payload["audioReadyMs"]=v}
                if let v=self.audioReadySinceSubmitMilliseconds{payload["audioReadySinceSubmitMs"]=v}
                if let v=self.fileLoadedMilliseconds{payload["fileLoadedMs"]=v}
                if let v=self.rawRestartMilliseconds{payload["rawRestartMs"]=v}
                if let v=self.restartMilliseconds{payload["restartMs"]=v}
                if let v=self.drawableMilliseconds{payload["firstDrawableMs"]=v}
                payload["audioSwitchCount"]=self.audioSwitchCount
                if let spec=self.selectedAudioSpecification {
                    payload["audioStreamID"]=spec.streamID ?? -1;payload["audioCodec"]=spec.codec ?? "unknown"
                    payload["audioBitrate"]=spec.bitrate ?? 0;payload["audioCompatibilityFallback"]=spec.compatibility
                }
                if let v=values.voDrop{payload["voDrop"]=v}
                if let v=values.decDrop{payload["decDrop"]=v}
                if let v=values.cacheBuffering{payload["cacheBuf"]=v}
                if let v=values.cacheDuration{payload["cacheDurS"]=v}
                if let v=values.avsyncMs{payload["avsyncMs"]=v}
                if let v=self.playbackDiagnostics.maxAvsyncMs{payload["maxAvsyncMs"]=v}
                if let v=values.containerFps{payload["srcFps"]=v}
                if let v=values.estimatedVfFps{payload["estVfFps"]=v}
                if let v=values.hwdecCurrent{payload["hwdec"]=v}
                payload["mpvSpeedABI"]=MPVNativeSpeedCapability.current.rawValue
                for (key,value) in values.nonref.diagnosticPairs{payload[key]=value}
                if let s=stats{
                    payload["presFps"]=s.fps;payload["presCount"]=s.presented;payload["presWinMs"]=s.windowMs
                    if let v=s.p50Ms{payload["p50Ms"]=v}
                    if let v=s.p95Ms{payload["p95Ms"]=v}
                    if let v=s.maxMs{payload["maxMs"]=v}
                    payload["ge40"]=s.ge40;payload["ge60"]=s.ge60
                }
                MacPlaybackDiagLogger.write(payload)
            }
        }}
#endif
    }
    func seekAbsolute(_ seconds:Double){
        invalidateStartupTap("seek")
#if canImport(Libmpv)
        disposeActiveBackupProbeLease()
        guard ready,seconds.isFinite,duration>0 else{return};native.command(["seek",String(max(0,min(seconds,duration))),"absolute+exact"])
#endif
    }
    func setSpeed(_ rate:Double){
#if canImport(Libmpv)
        guard ready,rate.isFinite,(0.5...3).contains(rate) else{return}
        nativeSurface?.clearSpeedBoostForExplicitRateChange()
        native.setSpeed(rate);speed=rate
#endif
    }
    func applySpeedBoostEvent(_ event: MacPlayerSpeedBoostEvent) {
#if canImport(Libmpv)
        switch event {
        case .began(let rate, _):
            speedBoostPhase = .boosting
            speedBoostRate = rate
            isSpeedBoostLockHighlighted = false
            native.setSpeed(rate)
        case .tierChanged(let rate):
            speedBoostRate = rate
            native.setSpeed(rate)
        case .lockHighlightChanged(let highlighted):
            isSpeedBoostLockHighlighted = highlighted
        case .locked(let rate, _):
            speedBoostPhase = .locked
            speedBoostRate = rate
            isSpeedBoostLockHighlighted = false
            speed = rate
        case .restored(let rate, let didCommitLockedMetadata):
            speedBoostPhase = .idle
            isSpeedBoostLockHighlighted = false
            if ready { native.setSpeed(rate) }
            if didCommitLockedMetadata { speed = rate }
        case .clearedForExplicitRateChange:
            speedBoostPhase = .idle
            isSpeedBoostLockHighlighted = false
        case .rejected:
            break
        }
#endif
    }
    func unlockSpeedBoost() {
#if canImport(Libmpv)
        nativeSurface?.unlockSpeedBoost(isTerminated: !ready)
#endif
    }
    func setVolume(_ value:Double){
#if canImport(Libmpv)
        guard ready,value.isFinite else{return};let v=max(0,min(100,value));native.command(["set","volume",String(v)]);volume=v
#endif
    }
    func perform(_ c:DesktopCommand){switch c{
        case .popular:browse(.popular);case .history:browse(.history);case .recommend:browse(.recommend);case .dynamic:browse(.dynamic);case .search:browse(.search);case .profile:browse(.profile);case .openFile:openFile()
        case .togglePlayback:togglePlayback();case .backwards:seek(-10);case .forwards:seek(10);case .slower:setSpeed(max(0.5,speed-0.25));case .faster:setSpeed(min(3,speed+0.25));case .comments:setPanel(shelfPanel == .comments ? nil:.comments);case .playerFullscreen:togglePlayerFullscreen()
    }}
    func available(_ c:DesktopCommand)->Bool{switch c{case .togglePlayback,.backwards,.forwards,.slower,.faster:ready;case .comments:currentDetail?.aid != nil || current?.aid != nil;case .playerFullscreen:canTogglePlayerFullscreen;default:true}}

}
struct CommandTarget { let model:WindowState; let canSeek:Bool; let isPlayerFullscreen:Bool }
struct WindowContext: FocusedValueKey { typealias Value = CommandTarget }
extension FocusedValues { var ciliWindow: CommandTarget? { get {self[WindowContext.self]} set {self[WindowContext.self]=newValue} } }
@main struct CiliDesktop: App {
    @StateObject var shortcuts = Shortcuts()
    @AppStorage(AppAppearanceMode.storageKey) private var appearance = AppAppearanceMode.system
    var body:some Scene {
        WindowGroup("") { BrowserWindow().environmentObject(shortcuts).preferredColorScheme(appearance.preferredColorScheme) }
          .defaultSize(width:1120,height:730)
          .commands { SidebarCommands(); DesktopCommands(shortcuts:shortcuts) }
        Settings {
            MacSettingsWindow().environmentObject(shortcuts).preferredColorScheme(appearance.preferredColorScheme)
        }
    }
}
struct DesktopCommands: Commands {
    @ObservedObject var shortcuts:Shortcuts
    @FocusedValue(\.ciliWindow) var current
    @ViewBuilder func item(_ c:DesktopCommand)->some View {
        let b = shortcuts.map.values[c] ?? c.initial
        let title=c == .playerFullscreen && current?.isPlayerFullscreen == true ? "退出播放器全屏" : c.title
        Button(title) { current?.model.perform(c) }
          .keyboardShortcut(KeyEquivalent(Character(b.key)),modifiers: [.command, b.option ? .option : [], b.shift ? .shift : []])
          .disabled(current?.model.available(c) != true)
    }
    var body:some Commands {
        CommandGroup(after:.newItem) { item(.openFile) }
        CommandMenu("前往") { item(.recommend);item(.popular);item(.dynamic);item(.search);Divider();item(.history);item(.profile) }
        CommandMenu("播放") { item(.togglePlayback);Divider();item(.backwards);item(.forwards);Divider();item(.slower);item(.faster);Divider();item(.comments);Divider();item(.playerFullscreen)
            // Escape is offered only in player-immersive mode; native window fullscreen
            // retains the OS menu command and its Ctrl-Command-F shortcut.
            Button("退出播放器全屏 (Esc)"){current?.model.exitPlayerFullscreen()}
                .keyboardShortcut(.escape,modifiers:[])
                .disabled(current?.isPlayerFullscreen != true)
        }
    }
}
struct BrowserWindow: View {
    @StateObject var state=WindowState()
    @AppStorage("mac.feed.density.v1") private var density=1
    @AppStorage(CiliDynamicFilterStorage.ads) private var filterAds = true
    @AppStorage(CiliDynamicFilterStorage.goods) private var filterGoods = true
    @AppStorage(CiliDynamicFilterStorage.charging) private var filterCharging = false
    @State private var filterKeywords = CiliKeywordPreferencePolicy.dynamicKeywords()
    private struct BrowseTaskKey: Hashable {
        let base: String
        let filters: [Bool]
        let keywords: [String]
    }
    private var browseTaskKey: BrowseTaskKey {
        let dynamic = state.section == .dynamic
        return .init(base: state.browseFilterKey,
            filters: dynamic ? [filterAds, filterGoods, filterCharging] : [],
            keywords: dynamic ? filterKeywords : [])
    }
    @State private var didConsumeStartBVID=false
    @State private var dynamicScrollAnchor:String?
    @State private var dynamicCommentSubject: MacDynamicCommentSubject?
    @State private var detailTab: MacPlayerDetailTab = .overview
    @State private var isDescriptionExpanded = false
    @State private var collectionPopover = false
    @State private var episodesPopover = false
    @StateObject private var playerChrome = MacPlayerChromeVisibility()
    @State private var playerControlsHovered = false
    @State private var playerTopControlsHovered = false
    @State private var playerMorePopover = false
    @State private var speedPopover = false
    @State private var manualMenu=false
    @State private var choices:[MacRenditionKey]=[]
    @State private var playerShelf: VideoDetailFullscreenShelfSection?
    @State private var volumePopover = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @Environment(\.colorScheme) private var windowColorScheme
    var body:some View{
        NavigationSplitView(columnVisibility:state.playerColumnVisibility){
            List(selection:Binding(get:{Optional(state.section)},set:{if let value=$0{state.browse(value)}})){
                Section("浏览") {ForEach([WindowState.Section.recommend,.popular,.dynamic]){item in Label(item.rawValue,systemImage:item.icon).tag(item)}}
                Section("资料库") {ForEach([WindowState.Section.history,.profile]){item in Label(item.rawValue,systemImage:item.icon).tag(item)}}
            }.listStyle(.sidebar).navigationTitle("")
                .navigationSplitViewColumnWidth(min:160,ideal:205,max:260)
        } detail:{
            if state.current != nil || state.fileTitle != nil {detail}
            else if state.section == .profile {profile.navigationTitle(state.section.rawValue)}
            else {browse.navigationTitle(state.section.rawValue)}
        }
        .frame(minWidth:740,minHeight:490)
        .searchable(text:$state.searchText,placement:.toolbar,prompt:"搜索视频")
        .onSubmit(of:.search){state.submitSearch()}
        .environment(\.openURL,OpenURLAction{url in state.openPlaybackURL(url) ? .handled:.systemAction})
        .alert("无法打开视频", isPresented: Binding(get: { state.searchResolveIssue != nil },
            set: { if !$0 { state.searchResolveIssue = nil } })) {
            Button("好", role: .cancel) { state.searchResolveIssue = nil }
        } message: { Text(state.searchResolveIssue ?? "") }
        .focusedSceneValue(\.ciliWindow,CommandTarget(model:state,canSeek:state.ready,isPlayerFullscreen:state.isPlayerFullscreen))
        .task(id:browseTaskKey){await state.refresh()}
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            let next = CiliKeywordPreferencePolicy.dynamicKeywords()
            if filterKeywords != next { filterKeywords = next }
        }
        .onAppear{
            guard !didConsumeStartBVID else{return}
            let args=ProcessInfo.processInfo.arguments
            if let i=args.firstIndex(of:"--start-bvid"),i+1<args.count{
                let raw=args[i+1]
                if let bvid=BiliVideoID.extractBVID(from:raw){
                    didConsumeStartBVID=true
                    state.open(Movie(bvid:bvid,title:bvid,pic:nil,owner:nil))
                }
            }
        }
        .task(id:state.ready){while state.ready && !Task.isCancelled{state.readControls();try? await Task.sleep(for:.milliseconds(250))}}
        .sheet(item: $dynamicCommentSubject) { subject in
            MacDynamicCommentsSheet(subject: subject, catalog: state.catalog)
        }
        .onChange(of:state.browseAccountEpoch){_,_ in dynamicScrollAnchor=nil; dynamicCommentSubject=nil}
        .onChange(of:state.detailInteractionEpoch){_,_ in dynamicCommentSubject=nil}
        .onChange(of:state.section){_, section in if section != .dynamic { dynamicCommentSubject=nil }}
        .onReceive(DesktopCatalog.shared.account.$accountConfigurationVersion.dropFirst()){_ in
            Task{@MainActor in
                if state.accountDidChange(),state.section != .dynamic{await state.refresh()}
            }
        }.onDisappear{state.close()}
    }
    private var profile: some View {
        MacPreferencesPane(accountLibrary: true, state: state)
    }
    var browse:some View {
        let preloadGeneration=state.visibleFeedGeneration
        return VStack(spacing:0) {
        if state.section == .recommend {
            MacFeedHeader(page:.recommend,typography:.system,density:$density,isRefreshing:state.loading){Task{await state.refresh()}}
        } else if state.section == .popular {
            MacFeedHeader(page:.popular,typography:.system,density:$density,isRefreshing:state.loading){Task{await state.refresh()}}
        } else if state.section == .dynamic {
            MacFeedHeader(page:.dynamic,typography:.system,isRefreshing:state.loading){Task{await state.refresh()}}
            MacDynamicCreatorRail(directory:state.followingDirectory,selected:state.dynamicHostMID,
                accountEpoch:state.browseAccountEpoch,catalog:state.catalog) { mid in
                guard mid != state.dynamicHostMID else { return }
                dynamicScrollAnchor=nil;state.chooseDynamicCreator(mid)
            }
            Divider()
        }
        if state.section == .dynamic {
            GeometryReader { proxy in
                let metrics = MacDynamicFeedLayoutPolicy.resolve(containerWidth: proxy.size.width)
                let dynamicColumns = Array(repeating: GridItem(.flexible(minimum: 1), spacing: MacDynamicFeedLayoutPolicy.columnSpacing, alignment: .top), count: metrics.columns)
                ScrollView {
                    VStack(alignment:.leading,spacing:18){
                        if state.loading && state.dynamicItems.isEmpty{ProgressView().frame(maxWidth:.infinity).padding(28)}
                        if let error=state.listIssue {VStack(alignment:.leading,spacing:8){Text(error).font(.callout).foregroundStyle(.secondary);Button("重试"){Task{await state.refresh()}}.modifier(DesktopGlassControls())}}
                        LazyVGrid(columns:dynamicColumns,alignment:.leading,spacing:MacDynamicFeedLayoutPolicy.columnSpacing){
                            ForEach(state.dynamicItems){item in
                                MacDynamicFeedCard(item:item,onOpenVideo:{movie in
                                    #if DEBUG
                                    if MacDynamicRailFixture.enabled { return }
                                    #endif
                                    state.open(movie,userTap:true)
                                }, onOpenComments: { target in
                                    dynamicCommentSubject = .init(item: item, target: target,
                                        auth: state.catalog.snapshot(.interaction))
                                },onPressVideo:{movie in
                                    guard state.visibleFeedGeneration==preloadGeneration else{return}
                                    #if DEBUG
                                    if MacDynamicRailFixture.enabled { return }
                                    #endif
                                    state.prepareCardStartup(movie,intent:.pressedCandidate)
                                })
                                .onHover { hovering in
                                    guard state.visibleFeedGeneration==preloadGeneration else{return}
                                    #if DEBUG
                                    if MacDynamicRailFixture.enabled { return }
                                    #endif
                                    guard let archive=item.archive?.asVideoItem(author:item.author) ?? item.original?.archive?.asVideoItem(author:item.original?.author) else{return}
                                    let movie=Movie(archive)
                                    if hovering { state.prepareCardStartup(movie,intent:.visibleCandidate) }
                                    else { state.endCardStartupHover(movie) }
                                }
                                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("mac.dynamic.viewport")) } action: { _, frame in
                                    #if DEBUG
                                    if MacDynamicRailFixture.enabled { return }
                                    #endif
                                    guard let archive=item.archive?.asVideoItem(author:item.author) ?? item.original?.archive?.asVideoItem(author:item.original?.author) else{return}
                                    state.updateVisibleFeedCard(Movie(archive),frame:frame,viewportHeight:proxy.size.height,generation:preloadGeneration)
                                }
                                .onDisappear {
                                    if let bvid=item.archive?.bvid ?? item.original?.archive?.bvid {
                                        state.removeVisibleFeedCard(bvid:bvid,generation:preloadGeneration)
                                    }
                                }
                            }
                        }.scrollTargetLayout(isEnabled:true)
                        if state.canLoadMore{
                            Button{Task{await state.refresh(append:true)}}label:{if state.loading{ProgressView().controlSize(.small)}else{Text("加载更多")}}.modifier(DesktopGlassControls()).disabled(state.loading).frame(maxWidth:.infinity)
                        }
                    }
                    .frame(width:metrics.contentWidth,alignment:.leading)
                    .padding(.vertical,20)
                    .frame(maxWidth:.infinity,alignment:.center)
                }
                .coordinateSpace(name: "mac.dynamic.viewport")
                .onScrollGeometryChange(for: Double.self) { $0.contentOffset.y } action: { _, nextY in
                    state.noteFeedScrollOffset(nextY,generation:preloadGeneration)
                }
                .modifier(MacDynamicScrollAnchor(enabled:true, anchor:$dynamicScrollAnchor))
            }
        } else {
        GeometryReader { feedProxy in
        ScrollView {
            VStack(alignment:.leading,spacing:18){
                if state.section == .search || state.section == .history {
                    HStack(alignment:.firstTextBaseline){
                        VStack(alignment:.leading,spacing:4){Text(state.section.rawValue).font(.largeTitle.bold());if state.section == .search && !state.submittedSearch.isEmpty{Text(state.submittedSearch).font(.subheadline).foregroundStyle(.secondary)}}
                        Spacer()
                        if state.section == .search, !state.submittedSearch.isEmpty {
                            MacRefreshButton(isRefreshing: state.loading) { Task { await state.refresh() } }
                        }
                    }
                }
                if state.section == .search && state.submittedSearch.isEmpty{ContentUnavailableView("输入关键词或视频链接",systemImage:"magnifyingglass",description:Text("在窗口上方的搜索框搜索。"))}
                else if state.section == .history && state.history.isEmpty{ContentUnavailableView("暂无本机观看历史",systemImage:"clock")}
                if state.loading && state.listing.isEmpty{ProgressView().frame(maxWidth:.infinity).padding(28)}
                if let error=state.listIssue {VStack(alignment:.leading,spacing:8){Text(error).font(.callout).foregroundStyle(.secondary);Button("重试"){Task{await state.refresh()}}.modifier(DesktopGlassControls())}}
                let minimum:[CGFloat]=[290,230,180]
                LazyVGrid(columns:[GridItem(.adaptive(minimum:minimum[max(0,min(density,2))]),spacing:18,alignment:.top)],alignment:.leading,spacing:24){
                    ForEach(state.section == .history ? state.history.map(\.movie):state.listing){m in
                        Button{
                            state.open(m,resume:state.section == .history,userTap:state.section != .history)
                        }label:{DesktopFeedCard(movie:m)}
                            .buttonStyle(MacStartupIntentButtonStyle {
                                if state.visibleFeedGeneration==preloadGeneration,state.section != .history { state.prepareCardStartup(m,intent:.pressedCandidate) }
                            })
                            .onHover { hovering in
                                if state.visibleFeedGeneration==preloadGeneration,state.section != .history {
                                    if hovering { state.prepareCardStartup(m,intent:.visibleCandidate) }
                                    else { state.endCardStartupHover(m) }
                                }
                            }
                            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("mac.feed.viewport")) } action: { _, frame in
                                if state.section == .recommend || state.section == .popular {
                                    state.updateVisibleFeedCard(m,frame:frame,viewportHeight:feedProxy.size.height,generation:preloadGeneration)
                                }
                            }
                            .onDisappear {
                                if state.section == .recommend || state.section == .popular {
                                    state.removeVisibleFeedCard(bvid:m.bvid,generation:preloadGeneration)
                                }
                            }.accessibilityLabel(m.title + "，" + (m.owner?.name ?? ""))
                    }
                }
                if state.canLoadMore && state.section.isFeed{
                    Button{Task{await state.refresh(append:true)}}label:{if state.loading{ProgressView().controlSize(.small)}else{Text("加载更多")}}.modifier(DesktopGlassControls()).disabled(state.loading).frame(maxWidth:.infinity)
                }
            }.frame(maxWidth:SharedFeedHeaderLayout.maxWidth,alignment:.leading).padding(24).frame(maxWidth:.infinity,alignment:.center)
        }
        .coordinateSpace(name: "mac.feed.viewport")
        .onScrollGeometryChange(for: Double.self) { $0.contentOffset.y } action: { _, nextY in
            if state.section == .recommend || state.section == .popular {
                state.noteFeedScrollOffset(nextY,generation:preloadGeneration)
            }
        }
        }
        }
        }.toolbar{if state.section == .search || state.section == .history{ToolbarItem{MacFeedDensityMenu(density: $density)}}}
    }
    private var playerShelfAvailability: [VideoDetailFullscreenShelfSection] {
#if canImport(Libmpv)
        desktopShelfSections
#else
        []
#endif
    }
    private var presentedPlayerShelf: VideoDetailFullscreenShelfSection? {
        playerShelf.flatMap { playerShelfAvailability.contains($0) ? $0 : nil }
    }
    private var pinsPlayerChrome: Bool {
        !state.ready || state.playbackPaused || state.editingSeek || state.gesturePreviewSeconds != nil
            || playerControlsHovered || playerTopControlsHovered || playerMorePopover
            || manualMenu || speedPopover || volumePopover || presentedPlayerShelf != nil || voiceOverEnabled
    }

    private func playerPane(fullscreen: Bool) -> some View {
        GeometryReader { proxy in
            let radius = fullscreen ? 0 : MacPlayerChromeMetrics.cornerRadius
            let metrics = PlayerNativeControlMetrics.adaptiveDesktop(for: proxy.size, isFullscreen: fullscreen)
            let blockingError = !state.ready && !state.loadingPlayback && state.playbackIssue != nil
            let gestureOverlayBlocked = blockingError || state.loadingPlayback || state.editingSeek
                || manualMenu || speedPopover || volumePopover || presentedPlayerShelf != nil
                || playerControlsHovered || playerTopControlsHovered || playerMorePopover
            ZStack(alignment: .bottom) {
                // One persistent black canvas, one centered native host. The controller
                // floats over its picture instead of reserving a white external row.
                ZStack {
                    Color.black
#if canImport(Libmpv)
                    MacNativePlayerView(model: state, overlayBlocked: gestureOverlayBlocked,
                        onPointerActivity: { playerChrome.activity() })
                        .aspectRatio(state.currentDetail?.dimension?.aspectRatio ?? 16/9, contentMode: .fit)
#else
                    VideoPlayer(player: state.player)
                        .aspectRatio(state.currentDetail?.dimension?.aspectRatio ?? 16/9, contentMode: .fit)
#endif
                    if state.loadingPlayback && !state.ready {
                        PlayerInlineLoadingIndicator(message: "正在打开视频")
                            .accessibilityLabel("正在打开视频")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .allowsHitTesting(false)
                    } else if blockingError {
                        playbackError
                            .foregroundStyle(.white).environment(\.colorScheme, .dark)
                            .padding(12).frame(maxWidth: min(max(proxy.size.width - 24, 0), 400))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
#if canImport(Libmpv)
                if state.speedBoostPhase != .idle {
                    Button {
                        if state.speedBoostPhase == .locked { state.unlockSpeedBoost() }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: state.speedBoostPhase == .locked || state.isSpeedBoostLockHighlighted ? "lock.fill" : "forward.fill")
                                .font(.caption.weight(.semibold))
                            Text(PlayerSpeedBoostPolicy.formattedRateTitle(state.speedBoostRate))
                                .font(.caption.monospacedDigit().weight(.semibold))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.white)
                    .background(Capsule().fill(.black.opacity(state.isSpeedBoostLockHighlighted ? 0.78 : 0.62)))
                    .overlay(Capsule().strokeBorder(.white.opacity(0.22), lineWidth: 0.75))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .padding(.top, fullscreen ? 18 : 12)
                    .allowsHitTesting(state.speedBoostPhase == .locked)
                    .accessibilityLabel(state.speedBoostPhase == .locked ? "已锁定倍速 \(PlayerSpeedBoostPolicy.formattedRateTitle(state.speedBoostRate))，点击恢复" : "倍速播放 \(PlayerSpeedBoostPolicy.formattedRateTitle(state.speedBoostRate))")
                    .environment(\.colorScheme, .dark)
                }
                if blockingError {
                    // A short/narrow player must never put its disabled transport
                    // over the error text or the actual Retry hit target.
                    if fullscreen {
                        MacPlayerGlassIcon(symbol: "arrow.down.right.and.arrow.up.left", title: "退出播放器全屏") {
                            state.exitPlayerFullscreen()
                        }.environment(\.colorScheme, .dark)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                            .padding(8)
                    }
                } else if playerChrome.isVisible || pinsPlayerChrome {
                    transportRow(metrics: metrics)
                        .frame(maxWidth: metrics.maxTransportChromeWidth ?? .infinity)
                        .padding(.horizontal, min(metrics.horizontalEdgeInset, fullscreen ? 32 : 20))
                        .padding(.top, 10).padding(.bottom, fullscreen ? 12 : 6)
                        .frame(maxWidth: .infinity)
                        .background {
                            LinearGradient(colors: [.clear, .black.opacity(0.72)], startPoint: .top, endPoint: .bottom)
                                .allowsHitTesting(false)
                        }
                        .environment(\.colorScheme, .dark)
                        .onHover { hovered in
                            playerControlsHovered = hovered
                            if hovered { playerChrome.activity() }
                        }
                        .transition(.opacity)
                    // Use the same iPad row with real Mac navigation and
                    // diagnostics actions; omit unsupported casting/PiP.
                    if state.speedBoostPhase == .idle, proxy.size.height >= metrics.controlHeight + 100 {
                        playerTopBar(fullscreen:fullscreen,metrics:metrics)
                            .padding(.horizontal,min(metrics.horizontalEdgeInset,fullscreen ? 32 : 20))
                            .padding(.top,fullscreen ? 16 : 10)
                            .environment(\.colorScheme,.dark)
                            .onHover { hovered in
                                playerTopControlsHovered=hovered
                                if hovered { playerChrome.activity() }
                            }
                            .frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.top)
                            .transition(.opacity)
                    }
                }
#else
                MacPlayerGlassIcon(symbol: state.isPlayerFullscreen ? "arrow.down.right.and.arrow.up.left" :
                    "arrow.up.left.and.arrow.down.right", title: state.isPlayerFullscreen ? "退出播放器全屏" : "播放器全屏") {
                    state.togglePlayerFullscreen()
                }
                .environment(\.colorScheme, .dark)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .padding(12)
#endif
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .clipShape(RoundedRectangle(cornerRadius: radius))
            .onContinuousHover { phase in
                if case .active = phase { playerChrome.activity() }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: playerChrome.isVisible)
            .onChange(of: pinsPlayerChrome, initial: true) { _, pinned in
                playerChrome.setPinned(pinned)
            }
            .onChange(of: playerShelfAvailability) { _, available in
                if let playerShelf, !available.contains(playerShelf) { self.playerShelf = nil }
            }
            .onChange(of: fullscreen) { _, _ in playerChrome.activity() }
            .onAppear { playerChrome.activity(); playerChrome.setPinned(pinsPlayerChrome) }
            .onDisappear {
                playerControlsHovered = false; playerTopControlsHovered = false; playerMorePopover = false; manualMenu=false; choices=[]; speedPopover = false; volumePopover = false; playerShelf = nil
                playerChrome.reset()
            }
        }
    }

#if canImport(Libmpv)
    private func playerTopBar(fullscreen:Bool,metrics:PlayerNativeControlMetrics)->some View {
        let diameter = fullscreen ? max(metrics.controlHeight,44) : max(metrics.controlHeight-4,32)
        let iconSize=min(max((diameter*0.42).rounded(.toNearestOrEven),13),max(metrics.iconSize,14))
        let hitInset=max((44-diameter)/2,0)
        let title=state.currentDetail?.title ?? state.current?.title ?? state.fileTitle ?? ""
        return PlayerNativeTopBar(title:title,metrics:metrics) {
            Button {
                if fullscreen { state.exitPlayerFullscreen() } else { state.close() }
            } label: {
                PlayerNativeNavigationGlyph(symbol:"chevron.backward",diameter:diameter,iconSize:iconSize,horizontalOffset:-0.5)
            }.buttonStyle(.plain).biliPlayerClearGlass(interactive:true,in:Circle())
                .biliPlayerExpandedHitTarget(horizontal:hitInset,vertical:hitInset)
                .accessibilityLabel(fullscreen ? "退出播放器全屏":"返回")
                .accessibilityIdentifier("ui.mac.player.topBack")
        } trailing: {
            PlayerNativeGlassIconButton(systemName:"ellipsis",accessibilityLabel:"更多播放器选项",
                accessibilityIdentifier:"ui.mac.player.more",metrics:metrics.sized(controlHeight:diameter,iconSize:iconSize)) {
                manualMenu=false;speedPopover=false;volumePopover=false
                playerMorePopover.toggle();playerChrome.activity()
            }.popover(isPresented:$playerMorePopover,arrowEdge:.top) {
                ScrollView {
                    VStack(alignment:.leading,spacing:8) {
                        Text("网络诊断").font(.headline)
                        diagnosticsPane
                    }.padding(12)
                }.frame(width:330,height:360).environment(\.colorScheme,windowColorScheme)
            }
        }
    }
    private func transportRow(metrics:PlayerNativeControlMetrics) -> some View {
        let attempt = state.generation
        let isCurrent = { state.generation == attempt && state.ready }
        let sections = desktopShelfSections
        return PlayerNativePlaybackControls(clock: state, seekUndo: state.seekUndo, metrics: metrics, layout: .standard,
            allowsPlay: state.ready, canSeek: state.ready && state.duration > 0, isPlaying: state.ready && !state.playbackPaused,
            isDanmakuEnabled: false, showsDanmakuButton: false, canToggleFullscreen: true,
            isFullscreenActive: state.isPlayerFullscreen,
            controlsLeadingAccessory: sections.isEmpty ? nil : AnyView(
                PlayerNativeShelfTabs(availableSections: sections, selection: presentedPlayerShelf, chapterTitle: nil,
                    showsCards: presentedPlayerShelf != nil, onSelect: { selection in
                        speedPopover = false; volumePopover = false; playerMorePopover = false
                        playerShelf = playerShelf == selection ? nil : selection; playerChrome.activity()
                    }, onClose: { playerShelf = nil })
            ),
            controlsAccessory: AnyView(HStack(spacing: metrics.controlSpacing) {
                if let current = state.currentManualChoice {
                    PlayerNativeSelectorPill(metrics:metrics) {
                        Button {
                            choices=state.manualChoices(); manualMenu=true; speedPopover=false; volumePopover=false;playerMorePopover=false
                        } label: {
                            Text(BiliVideoQuality.compactTitle(for:current.quality,fallback:BiliVideoQuality.title(for:current.quality)))
                                .font(.system(size:PlayerNativeSelectorPresentation.fontSize(iconSize:metrics.iconSize),weight:.semibold))
                                .foregroundStyle(.white).padding(.horizontal,metrics.qualityHorizontalPadding)
                                .frame(minWidth:metrics.controlHeight,minHeight:metrics.controlHeight)
                        }.buttonStyle(.plain)
                    }.accessibilityLabel("清晰度与编码").accessibilityIdentifier("ui.mac.player.rendition")
                    .disabled(!state.ready || state.manualSwitchPending)
                    .popover(isPresented:$manualMenu,arrowEdge:.bottom) {
                        ScrollView { VStack(alignment:.leading,spacing:5) {
                            ForEach(choices) { choice in
                                Button { state.selectManual(choice); manualMenu=false } label: {
                                    HStack { Text(choice.title);Spacer();if choice==current { Image(systemName:"checkmark") } }
                                }.accessibilityIdentifier("ui.mac.player.rendition."+choice.testIdentifier)
                            }
                        }.padding(10) }.frame(width:310,height:min(310,max(52,CGFloat(choices.count)*34+20)))
                        .environment(\.colorScheme,windowColorScheme)
                    }
                }
                PlayerNativeSelectorPill(metrics:metrics) {
                    Button {
                        volumePopover=false;manualMenu=false;playerMorePopover=false;speedPopover.toggle()
                    } label: {
                        Text(PlayerNativeSelectorPresentation.speedTitle(rate:state.speed))
                            .font(.system(size:PlayerNativeSelectorPresentation.fontSize(iconSize:metrics.iconSize),weight:.semibold).monospacedDigit())
                            .foregroundStyle(.white).padding(.horizontal,metrics.qualityHorizontalPadding)
                            .frame(minWidth:metrics.controlHeight,minHeight:metrics.controlHeight)
                    }.buttonStyle(.plain)
                }
                    .accessibilityLabel("播放倍速").help("播放倍速").disabled(!state.ready)
                    .popover(isPresented: $speedPopover, arrowEdge: .bottom) {
                        let rates = Array(Set([0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 2.5, 3.0, state.speed])).sorted()
                        Picker("播放倍速", selection: Binding(get: { state.speed }, set: { state.setSpeed($0); speedPopover = false })) {
                            ForEach(rates, id: \.self) { rate in Text(String(format: "%g×", rate)).tag(rate) }
                        }.pickerStyle(.radioGroup).labelsHidden()
                            .padding(12).environment(\.colorScheme, windowColorScheme)
                    }
                PlayerNativeGlassIconButton(systemName:state.volume == 0 ? "speaker.slash" : "speaker.wave.2",
                    accessibilityLabel:"播放器音量",metrics:metrics) {
                    speedPopover=false;manualMenu=false;playerMorePopover=false;volumePopover.toggle()
                }.help("播放器音量").disabled(!state.ready)
                    .popover(isPresented: $volumePopover, arrowEdge: .bottom) {
                        HStack(spacing: 10) {
                            Image(systemName: "speaker.fill")
                            Slider(value: Binding(get: { state.volume }, set: { state.setVolume($0) }), in: 0...100)
                                .accessibilityLabel("播放器音量")
                            Text("\(Int(state.volume))%").font(.caption.monospacedDigit()).frame(width: 40)
                        }.frame(width: 220).padding(12).environment(\.colorScheme, windowColorScheme)
                    }
            }), controlsCenterAccessory: nil, progressStyle: .bottomEdgeHairline,
            actions: PlayerNativePlaybackControlsActions(onScrubStart: { progress in
                guard isCurrent() else { return }
                state.gesturePreviewSeconds = nil; state.sliderValue = progress * state.duration
                state.editingSeek = true; playerChrome.activity()
            }, onScrubChanged: { progress in
                guard isCurrent(), state.editingSeek else { return }
                state.sliderValue = progress * state.duration
            }, onScrubEnded: { progress in
                guard isCurrent(), state.editingSeek else { return }
                state.editingSeek = false; state.seekAbsolute(progress * state.duration); playerChrome.activity()
            }, onScrubCancelled: {
                guard state.generation == attempt else { return }
                state.editingSeek = false; playerChrome.activity()
            }, onTogglePlayback: { if isCurrent() { state.togglePlayback(); playerChrome.activity() } },
            onToggleDanmaku: {}, onToggleFullscreen: { state.togglePlayerFullscreen(); playerChrome.activity() },
            seekUndoScope: { isCurrent() ? state.seekUndoScope : nil }, onUndoSeek: { progress in
                guard isCurrent(), state.seekUndoScope != nil, !state.editingSeek else { return }
                state.seekAbsolute(progress * state.duration); playerChrome.activity()
            }, onSeekUndoVisibilityChanged: { playerChrome.setSeekUndoHold($0) }))
            .environment(\.playerControlsBottomAccessory, presentedPlayerShelf.map { AnyView(desktopShelfContent($0)) })
            .environment(\.playerControlsLeadingAccessoryYieldsWidth, true)
            .overlay(alignment:.top) {
                if let issue=state.manualVariantIssue { Text("切换未执行："+issue).font(.caption).foregroundStyle(.white)
                    .padding(6).background(.black.opacity(0.7),in:Capsule()).fixedSize().offset(y:-30).allowsHitTesting(false) }
            }
            .id(attempt)
            .environment(\.playerBottomEdgeButtonRowInsets, EdgeInsets())
            .accessibilityIdentifier("ui.mac.player.transport")
    }

    private var desktopShelfSections: [VideoDetailFullscreenShelfSection] {
        guard state.current != nil, let detail = state.currentDetail else { return [] }
        var sections: [VideoDetailFullscreenShelfSection] = [.info]
        if state.related.contains(where: { $0.id != state.current?.id }) { sections.append(.watching) }
        if !MacEpisodeListSelection.multiPageItems(from: detail.pages).isEmpty ||
            (detail.ugcSeason.map { MacEpisodeListSelection.playableCollectionEntries(from: $0).count } ?? 0) > 1 {
            sections.append(.episodes)
        }
        return sections
    }
    @ViewBuilder private func desktopShelfContent(_ section: VideoDetailFullscreenShelfSection) -> some View {
        if let movie = state.current, let detail = state.currentDetail {
            let model = VideoItem(bvid: movie.bvid, aid: detail.aid, title: detail.title ?? movie.title, pic: movie.pic,
                desc: detail.desc, duration: movie.duration, pubdate: nil, owner: detail.owner, stat: detail.stat,
                cid: detail.cid, pages: detail.pages, dimension: detail.dimension, ugcSeason: detail.ugcSeason)
            let items = detail.ugcSeason.map { MacEpisodeListSelection.playableCollectionEntries(from: $0).map(\.item) } ?? []
            let next = Array(state.related.filter { $0.id != movie.id }.prefix(12)).map {
                VideoItem(bvid: $0.bvid, aid: $0.aid, title: $0.title, pic: $0.pic, desc: nil, duration: $0.duration,
                    pubdate: nil, owner: nil, stat: nil, cid: nil, pages: nil, dimension: nil)
            }
            PlayerNativeShelfCards(selection: section, detail: model, selectedCID: state.currentCID,
                pages: MacEpisodeListSelection.multiPageItems(from: detail.pages), seasonItems: items,
                nextItems: next, height: 94, onComments: {
                    playerShelf = nil; state.exitPlayerFullscreen(); state.setPanel(.comments)
                }, onPage: { page in
                    playerShelf = nil
                    if page.cid != state.currentCID { state.open(movie, preferredCID: page.cid, preservingPlayerFullscreen: true) }
                }, onSeasonEpisode: { entry in
                    playerShelf = nil
                    if entry.bvid != movie.bvid { state.open(Movie(entry), preservingPlayerFullscreen: true) }
                }, onRelated: { entry in
                    playerShelf = nil
                    if let nextMovie = state.related.first(where: { $0.id == entry.bvid }) { state.open(nextMovie, preservingPlayerFullscreen: true) }
                }, chapters: { EmptyView() }, artwork: { raw, avatar in
                    let url = raw.flatMap { URL(string: $0.normalizedBiliURL()) }.flatMap { $0.scheme == "https" ? $0 : nil }
                    MacPublicMediaImage(url: url, pixelLimit: avatar ? 160 : 320) { phase in
                        if let image = phase.image { image.resizable().scaledToFill() }
                        else { Image(systemName: avatar ? "person.crop.circle.fill" : "play.rectangle").resizable().scaledToFit() }
                    }
                })
        }
    }
#endif
    static func clock(_ value:Double)->String{
        let s=Int(max(0,min(value.isFinite ? value:0,864000)));return s>=3600 ? String(format:"%d:%02d:%02d",s/3600,(s/60)%60,s%60):String(format:"%d:%02d",s/60,s%60)
    }
    private var diagnosticsPane: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(state.diagnosticsText).font(.caption).monospacedDigit().textSelection(.enabled)
            Button("复制网络诊断") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(state.diagnosticsText, forType: .string)
            }.controlSize(.small)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    @ViewBuilder private var playbackError: some View {
        if let error = state.playbackIssue {
            VStack(alignment: .leading, spacing: 6) {
                Label(error, systemImage: "exclamationmark.triangle").font(.callout)
                    .lineLimit(3).help(error)
                if let movie = state.current {
                    HStack(spacing: 8) {
                        Button("重试") { state.retryPlayback() }
                            .accessibilityIdentifier("ui.mac.player.retry")
                        if let link = DesktopCatalog.watchPage(movie) {
                            Link("在哔哩哔哩打开", destination: link).lineLimit(1)
                        }
                    }.controlSize(.small)
                }
            }.accessibilityIdentifier("ui.mac.player.error")
        }
    }
    var detail: some View {
        MacPlayerDetailLayout(fullscreen: state.isPlayerFullscreen, tab: detailTab,
            player: { fullscreen in playerPane(fullscreen: fullscreen) },
            overview: { split in overviewPane(split: split) },
            comments: { split in commentsPane(split: split) })
            .padding(state.isPlayerFullscreen ? 0 : 16)
            .navigationTitle("")
            .toolbar {
                if !state.isPlayerFullscreen {
                    ToolbarItem(placement: .navigation) {
                        Button(action: state.close) { Image(systemName: "chevron.backward") }
                            .accessibilityLabel("返回").accessibilityIdentifier("ui.mac.player.detail.back")
                    }
                    if #available(macOS 26, *) {
                        ToolbarItem(placement: .navigation) {
                            MacVideoDetailHeading(movie: state.current, detail: state.currentDetail, fileTitle: state.fileTitle)
                        }.sharedBackgroundVisibility(.hidden)
                    } else {
                        ToolbarItem(placement: .navigation) {
                            MacVideoDetailHeading(movie: state.current, detail: state.currentDetail, fileTitle: state.fileTitle)
                        }
                    }
                }
            }
            .onChange(of: state.shelfPanel) { old, next in
                if next == .comments { detailTab = .comments }
                else if old == .comments { detailTab = .overview }
            }
            .onChange(of: state.currentCID) { _, _ in
                playerShelf = nil; manualMenu=false; choices=[]
                speedPopover = false; volumePopover = false
                collectionPopover = false; episodesPopover = false
                playerChrome.activity()
            }
            .task(id: state.current?.id) {
                playerShelf = nil; manualMenu=false; choices=[]
                speedPopover = false; volumePopover = false
                collectionPopover = false; episodesPopover = false
                isDescriptionExpanded = UserDefaults.standard.bool(forKey: CiliDetailPreferenceStorage.expandDescription)
                playerChrome.activity()
                detailTab = .overview
                guard state.current != nil else { return }
                state.ensureDetailContentLoaded()
                if UserDefaults.standard.string(forKey: CiliDetailPreferenceStorage.contentTab) == VideoDetailContentTab.comments.rawValue {
                    detailTab = .comments
                    state.setPanel(.comments)
                }
            }
    }

    private var detailTabs: some View {
        Picker("视频内容", selection: Binding(get: { detailTab }, set: { tab in
            detailTab = tab
            if tab == .comments, state.shelfPanel != .comments { state.setPanel(.comments) }
            else if tab == .overview, state.shelfPanel == .comments { state.setPanel(nil) }
        })) {
            ForEach(MacPlayerDetailTab.allCases, id: \.self) { tab in
                Text(tab.rawValue).tag(tab)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .accessibilityIdentifier("ui.mac.player.detail.tabs")
    }

    private func overviewPane(split: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if !split, state.current != nil { detailTabs }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let movie = state.current, let url = DesktopCatalog.watchPage(movie) {
                        MacVideoActions(url: url, movie: movie, catalog: state.catalog,
                            context: state.detailInteractionContext, stat: state.currentDetail?.stat)
                            .id(MacDetailInteractionIdentity(bvid: movie.bvid, aid: state.detailAID,
                                accountEpoch: state.detailInteractionEpoch))
                    }
                    if state.current != nil {
                        if let desc = state.currentDetail?.desc, !desc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            MacCollapsibleDescription(text: desc, isExpanded: $isDescriptionExpanded)
                        }
                        collectionContent
                        episodesContent
                        if state.ready { playbackError }
                        relatedContent
                    } else if state.ready {
                        playbackError
                    }
                    DisclosureGroup("播放器网络诊断") { diagnosticsPane }.font(.callout)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 16)
            }
        }
    }

    @ViewBuilder private var collectionContent: some View {
        if let season = state.currentDetail?.ugcSeason, let currentMovie = state.current {
            let entries = MacEpisodeListSelection.playableCollectionEntries(from: season)
            if entries.count > 1 {
                VStack(alignment: .leading, spacing: 6) {
                    Button {
                        episodesPopover = false
                        collectionPopover.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Text(MacEpisodeListSelection.collectionHeaderTitle(for: season))
                                .font(.headline)
                                .lineLimit(1)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("打开合集完整列表")
                    .accessibilityIdentifier("ui.mac.player.collection.header")
                    .popover(isPresented: $collectionPopover, arrowEdge: .bottom) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(MacEpisodeListSelection.collectionHeaderTitle(for: season))
                                .font(.headline)
                                .lineLimit(1)
                                .padding(.horizontal, 4)
                            ScrollViewReader { proxy in
                                ScrollView {
                                    LazyVStack(alignment: .leading, spacing: 2) {
                                        ForEach(entries, id: \.item.bvid) { entry in
                                            let selected = MacEpisodeListSelection.isCollectionSelected(
                                                episodeBVID: entry.item.bvid, currentBVID: currentMovie.bvid)
                                            Button {
                                                collectionPopover = false
                                                if !selected { state.open(Movie(entry.item), userTap: true) }
                                            } label: {
                                                HStack(spacing: 8) {
                                                    Text(entry.title)
                                                        .font(.callout.weight(selected ? .semibold : .regular))
                                                        .lineLimit(2)
                                                        .multilineTextAlignment(.leading)
                                                    Spacer(minLength: 8)
                                                    if selected {
                                                        Image(systemName: "checkmark")
                                                            .font(.caption.weight(.semibold))
                                                            .foregroundStyle(.secondary)
                                                    }
                                                }
                                                .padding(.horizontal, 8)
                                                .padding(.vertical, 6)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                                .background(
                                                    selected ? Color.secondary.opacity(0.14) : Color.clear,
                                                    in: RoundedRectangle(cornerRadius: 6))
                                                .contentShape(Rectangle())
                                            }
                                            .buttonStyle(.plain)
                                            .accessibilityAddTraits(selected ? .isSelected : [])
                                            .id(entry.item.bvid)
                                        }
                                    }
                                }
                                .frame(maxHeight: 340)
                                .onAppear {
                                    proxy.scrollTo(currentMovie.bvid, anchor: .center)
                                }
                            }
                        }
                        .padding(12)
                        .frame(width: 320)
                        .environment(\.colorScheme, windowColorScheme)
                        .accessibilityIdentifier("ui.mac.player.collection.list")
                    }
                    ScrollViewReader { proxy in
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(entries, id: \.item.bvid) { entry in
                                    let selected = MacEpisodeListSelection.isCollectionSelected(
                                        episodeBVID: entry.item.bvid, currentBVID: currentMovie.bvid)
                                    Button {
                                        if !selected { state.open(Movie(entry.item), userTap: true) }
                                    } label: {
                                        Text(entry.title)
                                            .lineLimit(1)
                                    }
                                    .buttonStyle(MacSelectionPillButtonStyle(selected: selected))
                                    .accessibilityAddTraits(selected ? .isSelected : [])
                                    .id(entry.item.bvid)
                                }
                            }.padding(.vertical, 2)
                        }
                        .onAppear {
                            proxy.scrollTo(currentMovie.bvid, anchor: .center)
                        }
                        .onChange(of: currentMovie.bvid) { _, next in
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                                proxy.scrollTo(next, anchor: .center)
                            }
                        }
                    }
                }
                .accessibilityIdentifier("ui.mac.player.collection")
            }
        }
    }

    @ViewBuilder private var episodesContent: some View {
        let pages = MacEpisodeListSelection.multiPageItems(from: state.currentDetail?.pages)
        if !pages.isEmpty, let movie = state.current {
            VStack(alignment: .leading, spacing: 6) {
                Button {
                    collectionPopover = false
                    episodesPopover.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Text("分P").font(.headline)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("打开分P完整列表")
                .accessibilityIdentifier("ui.mac.player.episodes.header")
                .popover(isPresented: $episodesPopover, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("分P")
                            .font(.headline)
                            .padding(.horizontal, 4)
                        ScrollViewReader { proxy in
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 2) {
                                    ForEach(pages) { page in
                                        let selected = MacEpisodeListSelection.isPageSelected(
                                            pageCID: page.cid, currentCID: state.currentCID)
                                        Button {
                                            episodesPopover = false
                                            if !selected { state.open(movie, preferredCID: page.cid) }
                                        } label: {
                                            HStack(spacing: 8) {
                                                Text(MacEpisodeListSelection.pageTitle(page))
                                                    .font(.callout.weight(selected ? .semibold : .regular))
                                                    .lineLimit(2)
                                                    .multilineTextAlignment(.leading)
                                                Spacer(minLength: 8)
                                                if selected {
                                                    Image(systemName: "checkmark")
                                                        .font(.caption.weight(.semibold))
                                                        .foregroundStyle(.secondary)
                                                }
                                            }
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 6)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .background(
                                                selected ? Color.secondary.opacity(0.14) : Color.clear,
                                                in: RoundedRectangle(cornerRadius: 6))
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityAddTraits(selected ? .isSelected : [])
                                        .id(page.cid)
                                    }
                                }
                            }
                            .frame(maxHeight: 340)
                            .onAppear {
                                if let cid = state.currentCID { proxy.scrollTo(cid, anchor: .center) }
                            }
                        }
                    }
                    .padding(12)
                    .frame(width: 300)
                    .environment(\.colorScheme, windowColorScheme)
                    .accessibilityIdentifier("ui.mac.player.episodes.list")
                }
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(pages) { page in
                                let selected = MacEpisodeListSelection.isPageSelected(
                                    pageCID: page.cid, currentCID: state.currentCID)
                                Button {
                                    if !selected { state.open(movie, preferredCID: page.cid) }
                                } label: {
                                    Text(MacEpisodeListSelection.pageTitle(page))
                                        .lineLimit(1)
                                }
                                .buttonStyle(MacSelectionPillButtonStyle(selected: selected))
                                .accessibilityAddTraits(selected ? .isSelected : [])
                                .id(page.cid)
                            }
                        }.padding(.vertical, 2)
                    }
                    .onAppear {
                        if let cid = state.currentCID { proxy.scrollTo(cid, anchor: .center) }
                    }
                    .onChange(of: state.currentCID) { _, next in
                        guard let next else { return }
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                            proxy.scrollTo(next, anchor: .center)
                        }
                    }
                }
            }
            .accessibilityIdentifier("ui.mac.player.episodes")
        }
    }

    private var relatedContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("相关推荐").font(.headline).accessibilityAddTraits(.isHeader)
            if state.relatedLoading && state.related.isEmpty {
                ProgressView("正在加载相关推荐").frame(maxWidth: .infinity).padding(.vertical, 20)
            } else if let error = state.relatedIssue, state.related.isEmpty {
                Text(error).foregroundStyle(.secondary)
                Button("重试") { state.loadRelated(force: true) }.modifier(DesktopGlassControls())
            } else if state.related.isEmpty {
                Text("暂无相关推荐").foregroundStyle(.secondary)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), spacing: 12)],
                alignment: .leading, spacing: 14) {
                ForEach(state.related) { movie in
                    Button { state.open(movie,userTap:true) } label: {
                        DesktopFeedCard(movie: movie)
                    }.buttonStyle(MacStartupIntentButtonStyle { state.prepareCardStartup(movie,intent:.pressedCandidate) })
                        .onHover { hovering in
                            if hovering { state.prepareCardStartup(movie,intent:.visibleCandidate) }
                            else { state.endCardStartupHover(movie) }
                        }.accessibilityLabel(movie.title)
                }
            }
            if state.canLoadMoreRelated {
                Button("加载更多") { state.loadMoreRelated() }
                    .modifier(DesktopGlassControls())
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("ui.mac.player.related.loadMore")
            }
        }.accessibilityIdentifier("ui.mac.player.related")
    }

    private func commentsPane(split: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if !split, state.current != nil { detailTabs }
            MacVideoComments(state: state, context: state.detailInteractionContext)
                .id(MacDetailInteractionIdentity(bvid: state.current?.bvid, aid: state.detailAID,
                    accountEpoch: state.detailInteractionEpoch))
        }.accessibilityIdentifier("ui.mac.player.comments")
    }


}
@MainActor final class EditState: ObservableObject { @Published var editing:DesktopCommand?; @Published var message="" }
struct KeysSettings: View {
    @EnvironmentObject var shortcuts:Shortcuts
    @StateObject private var editor = EditState()
    var body:some View { Form {
        Section("快捷键") {
            ForEach(DesktopCommand.allCases) {c in
                LabeledContent(c.title) {
                    if editor.editing == c { KeyCapture { e in
                        if e.keyCode == 53 { editor.editing=nil; editor.message=""; return }
                        guard let x=e.characters(byApplyingModifiers: [])?.lowercased(), e.modifierFlags.contains(.command),
                              !e.modifierFlags.contains(.control) else {editor.message="请使用 ⌘ 加字母或数字，可加 ⇧ 或 ⌥。";return}
                        let k=BindingKey(x,option:e.modifierFlags.contains(.option),shift:e.modifierFlags.contains(.shift))
                        guard shortcuts.map.set(k,for:c) else {editor.message="此组合已占用或由系统保留。";return}
                        shortcuts.save(); editor.editing=nil;editor.message=""
                    }.frame(width:140,height:28) }
                    else {Button(shortcuts.map.values[c]?.label ?? c.initial.label){editor.editing=c;editor.message=""}.accessibilityLabel("修改\(c.title)快捷键")}
                }
            }
            if !editor.message.isEmpty {Text(editor.message).foregroundStyle(.secondary)}
            Button("恢复默认快捷键"){shortcuts.map=KeyMap();shortcuts.save();editor.editing=nil;editor.message=""}
        }
    }.formStyle(.grouped) }
}
struct KeyCapture:NSViewRepresentable {
    let action:(NSEvent)->Void
    func makeNSView(context:Context)->CaptureView {let v=CaptureView(labelWithString:"按下组合键 · Esc 取消");v.onCapture=action;return v}
    func updateNSView(_ nsView:CaptureView,context:Context){nsView.onCapture=action}
    final class CaptureView:NSTextField {
        var onCapture:((NSEvent)->Void)?
        override var acceptsFirstResponder:Bool{true}
        override func viewDidMoveToWindow(){super.viewDidMoveToWindow();DispatchQueue.main.async{[weak self] in guard let self else{return};self.window?.makeFirstResponder(self)}}
        override func performKeyEquivalent(with event:NSEvent)->Bool{
            guard self.window?.firstResponder === self else{return super.performKeyEquivalent(with:event)}
            onCapture?(event);return true
        }
        override func keyDown(with e:NSEvent){onCapture?(e)}
    }
}

#if canImport(Libmpv)
struct MacNativePlayerView:NSViewRepresentable {
    let model:WindowState
    var overlayBlocked: Bool = false
    var onPointerActivity: () -> Void = {}
    func makeNSView(context:Context)->MacMPVMetalHostView{
        let view=MacMPVMetalHostView()
        view.onWindowAttachment={ [weak model,weak view] attached in
            guard let model,let view else{return}
            DispatchQueue.main.async{
                if attached,view.window != nil{model.attachNativeSurface(view)}
                else if view.window == nil{model.detachNativeSurface(view)}
            }
        }
        bindInput(to: view)
        return view
    }
    func updateNSView(_ view:MacMPVMetalHostView,context:Context){bindInput(to: view)}
    private func bindInput(to view: MacMPVMetalHostView) {
        view.onPointerActivity = onPointerActivity
        view.onGesturePreview = { [weak model] seconds in model?.updateGesturePreview(seconds) }
        view.onSpeedBoostEvent = { [weak model] event in model?.applySpeedBoostEvent(event) }
        view.updateGestureBinding(
            activationID: model.playbackInputActivationID,
            scope: MacPlaybackInputScope(
                mediaID: model.current?.id ?? model.fileTitle, cid: model.currentCID, isReady: model.ready && model.duration > 0),
            overlayBlocked: overlayBlocked
        )
        view.gestureContextProvider = { [weak model, weak view] in
            guard let model, let view else { return nil }
            return MacPlayerGestureContext(
                activationID: model.playbackInputActivationID,
                scope: MacPlaybackInputScope(
                    mediaID: model.current?.id ?? model.fileTitle, cid: model.currentCID, isReady: model.ready && model.duration > 0),
                windowIsKey: view.window?.isKeyWindow == true,
                videoSurfaceEligible: !overlayBlocked,
                canSeek: model.ready && model.duration > 0,
                canPinchFullscreen: model.canTogglePlayerFullscreen,
                isPlayerFullscreen: model.isPlayerFullscreen,
                position: model.position,
                duration: model.duration,
                surfaceWidth: view.bounds.width,
                isPlaying: model.ready && !model.playbackPaused,
                isLiveStream: false,
                isTerminated: !model.ready,
                currentRate: model.speed
            )
        }
        view.onPlaybackInput = { [weak model] command in
            guard let model else { return false }
            switch command {
            case .ignore: return true
            case .togglePlayback:
                guard model.ready else { return false }
                model.togglePlayback()
            case .seek(let seconds):
                guard model.ready, model.duration > 0 else { return false }
                model.seek(seconds)
            case .seekAbsolute(let seconds):
                guard model.ready, model.duration > 0, seconds.isFinite else { return false }
                model.updateGesturePreview(nil)
                model.seekAbsolute(seconds)
            case .enterPlayerFullscreen:
                guard model.canTogglePlayerFullscreen else { return false }
                model.enterPlayerFullscreen()
            case .toggleFullscreen:
                guard model.canTogglePlayerFullscreen else { return false }
                model.togglePlayerFullscreen()
            case .exitPlayerFullscreen:
                guard model.isPlayerFullscreen else { return false }
                model.exitPlayerFullscreen()
            }
            return true
        }
    }
}
#endif

private struct MacStartupIntentButtonStyle:ButtonStyle{
    let onPress:()->Void
    func makeBody(configuration:Configuration)->some View{
        configuration.label.onChange(of:configuration.isPressed){_,pressed in if pressed{onPress()}}
    }
}
struct DesktopFeedCard:View{
    let movie:Movie
    @AppStorage(VideoCoverDurationBadgeSettings.storageKey) private var showsDuration = true
    @AppStorage(VideoCoverStatsSettings.storageKey) private var showsCoverStats = false
    private var typography = MacReadingTypography()
    static func count(_ value:Int)->String{value>=10000 ? String(format:"%.1f万",Double(value)/10000):String(value)}
    var body:some View{VStack(alignment:.leading,spacing:6){
        MovieCover(urlString:movie.pic).overlay(alignment:.bottomTrailing){
            if showsDuration, let duration=movie.duration,duration>0{Text(BrowserWindow.clock(Double(duration))).font(.caption2.monospacedDigit()).padding(.horizontal,5).padding(.vertical,3).background(.black.opacity(0.7),in:RoundedRectangle(cornerRadius:4)).foregroundStyle(.white).padding(6)}
        }
        .overlay(alignment: .bottomLeading) {
            if showsCoverStats, let count = movie.viewCount {
                Label(Self.count(count), systemImage: "play.rectangle").font(.caption2.monospacedDigit())
                    .padding(.horizontal, 5).padding(.vertical, 3)
                    .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 4))
                    .foregroundStyle(.white).padding(6).accessibilityLabel("\(count) 次播放")
            }
        }
        Text(movie.title).font(typography.font(.homeCardTitle, weight: .semibold)).lineLimit(2,reservesSpace:true).frame(maxWidth:.infinity,alignment:.leading)
        Text([movie.owner?.name,movie.viewCount.map{Self.count($0)+" 播放"}].compactMap{$0}.joined(separator:" · ")).font(typography.font(.homeCardMeta)).foregroundStyle(.secondary).lineLimit(1)
        if let reason=movie.reason,!reason.isEmpty{Text(reason).font(.caption2).foregroundStyle(.secondary).lineLimit(1)}
    }.contentShape(Rectangle())}
}
private struct MovieCover:View {
    let urlString:String?
    @AppStorage(VideoCoverAspectRatio.storageKey) private var ratio = VideoCoverAspectRatio.defaultValue
    @AppStorage(CiliDisplayPreferenceStorage.darkCoverDimming) private var dimsCover = false
    @Environment(\.colorScheme) private var colorScheme
    var url:URL? {
        guard let value=urlString,let u=URL(string:value.normalizedBiliURL()),u.scheme=="https" else{return nil}
        return u
    }
    var body:some View{
        Color.secondary.opacity(0.1).aspectRatio(ratio.ratio,contentMode:.fit).overlay {
            if let url {AsyncImage(url:url){phase in
                if let image=phase.image {image.resizable().scaledToFill()} else {Color.clear}
            }}
        }.overlay { if dimsCover && colorScheme == .dark { Color.black.opacity(0.16).allowsHitTesting(false) } }
            .clipped().clipShape(RoundedRectangle(cornerRadius:8))
    }
}

@MainActor final class MacLoginState:ObservableObject {
    @Published var qrImage:NSImage?
    @Published var status=""
    @Published var running=false
    private var task:Task<Void,Never>?
    deinit{task?.cancel()}
    func stop(){task?.cancel();task=nil;qrImage=nil;running=false}
    func login(){
        stop();running=true;status="生成二维码..."
        task=Task{[weak self] in
            guard let self else{return}
            defer {if !Task.isCancelled{self.running=false}}
            do{
                let auth=DesktopCatalog.shared.snapshot(.main)
                let code=try await DesktopCatalog.shared.generateLogin(expectedAuth:auth)
                try Task.checkCancellation()
                guard let u=URL(string:code.url),u.scheme=="https",let host=u.host,
                      (host=="bilibili.com" || host.hasSuffix(".bilibili.com")) else{throw CatalogError.rejected}
                let filter=CIFilter.qrCodeGenerator()
                filter.message=Data(code.url.utf8)
                guard let image=filter.outputImage?.transformed(by:CGAffineTransform(scaleX:6,y:6)),
                      let cg=CIContext().createCGImage(image,from:image.extent) else{throw CatalogError.rejected}
                qrImage=NSImage(cgImage:cg,size:NSSize(width:200,height:200));status="使用哔哩哔哩扫描二维码"
                for _ in 0..<60 {
                    try await Task.sleep(nanoseconds:2_000_000_000)
                    let poll=try await DesktopCatalog.shared.pollLogin(code.qrcodeKey,expectedAuth:auth)
                    try Task.checkCancellation()
                    switch poll{
                    case .confirmed: qrImage=nil;status="登录成功";return
                    case .expired: qrImage=nil;status="二维码已过期";return
                    case .waitingForConfirm: status="请在手机上确认"
                    case .waitingForScan: status="等待扫描"
                    case .unknown: qrImage=nil;status="登录未完成，请重试";return
                    }
                }
                qrImage=nil;status="二维码已超时"
            }catch{if !Task.isCancelled{qrImage=nil;status=error.localizedDescription}}
        }
    }
}
struct AccountSettings:View {
    @ObservedObject private var account=DesktopCatalog.shared.account
    @StateObject private var login=MacLoginState()
    var body:some View {
        VStack(spacing:12) {
            if let error=account.credentialStorageError{
                Text(error).foregroundStyle(.secondary)
                Button("重试凭据存储"){
                    account.retryCredentialStorage()
                    login.status=account.credentialStorageError ?? "凭据存储已恢复"
                }
            }
            if let user=account.user,user.isLogin==true{
                Label(user.uname ?? (user.mid.map { "已登录（MID \($0)）" } ?? "已登录"),systemImage:"person.crop.circle.fill")
                Button("退出登录"){do{try account.logout();login.status="已退出"}catch{login.status=error.localizedDescription}}
            }else{
                if let image=login.qrImage{Image(nsImage:image).interpolation(.none).frame(width:200,height:200)}
                Button("二维码登录"){login.login()}.disabled(login.running || account.credentialStorageError != nil)
                if login.running{Button("取消"){login.stop()}}
            }
            Text(login.status).font(.caption).foregroundStyle(.secondary)
            Text("登录信息持久保存在当前用户的 macOS 登录钥匙串（隔离命名空间、不同步 iCloud、不读取浏览器或 iOS 凭据）。").font(.caption).foregroundStyle(.secondary)
        }.padding(20).onDisappear{login.stop()}
    }
}

struct DesktopGlassControls:ViewModifier {
    func body(content:Content)->some View{
        if #available(macOS 26,*) {content.buttonStyle(.glass)}
        else{content.buttonStyle(.bordered)}
    }
}

private struct MacSelectionPillButtonStyle: ButtonStyle {
    let selected: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func makeBody(configuration: Configuration) -> some View {
        let isDark = colorScheme == .dark
        let selectedFill: Color = isDark ? .white : Color(white: 0.10)
        let selectedText: Color = isDark ? .black : .white
        let unselectedFill: Color = (reduceTransparency || contrast == .increased)
            ? Color.secondary.opacity(0.22)
            : Color.secondary.opacity(0.14)
        configuration.label
            .font(.callout.weight(selected ? .semibold : .regular))
            .foregroundStyle(selected ? selectedText : .primary)
            .padding(.horizontal, 12)
            .frame(height: 30)
            .background(selected ? selectedFill : unselectedFill, in: Capsule())
            .opacity(configuration.isPressed ? 0.78 : 1.0)
            .contentShape(Capsule())
    }
}

struct MacEpisodeListSelection {
    struct CollectionEntry: Equatable, Sendable {
        let item: VideoItem
        let title: String
    }

    static func collectionHeaderTitle(for season: UgcSeason) -> String {
        season.displayTitle.map { "合集 · \($0)" } ?? "合集"
    }

    static func playableCollectionEntries(from season: UgcSeason?) -> [CollectionEntry] {
        guard let season else { return [] }
        return season.episodes.enumerated().compactMap { index, episode in
            guard episode.isPlayable, let item = episode.videoItem(in: season) else { return nil }
            let title = episode.displayTitle.isEmpty ? "第 \(index + 1) 集" : episode.displayTitle
            return CollectionEntry(item: item, title: title)
        }
    }

    static func multiPageItems(from pages: [VideoPage]?) -> [VideoPage] {
        guard let pages, pages.count > 1 else { return [] }
        return pages
    }

    static func pageTitle(_ page: VideoPage) -> String {
        page.part?.trimmedNil ?? "第 \(page.page ?? 1) 集"
    }

    static func isCollectionSelected(episodeBVID: String, currentBVID: String) -> Bool {
        episodeBVID == currentBVID
    }

    static func isPageSelected(pageCID: Int, currentCID: Int?) -> Bool {
        pageCID == currentCID
    }
}

private struct MacCollapsibleDescription: View {
    private static let toggleURL = URL(string: "cilicili://description-toggle")!
    private static let maxCollapsedLines = 3
    let text: String
    @Binding var isExpanded: Bool
    @AppStorage(CiliDetailPreferenceStorage.expandDescription) private var alwaysExpanded = false
    private var typography = MacReadingTypography()
    @State private var containerWidth: CGFloat = 0

    private var collapsedSnippet: (text: String, isTruncated: Bool) {
        let width = containerWidth > 40 ? containerWidth : 360
        let font = NSFont.systemFont(ofSize: typography.pointSizes.pointSize(for: .videoDetailBody))
        let attr = NSAttributedString(string: text, attributes: [.font: font])
        let typesetter = CTTypesetterCreateWithAttributedString(attr)
        let length = attr.length
        var startIndex = 0
        var lineIndex = 0
        let suffixReserve: CGFloat = {
            let suffix = NSAttributedString(
                string: "… 展开",
                attributes: [.font: NSFont.systemFont(ofSize: font.pointSize, weight: .medium)])
            return ceil(CTLineGetTypographicBounds(CTLineCreateWithAttributedString(suffix), nil, nil, nil)) + 6
        }()
        while startIndex < length && lineIndex < Self.maxCollapsedLines {
            let isLastLine = (lineIndex == Self.maxCollapsedLines - 1)
            let available = isLastLine ? max(40, width - suffixReserve) : width
            let count = CTTypesetterSuggestLineBreak(typesetter, startIndex, Double(available))
            if count <= 0 { break }
            if isLastLine && startIndex + count < length {
                let ns = text as NSString
                let end = min(startIndex + count, ns.length)
                let slice = ns.substring(to: end).trimmingCharacters(in: .whitespacesAndNewlines)
                return (slice, true)
            }
            startIndex += count
            lineIndex += 1
        }
        if startIndex < length {
            let ns = text as NSString
            let slice = ns.substring(to: min(startIndex, ns.length)).trimmingCharacters(in: .whitespacesAndNewlines)
            return (slice, true)
        }
        return (text, false)
    }

    private func inlineText(body: String, toggleLabel: String?) -> AttributedString {
        var result = AttributedString(body)
        result.font = typography.font(.videoDetailBody)
        result.foregroundColor = .primary
        if let toggleLabel {
            var toggle = AttributedString(toggleLabel)
            toggle.link = Self.toggleURL
            toggle.font = typography.font(.videoDetailBody, weight: .medium)
            toggle.foregroundColor = .secondary
            result.append(toggle)
        }
        return result
    }

    var body: some View {
        let preview = alwaysExpanded ? (text: text, isTruncated: false) : collapsedSnippet
        Group {
            if alwaysExpanded || !preview.isTruncated {
                Text(text)
                    .font(typography.font(.videoDetailBody))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if isExpanded {
                Text(inlineText(body: text, toggleLabel: " 收起"))
                    .tint(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAction(named: "收起简介") { isExpanded = false }
            } else {
                Text(inlineText(body: preview.text + "… ", toggleLabel: "展开"))
                    .tint(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAction(named: "展开简介") { isExpanded = true }
            }
        }
        .environment(\.openURL, OpenURLAction { url in
            guard url == Self.toggleURL else { return .systemAction }
            isExpanded.toggle()
            return .handled
        })
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { _, width in
            if abs(containerWidth - width) > 1 { containerWidth = width }
        }
    }
}

private struct MacDynamicFeedCard: View {
    let item: DynamicFeedItem
    let onOpenVideo: (Movie) -> Void
    let onOpenComments: (MacCommentTarget) -> Void
    var onPressVideo: ((Movie) -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                if let face = item.author?.face, let url = URL(string: face.normalizedBiliURL()), url.scheme == "https" {
                    MacPublicMediaImage(url: url, pixelLimit: 96) { phase in
                        if let image = phase.image { image.resizable().scaledToFill() }
                        else { Circle().fill(.quaternary) }
                    }.frame(width: 28, height: 28).clipShape(Circle())
                } else {
                    Image(systemName: "person.crop.circle")
                        .font(.system(size: 24)).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.author?.name ?? "UP 主")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    if let pubTime = item.author?.pubTime, !pubTime.isEmpty {
                        Text(pubTime).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            if let article = item.article { articleBody(article, showsCover: item.imageItems.isEmpty) }
            if let text = item.displayText?.trimmedNil, text != item.article?.summary, text != item.article?.title {
                Text(text).font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            if !item.imageItems.isEmpty {
                dynamicImages(item.imageItems)
            }
            otherMedia(pgc: item.pgc, live: item.live, paid: item.paidContent)
            if item.isForward && (item.original == nil || item.original?.visible == false) {
                DynamicForwardUnavailableView()
            }
            if let video = item.archive?.asVideoItem(author: item.author), DesktopCatalog.watchPage(Movie(video)) != nil {
                let movie = Movie(video)
                Button { onOpenVideo(movie) } label: {
                    DesktopFeedCard(movie: movie)
                }
                .buttonStyle(MacStartupIntentButtonStyle { onPressVideo?(movie) })
                .accessibilityLabel(video.title)
            }
            if let original = item.original, original.visible != false {
                VStack(alignment: .leading, spacing: 8) {
                    if let origAuthor = original.author?.name, !origAuthor.isEmpty {
                        Text(origAuthor).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    }
                    if let article = original.article { articleBody(article, showsCover: original.imageItems.isEmpty) }
                    if let origText = original.displayText?.trimmedNil, origText != original.article?.summary, origText != original.article?.title {
                        Text(origText).font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !original.imageItems.isEmpty {
                        dynamicImages(original.imageItems)
                    }
                    otherMedia(pgc: original.pgc, live: original.live, paid: original.paidContent)
                    if let origVideo = original.archive?.asVideoItem(author: original.author),
                       DesktopCatalog.watchPage(Movie(origVideo)) != nil
                    {
                        let origMovie = Movie(origVideo)
                        Button { onOpenVideo(origMovie) } label: {
                            DesktopFeedCard(movie: origMovie)
                        }
                        .buttonStyle(MacStartupIntentButtonStyle { onPressVideo?(origMovie) })
                        .accessibilityLabel(origVideo.title)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }
            if let target = MacCommentTarget.dynamic(item) {
                Button { onOpenComments(target) } label: {
                    Label(item.replyCount.map(DesktopFeedCard.count) ?? "评论", systemImage: "bubble")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("查看动态评论")
                .accessibilityValue(item.replyCount.map(String.init) ?? "")
                .accessibilityIdentifier("ui.mac.dynamic.openComments")
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder private func otherMedia(pgc: DynamicPGC?, live: DynamicLive?, paid: DynamicPaidContent?) -> some View {
        if let pgc {
            mediaSummary(title: pgc.title, subtitle: pgc.badgeText, cover: pgc.cover)
        } else if let live {
            mediaSummary(title: live.displayTitle, subtitle: live.areaName, cover: live.normalizedCoverURL)
        } else if let paid {
            mediaSummary(title: paid.title, subtitle: paid.subtitle ?? paid.badgeText, cover: paid.normalizedCoverURL)
        }
    }
    @ViewBuilder private func mediaSummary(title: String, subtitle: String?, cover: String?) -> some View {
        Text(title).font(.headline).lineLimit(2)
        if let subtitle, !subtitle.isEmpty { Text(subtitle).font(.subheadline).foregroundStyle(.secondary) }
        if let cover { dynamicImages([DynamicImageItem(url: cover, width: nil, height: nil, size: nil)]) }
    }
    private func dynamicImages(_ images: [DynamicImageItem]) -> some View {
        CommentImageButton(images: images, transitionScope: item.id)
    }
    @ViewBuilder private func articleBody(_ article: DynamicArticle, showsCover: Bool) -> some View {
        SharedArticlePreviewText(article: article)
        if showsCover, let cover = article.cover {
            dynamicImages([DynamicImageItem(url: cover, width: nil, height: nil, size: nil)])
        }
    }
}

private struct MacSettingsWindow: View {
    var body: some View {
        MacPreferencesPane(accountLibrary: false, state: nil)
            .frame(minWidth: 620, idealWidth: 840, minHeight: 420, idealHeight: 560)
    }
}
