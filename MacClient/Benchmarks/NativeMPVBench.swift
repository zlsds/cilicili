import Foundation
import CryptoKit
import Libmpv

/// Actual linked libmpv software render to a caller-owned buffer. Never creates a
/// window, accesses an account, or emits sound. NOT the app's Metal presented TTFF.
private enum BenchError: Error { case invalidFixture, invalidOption, mpv(Int32) }
private struct Sample: Codable {
    let codec, hwdecRequested, audioMode: String
    let run: Int
    var initMs, loadSubmitMs, fileLoadedMs, restartMs, firstRenderedMs, audioDecodedReadyMs: Double?
    var hwdecCurrent, videoCodec, outcome: String?
    var contentSHA: String?
    var mpvError: Int32?
}
private struct Group: Codable {
    let codec, hwdecRequested, audioMode: String
    let total, measured, failures: Int
    let firstInvocationMs, repeatP50Ms, repeatP95Ms: Double?
}
private enum NativeFirstFrameBench {
    static let width=640, height=360
    static func now()->UInt64{DispatchTime.now().uptimeNanoseconds}
    static func ms(_ origin:UInt64)->Double{Double(now()-origin)/1e6}
    static func sha(_ data:Data)->String{SHA256.hash(data:data).map{String(format:"%02x",$0)}.joined()}
    static func fixture(_ dir:URL,_ name:String)throws->URL{
        let root=dir.resolvingSymlinksInPath();let file=root.appendingPathComponent(name).resolvingSymlinksInPath()
        guard file.deletingLastPathComponent()==root,let bytes=(try file.resourceValues(forKeys:[.fileSizeKey])).fileSize,bytes>0,bytes<=4*1024*1024 else{throw BenchError.invalidFixture}
        return file
    }
    static func property(_ h:OpaquePointer,_ name:String)->String?{
        guard let p=mpv_get_property_string(h,name) else{return nil};defer{mpv_free(p)};return String(cString:p)
    }
    static func makeRenderer(_ h:OpaquePointer)throws->OpaquePointer{
        var context:OpaquePointer?
        let status="sw".withCString{api in
            var params=[mpv_render_param(type:MPV_RENDER_PARAM_API_TYPE,data:UnsafeMutableRawPointer(mutating:api)),mpv_render_param(type:MPV_RENDER_PARAM_INVALID,data:nil)]
            return mpv_render_context_create(&context,h,&params)
        }
        guard status>=0,let context else{throw BenchError.mpv(status)};return context
    }
    static func render(_ context:OpaquePointer,_ pixels:UnsafeMutableRawPointer,stride:Int)->Int32{
        var size:[Int32]=[Int32(width),Int32(height)];var rowBytes=stride
        var block:Int32=0 // Don't wait on a display/vsync which doesn't exist.
        return size.withUnsafeMutableBufferPointer{sizePtr in
            withUnsafeMutablePointer(to:&rowBytes){stridePtr in
                withUnsafeMutablePointer(to:&block){blockPtr in
                    "rgb0".withCString{format in
                        var params=[mpv_render_param(type:MPV_RENDER_PARAM_SW_SIZE,data:UnsafeMutableRawPointer(sizePtr.baseAddress!)),
                            mpv_render_param(type:MPV_RENDER_PARAM_SW_FORMAT,data:UnsafeMutableRawPointer(mutating:format)),
                            mpv_render_param(type:MPV_RENDER_PARAM_SW_STRIDE,data:UnsafeMutableRawPointer(stridePtr)),
                            mpv_render_param(type:MPV_RENDER_PARAM_SW_POINTER,data:pixels),
                            mpv_render_param(type:MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME,data:UnsafeMutableRawPointer(blockPtr)),
                            mpv_render_param(type:MPV_RENDER_PARAM_INVALID,data:nil)]
                        return mpv_render_context_render(context,&params)
                    }
                }
            }
        }
    }
    static func sampledColorEvidence(_ pixels:UnsafeMutableRawPointer,stride:Int)->Bool{
        // fixture is deliberately multi-color. Ignore the uninitialized alpha/padding byte.
        let bytes=pixels.assumingMemoryBound(to:UInt8.self);var colors=Set<UInt32>()
        for y in Swift.stride(from:height/8,to:height,by:height/8){for x in Swift.stride(from:width/8,to:width,by:width/8){
            let i=y*stride+x*4;colors.insert(UInt32(bytes[i])<<16 | UInt32(bytes[i+1])<<8 | UInt32(bytes[i+2]))
        }}
        return colors.count>=4
    }
    static func sample(video:URL,audio:URL?,codec:String,hw:String,run:Int)->Sample{
        let origin=now();var result=Sample(codec:codec,hwdecRequested:hw,audioMode:audio==nil ? "video-only":"external-aac",run:run)
        result.outcome="failure"
        guard let h=mpv_create() else{return result}
        defer{mpv_terminate_destroy(h)}
        // Same playback command/credential-free configuration as MacMPVBackend; the only
        // intentional deviations are headless vo=libmpv/software render and ao=null.
        for (k,v) in [("config","no"),("vo","libmpv"),("ao","null"),("hwdec",hw),("ytdl","no"),("load-scripts","no"),("input-default-bindings","no"),("input-vo-keyboard","no"),("osc","no"),("terminal","no"),("idle","yes"),("tls-verify","yes"),("pause","no"),("audio-display","no"),("sub-auto","no"),("audio-file-auto","no")]{
            let rc=mpv_set_option_string(h,k,v);guard rc>=0 else{result.mpvError=rc;result.outcome="option-failure:"+k;return result}
        }
        let initialized=mpv_initialize(h);guard initialized>=0 else{result.mpvError=initialized;return result}
        let context:OpaquePointer
        do{context=try makeRenderer(h)}catch{result.outcome="software-renderer-unavailable";return result}
        defer{mpv_render_context_free(context)}
        let semaphore=DispatchSemaphore(value:0);let opaque=Unmanaged.passRetained(semaphore).toOpaque()
        mpv_set_wakeup_callback(h,{p in if let p{Unmanaged<DispatchSemaphore>.fromOpaque(p).takeUnretainedValue().signal()}},opaque)
        mpv_render_context_set_update_callback(context,{p in if let p{Unmanaged<DispatchSemaphore>.fromOpaque(p).takeUnretainedValue().signal()}},opaque)
        defer{mpv_render_context_set_update_callback(context,nil,nil);mpv_set_wakeup_callback(h,nil,nil);Unmanaged<DispatchSemaphore>.fromOpaque(opaque).release()}
        let stride=width*4;let pixels=UnsafeMutableRawPointer.allocate(byteCount:stride*height,alignment:64)
        pixels.initializeMemory(as:UInt8.self,repeating:0,count:stride*height);defer{pixels.deallocate()}
        result.initMs=ms(origin)
        if let audio{
            let rc=MPVSharedCommands.setStringArray(h,name:"audio-files",values:[audio.path]);if rc<0{result.mpvError=rc;result.outcome="external-audio-option-failure";return result}
        }
        result.loadSubmitMs=ms(origin)
        let command=MPVSharedCommands.runCommand(h,["loadfile",video.path,"replace"],asyncID:1)
        guard command>=0 else{result.mpvError=command;return result}
        let deadline=DispatchTime.now() + .seconds(5)
        var ended=false;var firstPixels:Data?
        while DispatchTime.now()<deadline && !ended{
            while let pointer=mpv_wait_event(h,0){
                let event=pointer.pointee
                if event.event_id==MPV_EVENT_NONE{break}
                switch event.event_id{
                case MPV_EVENT_FILE_LOADED: if result.fileLoadedMs==nil{result.fileLoadedMs=ms(origin)}
                case MPV_EVENT_PLAYBACK_RESTART: if result.restartMs==nil{result.restartMs=ms(origin)}
                case MPV_EVENT_COMMAND_REPLY: if event.reply_userdata==1,event.error<0{result.mpvError=event.error;ended=true}
                case MPV_EVENT_END_FILE:
                    if let end=event.data?.assumingMemoryBound(to:mpv_event_end_file.self).pointee,end.error<0{result.mpvError=end.error};ended=true
                case MPV_EVENT_SHUTDOWN:ended=true
                default:break
                }
            }
            let flags=mpv_render_context_update(context)
            if flags & UInt64(MPV_RENDER_UPDATE_FRAME.rawValue) != 0{
                let rc=render(context,pixels,stride:stride)
                if rc<0{result.mpvError=rc;break}
                if result.fileLoadedMs != nil,result.firstRenderedMs==nil,sampledColorEvidence(pixels,stride:stride){
                    result.firstRenderedMs=ms(origin);result.hwdecCurrent=property(h,"hwdec-current");result.videoCodec=property(h,"video-codec")
                    // Preserve bytes immediately, but do the (non-timing) RGB checksum only after all markers.
                    firstPixels=Data(bytes:pixels,count:stride*height)
                }
            }
            if let audio,result.audioDecodedReadyMs==nil,MPVSharedCommands.externalAudioIsReady(h,expected:audio.path){result.audioDecodedReadyMs=ms(origin)}
            if result.firstRenderedMs != nil,result.restartMs != nil,(audio==nil || result.audioDecodedReadyMs != nil){
                let actual=result.hwdecCurrent ?? "no"
                result.outcome=(hw=="no" ? actual=="no" : actual.contains("videotoolbox")) ? "success":"backend-unconfirmed";break
            }
            _=semaphore.wait(timeout:.now() + .milliseconds(5))
        }
        if let firstPixels {
            var rgb=Data();rgb.reserveCapacity(width*height*3)
            firstPixels.withUnsafeBytes{(raw:UnsafeRawBufferPointer) in
                for i in Swift.stride(from:0,to:raw.count,by:4){rgb.append(raw[i]);rgb.append(raw[i+1]);rgb.append(raw[i+2])}
            };result.contentSHA=sha(rgb)
        }
        if result.outcome=="failure",result.mpvError==nil{result.outcome=ended ? "ended-before-evidence":"timeout"}
        return result
    }
    static func percentile(_ values:[Double],_ p:Double)->Double?{let sorted=values.sorted();guard !sorted.isEmpty else{return nil};return sorted[max(0,Int(ceil(Double(sorted.count)*p))-1)]}
    static func summary(_ rows:[Sample])->[Group]{
        guard let first=rows.first else{return []};let valid=rows.filter{$0.outcome=="success"}
        let repeats=rows.dropFirst().filter{$0.outcome=="success"}.compactMap(\.firstRenderedMs)
        return [Group(codec:first.codec,hwdecRequested:first.hwdecRequested,audioMode:first.audioMode,total:rows.count,measured:valid.count,failures:rows.count-valid.count,firstInvocationMs:first.outcome=="success" ? first.firstRenderedMs:nil,repeatP50Ms:percentile(repeats,0.5),repeatP95Ms:percentile(repeats,0.95))]
    }
}

@main private enum Main {
    static func main() throws {
        // Local generated file names only; no user-supplied URLs, no network/GUI/credential access.
        let a=CommandLine.arguments;guard a.count==7,let n=Int(a[5]),(2...20).contains(n),["h264","hevc"].contains(a[3]),["no","videotoolbox-copy"].contains(a[4]),["video-only","external-aac"].contains(a[6]),a[2].count==40,a[2].utf8.allSatisfy({($0>=48 && $0<=57)||($0>=97 && $0<=102)}) else{throw BenchError.invalidOption}
        let dir=URL(fileURLWithPath:a[1],isDirectory:true);let video=try NativeFirstFrameBench.fixture(dir,a[3]+"_360p_local_fixture.mp4")
        let audio=a[6]=="external-aac" ? try NativeFirstFrameBench.fixture(dir,"synthetic_test_signal.m4a"):nil
        let vidHash=NativeFirstFrameBench.sha(try Data(contentsOf:video));let audHash=try audio.map{NativeFirstFrameBench.sha(try Data(contentsOf:$0))}
        var rows=[Sample]();for i in 1...n{rows.append(NativeFirstFrameBench.sample(video:video,audio:audio,codec:a[3],hw:a[4],run:i))}
        struct Report:Codable{let sourceCommit,metric,libmpvVersion,videoSHA:String;let audioSHA:String?;let rows:[Sample];let summary:[Group]}
        let report=Report(sourceCommit:a[2],metric:"new libmpv handle to first actual nonblank software rendered fixture frame (not onscreen presentation / internet / mobile TTFF); decoded external audio separately, ao=null",libmpvVersion:String(mpv_client_api_version()),videoSHA:vidHash,audioSHA:audHash,rows:rows,summary:NativeFirstFrameBench.summary(rows))
        let encoder=JSONEncoder();encoder.outputFormatting=[.prettyPrinted,.sortedKeys];print(String(decoding:try encoder.encode(report),as:UTF8.self))
        if rows.contains(where:{$0.outcome != "success"}){Foundation.exit(2)}
    }
}
