
#if os(iOS)
import UIKit
#endif
import Foundation
import CoreFoundation
import Darwin

/// A common hard budget for CDN latency and throughput probes. URLRequest
/// supplies its stage-specific idle timeout; the service also enforces wall time.
nonisolated enum PlaybackCDNProbeTiming {
    static let latency: TimeInterval = 2.2
    static let throughput: TimeInterval = 3.8
    static let sessionResource: TimeInterval = 4.0
}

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
    static func makePlaybackCDNProbeSession(speedTest: Bool = false) -> URLSession {
        let configuration=makeEphemeralConfig(maxConnections:8,serviceType:.responsiveData,
            requestTimeout:speedTest ? PlaybackCDNProbeTiming.throughput : 0.8,
            resourceTimeout:speedTest ? PlaybackCDNProbeTiming.sessionResource : 2,headers:[
            "User-Agent":mobileUserAgent,"Accept":"*/*","Accept-Encoding":SharedBiliImageTransport.responseCompressionHeader,
            "Accept-Language":"zh-CN,zh;q=0.9","Referer":"https://www.bilibili.com/"])
        configuration.httpShouldSetCookies=false
        configuration.httpCookieStorage=nil
        return URLSession(configuration:configuration,delegate:SharedMediaProbeRedirectFence(),delegateQueue:nil)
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

/// Fixed-shape attempt-local audio transport evidence. Never expose URL,
/// Location, headers, addresses, query, error strings or credentials.
nonisolated final class SharedAudioProbeTransportTrace: @unchecked Sendable {
    typealias Sink = @Sendable ([String:String])->Void
    private let id = UUID().uuidString
    private let requested: URL
    private let declared: Set<URL>
    private let sink: Sink
    private let startedAt=DispatchTime.now()
    private let timingLock=NSLock()
    private var firstVerifiedPrefixByteMs:Double?
    init(requested:URL,rawDeclared:[String],sink:@escaping Sink) {
        self.requested=requested
        self.declared=Set(rawDeclared.compactMap(URL.init(string:)))
        self.sink=sink
        emit("start", Self.requestURLFields(requested:requested,rawDeclared:rawDeclared))
    }
    // Only fixed categories and booleans leave this helper. In particular, the
    // host (including embedded peer IP labels), path and query never escape.
    static func hostKind(_ host:String?)->String {
        guard let raw=host?.lowercased(),!raw.isEmpty else{return "missing"}
        let name=raw.hasSuffix(".") ? String(raw.dropLast()) : raw
        let unbracketed=name.hasPrefix("[") && name.hasSuffix("]") ? String(name.dropFirst().dropLast()):name
        var v4=in_addr(),v6=in6_addr()
        if unbracketed.withCString({inet_pton(AF_INET,$0,&v4)})==1{return "ipv4Literal"}
        let ipv6Text=unbracketed.split(separator:"%",maxSplits:1,omittingEmptySubsequences:false).first.map(String.init) ?? unbracketed
        if ipv6Text.withCString({inet_pton(AF_INET6,$0,&v6)})==1{return unbracketed==ipv6Text ? "ipv6Literal":"ipv6ScopedLiteral"}
        func belongs(_ suffix:String)->Bool{name==suffix || name.hasSuffix("."+suffix)}
        if belongs("mcdn.bilivideo.cn") || belongs("mcdn.bilivideo.com"){return "biliMCDN"}
        if belongs("bilivideo.cn") || belongs("bilivideo.com"){return name.hasPrefix("upos-") ? "biliUPOS":"biliMedia"}
        if belongs("bilivideo.net"){return "bilivideoNet"}
        if belongs("biliapi.net"){return "biliAPI"}
        if belongs("hdslb.com"){return "biliStatic"}
        if belongs("acgvideo.cn") || belongs("acgvideo.com"){return "acgvideo"}
        if belongs("edge.mountaintoys.cn") || belongs("nexusedgeio.com") || belongs("ahdohpiechei.com") || belongs("szbdyd.com"){return "knownPeerEdge"}
        if belongs("mountaintoys.cn"){return "knownPeerDomain"}
        if belongs("bilibili.com") || belongs("bilibili.cn"){return "biliService"}
        if PlaybackCDNPreference.akamaiSignedHosts.contains(name){return "akamai"}
        if belongs("akamaized.net"){return "akamaiOther"}
        if !name.isEmpty,name.utf8.allSatisfy({(48...57).contains($0)||$0==46}){return "numericHostOther"}
        return "otherDNS"
    }
    /// Fixed public namespace/pattern labels are diagnostic hypotheses only.
    /// Never infer an unknown registrable domain or expose an arbitrary label.
    static func redirectPublicFamily(_ host:String?)->String {
        let kind=hostKind(host)
        guard let raw=host?.lowercased(),!raw.isEmpty else{return kind}
        let name=raw.hasSuffix(".") ? String(raw.dropLast()):raw
        func belongs(_ suffix:String)->Bool{name==suffix || name.hasSuffix("."+suffix)}
        if kind=="biliMCDN" {return "biliMCDN"}
        if kind=="biliUPOS" || kind=="biliMedia" {
            let label=name.split(separator:".").first.map(String.init) ?? ""
            if label.contains("302ppio") {return "bili302PPIOPattern"}
            if label.contains("302kodo") {return "bili302KodoPattern"}
            if label.contains("302") {return "bili302OtherPattern"}
            if name.hasPrefix("cn-") {return "biliCNPattern"}
            if name.hasPrefix("ec-") {return "biliECPattern"}
            if name.hasPrefix("upos-") || name.hasPrefix("proxy-tf-") {return "biliUPOSPattern"}
            return kind
        }
        if belongs("edge.mountaintoys.cn") {return "peerMountaintoysEdgePattern"}
        if belongs("nexusedgeio.com") {return "peerNexusEdgePattern"}
        if belongs("ahdohpiechei.com") {return "peerAhdohpiecheiPattern"}
        if belongs("szbdyd.com") {return "peerSZBDYDPattern"}
        if kind=="akamai" {return "biliKnownAkamaiHost"}
        // Public patent CN113157997B identifies the apd-*.v.smtcdns.com
        // namespace as a Tencent Video domain pattern. A hexadecimal label is
        // a narrower observation category, never an authorization receipt.
        let smtcSuffix=".v.smtcdns.com"
        if name.hasSuffix(smtcSuffix) {
            let label=name.dropLast(smtcSuffix.count)
            if label.hasPrefix("apd-"),!label.contains(".") {
                let token=label.dropFirst(4)
                if (1...59).contains(token.utf8.count),token.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) {
                    return "tencentVideoAPDHexPattern"
                }
                return "tencentVideoAPDOtherPattern"
            }
        }
        if belongs("smtcdns.com") {return "smtcdnsOtherPattern"}
        // User-observed external families, ownership/PCDN status unverified.
        if belongs("nexitech.cn") {return "nexitechExternalFamily"}
        if belongs("yirujs.com") {return "yirujsExternalFamily"}
        // Official CDN CNAME namespaces; not proof of HTTP redirect permission,
        // physical ISP ownership or the delivered object.
        if belongs("cdn.dnsv1.com") {return "tencentPublicCNAMEFamily"}
        if belongs("bdydns.com") {return "baiduPublicCNAMEFamily"}
        return kind
    }
    static func osMCDNQueryDiagnostic(_ url:URL?)->String {
        guard let url,let components=URLComponents(url:url,resolvingAgainstBaseURL:true) else{return "unknown"}
        return String(components.queryItems?.contains {
            $0.name.lowercased()=="os" && $0.value?.lowercased()=="mcdn"
        } == true)
    }
    static func portKind(_ url:URL?)->String {
        guard let url else{return "unknown"}
        guard let port=url.port else{return "implicit"}
        if port==443{return "443"}
        return (1...65535).contains(port) ? "nonDefaultValid":"invalid"
    }
    // Common port buckets are intentionally fixed; never emit an arbitrary
    // endpoint/port string supplied by a remote server.
    static func portBucket(_ url:URL?)->String {
        guard let url else{return "unknown"}
        guard let port=url.port else{return "implicit"}
        switch port {case 80:return "80";case 443:return "443";case 4483:return "4483";case 8443:return "8443"
        default:return (1...65535).contains(port) ? "otherValid":"invalid"}
    }
    static func requestURLFields(requested:URL,rawDeclared:[String])->[String:String] {
        let matching=rawDeclared.filter{URL(string:$0)==requested}
        let strict=matching.filter{URL(string:$0,encodingInvalidCharacters:false)?.absoluteString==$0}
        let exact=matching.first(where:{$0==requested.absoluteString})
        let raw=exact ?? matching.first ?? requested.absoluteString
        let host=requested.host ?? ""
        let dnsSyntax=host.utf8.count<=253 && !host.isEmpty && host.split(separator:".",omittingEmptySubsequences:false).allSatisfy{
            !$0.isEmpty && $0.utf8.count<=63 && $0.first != "-" && $0.last != "-" &&
                $0.utf8.allSatisfy{(48...57).contains($0)||(65...90).contains($0)||(97...122).contains($0)||$0==45}
        }
        // CFURL is a local legacy parser comparison, not proof that URLSession
        // accepts this URL or MPV rejects it. No request or DNS is made here.
        let cfURL=CFURLCreateWithString(kCFAllocatorDefault,raw as CFString,nil)
        var row=["declaredRawMatch":String(!matching.isEmpty),
            "strictRawRoundTrip":String(!strict.isEmpty),"rawUnchanged":String(exact != nil),
            "hostDNSSyntax":String(dnsSyntax),"hostKind":hostKind(requested.host),
            "portClass":portKind(requested),"portBucket":portBucket(requested),
            "fragmentPresent":String(requested.fragment != nil),
            "userinfoPresent":String(requested.user != nil || requested.password != nil),
            "legacyInput":matching.isEmpty ? "requested":"declared","legacyURLParsed":String(cfURL != nil)]
        // The numeric port alone is recorded only for an exact server-declared
        // Bili MCDN URL; no peer address, host label, signed path or query.
        if exact != nil,hostKind(requested.host)=="biliMCDN",let port=requested.port,(1...65535).contains(port) {
            row["declaredBiliMCDNPort"]=String(port)
        }
        if let cfURL {
            let legacyHost=CFURLCopyHostName(cfURL).map{($0 as String).lowercased()}
            let legacyPort=CFURLGetPortNumber(cfURL)
            row["legacyRoundTrip"]=String((CFURLGetString(cfURL) as String)==raw)
            row["legacyHostMatchesRequest"]=String(legacyHost==requested.host?.lowercased())
            row["legacyPortMatchesRequest"]=String((legacyPort<0 ? nil:Int(legacyPort))==requested.port)
        }
        return row
    }
    private func emit(_ phase:String,_ fields:[String:String],taskID:Int?=nil) {
        var row=fields;row["probeID"]=id;row["phase"]=phase
        if let taskID{row["taskIdentifier"]=String(taskID)}
        sink(row)
    }
    static func errorFields(_ error:Error?)->[String:String] {
        guard let error else{return ["errorCategory":"none"]}
        func category(_ e:NSError)->String {
            switch e.domain {
            case NSURLErrorDomain: "url"
            case "kCFErrorDomainCFNetwork": "cfnetwork"
            case NSPOSIXErrorDomain: "posix"
            case NSOSStatusErrorDomain: "osstatus"
            default: "other"
            }
        }
        let e=error as NSError,kind=category(e)
        var values=["errorCategory":kind]
        if kind != "other"{values["errorCode"]=String(e.code)}
        if let underlying=e.userInfo[NSUnderlyingErrorKey] as? NSError {
            let kind=category(underlying);values["underlyingCategory"]=kind
            if kind != "other"{values["underlyingCode"]=String(underlying.code)}
        }
        return values
    }
    static func protocolCategory(_ raw:String?)->String {
        switch raw?.lowercased() {
        case "http/1.0","http/1.1": "http1"
        case "h2": "h2"
        case "h3": "h3"
        case nil: "unknown"
        default: "other"
        }
    }
    private func elapsedSinceTraceStart()->Double {
        Double(DispatchTime.now().uptimeNanoseconds-startedAt.uptimeNanoseconds)/1e6
    }
    /// Called only from the existing strict prefix reader's first-byte callback.
    /// This says its bounded header was valid, not that the whole prefix is complete.
    func markStrictPrefixFirstByte() {
        timingLock.withLock {
            if firstVerifiedPrefixByteMs == nil { firstVerifiedPrefixByteMs=elapsedSinceTraceStart() }
        }
    }
    static func finiteMilliseconds(from start:Date?,to end:Date?)->Double? {
        guard let start,let end else{return nil}
        let elapsed=end.timeIntervalSince(start)*1_000
        return elapsed.isFinite && elapsed>=0 && elapsed<=60_000 ? elapsed:nil
    }
    func result(status:Int?,bytes:Int?,error:Error?,strictExactPrefixComplete:Bool=false,
                confirmedRedirectDenied:Bool=false) {
        var row=Self.errorFields(error)
        row["audioTransportStage"]="prefixProbe"
        row["probeTerminalKind"]=SharedAudioTerminalEvidence.probeKind(status:status,error:error,
            exactPrefix:strictExactPrefixComplete,confirmedRedirectDenied:confirmedRedirectDenied,
            callerCancelled:Task.isCancelled).rawValue
        if let status,(100...599).contains(status){row["status"]=String(status)}
        if let bytes{row["prefixBytes"]=String(bytes)}
        if let first=timingLock.withLock({firstVerifiedPrefixByteMs}) {
            row["probeStrictHeaderFirstBodyObservedMs"]=String(format:"%.1f",first)
        }
        if strictExactPrefixComplete,error==nil,status==206 {
            row["probeStrictExactPrefixCompleteMs"]=String(format:"%.1f",elapsedSinceTraceStart())
        }
        if let failing=(error as? URLError)?.failingURL {
            row["failingURLMatchesRequest"]=String(failing==requested)
            row["failingURLExactBytes"]=String(failing.absoluteString==requested.absoluteString)
            row["failingURLHostKind"]=Self.hostKind(failing.host)
            row["failingURLPortBucket"]=Self.portBucket(failing)
        }
        emit("result",row)
    }
    private static func coreRedirectFields(
        original: URL, response: HTTPURLResponse, target: URL?
    ) -> (row: [String: String], parsed: URL?) {
        let raw = response.value(forHTTPHeaderField: "Location")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsed = raw.flatMap { !$0.isEmpty ? URL(string: $0, relativeTo: response.url ?? original)?.absoluteURL : nil }
        let resolvedTarget = target ?? parsed
        let scheme: String
        switch resolvedTarget?.scheme?.lowercased() {
        case "https": scheme = "https"
        case "http": scheme = "http"
        case nil: scheme = "unknown"
        default: scheme = "other"
        }
        let strictLocation = raw.flatMap { !$0.isEmpty ? URL(string: $0, encodingInvalidCharacters: false) : nil }
        var row: [String: String] = [
            "targetScheme": scheme,
            "targetHostKind": hostKind(resolvedTarget?.host),
            "targetPortClass": portKind(resolvedTarget),
            "targetPortBucket": portBucket(resolvedTarget),
            "locationParse": raw == nil ? "missing" : (raw?.isEmpty == true ? "empty" : (parsed == nil ? "malformed" : (strictLocation == nil ? "normalizedByParser" : "parsed"))),
            "sourcePublicFamily": redirectPublicFamily(original.host),
            "targetPublicFamily": redirectPublicFamily(resolvedTarget?.host),
            "targetOSMCDNQuery": osMCDNQueryDiagnostic(resolvedTarget),
        ]
        if let resolvedTarget {
            let targetParts = URLComponents(url: resolvedTarget, resolvingAgainstBaseURL: true)
            let sourceParts = URLComponents(url: original, resolvingAgainstBaseURL: true)
            if let targetParts, let sourceParts {
                row["samePathBytes"] = String(targetParts.percentEncodedPath == sourceParts.percentEncodedPath)
                row["sameQueryBytes"] = String(targetParts.percentEncodedQuery == sourceParts.percentEncodedQuery)
                row["targetQueryPresent"] = String(targetParts.percentEncodedQuery != nil)
            }
            row["targetUserinfoPresent"] = String(resolvedTarget.user != nil || resolvedTarget.password != nil)
            row["targetFragmentPresent"] = String(resolvedTarget.fragment != nil)
        }
        return (row, parsed)
    }
    static func redirectFields(original:URL,declared:Set<URL>,response:HTTPURLResponse,newURL:URL?,
        allowed:Bool,denial:String,verdict:SharedMediaProbeRedirectFence.RedirectVerdict?=nil)->[String:String] {
        // The delegate target is what the fence actually inspected. Keep it
        // separate from the Location parse, which may fail or normalize bytes.
        var (row, parsed) = coreRedirectFields(original: original, response: response, target: newURL)
        let target = newURL ?? parsed
        let targetClass: String
        if let target {
            let sameOrigin = target.scheme?.lowercased() == original.scheme?.lowercased() &&
                target.host?.lowercased() == original.host?.lowercased() &&
                (target.port ?? 443) == (original.port ?? 443)
            targetClass = sameOrigin ? "sameOrigin" : (BiliDeclaredMediaPolicy.acceptsRelay(target) ? "biliMedia" : "other")
        } else { targetClass = "missingOrInvalid" }
        row["status"] = String(response.statusCode)
        row["targetClass"] = targetClass
        row["parsedMatchesFoundation"] = parsed.map { String($0 == newURL) } ?? "unknown"
        row["exactDeclaredTarget"] = target.map { t in String(declared.contains { $0.absoluteString == t.absoluteString }) } ?? "unknown"
        row["allowedByFence"] = String(allowed)
        row["denial"] = denial
        row["fenceReason"] = (verdict ?? SharedMediaProbeRedirectFence.redirectVerdict(original: original, target: newURL)).rawValue
        return row
    }
    /// Strict Relay's existing rejected response is a Location observation,
    /// not a delegate target receipt. Keep the two provenance types distinct.
    static func strictRelayRedirectFields(original:URL,approved:Set<URL>?,response:HTTPURLResponse)->[String:String] {
        var (result, target) = coreRedirectFields(original: original, response: response, target: nil)
        result["redirectEvidenceSource"] = "responseLocation"
        result["exactApprovedTarget"] = target.flatMap { url in approved.map { set in String(set.contains(where: { $0.absoluteString == url.absoluteString })) } } ?? "unknown"
        if let target {
            if !SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL(target) { result["strictLocationPolicyReason"] = "excludedBiliMCDN" }
            else if target.scheme?.lowercased() != "https" { result["strictLocationPolicyReason"] = "nonHTTPS" }
            else if target.user != nil || target.password != nil { result["strictLocationPolicyReason"] = "userinfo" }
            else if !BiliDeclaredMediaPolicy.acceptsSignedRedirectTarget(target, from: original) { result["strictLocationPolicyReason"] = "outsideMediaAllowlist" }
            else { result["strictLocationPolicyReason"] = "unknown" }
        } else { result["strictLocationPolicyReason"] = "missingOrInvalid" }
        return result
    }
    func redirect(taskID:Int,response:HTTPURLResponse,newURL:URL?,allowed:Bool,denial:String,
        verdict:SharedMediaProbeRedirectFence.RedirectVerdict) {
        emit("redirect",Self.redirectFields(original:requested,declared:declared,response:response,newURL:newURL,
            allowed:allowed,denial:denial,verdict:verdict),taskID:taskID)
    }
    func metrics(taskID:Int,_ metrics:URLSessionTaskMetrics) {
        let tx=metrics.transactionMetrics
        func count(_ predicate:(URLSessionTaskTransactionMetrics)->Bool)->String{String(tx.filter(predicate).count)}
        let status=tx.compactMap{($0.response as? HTTPURLResponse)?.statusCode}.filter{(100...599).contains($0)}
        var row=["transactionCount":String(tx.count),"redirectCount":String(metrics.redirectCount),
            "proxyCount":count{$0.isProxyConnection},"connectionReusedCount":count{$0.isReusedConnection},
            "dnsStartedCount":count{$0.domainLookupStartDate != nil},"dnsEndedCount":count{$0.domainLookupEndDate != nil},
            "connectStartedCount":count{$0.connectStartDate != nil},"connectEndedCount":count{$0.connectEndDate != nil},
            "tlsStartedCount":count{$0.secureConnectionStartDate != nil},"tlsEndedCount":count{$0.secureConnectionEndDate != nil},
            "requestStartedCount":count{$0.requestStartDate != nil},"responseStartedCount":count{$0.responseStartDate != nil},
            "responseEndedCount":count{$0.responseEndDate != nil},
            "networkLoadCount":count{$0.resourceFetchType == .networkLoad},
            "transactionRequestExactCount":count{$0.request.url?.absoluteString==requested.absoluteString},
            "transactionRequestChangedCount":count{$0.request.url != nil && $0.request.url?.absoluteString != requested.absoluteString},
            "httpStatuses":status.prefix(6).map(String.init).joined(separator:","),
            "protocols":Set(tx.map{Self.protocolCategory($0.networkProtocolName)}).sorted().joined(separator:",")]
        // URLSessionTaskMetrics are the probe only, not native libmpv network timings.
        // Bounded observed intervals may overlap (connect includes TLS); absent is unknown.
        let intervals:[(String,KeyPath<URLSessionTaskTransactionMetrics,Date?>,KeyPath<URLSessionTaskTransactionMetrics,Date?>)]=[
            ("probeDNSMs",\.domainLookupStartDate,\.domainLookupEndDate),
            ("probeConnectMs",\.connectStartDate,\.connectEndDate),
            ("probeTLSMs",\.secureConnectionStartDate,\.secureConnectionEndDate),
            ("probeRequestToHeadersMs",\.requestStartDate,\.responseStartDate),
            ("probeHeadersToEndMs",\.responseStartDate,\.responseEndDate)
        ]
        for (key,start,end) in intervals {
            let observed=tx.prefix(6).compactMap{Self.finiteMilliseconds(from:$0[keyPath:start],to:$0[keyPath:end])}
            if !observed.isEmpty {row[key]=String(format:"%.1f",observed.reduce(0,+))}
        }
        if let duration=Self.finiteMilliseconds(from:metrics.taskInterval.start,to:metrics.taskInterval.end) {
            row["probeTaskIntervalMs"]=String(format:"%.1f",duration)
        }
        emit("metrics",row,taskID:taskID)
    }
    func completed(taskID:Int,error:Error?) {emit("completion",Self.errorFields(error),taskID:taskID)}
}

/// Probe-only media redirect policy. Never use this delegate for credentialed APIs.
/// Bilibili media redirects use the existing relay allowlist, bounded to five hops;
/// other explicitly selected origins (e.g. custom/signed hosts) may only stay on
/// exactly the same HTTPS host and port. No URL is constructed/re-signed here.
nonisolated final class SharedMediaProbeRedirectFence:NSObject,URLSessionTaskDelegate,@unchecked Sendable {
    static let maximumRedirects=5
    private static let maximumTrackedTasks=128
    private let lock=NSLock()
    private var redirects:[Int:Int]=[:]
    /// Opt-in attempt-local receiver for actual delegate-observed policy denial.
    /// The caller may retain the original exact URL in memory only for that probe.
    private let onRejectedRedirect:(@Sendable(URL,Int)->Void)?
    private let transportTrace:SharedAudioProbeTransportTrace?
    private let captureRejectedURL:URL?
    private var capturedRejectedStatus:Int?

    func rejectedRedirectStatus(for url:URL)->Int? {
        lock.withLock { captureRejectedURL == url ? capturedRejectedStatus : nil }
    }

    init(onRejectedRedirect:(@Sendable(URL,Int)->Void)?=nil,transportTrace:SharedAudioProbeTransportTrace?=nil,captureRejectedURL:URL?=nil) {
        self.onRejectedRedirect=onRejectedRedirect
        self.transportTrace=transportTrace
        self.captureRejectedURL=captureRejectedURL
        super.init()
    }

    private func recordRejectedRedirect(_ task:URLSessionTask,_ response:HTTPURLResponse) {
        guard [301,302,303,307,308].contains(response.statusCode),
              let original=task.originalRequest?.url else{return}
        if original == captureRejectedURL {
            lock.withLock { capturedRejectedStatus=response.statusCode }
        }
        onRejectedRedirect?(original,response.statusCode)
    }

    enum RedirectVerdict:String,Sendable {
        case allowedSameOrigin,allowedBiliDefaultPort,allowedBiliPartnerDefaultPort,missingURL,nonHTTPS,userinfo,missingHost,portMismatch,nonDefaultCrossOrigin,outsideMediaAllowlist,excludedBiliMCDN
        var allowed:Bool{self == .allowedSameOrigin || self == .allowedBiliDefaultPort || self == .allowedBiliPartnerDefaultPort}
    }
    /// Typed redirect verdict. Permits same-origin, default-port Bilibili media
    /// hosts, and default-port HTTPS signed edge partner hops from approved
    /// Bilibili origins while keeping MCDN/PCDN, userinfo, non-HTTPS, and
    /// unapproved external hosts strictly denied.
    static func redirectVerdict(original:URL?,target:URL?,excludeBiliMCDN:Bool=SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN())->RedirectVerdict {
        guard let original,let target else{return .missingURL}
        guard original.scheme?.lowercased()=="https",target.scheme?.lowercased()=="https" else{return .nonHTTPS}
        guard original.user==nil,original.password==nil,target.user==nil,target.password==nil else{return .userinfo}
        guard let originalHost=original.host?.lowercased(),!originalHost.isEmpty,
              let targetHost=target.host?.lowercased(),!targetHost.isEmpty else{return .missingHost}
        guard SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL(original,excludeBiliMCDN:excludeBiliMCDN),
              SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL(target,excludeBiliMCDN:excludeBiliMCDN) else { return .excludedBiliMCDN }
        let originalPort=original.port ?? 443,targetPort=target.port ?? 443
        if BiliDeclaredMediaPolicy.acceptsRelay(original),BiliDeclaredMediaPolicy.acceptsRelay(target),
           originalPort==443,targetPort==443{return .allowedBiliDefaultPort}
        if BiliDeclaredMediaPolicy.acceptsSignedRedirectTarget(target,from:original) {
            return .allowedBiliPartnerDefaultPort
        }
        if originalHost==targetHost {return originalPort==targetPort ? .allowedSameOrigin:.portMismatch}
        if BiliDeclaredMediaPolicy.acceptsRelay(original),BiliDeclaredMediaPolicy.acceptsRelay(target){return .nonDefaultCrossOrigin}
        return .outsideMediaAllowlist
    }
    static func permitsRedirect(original:URL?,target:URL?,excludeBiliMCDN:Bool=SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN())->Bool {
        redirectVerdict(original:original,target:target,excludeBiliMCDN:excludeBiliMCDN).allowed
    }

    static func sanitized(_ request:URLRequest)->URLRequest {
        var result=request
        result.httpShouldHandleCookies=false
        for name in ["Cookie","Authorization","Proxy-Authorization"]{result.setValue(nil,forHTTPHeaderField:name)}
        return result
    }

    func urlSession(_ session:URLSession,task:URLSessionTask,willPerformHTTPRedirection response:HTTPURLResponse,
                    newRequest request:URLRequest,completionHandler:@escaping @Sendable(URLRequest?)->Void){
        let verdict=Self.redirectVerdict(original:task.originalRequest?.url,target:request.url)
        guard verdict.allowed else{
            recordRejectedRedirect(task,response);completionHandler(nil)
            transportTrace?.redirect(taskID:task.taskIdentifier,response:response,newURL:request.url,allowed:false,denial:"policy",verdict:verdict)
            return
        }
        let allowed=lock.withLock{()->Bool in
            let key=task.taskIdentifier,count=redirects[key] ?? 0
            guard count<Self.maximumRedirects else{return false}
            if redirects[key]==nil,redirects.count>=Self.maximumTrackedTasks {
                let overflow=redirects.count-Self.maximumTrackedTasks+1
                for oldest in redirects.keys.sorted().prefix(overflow){redirects.removeValue(forKey:oldest)}
            }
            redirects[key]=count+1;return true
        }
        if !allowed {recordRejectedRedirect(task,response)}
        completionHandler(allowed ? Self.sanitized(request):nil)
        transportTrace?.redirect(taskID:task.taskIdentifier,response:response,newURL:request.url,
            allowed:allowed,denial:allowed ? "none":"hopLimit",verdict:verdict)
    }

    func urlSession(_ session:URLSession,task:URLSessionTask,didFinishCollecting metrics:URLSessionTaskMetrics) {
        transportTrace?.metrics(taskID:task.taskIdentifier,metrics)
    }
    func urlSession(_ session:URLSession,task:URLSessionTask,didCompleteWithError error:Error?){
        lock.withLock{_ = redirects.removeValue(forKey:task.taskIdentifier)}
        transportTrace?.completed(taskID:task.taskIdentifier,error:error)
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

/// Request authority is independent of its waiting consumers. A retained HTTP
/// owner may finish after one waiter exits; an explicit retired owner cannot
/// publish even if its transport observes cancellation late.
nonisolated final class SharedPlaybackFlightAuthority: @unchecked Sendable {
    private enum Phase {case running,completed,retired}
    let id:UUID
    private let lock=NSLock()
    private var phase:Phase = .running
    private var consumers=Set<UUID>()
    init(id:UUID=UUID()){self.id=id}
    var permitsConsumption:Bool{lock.withLock{phase != .retired}}
    #if DEBUG
    var consumerCount:Int{lock.withLock{consumers.count}}
    #endif
    func beginConsumer()->UUID?{
        lock.withLock{guard phase != .retired else{return nil};let token=UUID();consumers.insert(token);return token}
    }
    func endConsumer(_ token:UUID){lock.withLock{_ = consumers.remove(token)}}
    /// Normal completion seals further publication, but existing waiters still
    /// receive the completed result. No caller may revive a retired owner.
    func complete(){lock.withLock{if phase == .running{phase = .completed}}}
    func retire(){lock.withLock{phase = .retired}}
    /// Run only synchronous owner-local cache mutation under this fence. Never
    /// suspend, invoke transport, or enter another actor while holding it.
    @discardableResult func performPublication(_ body:()->Void)->Bool{
        lock.withLock{guard phase == .running else{return false};body();return true}
    }
}

/// A real existing transport Task, with explicit owner lifetime instead of
/// equating waiter cancellation with HTTP cancellation. The registry remains
/// in the caller's existing actor. This does not add another transport, timer,
/// retry, or speculative request, and never auto-retires the last waiter.
nonisolated final class SharedPlaybackTransportFlight<Value:Sendable,Failure:Error>: @unchecked Sendable {
    let authority:SharedPlaybackFlightAuthority
    let task:Task<Value,Failure>
    var id:UUID{authority.id}
    init(authority:SharedPlaybackFlightAuthority,task:Task<Value,Failure>){self.authority=authority;self.task=task}
    convenience init(id:UUID=UUID(),task:Task<Value,Failure>){self.init(authority:.init(id:id),task:task)}
    func complete(){authority.complete()}
    func retire(){authority.retire();task.cancel()}
    /// Retained/coalesced mobile flight: exit this consumer promptly without
    /// cancelling the shared HTTP owner or any child stage.
    func retainedValue() async throws->Value {
        try Task.checkCancellation()
        guard let consumer=authority.beginConsumer() else{throw CancellationError()}
        defer{authority.endConsumer(consumer)}
        let waiter=PendingTaskWaiter<Value>()
        Task {switch await task.result{case .success(let value):waiter.succeed(value);case .failure(let error):waiter.fail(error)}}
        let value=try await withTaskCancellationHandler {
            try await waiter.value()
        } onCancel:{waiter.fail(CancellationError())}
        try Task.checkCancellation()
        guard authority.permitsConsumption else{throw CancellationError()}
        return value
    }
}

nonisolated extension SharedPlaybackTransportFlight where Failure == Never {
    /// Existing desktop exclusive ownership: cancel the actual task and drain
    /// its completion. The caller still checks its captured scope afterwards.
    func exclusiveValue() async->Value {
        let consumer=authority.beginConsumer()
        defer{if let consumer{authority.endConsumer(consumer)}}
        return await withTaskCancellationHandler{await task.value}onCancel:{self.retire()}
    }
}

nonisolated final class PendingTaskWaiter<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?
    private var result: Result<Value, Error>?
    func value() async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            let existing: Result<Value, Error>? = lock.withLock {
                if let result { return result }
                self.continuation = continuation
                return nil
            }
            if let existing { continuation.resume(with: existing) }
        }
    }
    func succeed(_ value: Value) { complete(.success(value)) }
    func fail(_ error: Error) { complete(.failure(error)) }
    private func complete(_ result: Result<Value, Error>) {
        let continuation: CheckedContinuation<Value, Error>? = lock.withLock {
            guard self.result == nil else { return nil }
            self.result = result
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume(with: result)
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
    /// Wait on the already-admitted request, not on a wrapper task. The
    /// caller owns retirement: a timed-out observer must not cancel a foreign
    /// retained transport flight. Cancellation remains distinct from timeout.
    static func result<Value: Sendable, Failure: Error>(of task: Task<Value, Failure>,
        within nanoseconds: UInt64) async throws -> Result<Value, Failure>? {
        try Task.checkCancellation()
        let finished = await finishes(task, within: nanoseconds)
        try Task.checkCancellation()
        guard finished else { return nil }
        return await task.result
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
    /// Legacy one-byte and throughput probes keep their existing short-read behavior.
    /// Audio initializer proof additionally needs full strict-range bytes and clean EOF.
    static func expectedPrefixByteCount(_ http:HTTPURLResponse,limit:Int,smallBareHostLimit:Int=0,requireExactPrefix:Bool=false)->Int? {
        if requireExactPrefix {
            guard http.statusCode==206,limit>0 else{return nil}
            if let encoding=http.value(forHTTPHeaderField:"Content-Encoding")?.trimmingCharacters(in:.whitespacesAndNewlines).lowercased(),
               !encoding.isEmpty,encoding != "identity" {return nil}
        }
        let expected:Int
        if http.statusCode==206,
           let value=http.value(forHTTPHeaderField:"Content-Range")?.lowercased(),
           value.hasPrefix("bytes ") {
            let parts=value.dropFirst(6).split(separator:"/",omittingEmptySubsequences:false)
            guard parts.count==2 else{return nil}
            let bounds=parts[0].split(separator:"-",omittingEmptySubsequences:false)
            guard bounds.count==2,bounds[0]=="0",let end=Int(bounds[1]),
                  end>=0,end<limit else{return nil}
            expected=end+1
            if requireExactPrefix,
               (!bounds[1].utf8.allSatisfy({$0>=0x30 && $0<=0x39}) || !parts[1].utf8.allSatisfy({$0>=0x30 && $0<=0x39})) {return nil}
            if parts[1]=="*" {
                guard !requireExactPrefix,expected==limit else{return nil}
            } else {
                guard let total=Int(parts[1]),total>end,expected==min(total,limit) else{return nil}
            }
            if http.expectedContentLength>=0,http.expectedContentLength != Int64(expected){return nil}
        } else if http.statusCode==200,smallBareHostLimit>0,
                  http.expectedContentLength>0,http.expectedContentLength<=Int64(smallBareHostLimit){
            expected=Int(http.expectedContentLength)
        } else{return nil}
        if requireExactPrefix {
            guard expected==limit else{return nil}
            if let length=http.value(forHTTPHeaderField:"Content-Length")?.trimmingCharacters(in:.whitespacesAndNewlines),
               (length.isEmpty || !length.utf8.allSatisfy({$0>=0x30 && $0<=0x39}) || Int(length) != expected){return nil}
        }
        return expected
    }

    static func countPrefix<S:AsyncSequence>(_ bytes:S,expected:Int,requireExactPrefix:Bool=false,onVerifiedFirstByte:(@Sendable()->Void)?=nil) async throws->Int where S.Element==UInt8 {
        try Task.checkCancellation()
        var count=0
        for try await _ in bytes {
            count += 1
            if count==1,requireExactPrefix{try Task.checkCancellation();onVerifiedFirstByte?()}
            if count>expected{try Task.checkCancellation();return 0}
            if count==expected && !requireExactPrefix{break}
            if count % 4096 == 0 {try Task.checkCancellation()}
        }
        try Task.checkCancellation()
        return count==expected ? count:0
    }

    /// Experimental only: bytes obtained by this exact bounded request's
    /// strict 206 response and natural EOF. No transport/owner is implied.
    struct VerifiedPayload:Sendable,CustomStringConvertible,CustomDebugStringConvertible {
        let source:URL
        let totalLength:Int64
        let strongETag:String
        let bytes:Data
        let verifiedAt:ContinuousClock.Instant
        fileprivate init(source:URL,totalLength:Int64,strongETag:String,bytes:Data) {
            self.source=source;self.totalLength=totalLength;self.strongETag=strongETag;self.bytes=bytes
            verifiedAt=ContinuousClock.now
        }
        var isFresh:Bool {ContinuousClock.now < verifiedAt.advanced(by:.seconds(1))}
        var description:String {"VerifiedAudioPrefix(bytes=\(bytes.count))"}
        var debugDescription:String {description}
    }

    /// No extra request. Missing representation proof leaves the existing probe
    /// result valid for reachability, but MUST NOT produce reusable bytes.
    static func captureStrictPayload<S:AsyncSequence>(_ bytes:S,request:URLRequest,response:HTTPURLResponse,
        limit:Int,onVerifiedFirstByte:(@Sendable()->Void)?=nil) async throws -> (count:Int,payload:VerifiedPayload?) where S.Element==UInt8 {
        guard let expected=expectedPrefixByteCount(response,limit:limit,requireExactPrefix:true) else{return(0,nil)}
        let range=HTTPByteRange(start:0,endInclusive:Int64(expected)-1)
        guard expected>1,expected<=MPVAudioStartupPrecheck.maxInitializationProbeBytes,
            let url=request.url,response.url?.absoluteString==url.absoluteString,
            BiliDeclaredMediaPolicy.acceptsRelay(url),SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL(url),
            request.httpMethod=="GET",!request.httpShouldHandleCookies,request.httpBody==nil,request.httpBodyStream==nil,
            request.value(forHTTPHeaderField:"Cookie")==nil,
            request.value(forHTTPHeaderField:"Authorization")==nil,
            request.value(forHTTPHeaderField:"Proxy-Authorization")==nil,
            request.value(forHTTPHeaderField:"If-Range")==nil,
            request.value(forHTTPHeaderField:"Accept-Encoding")=="identity",
            request.value(forHTTPHeaderField:"Range")=="bytes=0-\(range.endInclusive)",
            let headers=try? HLSRemoteObjectIdentityValidator.validateStrict(response,requestedRange:range,
                expectedTotalLength:nil,expectedStrongETag:nil,requireStrongETag:true),
            let total=headers.totalLength,total>Int64(expected),let etag=headers.strongETag
        else{return(try await countPrefix(bytes,expected:expected,requireExactPrefix:true,onVerifiedFirstByte:onVerifiedFirstByte),nil)}
        var retained=Data()
        retained.reserveCapacity(expected)
        try Task.checkCancellation()
        for try await byte in bytes {
            guard retained.count<expected else{try Task.checkCancellation();return(0,nil)}
            retained.append(byte)
            if retained.count==1 {try Task.checkCancellation();onVerifiedFirstByte?()}
        }
        try Task.checkCancellation()
        guard retained.count==expected else{return(0,nil)}
        return(expected,VerifiedPayload(source:url,totalLength:total,strongETag:etag,bytes:retained))
    }

    static func read(_ request:URLRequest,limit:Int,smallBareHostLimit:Int=0,requireExactPrefix:Bool=false,onVerifiedFirstByte:(@Sendable()->Void)?=nil,
        onVerifiedPayload:(@Sendable(VerifiedPayload)->Void)?=nil,taskDelegate:(any URLSessionTaskDelegate)?=nil,session:URLSession) async throws -> (response:HTTPURLResponse,count:Int){
        try Task.checkCancellation()
        let (bytes,response)=try await session.bytes(for:request,delegate:taskDelegate)
        let task=bytes.task
        defer{task.cancel()}
        guard let http=response as? HTTPURLResponse else{throw URLError(.badServerResponse)}
        guard let expected=expectedPrefixByteCount(http,limit:limit,smallBareHostLimit:smallBareHostLimit,requireExactPrefix:requireExactPrefix) else{return (http,0)}
        return try await withTaskCancellationHandler {
            if requireExactPrefix,let onVerifiedPayload {
                let captured=try await captureStrictPayload(bytes,request:request,response:http,limit:limit,
                    onVerifiedFirstByte:onVerifiedFirstByte)
                try Task.checkCancellation()
                if let payload=captured.payload {onVerifiedPayload(payload)}
                return(http,captured.count)
            }
            return(http,try await countPrefix(bytes,expected:expected,requireExactPrefix:requireExactPrefix,onVerifiedFirstByte:onVerifiedFirstByte))
        } onCancel:{task.cancel()}
    }
}

/// Serializes ephemeral probe `URLSession` invalidation against concurrent `bytes(for:)` calls.
/// Calling `URLSession.bytes(for:)` on an already-invalidated session throws an uncatchable
/// Objective-C `NSInvalidArgumentException` (`-[__NSURLSessionLocal taskForClassInfo:]`).
nonisolated final class SharedProbeURLSessionLease: Sendable {
    private struct State: Sendable {
        var inFlightCount: Int = 0
        var isInvalidated: Bool = false
        var didCallInvalidate: Bool = false
    }

    private let session: URLSession
    private let stateLock = OSAllocatedUnfairLock(initialState: State())

    init(session: URLSession) {
        self.session = session
    }

    func read(
        _ request: URLRequest,
        limit: Int,
        smallBareHostLimit: Int = 0,
        requireExactPrefix: Bool = false,
        onVerifiedFirstByte: (@Sendable () -> Void)? = nil,
        onVerifiedPayload: (@Sendable (SharedBoundedPrefixProbe.VerifiedPayload) -> Void)? = nil,
        taskDelegate: (any URLSessionTaskDelegate)? = nil
    ) async throws -> (response: HTTPURLResponse, count: Int) {
        try Task.checkCancellation()
        let admitted = stateLock.withLock { state -> Bool in
            guard !state.isInvalidated else { return false }
            state.inFlightCount += 1
            return true
        }
        guard admitted else { throw CancellationError() }
        defer {
            let shouldInvalidateNow = stateLock.withLock { state -> Bool in
                state.inFlightCount = max(0, state.inFlightCount - 1)
                guard state.isInvalidated, state.inFlightCount == 0, !state.didCallInvalidate else { return false }
                state.didCallInvalidate = true
                return true
            }
            if shouldInvalidateNow {
                session.invalidateAndCancel()
            }
        }
        return try await SharedBoundedPrefixProbe.read(
            request,
            limit: limit,
            smallBareHostLimit: smallBareHostLimit,
            requireExactPrefix: requireExactPrefix,
            onVerifiedFirstByte: onVerifiedFirstByte,
            onVerifiedPayload: onVerifiedPayload,
            taskDelegate: taskDelegate,
            session: session
        )
    }

    func invalidate() {
        let shouldInvalidateNow = stateLock.withLock { state -> Bool in
            state.isInvalidated = true
            guard state.inFlightCount == 0, !state.didCallInvalidate else { return false }
            state.didCallInvalidate = true
            return true
        }
        if shouldInvalidateNow {
            session.invalidateAndCancel()
        }
    }
}


/// Fixed passive trace source classification for same-attempt startup PlayURL resolution.
nonisolated struct SharedForegroundPlayURLTiming: Sendable {
    let startedAt: Double
    var scopeBegin: Double?
    var scopeEnd: Double?
    var cacheBegin: Double?
    var cacheEnd: Double?
    var pendingBegin: Double?
    var pendingEnd: Double?
    var requestBegin: Double?
    var requestAdmitted: Double?
    var resultAt: Double?

    static func span(_ start: Double?, _ end: Double?) -> String {
        guard let start, let end, start.isFinite, end.isFinite, end >= start else { return "unknown" }
        return String(format: "%.1f", (end-start)*1000)
    }

    func fields(readyAt: Double) -> String {
        let span = Self.span
        return [
            "totalMs=\(span(startedAt,readyAt))",
            "scopeMs=\(span(scopeBegin,scopeEnd))",
            "cacheMs=\(span(cacheBegin,cacheEnd))",
            "pendingMs=\(span(pendingBegin,pendingEnd))",
            "preRequestMs=\(span(startedAt,requestBegin))",
            "requestAdmissionMs=\(span(requestBegin,requestAdmitted))",
            "requestMs=\(span(requestBegin,resultAt))",
            "resultToReadyMs=\(span(resultAt,readyAt))"
        ].joined(separator: " ")
    }
}

nonisolated enum StartupPlayURLTraceSource: String, Sendable, Equatable {
    case cacheReady
    case pending
    case foreground
    case unknown
}

/// Request-scoped passive monotonic HTTP & coordinator provenance observer for
/// exact-owner startup PlayURL requests. Bound strictly via `@TaskLocal`; never
/// stores raw URLs, headers, cookies, tokens, or account IDs.
/// `singleObservedOwnerHTTPResumeAt`/`singleObservedOwnerHTTPFinishAt` record ONLY
/// a single observed owner-task `(bvid, cid)`-proven PlayURL HTTP request whose
/// `URLSessionDataTask` completed with HTTP 2xx, without races, retries, losing
/// legs, webpage/PGC activity, coordinator cache/pending joins, or lower
/// `BiliReadRequestCoalescer` joins. They NEVER represent winning/adopted HTTP
/// identity or full end-to-end RTT.
nonisolated final class BiliPlayURLRequestTraceContext: @unchecked Sendable {
    @TaskLocal static var current: BiliPlayURLRequestTraceContext?

    enum CoordinatorOrigin: String, Sendable, Equatable {
        case exactMemory
        case pendingJoin
        case ownerRequest
    }

    enum OwnerStage:Sendable {case decodeStart,decodeFinish,decodeReturned,wbiSelection,coordinatorPublish,coordinatorResume}
    struct Snapshot: Equatable, Sendable {
        /// Single observed owner-task PlayURL HTTP resume/finish timestamps only;
        /// never winning/adopted HTTP identity or full RTT.
        let singleObservedOwnerHTTPResumeAt: Double?
        let singleObservedOwnerHTTPFinishAt: Double?
        let matchedRequestCount: Int
        let envelopeStartAt: Double?
        let envelopeEndAt: Double?
        let coordinatorOrigin: CoordinatorOrigin?
        let coordinatorPendingJoinBeginAt: Double?
        let coordinatorPendingJoinEndAt: Double?
        var singleOwnerDecodeStartAt:Double?=nil
        var singleOwnerDecodeFinishAt:Double?=nil
        var singleOwnerDecodeReturnedAt:Double?=nil
        var singleOwnerWBISelectionAt:Double?=nil
        var singleOwnerCoordinatorPublishAt:Double?=nil
        var singleOwnerCoordinatorResumeAt:Double?=nil
    }

    let expectedBVID: String
    let expectedCID: Int
    private struct RequestRecord {
        let resumeAt: Double
        var finishAt: Double?
        var succeeded: Bool = false
    }
    private struct State {
        var requests: [UUID: RequestRecord] = [:]
        var matchedRequestCount: Int = 0
        var hasUnprovenPlayURLActivity: Bool = false
        var firstResumeAt: Double?
        var lastFinishAt: Double?
        var coordinatorOrigin: CoordinatorOrigin?
        var coordinatorPendingJoinBeginAt: Double?
        var coordinatorPendingJoinEndAt: Double?
        var ownerDecodeStartAt:Double?
        var ownerDecodeFinishAt:Double?
        var ownerDecodeReturnedAt:Double?
        var ownerWBISelectionAt:Double?
        var ownerCoordinatorPublishAt:Double?
        var ownerCoordinatorResumeAt:Double?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(bvid: String, cid: Int) {
        self.expectedBVID = bvid
        self.expectedCID = cid
    }

    /// Requires BOTH exact `bvid` and exact `cid` query parameters on PlayURL
    /// endpoints. Webpage `/video/<bvid>` (no CID proof) and PGC requests missing
    /// `bvid` return `false` so they stay explicitly `"unknown"`.
    static func matchesIdentity(_ request: URLRequest, bvid: String, cid: Int) -> Bool {
        guard !bvid.isEmpty, cid > 0, let url = request.url else { return false }
        let path = url.path
        guard path == "/x/player/wbi/playurl"
            || path == "/x/player/playurl"
            || path == "/pgc/player/web/playurl"
            || path == "/pgc/player/web/v2/playurl",
            let query = url.query, !query.isEmpty
        else { return false }
        var foundCID: String?
        var foundBVID: String?
        for pair in query.split(separator: "&", omittingEmptySubsequences: true) {
            guard let eq = pair.firstIndex(of: "=") else { continue }
            let k = pair[..<eq]
            let v = pair[pair.index(after: eq)...]
            if k == "cid" { foundCID = String(v) }
            else if k == "bvid" { foundBVID = String(v) }
        }
        return foundCID == String(cid) && foundBVID == bvid
    }

    /// Returns true when `request` is a PGC PlayURL request lacking `bvid` proof
    /// (matching `cid` or omitting `cid`), so it can be marked unproven without
    /// misattributing unrelated CIDs or non-PlayURL reads.
    static func isUnprovenPGCPlayURLRequest(_ request: URLRequest, cid: Int) -> Bool {
        guard cid > 0, let url = request.url else { return false }
        let path = url.path
        guard path == "/pgc/player/web/playurl" || path == "/pgc/player/web/v2/playurl" else { return false }
        guard let query = url.query, !query.isEmpty else { return true }
        var foundCID: String?
        for pair in query.split(separator: "&", omittingEmptySubsequences: true) {
            guard let eq = pair.firstIndex(of: "=") else { continue }
            if pair[..<eq] == "cid" { foundCID = String(pair[pair.index(after: eq)...]) }
        }
        return foundCID == nil || foundCID == String(cid)
    }

    /// True when a lower-layer coalescer join on `request` affects this PlayURL
    /// trace context (either exact `(bvid, cid)` match or matching/unproven PGC).
    static func isTraceRelevantPlayURLRequest(_ request: URLRequest, bvid: String, cid: Int) -> Bool {
        matchesIdentity(request, bvid: bvid, cid: cid) || isUnprovenPGCPlayURLRequest(request, cid: cid)
    }

    @discardableResult
    func beginResume(for request: URLRequest, at: Double = CACurrentMediaTime()) -> UUID? {
        guard at.isFinite else { return nil }
        guard Self.matchesIdentity(request, bvid: expectedBVID, cid: expectedCID) else {
            if Self.isUnprovenPGCPlayURLRequest(request, cid: expectedCID) {
                state.withLock { $0.hasUnprovenPlayURLActivity = true }
            }
            return nil
        }
        let token = UUID()
        state.withLock { s in
            s.requests[token] = RequestRecord(resumeAt: at, finishAt: nil, succeeded: false)
            s.matchedRequestCount += 1
            if let existing = s.firstResumeAt {
                s.firstResumeAt = min(existing, at)
            } else {
                s.firstResumeAt = at
            }
        }
        return token
    }

    func recordFinish(token: UUID?, succeeded: Bool = true, at: Double = CACurrentMediaTime()) {
        guard let token, at.isFinite else { return }
        state.withLock { s in
            guard var record = s.requests[token], record.finishAt == nil else { return }
            guard at >= record.resumeAt else { return }
            record.finishAt = at
            record.succeeded = succeeded
            s.requests[token] = record
            if let existing = s.lastFinishAt {
                s.lastFinishAt = max(existing, at)
            } else {
                s.lastFinishAt = at
            }
        }
    }

    /// Passive same exact owner timeline. The final snapshot suppresses all
    /// stage stamps on retries, hedges, pending/cache joins and missing proof.
    func ownerDecodeObserver(for request:URLRequest)->(@Sendable (Bool,Double)->Void)? {
        guard Self.matchesIdentity(request,bvid:expectedBVID,cid:expectedCID) else{return nil}
        return {[self] started,at in
            recordOwnerStage(started ? .decodeStart:.decodeFinish,bvid:expectedBVID,cid:expectedCID,at:at)
        }
    }
    func recordOwnerDecodeReturned(_ request:URLRequest,at:Double=CACurrentMediaTime()) {
        guard Self.matchesIdentity(request,bvid:expectedBVID,cid:expectedCID) else{return}
        recordOwnerStage(.decodeReturned,bvid:expectedBVID,cid:expectedCID,at:at)
    }
    func recordOwnerStage(_ stage:OwnerStage,bvid:String,cid:Int,at:Double=CACurrentMediaTime()) {
        guard bvid==expectedBVID,cid==expectedCID,at.isFinite else{return}
        state.withLock { s in
            guard !s.hasUnprovenPlayURLActivity,s.coordinatorOrigin == .ownerRequest,
                  s.matchedRequestCount==1,s.requests.count==1,
                  let request=s.requests.values.first,request.succeeded,
                  let finish=request.finishAt,at>=finish else{return}
            switch stage {
            case .decodeStart:
                guard s.ownerDecodeStartAt==nil else{return};s.ownerDecodeStartAt=at
            case .decodeFinish:
                guard let start=s.ownerDecodeStartAt,at>=start,s.ownerDecodeFinishAt==nil else{return}
                s.ownerDecodeFinishAt=at
            case .decodeReturned:
                guard let finish=s.ownerDecodeFinishAt,at>=finish,s.ownerDecodeReturnedAt==nil else{return}
                s.ownerDecodeReturnedAt=at
            case .wbiSelection:
                guard let decode=s.ownerDecodeReturnedAt,at>=decode,s.ownerWBISelectionAt==nil else{return}
                s.ownerWBISelectionAt=at
            case .coordinatorPublish:
                guard let decode=s.ownerDecodeReturnedAt,at>=(s.ownerWBISelectionAt ?? decode),
                      s.ownerCoordinatorPublishAt==nil else{return}
                s.ownerCoordinatorPublishAt=at
            case .coordinatorResume:
                guard let publish=s.ownerCoordinatorPublishAt,at>=publish,
                      s.ownerCoordinatorResumeAt==nil else{return}
                s.ownerCoordinatorResumeAt=at
            }
        }
    }
    func recordUnprovenPlayURLActivity() {
        state.withLock { $0.hasUnprovenPlayURLActivity = true }
    }

    func recordCoordinatorExactMemoryHit(bvid: String, cid: Int) {
        guard bvid == expectedBVID, cid == expectedCID else { return }
        state.withLock { s in
            if s.coordinatorOrigin == nil { s.coordinatorOrigin = .exactMemory }
        }
    }

    func recordCoordinatorPendingJoin(bvid: String, cid: Int, beginAt: Double, endAt: Double) {
        guard bvid == expectedBVID, cid == expectedCID, beginAt.isFinite, endAt.isFinite, endAt >= beginAt else { return }
        state.withLock { s in
            if s.coordinatorOrigin == nil {
                s.coordinatorOrigin = .pendingJoin
                s.coordinatorPendingJoinBeginAt = beginAt
                s.coordinatorPendingJoinEndAt = endAt
            }
        }
    }

    func recordCoordinatorOwnerRequest(bvid: String, cid: Int) {
        guard bvid == expectedBVID, cid == expectedCID else { return }
        state.withLock { s in
            if s.coordinatorOrigin == nil { s.coordinatorOrigin = .ownerRequest }
        }
    }

    func snapshot() -> Snapshot {
        state.withLock { s in
            let isSingleCompletedHTTP: Bool = {
                guard !s.hasUnprovenPlayURLActivity,
                      s.matchedRequestCount == 1,
                      s.requests.count == 1,
                      let only = s.requests.values.first,
                      only.succeeded,
                      let finishAt = only.finishAt,
                      finishAt >= only.resumeAt,
                      s.coordinatorOrigin != .exactMemory,
                      s.coordinatorOrigin != .pendingJoin
                else { return false }
                return true
            }()
            let singleResume = isSingleCompletedHTTP ? s.requests.values.first?.resumeAt : nil
            let singleFinish = isSingleCompletedHTTP ? s.requests.values.first?.finishAt : nil
            return Snapshot(
                singleObservedOwnerHTTPResumeAt: singleResume,
                singleObservedOwnerHTTPFinishAt: singleFinish,
                matchedRequestCount: s.matchedRequestCount,
                envelopeStartAt: s.matchedRequestCount > 0 ? s.firstResumeAt : nil,
                envelopeEndAt: s.matchedRequestCount > 0 ? s.lastFinishAt : nil,
                coordinatorOrigin: s.coordinatorOrigin,
                coordinatorPendingJoinBeginAt: s.coordinatorPendingJoinBeginAt,
                coordinatorPendingJoinEndAt: s.coordinatorPendingJoinEndAt,
                singleOwnerDecodeStartAt:isSingleCompletedHTTP ? s.ownerDecodeStartAt:nil,
                singleOwnerDecodeFinishAt:isSingleCompletedHTTP ? s.ownerDecodeFinishAt:nil,
                singleOwnerDecodeReturnedAt:isSingleCompletedHTTP ? s.ownerDecodeReturnedAt:nil,
                singleOwnerWBISelectionAt:isSingleCompletedHTTP ? s.ownerWBISelectionAt:nil,
                singleOwnerCoordinatorPublishAt:isSingleCompletedHTTP ? s.ownerCoordinatorPublishAt:nil,
                singleOwnerCoordinatorResumeAt:isSingleCompletedHTTP ? s.ownerCoordinatorResumeAt:nil)
        }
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
    // Measurement-only admissions are never evidence of a physical tap or authorization.
    var measurementOnly:Bool = false
    func matches(bvid:String,cid:Int?,now:Double) -> Bool {
        self.bvid==bvid && (self.cid==nil || cid==nil || self.cid==cid)
            && now.isFinite && now>=at && now-at<=30
    }
}
/// A receipt carries measurement identity only, never permission or playback input.
nonisolated struct StartupRouteMeasurementReceipt: Hashable, Sendable {
    let routeID:UUID
    let ownerID:UUID
    let measurementID:UUID?
    let bvid:String
    let expectedCID:Int?
}
/// The actual card callback passes its exact receipt through synchronous route
/// selection and child Tasks; unrelated direct routes never consume it.
enum StartupAcceptedActionContext {
    @TaskLocal static var intent:StartupTapIntent?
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
    /// Seed only the initial baseline once video playback is ready and unpaused.
    /// Never advances on its own; progression still requires a subsequent strictly
    /// greater finite `position > baseline + 0.001` observation.
    @discardableResult
    mutating func seedBaseline(position:Double,videoReady:Bool)->Bool {
        guard baseline==nil,advancingAt==nil,videoReady,position.isFinite,position>=0 else{return false}
        self.baseline=position
        return true
    }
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
/// Same qualification and cache labels on all three targets. Counts completed
/// drawable-qualified taps only, not API calls, bytes, failed opens or resumes.
nonisolated struct StartupQualifiedCacheOutcomes: Equatable, Sendable {
    private(set) var ready = 0, joined = 0, miss = 0, other = 0, unknown = 0
    var total: Int { ready + joined + miss + other + unknown }
    var knownWarmFraction: Double? {
        let known = ready + joined + miss
        return known > 0 ? Double(ready + joined) / Double(known) : nil
    }
    var reportText: String {
        let rate = knownWarmFraction.map { String(format: "%.1f%%", $0 * 100) } ?? "未观测"
        return "首帧证据合格的打开：\(total)；ready=\(ready) joined=\(joined) miss=\(miss) other=\(other) unknown=\(unknown)；已知来源预热比例：\(rate)"
    }
    mutating func record(_ label: String?) {
        switch label {
        case "ready": ready += 1
        case "joined": joined += 1
        case "miss": miss += 1
        case "cacheOther", "unusableFallback": other += 1
        default: unknown += 1
        }
    }
}
nonisolated enum StartupLaunchCacheDisposition: String, Equatable, Sendable {
    case hit
    case miss
    case unknown

    static func from(rawValue: String?) -> Self {
        switch rawValue {
        case "hit", "ready", "joined", "cacheOther":
            return .hit
        case "miss", "unusableFallback":
            return .miss
        default:
            return .unknown
        }
    }

    static func displayTitle(disposition: Self, rawValue: String?) -> String {
        switch disposition {
        case .hit:
            switch rawValue {
            case "ready": return "命中（预热已就绪）"
            case "joined": return "命中（复用预热）"
            default: return "命中"
            }
        case .miss:
            return "未命中"
        case .unknown:
            return "未记录"
        }
    }
}

nonisolated enum StartupLaunchEngineMarker: String, Equatable, Sendable {
    case mpv
    case avplayer
    case unknown

    static func from(rawValue: String?) -> Self {
        guard let normalized = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty else { return .unknown }
        if normalized.contains("mpv") { return .mpv }
        if normalized.contains("avplayer") || normalized.contains("hls") { return .avplayer }
        return .unknown
    }

    var displayTitle: String {
        switch self {
        case .mpv: return "MPV"
        case .avplayer: return "AVPlayer"
        case .unknown: return "未记录"
        }
    }
}

nonisolated enum StartupLaunchTotalEvidenceKind: String, Equatable, Sendable {
    case qualifiedDrawable
    case engineFirstFrameMarker
    case pending
    case failed
    case resumeUnqualifiedFrame
    case excludedResume
    case unrecorded

    var displayTitle: String {
        switch self {
        case .qualifiedDrawable: return "首帧上屏证据"
        case .engineFirstFrameMarker: return "引擎首帧标记"
        case .pending: return "等待首帧"
        case .failed: return "未成功起播"
        case .resumeUnqualifiedFrame: return "续播首帧信号（目标位置未验证）"
        case .excludedResume: return "旧版未记录续播耗时"
        case .unrecorded: return "未记录"
        }
    }
}

nonisolated enum StartupSubmitCaliber: String, Equatable, Sendable {
    case nativeLoadfile
    case enqueued
    case unrecorded

    var displayTitle: String {
        switch self {
        case .nativeLoadfile: return "底层 loadfile"
        case .enqueued: return "入队（非底层 loadfile）"
        case .unrecorded: return "未记录"
        }
    }
}

nonisolated struct StartupResumeMeasurement: Equatable, Sendable {
    let tap: StartupTapIntent
    let owner: UUID
    let cid: Int
    let attempt: UUID
    let target: Double
}
// Written synchronously by the native command queue at the authorized seek call.
// A pending MainActor notification must not let a newer presentation count as cold.
nonisolated final class StartupLateHistorySeekReceipt: @unchecked Sendable {
    let target: Double
    private let lock = NSLock()
    private var issuedAt: Double?
    init(target: Double) { self.target = target }
    func markIssued(at: Double) {
        lock.lock(); defer { lock.unlock() }
        if issuedAt == nil { issuedAt = at }
    }
    func issuedTime() -> Double? {
        lock.lock(); defer { lock.unlock() }
        return issuedAt
    }
}
nonisolated enum StartupResumeFrameSource: String, Equatable, Sendable {
    case mpvEngine, avplayerEngine, metalDrawable
    var title: String {
        switch self {
        case .mpvEngine: return "MPV 引擎回调"
        case .avplayerEngine: return "AVPlayer 首帧回调"
        case .metalDrawable: return "Metal drawable 已呈现"
        }
    }
}

nonisolated struct StartupLaunchDiagnosticsSnapshot: Equatable, Sendable {
    let ownerID: UUID
    let tapID: UUID
    let bvid: String
    let cid: Int?
    let attemptID: UUID?
    let attemptIndex: Int
    let source: String
    let apiReadyMs: Double?
    let apiReadyUsesReceiveFallback: Bool
    let latestRetryAPIReadyMs: Double?
    let latestRetryPlayURLSource: String?
    let loadSubmittedMs: Double?
    let nativeLoadfileCallMs: Double?
    let fileLoadedMs: Double?
    let audioReadyMs: Double?
    let videoAdvanceMs: Double?
    let qualifiedDrawableMs: Double?
    let engineFirstFrameMarkerMs: Double?
    let restartMarkerMs: Double?
    let detailReadyMs: Double?
    let apiAdmittedMs: Double?
    let viewModelInitMs: Double?
    let totalMs: Double?
    let totalEvidenceKind: StartupLaunchTotalEvidenceKind
    let cacheDisposition: StartupLaunchCacheDisposition
    let rawCacheDisposition: String?
    let playURLSource: String?
    let engineMarker: StartupLaunchEngineMarker
    var initialTargetSeconds: Double? = nil
    var attemptTargetSeconds: Double? = nil
    var lateHistoryTargetSeconds: Double? = nil
    var lateHistorySeekIssuedMs: Double? = nil
    var resumeFrameSource: StartupResumeFrameSource? = nil
    var resumeFrameMs: Double? = nil
    /// Resolved video-open admission, distinct from the optional original tap action.
    var confirmedAdmissionOffsetMs: Double? = nil
    var confirmedAdmissionMeasurementOnly: Bool = false
    var admissionToQualifiedDrawableMs: Double? { admissionInterval(to: qualifiedDrawableMs) }
    var admissionToResumeUnqualifiedFrameMs: Double? { admissionInterval(to: resumeFrameMs) }
    var admissionToEngineMarkerMs: Double? { admissionInterval(to: engineFirstFrameMarkerMs) }
    private func admissionInterval(to end: Double?) -> Double? {
        guard let start=confirmedAdmissionOffsetMs, let end,
              start.isFinite, end.isFinite, start>=0, end>=start else { return nil }
        return end-start
    }
    let isResumeExcluded: Bool
    let failureReason: String?
    let lastAttemptFailureReason: String?
    let invalidationReason: String?

    init(
        ownerID: UUID,
        tapID: UUID,
        bvid: String,
        cid: Int?,
        attemptID: UUID?,
        attemptIndex: Int,
        source: String,
        apiReadyMs: Double?,
        apiReadyUsesReceiveFallback: Bool,
        latestRetryAPIReadyMs: Double?,
        latestRetryPlayURLSource: String?,
        loadSubmittedMs: Double?,
        nativeLoadfileCallMs: Double?,
        fileLoadedMs: Double?,
        audioReadyMs: Double?,
        videoAdvanceMs: Double?,
        qualifiedDrawableMs: Double?,
        engineFirstFrameMarkerMs: Double?,
        restartMarkerMs: Double?,
        detailReadyMs: Double?,
        apiAdmittedMs: Double?,
        viewModelInitMs: Double?,
        totalMs: Double?,
        totalEvidenceKind: StartupLaunchTotalEvidenceKind,
        cacheDisposition: StartupLaunchCacheDisposition,
        rawCacheDisposition: String?,
        playURLSource: String?,
        engineMarker: StartupLaunchEngineMarker,
        isResumeExcluded: Bool,
        failureReason: String?,
        lastAttemptFailureReason: String? = nil,
        invalidationReason: String?
    ) {
        self.ownerID = ownerID
        self.tapID = tapID
        self.bvid = bvid
        self.cid = cid
        self.attemptID = attemptID
        self.attemptIndex = attemptIndex
        self.source = source
        self.apiReadyMs = apiReadyMs
        self.apiReadyUsesReceiveFallback = apiReadyUsesReceiveFallback
        self.latestRetryAPIReadyMs = latestRetryAPIReadyMs
        self.latestRetryPlayURLSource = latestRetryPlayURLSource
        self.loadSubmittedMs = loadSubmittedMs
        self.nativeLoadfileCallMs = nativeLoadfileCallMs
        self.fileLoadedMs = fileLoadedMs
        self.audioReadyMs = audioReadyMs
        self.videoAdvanceMs = videoAdvanceMs
        self.qualifiedDrawableMs = qualifiedDrawableMs
        self.engineFirstFrameMarkerMs = engineFirstFrameMarkerMs
        self.restartMarkerMs = restartMarkerMs
        self.detailReadyMs = detailReadyMs
        self.apiAdmittedMs = apiAdmittedMs
        self.viewModelInitMs = viewModelInitMs
        self.totalMs = totalMs
        self.totalEvidenceKind = totalEvidenceKind
        self.cacheDisposition = cacheDisposition
        self.rawCacheDisposition = rawCacheDisposition
        self.playURLSource = playURLSource
        self.engineMarker = engineMarker
        self.isResumeExcluded = isResumeExcluded
        self.failureReason = failureReason
        self.lastAttemptFailureReason = lastAttemptFailureReason
        self.invalidationReason = invalidationReason
    }

    var effectiveSubmitMs: Double? {
        if let nativeLoadfileCallMs, nativeLoadfileCallMs.isFinite, nativeLoadfileCallMs >= 0 {
            return nativeLoadfileCallMs
        }
        return loadSubmittedMs
    }

    var retryRecoveryIntervalMs: Double? {
        guard let retryMs = latestRetryAPIReadyMs, retryMs.isFinite, retryMs >= 0,
              let firstMs = apiReadyMs, firstMs.isFinite, firstMs >= 0
        else { return nil }
        return retryMs - firstMs
    }

    var submitCaliber: StartupSubmitCaliber {
        if let nativeLoadfileCallMs, nativeLoadfileCallMs.isFinite, nativeLoadfileCallMs >= 0 {
            return .nativeLoadfile
        }
        if let loadSubmittedMs, loadSubmittedMs.isFinite, loadSubmittedMs >= 0 {
            return .enqueued
        }
        return .unrecorded
    }

    func matches(
        ownerID: UUID,
        tapID: UUID,
        bvid: String,
        cid: Int?,
        attemptID: UUID? = nil
    ) -> Bool {
        guard self.ownerID == ownerID,
              self.tapID == tapID,
              !bvid.isEmpty,
              self.bvid == bvid
        else { return false }
        if let expectedCID = cid {
            guard expectedCID > 0 else { return false }
            if let snapshotCID = self.cid {
                guard snapshotCID == expectedCID else { return false }
            }
        } else if self.cid != nil {
            return false
        }
        if let attemptID, self.attemptID != attemptID { return false }
        return true
    }
}

nonisolated enum StartupStageMeasurementState: Equatable, Sendable {
    case sequential(deltaMs: Double)
    case parallel(deltaMs: Double, endOffsetMs: Double)
    case unrecorded
}

nonisolated struct StartupDiagnosticsStageRow: Equatable, Sendable {
    let title: String
    let value: String
    let state: StartupStageMeasurementState
}

nonisolated struct StartupDiagnosticsRow: Equatable, Sendable {
    let title: String
    let value: String
}

nonisolated struct StartupDiagnosticsPresentation: Equatable, Sendable {
    static let unrecordedText = "未记录"
    static let legacyFirstFrameTotalTitle = "原路由首帧计时"
    static let rawRestartMarkerTitle = "MPV Restart 原始标记"
    static let submitCaliberTitle = "提交口径"
    static let playURLSourceTitle = "取流来源"
    static let retryAttemptTitle = "重试次数"
    static let initialAPIReadyTitle = "首次取流就绪"
    static let initialPlayURLSourceTitle = "首次取流来源"
    static let retryAPIReadyTitle = "重试取流完成"
    static let retryRecoveryIntervalTitle = "恢复间隔"
    static let retryPlayURLSourceTitle = "当前重试来源"
    static let lastAttemptFailureTitle = "上次尝试失败"
    static let phaseNote = "同次启动单调时钟 6 段拆分；并行阶段会标注早于前项毫秒数，未观测阶段显示未记录（不以 0 ms 代替）。"
    private static let defaultPlayURLSourceTitles: [String: String] = [
        "playableCache": "可播放缓存",
        "playableCachePreferredMiss": "可播放缓存，画质待刷新",
        "playableCacheTargetMiss": "可播放缓存，目标画质待刷新",
        "playableCacheStaleWhileRefresh": "可播放缓存，后台刷新",
        "cache": "缓存",
        "cachePreferredMiss": "缓存，画质待刷新",
        "cacheTargetMiss": "缓存，目标画质待刷新",
        "pendingCache": "预加载结果",
        "pendingCachePreferredMiss": "预加载结果，画质待刷新",
        "pendingCacheTargetMiss": "预加载结果，目标画质待刷新",
        "pendingCacheStaleWhileRefresh": "预加载结果，后台刷新",
        "detailWarmCache": "详情预热缓存",
        "network": "网络请求",
        "foreground": "前台请求",
        "preload": "预加载",
        "playableCacheFallbackAfterNetworkFailure": "可播放缓存降级",
        "cacheFallbackAfterNetworkFailure": "缓存降级",
        "pendingCacheFallbackAfterNetworkFailure": "预加载缓存降级",
        "stalePlayableCacheAfterNetworkFailure": "过期可播放缓存降级",
        "memoryPlayableCacheAfterNetworkFailure": "内存可播放缓存降级",
        "startupRecovery": "启动取流恢复",
        "networkRecovery": "完整取流恢复",
        "networkOrCache": "网络/缓存",
    ]
    static func defaultPlayURLSourceTitle(_ source: String?) -> String {
        guard let trimmed = source?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else { return unrecordedText }
        return defaultPlayURLSourceTitles[trimmed] ?? trimmed
    }
    static func formatAPIReadyOffset(_ snapshot: StartupLaunchDiagnosticsSnapshot?) -> String {
        guard let ms = snapshot?.apiReadyMs, ms.isFinite, ms >= 0 else { return unrecordedText }
        let base = "距点击 +\(Int(ms.rounded())) ms"
        return snapshot?.apiReadyUsesReceiveFallback == true ? "\(base)（接收时刻）" : base
    }
    static let stageTitles: [String] = [
        "点击 → 取流完成",
        "取流完成 → 播放器提交",
        "提交 → 文件打开",
        "文件打开 → 音频就绪",
        "音频就绪 → 视频推进",
        "视频推进 → 首帧上屏证据",
    ]

    let totalText: String
    let totalEvidenceKind: StartupLaunchTotalEvidenceKind
    let totalMs: Double?
    let legacyFirstFrameTotalMs: Int?
    let stageRows: [StartupDiagnosticsStageRow]
    let contextRows: [StartupDiagnosticsRow]
    let snapshot: StartupLaunchDiagnosticsSnapshot?

    var exportLines: [String] {
        var lines: [String] = [
            "总首帧：\(totalText)",
            Self.phaseNote,
        ]
        lines.append(contentsOf: stageRows.map { "\($0.title)：\($0.value)" })
        lines.append(contentsOf: contextRows.map { "\($0.title)：\($0.value)" })
        return lines
    }

    static func formatMilliseconds(_ value: Double) -> String {
        "\(Int(value.rounded())) ms"
    }

    static func formatOffsetMilliseconds(_ value: Double?) -> String {
        guard let value, value.isFinite, value >= 0 else { return unrecordedText }
        return "距点击 +\(Int(value.rounded())) ms"
    }

    static func evaluateStage(
        title: String,
        startMs: Double?,
        endMs: Double?,
        isExcluded: Bool
    ) -> StartupDiagnosticsStageRow {
        guard !isExcluded,
              let startMs, let endMs,
              startMs.isFinite, endMs.isFinite,
              startMs >= 0, endMs >= 0
        else {
            return StartupDiagnosticsStageRow(title: title, value: unrecordedText, state: .unrecorded)
        }
        let delta = endMs - startMs
        if delta < 0 {
            let leadMs = max(1, Int((-delta).rounded()))
            let endOffset = Int(endMs.rounded())
            return StartupDiagnosticsStageRow(
                title: title,
                value: "并行（早于前项 \(leadMs) ms · 距点击 +\(endOffset) ms）",
                state: .parallel(deltaMs: delta, endOffsetMs: endMs))
        }
        return StartupDiagnosticsStageRow(
            title: title,
            value: formatMilliseconds(delta),
            state: .sequential(deltaMs: delta))
    }

    static func make(
        snapshot: StartupLaunchDiagnosticsSnapshot?,
        legacyFirstFrameTotalMs: Int? = nil,
        fallbackEngine: StartupLaunchEngineMarker = .unknown,
        isPending: Bool = false,
        didFail: Bool = false,
        isResume: Bool = false,
        playURLSourceFormatter: ((String?) -> String)? = nil
    ) -> Self {
        let excluded = snapshot?.isResumeExcluded == true
        let totalKind: StartupLaunchTotalEvidenceKind
        let totalMs: Double?
        let totalText: String

        if let snapshot {
            if excluded {
                totalKind = .excludedResume
                totalMs = nil
                totalText = totalKind.displayTitle
            } else if let ms = snapshot.resumeFrameMs, ms.isFinite, ms >= 0,
                      snapshot.resumeFrameSource != nil {
                totalKind = .resumeUnqualifiedFrame
                totalMs = ms
                totalText = "\(formatMilliseconds(ms))（\(totalKind.displayTitle)）"
            } else if let qualified = snapshot.qualifiedDrawableMs, qualified.isFinite, qualified >= 0 {
                totalKind = .qualifiedDrawable
                totalMs = qualified
                totalText = "\(formatMilliseconds(qualified))（\(totalKind.displayTitle)）"
            } else if let engineMarkerMs = snapshot.engineFirstFrameMarkerMs,
                      engineMarkerMs.isFinite, engineMarkerMs >= 0,
                      snapshot.engineMarker != .mpv
            {
                totalKind = .engineFirstFrameMarker
                totalMs = engineMarkerMs
                totalText = "\(formatMilliseconds(engineMarkerMs))（\(totalKind.displayTitle)）"
            } else if snapshot.failureReason != nil || didFail {
                totalKind = .failed
                totalMs = nil
                totalText = totalKind.displayTitle
            } else if snapshot.invalidationReason != nil {
                totalKind = .unrecorded
                totalMs = nil
                totalText = totalKind.displayTitle
            } else if snapshot.lastAttemptFailureReason != nil {
                totalKind = .pending
                totalMs = nil
                totalText = isPending ? "等待首帧（重试中）" : "尝试失败（未确认终态）"
            } else {
                totalKind = .pending
                totalMs = nil
                totalText = totalKind.displayTitle
            }
        } else {
            if didFail {
                totalKind = .failed
                totalMs = nil
                totalText = totalKind.displayTitle
            } else if isPending {
                totalKind = .pending
                totalMs = nil
                totalText = totalKind.displayTitle
            } else {
                totalKind = .unrecorded
                totalMs = nil
                totalText = totalKind.displayTitle
            }
        }

        let tapMs: Double? = snapshot != nil ? 0.0 : nil
        let effectiveSubmitMs = snapshot?.effectiveSubmitMs
        let stageRows: [StartupDiagnosticsStageRow] = [
            evaluateStage(title: stageTitles[0], startMs: tapMs, endMs: snapshot?.apiReadyMs, isExcluded: excluded),
            evaluateStage(title: stageTitles[1], startMs: snapshot?.apiReadyMs, endMs: effectiveSubmitMs, isExcluded: excluded),
            evaluateStage(title: stageTitles[2], startMs: effectiveSubmitMs, endMs: snapshot?.fileLoadedMs, isExcluded: excluded),
            evaluateStage(title: stageTitles[3], startMs: snapshot?.fileLoadedMs, endMs: snapshot?.audioReadyMs, isExcluded: excluded),
            evaluateStage(title: stageTitles[4], startMs: snapshot?.audioReadyMs, endMs: snapshot?.videoAdvanceMs, isExcluded: excluded),
            evaluateStage(title: stageTitles[5], startMs: snapshot?.videoAdvanceMs, endMs: snapshot?.qualifiedDrawableMs, isExcluded: excluded),
        ]

        let effectiveEngine: StartupLaunchEngineMarker = {
            if let snapEngine = snapshot?.engineMarker, snapEngine != .unknown { return snapEngine }
            return fallbackEngine
        }()
        let cacheText = excluded
            ? unrecordedText
            : StartupLaunchCacheDisposition.displayTitle(
                disposition: snapshot?.cacheDisposition ?? .unknown,
                rawValue: snapshot?.rawCacheDisposition)
        let attemptCount = snapshot?.attemptIndex ?? 0
        let isRetryLaunch = !excluded && (attemptCount > 1 || snapshot?.latestRetryAPIReadyMs != nil)
        let formatSource = playURLSourceFormatter ?? Self.defaultPlayURLSourceTitle
        let sourceText: String = {
            guard !excluded, let rawSource = snapshot?.playURLSource, !rawSource.isEmpty else {
                return unrecordedText
            }
            return formatSource(rawSource)
        }()

        let resolvedLegacyTotalMs: Int? = {
            guard !excluded, let legacyFirstFrameTotalMs, legacyFirstFrameTotalMs >= 0 else { return nil }
            return legacyFirstFrameTotalMs
        }()

        var contextRows: [StartupDiagnosticsRow] = [
            StartupDiagnosticsRow(title: "详情就绪", value: excluded ? unrecordedText : formatOffsetMilliseconds(snapshot?.detailReadyMs)),
            StartupDiagnosticsRow(title: "取流准入", value: excluded ? unrecordedText : formatOffsetMilliseconds(snapshot?.apiAdmittedMs)),
            StartupDiagnosticsRow(
                title: isRetryLaunch ? initialAPIReadyTitle : "取流就绪",
                value: excluded ? unrecordedText : formatAPIReadyOffset(snapshot)),
            StartupDiagnosticsRow(title: "VM 初始化", value: excluded ? unrecordedText : formatOffsetMilliseconds(snapshot?.viewModelInitMs)),
            StartupDiagnosticsRow(title: "取流缓存", value: cacheText),
            StartupDiagnosticsRow(
                title: isRetryLaunch ? initialPlayURLSourceTitle : playURLSourceTitle,
                value: sourceText),
            StartupDiagnosticsRow(title: "引擎与口径", value: "\(effectiveEngine.displayTitle) · \(totalKind.displayTitle)"),
        ]
        if let snapshot, let admission = snapshot.confirmedAdmissionOffsetMs {
            if !snapshot.confirmedAdmissionMeasurementOnly {
                contextRows.append(.init(title:"入口操作到确认请求",value:formatMilliseconds(admission)))
            } else {
                contextRows.append(.init(title:"计时起点",value:"确认请求（无点击测量）"))
            }
            if let qualified=snapshot.admissionToQualifiedDrawableMs {
                contextRows.append(.init(title:"确认请求到合格上屏（跨端统一）",value:formatMilliseconds(qualified)))
            } else if let resume=snapshot.admissionToResumeUnqualifiedFrameMs {
                contextRows.append(.init(title:"确认请求到续播观测（未验证落点）",value:formatMilliseconds(resume)))
            } else if let marker=snapshot.admissionToEngineMarkerMs {
                contextRows.append(.init(title:"确认请求到引擎标记（非上屏）",value:formatMilliseconds(marker)))
            } else {
                contextRows.append(.init(title:"确认请求到合格上屏（跨端统一）",value:unrecordedText))
            }
        }
        if let target = snapshot?.initialTargetSeconds, target > 0.25 {
            contextRows.append(.init(title: "首次续播目标", value: String(format: "%.2f s", target)))
        }
        if let target = snapshot?.lateHistoryTargetSeconds {
            contextRows.append(.init(title:"迟到历史续播目标", value:String(format:"%.2f s",target)))
            contextRows.append(.init(title:"历史 seek 提交", value:formatOffsetMilliseconds(snapshot?.lateHistorySeekIssuedMs)))
        }
        if isRetryLaunch, let target = snapshot?.attemptTargetSeconds {
            contextRows.append(.init(title: "本次尝试起点", value: String(format: "%.2f s", target)))
        }
        if let source = snapshot?.resumeFrameSource {
            contextRows.append(.init(title: "续播计时终点", value: source.title))
        }
        if isRetryLaunch {
            let attemptLabel = attemptCount > 1 ? "第 \(attemptCount) 次尝试" : "第 2 次取流"
            contextRows.append(StartupDiagnosticsRow(title: retryAttemptTitle, value: attemptLabel))
            if let retryAPIReadyMs = snapshot?.latestRetryAPIReadyMs, retryAPIReadyMs.isFinite, retryAPIReadyMs >= 0 {
                contextRows.append(StartupDiagnosticsRow(title: retryAPIReadyTitle, value: formatOffsetMilliseconds(retryAPIReadyMs)))
                if let intervalMs = snapshot?.retryRecoveryIntervalMs {
                    let intervalText = intervalMs >= 0
                        ? formatMilliseconds(intervalMs)
                        : "早于首次 \(max(1, Int((-intervalMs).rounded()))) ms"
                    contextRows.append(StartupDiagnosticsRow(title: retryRecoveryIntervalTitle, value: intervalText))
                }
            }
            if let rawRetrySource = snapshot?.latestRetryPlayURLSource, !rawRetrySource.isEmpty {
                contextRows.append(StartupDiagnosticsRow(title: retryPlayURLSourceTitle, value: formatSource(rawRetrySource)))
            }
        }
        if !excluded, let caliber = snapshot?.submitCaliber, caliber != .unrecorded {
            contextRows.append(StartupDiagnosticsRow(title: submitCaliberTitle, value: caliber.displayTitle))
        }
        if let resolvedLegacyTotalMs {
            contextRows.append(StartupDiagnosticsRow(title: legacyFirstFrameTotalTitle, value: "\(resolvedLegacyTotalMs) ms"))
        }
        if !excluded, let restartMs = snapshot?.restartMarkerMs, restartMs.isFinite, restartMs >= 0 {
            contextRows.append(StartupDiagnosticsRow(title: rawRestartMarkerTitle, value: formatOffsetMilliseconds(restartMs)))
        }
        if !excluded, let reason = snapshot?.failureReason ?? snapshot?.invalidationReason, !reason.isEmpty {
            contextRows.append(StartupDiagnosticsRow(title: "启动状态备注", value: reason))
        } else if !excluded,
                  snapshot?.qualifiedDrawableMs == nil,
                  !(snapshot?.engineFirstFrameMarkerMs != nil && snapshot?.engineMarker != .mpv),
                  let attemptFailure = snapshot?.lastAttemptFailureReason, !attemptFailure.isEmpty
        {
            contextRows.append(StartupDiagnosticsRow(title: lastAttemptFailureTitle, value: attemptFailure))
        }

        return StartupDiagnosticsPresentation(
            totalText: totalText,
            totalEvidenceKind: totalKind,
            totalMs: totalMs,
            legacyFirstFrameTotalMs: resolvedLegacyTotalMs,
            stageRows: snapshot?.confirmedAdmissionMeasurementOnly == true ? stageRows.map {
                .init(title:$0.title.replacingOccurrences(of:"点击",with:"确认请求"),
                      value:$0.value.replacingOccurrences(of:"距点击",with:"距确认请求"),state:$0.state)
            } : stageRows,
            contextRows: snapshot?.confirmedAdmissionMeasurementOnly == true ? contextRows.map {
                .init(title:$0.title,value:$0.value.replacingOccurrences(of:"距点击",with:"距确认请求"))
            } : contextRows,
            snapshot: snapshot)
    }
}

@MainActor final class StartupTapMeasurementLedger {
    static let shared=StartupTapMeasurementLedger()
    nonisolated static let snapshotDidChangeNotification = Notification.Name("StartupTapMeasurementLedger.snapshotDidChange")
    nonisolated static let snapshotOwnerIDUserInfoKey = "ownerID"
    nonisolated static let snapshotOwnerIDsUserInfoKey = "ownerIDs"
    private static let maxRetainedSnapshotOwners = 16
    nonisolated static func boundedRedactedFailureReason(_ raw: String, maxLength: Int = 120) -> String {
        let singleLine = raw
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !singleLine.isEmpty else { return "playbackFailed" }
        let strippedURLs = singleLine.replacingOccurrences(
            of: #"https?://[^\s]+"#,
            with: "[url-redacted]",
            options: .regularExpression)
        let strippedSecrets = strippedURLs.replacingOccurrences(
            of: #"(?i)(cookie|sessdata|bili_jct|authorization|token|sign|key)\s*[:=]\s*[^\s,;]+"#,
            with: "$1=[redacted]",
            options: .regularExpression)
        guard maxLength > 0, strippedSecrets.count > maxLength else { return strippedSecrets }
        return String(strippedSecrets.prefix(maxLength)) + "…"
    }
    private struct Record {
        var owner: UUID
        var intent: StartupTapIntent
        var claimed=false
        var boundCID:Int?
        var attempt:UUID?
        var attemptIndex=0
        var data:[String:String]=[:]
        var detailReadyMs: Double?
        var confirmedAdmissionAt: Double?
        var apiAdmittedMs: Double?
        var apiReadyMs: Double?
        var apiReadyUsesReceiveFallback = false
        var latestRetryAPIReadyMs: Double?
        var latestRetryPlayURLSource: String?
        var viewModelInitMs: Double?
        var loadSubmittedMs: Double?
        var nativeLoadfileCallMs: Double?
        var fileLoadedMs: Double?
        var audioReadyMs: Double?
        var videoAdvanceMs: Double?
        var qualifiedDrawableMs: Double?
        var engineFirstFrameMarkerMs: Double?
        var restartMarkerMs: Double?
        var rawCacheDisposition: String?
        var playURLSource: String?
        var engineMarker: StartupLaunchEngineMarker = .unknown
        var initialTargetSeconds: Double?
        var attemptTargetSeconds: Double?
        var lateHistorySeek: StartupLateHistorySeekReceipt?
        var lateHistoryTargetSeconds: Double?
        var lateHistorySeekIssuedMs: Double?
        var resumeFrameSource: StartupResumeFrameSource?
        var resumeFrameMs: Double?
        var resumePreparationClaimed = false
        var hasResumePosition: Bool {
            (initialTargetSeconds ?? 0) > 0.25 || (attemptTargetSeconds ?? 0) > 0.25 || lateHistoryTargetSeconds != nil
        }
        var isResumeExcluded = false
        var failureReason: String?
        var lastAttemptFailureReason: String?
        var lastFailedAttemptID: UUID?
        var invalidationReason: String?
    }
    private let legacyOwner=UUID()
    private var records:[UUID:Record]=[:]
    private var activeByOwner:[UUID:UUID]=[:]
    private var latestSnapshotsByOwner:[UUID:StartupLaunchDiagnosticsSnapshot]=[:]
    private var snapshotOwnerOrder:[UUID]=[]
    private var qualifiedCacheOutcomes=StartupQualifiedCacheOutcomes()
    private var pendingNotificationOwnerIDs: Set<UUID> = []
    private var hasPendingSnapshotNotification = false
    private let clock:()->Double
    private let eventSink:(([String:String])->Void)?
    private let notificationCenter: NotificationCenter?
    private var effectiveNotificationCenter: NotificationCenter? {
        notificationCenter ?? (self === Self.shared ? NotificationCenter.default : nil)
    }
    init(
        clock:@escaping ()->Double={CACurrentMediaTime()},
        eventSink:(([String:String])->Void)?=nil,
        notificationCenter: NotificationCenter? = nil
    ){
        self.clock=clock;self.eventSink=eventSink;self.notificationCenter=notificationCenter
    }
    func cacheOutcomeSnapshot() -> StartupQualifiedCacheOutcomes { qualifiedCacheOutcomes }
    func resetCacheOutcomeSnapshot() { qualifiedCacheOutcomes = .init() }

    private func scheduleSnapshotDidChangeNotification(for ownerID: UUID) {
        guard ownerID != legacyOwner, effectiveNotificationCenter != nil else { return }
        pendingNotificationOwnerIDs.insert(ownerID)
        guard !hasPendingSnapshotNotification else { return }
        hasPendingSnapshotNotification = true
        Task { @MainActor [weak self] in
            self?.flushPendingSnapshotNotifications()
        }
    }

    func flushPendingSnapshotNotifications() {
        guard hasPendingSnapshotNotification else { return }
        hasPendingSnapshotNotification = false
        let ownerIDs = pendingNotificationOwnerIDs
        pendingNotificationOwnerIDs.removeAll(keepingCapacity: true)
        guard !ownerIDs.isEmpty, let center = effectiveNotificationCenter else { return }
        var userInfo: [AnyHashable: Any] = [Self.snapshotOwnerIDsUserInfoKey: ownerIDs]
        if ownerIDs.count == 1, let singleOwner = ownerIDs.first {
            userInfo[Self.snapshotOwnerIDUserInfoKey] = singleOwner
        }
        center.post(
            name: Self.snapshotDidChangeNotification,
            object: self,
            userInfo: userInfo)
    }

    func clearSnapshot(ownerID: UUID, matchingTapID: UUID? = nil) {
        guard let existing = latestSnapshotsByOwner[ownerID] else { return }
        if let matchingTapID, existing.tapID != matchingTapID { return }
        latestSnapshotsByOwner.removeValue(forKey: ownerID)
        snapshotOwnerOrder.removeAll { $0 == ownerID }
        scheduleSnapshotDidChangeNotification(for: ownerID)
    }

    func snapshot(
        ownerID: UUID,
        tapID: UUID?,
        bvid: String,
        cid: Int?,
        attemptID: UUID? = nil
    ) -> StartupLaunchDiagnosticsSnapshot? {
        guard let tapID else { return nil }
        if let activeRecord = records[tapID], isExpired(activeRecord, at: clock()) {
            retire(activeRecord, reason: "measurementExpired")
        }
        guard let snapshot = latestSnapshotsByOwner[ownerID],
              snapshot.matches(ownerID: ownerID, tapID: tapID, bvid: bvid, cid: cid, attemptID: attemptID)
        else { return nil }
        if snapshot.invalidationReason != nil,
           !snapshot.isResumeExcluded,
           (snapshot.initialTargetSeconds ?? 0) <= 0.25, (snapshot.attemptTargetSeconds ?? 0) <= 0.25,
           snapshot.lateHistoryTargetSeconds == nil,
           snapshot.failureReason == nil,
           snapshot.qualifiedDrawableMs == nil,
           !(snapshot.engineFirstFrameMarkerMs != nil && snapshot.engineMarker != .mpv)
        {
            return nil
        }
        return snapshot
    }

    func presentation(
        ownerID: UUID,
        tapID: UUID?,
        bvid: String,
        cid: Int?,
        attemptID: UUID? = nil,
        legacyFirstFrameTotalMs: Int? = nil,
        fallbackEngine: StartupLaunchEngineMarker = .unknown,
        isPending: Bool = false,
        didFail: Bool = false,
        isResume: Bool = false
    ) -> StartupDiagnosticsPresentation {
        let matched = snapshot(ownerID: ownerID, tapID: tapID, bvid: bvid, cid: cid, attemptID: attemptID)
        return StartupDiagnosticsPresentation.make(
            snapshot: matched,
            legacyFirstFrameTotalMs: legacyFirstFrameTotalMs,
            fallbackEngine: fallbackEngine,
            isPending: isPending,
            didFail: didFail,
            isResume: isResume)
    }

    @discardableResult func begin(bvid:String,cid:Int?,source:String,at:Double=CACurrentMediaTime(),
        ownerID:UUID?=nil)->StartupTapIntent? {
        guard !bvid.isEmpty else{return nil}
        return beginRecord(bvid:bvid,cid:cid,source:source,at:at,owner:ownerID ?? legacyOwner)
    }
    /// A recognized short link or season/AV route has no authoritative BVID yet.
    /// Log only a safe empty identity and keep the accepted monotonic clock.
    func beginUnresolved(source:String,at:Double,ownerID:UUID)->StartupTapIntent? {
        beginRecord(bvid:"",cid:nil,source:source,at:at,owner:ownerID)
    }
    private func beginRecord(bvid:String,cid:Int?,source:String,at:Double,owner:UUID,measurementOnly:Bool=false)->StartupTapIntent? {
        guard at.isFinite,at>=0 else{return nil}
        let expired=records.values.filter{at-$0.intent.at>30}
        for record in expired{retire(record,reason:"measurementExpired")}
        if let previous=activeByOwner[owner],let record=records[previous]{retire(record,reason:"superseded")}
        let intent=StartupTapIntent(id:UUID(),bvid:bvid,cid:cid,at:at,source:source,measurementOnly:measurementOnly)
        var record=Record(owner:owner,intent:intent)
        if measurementOnly { record.confirmedAdmissionAt=at }
        records[intent.id]=record;activeByOwner[owner]=intent.id
        emit(record,phase:measurementOnly ? "admission":"tap")
        storeSnapshot(for:record)
        return intent
    }
    /// Resolve only before claim. A supplied exact CID/BVID must agree with the
    /// actual resolver; no metric may silently change the requested part.
    func resolve(_ intent:StartupTapIntent,bvid:String,cid:Int?,at:Double=CACurrentMediaTime())->StartupTapIntent? {
        guard var record=records[intent.id],!record.claimed,!bvid.isEmpty,
              record.intent.bvid.isEmpty || record.intent.bvid==bvid,
              record.intent.cid==nil || record.intent.cid==cid,
              at.isFinite,at>=record.intent.at,at-record.intent.at<=30 else{return nil}
        record.intent=StartupTapIntent(id:intent.id,bvid:bvid,cid:cid,at:record.intent.at,source:record.intent.source,measurementOnly:record.intent.measurementOnly)
        let resolutionMs = (at - record.intent.at) * 1000
        record.data["tapToResolutionReadyMs"]=String(format:"%.1f",resolutionMs)
        if record.detailReadyMs == nil {
            record.detailReadyMs = resolutionMs
        }
        records[intent.id]=record;emit(record,phase:"resolved")
        storeSnapshot(for:record)
        return record.intent
    }
    /// The app accepted this resolved video-open request. Only annotate the
    /// existing pending measurement; never create a tap, authorize prefetch,
    /// rebind identity, or move the original monotonic action timestamp.
    @discardableResult func recordConfirmedAdmission(bvid:String,cid:Int?,at:Double,
        ownerID:UUID?=nil,expectedTapID:UUID?=nil)->Bool {
        let owner=ownerID ?? legacyOwner
        guard let id=activeByOwner[owner], var record=records[id], !record.claimed,
              record.owner==owner, expectedTapID==nil || expectedTapID==id,
              record.confirmedAdmissionAt==nil,
              record.intent.matches(bvid:bvid,cid:cid,now:at),
              record.intent.cid==nil || cid==record.intent.cid else { return false }
        record.confirmedAdmissionAt=at
        records[id]=record
        storeSnapshot(for:record)
        return true
    }
    /// An already accepted resolved route may lack a physical-tap receipt.
    /// Do not replace an unclaimed physical receipt merely to obtain a metric.
    @discardableResult func beginConfirmedAdmissionOnly(bvid:String,cid:Int?,at:Double,ownerID:UUID?=nil)->StartupTapIntent? {
        let owner=ownerID ?? legacyOwner
        guard !bvid.isEmpty else{return nil}
        if let id=activeByOwner[owner],let record=records[id],!record.claimed,
           at>=record.intent.at,at-record.intent.at<=30 {
            if !record.intent.measurementOnly { return nil }
        }
        return beginRecord(bvid:bvid,cid:cid,source:"confirmedAdmissionOnly",at:at,owner:owner,measurementOnly:true)
    }
    /// Root accepted a real destination. Transfer that exact action token
    /// before async navigation, or create a measurement-only route record.
    func admitRoute(bvid:String,expectedCID:Int?,initialCID:Int?,at:Double,ownerID:UUID,
        action:StartupTapIntent?,measure:Bool)->StartupRouteMeasurementReceipt {
        let routeID=UUID()
        if let old=activeByOwner[ownerID],let record=records[old]{retire(record,reason:"routeSuperseded")}
        var id:UUID?
        if measure {
            if let action,!action.measurementOnly,
               let oldID=activeByOwner[legacyOwner],oldID==action.id,
               var record=records[oldID],!record.claimed,record.intent==action,
               action.matches(bvid:bvid,cid:initialCID,now:at),
               action.cid==nil || action.cid==initialCID {
                activeByOwner[legacyOwner]=nil
                if latestSnapshotsByOwner[legacyOwner]?.tapID==oldID {
                    latestSnapshotsByOwner.removeValue(forKey:legacyOwner)
                    snapshotOwnerOrder.removeAll{$0==legacyOwner}
                }
                record.owner=ownerID;record.confirmedAdmissionAt=at
                records[oldID]=record;activeByOwner[ownerID]=oldID
                storeSnapshot(for:record);id=oldID
            } else {
                // An accepted route without that exact callback must not leave
                // a same-video global physical receipt for a later destination.
                if let staleID=activeByOwner[legacyOwner],let stale=records[staleID],
                   !stale.claimed,stale.intent.bvid==bvid {
                    retire(stale,reason:"unmatchedRouteAction")
                }
                id=beginConfirmedAdmissionOnly(bvid:bvid,cid:expectedCID,at:at,ownerID:ownerID)?.id
            }
        } else if let staleID=activeByOwner[legacyOwner],let stale=records[staleID],
                  !stale.claimed,stale.intent.bvid==bvid {
            retire(stale,reason:"routeNotMeasured")
        }
        return .init(routeID:routeID,ownerID:ownerID,measurementID:id,bvid:bvid,expectedCID:expectedCID)
    }
    /// The route wrapper carries the exact admitted identity. A late view
    /// cannot claim a newer route by BVID, even for another part of that BVID.
    func claimRoute(_ receipt:StartupRouteMeasurementReceipt,bvid:String,cid:Int?,at:Double=CACurrentMediaTime(),
        targetOwnerID:UUID)->StartupTapIntent? {
        guard receipt.bvid==bvid,receipt.expectedCID==nil || receipt.expectedCID==cid,
              let id=receipt.measurementID,activeByOwner[receipt.ownerID]==id,
              let record=records[id],record.owner==receipt.ownerID,!record.claimed else{return nil}
        return claim(bvid:bvid,cid:cid,at:at,ownerID:receipt.ownerID,targetOwnerID:targetOwnerID)
    }
    func claim(bvid:String,cid:Int?,at:Double=CACurrentMediaTime(),ownerID:UUID?=nil,targetOwnerID:UUID?=nil)->StartupTapIntent? {
        let sourceOwner = ownerID ?? legacyOwner
        guard let id=activeByOwner[sourceOwner],var record=records[id],!record.claimed,
              record.intent.matches(bvid:bvid,cid:cid,now:at) else{return nil}
        if let targetOwnerID, targetOwnerID != sourceOwner {
            if let previous = activeByOwner[targetOwnerID], let previousRecord = records[previous] {
                retire(previousRecord, reason: "superseded")
            }
            if activeByOwner[sourceOwner] == id { activeByOwner[sourceOwner] = nil }
            if latestSnapshotsByOwner[sourceOwner]?.tapID == id {
                latestSnapshotsByOwner.removeValue(forKey: sourceOwner)
                snapshotOwnerOrder.removeAll { $0 == sourceOwner }
            }
            record.owner = targetOwnerID
            activeByOwner[targetOwnerID] = id
        }
        record.claimed=true;records[id]=record
        storeSnapshot(for:record)
        return record.intent
    }
    func matches(_ intent:StartupTapIntent,bvid:String,cid:Int?,at:Double?=nil)->Bool {
        guard let record=records[intent.id],record.claimed,
              record.intent.matches(bvid:bvid,cid:cid,now:at ?? clock()) else{return false}
        return record.boundCID==nil || record.boundCID==cid
    }
    /// An actual claimed physical action remains owned when authoritative
    /// detail binds an initially unknown CID. This is an owner witness, not
    /// a native grant or permission to reinterpret a different explicit part.
    func ownsClaimedPhysicalAction(_ intent:StartupTapIntent,ownerID:UUID,bvid:String,requestedCID:Int?)->Bool {
        guard !intent.measurementOnly,activeByOwner[ownerID]==intent.id,
              let record=records[intent.id],record.owner==ownerID,record.claimed,record.intent==intent,
              record.intent.matches(bvid:bvid,cid:requestedCID ?? record.boundCID,now:clock()),
              requestedCID==nil || record.boundCID==nil || record.boundCID==requestedCID else{return false}
        return true
    }
    func bind(_ intent:StartupTapIntent,bvid:String,cid:Int)->Bool {
        guard cid>0,matches(intent,bvid:bvid,cid:cid,at:clock()),var record=records[intent.id] else{return false}
        record.boundCID=cid;records[intent.id]=record
        storeSnapshot(for:record)
        return true
    }
    // Initial tap and actual attempt targets are independent: a retry restoring progress
    // must never rewrite the initial cohort. Identity comes from the active bound owner.
    func recordPosition(_ target: Double, for intent: StartupTapIntent, owner: UUID, cid: Int, attempt: UUID? = nil) {
        guard target.isFinite, target >= 0, cid > 0, var r = records[intent.id], r.claimed,
              activeByOwner[owner] == intent.id, r.owner == owner, r.boundCID == cid,
              matches(intent, bvid: intent.bvid, cid: cid), attempt == nil || r.attempt == attempt else { return }
        if r.initialTargetSeconds == nil && r.attemptIndex <= 1 {
            r.initialTargetSeconds = target
            r.data["cohort"] = target > 0.25 ? "resume" : "coldStartPosition"
            r.data["initialTargetSeconds"] = String(format: "%.3f", target)
        }
        if attempt != nil, r.attemptTargetSeconds == nil {
            r.attemptTargetSeconds = target
            r.data["attemptTargetSeconds"] = String(format: "%.3f", target)
        }
        records[intent.id] = r
        storeSnapshot(for: r)
    }
    func registerLateHistorySeek(_ intent: StartupTapIntent, owner: UUID, cid: Int, attempt: UUID, receipt: StartupLateHistorySeekReceipt) -> Bool {
        guard receipt.target.isFinite, receipt.target > 0.25, cid > 0, var r=records[intent.id],
              r.owner==owner, activeByOwner[owner]==intent.id, r.boundCID==cid,
              r.intent.bvid==intent.bvid, r.lateHistorySeek==nil,
              active(intent,attempt:attempt) else { return false }
        r.lateHistorySeek=receipt
        records[intent.id]=r
        return true
    }
    private func captureIssuedLateHistory(_ receipt: StartupLateHistorySeekReceipt, in r: inout Record, by time: Double) {
        guard r.lateHistorySeek === receipt, let at=receipt.issuedTime(), at<=time, !isExpired(r,at:at) else { return }
        if r.lateHistoryTargetSeconds==nil {
            r.lateHistoryTargetSeconds=receipt.target
            r.lateHistorySeekIssuedMs=(at-r.intent.at)*1000
            r.data["cohort"]="lateHistoryResume"
            r.data["lateHistoryTargetSeconds"]=String(format:"%.3f",receipt.target)
            r.data["lateHistorySeekIssuedMs"]=String(format:"%.1f",(at-r.intent.at)*1000)
        }
    }
    // Issue telemetry is an independent event, not a final cohort decision.
    // The physical drawable may have occurred before this seek even when its
    // MainActor callback has not yet arrived. Only completion/retirement may
    // commit a cohort transition, against their own monotonic boundary.
    func recordLateHistorySeekIssued(_ receipt: StartupLateHistorySeekReceipt,
                                    tapID: UUID?, bvid: String, cid: Int, nativeAttemptID: UUID) {
        guard let at=receipt.issuedTime() else { return }
        let fields:[String:String] = [
            "event":"lateHistorySeekIssued","tapID":tapID?.uuidString ?? "-",
            "bvid":bvid,"cid":String(cid),"nativeAttemptID":nativeAttemptID.uuidString,
            "targetSeconds":String(format:"%.3f",receipt.target),
            "issuedMonotonic":String(format:"%.6f",at)]
        if let eventSink { eventSink(fields); return }
        #if os(macOS)
        MacPlaybackDiagLogger.write(fields.reduce(into:[String:Any]()){$0[$1.key]=$1.value})
        #endif
    }
    func beginResumeMeasurement(_ intent: StartupTapIntent, owner: UUID, cid: Int, target: Double) -> StartupResumeMeasurement? {
        guard target.isFinite, target > 0.25, cid > 0,
              let r = records[intent.id], r.claimed, r.owner == owner, activeByOwner[owner] == intent.id,
              r.boundCID == cid, let attempt = beginAttempt(intent,bvid:intent.bvid) else { return nil }
        recordPosition(target, for: intent, owner: owner, cid: cid, attempt: attempt)
        return .init(tap: intent, owner: owner, cid: cid, attempt: attempt, target: target)
    }
    /// Tags an active resume open (`resumeTime > 0.25`) under the independent
    /// `resumeStartPosition` cohort so resume startup stages (`apiReady`, `prepare`,
    /// `relay`, `load`, `fileLoaded`, `audioReady`, `u2v`) are tracked without ever
    /// polluting `coldStartPosition`. Also transitions a tap whose delayed
    /// `/x/v2/history` resolved before `loadMedia`.
    @discardableResult
    func markResumeStartPositionCohort(_ intent: StartupTapIntent, attempt: UUID, targetSeconds: Double) -> StartupResumeMeasurement? {
        guard targetSeconds.isFinite, targetSeconds > 0.25,
              var r = records[intent.id], active(intent, attempt: attempt) else { return nil }
        r.attemptTargetSeconds = targetSeconds
        r.data["attemptTargetSeconds"] = String(format: "%.3f", targetSeconds)
        r.data["cohort"] = "resumeStartPosition"
        r.data["resumeCohort"] = "resumeStartPosition"
        if r.initialTargetSeconds == nil || (r.initialTargetSeconds ?? 0) <= 0.25 {
            r.initialTargetSeconds = targetSeconds
            r.data["initialTargetSeconds"] = String(format: "%.3f", targetSeconds)
        }
        r.resumePreparationClaimed = true
        records[intent.id] = r
        storeSnapshot(for: r)
        guard let cid = r.boundCID, cid > 0 else { return nil }
        return StartupResumeMeasurement(tap: intent, owner: r.owner, cid: cid, attempt: attempt, target: targetSeconds)
    }
    // A route rebuild or a repeated native prepare using the same source cannot
    // borrow the first prepare's identity, even if its target is identical.
    func claimResumePreparation(_ token: StartupResumeMeasurement) -> Bool {
        guard var r=records[token.tap.id], r.owner==token.owner, activeByOwner[token.owner]==token.tap.id,
              r.boundCID==token.cid, r.intent.bvid==token.tap.bvid, r.attemptTargetSeconds==token.target,
              !r.resumePreparationClaimed, active(token.tap,attempt:token.attempt) else { return false }
        r.resumePreparationClaimed=true
        records[token.tap.id]=r
        return true
    }
    func recordResumeFrame(_ token: StartupResumeMeasurement, source: StartupResumeFrameSource,
                           at: Double = CACurrentMediaTime()) {
        guard var r = records[token.tap.id], r.claimed, r.owner == token.owner,
              activeByOwner[token.owner] == token.tap.id, r.intent.bvid == token.tap.bvid,
              r.boundCID == token.cid, token.cid > 0, r.attempt == token.attempt,
              r.attemptTargetSeconds == token.target, r.hasResumePosition,
              !r.isResumeExcluded, r.resumeFrameMs == nil,
              !isExpired(r, at: clock()), !isExpired(r, at: at) else { return }
        r.resumeFrameSource = source
        r.resumeFrameMs = (at - r.intent.at) * 1000
        emit(r, phase: "resumeUnqualifiedFrame", extra: [
            "resumeUnqualifiedFrameMs": String(format:"%.1f", (at-r.intent.at)*1000),
            "presentationEvidence": source.rawValue, "targetLandingVerified":"false"])
        storeSnapshot(for:r)
        remove(r)
    }
    private func clearAttemptMarkers(on record: inout Record) {
        for key in ["prepareMs","prepareWorkMs","relayPreflightMs","loadSubmittedMs","fileLoadedMs","restartMarkerMs",
                    "audioReadyMs","videoAdvanceMs","rawFirstDrawableMs","rawAfterReadyDrawableMs","nativeRawDrawableArmedMs",
                    "nativeReadyGateMs","nativeVideoAdvanceGateMs","engineFirstFrameMarkerMs","qualifiedDrawableMs",
                    "mediaGeneration","nativeAttemptID","networkGeneration",
                    "macPreflightPreparedMs","macSurfaceStateAtPrepared",
                    "macSurfaceReadyMs","macNativeEnqueueMs","nativeQueueEnterMs",
                    "nativePriorDestroyDoneMs","nativeCreateBeginMs","nativeCreateDoneMs","nativeInitBeginMs",
                    "nativeInitDoneMs","nativeLoadfileCallMs","nativeLoadfileReturnMs","nativeLoadfileRC","nativeLateAudioAdmission",
                    "nativeFirstStartFileMs","nativeAsyncLoadfileAckMs","nativeAsyncLoadfileAckRC",
                    "nativeQueueFileLoadedMs","nativeQueueRestartMs","nativeFirstVideoReconfigMs","nativeFirstAudioReconfigMs",
                    "nativeCacheStallEnterMs","nativeCacheStallExitMs","nativeRouteKind","nativeSubmittedQuality",
                    "nativeSubmittedCodecFamily","nativeSubmittedHost","nativeSelectedDeclaredHost","nativeFinalOriginEvidence",
                    "nativeExpectsExternalAudio","nativeDeclaredCandidateIndex"] {
            record.data[key]=nil
        }
        if let receipt=record.lateHistorySeek {
            captureIssuedLateHistory(receipt,in:&record,by:clock())
        }
        record.lateHistorySeek = nil
        record.resumePreparationClaimed = false
        record.attemptTargetSeconds = nil
        record.data["attemptTargetSeconds"] = nil
        record.loadSubmittedMs = nil
        record.nativeLoadfileCallMs = nil
        record.fileLoadedMs = nil
        record.audioReadyMs = nil
        record.videoAdvanceMs = nil
        record.qualifiedDrawableMs = nil
        record.engineFirstFrameMarkerMs = nil
        record.restartMarkerMs = nil
    }
    func beginAttempt(_ intent:StartupTapIntent,bvid:String)->UUID? {
        guard var record=records[intent.id],let cid=record.boundCID,
              matches(intent,bvid:bvid,cid:cid,at:clock()) else{return nil}
        // Keep the original tap clock and capture the previous attempt's last
        // observed stages before replacing its measurement identity.
        if let receipt=record.lateHistorySeek {
            captureIssuedLateHistory(receipt,in:&record,by:clock())
        }
        if record.attempt != nil{emit(record,phase:"attemptEnded",extra:["reason":"supersededByRetry"])}
        let id=UUID();record.attempt=id;record.attemptIndex+=1
        clearAttemptMarkers(on: &record)
        record.failureReason = nil
        record.lastAttemptFailureReason = nil
        record.lastFailedAttemptID = nil
        record.invalidationReason = nil
        records[intent.id]=record;emit(record,phase:"attempt")
        storeSnapshot(for:record)
        return id
    }
    func active(_ intent:StartupTapIntent,attempt id:UUID)->Bool {
        guard let record=records[intent.id],record.attempt==id else{return false}
        let elapsed=clock()-record.intent.at
        return elapsed>=0 && elapsed<=30
    }
    func isInitialAttempt(_ intent:StartupTapIntent,attempt id:UUID)->Bool {
        active(intent,attempt:id) && records[intent.id]?.attemptIndex==1
    }
    /// Original planned manifest only, before any native attempt. A later
    /// compatibility/recovery plan must not relabel previous tap-global evidence.
    func initialRegionalEvidence(_ intent:StartupTapIntent,values:@autoclosure ()->[String:String]){
        guard var record=records[intent.id],let cid=record.boundCID,
              record.attemptIndex==0,record.data["regionalEvidenceScope"]==nil,
              matches(intent,bvid:record.intent.bvid,cid:cid,at:clock()) else{return}
        record.data.merge(values()){_,new in new}
        record.data["regionalEvidenceScope"]="initialPlannedManifest"
        records[intent.id]=record
    }
    private func isExpired(_ record: Record, at now: Double) -> Bool {
        !now.isFinite || now < record.intent.at || (now - record.intent.at) > 30
    }
    private func recordMatchesIdentity(_ record: Record, bvid: String?, cid: Int?) -> Bool {
        if let bvid {
            guard !bvid.isEmpty, record.intent.bvid == bvid else { return false }
        }
        if let cid {
            guard cid > 0, record.boundCID == cid else { return false }
        }
        return true
    }
    private func mutateClaimedRecord(
        _ intent: StartupTapIntent,
        bvid: String?,
        cid: Int?,
        at: Double,
        mutate: (inout Record) -> Bool
    ) {
        guard var record = records[intent.id], record.claimed else { return }
        if isExpired(record, at: at) {
            if at.isFinite, at - record.intent.at > 30 { retire(record, reason: "measurementExpired") }
            return
        }
        guard recordMatchesIdentity(record, bvid: bvid, cid: cid) else { return }
        if mutate(&record) {
            records[intent.id] = record
            storeSnapshot(for: record)
        }
    }
    func recordDetailReady(
        _ intent: StartupTapIntent,
        bvid: String? = nil,
        cid: Int? = nil,
        at: Double = CACurrentMediaTime()
    ) {
        mutateClaimedRecord(intent, bvid: bvid, cid: cid, at: at) { record in
            guard record.detailReadyMs == nil else { return false }
            let ms = (at - record.intent.at) * 1000
            record.detailReadyMs = ms
            record.data["detailReadyMs"] = String(format: "%.1f", ms)
            return true
        }
    }
    func recordAPIAdmitted(
        _ intent: StartupTapIntent,
        bvid: String? = nil,
        cid: Int? = nil,
        at: Double = CACurrentMediaTime()
    ) {
        mutateClaimedRecord(intent, bvid: bvid, cid: cid, at: at) { record in
            guard record.apiAdmittedMs == nil else { return false }
            let ms = (at - record.intent.at) * 1000
            record.apiAdmittedMs = ms
            record.data["apiAdmittedMs"] = String(format: "%.1f", ms)
            return true
        }
    }
    func recordAPIReady(
        _ intent: StartupTapIntent,
        bvid: String? = nil,
        cid: Int? = nil,
        cacheDisposition: String? = nil,
        playURLSource: String? = nil,
        at: Double = CACurrentMediaTime()
    ) {
        if playURLSource == "offline" { return }
        mutateClaimedRecord(intent, bvid: bvid, cid: cid, at: at) { record in
            // Keep the first authoritative API-ready timestamp + source + cache sealed on the tap;
            // on subsequent retries, record separate retry provenance without overwriting first-route fields.
            let ms = (at - record.intent.at) * 1000
            if record.apiReadyMs == nil || record.apiReadyUsesReceiveFallback {
                record.apiReadyMs = ms
                record.apiReadyUsesReceiveFallback = false
                record.data["apiReadyMs"] = String(format: "%.1f", ms)
                if let cacheDisposition, !cacheDisposition.isEmpty {
                    record.rawCacheDisposition = cacheDisposition
                    record.data["cache"] = cacheDisposition
                }
                if let playURLSource, !playURLSource.isEmpty {
                    record.playURLSource = playURLSource
                    record.data["playURLSource"] = playURLSource
                }
            } else {
                record.latestRetryAPIReadyMs = ms
                record.data["latestRetryAPIReadyMs"] = String(format: "%.1f", ms)
                if let playURLSource, !playURLSource.isEmpty {
                    record.latestRetryPlayURLSource = playURLSource
                    record.data["latestRetryPlayURLSource"] = playURLSource
                } else {
                    record.latestRetryPlayURLSource = nil
                    record.data["latestRetryPlayURLSource"] = nil
                }
            }
            return true
        }
    }
    func recordViewModelInit(
        _ intent: StartupTapIntent,
        bvid: String? = nil,
        cid: Int? = nil,
        engine: StartupLaunchEngineMarker? = nil,
        at: Double = CACurrentMediaTime()
    ) {
        mutateClaimedRecord(intent, bvid: bvid, cid: cid, at: at) { record in
            var changed = false
            if record.viewModelInitMs == nil {
                let ms = (at - record.intent.at) * 1000
                record.viewModelInitMs = ms
                record.data["viewModelInitMs"] = String(format: "%.1f", ms)
                changed = true
            }
            if let engine, engine != .unknown {
                record.engineMarker = engine
                record.data["engine"] = engine.rawValue
                changed = true
            }
            return changed
        }
    }
    func recordEngine(_ intent: StartupTapIntent, engine: StartupLaunchEngineMarker) {
        guard engine != .unknown, var record = records[intent.id], record.claimed else { return }
        if isExpired(record, at: clock()) {
            retire(record, reason: "measurementExpired")
            return
        }
        record.engineMarker = engine
        record.data["engine"] = engine.rawValue
        records[intent.id] = record
        storeSnapshot(for: record)
    }
    func recordEngineFirstFrameMarker(
        _ intent: StartupTapIntent,
        bvid: String? = nil,
        cid: Int? = nil,
        attempt id: UUID? = nil,
        engine: StartupLaunchEngineMarker? = nil,
        at: Double = CACurrentMediaTime()
    ) {
        if let id, !active(intent, attempt: id) { return }
        guard var record = records[intent.id], record.claimed,
              record.qualifiedDrawableMs == nil, !record.isResumeExcluded
        else { return }
        if isExpired(record, at: at) {
            if at.isFinite, at - record.intent.at > 30 { retire(record, reason: "measurementExpired") }
            return
        }
        guard recordMatchesIdentity(record, bvid: bvid, cid: cid) else { return }
        let effectiveEngine = (engine != nil && engine != .unknown) ? engine! : record.engineMarker
        // MPV must never promote an un-qualified engine callback or restart marker as headline first frame.
        guard effectiveEngine != .mpv, !record.hasResumePosition else { return }
        guard record.engineFirstFrameMarkerMs == nil else { return }
        if effectiveEngine != .unknown {
            record.engineMarker = effectiveEngine
            record.data["engine"] = effectiveEngine.rawValue
        }
        let ms = (at - record.intent.at) * 1000
        record.engineFirstFrameMarkerMs = ms
        record.data["engineFirstFrameMarkerMs"] = String(format: "%.1f", ms)
        if record.confirmedAdmissionAt != nil {
            emit(record,phase:"engineFirstFrameMarker",extra:["presentationEvidence":"engineOnlyNotDrawable"])
        }
        storeSnapshot(for: record)
        remove(record)
    }
    /// Records a non-terminal engine attempt failure while keeping the active tap record alive
    /// so higher-level recovery can start a subsequent attempt on the exact same tap.
    /// Clears the failed attempt ID and markers immediately so late callbacks from that attempt are fenced.
    func recordAttemptFailure(
        _ intent: StartupTapIntent,
        bvid: String? = nil,
        cid: Int? = nil,
        attempt id: UUID,
        reason: String
    ) {
        guard active(intent, attempt: id),
              var record = records[intent.id], record.claimed,
              record.qualifiedDrawableMs == nil, !record.isResumeExcluded
        else { return }
        if isExpired(record, at: clock()) {
            retire(record, reason: "measurementExpired")
            return
        }
        guard recordMatchesIdentity(record, bvid: bvid, cid: cid) else { return }
        let boundedReason = Self.boundedRedactedFailureReason(reason)
        if let receipt=record.lateHistorySeek {
            captureIssuedLateHistory(receipt,in:&record,by:clock())
        }
        emit(record, phase: "attemptEnded", extra: ["reason": boundedReason])
        if !record.hasResumePosition { clearAttemptMarkers(on: &record) }
        record.attempt = nil
        record.lastAttemptFailureReason = boundedReason
        record.lastFailedAttemptID = id
        records[intent.id] = record
        storeSnapshot(for: record)
    }
    /// A watchdog's internal pause follows a failed native resume attempt,
    /// not the end of the logical user launch. A real subsequent pause/seek
    /// may retire that exact failed attempt while it is awaiting recovery,
    /// but an old player's token cannot retire a successor's new attempt.
    func invalidateResumeMeasurement(_ token: StartupResumeMeasurement, reason: String,
        onlyIfAwaitingRetry: Bool = false) {
        guard let record = records[token.tap.id], record.claimed,
              record.owner == token.owner, activeByOwner[token.owner] == token.tap.id,
              record.boundCID == token.cid, record.intent.bvid == token.tap.bvid,
              record.attemptTargetSeconds == token.target, record.hasResumePosition,
              (!onlyIfAwaitingRetry && record.attempt == token.attempt)
                || (record.attempt == nil && record.lastFailedAttemptID == token.attempt)
        else { return }
        retire(record, reason: reason)
    }
    /// The accepted detail route owns the logical resume measurement even
    /// between native players. Real route exit must retire it when a recovery
    /// cleared the stable player; a stale route/tap or a cold launch cannot.
    func invalidateResumeLaunchForNavigation(_ intent: StartupTapIntent, owner: UUID, cid: Int) {
        guard let record = records[intent.id], record.claimed, record.owner == owner,
              activeByOwner[owner] == intent.id, record.boundCID == cid,
              record.intent.bvid == intent.bvid, record.hasResumePosition else { return }
        retire(record,reason:"navigation")
    }
    func recordLaunchFailure(
        _ intent: StartupTapIntent,
        bvid: String? = nil,
        cid: Int? = nil,
        attempt id: UUID? = nil,
        reason: String
    ) {
        if let id, !active(intent, attempt: id) { return }
        guard var record = records[intent.id], record.claimed,
              record.qualifiedDrawableMs == nil, !record.isResumeExcluded
        else { return }
        if isExpired(record, at: clock()) {
            retire(record, reason: "measurementExpired")
            return
        }
        guard recordMatchesIdentity(record, bvid: bvid, cid: cid) else { return }
        let boundedReason = Self.boundedRedactedFailureReason(reason)
        if let receipt=record.lateHistorySeek {
            captureIssuedLateHistory(receipt,in:&record,by:clock())
        }
        record.failureReason = boundedReason
        record.lastAttemptFailureReason = nil
        emit(record, phase: "unknown", extra: ["reason": boundedReason])
        storeSnapshot(for: record)
        remove(record)
    }
    func evidence(_ intent:StartupTapIntent,values:[String:String]){
        guard var record=records[intent.id],record.claimed else{return}
        if isExpired(record, at: clock()) {
            retire(record, reason: "measurementExpired")
            return
        }
        record.data.merge(values){_,new in new}
        applyEvidenceMetadata(values, to: &record)
        records[intent.id]=record
        storeSnapshot(for:record)
    }
    func evidence(_ intent:StartupTapIntent,attempt id:UUID,values:[String:String]){
        guard active(intent,attempt:id) else{return}
        evidence(intent,values:values)
    }
    /// Formats a monotonic timestamp relative to `tapAt` when valid and within the
    /// active 30s measurement window; otherwise returns explicit `"unknown"`.
    nonisolated static func formatTraceOffset(_ at: Double?, since tapAt: Double) -> String {
        guard let at, at.isFinite, tapAt.isFinite, at >= tapAt, at - tapAt <= 30 else { return "unknown" }
        return String(format: "%.1f", (at - tapAt) * 1000)
    }
    /// Passive same-attempt PlayURL breakdown trace on the existing `startupTapV1`
    /// ledger record. Merges strictly fenced bounded fields without triggering extra
    /// snapshot builds, UI notifications, or separate logging lines.
    func recordPlayURLTrace(
        _ intent: StartupTapIntent,
        bvid: String,
        cid: Int,
        values: [String: String],
        overwriteExisting: Bool = false
    ) {
        guard !values.isEmpty, var record = records[intent.id], record.claimed else { return }
        let now = clock()
        if isExpired(record, at: now) {
            if now.isFinite, now - record.intent.at > 30 { retire(record, reason: "measurementExpired") }
            return
        }
        guard recordMatchesIdentity(record, bvid: bvid, cid: cid) else { return }
        for (key, value) in values where !value.isEmpty {
            if overwriteExisting || record.data[key] == nil || record.data[key] == "unknown" {
                record.data[key] = value
            }
        }
        records[intent.id] = record
    }
    func stage(_ intent:StartupTapIntent,attempt id:UUID,name:String,at:Double=CACurrentMediaTime()){
        guard active(intent,attempt:id),var record=records[intent.id],at.isFinite,at>=record.intent.at,at-record.intent.at<=30 else{return}
        let ms = (at - record.intent.at) * 1000
        var updated = false
        if record.data[name]==nil{
            record.data[name]=String(format:"%.1f",ms)
            updated = true
        }
        if applyStageTimestamp(name: name, ms: ms, to: &record) { updated = true }
        if updated {
            records[intent.id]=record
            storeSnapshot(for:record)
        }
    }
    func complete(_ intent:StartupTapIntent,attempt id:UUID,presentedAt:Double,armedAt:Double,observedAt:Double){
        guard active(intent,attempt:id),var record=records[intent.id],
            StartupDrawableQualification.acceptsDrawable(presentedAt:presentedAt,armedAt:armedAt,observedAt:observedAt),
            presentedAt>=record.intent.at,presentedAt-record.intent.at<=30 else{return}
        if let receipt=record.lateHistorySeek {
            captureIssuedLateHistory(receipt,in:&record,by:presentedAt)
            records[intent.id]=record
        }
        if record.hasResumePosition {
            guard let cid=record.boundCID, let target=record.attemptTargetSeconds else { return }
            recordResumeFrame(.init(tap:intent, owner:record.owner, cid:cid, attempt:id, target:target),
                              source:.metalDrawable, at:presentedAt)
            return
        }
        let qualifiedMs = (presentedAt - record.intent.at) * 1000
        record.qualifiedDrawableMs = qualifiedMs
        if !intent.measurementOnly { qualifiedCacheOutcomes.record(record.data["cache"]) }
        emit(record,phase:"qualifiedDrawable",extra:[
            "qualifiedDrawableMs":String(format:"%.1f",qualifiedMs),
            "presentationEvidence":"postAdvanceMetalDrawableUpperBound","exactVideoPTS":"unknown","visiblePixels":"unknown"])
        storeSnapshot(for:record)
        remove(record)
    }
    func invalidate(_ intent:StartupTapIntent,reason:String){
        guard let record=records[intent.id] else{return}
        retire(record,reason:reason)
    }
    private func retire(_ record:Record,reason:String){
        var retired = record
        if let receipt=retired.lateHistorySeek {
            captureIssuedLateHistory(receipt,in:&retired,by:clock())
        }
        retired.invalidationReason = reason
        let isExplicitResumeExclusion = reason == "startupResumeExcluded"
        let isExplicitLaunchFailure = reason == "launchFailed"
        if isExplicitResumeExclusion {
            retired.isResumeExcluded = true
        } else if isExplicitLaunchFailure, retired.failureReason == nil {
            retired.failureReason = reason
        }
        emit(retired,phase:"unknown",extra:["reason":reason])
        if isExplicitResumeExclusion || isExplicitLaunchFailure || (retired.hasResumePosition && reason != "superseded") {
            storeSnapshot(for:retired)
        } else {
            clearSnapshot(ownerID: retired.owner, matchingTapID: retired.intent.id)
        }
        remove(retired)
    }
    private func remove(_ record:Record){
        records[record.intent.id]=nil
        if activeByOwner[record.owner]==record.intent.id{activeByOwner[record.owner]=nil}
    }
    private func parseNonNegativeDouble(_ value: String?) -> Double? {
        guard let value, let parsed = Double(value), parsed.isFinite, parsed >= 0 else { return nil }
        return parsed
    }
    private func resolvedPlayURLSource(from values: [String: String]) -> String? {
        for key in ["playURLSource", "playURLRequestSource"] {
            if let value = values[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !value.isEmpty, value != "unknown", value != "offline"
            {
                return value
            }
        }
        return nil
    }
    private func applyEvidenceMetadata(_ values: [String: String], to record: inout Record) {
        if record.rawCacheDisposition == nil,
           let cache = values["cache"], !cache.isEmpty, cache != "unknown"
        {
            record.rawCacheDisposition = cache
        }
        let incomingSource = resolvedPlayURLSource(from: values)
        if record.playURLSource == nil, let playURLSource = incomingSource {
            record.playURLSource = playURLSource
        }
        if let engine = values["engine"] {
            let parsed = StartupLaunchEngineMarker.from(rawValue: engine)
            if parsed != .unknown { record.engineMarker = parsed }
        }
        if record.lateHistoryTargetSeconds != nil {
            record.data["cohort"]="lateHistoryResume"
        } else if let first = record.initialTargetSeconds {
            if first > 0.25 {
                if record.data["cohort"] != "resumeStartPosition" {
                    record.data["cohort"] = "resume"
                }
            } else {
                record.data["cohort"] = "coldStartPosition"
            }
        }
        // Prefer authoritative selected-plan ready time (`apiReadyMs` / `tapToAPIReadyMs`) over raw receive time
        // (`macAPIResultReceivedMs`). Only use `macAPIResultReceivedMs` when authoritative ready time is absent.
        if let ms = parseNonNegativeDouble(values["apiReadyMs"] ?? values["tapToAPIReadyMs"]) {
            if record.apiReadyMs == nil || record.apiReadyUsesReceiveFallback {
                record.apiReadyMs = ms
                record.apiReadyUsesReceiveFallback = false
            } else if record.attemptIndex > 1 {
                record.latestRetryAPIReadyMs = ms
                if let incomingSource {
                    record.latestRetryPlayURLSource = incomingSource
                }
            }
        } else if record.apiReadyMs == nil, let ms = parseNonNegativeDouble(values["macAPIResultReceivedMs"]) {
            record.apiReadyMs = ms
            record.apiReadyUsesReceiveFallback = true
        }
        if record.apiAdmittedMs == nil, let ms = parseNonNegativeDouble(values["apiAdmittedMs"] ?? values["macAPIAdmittedMs"]) {
            record.apiAdmittedMs = ms
        }
        // `macDetailPublishedMs` is post-stream/post-close UI publication, NOT detail resolution ready time;
        // map only explicit `detailReadyMs` or `tapToResolutionReadyMs`.
        if record.detailReadyMs == nil, let ms = parseNonNegativeDouble(values["detailReadyMs"] ?? values["tapToResolutionReadyMs"]) {
            record.detailReadyMs = ms
        }
        if record.viewModelInitMs == nil, let ms = parseNonNegativeDouble(values["viewModelInitMs"]) {
            record.viewModelInitMs = ms
        }
        if record.attempt != nil, record.nativeLoadfileCallMs == nil,
           let ms = parseNonNegativeDouble(values["nativeLoadfileCallMs"])
        {
            record.nativeLoadfileCallMs = ms
        }
    }
    private func applyStageTimestamp(name: String, ms: Double, to record: inout Record) -> Bool {
        switch name {
        case "apiReadyMs":
            guard record.apiReadyMs == nil || record.apiReadyUsesReceiveFallback else { return false }
            record.apiReadyMs = ms
            record.apiReadyUsesReceiveFallback = false
            return true
        case "loadSubmittedMs":
            guard record.loadSubmittedMs == nil else { return false }
            record.loadSubmittedMs = ms
            return true
        case "nativeLoadfileCallMs":
            guard record.nativeLoadfileCallMs == nil else { return false }
            record.nativeLoadfileCallMs = ms
            return true
        case "fileLoadedMs":
            guard record.fileLoadedMs == nil else { return false }
            record.fileLoadedMs = ms
            return true
        case "audioReadyMs":
            guard record.audioReadyMs == nil else { return false }
            record.audioReadyMs = ms
            return true
        case "videoAdvanceMs":
            guard record.videoAdvanceMs == nil else { return false }
            record.videoAdvanceMs = ms
            return true
        case "restartMarkerMs":
            // Raw MPV PLAYBACK_RESTART is NOT a qualified first-frame presentation;
            // keep it strictly separate from engineFirstFrameMarkerMs and totalMs.
            guard record.restartMarkerMs == nil else { return false }
            record.restartMarkerMs = ms
            return true
        default:
            return false
        }
    }
    private func makeSnapshot(from record: Record) -> StartupLaunchDiagnosticsSnapshot {
        let totalKind: StartupLaunchTotalEvidenceKind
        let totalMs: Double?
        if record.isResumeExcluded {
            totalKind = .excludedResume
            totalMs = nil
        } else if let ms = record.resumeFrameMs, record.resumeFrameSource != nil {
            totalKind = .resumeUnqualifiedFrame
            totalMs = ms
        } else if let qualified = record.qualifiedDrawableMs {
            totalKind = .qualifiedDrawable
            totalMs = qualified
        } else if let engineMarkerMs = record.engineFirstFrameMarkerMs, record.engineMarker != .mpv {
            totalKind = .engineFirstFrameMarker
            totalMs = engineMarkerMs
        } else if record.failureReason != nil {
            totalKind = .failed
            totalMs = nil
        } else if record.invalidationReason != nil {
            totalKind = .unrecorded
            totalMs = nil
        } else {
            totalKind = .pending
            totalMs = nil
        }
        var snapshot = StartupLaunchDiagnosticsSnapshot(
            ownerID: record.owner,
            tapID: record.intent.id,
            bvid: record.intent.bvid,
            cid: record.boundCID ?? record.intent.cid,
            attemptID: record.attempt,
            attemptIndex: record.attemptIndex,
            source: record.intent.source,
            apiReadyMs: record.apiReadyMs,
            apiReadyUsesReceiveFallback: record.apiReadyUsesReceiveFallback,
            latestRetryAPIReadyMs: record.latestRetryAPIReadyMs,
            latestRetryPlayURLSource: record.latestRetryPlayURLSource,
            loadSubmittedMs: record.loadSubmittedMs,
            nativeLoadfileCallMs: record.nativeLoadfileCallMs,
            fileLoadedMs: record.fileLoadedMs,
            audioReadyMs: record.audioReadyMs,
            videoAdvanceMs: record.videoAdvanceMs,
            qualifiedDrawableMs: record.qualifiedDrawableMs,
            engineFirstFrameMarkerMs: record.engineFirstFrameMarkerMs,
            restartMarkerMs: record.restartMarkerMs,
            detailReadyMs: record.detailReadyMs,
            apiAdmittedMs: record.apiAdmittedMs,
            viewModelInitMs: record.viewModelInitMs,
            totalMs: totalMs,
            totalEvidenceKind: totalKind,
            cacheDisposition: StartupLaunchCacheDisposition.from(rawValue: record.rawCacheDisposition),
            rawCacheDisposition: record.rawCacheDisposition,
            playURLSource: record.playURLSource,
            engineMarker: record.engineMarker,
            isResumeExcluded: record.isResumeExcluded,
            failureReason: record.failureReason,
            lastAttemptFailureReason: record.lastAttemptFailureReason,
            invalidationReason: record.invalidationReason)
        snapshot.initialTargetSeconds = record.initialTargetSeconds
        snapshot.attemptTargetSeconds = record.attemptTargetSeconds
        snapshot.lateHistoryTargetSeconds = record.lateHistoryTargetSeconds
        snapshot.lateHistorySeekIssuedMs = record.lateHistorySeekIssuedMs
        snapshot.resumeFrameSource = record.resumeFrameSource
        snapshot.resumeFrameMs = record.resumeFrameMs
        if let admitted=record.confirmedAdmissionAt {
            snapshot.confirmedAdmissionOffsetMs=(admitted-record.intent.at)*1000
            snapshot.confirmedAdmissionMeasurementOnly=record.intent.measurementOnly
        }
        return snapshot
    }
    private func storeSnapshot(for record: Record) {
        let snapshot = makeSnapshot(from: record)
        latestSnapshotsByOwner[record.owner] = snapshot
        snapshotOwnerOrder.removeAll { $0 == record.owner }
        snapshotOwnerOrder.append(record.owner)
        while snapshotOwnerOrder.count > Self.maxRetainedSnapshotOwners {
            let evicted = snapshotOwnerOrder.removeFirst()
            latestSnapshotsByOwner.removeValue(forKey: evicted)
        }
        scheduleSnapshotDidChangeNotification(for: record.owner)
    }
    private func emit(_ record:Record,phase:String,extra:[String:String]=[:]){
        let intent=record.intent
        var fields=record.data
        fields.merge(extra){_,new in new}
        if let at=record.confirmedAdmissionAt {
            let offset=(at-intent.at)*1000
            fields["confirmedAdmissionBasis"]="resolvedVideoOpenMonotonic"
            fields["physicalTapAvailable"]=intent.measurementOnly ? "0":"unknown"
            fields["startupEntryKind"]=intent.measurementOnly ? "admissionOnly":"acceptedTap"
            fields["startupMeasurementID"]=intent.id.uuidString
            fields["confirmedAdmissionOffsetMs"]=String(format:"%.1f",offset)
            if record.claimed { fields["startupOwnerID"]=record.owner.uuidString }
            for (key,end) in [("admissionToQualifiedDrawableMs",record.qualifiedDrawableMs),
                              ("admissionToResumeUnqualifiedFrameMs",record.resumeFrameMs),
                              ("admissionToEngineMarkerMs",record.engineFirstFrameMarkerMs)] {
                if let end,end.isFinite,end>=offset {
                    fields[key]=String(format:"%.1f",end-offset)
                }
            }
        }
        fields["event"]="startupTapV1";fields["phase"]=phase;fields["tapID"]=intent.id.uuidString
        fields["bvid"]=intent.bvid.isEmpty ? "-" : intent.bvid
        fields["cid"]=String(record.boundCID ?? intent.cid ?? 0);fields["source"]=intent.source
        if let attempt=record.attempt{fields["attemptID"]=attempt.uuidString;fields["attemptIndex"]=String(record.attemptIndex)}
        if let eventSink{eventSink(fields);return}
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

nonisolated struct BiliWebPagePlayInfoStreamResult: Sendable {
    let json: String?
    let fullPageData: Data?
    let receivedByteCount: Int
    let expectedByteCount: Int64?
    let elapsedMilliseconds: Int
    var response:HTTPURLResponse? = nil
}

nonisolated struct BiliWebPagePlayInfoStreamParser: Sendable {
    private static let markers = [Array("window.__playinfo__=".utf8), Array("window.__playinfo__ =".utf8),
        Array("__playinfo__=".utf8)]
    private static let maximumMarkerLength = markers.map(\.count).max() ?? 0
    private(set) var buffer = Data()
    private var markerSearchStart = 0
    private var scanIndex, objectStartIndex: Int?
    private var depth = 0
    private var isInsideString = false, isEscaped = false
    private(set) var extractedJSON: String?
    mutating func append(_ chunk: Data) -> String? {
        if !chunk.isEmpty { buffer.append(chunk) }
        if let extractedJSON { return extractedJSON }
        if scanIndex == nil { locateMarker() }
        guard var index = scanIndex else { return nil }
        if objectStartIndex == nil {
            while index < buffer.count {
                if buffer[index] == UInt8(ascii: "{") {
                    objectStartIndex = index
                    depth = 1
                    index += 1
                    break
                }
                index += 1
            }
            scanIndex = index
            guard objectStartIndex != nil else { return nil }
        }
        while index < buffer.count {
            let byte = buffer[index]
            if isInsideString {
                if isEscaped {
                    isEscaped = false
                } else if byte == UInt8(ascii: "\\") {
                    isEscaped = true
                } else if byte == UInt8(ascii: "\"") { isInsideString = false }
            } else if byte == UInt8(ascii: "\"") {
                isInsideString = true
            } else if byte == UInt8(ascii: "{") {
                depth += 1
            } else if byte == UInt8(ascii: "}") {
                depth -= 1
                if depth == 0, let objectStartIndex {
                    guard let json = String(data: buffer.subdata(in: objectStartIndex..<(index + 1)), encoding: .utf8)
                    else { return nil }
                    extractedJSON = json
                    scanIndex = index + 1
                    return json
                }
            }
            index += 1
        }
        scanIndex = index
        return nil
    }
    private mutating func locateMarker() {
        for marker in Self.markers where buffer.count >= marker.count {
            let lastStart = buffer.count - marker.count
            guard markerSearchStart <= lastStart else { continue }
            for candidate in markerSearchStart...lastStart {
                if marker.indices.allSatisfy({ buffer[candidate + $0] == marker[$0] }) {
                    scanIndex = candidate + marker.count
                    return
                }
            }
        }
        markerSearchStart = max(0, buffer.count - Self.maximumMarkerLength + 1)
    }
}

nonisolated final class BiliWebPagePlayInfoStreamingSession: @unchecked Sendable {
#if !os(macOS)
    static let shared = BiliWebPagePlayInfoStreamingSession(configuration:BiliURLSessionFactory.makeWebPageStreamingConfiguration())
#endif
    private let delegate:BiliWebPagePlayInfoStreamingDelegate
    private let session:URLSession
    init(configuration:URLSessionConfiguration,strictPageResponse:Bool=false,maxReceivedBytes:Int?=nil,allowsRedirects:Bool=true){
        let delegate=BiliWebPagePlayInfoStreamingDelegate(strictPageResponse:strictPageResponse,
            maxReceivedBytes:maxReceivedBytes,allowsRedirects:allowsRedirects)
        self.delegate=delegate
        session=URLSession(configuration:configuration,delegate:delegate,delegateQueue:delegate.delegateQueue)
    }
    /// Registration without resume: the credential-owning caller atomically
    /// validates its epoch, registers the task and starts it.
    func makeSuspendedTask(request:URLRequest,priority:Float=URLSessionTask.highPriority,
        continuation:CheckedContinuation<BiliWebPagePlayInfoStreamResult,Error>)->URLSessionDataTask{
        delegate.makeSuspendedTask(session:session,request:request,priority:priority,continuation:continuation)
    }
    func fetch(request: URLRequest, priority: Float = URLSessionTask.highPriority) async throws
        -> BiliWebPagePlayInfoStreamResult
    { try await delegate.fetch(session: session, request: request, priority: priority) }
}

private nonisolated final class BiliWebPagePlayInfoStreamingDelegate: NSObject, URLSessionDataDelegate,
    @unchecked Sendable {
    let delegateQueue: OperationQueue
    private let lock = NSLock()
    private var handlers: [Int: BiliWebPagePlayInfoStreamHandler] = [:]
    private let strictPageResponse:Bool
    private let maxReceivedBytes:Int?
    private let allowsRedirects:Bool
    init(strictPageResponse:Bool,maxReceivedBytes:Int?,allowsRedirects:Bool){
        self.strictPageResponse=strictPageResponse;self.maxReceivedBytes=maxReceivedBytes;self.allowsRedirects=allowsRedirects
        delegateQueue = OperationQueue()
        delegateQueue.maxConcurrentOperationCount = 1
        delegateQueue.qualityOfService = .userInitiated
        super.init()
    }
    func fetch(session: URLSession, request: URLRequest, priority: Float) async throws
        -> BiliWebPagePlayInfoStreamResult {
        let taskBox = CancellableSessionTaskBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task=makeSuspendedTask(session:session,request:request,priority:priority,continuation:continuation)
                taskBox.bind(task);task.resume()
            }
        } onCancel: { taskBox.cancel() }
    }
    func makeSuspendedTask(session:URLSession,request:URLRequest,priority:Float,
        continuation:CheckedContinuation<BiliWebPagePlayInfoStreamResult,Error>)->URLSessionDataTask{
        let handler=BiliWebPagePlayInfoStreamHandler(continuation:continuation,
            strictPageResponse:strictPageResponse,maxReceivedBytes:maxReceivedBytes)
        let task=session.dataTask(with:request);task.priority=priority
        lock.withLock{handlers[task.taskIdentifier]=handler}
        return task
    }
    func urlSession(_:URLSession,task:URLSessionTask,willPerformHTTPRedirection response:HTTPURLResponse,
        newRequest request:URLRequest,completionHandler:@escaping @Sendable (URLRequest?)->Void){
        completionHandler(allowsRedirects ? request:nil)
    }
    func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let handler = lock.withLock({ handlers[dataTask.taskIdentifier] }) else {
            completionHandler(.cancel)
            return
        }
        if handler.receive(response:response){completionHandler(.allow)}
        else{_ = lock.withLock{handlers.removeValue(forKey:dataTask.taskIdentifier)};completionHandler(.cancel)}
    }
    func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let handler = lock.withLock({ handlers[dataTask.taskIdentifier] }) else { return }
        if handler.receive(data: data) {
            _ = lock.withLock { handlers.removeValue(forKey: dataTask.taskIdentifier) }
            dataTask.cancel()
        }
    }
    func urlSession(_: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.withLock { handlers.removeValue(forKey: task.taskIdentifier) }?.complete(error: error)
    }
}

private nonisolated final class BiliWebPagePlayInfoStreamHandler: @unchecked Sendable {
    private let lock = NSLock()
    private let startedAt = Date()
    private var continuation: CheckedContinuation<BiliWebPagePlayInfoStreamResult, Error>?
    private var parser = BiliWebPagePlayInfoStreamParser()
    private var response:URLResponse?
    private let strictPageResponse:Bool
    private let maxReceivedBytes:Int?
    init(continuation:CheckedContinuation<BiliWebPagePlayInfoStreamResult,Error>,
        strictPageResponse:Bool,maxReceivedBytes:Int?){
        self.continuation=continuation;self.strictPageResponse=strictPageResponse;self.maxReceivedBytes=maxReceivedBytes
    }
    func receive(response:URLResponse)->Bool{
        let resolved:(CheckedContinuation<BiliWebPagePlayInfoStreamResult,Error>,BiliWebPagePlayInfoStreamResult)?=lock.withLock{
            self.response=response
            guard strictPageResponse,(response as? HTTPURLResponse)?.statusCode != 200,
                let continuation else{return nil}
            self.continuation=nil
            return (continuation,makeResult(json:nil,fullPageData:nil))
        }
        guard let (cont,result)=resolved else{return true}
        cont.resume(returning:result);return false
    }
    func receive(data:Data)->Bool{
        let resolved:(CheckedContinuation<BiliWebPagePlayInfoStreamResult,Error>,Result<BiliWebPagePlayInfoStreamResult,Error>)?=lock.withLock{
            guard let continuation else{return nil}
            let remaining=maxReceivedBytes.map{max(0,$0-parser.buffer.count)}
            let admitted=remaining.map{Data(data.prefix($0))} ?? data
            if let json=parser.append(admitted){
                self.continuation=nil
                return (continuation,.success(makeResult(json:json,fullPageData:nil)))
            }
            if let remaining,data.count>=remaining{
                self.continuation=nil
                return (continuation,.failure(URLError(.dataLengthExceedsMaximum)))
            }
            return nil
        }
        guard let (cont,result)=resolved else{return false}
        cont.resume(with:result);return true
    }
    func complete(error: Error?) {
        let outcome: (CheckedContinuation<BiliWebPagePlayInfoStreamResult, Error>,
            Result<BiliWebPagePlayInfoStreamResult, Error>)? =
            lock.withLock {
                guard let continuation else { return nil }
                self.continuation = nil
                if let error { return (continuation, .failure(error)) }
                guard response != nil else { return (continuation, .failure(URLError(.badServerResponse))) }
                return (continuation, .success(makeResult(json: parser.append(Data()), fullPageData: parser.buffer)))
            }
        outcome?.0.resume(with: outcome!.1)
    }
    private func makeResult(json: String?, fullPageData: Data?) -> BiliWebPagePlayInfoStreamResult {
        let expected = response?.expectedContentLength ?? NSURLSessionTransferSizeUnknown
        return BiliWebPagePlayInfoStreamResult(json: json, fullPageData: fullPageData,
            receivedByteCount: parser.buffer.count, expectedByteCount: expected > 0 ? expected : nil,
            elapsedMilliseconds: max(0,Int((Date().timeIntervalSince(startedAt)*1_000).rounded())),response:response as? HTTPURLResponse)
    }
}

/// Shared speculative native range ownership. Hold/drain and actual
/// per-admission nonisolated scope validation use one linearizable gate.
nonisolated final class ReferenceStandbyRangeAdmissionGate: @unchecked Sendable {
    enum Admission:Equatable,Sendable {case ordinary,tracked,wait,retired}
    private struct State {
        var enabled=false;var everEnabled=false;var holding=false;var retired=false;var active=0
        var speculativeAuthorization:(@Sendable()->Bool)?
        var foregroundAuthorization:(@Sendable()->Bool)?
    }
    private let lock=OSAllocatedUnfairLock(initialState:State())
    func enable(authorization:@escaping @Sendable()->Bool={true})->Bool {lock.withLockUnchecked{state in
        guard !state.everEnabled,!state.enabled,!state.holding,!state.retired,authorization() else{return false}
        state.enabled=true;state.everEnabled=true;state.speculativeAuthorization=authorization;return true
    }}
    var requiresSpeculativeOwnerCheck:Bool {lock.withLockUnchecked{$0.enabled && !$0.holding && !$0.retired}}
    func admit()->Admission {lock.withLockUnchecked{state in
        if state.retired{return .retired}
        if state.holding{return .wait}
        if !state.enabled {
            if state.foregroundAuthorization?()==false{state.retired=true;return .retired}
            return .ordinary
        }
        guard state.speculativeAuthorization?()==true else{state.retired=true;return .retired}
        state.active += 1;return .tracked
    }}
    func finish(_ admission:Admission) {
        guard admission == .tracked else{return}
        lock.withLockUnchecked{$0.active=max(0,$0.active-1)}
    }
    func reserve()->Bool {lock.withLockUnchecked{state in
        guard state.enabled,!state.holding,!state.retired,state.active==0,state.speculativeAuthorization?()==true else{return false}
        state.holding=true;return true
    }}
    @discardableResult func release(authorization:@escaping @Sendable()->Bool={true})->Bool {lock.withLockUnchecked{state in
        guard state.holding,!state.retired,authorization() else{return false}
        state.holding=false;state.enabled=false;state.speculativeAuthorization=nil;state.foregroundAuthorization=authorization
        return true
    }}
    func allowsFailurePublication(_ admission:Admission)->Bool {lock.withLockUnchecked{state in
        guard !state.retired else{return false}
        switch admission {
        case .ordinary:return !state.everEnabled || (!state.enabled && !state.holding && state.foregroundAuthorization?()==true)
        case .tracked:return state.enabled && !state.holding && state.speculativeAuthorization?()==true
        case .wait,.retired:return false
        }
    }}
    func authorizationForAdmission(_ admission:Admission)->(@Sendable()->Bool)? {
        guard lock.withLockUnchecked({state in admission == .tracked || state.everEnabled}) else{return nil}
        return {[weak self] in self?.allowsFailurePublication(admission)==true}
    }
    func retire(){lock.withLockUnchecked{$0.retired=true;$0.holding=false;$0.speculativeAuthorization=nil;$0.foregroundAuthorization=nil}}
}

/// Only explicitly admitted speculative/promoted-native ranges install this
/// authorization. Default ordinary requests do not acquire any extra grant.
nonisolated enum ReferenceStandbyNetworkAuthorization {
    @TaskLocal static var current:(@Sendable()->Bool)? = nil
    static func check() throws {
        if current?()==false {throw CancellationError()}
    }
    static func detached<T:Sendable>(priority:TaskPriority,
        operation:@escaping @Sendable () async throws ->T)->Task<T,Error> {
        guard let authorization=current else{return Task.detached(priority:priority){try await operation()}}
        return Task.detached(priority:priority){
            try await $current.withValue(authorization){
                try check();let result=try await operation();try check();return result
            }
        }
    }
}
