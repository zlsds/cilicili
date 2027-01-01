import Foundation

/// iOS-only OS/native adapter. The coordinator decides history; this object
/// owns the same exact read lease, current owner witness and shared Catalog
/// writer, without adopting global (unscoped) LibraryStore progress.
@MainActor final class MobileReferenceHistoryBinding {
    let coordinator: SharedReferenceHistoryCoordinator
    let catalog: DesktopCatalog
    let movie: Movie
    let cid: Int
    let mediaID: UUID
    let diagnosticsOwnerID: UUID?
    private var ownerCurrent: @MainActor () -> Bool
    private let writeOwner: SharedPlaybackHistoryWriteOwner?
    private let local: MacLocalHistory
    private let lane = SharedPlaybackHistoryProgressLane()
    private var recorded = false
    private var pendingPresentedRecord = false
    private var deferredRecordTask: Task<Void, Never>?
    private var submittedInitial = false
    private let explicitResumeAuthorization: (@Sendable () -> Bool)?
    private(set) var nativeInitialAuthorization: (@Sendable () -> Bool)?

    init(coordinator: SharedReferenceHistoryCoordinator, catalog: DesktopCatalog,
         movie: Movie, cid: Int, mediaID: UUID, diagnosticsOwnerID: UUID?,
         explicitResumeAuthorization: (@Sendable () -> Bool)? = nil, defaults: UserDefaults = .standard,
         ownerCurrent: @escaping @MainActor () -> Bool) {
        self.coordinator = coordinator
        self.catalog = catalog
        self.movie = movie
        self.cid = cid
        self.mediaID = mediaID
        self.diagnosticsOwnerID = diagnosticsOwnerID
        self.ownerCurrent = ownerCurrent
        self.explicitResumeAuthorization = explicitResumeAuthorization
        writeOwner = catalog.historyWriteOwner()
        local = MacLocalHistory(catalog: catalog, defaults: defaults)
    }

    var isCurrent: Bool { ownerCurrent() }
    func rebindOwner(_ current: @escaping @MainActor () -> Bool) { ownerCurrent = current }

    func validateInitial(_ proposed: Double) -> Double {
        guard !submittedInitial else { return proposed }
        submittedInitial = true
        guard isCurrent else {
            coordinator.invalidate()
            nativeInitialAuthorization = { false }
            return 0
        }
        switch coordinator.takeInitialAdmission(catalog: catalog) {
        case .denied: return 0
        case .authorized(let authorization):
            nativeInitialAuthorization = authorization
            return proposed
        case .none:
            nativeInitialAuthorization = explicitResumeAuthorization
            return explicitResumeAuthorization?() == false ? 0 : proposed
        }
    }

    func takeNativeInitialAuthorization() -> (@Sendable () -> Bool)? {
        defer { nativeInitialAuthorization = nil }
        return nativeInitialAuthorization
    }

    func retirePendingResume() -> Bool { coordinator.invalidate() }

    func takeLate(ready: Bool, editingSeek: Bool, paused: Bool,
                  position: Double, duration: Double) -> SharedReferenceHistoryCoordinator.LateSeek? {
        guard isCurrent else { coordinator.invalidate(); return nil }
        let seek = coordinator.takeLate(catalog: catalog, mediaID: mediaID, currentCID: cid,
                                       ready: ready, editingSeek: editingSeek, manualSwitchPending: false,
                                       playbackPaused: paused, position: position, duration: duration)
        if seek == nil, coordinator.hasPending, position >= Double(catalog.historySyncThreshold) {
            coordinator.invalidate()
        }
        return seek
    }

    /// Same scoped local storage and one cloud progress lane as Mac. Called
    /// only for an actual presented stable player. Scope/owner revocation
    /// must never fall through to the old iOS publishing path.
    @discardableResult private func performLocalRecordIfNeeded() -> Bool {
        deferredRecordTask?.cancel()
        deferredRecordTask = nil
        pendingPresentedRecord = false
        guard !recorded else { return true }
        guard isCurrent, let owner = writeOwner,
              catalog.historyWriteOwner() == owner else { return false }
        recorded = local.record(movie: movie, cid: cid, playbackID: mediaID, scope: owner.scope)
        return recorded
    }

    func recordPresented() {
        guard !recorded, !pendingPresentedRecord, isCurrent, let owner = writeOwner,
              catalog.historyWriteOwner() == owner else { return }
        pendingPresentedRecord = true
        deferredRecordTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard let self, !Task.isCancelled else { return }
            _ = self.performLocalRecordIfNeeded()
        }
    }

    func saveProgress(_ time: Double, duration: Double?,closing:Bool=false) {
        if !recorded, pendingPresentedRecord {
            _ = performLocalRecordIfNeeded()
        }
        guard recorded, isCurrent, let owner = writeOwner,
              catalog.historyWriteOwner() == owner,
              !coordinator.hasLate,
              BiliSharedHistoryPolicy.isEligible(progress: time,
                threshold: catalog.historySyncThreshold, incognito: false) else { return }
        var savedLocal=false
        if let duration, duration.isFinite, duration > 0 {
            savedLocal = local.saveProgress(bvid: movie.bvid, cid: cid, playbackID: mediaID,
                                   elapsed: time, duration: duration, scope: owner.scope,
                                   persistence: closing ? .offMainImmediate : .debounced)
        }
        if closing && !savedLocal {
            local.flushPendingWrites()
            return
        }
        let report = SharedPlaybackHistoryReport(aid: movie.aid, cid: cid, progress: time,
            duration: duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }, bvid: movie.bvid,
            pgcSeasonID: movie.pgcSeasonID, pgcEpisodeID: movie.pgcEpisodeID)
        let catalog = self.catalog
        let current:@MainActor @Sendable ()->Bool
        if closing {
            let lease=catalog.referenceHistoryFinalization,closingID=mediaID
            lease.begin(closingID,lane:lane)
            current={ [weak lease] in
                catalog.historyWriteOwner()==owner && lease?.owns(closingID)==true
            }
        }else{
            current={ [weak self] in
                self?.isCurrent == true && catalog.historyWriteOwner() == owner
            }
        }
        lane.submit(report, owner: owner, threshold: catalog.historySyncThreshold, force: true) { report, owner in
            try? await catalog.reportVideoHistory(report, owner: owner, playbackIsCurrent: current)
        }
    }
}
