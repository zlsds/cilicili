
#if os(iOS)
import UIKit
#endif
import Foundation

nonisolated enum SharedPlaybackTransport {
    static let mobileUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1"
    static func makeEphemeralConfig(maxConnections: Int, waits: Bool = false,
        serviceType: NSURLRequest.NetworkServiceType, requestTimeout: TimeInterval, resourceTimeout: TimeInterval,
        headers: [String: String]? = nil) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpMaximumConnectionsPerHost = maxConnections
        config.waitsForConnectivity = waits
        config.networkServiceType = serviceType
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = resourceTimeout
        if let headers { config.httpAdditionalHeaders = headers }
        return config
    }
    static func makePlaybackStreamingConfiguration() -> URLSessionConfiguration {
        makeEphemeralConfig(maxConnections: 8, serviceType: .video, requestTimeout: 4, resourceTimeout: 180,
            headers: playbackHeaders(referer: "https://www.bilibili.com/", cookieHeader: nil))
    }
    static func playbackHeaders(referer: String, cookieHeader: String?) -> [String: String] {
        var headers = ["User-Agent": mobileUserAgent, "Referer": referer, "Accept": "*/*",
            "Accept-Language": "zh-CN,zh;q=0.9"]
        if let cookieHeader, !cookieHeader.isEmpty { headers["Cookie"] = cookieHeader }
        return headers
    }
}

nonisolated enum SharedHTTPIdentity {
    nonisolated static func normalizedStrongIfRangeETag(_ rawETag: String?) -> String? {
        guard let trimmed = rawETag?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              !trimmed.hasPrefix("W/"),
              !trimmed.hasPrefix("w/"),
              !trimmed.utf8.contains(where: { $0 < 0x20 || $0 == 0x7F })
        else {
            return nil
        }
        return trimmed
    }
}

import QuartzCore
import os

/// Common relay telemetry boundary. The existing mobile diagnostic store is preserved;
/// desktop logs structured event names and keeps potentially signed context private.
nonisolated enum SharedRelayMetrics {
    enum Kind:String{case network,mediaCache,manifestStage}
    static let logger=Logger(subsystem:"cc.bili",category:"PlayerMetrics")
    static func elapsedMilliseconds(since start:CFTimeInterval)->Double{(CACurrentMediaTime()-start)*1000}
    @MainActor static func record(_ kind:Kind,metricsID:String,message:String?=nil){
#if os(iOS)
        switch kind{
        case .network:PlayerMetricsLog.record(.network,metricsID:metricsID,message:message)
        case .mediaCache:PlayerMetricsLog.record(.mediaCache,metricsID:metricsID,message:message)
        case .manifestStage:PlayerMetricsLog.record(.manifestStage,metricsID:metricsID,message:message)
        }
#else
        logger.info("relay event=\(kind.rawValue, privacy:.public) id=\(metricsID, privacy:.private) message=\(message ?? "", privacy:.private)")
#endif
    }
}

nonisolated enum PendingTaskDeadline {
    static func finishes<Value: Sendable, Failure: Error>(_ task: Task<Value, Failure>, within nanoseconds: UInt64)
        async -> Bool {
        guard nanoseconds > 0 else { return false }
        let (stream, continuation) = AsyncStream.makeStream(of: Bool.self, bufferingPolicy: .bufferingOldest(1))
        let completionWaiter = Task {
            _ = await task.result
            guard !Task.isCancelled else { return }
            continuation.yield(true)
            continuation.finish()
        }
        let timeoutWaiter = Task {
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard !Task.isCancelled else { return }
            continuation.yield(false)
            continuation.finish()
        }
        var iterator = stream.makeAsyncIterator()
        let didFinish = await iterator.next() ?? false
        completionWaiter.cancel()
        timeoutWaiter.cancel()
        continuation.finish()
        return didFinish
    }
    static func value<Value: Sendable>(within nanoseconds: UInt64,
        operation: @escaping @Sendable () async throws -> Value) async throws -> Value? {
        guard nanoseconds > 0 else { return nil }
        let operationTask = Task { try await operation() }
        guard await finishes(operationTask, within: nanoseconds) else {
            operationTask.cancel()
            return nil
        }
        return try await operationTask.value
    }
}

nonisolated enum SharedRelayHostLabel {
    static func cdnHostLabel(_ host: String?) -> String {
        guard let host, !host.isEmpty else { return "unknown" }
        let firstLabel = host.lowercased().split(separator: ".").first.map(String.init) ?? "unknown"
        let safeLabel = firstLabel.filter { $0.isLetter || $0.isNumber || $0 == "-" }
        return safeLabel.isEmpty ? "unknown" : String(safeLabel.prefix(32))
    }
}

/// Shared bounded, strict Content-Range validation. Each platform supplies its own existing
/// request session lease; no response semantics or health attribution are platform-specific.
nonisolated enum SharedBoundedPrefixProbe {
    static func read(_ request:URLRequest,limit:Int,smallBareHostLimit:Int=0,session:URLSession) async throws -> (response:HTTPURLResponse,count:Int){
        try Task.checkCancellation()
        let (bytes, response) = try await session.bytes(for: request)
        let task = bytes.task
        defer { task.cancel() }
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        let expected: Int
        if http.statusCode == 206,
           let value = http.value(forHTTPHeaderField: "Content-Range")?.lowercased(),
           value.hasPrefix("bytes ") {
            let parts = value.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2 else { return (http, 0) }
            let bounds = parts[0].split(separator: "-", omittingEmptySubsequences: false)
            guard bounds.count == 2, bounds[0] == "0", let end = Int(bounds[1]),
                  end >= 0, end < limit else { return (http, 0) }
            expected = end + 1
            if parts[1] == "*" {
                guard expected == limit else { return (http, 0) }
            } else {
                guard let total = Int(parts[1]), total > end, expected == min(total, limit) else { return (http, 0) }
            }
            if http.expectedContentLength >= 0, http.expectedContentLength != Int64(expected) { return (http, 0) }
        } else if http.statusCode == 200, smallBareHostLimit > 0,
                  http.expectedContentLength > 0, http.expectedContentLength <= Int64(smallBareHostLimit) {
            expected = Int(http.expectedContentLength)
        } else { return (http, 0) }
        return try await withTaskCancellationHandler {
            var count = 0
            for try await _ in bytes {
                count += 1
                if count == expected { break }
                if count % 4096 == 0 { try Task.checkCancellation() }
            }
            try Task.checkCancellation()
            return (http, count == expected ? count : 0)
        } onCancel: { task.cancel() }
    }
}


// Tap-to-presentation v1. Actual Metal presentation with same-generation video
// progression is a conservative upper bound, never exact PTS/visible pixel proof.
nonisolated struct StartupTapIntent: Equatable, Sendable {
    let id:UUID
    let bvid:String
    let cid:Int?
    let at:Double
    let source:String
    func matches(bvid:String,cid:Int?,now:Double) -> Bool {
        self.bvid==bvid && (self.cid==nil || cid==nil || self.cid==cid)
            && now.isFinite && now>=at && now-at<=30
    }
}
nonisolated struct StartupTapWarmProvenance:Equatable,Sendable {
    let source:String
    let begunAt,completedAt:Double
    static func disposition(_ provenance:Self?,tapAt:Double)->String{
        guard let p=provenance,p.begunAt.isFinite,p.completedAt.isFinite,tapAt.isFinite,
            p.begunAt<=p.completedAt,p.begunAt<=tapAt else{return "cacheOther"}
        return p.completedAt<=tapAt ? "ready":"joined"
    }
}
/// Read the already maintained native position cache after marker delivery is
/// suppressed. Never combine samples across unloaded media or a seek epoch.
nonisolated struct StartupTapPositionFence:Sendable {
    private(set) var seekEpoch:UInt64?
    enum Decision:Equatable,Sendable{case sample,wait,seekChanged}
    mutating func inspect(generationMatches:Bool,fileLoaded:Bool,seekPending:Bool,seekEpoch:UInt64)->Decision{
        guard generationMatches,fileLoaded,!seekPending else{return .wait}
        if let previous=self.seekEpoch,previous != seekEpoch{return .seekChanged}
        self.seekEpoch=seekEpoch
        return .sample
    }
}
nonisolated struct StartupDrawableQualification:Sendable {
    private(set) var baseline:Double?
    private(set) var advancingAt:Double?
    mutating func observe(position:Double,videoReady:Bool,at:Double)->Bool {
        guard videoReady,position.isFinite,position>=0,at.isFinite,advancingAt==nil else{return false}
        guard let baseline else{self.baseline=position;return false}
        guard position>baseline+0.001 else{
            if position<baseline{self.baseline=position}
            return false
        }
        self.advancingAt=at;return true
    }
    static func acceptsDrawable(presentedAt:Double,armedAt:Double,observedAt:Double)->Bool {
        presentedAt.isFinite && presentedAt>0 && armedAt.isFinite && observedAt.isFinite
            && presentedAt>=armedAt && presentedAt<=observedAt+0.001
    }
}
@MainActor final class StartupTapMeasurementLedger {
    static let shared=StartupTapMeasurementLedger()
    private var current:StartupTapIntent?
    private var claimed=false
    private var boundCID:Int?
    private var attempt:UUID?
    private var data:[String:String]=[:]
    private var finished=false
    @discardableResult func begin(bvid:String,cid:Int?,source:String,at:Double=CACurrentMediaTime())->StartupTapIntent? {
        guard !bvid.isEmpty,at.isFinite,at>=0 else{return nil}
        if let current,!finished{
            emit(current,phase:"unknown",extra:["reason":"superseded"])
        }
        let value=StartupTapIntent(id:UUID(),bvid:bvid,cid:cid,at:at,source:source)
        current=value;claimed=false;boundCID=nil;attempt=nil;data=[:];finished=false
        emit(value,phase:"tap")
        return value
    }
    func claim(bvid:String,cid:Int?,at:Double=CACurrentMediaTime())->StartupTapIntent?{
        guard let current,!claimed,!finished,current.matches(bvid:bvid,cid:cid,now:at) else{return nil}
        claimed=true
        return current
    }
    func matches(_ intent:StartupTapIntent,bvid:String,cid:Int?,at:Double=CACurrentMediaTime())->Bool {
        guard let current,current.id==intent.id,!finished,claimed,current.matches(bvid:bvid,cid:cid,now:at) else{return false}
        return boundCID==nil || boundCID==cid
    }
    func bind(_ intent:StartupTapIntent,bvid:String,cid:Int)->Bool{
        guard cid>0,matches(intent,bvid:bvid,cid:cid) else{return false}
        boundCID=cid;return true
    }
    func beginAttempt(_ intent:StartupTapIntent,bvid:String)->UUID?{
        guard let cid=boundCID,matches(intent,bvid:bvid,cid:cid) else{return nil}
        // Retry keeps the original tap clock, but no old renderer callback can complete it.
        let id=UUID();attempt=id
        for key in ["prepareMs","prepareWorkMs","relayPreflightMs","loadSubmittedMs","fileLoadedMs","restartMarkerMs","audioReadyMs","videoAdvanceMs"]{data[key]=nil}
        emit(intent,phase:"attempt")
        return id
    }
    func active(_ intent:StartupTapIntent,attempt id:UUID)->Bool{
        current?.id==intent.id && attempt==id && !finished && CACurrentMediaTime()-intent.at<=30
    }
    func evidence(_ intent:StartupTapIntent,values:[String:String]){
        guard current?.id==intent.id,!finished else{return}
        data.merge(values){_,new in new}
    }
    func stage(_ intent:StartupTapIntent,attempt id:UUID,name:String,at:Double=CACurrentMediaTime()){
        guard active(intent,attempt:id),at.isFinite,at>=intent.at else{return}
        if data[name]==nil{data[name]=String(format:"%.1f",(at-intent.at)*1000)}
    }
    func complete(_ intent:StartupTapIntent,attempt id:UUID,presentedAt:Double,armedAt:Double,observedAt:Double){
        guard active(intent,attempt:id),
            StartupDrawableQualification.acceptsDrawable(presentedAt:presentedAt,armedAt:armedAt,observedAt:observedAt),
            presentedAt>=intent.at else{return}
        finished=true
        emit(intent,phase:"qualifiedDrawable",extra:[
            "qualifiedDrawableMs":String(format:"%.1f",(presentedAt-intent.at)*1000),
            "presentationEvidence":"postAdvanceMetalDrawableUpperBound","exactVideoPTS":"unknown",
            "visiblePixels":"unknown"])
    }
    func invalidate(_ intent:StartupTapIntent,reason:String){
        guard current?.id==intent.id,!finished else{return}
        finished=true;emit(intent,phase:"unknown",extra:["reason":reason])
    }
    private func emit(_ intent:StartupTapIntent,phase:String,extra:[String:String]=[:]){
        var fields=data
        fields.merge(extra){_,new in new}
        fields["event"]="startupTapV1";fields["phase"]=phase;fields["tapID"]=intent.id.uuidString
        fields["bvid"]=intent.bvid;fields["cid"]=String(boundCID ?? intent.cid ?? 0);fields["source"]=intent.source
        if let attempt{fields["attemptID"]=attempt.uuidString}
        #if os(iOS)
        fields["platform"]=UIDevice.current.userInterfaceIdiom == .pad ? "iPadOS":"iOS"
        #if targetEnvironment(simulator)
        fields["platform"]="simulator";fields["presentationEvidence"]="unavailable"
        #endif
        let line=fields.sorted{$0.key<$1.key}.map{"\($0.key)=\($0.value)"}.joined(separator:" ")
        SharedRelayMetrics.record(.manifestStage,metricsID:intent.bvid,message:line)
        #elseif os(macOS)
        fields["platform"]="macOS"
        MacPlaybackDiagLogger.write(fields.reduce(into:[String:Any]()){$0[$1.key]=$1.value})
        #endif
    }
}
