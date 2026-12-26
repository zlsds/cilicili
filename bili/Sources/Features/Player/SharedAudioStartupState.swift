import Foundation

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
    private var deferredPrimary: String?
    private(set) var initialPending = false
    private(set) var initialAbortRequested = false
    private var initialCommand: UInt64?
    private var outerBudget: TimeInterval = 6.7
    private(set) var lastFailure: String?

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
    }

    mutating func reset() {
        let id = nextCommandID
        self = Self()
        nextCommandID = id
    }
    mutating func begin(mediaURL: String?, primary: String?, deferred: String?,
                        fallback: [String], outerBudget: TimeInterval, isPrimary: Bool) {
        reset()
        self.mediaURL = mediaURL
        expectedURL = deferred ?? primary
        deferredPrimary = deferred
        remaining = fallback.filter { deferred == nil || $0 != expectedURL }
        initialPending = deferred != nil
        self.outerBudget = outerBudget
        self.isPrimary = isPrimary
    }
    mutating func nextCommand() -> UInt64 {
        nextCommandID &+= 1
        return nextCommandID
    }
    func owns(_ id: UInt64) -> Bool { pendingCommand == id }
    func awaitingInitial(_ id: UInt64) -> Bool { initialPending && initialCommand == id && owns(id) }
    var nextCheck: DispatchTime? {
        guard active, let deadline else { return nil }
        return pendingCommand == nil ? min(verificationDeadline ?? deadline, deadline) : deadline
    }
    var canInspect: Bool { active && deadline != nil && pendingCommand == nil }
    /// The deferred primary takes no track snapshot; only initial synchronous
    /// FILE_LOADED establishes the selection-dependent verification grace.
    var needsFileLoadedSelection: Bool { active && !initialPending && deadline == nil }
    /// Only distinguish noTrack from noSampleRate once the exact gate can
    /// actually fail. Do not request an extra native property read while it waits.
    func needsFailureSelection(now: DispatchTime, mediaMatches: Bool, exactReady: Bool) -> Bool {
        guard canInspect, let deadline, now < deadline, mediaMatches, !exactReady,
              lastFailure == nil else { return false }
        return verificationDeadline.map { now >= $0 } ?? true
    }
    mutating func clearAbortIntent() { initialAbortRequested = false }
    mutating func markReady() { mediaURL = nil }
    mutating func promote(_ backup: String?) {
        guard let backup, backup != expectedURL else { return }
        remaining.removeAll { $0 == backup }
        remaining.insert(backup, at: 0)
    }
    /// The shared MPV command adapter consumes the ordered candidates and
    /// returns the updated queue and last issued ID (including failed submits).
    mutating func commitBackup(remaining: [String], nextID: UInt64, attachedURL: String?, command: UInt64?) {
        self.remaining = remaining
        nextCommandID = nextID
        if let attachedURL, let command {
            expectedURL = attachedURL
            pendingCommand = command
            verificationDeadline = nil
            isPrimary = false
        }
    }

    private mutating func arm(now: DispatchTime, deferredFloor: DispatchTime? = nil) -> DispatchTime? {
        guard deadline == nil else { return nil }
        let base = loadStart ?? now
        let target = base + MPVAudioRecoveryTiming.totalFromLoad
        let grace = now + MPVAudioRecoveryTiming.minimumPostFileLoadedGrace(hasBackup: !remaining.isEmpty)
        let value = deferredFloor.map { max(min(max(target, grace), base + outerBudget), $0) } ?? max(target, grace)
        deadline = value
        return value
    }
    mutating func reduce(_ event: Event) -> Effect {
        guard active else { return .ignore }
        switch event {
        case let .fileLoaded(selected, now):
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
            if status >= 0 {
                pendingCommand = id
                initialCommand = id
                isPrimary = true
                deadline = nil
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
            if status < 0 {
                let reason = policy == .preserveRecordedReason ? (lastFailure ?? "err=\(status)")
                    : (lastFailure == "timeout" ? "timeout" : "err=\(status)")
                lastFailure = reason
                verificationDeadline = nil
                return .receipt(failedURL: expectedURL, reason: reason, disposeLease: false, deadline: nil)
            }
            lastFailure = nil
            verificationDeadline = now + MPVAudioRecoveryTiming.backupVerification
            return .receipt(failedURL: nil, reason: nil, disposeLease: false, deadline: nil)

        case let .initialTimeout(id, now, verifiedBackup):
            guard awaitingInitial(id), let verifiedBackup, verifiedBackup != expectedURL else { return .ignore }
            // A positive COMMAND_REPLY can still win the abort race. Do not
            // mark failure until a negative reply arrives on the owned command.
            initialAbortRequested = true
            promote(verifiedBackup)
            let floor = now + MPVAudioRecoveryTiming.attachCommandTimeout + MPVAudioRecoveryTiming.backupVerification
            return .abort(id: id, deadline: arm(now: now, deferredFloor: floor), failedURL: nil)

        case let .backupTimeout(id):
            guard owns(id), !awaitingInitial(id) else { return .ignore }
            lastFailure = "timeout"
            return .abort(id: id, deadline: nil, failedURL: expectedURL)

        case let .check(now, mediaMatches, exactReady, selected):
            guard let deadline else { return .ignore }
            guard now < deadline else { return .exhausted(url: expectedURL, reason: lastFailure ?? "timeout") }
            guard pendingCommand == nil, mediaMatches else { return .wait }
            if let expectedURL, exactReady { return .ready(url: expectedURL, primary: isPrimary) }
            if let verificationDeadline, now < verificationDeadline { return .wait }
            let reason = lastFailure ?? (selected ? "noSampleRate" : "noTrack")
            lastFailure = nil
            return .retry(url: expectedURL, reason: reason)
        }
    }
}
