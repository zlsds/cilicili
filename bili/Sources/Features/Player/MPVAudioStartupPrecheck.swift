import Foundation
import QuartzCore

/// Single bounded parallel first-link precheck for external DASH audio candidates in automatic mode.
/// Uses unstructured child tasks owned by `BackupProbeLease` so a strict primary winner returns in
/// 0ms while already-in-flight same-track signed alternates keep probing inside the remaining 420ms
/// budget to supply an already-verified backup if primary later fails during demux.
nonisolated enum MPVAudioStartupPrecheck {
    static let budgetSeconds: TimeInterval = 0.42
    static let singleOpenRound1BudgetSeconds: TimeInterval = 0.25
    /// Extended single-open round-1 budget used when paused video `loadfile` overlaps
    /// the in-flight audio precheck (aligned with `videoOpenRangeTrialMaxBudgetSeconds = 0.65s`)
    /// so slower single-origin hosts (e.g. `estgoss` ~460–520ms RTT) verify on their single
    /// open connection instead of aborting at 420ms and paying a fresh ~500ms cold `audio-add`.
    static let overlapSingleOpenRound1BudgetSeconds: TimeInterval = 0.65

    /// Tight multi-origin audio hedge schedule policy.
    /// - Proven fast primary (`< 150ms`, trusted, non-degraded): launch primary alone at `t=0`
    ///   and hedge candidate #2 at `110ms` so fast primaries win with 0 wasted secondary stream
    ///   while a stalled primary never burns the budget alone.
    /// - Slow / degraded / cold primary with a distinct-host candidate #2: launch immediately (`0ms`).
    /// - Cold primary with a same-host secondary: hedge at `110ms` to avoid competing sockets on
    ///   the same cold host while still rescuing stalls cleanly.
    enum HedgeSchedulePolicy {
        static let fastPrimaryHedgeDelayNanoseconds: UInt64 = 110_000_000
        static let fastPrimaryThresholdMilliseconds = 150

        static func hedgeDelayNanoseconds(
            primaryURL: URL,
            secondaryURL: URL,
            primaryHealth: PlaybackCDNRouteHealthSummary?
        ) -> UInt64 {
            let primaryHost = (primaryURL.host ?? "").lowercased()
            let secondaryHost = (secondaryURL.host ?? "").lowercased()
            let isDistinctHost = !primaryHost.isEmpty && !secondaryHost.isEmpty && primaryHost != secondaryHost
            if let health = primaryHealth {
                let isObservedSlow = health.averageStartupMilliseconds.map {
                    $0 >= MPVStableVideoRangeRelayPolicy.slowStartupPreflightMilliseconds
                } ?? false
                if health.isDegraded || isObservedSlow {
                    return 0
                }
                if health.isTrustedCandidate,
                   let avgMs = health.averageStartupMilliseconds,
                   avgMs < fastPrimaryThresholdMilliseconds
                {
                    return fastPrimaryHedgeDelayNanoseconds
                }
            }
            return isDistinctHost ? 0 : fastPrimaryHedgeDelayNanoseconds
        }
    }
    /// One first-round owner deadline, used both by the parked producer and
    /// the precheck scheduler. Platform adapters supply only the existing
    /// aggressiveness parameter, not different scheduling rules.
    struct InitialRoundBudget: Sendable {
        let seconds: TimeInterval
        let deadlineAt: CFTimeInterval
        let deadline: ContinuousClock.Instant

        init(hasOpenReservation: Bool, isInitialRound: Bool, allowsAggressiveBudget: Bool,
             overlapsVideoLoad: Bool = false,
             mediaNow: CFTimeInterval = CACurrentMediaTime(), clockNow: ContinuousClock.Instant = .now) {
            if hasOpenReservation && isInitialRound && allowsAggressiveBudget {
                seconds = overlapsVideoLoad
                    ? MPVAudioStartupPrecheck.overlapSingleOpenRound1BudgetSeconds
                    : MPVAudioStartupPrecheck.singleOpenRound1BudgetSeconds
            } else {
                seconds = MPVAudioStartupPrecheck.budgetSeconds
            }
            deadlineAt = mediaNow + seconds
            deadline = clockNow.advanced(by: .milliseconds(Int((seconds * 1000).rounded())))
        }
        /// Recheck after a reserved candidate returned permission for an
        /// ordinary probe, immediately before the actual ordinary request.
        func permitsOrdinaryProbe(now:ContinuousClock.Instant = .now,cancelled:Bool = Task.isCancelled)->Bool {
            !cancelled && now < deadline
        }
    }

    static let maxConcurrency = 3
    static let maxInitializationProbeBytes = 4 * 1024

    /// Release uses the measured ready-at-enqueue path on Mac and iOS. Debug
    /// keeps explicit opt-in A/B control via UserDefaults.
    static var productionReadyAudioHandoffEnabled:Bool {
        #if !DEBUG
        return true
        #else
        return false
        #endif
    }
    static var experimentalAudioLateReadyHandoffEnabled:Bool {
        #if DEBUG && os(macOS)
        return UserDefaults.standard.bool(forKey:"experimentalAudioLateReadyHandoff")
        #else
        return false
        #endif
    }
    /// Release uses multi-candidate single-open audio handoff by default on
    /// Mac and iOS; Debug keeps explicit opt-in A/B control via UserDefaults.
    static var experimentalSingleOpenAudioEnabled:Bool {
        #if !DEBUG
        return true
        #elseif DEBUG
        return UserDefaults.standard.bool(forKey:"experimentalAudioSingleOpenInitializer")
        #else
        return false
        #endif
    }
    static var strictReadyAudioHandoffEnabled:Bool {
        productionReadyAudioHandoffEnabled || experimentalSingleOpenAudioEnabled
    }
    static var readyAudioHandoffEnabled:Bool {
        productionReadyAudioHandoffEnabled || experimentalAudioLateReadyHandoffEnabled || experimentalSingleOpenAudioEnabled
    }

    /// Retired prefix-retention flag kept as false for Mac debug telemetry compatibility.
    static var experimentalPrefixRetentionEnabled:Bool { false }

    /// C1: explicit proof-only experiment; native still gets original direct
    /// audio. Two independent flags prevent accidental live integration.
    static var experimentalOwnerBoundHandoffEnabled:Bool {
        #if DEBUG
        return readyAudioHandoffEnabled || (experimentalPrefixRetentionEnabled && UserDefaults.standard.bool(forKey:"experimentalAudioOwnerBoundHandoff"))
        #else
        return productionReadyAudioHandoffEnabled
        #endif
    }

    static var experimentalNativeAudioAttachmentEnabled:Bool {
        #if DEBUG
        return readyAudioHandoffEnabled || (experimentalOwnerBoundHandoffEnabled && UserDefaults.standard.bool(forKey:"experimentalAudioNativeAttachment"))
        #else
        return productionReadyAudioHandoffEnabled
        #endif
    }

    /// Independent dev ablation. The adapter offers a compatible candidate
    /// only on a confirmed-demand fresh attempt after real original exhaustion.
    static var experimentalCompatibleHedgeEnabled:Bool {
        #if DEBUG
        return UserDefaults.standard.bool(forKey:"experimentalCompatibleAudioHedge")
        #else
        return false
        #endif
    }
    struct CompatibleHedge:Sendable {
        let url:URL
        /// Must verify an exact current signed strict 206 prefix + clean EOF.
        /// No health-score or primary receipt side effects.
        let verify:@Sendable () async->Bool
        var onReady:(@Sendable (CompatibleHedgeProof)->Void)?=nil
    }
    struct CompatibleHedgeProof:Sendable {
        let url:URL
        let verifiedAt:ContinuousClock.Instant
        let elapsedMs:Double
        var isFresh:Bool {
            let age=ContinuousClock.now-verifiedAt
            return age >= .zero && age < .seconds(1)
        }
    }

    /// If probing a complete initializer, only URLs actually declared by the selected
    /// representation may serve as same-track prefix evidence. The list is not a
    /// route authorization by itself; runnable/probe/scope gates remain unchanged.
    static func sameTrackPrefixCandidates(selectedStream: DASHStream?, prefixBytes: Int) -> Set<URL> {
        guard prefixBytes > 1, let selectedStream else { return [] }
        return Set([URL(string: selectedStream.baseURL)].compactMap { $0 } + selectedStream.backupPlayURLs)
    }

    /// Stronger *current-URL* evidence before choosing a synchronous audio-files open.
    /// Use one comparable bounded prefix for every candidate in this exact declared
    /// audio group; otherwise keep the legacy one-byte probe for the entire group.
    /// No extra request, new address, codec priority, or remembered host penalty.
    static func initializationProbeLimit(selectedStream: DASHStream?, advertised: [DASHStream], runnableURLs: [URL]) -> Int {
        guard let selectedStream, selectedStream.codecs?.lowercased().hasPrefix("mp4a.") == true,
              runnableURLs.count >= 2, Set(runnableURLs).count == runnableURLs.count else { return 1 }
        let compatible = advertised.contains(selectedStream) ? advertised.filter {
            $0.id != selectedStream.id && $0.codecs?.lowercased().hasPrefix("mp4a.") == true && ($0.bandwidth ?? 0) > 0
        } : []
        let streams = Set([selectedStream] + compatible)
        var limit = 1
        for url in runnableURLs {
            guard DASHAudioRecovery.accepts(url) else { return 1 }
            let matches = streams.filter { stream in
                URL(string: stream.baseURL) == url || stream.backupPlayURLs.contains(url)
            }
            guard matches.count == 1, let stream = matches.first,
                  let segment = stream.segmentBase, let initialization = segment.initializationByteRange,
                  initialization.start == 0, initialization.endInclusive > 0,
                  initialization.endInclusive < Int64(maxInitializationProbeBytes) else { return 1 }
            var end = initialization.endInclusive
            if let index = segment.indexByteRange, index.start == end + 1,
               index.endInclusive >= index.start, index.endInclusive < Int64(maxInitializationProbeBytes)
            {
                end = index.endInclusive
            }
            limit = max(limit, Int(end + 1))
        }
        return limit
    }

    /// Attempt-local evidence used only in multi-route initializer probing. A
    /// complete strict 206 prefix remains preferred. If none qualifies, retain
    /// the first observed valid first-byte route just as a legacy 1B probe would,
    /// unless an already confirmed exact failure disqualifies it. Never persist.
    nonisolated final class FirstByteEvidence: @unchecked Sendable {
        private let lock = NSLock()
        private var first: [URL: ContinuousClock.Instant] = [:]
        private var complete: [URL: ContinuousClock.Instant] = [:]
        private var unavailable = Set<URL>()
        let retainsVerifiedPrefix:Bool
        private var retainedPrefix:SharedBoundedPrefixProbe.VerifiedPayload?
        private var retentionFrozen=false
        init(retainsVerifiedPrefix:Bool=false) {self.retainsVerifiedPrefix=retainsVerifiedPrefix}

        /// One attempt-local slot, never retain multiple candidate payloads.
        func retentionCallback(for eligible:Set<URL>)->(@Sendable(SharedBoundedPrefixProbe.VerifiedPayload)->Void)? {
            guard retainsVerifiedPrefix else{return nil}
            return { [weak self] payload in
                guard eligible.contains(where:{$0.absoluteString==payload.source.absoluteString}),
                      !Task.isCancelled,let self else{return}
                self.lock.withLock {
                    guard !self.retentionFrozen,self.retainedPrefix==nil,!self.unavailable.contains(payload.source) else{return}
                    self.retainedPrefix=payload
                }
            }
        }

        enum PrefixTakeDisposition:String,Sendable {
            case notRequested,scopeOrSelectionRejected,noRetainedPayload,expired,differentWinner,winnerRejected,missingCompletion,verifiedWinner
        }
        /// Freeze before returning the current winner. Late backup completions
        /// cannot refill the slot or transfer bytes from another representation.
        /// The reason is a fixed enum, not URL/header/token contents.
        func takeVerifiedPrefixResult(winner:String?,scopeIsCurrent:Bool)
            ->(payload:SharedBoundedPrefixProbe.VerifiedPayload?,disposition:PrefixTakeDisposition) {
            lock.withLock {
                retentionFrozen=true
                defer{retainedPrefix=nil}
                guard scopeIsCurrent else{return(nil,.scopeOrSelectionRejected)}
                guard let payload=retainedPrefix else{return(nil,.noRetainedPayload)}
                guard payload.isFresh else{return(nil,.expired)}
                guard winner==payload.source.absoluteString else{return(nil,.differentWinner)}
                guard !unavailable.contains(payload.source) else{return(nil,.winnerRejected)}
                guard complete[payload.source] != nil else{return(nil,.missingCompletion)}
                return(payload,.verifiedWinner)
            }
        }
        func record(_ url: URL, at: ContinuousClock.Instant = ContinuousClock.now) {
            guard !Task.isCancelled else { return }
            lock.withLock { if !unavailable.contains(url), first[url] == nil { first[url] = at } }
        }
        func observe(_ url: URL, disposition: ProbeDisposition, at: ContinuousClock.Instant = ContinuousClock.now) {
            lock.withLock {
                switch disposition {
                case .transportFailure, .httpFailure, .transientUnavailable:
                    // Exclude for this prefix race only; a transient failure is
                    // not persisted as confirmed exact or host evidence.
                    unavailable.insert(url); first.removeValue(forKey: url); complete.removeValue(forKey: url)
                    if retainedPrefix?.source==url{retainedPrefix=nil}
                case .playable:
                    if !unavailable.contains(url), complete[url] == nil { complete[url] = at }
                case .unconfirmed: break
                }
            }
        }
        func isUnavailable(_ url: URL) -> Bool { lock.withLock { unavailable.contains(url) } }
        /// Passive read-only view of already recorded byte timestamps; performs no probes.
        func observedByteTiming(for url: URL, since start: ContinuousClock.Instant) -> (firstByteMs: Double?, completeBytesMs: Double?) {
            func elapsedMs(_ at: ContinuousClock.Instant?) -> Double? {
                guard let at, at >= start else { return nil }
                let d = at - start
                return Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
            }
            return lock.withLock { (elapsedMs(first[url]), elapsedMs(complete[url])) }
        }
        func preferred(in ordered: [URL], from start: ContinuousClock.Instant, through deadline: ContinuousClock.Instant, requiresComplete: Bool = false) -> URL? {
            lock.withLock {
                let observed = requiresComplete ? complete : first
                var best: (URL, ContinuousClock.Instant)?
                for url in ordered {
                    guard !unavailable.contains(url), let time = observed[url], time >= start, time <= deadline else { continue }
                    if best == nil || time < best!.1 { best = (url, time) }
                }
                return best?.0
            }
        }
    }

    /// Attempt-local owner for in-flight same-track background probes and optional Mac ephemeral URLSession.
    /// iOS must never pass a shared `URLSession` here. `dispose()` is idempotent and runs on `deinit`.
    nonisolated final class BackupProbeLease: @unchecked Sendable {
        private let lock = NSLock()
        private var tasks: [Int: Task<Void, Never>] = [:]
        private var deadlineTask: Task<Void, Never>?
        private var hedgeTask: Task<Void, Never>?
        private var verifiedBackupURL: String?
        private var isDisposed = false
        private var probesFinished = false
        private var ownedSession: URLSession?
        private var onSessionRelease: (@Sendable () -> Void)?
        private var scopeValidator: (@Sendable () -> Bool)?

        init(
            ownedSession: URLSession? = nil,
            scopeValidator: (@Sendable () -> Bool)? = nil,
            onSessionRelease: (@Sendable () -> Void)? = nil
        ) {
            self.ownedSession = ownedSession
            self.scopeValidator = scopeValidator
            self.onSessionRelease = onSessionRelease
        }

        deinit {
            dispose()
        }

        func verifiedBackupIfCurrent() -> String? {
            let snapshot: (backup: String?, validator: (@Sendable () -> Bool)?, disposed: Bool) = lock.withLock {
                (verifiedBackupURL, scopeValidator, isDisposed)
            }
            guard !snapshot.disposed, let backup = snapshot.backup else { return nil }
            if let validator = snapshot.validator, !validator() {
                dispose()
                return nil
            }
            return backup
        }

        func isActiveDisposed() -> Bool {
            lock.withLock { isDisposed }
        }

        fileprivate func registerTask(_ task: Task<Void, Never>, forIndex index: Int) {
            let shouldCancel = lock.withLock { () -> Bool in
                if isDisposed || probesFinished { return true }
                tasks[index] = task
                return false
            }
            if shouldCancel { task.cancel() }
        }

        fileprivate func removeTask(forIndex index: Int) {
            lock.withLock { _ = tasks.removeValue(forKey: index) }
        }

        fileprivate func registerDeadlineTask(_ task: Task<Void, Never>) {
            let shouldCancel = lock.withLock { () -> Bool in
                if isDisposed || probesFinished { return true }
                deadlineTask = task
                return false
            }
            if shouldCancel { task.cancel() }
        }

        fileprivate func registerHedgeTask(_ task: Task<Void, Never>) {
            let previous: (old: Task<Void, Never>?, shouldCancelNew: Bool) = lock.withLock {
                if isDisposed || probesFinished { return (nil, true) }
                let old = hedgeTask
                hedgeTask = task
                return (old, false)
            }
            previous.old?.cancel()
            if previous.shouldCancelNew { task.cancel() }
        }

        fileprivate func cancelHedgeTask() {
            let existing = lock.withLock { () -> Task<Void, Never>? in
                let t = hedgeTask
                hedgeTask = nil
                return t
            }
            existing?.cancel()
        }

        fileprivate func cancelTasks(excludingIndices keep: Set<Int>) {
            let cleanup: ([Task<Void, Never>], Task<Void, Never>?) = lock.withLock {
                var removed: [Task<Void, Never>] = []
                for key in Array(tasks.keys) where !keep.contains(key) {
                    if let task = tasks.removeValue(forKey: key) {
                        removed.append(task)
                    }
                }
                let existingHedge = hedgeTask
                hedgeTask = nil
                return (removed, existingHedge)
            }
            cleanup.1?.cancel()
            for task in cleanup.0 { task.cancel() }
        }

        fileprivate func finishProbes(keepVerifiedBackup backup: String?) {
            let cleanup: (tasks: [Task<Void, Never>], deadline: Task<Void, Never>?, hedge: Task<Void, Never>?, session: URLSession?, onRelease: (@Sendable () -> Void)?) = lock.withLock {
                if let backup, !isDisposed, verifiedBackupURL == nil {
                    verifiedBackupURL = backup
                }
                probesFinished = true
                let existingTasks = Array(tasks.values)
                tasks.removeAll(keepingCapacity: false)
                let existingDeadline = deadlineTask
                deadlineTask = nil
                let existingHedge = hedgeTask
                hedgeTask = nil
                let session = ownedSession
                ownedSession = nil
                let release = onSessionRelease
                onSessionRelease = nil
                return (existingTasks, existingDeadline, existingHedge, session, release)
            }
            cleanup.deadline?.cancel()
            cleanup.hedge?.cancel()
            for task in cleanup.tasks { task.cancel() }
            cleanup.session?.invalidateAndCancel()
            cleanup.onRelease?()
        }

        func dispose() {
            let cleanup: (tasks: [Task<Void, Never>], deadline: Task<Void, Never>?, hedge: Task<Void, Never>?, session: URLSession?, onRelease: (@Sendable () -> Void)?) = lock.withLock {
                if isDisposed {
                    return ([], nil, nil, nil, nil)
                }
                isDisposed = true
                probesFinished = true
                verifiedBackupURL = nil
                scopeValidator = nil
                let existingTasks = Array(tasks.values)
                tasks.removeAll(keepingCapacity: false)
                let existingDeadline = deadlineTask
                deadlineTask = nil
                let existingHedge = hedgeTask
                hedgeTask = nil
                let session = ownedSession
                ownedSession = nil
                let release = onSessionRelease
                onSessionRelease = nil
                return (existingTasks, existingDeadline, existingHedge, session, release)
            }
            cleanup.deadline?.cancel()
            cleanup.hedge?.cancel()
            for task in cleanup.tasks { task.cancel() }
            cleanup.session?.invalidateAndCancel()
            cleanup.onRelease?()
        }
    }

    static func request(url: URL, headers: [String: String], prefixBytes: Int = 1) -> URLRequest {
        let limit = max(1, min(prefixBytes, maxInitializationProbeBytes))
        var req = URLRequest(url: url); req.httpMethod = "GET"; req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        req.timeoutInterval = budgetSeconds; req.networkServiceType = .responsiveData
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.setValue("bytes=0-\(limit - 1)", forHTTPHeaderField: "Range"); req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return req
    }

    enum ProbeDisposition: Sendable, Equatable {
        case playable
        case transportFailure(host: String, reason: String)
        case httpFailure(host: String, statusCode: Int)
        case transientUnavailable(host: String, reason: String, statusCode: Int?)
        case unconfirmed
    }

    /// One snapshot of the existing probes. No raw URL, Location, headers or error
    /// descriptions leave this attempt; do not perform new probes for diagnostics.
    nonisolated final class RouteAudit: @unchecked Sendable {
        private let lock = NSLock()
        private var observations: [URL: String] = [:]

        private static func kind(_ disposition: ProbeDisposition) -> String {
            switch disposition {
            case .playable: "playable"
            case .transportFailure: "transportFailure"
            case .httpFailure: "httpFailure"
            case .transientUnavailable: "transientUnavailable"
            case .unconfirmed: "unconfirmed"
            }
        }

        func finish(_ url: URL, disposition: ProbeDisposition,
                    response: HTTPURLResponse? = nil, bytes: Int? = nil,
                    prefix: Int, error: Error? = nil,
                    openInitialization: MPVVideoOpenRangeHandoff.OpenAudioCandidateObservation? = nil) {
            var fields = [Self.kind(disposition)]
            if let openInitialization {
                fields.append("openPhase=\(openInitialization.phase)")
                fields.append("openMs=\(Int(openInitialization.elapsedMs.rounded()))")
                if let status=openInitialization.status { fields.append("openHTTP=\(status)") }
                if let bytes=openInitialization.bytes { fields.append("openBytes=\(bytes)") }
                if let headerMs=openInitialization.headerValidatedMs { fields.append("openHeaderMs=\(headerMs)") }
                if let bodyMs=openInitialization.initializerVerifiedMs { fields.append("openInitializerMs=\(bodyMs)") }
            }
            if let response {
                fields.append("http=\(response.statusCode)")
                fields.append("bytes=\(bytes ?? 0)")
                fields.append("validPrefix=\(SharedBoundedPrefixProbe.expectedPrefixByteCount(response,limit:prefix,requireExactPrefix:prefix>1) != nil ? 1 : 0)")
                if [301,302,303,307,308].contains(response.statusCode) {
                    if let location=response.value(forHTTPHeaderField:"Location"),
                       let target=URL(string:location,relativeTo:response.url ?? url)?.absoluteURL {
                        let permitted=SharedMediaProbeRedirectFence.permitsRedirect(original:url,target:target)
                        fields.append("redirect=\(permitted ? "permittedNotFollowed":"disallowed")")
                        fields.append("targetHost=\(MPVStableVideoRangeRelay.strictCDNHostLabel(for:target.host))")
                    } else { fields.append("redirect=invalidLocation") }
                }
            }
            if let code=(error as? URLError)?.code.rawValue { fields.append("urle=\(code)") }
            lock.withLock { observations[url]=fields.joined(separator:",") }
        }

        func snapshot(runnable:[URL],knownFailed:[URL]) -> String {
            let known=Set(knownFailed)
            let urls=(runnable+knownFailed).removingDuplicates()
            return lock.withLock {
                urls.prefix(32).enumerated().map { index,url in
                    let host=MPVStableVideoRangeRelay.strictCDNHostLabel(for:url.host)
                    let state=known.contains(url) ? "knownFailedHost" : observations[url] ?? "notObserved"
                    return "\(index):\(host):\(state)"
                }.joined(separator:";") + (urls.count>32 ? ";capped=\(urls.count-32)" : "")
            }
        }
    }

    struct Outcome: @unchecked Sendable {
        let audioFiles: [String]
        let fallbackAudio: [String]?
        var allConfirmedUnavailable: Bool
        let lastFailedAudioHost: String?
        let lastFailedStatusCode: Int?
        let lastFailureReason: String?
        let elapsedMs: Double
        let skippedDeadCount: Int
        let probedCount: Int
        /// Non-nil only when `audioProbePrefixBytes > 1`, strict primary won (not
        /// `initializerUnconfirmedLegacySync`), and >= 1 same-track declared signed alternate
        /// is already 206-init verified or still in-flight inside `backupProbeLease`.
        let deferredInitialPrimary: String?
        /// Active lease owning background same-track probes (if still running) and/or
        /// the already-verified backup URL + scope validator + optional Mac URLSession.
        let backupProbeLease: BackupProbeLease?
        // Exact attempt-local observations frozen before returning to the owner.
        var confirmedFailedURLs: Set<URL> = []
        var diagnosticProbePlan:SharedAudioTerminalEvidence.ProbePlan?=nil
        var transientUnavailableURLs: Set<URL> = []
        /// Choose the existing attempt-terminal path, not a new native raw
        /// attempt, if no audio remained. Transient candidates must not be
        /// represented as confirmed failure/compatibility evidence.
        var noUsableAudioThisAttempt: Bool {
            allConfirmedUnavailable || (!transientUnavailableURLs.isEmpty
                && audioFiles.isEmpty && (fallbackAudio?.isEmpty ?? true) && deferredInitialPrimary == nil)
        }
        var confirmedRedirectFailures: Set<URL> = []
        var unconfirmedProbeURLs: Set<URL> = []
        var verifiedWinner:HLSVerifiedStartupPrefix.MacWinnerLease? = nil
        var verifiedWinnerDisposition:FirstByteEvidence.PrefixTakeDisposition = .notRequested
        var compatibleHedgeStarted=false
        var compatibleHedgeProof:CompatibleHedgeProof?=nil
        var primaryFirstByteMs: Double? = nil
        var primaryCompletePrefixMs: Double? = nil

        init(
            audioFiles: [String],
            fallbackAudio: [String]?,
            allConfirmedUnavailable: Bool,
            lastFailedAudioHost: String?,
            lastFailedStatusCode: Int?,
            lastFailureReason: String?,
            elapsedMs: Double,
            skippedDeadCount: Int,
            probedCount: Int,
            deferredInitialPrimary: String? = nil,
            backupProbeLease: BackupProbeLease? = nil
        ) {
            self.audioFiles = audioFiles
            self.fallbackAudio = fallbackAudio
            self.allConfirmedUnavailable = allConfirmedUnavailable
            self.lastFailedAudioHost = lastFailedAudioHost
            self.lastFailedStatusCode = lastFailedStatusCode
            self.lastFailureReason = lastFailureReason
            self.elapsedMs = elapsedMs
            self.skippedDeadCount = skippedDeadCount
            self.probedCount = probedCount
            self.deferredInitialPrimary = deferredInitialPrimary
            self.backupProbeLease = backupProbeLease
        }
    }

    static func classify(response: HTTPURLResponse, count: Int, requestedURL: URL, requiredPrefixBytes: Int = 1) -> ProbeDisposition {
        if [301, 302, 303, 307, 308].contains(response.statusCode),
           let location = response.value(forHTTPHeaderField: "Location")?.trimmingCharacters(in: .whitespacesAndNewlines),
           !location.isEmpty, let destination = URL(string: location, relativeTo: response.url ?? requestedURL)?.absoluteURL,
           !SharedMediaProbeRedirectFence.permitsRedirect(original: requestedURL, target: destination)
        {
            return .httpFailure(host: requestedURL.host?.lowercased() ?? "unknown", statusCode: response.statusCode)
        }
        return classify(statusCode: response.statusCode, count: count, host: requestedURL.host, requiredPrefixBytes: requiredPrefixBytes)
    }

    static func classify(statusCode: Int, count: Int, host: String?, requiredPrefixBytes: Int = 1) -> ProbeDisposition {
        if requiredPrefixBytes > 1 {
            if statusCode == 206, count == requiredPrefixBytes { return .playable }
        } else if count > 0, (200...299).contains(statusCode) {
            return .playable
        }
        if PlaybackTransientRouteEvidence.isTemporaryHTTPStatus(statusCode) {
            return .transientUnavailable(host: host?.lowercased() ?? "unknown",
                reason: "http=\(statusCode)", statusCode: statusCode)
        }
        if (400...599).contains(statusCode) || statusCode == 959 {
            return .httpFailure(host: host?.lowercased() ?? "unknown", statusCode: statusCode)
        }
        return .unconfirmed
    }

    static func classify(error: Error, host: String?, confirmedRedirectStatus: Int? = nil) -> ProbeDisposition {
        if error is CancellationError || Task.isCancelled { return .unconfirmed }
        guard let urlError = error as? URLError else { return .unconfirmed }
        // Foundation may surface badURL/unsupportedURL instead of the actual
        // redirect response. Only an attempt-local delegate denial for this
        // exact request proves policy rejection; a bare URL error never does.
        if let status=confirmedRedirectStatus,[301,302,303,307,308].contains(status),
            urlError.code == .badURL || urlError.code == .unsupportedURL {
            return .httpFailure(host:host?.lowercased() ?? "unknown",statusCode:status)
        }
        switch urlError.code {
        case .cannotConnectToHost:
            let failingHost = urlError.failingURL?.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().emptyToNil
            return .transientUnavailable(host: failingHost ?? host?.lowercased() ?? "unknown",
                reason: "urle=\(urlError.code.rawValue)", statusCode: nil)
        case .secureConnectionFailed, .serverCertificateUntrusted,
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

    private final class RunState: @unchecked Sendable {
        let lock = NSLock()
        let runnableURLs: [URL]
        let knownFailedURLs: [URL]
        let start: ContinuousClock.Instant
        let deadline: ContinuousClock.Instant
        let firstByteEvidence: FirstByteEvidence?
        let sameTrackBackupURLs: Set<URL>
        let lease: BackupProbeLease
        let limit: Int
        let preferDeferredPrimaryForOpenAudio: Bool
        let deduplicateConcurrentHosts: Bool
        let primaryHedgeDelayNanoseconds: UInt64
        var secondaryHedgeReleased: Bool
        var hedgeTimerScheduled = false
        let probe: @Sendable (URL) async -> ProbeDisposition
        let onTransportFailure: (@Sendable (String, String) -> Void)?
        let compatibleHedge:CompatibleHedge?
        var compatibleStarted=false
        var compatibleInFlight=false
        var compatibleProof:CompatibleHedgeProof?

        var continuation: CheckedContinuation<Outcome, Never>?
        var winnerResumed = false
        var winnerFrozen = false
        var frozenWinner: (index: Int, url: URL, completedAt: ContinuousClock.Instant)?
        var nextIndex = 0
        var deferredMCDNIndices: [Int] = []
        var deferredSameHostIndices: [Int] = []
        var inFlight = 0
        var activeCleanIndices = Set<Int>()
        var inFlightURLs: [Int: URL] = [:]
        var inFlightSameTrackIndices = Set<Int>()
        var deadIndices = Set<Int>()
        var transientDeadIndices = Set<Int>()
        var deniedRedirectIndices = Set<Int>()
        var unconfirmedIndices = Set<Int>()
        var unconfirmedCount = 0
        var probedCount = 0
        var lastFailedHost: String?
        var lastFailedStatus: Int?
        var lastReason: String?
        var deadlineExpired = false
        var probesCompleted = false
        var isDeferred = false

        init(
            runnableURLs: [URL],
            knownFailedURLs: [URL],
            start: ContinuousClock.Instant,
            deadline: ContinuousClock.Instant,
            firstByteEvidence: FirstByteEvidence?,
            sameTrackBackupURLs: Set<URL>,
            lease: BackupProbeLease,
            preferDeferredPrimaryForOpenAudio: Bool = false,
            deduplicateConcurrentHosts: Bool = false,
            primaryHedgeDelayNanoseconds: UInt64 = 0,
            probe: @escaping @Sendable (URL) async -> ProbeDisposition,
            onTransportFailure: (@Sendable (String, String) -> Void)?,
            compatibleHedge:CompatibleHedge?
        ) {
            self.runnableURLs = runnableURLs
            self.knownFailedURLs = knownFailedURLs
            self.start = start
            self.deadline = deadline
            self.firstByteEvidence = firstByteEvidence
            self.sameTrackBackupURLs = sameTrackBackupURLs
            self.lease = lease
            self.preferDeferredPrimaryForOpenAudio = preferDeferredPrimaryForOpenAudio
            self.deduplicateConcurrentHosts = deduplicateConcurrentHosts
            self.primaryHedgeDelayNanoseconds = primaryHedgeDelayNanoseconds
            self.secondaryHedgeReleased = primaryHedgeDelayNanoseconds == 0
            self.limit = max(1, min(maxConcurrency, runnableURLs.count+(compatibleHedge == nil ? 0:1)))
            self.probe = probe
            self.onTransportFailure = onTransportFailure
            self.compatibleHedge=compatibleHedge
        }

        func elapsedMs() -> Double {
            let d = ContinuousClock.now - start
            return Double(d.components.seconds) * 1_000.0 + Double(d.components.attoseconds) / 1e15
        }

        private func remainingCandidatesLocked(excluding winnerIndex: Int?, maxCount: Int) -> [String] {
            var urls: [String] = []
            urls.reserveCapacity(maxCount)
            for (idx, url) in runnableURLs.enumerated() {
                if let winnerIndex, idx == winnerIndex { continue }
                if deadIndices.contains(idx) || firstByteEvidence?.isUnavailable(url) == true { continue }
                urls.append(url.absoluteString)
                if urls.count >= maxCount { break }
            }
            return urls
        }

        private func verifiedBackupCandidateLocked(excluding winnerIndex: Int, winnerURL: URL) -> String? {
            guard let evidence = firstByteEvidence,
                  sameTrackBackupURLs.contains(winnerURL)
            else { return nil }
            let others = runnableURLs.enumerated().compactMap { offset, candidate -> URL? in
                guard offset != winnerIndex,
                      candidate != winnerURL,
                      !deadIndices.contains(offset),
                      !evidence.isUnavailable(candidate),
                      sameTrackBackupURLs.contains(candidate)
                else { return nil }
                return candidate
            }
            return evidence.preferred(in: others, from: start, through: deadline, requiresComplete: true)?.absoluteString
        }

        func unresolvedOutcomeLocked(reason: String?, callerCancelled: Bool) -> Outcome {
            if let evidence = firstByteEvidence, !callerCancelled {
                let eligible = runnableURLs.filter { !evidence.isUnavailable($0) }
                if let completeWinner = evidence.preferred(in: eligible, from: start, through: deadline, requiresComplete: true) {
                    let fallback = eligible.filter { $0 != completeWinner }.prefix(2).map(\.absoluteString)
                    return Outcome(
                        audioFiles: [completeWinner.absoluteString],
                        fallbackAudio: fallback,
                        allConfirmedUnavailable: false,
                        lastFailedAudioHost: nil,
                        lastFailedStatusCode: nil,
                        lastFailureReason: nil,
                        elapsedMs: elapsedMs(),
                        skippedDeadCount: knownFailedURLs.count,
                        probedCount: probedCount)
                }
                if let legacyWinner = evidence.preferred(in: eligible, from: start, through: deadline, requiresComplete: false) {
                    let fallback = eligible.filter { $0 != legacyWinner }.prefix(2).map(\.absoluteString)
                    return Outcome(
                        audioFiles: [legacyWinner.absoluteString],
                        fallbackAudio: fallback,
                        allConfirmedUnavailable: false,
                        lastFailedAudioHost: nil,
                        lastFailedStatusCode: nil,
                        lastFailureReason: "initializerUnconfirmedLegacySync",
                        elapsedMs: elapsedMs(),
                        skippedDeadCount: knownFailedURLs.count,
                        probedCount: probedCount)
                }
                let fallback = eligible.prefix(3).map(\.absoluteString)
                return Outcome(
                    audioFiles: [],
                    fallbackAudio: fallback.isEmpty ? nil : fallback,
                    allConfirmedUnavailable: eligible.isEmpty,
                    lastFailedAudioHost: lastFailedHost,
                    lastFailedStatusCode: lastFailedStatus,
                    lastFailureReason: reason,
                    elapsedMs: elapsedMs(),
                    skippedDeadCount: knownFailedURLs.count,
                    probedCount: probedCount)
            }
            let fallback = remainingCandidatesLocked(excluding: nil, maxCount: 3)
            return Outcome(
                audioFiles: [],
                fallbackAudio: fallback.isEmpty ? nil : fallback,
                allConfirmedUnavailable: false,
                lastFailedAudioHost: lastFailedHost,
                lastFailedStatusCode: lastFailedStatus,
                lastFailureReason: reason,
                elapsedMs: elapsedMs(),
                skippedDeadCount: knownFailedURLs.count,
                probedCount: probedCount)
        }

        private func hasLaunchableDeferredSameHostLocked() -> Bool {
            guard !deferredSameHostIndices.isEmpty else { return false }
            let activeHosts = Set(inFlightURLs.values.compactMap { $0.host?.lowercased().emptyToNil })
            return deferredSameHostIndices.contains { idx in
                let candidate = runnableURLs[idx]
                if candidate.isPCDNOrMCDNURL, inFlight > 0, !activeCleanIndices.isEmpty {
                    return false
                }
                guard let host = candidate.host?.lowercased().emptyToNil else { return true }
                return !activeHosts.contains(host)
            }
        }

        func launchNext() {
            if ContinuousClock.now >= deadline {
                handleDeadlineExpired()
                return
            }
            var shouldScheduleHedge = false
            lock.withLock {
                guard !winnerFrozen, !probesCompleted, !deadlineExpired, !lease.isActiveDisposed() else { return }
                let effectiveLimit = secondaryHedgeReleased ? limit : 1
                var activeHosts = deduplicateConcurrentHosts
                    ? Set(inFlightURLs.values.compactMap { $0.host?.lowercased().emptyToNil })
                    : []
                var toLaunch: [(index: Int, url: URL)] = []
                while inFlight + (compatibleInFlight ? 1 : 0) < effectiveLimit {
                    if nextIndex < runnableURLs.count {
                        let idx = nextIndex
                        let url = runnableURLs[idx]
                        nextIndex += 1
                        if url.isPCDNOrMCDNURL, inFlight > 0, !activeCleanIndices.isEmpty {
                            deferredMCDNIndices.append(idx)
                            continue
                        }
                        if deduplicateConcurrentHosts,
                           let host = url.host?.lowercased().emptyToNil,
                           activeHosts.contains(host)
                        {
                            deferredSameHostIndices.append(idx)
                            continue
                        }
                        inFlight += 1
                        inFlightURLs[idx] = url
                        if deduplicateConcurrentHosts, let host = url.host?.lowercased().emptyToNil {
                            activeHosts.insert(host)
                        }
                        if !url.isPCDNOrMCDNURL {
                            activeCleanIndices.insert(idx)
                        }
                        toLaunch.append((idx, url))
                    } else if let pos = deferredSameHostIndices.firstIndex(where: { idx in
                        let candidate = runnableURLs[idx]
                        if candidate.isPCDNOrMCDNURL, inFlight > 0, !activeCleanIndices.isEmpty {
                            return false
                        }
                        guard deduplicateConcurrentHosts, let host = candidate.host?.lowercased().emptyToNil else {
                            return true
                        }
                        return !activeHosts.contains(host)
                    }) {
                        let idx = deferredSameHostIndices.remove(at: pos)
                        let url = runnableURLs[idx]
                        inFlight += 1
                        inFlightURLs[idx] = url
                        if deduplicateConcurrentHosts, let host = url.host?.lowercased().emptyToNil {
                            activeHosts.insert(host)
                        }
                        if !url.isPCDNOrMCDNURL {
                            activeCleanIndices.insert(idx)
                        }
                        toLaunch.append((idx, url))
                    } else if !deferredMCDNIndices.isEmpty, activeCleanIndices.isEmpty,
                              let pos = deferredMCDNIndices.firstIndex(where: { idx in
                                  guard deduplicateConcurrentHosts,
                                        let host = runnableURLs[idx].host?.lowercased().emptyToNil
                                  else { return true }
                                  return !activeHosts.contains(host)
                              })
                    {
                        let idx = deferredMCDNIndices.remove(at: pos)
                        let url = runnableURLs[idx]
                        inFlight += 1
                        inFlightURLs[idx] = url
                        if deduplicateConcurrentHosts, let host = url.host?.lowercased().emptyToNil {
                            activeHosts.insert(host)
                        }
                        toLaunch.append((idx, url))
                    } else {
                        break
                    }
                }
                if !secondaryHedgeReleased, !hedgeTimerScheduled, inFlight > 0,
                   nextIndex < runnableURLs.count
                {
                    let hasDistinctHostCandidate = !deduplicateConcurrentHosts
                        || runnableURLs[nextIndex...].contains { candidate in
                            guard let host = candidate.host?.lowercased().emptyToNil else { return true }
                            return !activeHosts.contains(host)
                        }
                    if hasDistinctHostCandidate {
                        hedgeTimerScheduled = true
                        shouldScheduleHedge = true
                    }
                }
                for item in toLaunch {
                    let task = Task.detached(priority: .userInitiated) {
                        guard !Task.isCancelled, ContinuousClock.now < self.deadline else {
                            self.handleProbeCompletion(index:item.index,url:item.url,disposition:.unconfirmed,completedAt:ContinuousClock.now)
                            return
                        }
                        let disposition = await self.probe(item.url)
                        let completedAt = ContinuousClock.now
                        self.handleProbeCompletion(index: item.index, url: item.url, disposition: disposition, completedAt: completedAt)
                    }
                    lease.registerTask(task, forIndex: item.index)
                }
            }
            if shouldScheduleHedge {
                let delayNs = primaryHedgeDelayNanoseconds
                let hedgeTask = Task.detached(priority: .userInitiated) { [self] in
                    try? await Task.sleep(nanoseconds: delayNs)
                    guard !Task.isCancelled, ContinuousClock.now < self.deadline else { return }
                    let shouldLaunch = self.lock.withLock { () -> Bool in
                        guard !self.winnerFrozen, !self.probesCompleted, !self.deadlineExpired,
                              !self.lease.isActiveDisposed(), !self.secondaryHedgeReleased
                        else { return false }
                        self.secondaryHedgeReleased = true
                        return true
                    }
                    if shouldLaunch {
                        self.launchNext()
                    }
                }
                lease.registerHedgeTask(hedgeTask)
            }
            launchCompatibleIfSpare()
        }

        /// All primary candidates must already have been admitted. If all
        /// three occupied the initial slots, only a confirmed failure releases
        /// one for the hedge. It can never delay a primary probe or winner.
        private func canLaunchCompatibleLocked()->Bool {
            compatibleHedge != nil && !compatibleStarted && !winnerFrozen && !probesCompleted && !deadlineExpired
                && nextIndex==runnableURLs.count && deferredMCDNIndices.isEmpty && deferredSameHostIndices.isEmpty
                && inFlight>0 && inFlight<limit
                && (runnableURLs.count<maxConcurrency || !deadIndices.subtracting(transientDeadIndices).isEmpty)
        }
        private func launchCompatibleIfSpare(){
            lock.withLock{
                guard canLaunchCompatibleLocked(),!lease.isActiveDisposed(),let hedge=compatibleHedge else{return}
                compatibleStarted=true;compatibleInFlight=true
                let index=runnableURLs.count // disjoint from primary IDs
                let task=Task.detached(priority:.userInitiated){[self] in
                    let began=ContinuousClock.now
                    guard !Task.isCancelled else{return}
                    let verified=await hedge.verify(),completedAt=ContinuousClock.now
                    lease.removeTask(forIndex:index)
                    let proof:CompatibleHedgeProof?=lock.withLock{
                        compatibleInFlight=false
                        guard !Task.isCancelled,verified,!winnerFrozen,!probesCompleted,!deadlineExpired,
                              !lease.isActiveDisposed(),completedAt<=deadline else{return nil}
                        let elapsed=completedAt-began
                        let proof=CompatibleHedgeProof(url:hedge.url,verifiedAt:completedAt,
                            elapsedMs:Double(elapsed.components.seconds)*1000+Double(elapsed.components.attoseconds)/1e15)
                        compatibleProof=proof
                        return proof
                    }
                    if let proof{hedge.onReady?(proof)}
                }
                // Register while the scheduler lock owns admission, so the
                // primary winner cannot cancel its other tasks before this one
                // becomes visible to the same existing lease.
                lease.registerTask(task,forIndex:index)
            }
        }

        private func handleProbeCompletion(index: Int, url: URL, disposition: ProbeDisposition, completedAt: ContinuousClock.Instant) {
            lease.removeTask(forIndex: index)
            if firstByteEvidence != nil, completedAt <= deadline {
                // Only write positive/local evidence after winner freezes; never pollute avoidance.
                let allowObserve = lock.withLock { !winnerFrozen && !probesCompleted && !lease.isActiveDisposed() }
                if allowObserve || disposition == .playable {
                    firstByteEvidence?.observe(url, disposition: disposition, at: completedAt)
                }
            }

            var resumeTarget: (CheckedContinuation<Outcome, Never>, Outcome)?
            var transportFailureToEmit: (String, String)?
            var shouldFinishAll = false
            var keepVerifiedBackup: String?
            var shouldDisposeLease = false
            var keepOnlyInFlightIndices: Set<Int>?
            var shouldLaunchMore = false

            lock.withLock {
                guard !probesCompleted, !lease.isActiveDisposed() else { return }

                // Late completion past absolute 420ms deadline is strictly ignored.
                if completedAt > deadline {
                    if isDeferred {
                        inFlightSameTrackIndices.remove(index)
                        if inFlightSameTrackIndices.isEmpty {
                            probesCompleted = true
                            shouldFinishAll = true
                        }
                    }
                    return
                }

                // Background completion AFTER strict primary winner already froze.
                // NEVER call onTransportFailure or write MPVExternalAudioHostAvoidance!
                if winnerFrozen {
                    guard isDeferred, let frozen = frozenWinner else { return }
                    inFlightSameTrackIndices.remove(index)
                    if disposition == .playable, url != frozen.url, sameTrackBackupURLs.contains(url) {
                        probesCompleted = true
                        shouldFinishAll = true
                        keepVerifiedBackup = url.absoluteString
                    } else if inFlightSameTrackIndices.isEmpty {
                        probesCompleted = true
                        shouldFinishAll = true
                    }
                    return
                }

                inFlight -= 1
                inFlightURLs.removeValue(forKey: index)
                activeCleanIndices.remove(index)
                probedCount += 1

                switch disposition {
                case .playable:
                    winnerFrozen = true
                    winnerResumed = true
                    frozenWinner = (index, url, completedAt)
                    let cont = continuation
                    continuation = nil

                    if firstByteEvidence != nil,
                       sameTrackBackupURLs.contains(url)
                    {
                        let existingBackup = verifiedBackupCandidateLocked(excluding: index, winnerURL: url)
                        let eligibleInFlight = Set(inFlightURLs.compactMap { offset, candidate -> Int? in
                            guard offset != index,
                                  candidate != url,
                                  !deadIndices.contains(offset),
                                  firstByteEvidence?.isUnavailable(candidate) != true,
                                  sameTrackBackupURLs.contains(candidate)
                            else { return nil }
                            return offset
                        })
                        let fallback = remainingCandidatesLocked(excluding: index, maxCount: 2)
                        if preferDeferredPrimaryForOpenAudio {
                            // Open-audio reservation already holds an active verified stream for this winner;
                            // cancel all losing in-flight tasks immediately (0 wasted bandwidth after win).
                            probesCompleted = true
                            shouldDisposeLease = true
                            if let cont {
                                let outcome = Outcome(
                                    audioFiles: [],
                                    fallbackAudio: fallback,
                                    allConfirmedUnavailable: false,
                                    lastFailedAudioHost: nil,
                                    lastFailedStatusCode: nil,
                                    lastFailureReason: nil,
                                    elapsedMs: elapsedMs(),
                                    skippedDeadCount: knownFailedURLs.count,
                                    probedCount: probedCount,
                                    deferredInitialPrimary: url.absoluteString)
                                resumeTarget = (cont, outcome)
                            }
                        } else if let existingBackup {
                            // Backup already passed 206 init: immediately cancel remaining probes & release Mac URLSession.
                            isDeferred = true
                            probesCompleted = true
                            shouldFinishAll = true
                            keepVerifiedBackup = existingBackup
                            if let cont {
                                let outcome = Outcome(
                                    audioFiles: [],
                                    fallbackAudio: fallback,
                                    allConfirmedUnavailable: false,
                                    lastFailedAudioHost: nil,
                                    lastFailedStatusCode: nil,
                                    lastFailureReason: nil,
                                    elapsedMs: elapsedMs(),
                                    skippedDeadCount: knownFailedURLs.count,
                                    probedCount: probedCount,
                                    deferredInitialPrimary: url.absoluteString,
                                    backupProbeLease: lease)
                                resumeTarget = (cont, outcome)
                            }
                        } else if !eligibleInFlight.isEmpty {
                            // 0ms return: hand off active in-flight same-track probe(s) to BackupProbeLease.
                            isDeferred = true
                            inFlightSameTrackIndices = eligibleInFlight
                            keepOnlyInFlightIndices = eligibleInFlight
                            if let cont {
                                let outcome = Outcome(
                                    audioFiles: [],
                                    fallbackAudio: fallback,
                                    allConfirmedUnavailable: false,
                                    lastFailedAudioHost: nil,
                                    lastFailedStatusCode: nil,
                                    lastFailureReason: nil,
                                    elapsedMs: elapsedMs(),
                                    skippedDeadCount: knownFailedURLs.count,
                                    probedCount: probedCount,
                                    deferredInitialPrimary: url.absoluteString,
                                    backupProbeLease: lease)
                                resumeTarget = (cont, outcome)
                            }
                        } else {
                            // No same-track alternate in-flight or verified: stay legacy sync.
                            probesCompleted = true
                            shouldDisposeLease = true
                            if let cont {
                                let outcome = Outcome(
                                    audioFiles: [url.absoluteString],
                                    fallbackAudio: fallback,
                                    allConfirmedUnavailable: false,
                                    lastFailedAudioHost: nil,
                                    lastFailedStatusCode: nil,
                                    lastFailureReason: nil,
                                    elapsedMs: elapsedMs(),
                                    skippedDeadCount: knownFailedURLs.count,
                                    probedCount: probedCount)
                                resumeTarget = (cont, outcome)
                            }
                        }
                    } else {
                        // Legacy 1B probe or non-same-track URL: immediate sync return, no lease.
                        probesCompleted = true
                        shouldDisposeLease = true
                        let fallback = remainingCandidatesLocked(excluding: index, maxCount: 2)
                        if let cont {
                            let outcome = Outcome(
                                audioFiles: [url.absoluteString],
                                fallbackAudio: fallback,
                                allConfirmedUnavailable: false,
                                lastFailedAudioHost: nil,
                                lastFailedStatusCode: nil,
                                lastFailureReason: nil,
                                elapsedMs: elapsedMs(),
                                skippedDeadCount: knownFailedURLs.count,
                                probedCount: probedCount)
                            resumeTarget = (cont, outcome)
                        }
                    }
                    return

                case let .transportFailure(host, reason):
                    deadIndices.insert(index)
                    lastFailedHost = host
                    lastFailedStatus = nil
                    lastReason = reason
                    transportFailureToEmit = (host, reason)

                case let .transientUnavailable(host, reason, statusCode):
                    deadIndices.insert(index)
                    transientDeadIndices.insert(index)
                    lastFailedHost = host
                    lastFailedStatus = statusCode
                    lastReason = reason
                    // No onTransportFailure host penalty and no confirmed
                    // exact failure in the resulting receipt.
                case let .httpFailure(host, statusCode):
                    deadIndices.insert(index)
                    if [301,302,303,307,308].contains(statusCode){deniedRedirectIndices.insert(index)}
                    lastFailedHost = host
                    lastFailedStatus = statusCode
                    lastReason = "http=\(statusCode)"

                case .unconfirmed:
                    unconfirmedIndices.insert(index)
                    unconfirmedCount += 1
                }

                if !secondaryHedgeReleased {
                    // Primary failed or returned unconfirmed before the hedge timer fired:
                    // immediately release secondary candidate(s) without waiting out the hedge delay.
                    secondaryHedgeReleased = true
                }
                if nextIndex < runnableURLs.count || hasLaunchableDeferredSameHostLocked()
                    || (!deferredMCDNIndices.isEmpty && activeCleanIndices.isEmpty) || canLaunchCompatibleLocked()
                {
                    shouldLaunchMore = true
                }
                if inFlight == 0 && !shouldLaunchMore {
                    probesCompleted = true
                    winnerResumed = true
                    shouldDisposeLease = true
                    let cont = continuation
                    continuation = nil
                    if let cont {
                        if unconfirmedCount > 0 {
                            resumeTarget = (cont, unresolvedOutcomeLocked(reason: lastReason, callerCancelled: false))
                        } else {
                            let outcome = Outcome(
                                audioFiles: [],
                                fallbackAudio: nil,
                                allConfirmedUnavailable: true,
                                lastFailedAudioHost: lastFailedHost ?? knownFailedURLs.first?.host?.lowercased(),
                                lastFailedStatusCode: lastFailedStatus,
                                lastFailureReason: lastReason ?? "allProbesFailed",
                                elapsedMs: elapsedMs(),
                                skippedDeadCount: knownFailedURLs.count,
                                probedCount: probedCount)
                            resumeTarget = (cont, outcome)
                        }
                    }
                }
            }

            if let (host, reason) = transportFailureToEmit {
                onTransportFailure?(host, reason)
            }
            if let keep = keepOnlyInFlightIndices {
                lease.cancelTasks(excludingIndices: keep)
            }
            if shouldFinishAll {
                lease.finishProbes(keepVerifiedBackup: keepVerifiedBackup)
            }
            if shouldDisposeLease {
                lease.dispose()
            }
            if let (cont, outcome) = resumeTarget {
                cont.resume(returning: outcome)
                return
            }
            if shouldLaunchMore {
                lease.cancelHedgeTask()
                launchNext()
            }
        }

        func handleDeadlineExpired() {
            var resumeTarget: (CheckedContinuation<Outcome, Never>, Outcome)?
            var shouldFinishProbes = false
            var shouldDisposeLease = false
            lock.withLock {
                guard !probesCompleted, !lease.isActiveDisposed() else { return }
                deadlineExpired = true
                probesCompleted = true
                if winnerResumed {
                    // Preserve any already-captured verifiedBackupURL; stop remaining probes & release Mac URLSession.
                    shouldFinishProbes = true
                    return
                }
                winnerResumed = true
                winnerFrozen = true
                shouldDisposeLease = true
                let cont = continuation
                continuation = nil
                if let cont {
                    resumeTarget = (cont, unresolvedOutcomeLocked(reason: "precheckBudgetExpired", callerCancelled: false))
                }
            }
            if shouldFinishProbes {
                lease.finishProbes(keepVerifiedBackup: nil)
            }
            if shouldDisposeLease {
                lease.dispose()
            }
            if let (cont, outcome) = resumeTarget {
                cont.resume(returning: outcome)
            }
        }

        func handleCallerCancelled() {
            var resumeTarget: (CheckedContinuation<Outcome, Never>, Outcome)?
            var shouldDisposeLease = false
            lock.withLock {
                // Do not dispose an already-returned active lease owned by the caller!
                guard !winnerResumed, !probesCompleted else { return }
                winnerResumed = true
                winnerFrozen = true
                probesCompleted = true
                shouldDisposeLease = true
                let cont = continuation
                continuation = nil
                if let cont {
                    resumeTarget = (cont, unresolvedOutcomeLocked(reason: "precheckBudgetExpired", callerCancelled: true))
                }
            }
            if shouldDisposeLease {
                lease.dispose()
            }
            if let (cont, outcome) = resumeTarget {
                cont.resume(returning: outcome)
            }
        }
    }

    static func run(
        runnableURLs: [URL],
        knownFailedURLs: [URL],
        budgetSeconds: TimeInterval = budgetSeconds,
        initialRoundBudget: InitialRoundBudget? = nil,
        firstByteEvidence: FirstByteEvidence? = nil,
        sameTrackBackupURLs: Set<URL> = [],
        ownedSession: URLSession? = nil,
        scopeValidator: (@Sendable () -> Bool)? = nil,
        onSessionRelease: (@Sendable () -> Void)? = nil,
        excludeBiliMCDN:Bool=SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN(),
        verifiedWinnerOrigin:HLSVerifiedStartupPrefix.MacWinnerOrigin?=nil,
        compatibleHedge:CompatibleHedge?=nil,
        preferDeferredPrimaryForOpenAudio: Bool = false,
        deduplicateConcurrentHosts: Bool? = nil,
        primaryHedgeDelayNanoseconds: UInt64 = 0,
        probe: @escaping @Sendable (URL) async -> ProbeDisposition,
        onTransportFailure: (@Sendable (String, String) -> Void)? = nil
    ) async -> Outcome {
        let runnableURLs=runnableURLs.filter { SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL($0,excludeBiliMCDN:excludeBiliMCDN) }
        let knownFailedURLs=knownFailedURLs.filter { SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL($0,excludeBiliMCDN:excludeBiliMCDN) }
        let compatibleHedge=compatibleHedge.flatMap{ hedge->CompatibleHedge? in
            guard !runnableURLs.contains(hedge.url),!knownFailedURLs.contains(hedge.url),
                  DASHAudioRecovery.accepts(hedge.url),
                  !SharedDeclaredPlaybackNetworkSelection.isBiliMCDNURL(hedge.url),
                  SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL(hedge.url,excludeBiliMCDN:excludeBiliMCDN)
            else{return nil}
            return hedge
        }
        let start = ContinuousClock.now
        let budgetDuration = Duration.milliseconds(max(50, Int((budgetSeconds * 1_000).rounded())))
        let deadline = initialRoundBudget?.deadline ?? start.advanced(by: budgetDuration)
        let lease = BackupProbeLease(
            ownedSession: ownedSession,
            scopeValidator: scopeValidator,
            onSessionRelease: onSessionRelease)
        if runnableURLs.isEmpty {
            lease.dispose()
            let d = ContinuousClock.now - start
            let ms = Double(d.components.seconds) * 1_000.0 + Double(d.components.attoseconds) / 1e15
            let failedHost = knownFailedURLs.first?.host?.lowercased()
            return Outcome(
                audioFiles: [],
                fallbackAudio: nil,
                allConfirmedUnavailable: !knownFailedURLs.isEmpty,
                lastFailedAudioHost: failedHost,
                lastFailedStatusCode: nil,
                lastFailureReason: knownFailedURLs.isEmpty ? nil : "allKnownFailed",
                elapsedMs: ms,
                skippedDeadCount: knownFailedURLs.count,
                probedCount: 0)
        }
        if Task.isCancelled || deadline <= start {
            lease.dispose()
            let d = ContinuousClock.now - start
            let ms = Double(d.components.seconds) * 1_000.0 + Double(d.components.attoseconds) / 1e15
            return Outcome(
                audioFiles: [],
                fallbackAudio: runnableURLs.prefix(3).map(\.absoluteString),
                allConfirmedUnavailable: false,
                lastFailedAudioHost: nil,
                lastFailedStatusCode: nil,
                lastFailureReason: "precheckBudgetExpired",
                elapsedMs: ms,
                skippedDeadCount: knownFailedURLs.count,
                probedCount: 0)
        }

        let state = RunState(
            runnableURLs: runnableURLs,
            knownFailedURLs: knownFailedURLs,
            start: start,
            deadline: deadline,
            firstByteEvidence: firstByteEvidence,
            sameTrackBackupURLs: sameTrackBackupURLs,
            lease: lease,
            preferDeferredPrimaryForOpenAudio: preferDeferredPrimaryForOpenAudio,
            deduplicateConcurrentHosts: deduplicateConcurrentHosts ?? preferDeferredPrimaryForOpenAudio,
            primaryHedgeDelayNanoseconds: primaryHedgeDelayNanoseconds,
            probe: probe,
            onTransportFailure: onTransportFailure,compatibleHedge:compatibleHedge)

        var outcome: Outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let earlyOutcome: Outcome? = state.lock.withLock {
                    if state.winnerResumed || state.probesCompleted {
                        return state.unresolvedOutcomeLocked(reason: "precheckBudgetExpired", callerCancelled: true)
                    }
                    state.continuation = continuation
                    return nil
                }
                if let earlyOutcome {
                    continuation.resume(returning: earlyOutcome)
                    return
                }
                let deadlineTask = Task.detached(priority: .userInitiated) {
                    try? await Task.sleep(until: deadline, clock: .continuous)
                    guard !Task.isCancelled else { return }
                    state.handleDeadlineExpired()
                }
                lease.registerDeadlineTask(deadlineTask)
                state.launchNext()
                if Task.isCancelled {
                    state.handleCallerCancelled()
                }
            }
        } onCancel: {
            state.handleCallerCancelled()
        }
        if !Task.isCancelled {
            let evidence=state.lock.withLock { (state.deadIndices,state.deniedRedirectIndices,state.unconfirmedIndices,state.transientDeadIndices) }
            outcome.confirmedFailedURLs=Set(evidence.0.subtracting(evidence.3).map{runnableURLs[$0]})
            outcome.confirmedRedirectFailures=Set(evidence.1.map{runnableURLs[$0]})
            outcome.unconfirmedProbeURLs=Set(evidence.2.map{runnableURLs[$0]})
            outcome.transientUnavailableURLs=Set(evidence.3.map{runnableURLs[$0]})
            if !outcome.transientUnavailableURLs.isEmpty { outcome.allConfirmedUnavailable=false }
            let speculative=state.lock.withLock{(state.compatibleStarted,state.compatibleProof)}
            outcome.compatibleHedgeStarted=speculative.0
            // Ready-only. Never wait for the lower probe, even on actual
            // primary exhaustion; never return proof on unconfirmed/ready main.
            if outcome.allConfirmedUnavailable,scopeValidator?() ?? true {
                outcome.compatibleHedgeProof=speculative.1
            }
        }
        if let firstByteEvidence,
           let winnerRaw = outcome.deferredInitialPrimary ?? outcome.audioFiles.first,
           let winnerURL = URL(string: winnerRaw) {
            let observed = firstByteEvidence.observedByteTiming(for: winnerURL, since: start)
            outcome.primaryFirstByteMs = observed.firstByteMs
            outcome.primaryCompletePrefixMs = observed.completeBytesMs
        }
        if let firstByteEvidence,firstByteEvidence.retainsVerifiedPrefix {
            let winner=outcome.deferredInitialPrimary ?? outcome.audioFiles.first
            let captured=firstByteEvidence.takeVerifiedPrefixResult(winner:winner,
                scopeIsCurrent:!Task.isCancelled && scopeValidator?()==true && verifiedWinnerOrigin != nil &&
                    !outcome.allConfirmedUnavailable && outcome.deferredInitialPrimary==winner &&
                    outcome.lastFailureReason != "initializerUnconfirmedLegacySync" &&
                    winner.flatMap(URL.init(string:)).map({!outcome.confirmedFailedURLs.contains($0)})==true)
            outcome.verifiedWinnerDisposition=captured.disposition
            if let payload=captured.payload,let origin=verifiedWinnerOrigin {
                outcome.verifiedWinner = .init(origin:origin,payload:payload)
            }
        }
        return outcome
    }
}

/// Shared 1095 external-audio recovery timing, from original mobile runtime.
nonisolated enum MPVAudioRecoveryTiming {
    static let totalFromLoad: TimeInterval = 6.5
    static let primaryVerification: TimeInterval = 0.65
    static let resumeExperimentalVerification: TimeInterval = 1.8
    static let attachCommandTimeout: TimeInterval = 1.7
    static let backupVerification: TimeInterval = 0.45
    static func minimumPostFileLoadedGrace(hasBackup: Bool) -> TimeInterval { hasBackup ? 2.5 : 0.9 }
}
