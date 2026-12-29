import Foundation

/// The actual Mac cloud-history startup state machine, shared by both platform
/// adapters. One instance belongs to exactly one playback coordinator; local
/// storage and the final native command remain platform interfaces.
@MainActor final class SharedReferenceHistoryCoordinator {
    struct LateSeek: Sendable {
        let cid: Int
        let target: Double
        let receipt: StartupLateHistorySeekReceipt
        let authorization: @Sendable () -> Bool
    }

    private struct Admission {
        let request: CloudHistoryReadRequest
        let lease: StartupPlayURLRequestLease
        let historyAID: Int?
        let prefetch: Task<VideoHistoryProgress?, Never>?
        let bvid: String
    }
    private nonisolated struct Initial: Sendable {
        let request: CloudHistoryReadRequest
        let lease: StartupPlayURLRequestLease
    }
    private nonisolated struct Late: Sendable {
        let request: CloudHistoryReadRequest
        let lease: StartupPlayURLRequestLease
        let mediaID: UUID
        let cid: Int
        let time: Double
        let expiresAt: TimeInterval
    }

    private var admission: Admission?
    private var task: Task<Void, Never>?
    private var initial: Initial?
    private var late: Late?
    private var hasPrepared = false

    /// An admitted history source may determine a nonzero initial target after
    /// Catalog resolves; do not pre-start a cold-only transport before that proof.
    var hasAutomaticResumeAdmission:Bool { admission != nil }
    var hasPending: Bool { task != nil }
    var hasInitial: Bool { initial != nil }
    var hasLate: Bool { late != nil }

    /// Returns whether the adapter must undo an unsubmitted automatic target.
    /// Do not cancel a Catalog-owned in-flight broker producer: this object is
    /// only a consumer, and another legitimate consumer may still own it.
    @discardableResult func invalidate() -> Bool {
        admission?.lease.invalidate()
        admission = nil
        hasPrepared = false
        task?.cancel()
        task = nil
        late = nil
        let resetsInitial = initial != nil
        initial = nil
        return resetsInitial
    }

    /// The original Mac prefetch is admitted at confirmed demand, before the
    /// actual detail/PlayURL path. Explicit part/history/evicted/recovery
    /// navigation is not allowed to consult automatic cloud history.
    func begin(movie: Movie, entryIntent: PlaybackLoadEntryIntent,
               selectedCID: Int?, catalog: DesktopCatalog) {
        invalidate()
        guard entryIntent == .newOpen, selectedCID == nil, !movie.isPGC,
              let request = catalog.cloudHistoryReadRequest() else { return }
        let lease = StartupPlayURLRequestLease()
        let historyAID = movie.aid.flatMap { $0 > 0 ? $0 : nil } ?? BiliVideoID.bvToAV(movie.bvid)
        let prefetch: Task<VideoHistoryProgress?, Never>?
        if let historyAID, historyAID > 0 {
            prefetch = catalog.prefetchCloudHistory(aid: historyAID, request: request)
        } else { prefetch = nil }
        admission = .init(request: request, lease: lease, historyAID: historyAID, prefetch: prefetch, bvid: movie.bvid)
    }

    /// Existing explicit resume precedence, before the automatic-history arm.
    /// The adapter snapshots an exact saved local row only after its previous
    /// native close; an explicit recovery/return cannot guess a different part.
    static func explicitResumeTime(entryIntent: PlaybackLoadEntryIntent, readsHistory: Bool,
                                   preferredCID: Int?, actualCID: Int,
                                   accountResume: Double?, savedCID: Int?, savedElapsed: Double?,
                                   recoverySeconds: Double?) -> Double? {
        if entryIntent == .recovery, let recoverySeconds, recoverySeconds.isFinite,
           preferredCID == actualCID { return max(0, recoverySeconds) }
        else if (readsHistory || entryIntent == .evictedReturn), let accountResume,
                accountResume.isFinite, preferredCID == actualCID { return max(0, accountResume) }
        else if let savedCID, savedCID == actualCID { return savedElapsed ?? 0 }
        return nil
    }

    /// Called exactly once after the shared Catalog commits authoritative
    /// details and CID. The ordered local→raw→cached→late selection below is
    /// the real Mac behavior, including no media-path wait for cloud history.
    /// localElapsed returns the original exact MID/BVID/CID local storage row.
    func prepare(movie: Movie, cid: Int, details: DesktopCatalog.Details,
                 plan: MacDeclaredPlaybackPlan, catalog: DesktopCatalog, mediaID: UUID,
                 localElapsed: () -> Double?, ownerCurrent: @escaping @MainActor () -> Bool,
                 nativeSubmitted: @escaping @MainActor () -> Bool,
                 applyInitial: @escaping @MainActor (Double) -> Void) {
        guard !hasPrepared, let admission, admission.bvid == movie.bvid,
              catalog.cloudHistoryReadRequest() == admission.request,
              admission.lease.isActive, ownerCurrent(),
              let aid = details.aid.flatMap({ $0 > 0 ? $0 : nil }) ?? admission.historyAID, aid > 0 else { return }
        hasPrepared = true
        let request = admission.request, lease = admission.lease
        let pages = details.pages?.map(\.cid) ?? [cid]
        let durationHint = details.pages?.first(where: { $0.cid == cid })?.duration.map(Double.init)
            ?? movie.duration.map(Double.init)
        let threshold = catalog.historySyncThreshold

        func apply(_ time: Double) {
            initial = .init(request: request, lease: lease)
            applyInitial(time)
        }
        if let time = SharedCloudHistoryResumePolicy.eligibleTime(localElapsed(), duration: durationHint,
                                                                  minimumProgress: Double(threshold)) {
            apply(time)
            return
        }
        if catalog.snapshot(.playback).accountMID == request.identity.accountMID,
           let raw = plan.manualManifest?.data,
           SharedCloudHistoryResumePolicy.isExactSamePart(lastPlayCID: raw.lastPlayCID, currentCID: cid, pages: pages),
           let time = raw.resumeTime(duration: durationHint, minimumProgress: Double(threshold)) {
            apply(time)
            return
        }
        if let history = catalog.cachedCloudHistory(aid: aid, request: request) {
            if let time = SharedCloudHistoryResumePolicy.sameCIDResume(history, currentCID: cid, pages: pages,
                                                                        duration: durationHint, threshold: threshold) {
                apply(time)
            }
            return
        }
        guard SharedCloudHistoryResumePolicy.grace(PlaybackEnvironment.current.preferredCloudHistoryStartupGrace,
                                                   scheduling: .readyAtPlayURL) == 0 else { return }
        let prefetch = aid == admission.historyAID ? admission.prefetch : nil
        task = Task { [weak self, catalog] in
            let history: VideoHistoryProgress?
            if let prefetch { history = await prefetch.value }
            else { history = await catalog.cloudHistoryProgress(aid: aid, request: request) }
            defer {
                if self?.admission?.lease === lease { self?.task = nil }
            }
            guard let self, let history, !Task.isCancelled, lease.isActive,
                  self.admission?.lease === lease, ownerCurrent(),
                  catalog.cloudHistoryReadRequest() == request,
                  let time = SharedCloudHistoryResumePolicy.sameCIDResume(history, currentCID: cid, pages: pages,
                    duration: durationHint, threshold: catalog.historySyncThreshold) else { return }
            if !nativeSubmitted() {
                self.initial = .init(request: request, lease: lease)
                applyInitial(time)
            } else {
                self.late = .init(request: request, lease: lease, mediaID: mediaID, cid: cid, time: time,
                                  expiresAt: ProcessInfo.processInfo.systemUptime + 2)
            }
        }
    }

    /// The actual native submission boundary consumes the initial lease. An
    /// invalid read identity must reset only the automatic target, not explicit
    /// history/recovery/navigation intent.
    enum InitialAdmission: Sendable {
        case none
        case denied
        case authorized(@Sendable () -> Bool)
    }

    func takeInitialAdmission(catalog: DesktopCatalog) -> InitialAdmission {
        guard let initial else { return .none }
        self.initial = nil
        guard initial.lease.isActive, catalog.cloudHistoryReadRequest() == initial.request,
              let authorization = catalog.cloudHistoryNativeAuthorization(initial.request) else { return .denied }
        return .authorized { initial.lease.isActive && authorization() }
    }

    func validateInitialBeforeNativeSubmit(catalog: DesktopCatalog) -> Bool {
        if case .denied = takeInitialAdmission(catalog: catalog) { return false }
        return true
    }

    /// The native adapter calls this from actual controls/frame observation.
    /// The late decision is consumed once, only same part/owner/read identity.
    /// A returned capability MUST be checked on the actual native queue.
    func takeLate(catalog: DesktopCatalog, mediaID: UUID, currentCID: Int?, ready: Bool,
                  editingSeek: Bool, manualSwitchPending: Bool, playbackPaused: Bool,
                  position: Double, duration: Double) -> LateSeek? {
        guard let resume = late else { return nil }
        guard ProcessInfo.processInfo.systemUptime <= resume.expiresAt, resume.lease.isActive,
              mediaID == resume.mediaID, currentCID == resume.cid,
              catalog.cloudHistoryReadRequest() == resume.request else { late = nil; return nil }
        guard ready, !editingSeek, !manualSwitchPending, !playbackPaused, duration > 0 else { return nil }
        late = nil
        guard SharedCloudHistoryResumePolicy.canApplyLate(targetCID: resume.cid, currentCID: currentCID ?? 0,
                resumeTime: resume.time, currentTime: position, userInteracted: !resume.lease.isActive),
              let authorization = catalog.cloudHistoryNativeAuthorization(resume.request),
              let target = SharedCloudHistoryResumePolicy.eligibleTime(resume.time, duration: duration,
                minimumProgress: Double(catalog.historySyncThreshold)) else { return nil }
        let receipt = StartupLateHistorySeekReceipt(target: target)
        return .init(cid: resume.cid, target: target, receipt: receipt,
                     authorization: { resume.lease.isActive && authorization() })
    }
}

/// One exact closing media lease used by both platform adapters. The lane
/// remains retained until the successor starts (or privacy/owner scope changes),
/// so a final sample need not depend on a deallocated presentation object.
@MainActor final class SharedReferenceHistoryFinalizationLease {
    private(set) var mediaID:UUID?
    private var lane:SharedPlaybackHistoryProgressLane?
    func begin(_ id:UUID,lane:SharedPlaybackHistoryProgressLane) {
        if mediaID==id,self.lane===lane{return}
        retire();mediaID=id;self.lane=lane
        lane.cancel(preservingLast:true)
    }
    func owns(_ id:UUID)->Bool {mediaID==id}
    func retire() {
        mediaID=nil;lane?.cancel(preservingLast:true);lane=nil
    }
}
