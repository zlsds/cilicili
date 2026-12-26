import Foundation

/// Single bounded parallel first-link precheck for external DASH audio candidates in automatic mode.
/// Runs overlapped with video relay preflight + mpv init using a 420ms soft cancellation budget
/// (structured task-group cancellation may wait briefly for an in-flight URLSession child to unwind).
nonisolated enum MPVAudioStartupPrecheck {
    static let budgetSeconds: TimeInterval = 0.42
    static let maxConcurrency = 3
    static let maxInitializationProbeBytes = 4 * 1024

    /// Stronger *current-URL* evidence before choosing a synchronous audio-files open.
    /// Use one comparable bounded prefix for every candidate in this exact declared
    /// audio group; otherwise keep the legacy one-byte probe for the entire group.
    /// No extra request, new address, codec priority, or remembered host penalty.
    static func initializationProbeLimit(selectedStream:DASHStream?,advertised:[DASHStream],runnableURLs:[URL])->Int {
        guard let selectedStream,selectedStream.codecs?.lowercased().hasPrefix("mp4a.")==true,
              runnableURLs.count>=2,Set(runnableURLs).count==runnableURLs.count else{return 1}
        let compatible=advertised.contains(selectedStream) ? advertised.filter{
            $0.id != selectedStream.id && $0.codecs?.lowercased().hasPrefix("mp4a.")==true && ($0.bandwidth ?? 0)>0
        } : []
        let streams=Set([selectedStream]+compatible)
        var limit=1
        for url in runnableURLs {
            guard DASHAudioRecovery.accepts(url) else{return 1}
            let matches=streams.filter{stream in
                URL(string:stream.baseURL)==url || stream.backupPlayURLs.contains(url)
            }
            guard matches.count==1,let stream=matches.first,
                  let segment=stream.segmentBase,let initialization=segment.initializationByteRange,
                  initialization.start==0,initialization.endInclusive>0,
                  initialization.endInclusive<Int64(maxInitializationProbeBytes) else{return 1}
            var end=initialization.endInclusive
            if let index=segment.indexByteRange,index.start==end+1,
               index.endInclusive>=index.start,index.endInclusive<Int64(maxInitializationProbeBytes){
                end=index.endInclusive
            }
            limit=max(limit,Int(end+1))
        }
        return limit
    }

    /// Attempt-local evidence used only in multi-route initializer probing. A
    /// complete strict 206 prefix remains preferred. If none qualifies, retain
    /// the first observed valid first-byte route just as a legacy 1B probe would,
    /// unless an already confirmed exact failure disqualifies it. Never persist.
    nonisolated final class FirstByteEvidence:@unchecked Sendable {
        private let lock=NSLock()
        private var first:[URL:ContinuousClock.Instant]=[:]
        private var complete:[URL:ContinuousClock.Instant]=[:]
        private var unavailable=Set<URL>()
        func record(_ url:URL,at:ContinuousClock.Instant=ContinuousClock.now){
            guard !Task.isCancelled else{return}
            lock.withLock{if !unavailable.contains(url),first[url]==nil{first[url]=at}}
        }
        func observe(_ url:URL,disposition:ProbeDisposition,at:ContinuousClock.Instant=ContinuousClock.now){
            lock.withLock{
                switch disposition{
                case .transportFailure,.httpFailure:
                    unavailable.insert(url);first.removeValue(forKey:url);complete.removeValue(forKey:url)
                case .playable:
                    if !unavailable.contains(url),complete[url]==nil{complete[url]=at}
                case .unconfirmed:break
                }
            }
        }
        func isUnavailable(_ url:URL)->Bool{lock.withLock{unavailable.contains(url)}}
        func preferred(in ordered:[URL],from start:ContinuousClock.Instant,through deadline:ContinuousClock.Instant,requiresComplete:Bool=false)->URL?{
            lock.withLock{
                let observed=requiresComplete ? complete:first
                var best:(URL,ContinuousClock.Instant)?
                for url in ordered {
                    guard !unavailable.contains(url),let time=observed[url],time>=start,time<=deadline else{continue}
                    if best==nil || time<best!.1 {best=(url,time)}
                }
                return best?.0
            }
        }
    }

    static func request(url:URL,headers:[String:String],prefixBytes:Int=1)->URLRequest{
        let limit=max(1,min(prefixBytes,maxInitializationProbeBytes))
        var req=URLRequest(url:url);req.httpMethod="GET";req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        req.timeoutInterval=budgetSeconds;req.networkServiceType = .responsiveData
        for (k,v) in headers{req.setValue(v,forHTTPHeaderField:k)}
        req.setValue("bytes=0-\(limit-1)",forHTTPHeaderField:"Range");req.setValue("identity",forHTTPHeaderField:"Accept-Encoding")
        return req
    }


    enum ProbeDisposition: Sendable, Equatable {
        case playable
        case transportFailure(host: String, reason: String)
        case httpFailure(host: String, statusCode: Int)
        case unconfirmed
    }

    struct Outcome: Sendable, Equatable {
        let audioFiles: [String]
        let fallbackAudio: [String]?
        let allConfirmedUnavailable: Bool
        let lastFailedAudioHost: String?
        let lastFailedStatusCode: Int?
        let lastFailureReason: String?
        let elapsedMs: Double
        let skippedDeadCount: Int
        let probedCount: Int
    }

    static func classify(response:HTTPURLResponse,count:Int,requestedURL:URL,requiredPrefixBytes:Int=1)->ProbeDisposition {
        // Only an explicit blocked destination is a per-URL policy rejection.
        // A terminal allowed redirect (e.g. hop budget), absent Location, and
        // ordinary 3xx responses stay unconfirmed rather than killing audio.
        if [301,302,303,307,308].contains(response.statusCode),
           let location=response.value(forHTTPHeaderField:"Location")?.trimmingCharacters(in:.whitespacesAndNewlines),
           !location.isEmpty,let destination=URL(string:location,relativeTo:response.url ?? requestedURL)?.absoluteURL,
           !SharedMediaProbeRedirectFence.permitsRedirect(original:requestedURL,target:destination){
            return .httpFailure(host:requestedURL.host?.lowercased() ?? "unknown",statusCode:response.statusCode)
        }
        return classify(statusCode:response.statusCode,count:count,host:requestedURL.host,requiredPrefixBytes:requiredPrefixBytes)
    }

    static func classify(statusCode: Int, count: Int, host: String?,requiredPrefixBytes:Int=1) -> ProbeDisposition {
        if requiredPrefixBytes>1 {
            // A valid header or partial body isn't a decoded audio track. Missing
            // initialization bytes are *unconfirmed*, never a route/codec failure.
            if statusCode==206,count==requiredPrefixBytes{return .playable}
        } else if count>0,(200...299).contains(statusCode) {
            return .playable
        }
        if (400...599).contains(statusCode) || statusCode == 959 {
            return .httpFailure(host: host?.lowercased() ?? "unknown", statusCode: statusCode)
        }
        return .unconfirmed
    }

    static func classify(error: Error, host: String?) -> ProbeDisposition {
        if error is CancellationError { return .unconfirmed }
        guard let urlError = error as? URLError else { return .unconfirmed }
        switch urlError.code {
        case .cannotConnectToHost, .secureConnectionFailed, .serverCertificateUntrusted,
             .serverCertificateHasBadDate, .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot:
            let failingHost = urlError.failingURL?.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().emptyToNil
            let label = failingHost ?? host?.lowercased() ?? "unknown"
            return .transportFailure(host: label, reason: "urle=\(urlError.code.rawValue)")
        case .cannotFindHost, .dnsLookupFailed, .timedOut, .networkConnectionLost, .cancelled,
             .notConnectedToInternet, .cannotLoadFromNetwork,
             .internationalRoamingOff, .dataNotAllowed, .appTransportSecurityRequiresSecureConnection:
            return .unconfirmed
        default:
            return .unconfirmed
        }
    }

    static func run(
        runnableURLs: [URL],
        knownFailedURLs: [URL],
        budgetSeconds: TimeInterval = budgetSeconds,
        firstByteEvidence:FirstByteEvidence?=nil,
        probe: @escaping @Sendable (URL) async -> ProbeDisposition,
        onTransportFailure: (@Sendable (String, String) -> Void)? = nil
    ) async -> Outcome {
        let start = ContinuousClock.now
        let budgetDuration=Duration.milliseconds(max(50,Int((budgetSeconds*1_000).rounded())))
        let deadline=start.advanced(by:budgetDuration)
        func elapsedMs() -> Double {
            let d = ContinuousClock.now - start
            return Double(d.components.seconds) * 1_000.0 + Double(d.components.attoseconds) / 1e15
        }
        if runnableURLs.isEmpty {
            let failedHost = knownFailedURLs.first?.host?.lowercased()
            return Outcome(
                audioFiles: [],
                fallbackAudio: nil,
                allConfirmedUnavailable: !knownFailedURLs.isEmpty,
                lastFailedAudioHost: failedHost,
                lastFailedStatusCode: nil,
                lastFailureReason: knownFailedURLs.isEmpty ? nil : "allKnownFailed",
                elapsedMs: elapsedMs(),
                skippedDeadCount: knownFailedURLs.count,
                probedCount: 0)
        }

        enum Step: Sendable {
            case probed(index:Int,url:URL,disposition:ProbeDisposition,completedAt:ContinuousClock.Instant)
            case budgetExpired
        }

        let result=await withTaskGroup(of:Step.self) { group in
            group.addTask {
                if firstByteEvidence != nil {try? await Task.sleep(until:deadline,clock:.continuous)}
                else{try? await Task.sleep(for:budgetDuration)}
                return .budgetExpired
            }

            var nextIndex = 0
            var inFlight = 0
            var activeCleanIndices = Set<Int>()
            let limit = max(1, min(maxConcurrency, runnableURLs.count))
            func launchNext() {
                while inFlight < limit, nextIndex < runnableURLs.count {
                    let url = runnableURLs[nextIndex]
                    // Never let an unproven MCDN probe race ahead of still-unprobed/in-flight clean URLs.
                    if url.isPCDNOrMCDNURL, inFlight > 0 {
                        if !activeCleanIndices.isEmpty { break }
                    }
                    let idx = nextIndex
                    nextIndex += 1
                    inFlight += 1
                    if !url.isPCDNOrMCDNURL {
                        activeCleanIndices.insert(idx)
                    }
                    group.addTask {
                        let disposition=await probe(url)
                        // Record a definitive result before yielding to the group;
                        // the winner/deadline may otherwise race this queued step.
                        let completedAt=ContinuousClock.now
                        firstByteEvidence?.observe(url,disposition:disposition,at:completedAt)
                        return .probed(index:idx,url:url,disposition:disposition,completedAt:completedAt)
                    }
                }
            }
            launchNext()

            var deadIndices = Set<Int>()
            var unconfirmedCount = 0
            var probedCount = 0
            var lastFailedHost: String?
            var lastFailedStatus: Int?
            var lastReason: String?

            func remainingCandidates(excluding winnerIndex: Int?, maxCount: Int) -> [String] {
                var urls: [String] = []
                urls.reserveCapacity(maxCount)
                for (idx, url) in runnableURLs.enumerated() {
                    if let winnerIndex, idx == winnerIndex { continue }
                    if deadIndices.contains(idx) || firstByteEvidence?.isUnavailable(url)==true {continue}
                    urls.append(url.absoluteString)
                    if urls.count >= maxCount { break }
                }
                return urls
            }

            func unresolvedOutcome(reason:String?)->Outcome {
                let fallback=remainingCandidates(excluding:nil,maxCount:3)
                return Outcome(audioFiles:[],fallbackAudio:fallback.isEmpty ? nil:fallback,
                    allConfirmedUnavailable:firstByteEvidence != nil && fallback.isEmpty && !Task.isCancelled,
                    lastFailedAudioHost:lastFailedHost,lastFailedStatusCode:lastFailedStatus,lastFailureReason:reason,
                    elapsedMs:elapsedMs(),skippedDeadCount:knownFailedURLs.count,probedCount:probedCount)
            }

            while let step = await group.next() {
                switch step {
                case .budgetExpired:
                    group.cancelAll()
                    return unresolvedOutcome(reason:"precheckBudgetExpired")
                case let .probed(index,url,disposition,completedAt):
                    if firstByteEvidence != nil,completedAt>deadline{
                        group.cancelAll()
                        return unresolvedOutcome(reason:"precheckBudgetExpired")
                    }
                    inFlight -= 1
                    activeCleanIndices.remove(index)
                    probedCount += 1
                    switch disposition {
                    case .playable:
                        group.cancelAll()
                        let fallback = remainingCandidates(excluding: index, maxCount: 2)
                        return Outcome(
                            audioFiles: [url.absoluteString],
                            fallbackAudio: fallback,
                            allConfirmedUnavailable: false,
                            lastFailedAudioHost: nil,
                            lastFailedStatusCode: nil,
                            lastFailureReason: nil,
                            elapsedMs: elapsedMs(),
                            skippedDeadCount: knownFailedURLs.count,
                            probedCount: probedCount)
                    case let .transportFailure(host, reason):
                        deadIndices.insert(index)
                        lastFailedHost = host
                        lastFailedStatus = nil
                        lastReason = reason
                        onTransportFailure?(host, reason)
                    case let .httpFailure(host, statusCode):
                        deadIndices.insert(index)
                        lastFailedHost = host
                        lastFailedStatus = statusCode
                        lastReason = "http=\(statusCode)"
                    case .unconfirmed:
                        unconfirmedCount += 1
                    }
                    if !Task.isCancelled {
                        launchNext()
                    }
                    if inFlight == 0 {
                        group.cancelAll()
                        let hasUnconfirmed = unconfirmedCount > 0 || Task.isCancelled
                        if hasUnconfirmed {
                            return unresolvedOutcome(reason:lastReason)
                        }
                        return Outcome(
                            audioFiles: [],
                            fallbackAudio: nil,
                            allConfirmedUnavailable: true,
                            lastFailedAudioHost: lastFailedHost ?? knownFailedURLs.first?.host?.lowercased(),
                            lastFailedStatusCode: lastFailedStatus,
                            lastFailureReason: lastReason ?? "allProbesFailed",
                            elapsedMs: elapsedMs(),
                            skippedDeadCount: knownFailedURLs.count,
                            probedCount: probedCount)
                    }
                }
            }
            return unresolvedOutcome(reason:lastReason)
        }
        // The structured group is fully drained here. A pending probe can no
        // longer publish a confirmed failure after a legacy winner is selected.
        // Keep complete winners preferred, including a completion that beat the
        // absolute deadline but raced the timer event. None of this runs for 1B.
        guard let firstByteEvidence,!Task.isCancelled else{return result}
        let eligible=runnableURLs.filter{!firstByteEvidence.isUnavailable($0)}
        let consumedWinner=result.audioFiles.first.flatMap{raw in eligible.first{ $0.absoluteString==raw }}
        let completeWinner=consumedWinner ?? firstByteEvidence.preferred(in:eligible,from:start,through:deadline,requiresComplete:true)
        let legacyWinner=completeWinner==nil ? firstByteEvidence.preferred(in:eligible,from:start,through:deadline):nil
        if let winner=completeWinner ?? legacyWinner{
            return Outcome(audioFiles:[winner.absoluteString],fallbackAudio:eligible.filter{$0 != winner}.prefix(2).map(\.absoluteString),
                allConfirmedUnavailable:false,lastFailedAudioHost:nil,lastFailedStatusCode:nil,
                lastFailureReason:legacyWinner==nil ? nil:"initializerUnconfirmedLegacySync",elapsedMs:elapsedMs(),
                skippedDeadCount:knownFailedURLs.count,probedCount:result.probedCount)
        }
        let fallback=eligible.prefix(3).map(\.absoluteString)
        return Outcome(audioFiles:[],fallbackAudio:fallback.isEmpty ? nil:fallback,allConfirmedUnavailable:eligible.isEmpty,
            lastFailedAudioHost:result.lastFailedAudioHost,lastFailedStatusCode:result.lastFailedStatusCode,
            lastFailureReason:result.lastFailureReason,elapsedMs:elapsedMs(),skippedDeadCount:knownFailedURLs.count,probedCount:result.probedCount)
    }
}


/// Shared 1095 external-audio recovery timing, from original mobile runtime.
nonisolated enum MPVAudioRecoveryTiming {
    static let totalFromLoad:TimeInterval=6.5
    static let primaryVerification:TimeInterval=0.65
    static let attachCommandTimeout:TimeInterval=1.7
    static let backupVerification:TimeInterval=0.45
    static func minimumPostFileLoadedGrace(hasBackup:Bool)->TimeInterval{hasBackup ? 2.5:0.9}
}
