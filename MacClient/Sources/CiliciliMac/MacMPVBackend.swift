import Foundation
import QuartzCore
import SwiftUI

nonisolated enum MacMPVSnapshotPolicy {
    static func pausedValue(audioGate: Bool, pausedIntent: Bool, actualPause: Bool?) -> Bool? {
        audioGate ? pausedIntent : actualPause
    }
}

nonisolated enum MacMPVRecoveryPolicy {
    static func classifyFailure(
        code: Int32,
        message: String = "",
        hasFileLoaded: Bool,
        didReportFirstFrame: Bool
    ) -> HLSBridgeFailureReason {
        MPVEndFileErrorCode.classifyEndFileError(
            code: code,
            message: message,
            hasFileLoaded: hasFileLoaded,
            didReportFirstFrame: didReportFirstFrame)
    }

    static func externalAudioExhaustedReason() -> HLSBridgeFailureReason {
        HLSBridgeFailureReason(
            layer: .stream,
            category: .externalAudioExhausted,
            statusCode: nil,
            urlHost: nil,
            rangeDescription: nil,
            underlyingDescription: DASHAudioRecovery.exhausted)
    }

    /// Always checks externalAudioRecoveryDecision first so 503 V4.1 audio exhaustion
    /// never penalizes the video variant/codec or requests a CDN refresh.
    static func recoveryDecision(
        message: String,
        reason: HLSBridgeFailureReason?,
        failedVariantID: String,
        selectedVariantID: String?,
        hasFallbackVariant: Bool,
        playURLIsLoading: Bool,
        recoveryAttemptCount: Int,
        maxRecoveryReloadAttempts: Int,
        isPlaybackInvalidatedForNavigation: Bool,
        hasPendingNavigationInterruption: Bool,
        canRequestBoundedPlayURLRefresh: Bool,
        coordinator: inout VideoDetailPlaybackRecoveryCoordinator
    ) -> VideoDetailPlaybackRecoveryDecision {
        if let audioDecision = VideoDetailPlaybackRecoveryCoordinator.externalAudioRecoveryDecision(
            message: message,
            reason: reason,
            failedVariantID: failedVariantID,
            selectedVariantID: selectedVariantID,
            isPlaybackInvalidatedForNavigation: isPlaybackInvalidatedForNavigation,
            canRequestBoundedPlayURLRefresh: canRequestBoundedPlayURLRefresh)
        {
            return audioDecision
        }
        return coordinator.receiveFailure(
            VideoDetailPlaybackRecoveryInput(
                source: .playerCallback,
                message: message,
                reason: reason,
                failedVariantID: failedVariantID,
                selectedVariantID: selectedVariantID,
                hasFallbackVariant: hasFallbackVariant,
                playURLIsLoading: playURLIsLoading,
                recoveryAttemptCount: recoveryAttemptCount,
                maxRecoveryReloadAttempts: maxRecoveryReloadAttempts,
                isPlaybackInvalidatedForNavigation: isPlaybackInvalidatedForNavigation,
                hasPendingNavigationInterruption: hasPendingNavigationInterruption))
    }

    static func selectSameRepresentationAlternate(
        for variant: PlayVariant,
        usesAutomaticCDNSelection: Bool,
        excludedURLs: Set<URL>,
        healthSummary: (String?) -> PlaybackCDNRouteHealthSummary
    ) -> PlayVariant? {
        SameRepresentationRouteCandidateSelector.selectAlternateVariant(
            for: variant,
            usesAutomaticCDNSelection: usesAutomaticCDNSelection,
            excludedURLs: excludedURLs,
            rankCandidates: { candidates in
                SameRepresentationRouteCandidateSelector.rankByReadOnlyHealth(
                    candidates, healthSummary: healthSummary)
            })
    }
}

/// Main-actor ownership is supplied by WindowState; no runtime or surface is
/// created by this value. A prepared object can only be consumed once, by
/// the matching attempt, while a real surface is attached.
nonisolated struct MacNativeSurfaceLaunchGate<Payload> {
    private var attempt: UUID?
    private var pending: Payload?
    private(set) var submitted = false

    mutating func begin(_ id: UUID) {
        clear()
        attempt = id
    }
    mutating func prepare(_ payload: Payload, for id: UUID) -> Bool {
        guard attempt == id, !submitted, pending == nil else { return false }
        pending = payload
        return true
    }
    mutating func take(for id: UUID, surfaceReady: Bool) -> Payload? {
        guard surfaceReady, attempt == id, !submitted, let payload = pending else { return nil }
        pending = nil
        submitted = true
        return payload
    }
    mutating func clear() {
        attempt = nil
        pending = nil
        submitted = false
    }
}

#if canImport(Libmpv)
import Libmpv

/// One request, one mpv_handle: events cannot be assigned to a subsequent media generation.
/// A single serial queue per window ensures the prior handle releases its surface before a new
/// handle touches that surface. The production route owner supplies validated URLs/headers.
nonisolated final class MacMPVBackend: @unchecked Sendable {
    enum Update: Sendable { case loaded, restart, advancing, qualifiedVideoAdvancing, ended, audioExhausted(Set<URL>), failed(Int32, HLSBridgeFailureReason), audioReady(String), audioTrying(String), audioFailed(String,String) }
    typealias Handler = @Sendable (UUID,Update) -> Void
    let queue = DispatchQueue(label:"cc.bili.mac.mpv",qos:.userInitiated)
    private var handle:OpaquePointer?
    final class SurfaceBox: @unchecked Sendable { let layer: CAMetalLayer; init(_ layer:CAMetalLayer){self.layer=layer} }
    private var surface:SurfaceBox?
    private var token:UnsafeMutableRawPointer?
    private var generation:UUID?
    private var handler:Handler?
    private var loadDeadline:DispatchWorkItem?
    private var expectedAudio:String?
    private var audioGate=false
    private var pausedIntent=false
    private var mediaPath:String?
    private var remainingAudio=[String]()
    private var audioLoadStart:DispatchTime?
    private var audioDeadline:DispatchTime?
    private var verifyDeadline:DispatchTime?
    private var pendingAudio:UInt64?
    private var nextAudioID:UInt64=1024
    private var audioTimer:DispatchWorkItem?
    private var audioRecoveryIsPrimary=false
    private var deferredInitialPrimary:String?
    private var backupProbeLease:MPVAudioStartupPrecheck.BackupProbeLease?
    private var initialExternalAudioPending=false
    private var initialPrimaryAbortRequested=false
    private var initialPrimaryCommandID:UInt64?
    private var outerAudioBudgetSeconds:TimeInterval=6.7
    private var failureURLs=Set<String>()
    private var attemptedAudioURLs=Set<String>()
    private var recoveryFailedAudioURLs=Set<URL>()
    private var lastAudioFailure:String?
    private var sawRestart=false
    private var reportedAdvancing=false
    private var startupVideoQualification=StartupDrawableQualification()
    private var observesStartupVideo=false
    private var startupFileLoaded=false
    private var drawableSize: CGSize?
    private var lastResizeSize = CGSize.zero
    private var resizeWork: DispatchWorkItem?
    private var cropRestoreWork: DispatchWorkItem?
    private var resizeCrop: ResizeCrop?
    /// Owned by `queue`; never reset, so it stays strictly above every per-handle C generation.
    private var speedGeneration = MPVSpeedGenerationState()

    private struct ResizeCrop {
        let size: CGSize
        let original: String
        let temporary: String
        let previousOutputCrop: CGRect?
    }

    private final class WakeBox: @unchecked Sendable {
        weak var owner:MacMPVBackend?
        private let lock=NSLock()
        private var pending=false
        init(_ owner:MacMPVBackend){self.owner=owner}
        func enqueue(){
            lock.lock()
            guard !pending else {lock.unlock();return}
            pending=true
            lock.unlock()
            guard let owner else {return}
            owner.queue.async {[self, weak owner] in
                lock.lock();pending=false;lock.unlock()
                // An old token's queued callback cannot drain a later handle.
                guard let owner, let token=owner.token,
                      Unmanaged<WakeBox>.fromOpaque(token).takeUnretainedValue() === self else{return}
                owner.drain()
            }
        }
    }
    // A disappearing window normally calls stop(); this fallback releases any
    // orphaned handle off-main even if SwiftUI skips onDisappear during shutdown.
    private final class Orphan: @unchecked Sendable {
        let handle:OpaquePointer?
        let token:UnsafeMutableRawPointer?
        let surface:SurfaceBox?
        init(_ h:OpaquePointer?,_ t:UnsafeMutableRawPointer?,_ s:SurfaceBox?){handle=h;token=t;surface=s}
        func dispose(){
            if let handle{mpv_set_wakeup_callback(handle,nil,nil);mpv_terminate_destroy(handle)}
            if let token{Unmanaged<WakeBox>.fromOpaque(token).release()}
            if let surface{DispatchQueue.main.async{_ = surface}}
        }
    }
    deinit {
        loadDeadline?.cancel()
        resizeWork?.cancel()
        cropRestoreWork?.cancel()
        if handle != nil || token != nil {
            let orphan=Orphan(handle,token,surface)
            queue.async{orphan.dispose()}
        }
    }
    func start(url:URL, audioURL:URL? = nil, fallbackAudio:[URL]? = nil, deferredInitialPrimary:URL? = nil, backupProbeLease lease:MPVAudioStartupPrecheck.BackupProbeLease? = nil, outerAudioBudgetSeconds:TimeInterval = 6.7, declaredAudio:[URL] = [], resumeTime:Double=0, paused:Bool=false, restoreControls:(rate:Double,volume:Double)?=nil, forceHardwareDecode:Bool=true, relay:MPVStableVideoRangeRelay?=nil, layer:CAMetalLayer, drawableSize:CGSize?, generation:UUID, observeStartupVideo:Bool=false, callback:@escaping Handler){
        let box=SurfaceBox(layer)
        queue.async {[self,box] in
            destroy()
            self.generation=generation;self.handler=callback;self.observesStartupVideo=observeStartupVideo
            self.drawableSize = drawableSize
            lastResizeSize = drawableSize ?? .zero
            // Avoid MPVKit's patched insecure TLS default. GnuTLS needs an explicit CA file.
            let isLocal=url.isFileURL
            let ownedLoopback=relay?.authorizesLocalPlaybackURL(url)==true
            guard isLocal || ((ownedLoopback || BiliDeclaredMediaPolicy.acceptsRelay(url)) && FileManager.default.isReadableFile(atPath:"/etc/ssl/cert.pem"))
            else {lease?.dispose();callback(generation,.failed(-1,MacMPVRecoveryPolicy.classifyFailure(code:-1,message:"invalidMediaPolicy",hasFileLoaded:false,didReportFirstFrame:false)));return}
            let proposed=[audioURL,deferredInitialPrimary].compactMap{$0}+(fallbackAudio ?? [])
            guard proposed.allSatisfy({!isLocal && BiliDeclaredMediaPolicy.acceptsRelay($0) && declaredAudio.contains($0)}),(fallbackAudio==nil && deferredInitialPrimary==nil) || !proposed.isEmpty else{lease?.dispose();callback(generation,.failed(-1,MacMPVRecoveryPolicy.classifyFailure(code:-1,message:"invalidAudioPolicy",hasFileLoaded:false,didReportFirstFrame:false)));return}
            let hasDeferredPrimary=deferredInitialPrimary != nil
            self.deferredInitialPrimary=deferredInitialPrimary?.absoluteString
            self.backupProbeLease=lease
            self.outerAudioBudgetSeconds=outerAudioBudgetSeconds
            self.initialExternalAudioPending=hasDeferredPrimary
            self.initialPrimaryAbortRequested=false
            self.initialPrimaryCommandID=nil
            self.audioRecoveryIsPrimary=hasDeferredPrimary || audioURL != nil
            expectedAudio=deferredInitialPrimary?.absoluteString ?? audioURL?.absoluteString
            let expectedPrimary=expectedAudio
            remainingAudio=(fallbackAudio ?? []).map(\.absoluteString).filter{!hasDeferredPrimary || $0 != expectedPrimary}
            audioGate=fallbackAudio != nil || hasDeferredPrimary;pausedIntent=paused;mediaPath=isLocal ? url.path:url.absoluteString
            guard let mpv=mpv_create() else {callback(generation,.failed(-1,MacMPVRecoveryPolicy.classifyFailure(code:-1,message:"mpvCreateFailed",hasFileLoaded:false,didReportFirstFrame:false)));return}
            handle=mpv;self.surface=box
            var wid=Int64(Int(bitPattern:Unmanaged.passUnretained(box.layer).toOpaque()))
            let w=mpv_set_option(mpv,"wid",MPV_FORMAT_INT64,&wid)
            guard w>=0 else {fail(w);return}
            let required=[("config","no"),("vo","gpu-next"),("gpu-api","vulkan"),("gpu-context","moltenvk"),("hwdec",forceHardwareDecode ? "videotoolbox":"auto"),("ao","coreaudio"),("ytdl","no"),("load-scripts","no"),("input-default-bindings","no"),("input-vo-keyboard","no"),("osc","no"),("terminal","no"),("idle","yes"),("tls-verify","yes"),("pause",(paused || audioGate) ? "yes":"no")]
            for (k,v) in required {
                let status=mpv_set_option_string(mpv,k,v)
                guard status >= 0 else {fail(status);return}
            }
            if !isLocal {
                let status=mpv_set_option_string(mpv,"tls-ca-file","/etc/ssl/cert.pem")
                guard status >= 0 else {fail(status);return}
                let timeoutStatus=mpv_set_option_string(mpv,"network-timeout",MPVSharedHTTPPolicy.networkTimeoutOption)
                guard timeoutStatus >= 0 else {fail(timeoutStatus);return}
                let lavfOptStatus=MPVSharedCommands.setStringMap(mpv,name:"stream-lavf-o",entries:MPVSharedHTTPPolicy.weakNetworkStreamLavfOptionPairs(),asOption:true)
                guard lavfOptStatus >= 0 else {fail(lavfOptStatus);return}
            }
            let status=mpv_initialize(mpv)
            guard status >= 0 else {fail(status);return}
            // All MPV property/ABI writes require an initialized handle. Perform one
            // restoration before loadfile (never inside the required options loop).
            if let restore=restoreControls {
                guard restore.rate.isFinite,(0.5...3).contains(restore.rate),restore.volume.isFinite else {
                    fail(-4,message:"invalid restored controls");return
                }
                let rateStatus=applyRate(restore.rate,to:mpv)
                guard rateStatus>=0 else {fail(rateStatus,message:"cannot restore playback speed");return}
                let volumeStatus=mpv_set_property_string(mpv,"volume",String(min(100,max(0,restore.volume))))
                guard volumeStatus>=0 else {fail(volumeStatus,message:"cannot restore volume");return}
            }
            let wake=Unmanaged.passRetained(WakeBox(self)).toOpaque()
            token=wake
            mpv_set_wakeup_callback(mpv,{ctx in
                guard let ctx else{return};Unmanaged<WakeBox>.fromOpaque(ctx).takeUnretainedValue().enqueue()
            },wake)
            if !isLocal {
                let lavfPropStatus=MPVSharedCommands.setStringMap(mpv,name:"stream-lavf-o",entries:MPVSharedHTTPPolicy.weakNetworkStreamLavfOptionPairs())
                guard lavfPropStatus >= 0 else {fail(lavfPropStatus);return}
                let headers = BiliDeclaredMediaPolicy.mediaHeaders([:])
                let fields = headers.sorted{$0.key<$1.key}.map{"\($0.key): \($0.value)"}
                let rc=MPVSharedCommands.setStringArray(mpv,name:"http-header-fields",values:fields)
                guard rc >= 0 else {fail(rc);return}
            }
            if deferredInitialPrimary != nil {
                let rc=MPVSharedCommands.setStringArray(mpv,name:"audio-files",values:[]);guard rc>=0 else{fail(rc);return}
            }else if let expectedAudio {
                let rc=MPVSharedCommands.setStringArray(mpv,name:"audio-files",values:[expectedAudio]);guard rc>=0 else{fail(rc);return}
            }
            if audioGate {
                let obs=mpv_observe_property(mpv,2,"audio-params/samplerate",MPV_FORMAT_DOUBLE);guard obs>=0 else{fail(obs);return}
                MPVSharedCommands.observeAdditionalAudioReadiness(mpv)
            }
            // Retry a pending resize after a cache stall clears.
            mpv_observe_property(mpv, 4, "paused-for-cache", MPV_FORMAT_FLAG)
            // Diagnostic only: never fail playback if this observer is unavailable.
            if observesStartupVideo,mpv_observe_property(mpv,3,"time-pos",MPV_FORMAT_DOUBLE)<0{observesStartupVideo=false}
            if !isLocal,resumeTime.isFinite,resumeTime>0 {
                let rc=mpv_set_property_string(mpv,"start",String(resumeTime))
                guard rc>=0 else{fail(rc);return}
            }
            let arg=isLocal ? url.path : url.absoluteString
            if audioGate{audioLoadStart = .now()}
            let rc=MPVSharedCommands.runCommand(mpv,["loadfile",arg,"replace"],asyncID:1)
            guard rc>=0 else {fail(rc);return}
            if !hasDeferredPrimary,let expectedAudio { attemptedAudioURLs.insert(expectedAudio) }
            let deadline=DispatchWorkItem{[weak self] in
                guard let self,self.generation == generation,self.loadDeadline != nil else{return}
                if self.audioGate,(self.audioDeadline != nil || (self.startupFileLoaded && self.initialExternalAudioPending)){self.finishAudioExhausted(reason:"audioTimeout")}
                else {self.fail(-1)}
            }
            loadDeadline=deadline;queue.asyncAfter(deadline:.now()+20,execute:deadline)
        }
    }
    func drawableSizeChanged(_ size: CGSize?, expected generation: UUID) {
        queue.async { [weak self] in
            guard let self, self.generation == generation, self.drawableSize != size else { return }
            self.drawableSize = size
            self.resizeWork?.cancel()
            self.resizeWork = nil
            self.scheduleSurfaceResize()
        }
    }

    private func scheduleSurfaceResize() {
        guard startupFileLoaded, sawRestart, !audioGate,
              resizeWork == nil, resizeCrop == nil, let generation, let size = drawableSize,
              MPVSurfaceResizePolicy.needsDrawableReconfig(size, since: lastResizeSize)
        else { return }

        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == generation, self.drawableSize == size else { return }
            self.resizeWork = nil
            self.applySurfaceResize(size)
        }
        resizeWork = work
        queue.asyncAfter(deadline: .now() + .milliseconds(120), execute: work)
    }

    private func applySurfaceResize(_ size: CGSize) {
        guard let handle,
              stringProperty(handle, "idle-active") == "no",
              stringProperty(handle, "vo-configured") == "yes",
              stringProperty(handle, "current-tracks/video/selected") == "yes",
              !isWaitingForResizeFrame(handle),
              let width = stringProperty(handle, "video-out-params/w").flatMap(Int.init),
              let height = stringProperty(handle, "video-out-params/h").flatMap(Int.init),
              let original = stringProperty(handle, "video-crop"),
              let temporary = MPVSurfaceResizePolicy.temporaryCropOption(
                  videoWidth: width, videoHeight: height, original: original)
        else { return }

        let previousOutputCrop = outputCrop(handle)
        // mpv's crop change also refreshes the current frame while paused.
        guard mpv_set_property_string(handle, "video-crop", temporary) >= 0 else { return }
        resizeCrop = ResizeCrop(
            size: size, original: original, temporary: temporary, previousOutputCrop: previousOutputCrop)

        let generation = self.generation
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == generation, let handle = self.handle else { return }
            self.restoreResizeCrop(handle, didReconfigure: false)
        }
        cropRestoreWork = work
        queue.asyncAfter(deadline: .now() + .seconds(1), execute: work)
    }

    private func isWaitingForResizeFrame(_ handle: OpaquePointer) -> Bool {
        stringProperty(handle, "paused-for-cache") == "yes" || stringProperty(handle, "seeking") == "yes"
    }

    private func outputCrop(_ handle: OpaquePointer) -> CGRect? {
        guard let width = stringProperty(handle, "video-out-params/crop-w").flatMap(Int.init),
              let height = stringProperty(handle, "video-out-params/crop-h").flatMap(Int.init),
              let x = stringProperty(handle, "video-out-params/crop-x").flatMap(Int.init),
              let y = stringProperty(handle, "video-out-params/crop-y").flatMap(Int.init)
        else { return nil }
        return CGRect(x: x, y: y, width: width, height: height)
    }

    private func restoreResizeCrop(_ handle: OpaquePointer, didReconfigure: Bool) {
        guard let crop = resizeCrop else { return }
        cropRestoreWork?.cancel()
        cropRestoreWork = nil
        resizeCrop = nil
        // Leave a stalled resize pending for the next playback restart or cache recovery.
        if didReconfigure || !isWaitingForResizeFrame(handle) { lastResizeSize = crop.size }
        if stringProperty(handle, "video-crop") == crop.temporary {
            mpv_set_property_string(handle, "video-crop", crop.original)
        }
        scheduleSurfaceResize()
    }

    func command(_ args:[String]){
        queue.async{[self] in
            if args.first=="seek"{backupProbeLease?.dispose();backupProbeLease=nil;initialPrimaryAbortRequested=false}
            guard let handle else{return}
            // Same as iOS: a seek gates older speed commands without touching the audio route.
            if args.first=="seek"{MPVNativeSpeedABI.gate(handle,generation:&speedGeneration)}
            _ = MPVSharedCommands.runCommand(handle,args)
        }
    }
    /// Patched libmpv: cili_speed_cmd (generation-gated, continuous clock) + iOS framedrop policy.
    /// Stock MPVKit: unchanged raw `set speed`, no framedrop change.
    func setSpeed(_ rate:Double){
        queue.async{[self] in
            guard let handle else{return}
            applyRate(rate,to:handle)
        }
    }
    @discardableResult private func applyRate(_ rate:Double,to handle:OpaquePointer) -> Int32 {
        let result=MPVNativeSpeedABI.setSpeed(handle,rate:rate,generation:&speedGeneration)
        if result.capability == .patchedNonrefEquivV2,
           let mode=MPVFrameDropPolicy.mode(for:rate,speedStatus:result.status){
            _ = mpv_set_property_string(handle,"framedrop",mode)
        }
        return result.status
    }
    struct Controls:Sendable {
        let position,duration,speed,volume:Double?
        let paused:Bool?
        let voDrop,decDrop:Int64?
        let pausedForCache:Bool?
        let cacheBuffering,cacheDuration,avsyncMs,containerFps,estimatedVfFps:Double?
        let hwdecCurrent:String?
        let nonref:MPVNonrefDebugSnapshot
    }
    func readControls(expected:UUID,callback:@escaping @Sendable(UUID,Controls?)->Void){
        queue.async{[self] in
            guard generation==expected,let handle else{callback(expected,nil);return}
            func number(_ key:String)->Double?{var value:Double=0;return mpv_get_property(handle,key,MPV_FORMAT_DOUBLE,&value)>=0 && value.isFinite ? value:nil}
            func integer(_ key:String)->Int64?{var value:Int64=0;return mpv_get_property(handle,key,MPV_FORMAT_INT64,&value)>=0 ? value:nil}
            func flag(_ key:String)->Bool?{var value:Int32=0;return mpv_get_property(handle,key,MPV_FORMAT_FLAG,&value)>=0 ? value != 0:nil}
            let avsyncMs=number("avsync").map{$0*1000}
            let hwdec=stringProperty(handle,"hwdec-current")
            callback(expected,.init(
                position:number("time-pos"),duration:number("duration"),speed:number("speed"),volume:number("volume"),paused:flag("pause"),
                voDrop:integer("frame-drop-count"),decDrop:integer("decoder-frame-drop-count"),pausedForCache:flag("paused-for-cache"),
                cacheBuffering:number("cache-buffering-state"),cacheDuration:number("demuxer-cache-duration"),
                avsyncMs:avsyncMs,containerFps:number("container-fps"),estimatedVfFps:number("estimated-vf-fps"),hwdecCurrent:hwdec,
                nonref:MPVNativeSpeedABI.nonrefDebugState(handle)))
        }
    }
    func stop(){queue.async{[self] in destroy()}}
    func snapshotAndStop(_ callback:@escaping @Sendable(Double?,Double?)->Void){
        snapshotStateAndStop{pos,duration,_ in callback(pos,duration)}
    }
    nonisolated static func snapshotPausedValue(audioGate:Bool,pausedIntent:Bool,actualPause:Bool?)->Bool?{
        MacMPVSnapshotPolicy.pausedValue(audioGate:audioGate,pausedIntent:pausedIntent,actualPause:actualPause)
    }
    func snapshotStateAndStop(_ callback:@escaping @Sendable(Double?,Double?,Bool?)->Void){
        queue.async{[self] in
            var pos:Double=0,duration:Double=0,pauseFlag:Int32=0
            let p=handle.map{mpv_get_property($0,"time-pos",MPV_FORMAT_DOUBLE,&pos)>=0} ?? false
            let d=handle.map{mpv_get_property($0,"duration",MPV_FORMAT_DOUBLE,&duration)>=0} ?? false
            let q=handle.map{mpv_get_property($0,"pause",MPV_FORMAT_FLAG,&pauseFlag)>=0} ?? false
            // Preserve user's paused intent while audioGate temporarily holds mpv paused=yes.
            let pausedValue=Self.snapshotPausedValue(audioGate:audioGate,pausedIntent:pausedIntent,actualPause:q ? pauseFlag != 0 : nil)
            destroy();callback(p && pos.isFinite ? pos:nil,d && duration.isFinite ? duration:nil,pausedValue)
        }
    }
    private func fail(_ code:Int32,message:String=""){
        let resolvedMessage = message.isEmpty ? (mpv_error_string(code).map{String(cString:$0)} ?? "libmpv error (\(code))") : message
        let reason = MacMPVRecoveryPolicy.classifyFailure(
            code:code,
            message:resolvedMessage,
            hasFileLoaded:startupFileLoaded,
            didReportFirstFrame:reportedAdvancing)
        if let generation,let handler{handler(generation,.failed(code,reason))};destroy()
    }
    private func stringProperty(_ h:OpaquePointer,_ name:String)->String?{guard let p=mpv_get_property_string(h,name) else{return nil};defer{mpv_free(p)};return String(cString:p)}
    private func host(_ raw:String?)->String?{raw.flatMap{URL(string:$0)?.host?.lowercased()}}
    private func noteAudioFailure(_ raw:String?,reason:String){
        guard let raw else{return}
        if MacAudioRefreshFailureEvidence.nativeAttemptFailed(raw,attempted:attemptedAudioURLs,reason:reason),let url=URL(string:raw){recoveryFailedAudioURLs.insert(url)}
        guard failureURLs.insert(raw).inserted,let host=host(raw),let generation,let handler else{return};handler(generation,.audioFailed(host,reason))
    }
    private func finishAudioExhausted(reason:String){
        noteAudioFailure(expectedAudio,reason:reason);if let h=handle{_ = mpv_set_property_string(h,"pause","yes")}
        if let generation,let handler{handler(generation,.audioExhausted(recoveryFailedAudioURLs))};destroy()
    }
    private func promoteVerifiedBackupIfAvailable(){
        guard let verified=backupProbeLease?.verifiedBackupIfCurrent(),verified != expectedAudio else{return}
        remainingAudio.removeAll{$0==verified}
        remainingAudio.insert(verified,at:0)
    }
    private func armAudioDeadlineIfNeeded(now:DispatchTime,deferredStageFloor:DispatchTime?=nil){
        guard audioDeadline==nil else{return}
        let base=audioLoadStart ?? now
        let target=base+MPVAudioRecoveryTiming.totalFromLoad
        let minGrace=now+MPVAudioRecoveryTiming.minimumPostFileLoadedGrace(hasBackup:!remainingAudio.isEmpty)
        if let deferredStageFloor{
            let outerCap=base+outerAudioBudgetSeconds
            audioDeadline=max(min(max(target,minGrace),outerCap),deferredStageFloor)
        }else{
            audioDeadline=max(target,minGrace)
        }
    }
    private func checkAudio(_ h:OpaquePointer){
        guard audioGate,let deadline=audioDeadline else{return};let now=DispatchTime.now()
        guard now<deadline else{finishAudioExhausted(reason:lastAudioFailure ?? "timeout");return}
        guard pendingAudio==nil,stringProperty(h,"path")==mediaPath else{scheduleAudioCheck();return}
        if let expectedAudio,MPVSharedCommands.externalAudioIsReady(h,expected:expectedAudio){
            audioGate=false;audioTimer?.cancel();audioTimer=nil;backupProbeLease?.dispose();backupProbeLease=nil
            if let host=host(expectedAudio),let generation,let handler{handler(generation,.audioReady(host))}
            _=mpv_set_property_string(h,"pause",pausedIntent ? "yes":"no");reportReadyIfPossible(h)
            scheduleSurfaceResize()
            return
        }
        if let verifyDeadline,now<verifyDeadline{scheduleAudioCheck();return}
        let reason=lastAudioFailure ?? (stringProperty(h,"current-tracks/audio/selected")=="yes" ? "noSampleRate":"noTrack")
        noteAudioFailure(expectedAudio,reason:reason);lastAudioFailure=nil
        promoteVerifiedBackupIfAvailable()
        if let next=MPVSharedCommands.attachNextAudio(h,candidates:&remainingAudio,nextID:&nextAudioID,onSubmitFailure:{url,rc in attemptedAudioURLs.insert(url);noteAudioFailure(url,reason:"err=\(rc)")}){
            backupProbeLease?.dispose();backupProbeLease=nil
            attemptedAudioURLs.insert(next.url);expectedAudio=next.url;pendingAudio=next.id;verifyDeadline=nil;audioRecoveryIsPrimary=false
            if let host=host(next.url),let generation,let handler{handler(generation,.audioTrying(host))}
            let id=next.id,epoch=generation
            queue.asyncAfter(deadline:.now()+MPVAudioRecoveryTiming.attachCommandTimeout){[weak self] in
                guard let self,self.generation==epoch,self.pendingAudio==id,let h=self.handle else{return}
                self.lastAudioFailure="timeout";self.noteAudioFailure(self.expectedAudio,reason:"timeout");mpv_abort_async_command(h,id)
            };scheduleAudioCheck();return
        }
        finishAudioExhausted(reason:reason)
    }
    private func scheduleAudioCheck(){
        audioTimer?.cancel();audioTimer=nil
        guard audioGate,let deadline=audioDeadline else{return};let epoch=generation
        let when=pendingAudio==nil ? min(verifyDeadline ?? deadline,deadline):deadline
        let job=DispatchWorkItem{[weak self] in guard let self,self.generation==epoch,let h=self.handle else{return};self.audioTimer=nil;self.checkAudio(h)}
        audioTimer=job;queue.asyncAfter(deadline:max(when,.now() + .milliseconds(5)),execute:job)
    }
    private func drain(){
        guard let h=handle else{return}
        while let ptr=mpv_wait_event(h,0){
            let event=ptr.pointee
            if event.event_id==MPV_EVENT_NONE{return}
            if event.event_id==MPV_EVENT_COMMAND_REPLY{
                if event.reply_userdata==1,event.error<0{fail(event.error);return}
                if let pendingAudio,event.reply_userdata==pendingAudio{
                    let wasInitialPrimary=(initialPrimaryCommandID==pendingAudio)
                    self.pendingAudio=nil;self.initialPrimaryCommandID=nil
                    if wasInitialPrimary{
                        initialExternalAudioPending=false
                        let didAbort=initialPrimaryAbortRequested
                        let now=DispatchTime.now()
                        let stageFloor:DispatchTime
                        if event.error<0{
                            let reason=didAbort ? "timeout":"err=\(event.error)"
                            initialPrimaryAbortRequested=false;lastAudioFailure=reason
                            noteAudioFailure(expectedAudio,reason:reason)
                            promoteVerifiedBackupIfAvailable();backupProbeLease?.dispose();backupProbeLease=nil
                            verifyDeadline=nil
                            stageFloor=(didAbort || !remainingAudio.isEmpty) ? (now+MPVAudioRecoveryTiming.attachCommandTimeout+MPVAudioRecoveryTiming.backupVerification):now
                        }else{
                            initialPrimaryAbortRequested=false;lastAudioFailure=nil;audioRecoveryIsPrimary=true
                            verifyDeadline=now+MPVAudioRecoveryTiming.primaryVerification
                            stageFloor=now+MPVAudioRecoveryTiming.primaryVerification
                        }
                        armAudioDeadlineIfNeeded(now:now,deferredStageFloor:stageFloor)
                    }else if event.error<0{let reason=lastAudioFailure ?? "err=\(event.error)";lastAudioFailure=reason;noteAudioFailure(expectedAudio,reason:reason);verifyDeadline=nil}
                    else{lastAudioFailure=nil;verifyDeadline = .now()+MPVAudioRecoveryTiming.backupVerification}
                    checkAudio(h);if handle==nil{return}
                    if audioGate{scheduleAudioCheck()}
                }
            }else if event.event_id==MPV_EVENT_FILE_LOADED{
                startupFileLoaded=true
                if let generation,let handler{handler(generation,.loaded)}
                if audioGate,let deferredPrimary=deferredInitialPrimary,initialExternalAudioPending,initialPrimaryCommandID==nil{
                    self.deferredInitialPrimary=nil
                    nextAudioID &+= 1;let id=nextAudioID
                    attemptedAudioURLs.insert(deferredPrimary)
                    let rc=MPVSharedCommands.runCommand(h,["audio-add",deferredPrimary,"select"],asyncID:id)
                    if rc<0{
                        noteAudioFailure(deferredPrimary,reason:"err=\(rc)");lastAudioFailure="err=\(rc)"
                        initialExternalAudioPending=false
                        promoteVerifiedBackupIfAvailable();backupProbeLease?.dispose();backupProbeLease=nil
                        let now=DispatchTime.now()
                        let stageFloor = !remainingAudio.isEmpty ? (now+MPVAudioRecoveryTiming.attachCommandTimeout+MPVAudioRecoveryTiming.backupVerification):now
                        armAudioDeadlineIfNeeded(now:now,deferredStageFloor:stageFloor)
                        checkAudio(h);if handle==nil{return}
                        if audioGate{scheduleAudioCheck()}
                    }else{
                        pendingAudio=id;initialPrimaryCommandID=id;audioRecoveryIsPrimary=true;audioDeadline=nil
                        let epoch=generation,lease=backupProbeLease
                        queue.asyncAfter(deadline:.now()+MPVAudioRecoveryTiming.attachCommandTimeout){[weak self] in
                            guard let self,self.generation==epoch,self.pendingAudio==id,self.initialExternalAudioPending,let h=self.handle else{return}
                            guard let verifiedBackup=lease?.verifiedBackupIfCurrent(),verifiedBackup != self.expectedAudio else{return}
                            // Do NOT call noteAudioFailure yet; COMMAND_REPLY decides whether rc < 0 or rc >= 0 won.
                            self.initialPrimaryAbortRequested=true
                            self.remainingAudio.removeAll{$0==verifiedBackup}
                            self.remainingAudio.insert(verifiedBackup,at:0)
                            let now=DispatchTime.now()
                            self.armAudioDeadlineIfNeeded(now:now,deferredStageFloor:now+MPVAudioRecoveryTiming.attachCommandTimeout+MPVAudioRecoveryTiming.backupVerification)
                            mpv_abort_async_command(h,id)
                            self.scheduleAudioCheck()
                        }
                    }
                }else if audioGate,!initialExternalAudioPending,audioDeadline==nil{
                    let now=DispatchTime.now();armAudioDeadlineIfNeeded(now:now)
                    if stringProperty(h,"current-tracks/audio/selected")=="yes"{verifyDeadline=now+MPVAudioRecoveryTiming.primaryVerification}else{lastAudioFailure="noTrack"}
                    checkAudio(h);if handle==nil{return}
                }
                scheduleSurfaceResize()
            }else if event.event_id==MPV_EVENT_PLAYBACK_RESTART{
                if !sawRestart,let generation,let handler{handler(generation,.restart)};sawRestart=true;checkAudio(h);if handle==nil{return};reportReadyIfPossible(h)
                scheduleSurfaceResize()
            }else if event.event_id==MPV_EVENT_VIDEO_RECONFIG{
                // Wait for the VO to consume the temporary crop before restoring it.
                if let crop = resizeCrop, outputCrop(h) != crop.previousOutputCrop {
                    restoreResizeCrop(h, didReconfigure: true)
                } else {
                    scheduleSurfaceResize()
                }
            }else if event.event_id==MPV_EVENT_PROPERTY_CHANGE,event.reply_userdata==4{
                scheduleSurfaceResize()
            }else if MPVAudioReadinessObserver.shouldWake(
                propertyID:event.event_id==MPV_EVENT_PROPERTY_CHANGE ? event.reply_userdata:nil,
                audioReconfigured:event.event_id==MPV_EVENT_AUDIO_RECONFIG,
                active:audioGate && audioDeadline != nil && generation != nil,
                fileLoaded:startupFileLoaded,attachPending:pendingAudio != nil){
                checkAudio(h);if handle==nil{return};reportReadyIfPossible(h)
            }else if event.event_id==MPV_EVENT_PROPERTY_CHANGE,event.reply_userdata==2{
                checkAudio(h);if handle==nil{return};reportReadyIfPossible(h)
            }else if event.event_id==MPV_EVENT_PROPERTY_CHANGE,event.reply_userdata==3,observesStartupVideo{
                if let raw=event.data?.assumingMemoryBound(to:mpv_event_property.self).pointee,
                   raw.format==MPV_FORMAT_DOUBLE,let value=raw.data{
                    let pos=value.assumingMemoryBound(to:Double.self).pointee
                    let videoReady=startupFileLoaded && sawRestart && reportedAdvancing && !audioGate && !pausedIntent
                        && stringProperty(h,"current-tracks/video/selected")=="yes"
                        && (Int(stringProperty(h,"video-params/w") ?? "") ?? 0)>1
                        && (Int(stringProperty(h,"video-params/h") ?? "") ?? 0)>1
                        && stringProperty(h,"pause")=="no" && stringProperty(h,"seeking")=="no"
                    if startupVideoQualification.observe(position:pos,videoReady:videoReady,at:CACurrentMediaTime()){
                        observesStartupVideo=false;mpv_unobserve_property(h,3)
                        if let generation,let handler{handler(generation,.qualifiedVideoAdvancing)}
                    }
                }
            }else if event.event_id==MPV_EVENT_END_FILE{
                let e=event.data?.assumingMemoryBound(to:mpv_event_end_file.self).pointee
                if let e,e.reason==MPV_END_FILE_REASON_ERROR{
                    let message = mpv_error_string(e.error).map{String(cString:$0)} ?? "libmpv error (\(e.error))"
                    fail(e.error,message:message);return
                }
                if audioGate{finishAudioExhausted(reason:"endBeforeAudioReady");return}
                if let generation,let handler{handler(generation,.ended)};destroy();return
            }else if event.event_id==MPV_EVENT_SHUTDOWN{fail(-1,message:"mpvShutdown");return}
        }
    }
    private func reportReadyIfPossible(_ h:OpaquePointer){
        guard sawRestart,!reportedAdvancing,!audioGate else{return}
        reportedAdvancing=true;loadDeadline?.cancel();loadDeadline=nil
        if let generation,let handler{handler(generation,.advancing)}
    }
    private func destroy(){
        resizeWork?.cancel()
        resizeWork = nil
        cropRestoreWork?.cancel()
        cropRestoreWork = nil
        resizeCrop = nil
        drawableSize = nil
        lastResizeSize = .zero
        loadDeadline?.cancel();loadDeadline=nil;audioTimer?.cancel();audioTimer=nil
        if let handle,let pendingAudio{mpv_abort_async_command(handle,pendingAudio)}
        backupProbeLease?.dispose();backupProbeLease=nil
        generation=nil;handler=nil;expectedAudio=nil;sawRestart=false;reportedAdvancing=false;observesStartupVideo=false;startupFileLoaded=false;startupVideoQualification=StartupDrawableQualification();audioGate=false;pausedIntent=false;mediaPath=nil;remainingAudio=[];audioLoadStart=nil;audioDeadline=nil;verifyDeadline=nil;pendingAudio=nil;audioRecoveryIsPrimary=false;deferredInitialPrimary=nil;initialExternalAudioPending=false;initialPrimaryAbortRequested=false;initialPrimaryCommandID=nil;failureURLs=[];attemptedAudioURLs=[];recoveryFailedAudioURLs=[];lastAudioFailure=nil
        if let h=handle{
            mpv_set_wakeup_callback(h,nil,nil)
            handle=nil
            mpv_terminate_destroy(h)
        }
        if let token{Unmanaged<WakeBox>.fromOpaque(token).release();self.token=nil}
        // Release layer on main after mpv teardown; no synchronous main dispatch.
        if let surface{self.surface=nil;DispatchQueue.main.async{_ = surface}}
    }
}
#endif
