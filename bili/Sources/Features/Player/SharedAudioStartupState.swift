import Foundation

/// Observation only: a bounded prefix request is not the later native HTTP open.
nonisolated enum SharedAudioTerminalEvidence {
    enum ProbeKind: String, Sendable {
        case prefixVerified, temporaryHTTP, temporaryConnection, urlSessionTimeout
        case cancelled, policyDenied, httpRejected, otherError, unverified
    }
    static func probeKind(status:Int?,error:Error?,exactPrefix:Bool,
                          confirmedRedirectDenied:Bool=false,callerCancelled:Bool=false)->ProbeKind {
        if confirmedRedirectDenied {return .policyDenied}
        if callerCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {return .cancelled}
        if let error {
            guard let urlError=error as? URLError else{return .otherError}
            if urlError.code == .timedOut {return .urlSessionTimeout}
            if PlaybackTransientRouteEvidence.isTemporaryConnectionError(urlError.code){return .temporaryConnection}
            return .otherError
        }
        if let status {
            if PlaybackTransientRouteEvidence.isTemporaryHTTPStatus(status){return .temporaryHTTP}
            if (400...599).contains(status){return .httpRejected}
            if status==206,exactPrefix{return .prefixVerified}
        }
        return .unverified
    }
    /// Fresh opaque token per actual precheck run, not per video/generation/round.
    /// Retained only in the exact attempt's in-memory receipt.
    struct ProbePlan:Sendable,Equatable {
        enum Owner:Sendable,Equatable {case mobile(Int),desktop(UUID)}
        let id=UUID()
        let owner:Owner
        let admitted:Set<URL>
        let networkEpoch:UInt64
        func matches(owner:Owner,admitted:Set<URL>,networkEpoch:UInt64)->Bool {
            self.owner==owner && self.admitted==admitted && self.networkEpoch==networkEpoch
        }
        func fields(for url:URL)->[String:String] {
            guard let index=SharedAudioTerminalEvidence.candidateOrdinal(url,admitted:admitted) else{return [:]}
            return ["probePlanID":id.uuidString,"candidateOrdinal":String(index),"candidateCount":String(admitted.count),
                "networkEpoch":String(networkEpoch),"seekEpoch":"0"]
        }
    }
    /// Anonymous ordinal only within one exact admitted candidate set.
    /// Never compare it across owners, generations or different audio rounds.
    static func candidateOrdinal(_ url:URL?,admitted:Set<URL>)->Int? {
        guard let url,admitted.contains(url) else{return nil}
        return admitted.map(\.absoluteString).sorted().firstIndex(of:url.absoluteString)
    }
    static func nativeFields(raw:String?,admitted:Set<URL>,receiptCurrent:Bool,
        pendingCommand:Bool,abortRequested:Bool,reason:String,selected:Bool?,
        observedMatches:Bool?,sampleRateValid:Bool?,seekEpoch:UInt64,networkEpoch:UInt64?,
        probePlan:ProbePlan?,owner:ProbePlan.Owner)->[String:String] {
        guard receiptCurrent,seekEpoch==0,let networkEpoch,let probePlan,
              probePlan.matches(owner:owner,admitted:admitted,networkEpoch:networkEpoch),
              let ordinal=candidateOrdinal(raw.flatMap(URL.init(string:)),admitted:admitted) else{
            return ["audioTerminalCorrelation":"unavailable","nativeTransportEvidence":"unobserved"]
        }
        let known:Set<String>=["timeout","audioTimeout","noSampleRate","noTrack","headerErr","endBeforeAudioReady","localAudioInconclusive","filenameMismatch"]
        return ["audioTerminalCorrelation":"sameProbePlanCandidate","probePlanID":probePlan.id.uuidString,
                "candidateOrdinal":String(ordinal),
                "candidateCount":String(admitted.count),"seekEpoch":String(seekEpoch),"networkEpoch":String(networkEpoch),
                "terminalReason":known.contains(reason) ? reason:"other",
                "pendingCommand":String(pendingCommand),"abortRequested":String(abortRequested),
                "nativeSelected":selected.map(String.init) ?? "unknown",
                "nativeFilenameExact":observedMatches.map(String.init) ?? "unknown",
                "nativeSampleRateValid":sampleRateValid.map(String.init) ?? "unknown",
                "nativeTransportEvidence":"unobserved"]
    }
}

/// Immutable command/load epoch. A later seek request must never relabel an
/// old native failure just because its event has not yet drained.
nonisolated struct SharedAudioReceiptEpochFence: Equatable, Sendable {
    let generation:Int
    let seekEpoch:UInt64
    func matches(generation:Int,seekEpoch:UInt64)->Bool {
        self.generation==generation && self.seekEpoch==seekEpoch
    }
}

/// Queue-owned coalesced seek captured while an unaccepted local audio attach
/// is still in flight. Carries generation/seekEpoch/mode so stale requests can
/// never cross generations or clobber a newer seek.
nonisolated struct SharedPendingLocalAudioSeek: Equatable, Sendable {
    let generation: Int
    let seekEpoch: UInt64
    let target: TimeInterval
    let keyframesOnly: Bool
}

/// Per-attempt, in-memory audio evidence. URL values are exact signed addresses;
/// never serialize/log this receipt. The caller owns account, network, media,
/// generation and seek fences; an invalidated receipt cannot authorize recovery.
nonisolated struct SharedAudioAttemptReceipt: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let admittedURLs: Set<URL>
    let scopedExcludedURLs: Set<URL>
    private(set) var confirmedProbeFailures: Set<URL>
    let confirmedRedirectFailures: Set<URL>
    let unconfirmedProbeURLs: Set<URL>
    private(set) var nativeSubmittedURLs: Set<URL> = []
    private(set) var nativeTerminalFailures: Set<URL> = []
    private(set) var nativeRetiredFailures: Set<URL> = []
    private(set) var decodedURL: URL?
    private(set) var isValid = true
    let diagnosticProbePlan:SharedAudioTerminalEvidence.ProbePlan?

    init(admitted: [URL], scopedExcluded: [URL] = [], confirmed: Set<URL> = [],
         redirects:Set<URL> = [], unconfirmed:Set<URL> = [],
         diagnosticProbePlan:SharedAudioTerminalEvidence.ProbePlan?=nil) {
        admittedURLs = Set(admitted)
        self.diagnosticProbePlan=diagnosticProbePlan?.admitted==Set(admitted) ? diagnosticProbePlan:nil
        scopedExcludedURLs = Set(scopedExcluded).subtracting(admittedURLs)
        confirmedProbeFailures = confirmed.intersection(admittedURLs.union(scopedExcludedURLs))
        confirmedRedirectFailures=redirects.intersection(confirmedProbeFailures).intersection(admittedURLs)
        unconfirmedProbeURLs=unconfirmed.intersection(admittedURLs).subtracting(confirmedProbeFailures)
    }
    static func ==(lhs:Self,rhs:Self)->Bool {
        lhs.admittedURLs==rhs.admittedURLs && lhs.scopedExcludedURLs==rhs.scopedExcludedURLs
            && lhs.confirmedProbeFailures==rhs.confirmedProbeFailures && lhs.confirmedRedirectFailures==rhs.confirmedRedirectFailures
            && lhs.unconfirmedProbeURLs==rhs.unconfirmedProbeURLs && lhs.nativeSubmittedURLs==rhs.nativeSubmittedURLs
            && lhs.nativeTerminalFailures==rhs.nativeTerminalFailures && lhs.nativeRetiredFailures==rhs.nativeRetiredFailures
            && lhs.decodedURL==rhs.decodedURL && lhs.isValid==rhs.isValid
    }
    var description:String { "AudioAttemptReceipt(admitted=\(admittedURLs.count),failed=\(exactFailedURLs.count),valid=\(isValid))" }
    var debugDescription:String { description }
    var exactFailedURLs: Set<URL> { confirmedProbeFailures.union(nativeTerminalFailures) }
    var hasExhaustedEligible: Bool {
        guard isValid,decodedURL==nil else{return false}
        // No actual candidate was admitted: host-level scoped exclusions
        // alone are not proof of object exhaustion. A previous exact chain
        // may still authorize recovery if every scoped URL really failed.
        if admittedURLs.isEmpty {
            return !scopedExcludedURLs.isEmpty && scopedExcludedURLs.isSubset(of:exactFailedURLs)
        }
        return admittedURLs.isSubset(of:exactFailedURLs)
    }
    func matchesDeclaredStream(_ stream: DASHStream?) -> Bool {
        guard let stream else { return false }
        let admitted = SameOriginEstgMirrorAcceleration.admittedURLSet(
            for: stream,
            excludeBiliMCDN: SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN(),
            enabled: SharedDeclaredPlaybackNetworkSelection.allowsSameOriginEstgMirrorAcceleration())
        let considered=admittedURLs.union(scopedExcludedURLs)
        return !considered.isEmpty && considered.isSubset(of:admitted)
    }
    /// Caller still must own the current media/account/scope and recovery budget.
    /// A matching signed spec without actual exhaustion is not a compatibility receipt.
    func authorizesCompatibleAudio(for stream:DASHStream?) -> Bool {
        hasExhaustedEligible && matchesDeclaredStream(stream)
    }

    /// A second compatible spec is reserved for the observed zero-media-byte
    /// redirect trap: every admitted URL was rejected before native submission.
    func authorizesSecondCompatibleAudio(for stream:DASHStream?) -> Bool {
        authorizesCompatibleAudio(for:stream) && !admittedURLs.isEmpty &&
            admittedURLs.isSubset(of:confirmedRedirectFailures) && nativeSubmittedURLs.isEmpty
    }

    mutating func submitted(_ raw: String?) {
        guard isValid, let raw, let url=URL(string:raw), admittedURLs.contains(url) else{return}
        nativeSubmittedURLs.insert(url)
    }
    mutating func terminal(_ raw: String?) {
        guard isValid, let raw, let url=URL(string:raw), nativeSubmittedURLs.contains(url), decodedURL != url else{return}
        nativeTerminalFailures.insert(url)
    }
    /// Call only after native teardown completed for this exact owned pending
    /// command, with the loaded media identity verified before destroying it.
    mutating func retired(_ raw:String?) {
        terminal(raw)
        if let raw,let url=URL(string:raw),nativeTerminalFailures.contains(url) {nativeRetiredFailures.insert(url)}
    }
    mutating func ready(_ raw: String?) {
        guard isValid, let raw, let url=URL(string:raw), nativeSubmittedURLs.contains(url) else{return}
        decodedURL=url;nativeTerminalFailures.remove(url);nativeRetiredFailures.remove(url);confirmedProbeFailures.remove(url)
    }
    mutating func invalidate() { isValid=false }
}

/// Queue-owned pure external DASH audio startup policy. Platform adapters supply
/// monotonic clocks and an exact native readiness snapshot, then execute the
/// returned effects on their existing runtime queue. It never performs I/O.
nonisolated struct SharedAudioStartupState {
    private(set) var mediaURL: String?
    private(set) var expectedURL: String?
    var active: Bool { mediaURL != nil }
    private(set) var remaining: [String] = []
    var loadStart: DispatchTime?
    private(set) var deadline: DispatchTime?
    private(set) var verificationDeadline: DispatchTime?
    private(set) var pendingCommand: UInt64?
    private(set) var nextCommandID: UInt64 = 1024
    private(set) var isPrimary = false
    private(set) var isResume = false
    private var deferredPrimary: String?
    private(set) var initialPending = false
    private(set) var awaitingPrecheck = false
    private(set) var fileLoadedWhileAwaitingPrecheck = false
    private(set) var initialAbortRequested = false
    private var initialCommand: UInt64?
    private var backupAbortRequested = false
    private var backupSupersessionRequested=false
    private(set) var attemptReceipt: SharedAudioAttemptReceipt?
    private var outerBudget: TimeInterval = 6.7
    private(set) var lastFailure: String?
    // Queue-owned experimental local audio relay binding (active on iOS and Mac).
    // Logical expectedURL and receipt stay upstream; local token commands never enter the raw reducer.
    private var experimentalRelay:MPVAudioRelayBindingExperiment?
    /// Retained until the native handle is actually retired. Success does not
    /// make the ongoing local token disappear from playback ownership.
    struct AcceptedExperimentalRelay:Sendable,Equatable {
        let owner:MPVAudioRelayBindingExperiment.Owner
        let token:URL
        let upstreamRaw:String
        let commandID:UInt64
    }
    private(set) var acceptedExperimentalRelay:AcceptedExperimentalRelay?
    private var experimentalRelaySpent=false
    private var experimentalDirectRetryCommand:UInt64?
    private var experimentalHardDeadline:DispatchTime?

    enum BackupErrorPolicy {
        case preserveRecordedReason // Native Mac baseline.
        case preserveTimeoutOnly    // Native iOS baseline.
    }
    enum Event {
        case fileLoaded(selected: Bool, now: DispatchTime)
        case deferredSubmit(id: UInt64, status: Int32, now: DispatchTime, verifiedBackup: String?)
        case commandReply(id: UInt64, status: Int32, now: DispatchTime, verifiedBackup: String?, policy: BackupErrorPolicy)
        case initialTimeout(id: UInt64, now: DispatchTime, verifiedBackup: String?)
        case backupTimeout(id: UInt64)
        case supersedeBackup(id:UInt64,now:DispatchTime,oldURL:String)
        case check(now: DispatchTime, mediaMatches: Bool, exactReady: Bool, selected: Bool)
    }
    enum Effect: Equatable {
        case ignore
        case wait
        case attachDeferred(String)
        case armDeadline(DispatchTime?)
        case receipt(failedURL: String?, reason: String?, disposeLease: Bool, deadline: DispatchTime?)
        case abort(id: UInt64, deadline: DispatchTime?, failedURL: String?)
        case ready(url: String, primary: Bool)
        case retry(url: String?, reason: String)
        case exhausted(url: String?, reason: String)
        case superseded
    }

    enum PrecheckDeliveryEffect: Equatable {
        case ignore
        case storedForFileLoaded
        case attachNow(primary: String, isDeferredPrimary: Bool)
        case attachBackupQueueNow
        case recoverOrExhausted
    }

    mutating func reset() {
        let id = nextCommandID
        self = Self()
        nextCommandID = id
    }
    mutating func beginAwaitingPrecheck(mediaURL: String, outerBudget: TimeInterval, isResume: Bool = false) {
        reset()
        self.mediaURL = mediaURL
        self.outerBudget = outerBudget
        self.isResume = isResume
        self.awaitingPrecheck = true
        self.fileLoadedWhileAwaitingPrecheck = false
        self.initialPending = true
        self.isPrimary = true
    }
    /// Delivers the completed overlapped audio precheck outcome on the serial mpv queue.
    /// - If delivered BEFORE `FILE_LOADED`: stores the primary/deferred candidate so the
    ///   subsequent `FILE_LOADED` runs the exact existing `.attachDeferred` path.
    /// - If delivered AFTER `FILE_LOADED`: immediately authorizes `audio-add` while
    ///   remaining paused until audio verification succeeds.
    mutating func deliverAudioPrecheckOutcome(
        primary: String?,
        deferred: String?,
        fallback: [String],
        receipt: SharedAudioAttemptReceipt?,
        exhausted: Bool,
        now: DispatchTime
    ) -> PrecheckDeliveryEffect {
        guard active, awaitingPrecheck else { return .ignore }
        awaitingPrecheck = false
        attemptReceipt = receipt
        if exhausted {
            mediaURL = nil
            initialPending = false
            fileLoadedWhileAwaitingPrecheck = false
            deferredPrimary = nil
            expectedURL = nil
            remaining = []
            return .recoverOrExhausted
        }
        let chosenPrimary = deferred ?? primary
        expectedURL = chosenPrimary
        var seenRemaining = Set<String>()
        remaining = fallback.filter { $0 != chosenPrimary && seenRemaining.insert($0).inserted }
        if !fileLoadedWhileAwaitingPrecheck {
            if let chosenPrimary {
                deferredPrimary = chosenPrimary
                initialPending = true
                isPrimary = true
            } else {
                deferredPrimary = nil
                initialPending = false
                isPrimary = false
            }
            return .storedForFileLoaded
        }
        fileLoadedWhileAwaitingPrecheck = false
        if let chosenPrimary {
            deferredPrimary = nil
            initialPending = true
            initialCommand = nil
            isPrimary = true
            return .attachNow(primary: chosenPrimary, isDeferredPrimary: deferred != nil)
        }
        if !remaining.isEmpty {
            deferredPrimary = nil
            initialPending = false
            isPrimary = false
            _ = arm(now: now)
            return .attachBackupQueueNow
        }
        mediaURL = nil
        initialPending = false
        return .recoverOrExhausted
    }
    mutating func begin(mediaURL: String?, primary: String?, deferred: String?,
                        fallback: [String], outerBudget: TimeInterval, isPrimary: Bool,
                        receipt: SharedAudioAttemptReceipt? = nil, isResume: Bool = false) {
        reset()
        self.mediaURL = mediaURL
        expectedURL = deferred ?? primary
        deferredPrimary = deferred
        var seenRemaining = Set<String>()
        remaining = fallback.filter { $0 != expectedURL && seenRemaining.insert($0).inserted }
        initialPending = deferred != nil
        self.outerBudget = outerBudget
        self.isPrimary = isPrimary
        self.isResume = isResume
        attemptReceipt = receipt
    }
    mutating func nextCommand() -> UInt64 {
        nextCommandID &+= 1
        return nextCommandID
    }
    func owns(_ id: UInt64) -> Bool { pendingCommand == id }
    var experimentalRelayCommandID:UInt64? {experimentalRelay?.commandID}
    var experimentalOriginalDeadline:DispatchTime? {experimentalHardDeadline}
    var hasInFlightExperimentalRelay:Bool {experimentalRelay != nil && acceptedExperimentalRelay == nil}
    struct ExperimentalRawFallbackPlan:Equatable,Sendable {
        let primaryRawURL:String
        let fallbackRawURLs:[String]
        let deadline:DispatchTime
        let remainingBudgetSeconds:TimeInterval
    }
    /// Computes a raw-audio fallback plan constrained to the original absolute
    /// startup ceiling when an unaccepted local-relay attempt must retire cleanly.
    func experimentalRawFallbackPlan(now:DispatchTime = .now())->ExperimentalRawFallbackPlan? {
        guard acceptedExperimentalRelay == nil,
              let deadline = experimentalHardDeadline,
              now < deadline,
              let raw = expectedURL,
              let rawURL = URL(string: raw),
              SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL(rawURL)
        else { return nil }
        let remainingNanos = deadline.uptimeNanoseconds - now.uptimeNanoseconds
        let remainingSeconds = Double(remainingNanos) / 1_000_000_000
        guard remainingSeconds > 0 else { return nil }
        let backups = remaining.filter { candidate in
            candidate != raw
                && URL(string: candidate).map { SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL($0) } == true
        }
        return ExperimentalRawFallbackPlan(
            primaryRawURL: raw,
            fallbackRawURLs: backups,
            deadline: deadline,
            remainingBudgetSeconds: remainingSeconds)
    }
    /// Transitions a clean replacement handle into deferred raw-only audio
    /// constrained to the original hard deadline without allowing another local trial.
    ///
    /// Per the whole-handle retirement invariant, callers MUST physically destroy
    /// the prior native handle (`retiredPriorHandle: true`) before invoking this
    /// transition; passing `retiredPriorHandle: false` fails closed without
    /// mutating state or arming a same-handle raw attach.
    @discardableResult
    mutating func beginConstrainedExperimentalRawFallback(
        mediaURL: String,
        plan: ExperimentalRawFallbackPlan,
        retiredPriorHandle: Bool,
        now: DispatchTime
    ) -> Bool {
        guard retiredPriorHandle else { return false }
        begin(
            mediaURL: mediaURL,
            primary: nil,
            deferred: plan.primaryRawURL,
            fallback: plan.fallbackRawURLs,
            outerBudget: plan.remainingBudgetSeconds,
            isPrimary: true,
            receipt: nil)
        constrainExperimentalRawRebuild(to: plan.deadline)
        loadStart = now
        return true
    }
    /// True after a positive owned local-relay ACK clears `pendingCommand` so
    /// the native queue inspects decoded readiness on the same drain turn
    /// instead of waiting for a later event or verification timer.
    func shouldInspectExperimentalRelayAfterReply(id:UInt64,effect:RelayEffect)->Bool {
        effect == .wait && experimentalRelay?.commandID == id && experimentalRelay?.phase == .positiveACK && canInspect
    }
    /// Only after the exact old local handle has been destroyed. A fresh raw
    /// handle inherits the original absolute startup ceiling and cannot trial
    /// another token on this logical tap.
    mutating func constrainExperimentalRawRebuild(to deadline:DispatchTime) {
        experimentalHardDeadline=deadline
        experimentalRelaySpent=true
    }
    /// Diagnostic only; query before reducing the receipt and clearing ownership.
    func abortWasRequested(for id: UInt64) -> Bool? {
        guard owns(id) else{return nil}
        return initialCommand == id ? initialAbortRequested : backupAbortRequested
    }
    func awaitingInitial(_ id: UInt64) -> Bool { initialPending && initialCommand == id && owns(id) }
    var nextCheck: DispatchTime? {
        guard active, let deadline else { return nil }
        return pendingCommand == nil ? min(verificationDeadline ?? deadline, deadline) : deadline
    }
    var canInspect: Bool { active && !awaitingPrecheck && deadline != nil && pendingCommand == nil }
    /// The deferred primary takes no track snapshot; only initial synchronous
    /// FILE_LOADED establishes the selection-dependent verification grace.
    var needsFileLoadedSelection: Bool { active && !initialPending && deadline == nil }
    /// Produce one ordinary readiness event from a queue-owned value snapshot.
    /// Preserve the native getter order and short-circuiting; the caller reduces
    /// against its live state after these synchronous reads have completed.
    func inspectOrdinaryAudio(now: DispatchTime, pathMatches: (String?) -> Bool,
        exactReady: (String) -> Bool, audioSelected: () -> Bool) -> Event? {
        guard let deadline, active else { return nil }
        let mediaMatches = now < deadline && canInspect && pathMatches(mediaURL)
        let ready = mediaMatches && (expectedURL.map(exactReady) ?? false)
        let selected = needsFailureSelection(now: now, mediaMatches: mediaMatches, exactReady: ready) && audioSelected()
        return .check(now: now, mediaMatches: mediaMatches, exactReady: ready, selected: selected)
    }

    /// Only distinguish noTrack from noSampleRate once the exact gate can
    /// actually fail. Do not request an extra native property read while it waits.
    func needsFailureSelection(now: DispatchTime, mediaMatches: Bool, exactReady: Bool) -> Bool {
        guard canInspect, let deadline, now < deadline, mediaMatches, !exactReady,
              lastFailure == nil else { return false }
        return verificationDeadline.map { now >= $0 } ?? true
    }
    @discardableResult mutating func clearAbortIntent()->RelayEffect? {
        let retirement:RelayEffect?
        if experimentalRelay != nil || experimentalDirectRetryCommand != nil || acceptedExperimentalRelay != nil {
            retirement=invalidateExperimentalRelayOwner()
        }else{retirement=nil}
        initialAbortRequested=false;backupAbortRequested=false;backupSupersessionRequested=false
        // A seek with an outstanding attach can invalidate that command's context.
        // Normal startup resume before audio-add need not discard valid signed probes.
        if pendingCommand != nil { attemptReceipt?.invalidate() }
        return retirement
    }
    mutating func markInitialLoadSubmitted() {
        guard !initialPending else{return};attemptReceipt?.submitted(expectedURL)
    }
    mutating func markReady() {
        guard experimentalRelay==nil,experimentalDirectRetryCommand==nil,acceptedExperimentalRelay==nil else{return}
        attemptReceipt?.ready(expectedURL); mediaURL = nil
    }
    mutating func promote(_ backup: String?) {
        guard let backup, backup != expectedURL else { return }
        remaining.removeAll { $0 == backup }
        remaining.insert(backup, at: 0)
    }
    /// A retry without an expected URL is the first attach, not a failure.
    /// Keep the precheck's verified primary first even if its backup is now ready.
    mutating func promoteVerifiedBackupAfterFailure(_ backup: String?, failedURL: String?) {
        guard active, pendingCommand == nil, let failedURL, failedURL == expectedURL else { return }
        promote(backup)
    }
    /// First attach still needs its verified alternate if the primary later fails.
    /// Once an actual fallback is submitted, dispose the attempt's probe lease.
    static func keepsBackupProbeAfterAttach(failedURL: String?, firstCandidate: String?, attachedURL: String) -> Bool {
        failedURL == nil && firstCandidate == attachedURL
    }
    /// The shared MPV command adapter consumes the ordered candidates and
    /// returns the updated queue and last issued ID (including failed submits).
    mutating func commitBackup(remaining: [String], nextID: UInt64, attachedURL: String?, command: UInt64?) {
        guard experimentalRelay==nil,experimentalDirectRetryCommand==nil,acceptedExperimentalRelay==nil else{return}
        self.remaining = remaining
        nextCommandID = nextID
        if let attachedURL, let command {
            expectedURL = attachedURL
            pendingCommand = command
            backupAbortRequested = false
            backupSupersessionRequested=false
            attemptReceipt?.submitted(attachedURL)
            verificationDeadline = nil
            isPrimary = false
        }
    }

    private mutating func arm(now: DispatchTime, deferredFloor: DispatchTime? = nil) -> DispatchTime? {
        guard deadline == nil else { return nil }
        let base = loadStart ?? now
        let target = base + MPVAudioRecoveryTiming.totalFromLoad
        let grace = now + MPVAudioRecoveryTiming.minimumPostFileLoadedGrace(hasBackup: !remaining.isEmpty)
        let capped = min(max(target, grace), base + outerBudget)
        let value = deferredFloor.map { max(capped, $0) } ?? capped
        let bounded=experimentalHardDeadline.map{min(value,$0)} ?? value
        deadline = bounded
        return bounded
    }

    /// Experimental adapter actions, deliberately distinct from raw failure
    /// effects. No local refusal is convertible into a remote failure receipt.
    enum RelayEffect:Equatable {
        case ignore,wait
        case submitLocal(token:URL,id:UInt64)
        case awaitExactNegativeRetirement(id:UInt64)
        case abort(id:UInt64)
        case submitOriginalDirect(raw:String,id:UInt64)
        case ready(raw:String)
        case rebuildInconclusive
    }
    enum RelayEvent {
        case submit(status:Int32)
        case commandReply(status:Int32)
        case timeout
        /// nil means no complete successful native track-list observation.
        /// Empty is affirmative absence only when the entire list was read.
        /// Any remaining external audio (even a differently spelled token)
        /// requires full handle retirement in this first-deferred-only trial.
        case negativeRetirement(completeExternalAudioFilenames:[String]?)
        case readiness(observedFilename:String?,selected:Bool,sampleRate:Double?)
    }

    /// FILE_LOADED must already have emitted attachDeferred for this raw URL.
    /// Explicit feature gate defaults false; only a future DEBUG native adapter
    /// may choose this action. Never replace synchronous audio-files or backups.
    mutating func beginExperimentalRelay(owner:MPVAudioRelayBindingExperiment.Owner,
        current:MPVAudioRelayBindingExperiment.Owner,token:URL,now:DispatchTime,enabled:Bool=false,
        authorizesAudioToken:(URL,MPVAudioRelayBindingExperiment.Owner)->Bool)->RelayEffect {
        guard enabled,active,!experimentalRelaySpent,experimentalRelay==nil,acceptedExperimentalRelay==nil,
              initialPending,initialCommand==nil,pendingCommand==nil,deferredPrimary==nil,
              let raw=expectedURL,let receipt=attemptReceipt,let loadStart,
              now<loadStart+outerBudget else{return .ignore}
        let attemptMatchesSession:Bool = {
            switch owner.attempt {
            case .desktop(let nativeAttempt):
                return owner.relayScope.sessionID==nativeAttempt.uuidString
            case .mobile(let gen):
                return owner.relayScope.sessionID=="\(owner.mediaBVID)-\(gen)"
            }
        }()
        guard attemptMatchesSession,owner.seekEpoch==0 else{return .ignore}
        let id=nextCommand()
        guard let binding=MPVAudioRelayBindingExperiment.admit(owner:owner,current:current,upstreamRaw:raw,
            nativeURL:token,commandID:id,receipt:receipt,authorizesAudioToken:authorizesAudioToken) else{return .ignore}
        experimentalRelaySpent=true
        experimentalRelay=binding
        experimentalHardDeadline=loadStart+outerBudget
        return .submitLocal(token:token,id:id)
    }

    /// Invoke on the same native queue, under its existing attempt/seek owner.
    /// A negative command result alone is not proof the local track is absent;
    /// only an explicit not-enqueued submit or complete post-negative track
    /// inventory permits direct retry on this same handle.
    mutating func reduceExperimentalRelay(_ event:RelayEvent,id:UInt64,now:DispatchTime,
        current:MPVAudioRelayBindingExperiment.Owner,mediaMatches:Bool,
        matchesCurrentToken:(URL,MPVAudioRelayBindingExperiment.Owner)->Bool={_,_ in false})->RelayEffect {
        guard active,var binding=experimentalRelay,let receipt=attemptReceipt,
              binding.matchesOwner(current:current,id:id,receipt:receipt),let hard=experimentalHardDeadline
        else{return .ignore}
        guard binding.phase != .inconclusive, binding.phase != .consumed else{return .ignore}

        // Native owner path mismatch stays inconclusive; no fallback can attach
        // to a different media handle. Actual owner loss is invalidated below.
        guard mediaMatches,now<hard else{return requireExperimentalRebuild()}
        switch event {
        case let .submit(status):
            let submitted=binding.submission(id:id,status:status,current:current,receipt:receipt)
            experimentalRelay=binding
            switch submitted {
            case .ignore:return .ignore
            case .awaitACK:
                pendingCommand=id;initialCommand=id;initialPending=true
                isPrimary=true;deadline=hard;verificationDeadline=nil
                return .wait
            case .notEnqueued:
                return retryOriginalAfterExperimentalRetirement(now:now)
            }
        case let .commandReply(status):
            guard pendingCommand==id,initialCommand==id else{return .ignore}
            let accepted=binding.reply(id:id,status:status,current:current,receipt:receipt)
            experimentalRelay=binding
            guard accepted != .ignoreStale else{return .ignore}
            // Only the exact drained native ACK releases its pending ID.
            pendingCommand=nil;initialCommand=nil;initialAbortRequested=false
            if accepted == .awaitExactNegativeRetirement {
                return .awaitExactNegativeRetirement(id:id)
            }
            initialPending=false
            lastFailure=nil;isPrimary=true
            let verificationWindow = isResume
                ? MPVAudioRecoveryTiming.resumeExperimentalVerification
                : MPVAudioRecoveryTiming.primaryVerification
            verificationDeadline=min(now+verificationWindow,hard)
            return .wait
        case .timeout:
            if binding.phase == .submitted,pendingCommand==id {
                guard !initialAbortRequested else{return .wait}
                initialAbortRequested=true
                return .abort(id:id)
            }
            // Pending inventory, positive ACK without decoder readiness, or
            // other inconclusive local state must retire the whole owned handle.
            return requireExperimentalRebuild()
        case let .negativeRetirement(filenames):
            guard binding.phase == .negativeACK,pendingCommand==nil else{return .ignore}
            guard binding.confirmNegativeRetirement(id:id,current:current,receipt:receipt,
                completeExternalAudioFilenames:filenames) else{return requireExperimentalRebuild()}
            experimentalRelay=binding
            return retryOriginalAfterExperimentalRetirement(now:now)
        case let .readiness(observedFilename,selected,sampleRate):
            guard binding.phase == .positiveACK,pendingCommand==nil else{return .wait}
            if let raw=binding.readyUpstream(id:id,current:current,receipt:receipt,
                observedNativeFilename:observedFilename,selected:selected,sampleRate:sampleRate,
                authorizesAudioToken:matchesCurrentToken) {
                // Positive exact decoded upstream evidence only. Until here
                // no local command was recorded as a native raw submission.
                attemptReceipt?.submitted(raw);attemptReceipt?.ready(raw)
                acceptedExperimentalRelay = .init(owner:binding.owner,token:binding.nativeURL,
                    upstreamRaw:raw,commandID:id)
                experimentalRelay=nil;mediaURL=nil
                return .ready(raw:raw)
            }
            experimentalRelay=binding
            if let verify=verificationDeadline,now>=verify{return requireExperimentalRebuild()}
            return .wait
        }
    }

    private mutating func retryOriginalAfterExperimentalRetirement(now:DispatchTime)->RelayEffect {
        guard let binding=experimentalRelay,binding.phase == .consumed,pendingCommand==nil,
              let raw=expectedURL,raw==binding.upstreamRaw,let hard=experimentalHardDeadline,now<hard,
              let url=URL(string:raw),SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL(url),
              PlayURLMediaExpiration.isReusable(expirationDate:binding.owner.reusableUntil)
        else{return requireExperimentalRebuild()}
        experimentalRelay=nil
        initialPending=true;initialCommand=nil;initialAbortRequested=false
        verificationDeadline=nil;lastFailure=nil;deadline=hard
        // Reserve exactly one new direct command ID; no raw check can run
        // between the retirement and this actual direct command's submit.
        let id=nextCommand()
        experimentalDirectRetryCommand=id
        return .submitOriginalDirect(raw:raw,id:id)
    }

    private mutating func requireExperimentalRebuild()->RelayEffect {
        experimentalRelay?.invalidate()
        // Keep the binding latched. The adapter MUST destroy/retire its one
        // native handle before any raw rebuild; no terminal/health evidence.
        return .rebuildInconclusive
    }
    mutating func invalidateExperimentalRelayOwner()->RelayEffect {
        guard experimentalRelay != nil || experimentalDirectRetryCommand != nil || acceptedExperimentalRelay != nil else{return .ignore}
        attemptReceipt?.invalidate()
        if acceptedExperimentalRelay != nil {
            // The native adapter must retire or explicitly transition its
            // established local route; this owner record remains until reset
            // after whole-handle retirement. Never issue raw in parallel.
            return .rebuildInconclusive
        }
        if experimentalDirectRetryCommand != nil {
            experimentalDirectRetryCommand=nil
            initialPending=false;mediaURL=nil // retire before any raw submit
            return .rebuildInconclusive
        }
        return requireExperimentalRebuild()
    }

    mutating func reduce(_ event: Event) -> Effect {
        guard active,experimentalRelay==nil else { return .ignore }
        if let reserved=experimentalDirectRetryCommand {
            guard case .deferredSubmit(let id,_,_,_)=event,id==reserved else{return .ignore}
        }
        switch event {
        case let .fileLoaded(selected, now):
            if awaitingPrecheck {
                fileLoadedWhileAwaitingPrecheck = true
                let armed = arm(now: now)
                return .armDeadline(armed)
            }
            if let deferredPrimary, initialPending, initialCommand == nil {
                self.deferredPrimary = nil
                return .attachDeferred(deferredPrimary)
            }
            guard needsFileLoadedSelection else { return .ignore }
            let armed = arm(now: now)
            if selected {
                verificationDeadline = now + MPVAudioRecoveryTiming.primaryVerification
                lastFailure = nil
            } else {
                lastFailure = "noTrack"
            }
            return .armDeadline(armed)

        case let .deferredSubmit(id, status, now, verifiedBackup):
            guard initialPending, pendingCommand == nil else { return .ignore }
            experimentalDirectRetryCommand=nil
            if status >= 0 {
                pendingCommand = id
                attemptReceipt?.submitted(expectedURL)
                initialCommand = id
                isPrimary = true
                if let hard = experimentalHardDeadline {
                    deadline = hard
                } else {
                    _ = arm(now: now, deferredFloor: now + MPVAudioRecoveryTiming.attachCommandTimeout)
                }
                return .wait
            }
            let reason = "err=\(status)"
            lastFailure = reason
            initialPending = false
            promote(verifiedBackup)
            let floor = remaining.isEmpty ? now : now + MPVAudioRecoveryTiming.attachCommandTimeout + MPVAudioRecoveryTiming.backupVerification
            return .receipt(failedURL: expectedURL, reason: reason, disposeLease: true, deadline: arm(now: now, deferredFloor: floor))

        case let .commandReply(id, status, now, verifiedBackup, policy):
            guard owns(id) else { return .ignore }
            let initial = initialCommand == id
            pendingCommand = nil
            initialCommand = nil
            if initial {
                initialPending = false
                let didAbort = initialAbortRequested
                initialAbortRequested = false
                if status < 0 {
                    attemptReceipt?.terminal(expectedURL)
                    let reason = didAbort ? "timeout" : "err=\(status)"
                    lastFailure = reason
                    promote(verifiedBackup)
                    verificationDeadline = nil
                    let floor = didAbort || !remaining.isEmpty
                        ? now + MPVAudioRecoveryTiming.attachCommandTimeout + MPVAudioRecoveryTiming.backupVerification : now
                    return .receipt(failedURL: expectedURL, reason: reason, disposeLease: true, deadline: arm(now: now, deferredFloor: floor))
                }
                lastFailure = nil
                isPrimary = true
                let floor = now + MPVAudioRecoveryTiming.primaryVerification
                verificationDeadline = floor
                return .receipt(failedURL: nil, reason: nil, disposeLease: false, deadline: arm(now: now, deferredFloor: floor))
            }
            let didAbort = backupAbortRequested
            let superseding=backupSupersessionRequested
            backupAbortRequested=false
            backupSupersessionRequested=false
            if superseding && status < 0 {
                // A deliberate abort for a verified NEW same-spec route is not
                // evidence this old URL was bad. Do not poison its failure receipt.
                return .superseded
            }
            if status < 0 {
                attemptReceipt?.terminal(expectedURL)
                let reason = didAbort ? "timeout" : (policy == .preserveRecordedReason ? (lastFailure ?? "err=\(status)")
                    : (lastFailure == "timeout" ? "timeout" : "err=\(status)"))
                lastFailure = reason
                verificationDeadline = nil
                return .receipt(failedURL: expectedURL, reason: reason, disposeLease: false, deadline: nil)
            }
            lastFailure = nil
            verificationDeadline = now + MPVAudioRecoveryTiming.backupVerification
            return .receipt(failedURL: nil, reason: nil, disposeLease: false, deadline: nil)

        case let .initialTimeout(id, now, verifiedBackup):
            guard awaitingInitial(id), !initialAbortRequested else { return .ignore }
            // A positive COMMAND_REPLY can still win the abort race. Do not
            // mark failure until a negative reply arrives on the owned command.
            initialAbortRequested = true
            if let verifiedBackup, verifiedBackup != expectedURL {
                promote(verifiedBackup)
            }
            let floor = now + MPVAudioRecoveryTiming.attachCommandTimeout + MPVAudioRecoveryTiming.backupVerification
            return .abort(id: id, deadline: arm(now: now, deferredFloor: floor), failedURL: nil)

        case let .supersedeBackup(id,now,oldURL):
            // Adapter has verified a fresh same-spec route, the old video/path and
            // the media/scope owner. Only the exact sole pending backup may retire.
            guard owns(id),!awaitingInitial(id),!backupAbortRequested,remaining.isEmpty,
                  expectedURL==oldURL,let deadline,now<deadline,
                  let receipt=attemptReceipt,receipt.isValid,receipt.decodedURL==nil,
                  let url=URL(string:oldURL),receipt.unconfirmedProbeURLs==[url],
                  receipt.nativeSubmittedURLs.contains(url),
                  receipt.confirmedRedirectFailures.count>=2,
                  receipt.admittedURLs.subtracting([url]).isSubset(of:receipt.confirmedRedirectFailures) else{return .ignore}
            backupSupersessionRequested=true;backupAbortRequested=true
            return .abort(id:id,deadline:nil,failedURL:nil)

        case let .backupTimeout(id):
            guard owns(id), !awaitingInitial(id), !backupAbortRequested else { return .ignore }
            backupAbortRequested = true
            // An abort request is not a completed failure. A positive reply
            // may win the race and must still pass the exact readiness gate.
            return .abort(id: id, deadline: nil, failedURL: nil)

        case let .check(now, mediaMatches, exactReady, selected):
            guard let deadline else { return .ignore }
            guard now < deadline else {
                return .exhausted(url: expectedURL, reason: lastFailure ?? (awaitingPrecheck ? "precheckTimeout" : "timeout"))
            }
            guard !awaitingPrecheck, pendingCommand == nil, mediaMatches else { return .wait }
            if let expectedURL, exactReady { attemptReceipt?.ready(expectedURL); return .ready(url: expectedURL, primary: isPrimary) }
            if let verificationDeadline, now < verificationDeadline { return .wait }
            let reason = lastFailure ?? (selected ? "noSampleRate" : "noTrack")
            attemptReceipt?.terminal(expectedURL)
            lastFailure = nil
            return .retry(url: expectedURL, reason: reason)
        }
    }
}

/// Offline contract: translates one already-authorized audio Relay token to its
/// ORIGINAL exact upstream receipt. It cannot create a route, verify bytes,
/// advance the reducer, record failure, or authorize loopback on its own.
nonisolated struct MPVAudioRelayBindingExperiment: Sendable {
    struct Owner: Equatable,Sendable {
        let attempt:MPVDirectVideoOpenReceipt.Attempt
        let seekEpoch:UInt64
        let mediaBVID:String
        let cid:Int
        let sourceScope:PlaybackSourceContextScope
        let relayScope:MPVStableVideoRangeRelayScope
        let selectedAudio:DASHStream
        let reusableUntil:Date
    }
    enum Phase:Equatable,Sendable {case prepared,submitted,positiveACK,negativeACK,consumed,inconclusive}
    enum Submission:Equatable {case ignore,awaitACK,notEnqueued}
    enum Reply:Equatable {case ignoreStale,awaitExactDecodedSelection,awaitExactNegativeRetirement}
    let owner:Owner
    let upstreamRaw:String
    let nativeURL:URL
    let commandID:UInt64
    private(set) var phase:Phase = .prepared

    private init(owner:Owner,upstreamRaw:String,nativeURL:URL,commandID:UInt64) {
        self.owner=owner;self.upstreamRaw=upstreamRaw;self.nativeURL=nativeURL;self.commandID=commandID
    }

    /// The caller must hold the actual proof+tail lease AND ask the existing
    /// listener to authorize this exact audio token; no URL string grants access.
    static func admit(owner:Owner,current:Owner,upstreamRaw:String,nativeURL:URL,
        commandID:UInt64,receipt:SharedAudioAttemptReceipt,
        authorizesAudioToken:(URL,Owner)->Bool)->Self? {
        guard owner==current,!owner.mediaBVID.isEmpty,owner.cid>0,
              !owner.sourceScope.accountScope.isEmpty,
              owner.relayScope.accountScope==owner.sourceScope.accountScope,
              !owner.relayScope.sessionID.isEmpty,!owner.relayScope.representationID.isEmpty,
              PlayURLMediaExpiration.isReusable(expirationDate:owner.reusableUntil),
              commandID>0,receipt.isValid,receipt.decodedURL==nil,receipt.nativeSubmittedURLs.isEmpty,
              let url=URL(string:upstreamRaw),url.absoluteString==upstreamRaw,
              DASHAudioRecovery.accepts(url),SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL(url),
              ([owner.selectedAudio.baseURL]+(owner.selectedAudio.backupURL ?? [])).contains(upstreamRaw),
              owner.relayScope.approvedURLs.contains(where:{$0.absoluteString==upstreamRaw}),
              receipt.admittedURLs.contains(where:{$0.absoluteString==upstreamRaw}),
              !receipt.exactFailedURLs.contains(url),
              nativeURL.scheme=="http",nativeURL.host=="127.0.0.1",
              nativeURL.port.map({(1...65535).contains($0)})==true,
              nativeURL.user==nil,nativeURL.password==nil,nativeURL.query==nil,nativeURL.fragment==nil,
              nativeURL.path.hasPrefix("/mpv-audio/"),authorizesAudioToken(nativeURL,owner)
        else{return nil}
        return Self(owner:owner,upstreamRaw:upstreamRaw,nativeURL:nativeURL,commandID:commandID)
    }

    func matchesOwner(current:Owner,id:UInt64,receipt:SharedAudioAttemptReceipt)->Bool {
        owner==current && commandID==id && receipt.isValid && receipt.decodedURL==nil &&
            receipt.nativeSubmittedURLs.isEmpty &&
            receipt.admittedURLs.contains(where:{$0.absoluteString==upstreamRaw}) &&
            !receipt.exactFailedURLs.contains(where:{$0.absoluteString==upstreamRaw})
    }

    /// The native async-submit return code <0 means NOT enqueued; there can
    /// be no attachment from this command. Otherwise await actual command ACK.
    mutating func submission(id:UInt64,status:Int32,current:Owner,receipt:SharedAudioAttemptReceipt)->Submission {
        guard phase == .prepared,matchesOwner(current:current,id:id,receipt:receipt) else{return .ignore}
        phase=status<0 ? .consumed:.submitted
        return status<0 ? .notEnqueued:.awaitACK
    }

    /// A negative actual ACK is NOT a confirmed absence of the local track.
    mutating func reply(id:UInt64,status:Int32,current:Owner,receipt:SharedAudioAttemptReceipt)->Reply {
        guard phase == .submitted,matchesOwner(current:current,id:id,receipt:receipt) else{return .ignoreStale}
        phase=status>=0 ? .positiveACK:.negativeACK
        return status>=0 ? .awaitExactDecodedSelection:.awaitExactNegativeRetirement
    }

    mutating func confirmNegativeRetirement(id:UInt64,current:Owner,receipt:SharedAudioAttemptReceipt,
        completeExternalAudioFilenames:[String]?)->Bool {
        guard phase == .negativeACK,matchesOwner(current:current,id:id,receipt:receipt),
              let filenames=completeExternalAudioFilenames,filenames.isEmpty else{return false}
        phase = .consumed
        return true
    }

    /// Must additionally have positive owned ACK and exact selected decoder
    /// readiness. The accepted token identity fence is distinct from new submit.
    mutating func readyUpstream(id:UInt64,current:Owner,receipt:SharedAudioAttemptReceipt,
        observedNativeFilename:String?,selected:Bool,sampleRate:Double?,
        authorizesAudioToken:(URL,Owner)->Bool)->String? {
        guard phase == .positiveACK,matchesOwner(current:current,id:id,receipt:receipt),
              observedNativeFilename==nativeURL.absoluteString,selected,
              let sampleRate,sampleRate.isFinite,sampleRate>0,
              authorizesAudioToken(nativeURL,owner) else{return nil}
        phase = .consumed
        return upstreamRaw
    }
    mutating func invalidate(){phase = .inconclusive}
}
