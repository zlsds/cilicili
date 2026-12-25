import Foundation

/// Single bounded parallel first-link precheck for external DASH audio candidates in automatic mode.
/// Runs overlapped with video relay preflight + mpv init using a 420ms soft cancellation budget
/// (structured task-group cancellation may wait briefly for an in-flight URLSession child to unwind).
nonisolated enum MPVAudioStartupPrecheck {
    static let budgetSeconds: TimeInterval = 0.42
    static let maxConcurrency = 3
    static func request(url:URL,headers:[String:String])->URLRequest{
        var req=URLRequest(url:url);req.httpMethod="GET";req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        req.timeoutInterval=budgetSeconds;req.networkServiceType = .responsiveData
        req.setValue("bytes=0-0",forHTTPHeaderField:"Range");req.setValue("identity",forHTTPHeaderField:"Accept-Encoding")
        for (k,v) in headers{req.setValue(v,forHTTPHeaderField:k)};return req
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

    static func classify(statusCode: Int, count: Int, host: String?) -> ProbeDisposition {
        if count > 0, (200...299).contains(statusCode) {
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
        probe: @escaping @Sendable (URL) async -> ProbeDisposition,
        onTransportFailure: (@Sendable (String, String) -> Void)? = nil
    ) async -> Outcome {
        let start = ContinuousClock.now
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
            case probed(index: Int, url: URL, disposition: ProbeDisposition)
            case budgetExpired
        }

        return await withTaskGroup(of: Step.self) { group in
            group.addTask {
                try? await Task.sleep(for: .milliseconds(max(50, Int((budgetSeconds * 1_000).rounded()))))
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
                        let disposition = await probe(url)
                        return .probed(index: idx, url: url, disposition: disposition)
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
                    if deadIndices.contains(idx) { continue }
                    urls.append(url.absoluteString)
                    if urls.count >= maxCount { break }
                }
                return urls
            }

            while let step = await group.next() {
                switch step {
                case .budgetExpired:
                    group.cancelAll()
                    let fallback = remainingCandidates(excluding: nil, maxCount: 3)
                    return Outcome(
                        audioFiles: [],
                        fallbackAudio: fallback.isEmpty ? nil : fallback,
                        allConfirmedUnavailable: false,
                        lastFailedAudioHost: lastFailedHost,
                        lastFailedStatusCode: lastFailedStatus,
                        lastFailureReason: "precheckBudgetExpired",
                        elapsedMs: elapsedMs(),
                        skippedDeadCount: knownFailedURLs.count,
                        probedCount: probedCount)
                case let .probed(index, url, disposition):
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
                            let fallback = remainingCandidates(excluding: nil, maxCount: 3)
                            return Outcome(
                                audioFiles: [],
                                fallbackAudio: fallback.isEmpty ? nil : fallback,
                                allConfirmedUnavailable: false,
                                lastFailedAudioHost: lastFailedHost,
                                lastFailedStatusCode: lastFailedStatus,
                                lastFailureReason: lastReason,
                                elapsedMs: elapsedMs(),
                                skippedDeadCount: knownFailedURLs.count,
                                probedCount: probedCount)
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
            let fallback = remainingCandidates(excluding: nil, maxCount: 3)
            return Outcome(
                audioFiles: [],
                fallbackAudio: fallback.isEmpty ? nil : fallback,
                allConfirmedUnavailable: false,
                lastFailedAudioHost: lastFailedHost,
                lastFailedStatusCode: lastFailedStatus,
                lastFailureReason: lastReason,
                elapsedMs: elapsedMs(),
                skippedDeadCount: knownFailedURLs.count,
                probedCount: probedCount)
        }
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
