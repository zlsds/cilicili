import Foundation
import OSLog
import os

nonisolated enum HomeFeedMode: String, CaseIterable, Hashable, Identifiable, Sendable {
    case recommend, popular
    var id: String { rawValue }
    var title: String { self == .recommend ? "推荐" : "热门" }
    var systemImage: String { self == .recommend ? "wand.and.stars.inverse" : "chart.line.uptrend.xyaxis" }
    func requiresRefreshAfterSwitch(from previousMode: HomeFeedMode, restoredContent: Bool) -> Bool {
        !(previousMode == .popular && self == .recommend && restoredContent)
    }
}


nonisolated struct HomeFeedSnapshot: Codable, Sendable {
    let savedAt: Date
    let lastSeenMarkerIndex: Int?
    let videos: [HomeFeedCachedVideo]
}

nonisolated struct HomeFeedSnapshotRestore: Sendable {
    let videos: [VideoItem]
    let lastSeenMarkerIndex: Int?
}

nonisolated struct HomeFeedCachedOwner: Codable, Sendable {
    let mid: Int
    let name: String
    let face: String?
    init(owner: VideoOwner) {
        mid = owner.mid
        name = owner.name
        face = owner.face
    }
    var videoOwner: VideoOwner { VideoOwner(mid: mid, name: name, face: face) }
}

nonisolated struct HomeFeedCachedStat: Codable, Sendable {
    let view, danmaku, reply, like, coin, favorite: Int?
    init(stat: VideoStat) {
        view = stat.view
        danmaku = stat.danmaku
        reply = stat.reply
        like = stat.like
        coin = stat.coin
        favorite = stat.favorite
    }
    var videoStat: VideoStat {
        VideoStat(view: view, danmaku: danmaku, reply: reply, like: like, coin: coin, favorite: favorite)
    }
}

nonisolated struct HomeFeedCachedVideo: Codable, Sendable {
    let bvid: String
    let aid: Int?
    let title: String
    let pic, desc: String?
    let duration, pubdate: Int?
    let owner: HomeFeedCachedOwner?
    let stat: HomeFeedCachedStat?
    let cid: Int?
    let recommendReason: String?
    let recommendationFeedback: HomeRecommendationFeedbackMetadata?
    init(video: VideoItem) {
        bvid = video.bvid
        aid = video.aid
        title = video.title
        pic = video.pic
        desc = video.desc
        duration = video.duration
        pubdate = video.pubdate
        owner = video.owner.map(HomeFeedCachedOwner.init(owner:))
        stat = video.stat.map(HomeFeedCachedStat.init(stat:))
        cid = video.cid
        recommendReason = video.recommendReason
        recommendationFeedback = video.recommendationFeedback
    }
    var videoItem: VideoItem {
        VideoItem(
            bvid: bvid, aid: aid, title: title, pic: pic, desc: desc, duration: duration, pubdate: pubdate,
            owner: owner?.videoOwner, stat: stat?.videoStat, cid: cid, pages: nil, dimension: nil,
            recommendReason: recommendReason, recommendationFeedback: recommendationFeedback)
    }
}

nonisolated enum HomeFeedSnapshotCache {
    static let maxAge: TimeInterval = 8 * 60 * 60
    static func isReusable(savedAt:Date, now:Date = Date()) -> Bool {
        let age=now.timeIntervalSince(savedAt)
        return age >= 0 && age < maxAge
    }
    static let pruneInterval: TimeInterval = 60 * 60
    static let maximumStoredVideos = 48
    #if os(macOS)
        // Desktop is not sandboxed. Keep the shared cache inside this app's own cache directory.
        static let directoryURL = URL.cachesDirectory.appending(path: "cc.bili.desktop/HomeFeedSnapshots", directoryHint: .isDirectory)
    #else
        static let directoryURL = URL.cachesDirectory.appending(path: "HomeFeedSnapshots", directoryHint: .isDirectory)
    #endif
    private static let logger = Logger(subsystem: "cc.bili", category: "HomeRecommend")
    private static let lastPruneDateLock = OSAllocatedUnfairLock<Date?>(initialState: nil)
    static func mayPersist(mode: HomeFeedMode, guestModeEnabled: Bool, accountIdentityKey: String) -> Bool {
        guard mode == .recommend else { return true }
        return RecommendationSnapshotIdentity.mayPersist(guestModeEnabled: guestModeEnabled, key: accountIdentityKey)
    }
    static func load(
        mode: HomeFeedMode, guestModeEnabled: Bool, recommendSource: HomeRecommendFeedSourcePreference,
        accountIdentityKey: String
    ) -> HomeFeedSnapshotRestore? {
        guard mayPersist(mode: mode, guestModeEnabled: guestModeEnabled, accountIdentityKey: accountIdentityKey) else { return nil }
        if let snapshot = loadDiskSnapshot(
            mode: mode, guestModeEnabled: guestModeEnabled, recommendSource: recommendSource,
            accountIdentityKey: accountIdentityKey)
        {
            logHit(
                storage: "disk", mode: mode, source: recommendSource, guest: guestModeEnabled,
                identity: accountIdentityKey, snapshot: snapshot)
            return HomeFeedSnapshotRestore(
                videos: snapshot.videos.map(\.videoItem), lastSeenMarkerIndex: snapshot.lastSeenMarkerIndex)
        }
        // Legacy defaults omitted account and source. Their provenance cannot be recovered.
        logger.info("snapshot hit=0 mode=\(mode.rawValue, privacy: .public) source=\(recommendSource.rawValue, privacy: .public) guest=\(guestModeEnabled, privacy: .public)")
        return nil
    }
    static func save(
        videos: [VideoItem], mode: HomeFeedMode, guestModeEnabled: Bool,
        recommendSource: HomeRecommendFeedSourcePreference, accountIdentityKey: String, lastSeenMarkerIndex: Int?
    ) {
        let cached = Array(videos.prefix(HomeFeedSnapshotCache.maximumStoredVideos))
        let normalizedMarker =
            (lastSeenMarkerIndex != nil && lastSeenMarkerIndex! > 0 && lastSeenMarkerIndex! < cached.count)
            ? lastSeenMarkerIndex : nil
        let snapshot = HomeFeedSnapshot(
            savedAt: Date(), lastSeenMarkerIndex: normalizedMarker, videos: cached.map(HomeFeedCachedVideo.init(video:))
        )
        save(
            snapshot: snapshot, mode: mode, guestModeEnabled: guestModeEnabled, recommendSource: recommendSource,
            accountIdentityKey: accountIdentityKey)
    }
    static func loadDiskSnapshot(
        mode: HomeFeedMode, guestModeEnabled: Bool, recommendSource: HomeRecommendFeedSourcePreference,
        accountIdentityKey: String
    ) -> HomeFeedSnapshot? {
        guard mayPersist(mode: mode, guestModeEnabled: guestModeEnabled, accountIdentityKey: accountIdentityKey) else { return nil }
        let url = snapshotURL(
            mode: mode, guestModeEnabled: guestModeEnabled, recommendSource: recommendSource,
            accountIdentityKey: accountIdentityKey)
        guard let data = try? Data(contentsOf: url),
            let snapshot = try? JSONDecoder.bili.decode(HomeFeedSnapshot.self, from: data)
        else { return nil }
        guard isReusable(savedAt:snapshot.savedAt) else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return snapshot
    }
    static func save(
        snapshot: HomeFeedSnapshot, mode: HomeFeedMode, guestModeEnabled: Bool,
        recommendSource: HomeRecommendFeedSourcePreference, accountIdentityKey: String
    ) {
        guard mayPersist(mode: mode, guestModeEnabled: guestModeEnabled, accountIdentityKey: accountIdentityKey) else { return }
        guard let data = try? JSONEncoder.bili.encode(snapshot) else { return }
        try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        try? data.write(
            to: snapshotURL(
                mode: mode, guestModeEnabled: guestModeEnabled, recommendSource: recommendSource,
                accountIdentityKey: accountIdentityKey), options: [.atomic])
        pruneExpiredSnapshotsIfNeeded()
    }
    static func loadNextLaunchStandby(
        mode: HomeFeedMode, guestModeEnabled: Bool, recommendSource: HomeRecommendFeedSourcePreference,
        accountIdentityKey: String
    ) -> HomeFeedSnapshotRestore? {
        guard mayPersist(mode: mode, guestModeEnabled: guestModeEnabled, accountIdentityKey: accountIdentityKey) else { return nil }
        let url = nextLaunchStandbyURL(
            mode: mode, guestModeEnabled: guestModeEnabled, recommendSource: recommendSource,
            accountIdentityKey: accountIdentityKey)
        guard let data = try? Data(contentsOf: url),
            let snapshot = try? JSONDecoder.bili.decode(HomeFeedSnapshot.self, from: data)
        else { return nil }
        guard isReusable(savedAt:snapshot.savedAt) else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        logHit(
            storage: "nextLaunchStandby", mode: mode, source: recommendSource, guest: guestModeEnabled,
            identity: accountIdentityKey, snapshot: snapshot)
        return HomeFeedSnapshotRestore(videos: snapshot.videos.map(\.videoItem), lastSeenMarkerIndex: nil)
    }
    static func saveNextLaunchStandby(
        videos: [VideoItem], mode: HomeFeedMode, guestModeEnabled: Bool,
        recommendSource: HomeRecommendFeedSourcePreference, accountIdentityKey: String
    ) {
        guard mayPersist(mode: mode, guestModeEnabled: guestModeEnabled, accountIdentityKey: accountIdentityKey) else { return }
        let cached = Array(videos.prefix(HomeFeedSnapshotCache.maximumStoredVideos))
        guard !cached.isEmpty else {
            clearNextLaunchStandby(
                mode: mode, guestModeEnabled: guestModeEnabled, recommendSource: recommendSource,
                accountIdentityKey: accountIdentityKey)
            return
        }
        let snapshot = HomeFeedSnapshot(
            savedAt: Date(), lastSeenMarkerIndex: nil, videos: cached.map(HomeFeedCachedVideo.init(video:)))
        guard let data = try? JSONEncoder.bili.encode(snapshot) else { return }
        try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        try? data.write(
            to: nextLaunchStandbyURL(
                mode: mode, guestModeEnabled: guestModeEnabled, recommendSource: recommendSource,
                accountIdentityKey: accountIdentityKey), options: [.atomic])
        pruneExpiredSnapshotsIfNeeded()
    }
    static func clearNextLaunchStandby(
        mode: HomeFeedMode, guestModeEnabled: Bool, recommendSource: HomeRecommendFeedSourcePreference,
        accountIdentityKey: String
    ) {
        try? FileManager.default.removeItem(
            at: nextLaunchStandbyURL(
                mode: mode, guestModeEnabled: guestModeEnabled, recommendSource: recommendSource,
                accountIdentityKey: accountIdentityKey))
    }
    static func snapshotURL(
        mode: HomeFeedMode, guestModeEnabled: Bool, recommendSource: HomeRecommendFeedSourcePreference,
        accountIdentityKey: String
    ) -> URL {
        let source = mode == .recommend ? recommendSource.rawValue : "default"
        let identity = mode == .recommend ? safePathComponent(accountIdentityKey) : "default"
        return directoryURL.appending(
            path: "\(mode.rawValue)-source-\(source)-guest-\(guestModeEnabled ? "1" : "0")-identity-\(identity).json")
    }
    static func nextLaunchStandbyURL(
        mode: HomeFeedMode, guestModeEnabled: Bool, recommendSource: HomeRecommendFeedSourcePreference,
        accountIdentityKey: String
    ) -> URL {
        let source = mode == .recommend ? recommendSource.rawValue : "default"
        let identity = mode == .recommend ? safePathComponent(accountIdentityKey) : "default"
        return directoryURL.appending(
            path:
                "next-\(mode.rawValue)-source-\(source)-guest-\(guestModeEnabled ? "1" : "0")-identity-\(identity).json"
        )
    }
    static func legacyKey(mode: HomeFeedMode, guestModeEnabled: Bool) -> String {
        "cc.bili.home.snapshot.\(mode.rawValue).guest-\(guestModeEnabled ? "1" : "0")"
    }
    static func clearAll() {
        try? FileManager.default.removeItem(at: directoryURL)
        lastPruneDateLock.withLock { $0 = nil }
    }
    static func pruneExpiredSnapshotsIfNeeded(now: Date = Date()) {
        let shouldPrune = lastPruneDateLock.withLock { lastDate -> Bool in
            if let lastDate, now.timeIntervalSince(lastDate) < pruneInterval {
                return false
            }
            lastDate = now
            return true
        }
        guard shouldPrune else { return }
        pruneExpiredSnapshots(now: now)
    }
    static func pruneExpiredSnapshots(now: Date = Date()) {
        guard
            let urls = try? FileManager.default.contentsOfDirectory(
                at: directoryURL, includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles])
        else { return }
        for url in urls {
            let modifiedAt = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let modifiedAt, now.timeIntervalSince(modifiedAt) > maxAge * 2 {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }
    private static func safePathComponent(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let scalars = value.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let result = String(scalars).trimmingCharacters(in: CharacterSet(charactersIn: "._-"))
        return result.isEmpty ? "default" : result
    }
    private static func logHit(
        storage: String, mode: HomeFeedMode, source: HomeRecommendFeedSourcePreference, guest: Bool, identity: String,
        snapshot: HomeFeedSnapshot
    ) {
        let age = Int(Date().timeIntervalSince(snapshot.savedAt))
        logger.info(
            "snapshot hit=1 storage=\(storage, privacy: .public) mode=\(mode.rawValue, privacy: .public) source=\(source.rawValue, privacy: .public) guest=\(guest, privacy: .public) count=\(snapshot.videos.count, privacy: .public) ageSeconds=\(age, privacy: .public)"
        )
    }
}

nonisolated struct HomeFeedSnapshotContext: Hashable, Sendable {
    let mode: HomeFeedMode
    let guestModeEnabled: Bool
    let recommendSource: HomeRecommendFeedSourcePreference
    let accountIdentityKey: String
}

nonisolated struct HomeFeedColdStartRestore: Sendable {
    let restore: HomeFeedSnapshotRestore
    let isFromNextLaunchStandby: Bool
}

nonisolated protocol HomeFeedSnapshotStoring: Sendable {
    func save(videos: [VideoItem], context: HomeFeedSnapshotContext, lastSeenMarkerIndex: Int?)
    func load(context: HomeFeedSnapshotContext) async -> HomeFeedSnapshotRestore?
    func loadForColdStart(context: HomeFeedSnapshotContext) async -> HomeFeedColdStartRestore?
    func saveNextLaunchStandby(videos: [VideoItem], context: HomeFeedSnapshotContext)
    func clearNextLaunchStandby(context: HomeFeedSnapshotContext)
}

nonisolated extension HomeFeedSnapshotStoring {
    func loadForColdStart(context: HomeFeedSnapshotContext) async -> HomeFeedColdStartRestore? {
        guard let restore = await load(context: context) else { return nil }
        return HomeFeedColdStartRestore(restore: restore, isFromNextLaunchStandby: false)
    }
    func saveNextLaunchStandby(videos _: [VideoItem], context _: HomeFeedSnapshotContext) {}
    func clearNextLaunchStandby(context _: HomeFeedSnapshotContext) {}
}

nonisolated final class HomeFeedSnapshotStorage: HomeFeedSnapshotStoring, @unchecked Sendable {
    static let shared = HomeFeedSnapshotStorage()
    private struct PendingSave {
        let revision: UInt64
        let videos: [VideoItem]
        let marker: Int?
    }
    private let queue = DispatchQueue(label: "cc.bili.home-snapshots", qos: .userInitiated)
    private let delay: TimeInterval
    private let read: @Sendable (HomeFeedSnapshotContext) -> HomeFeedSnapshotRestore?
    private let write: @Sendable ([VideoItem], HomeFeedSnapshotContext, Int?) -> Void
    private let readStandby: @Sendable (HomeFeedSnapshotContext) -> HomeFeedSnapshotRestore?
    private let writeStandby: @Sendable ([VideoItem], HomeFeedSnapshotContext) -> Void
    private let removeStandby: @Sendable (HomeFeedSnapshotContext) -> Void
    private let removeAll: @Sendable () -> Void
    private var revision: UInt64 = 0
    private var pending: [HomeFeedSnapshotContext: PendingSave] = [:]
    init(
        delay: TimeInterval = 0.3,
        read: @escaping @Sendable (HomeFeedSnapshotContext) -> HomeFeedSnapshotRestore? = { context in
            HomeFeedSnapshotCache.load(
                mode: context.mode, guestModeEnabled: context.guestModeEnabled,
                recommendSource: context.recommendSource, accountIdentityKey: context.accountIdentityKey)
        },
        write: @escaping @Sendable ([VideoItem], HomeFeedSnapshotContext, Int?) -> Void = { videos, context, marker in
            HomeFeedSnapshotCache.save(
                videos: videos, mode: context.mode, guestModeEnabled: context.guestModeEnabled,
                recommendSource: context.recommendSource, accountIdentityKey: context.accountIdentityKey,
                lastSeenMarkerIndex: marker)
        },
        readStandby: @escaping @Sendable (HomeFeedSnapshotContext) -> HomeFeedSnapshotRestore? = { context in
            HomeFeedSnapshotCache.loadNextLaunchStandby(
                mode: context.mode, guestModeEnabled: context.guestModeEnabled,
                recommendSource: context.recommendSource, accountIdentityKey: context.accountIdentityKey)
        },
        writeStandby: @escaping @Sendable ([VideoItem], HomeFeedSnapshotContext) -> Void = { videos, context in
            HomeFeedSnapshotCache.saveNextLaunchStandby(
                videos: videos, mode: context.mode, guestModeEnabled: context.guestModeEnabled,
                recommendSource: context.recommendSource, accountIdentityKey: context.accountIdentityKey)
        },
        removeStandby: @escaping @Sendable (HomeFeedSnapshotContext) -> Void = { context in
            HomeFeedSnapshotCache.clearNextLaunchStandby(
                mode: context.mode, guestModeEnabled: context.guestModeEnabled,
                recommendSource: context.recommendSource, accountIdentityKey: context.accountIdentityKey)
        },
        removeAll: @escaping @Sendable () -> Void = { HomeFeedSnapshotCache.clearAll() }
    ) {
        self.delay = max(0, delay)
        self.read = read
        self.write = write
        self.readStandby = readStandby
        self.writeStandby = writeStandby
        self.removeStandby = removeStandby
        self.removeAll = removeAll
    }
    func save(videos: [VideoItem], context: HomeFeedSnapshotContext, lastSeenMarkerIndex: Int?) {
        let boundedVideos = Array(videos.prefix(HomeFeedSnapshotCache.maximumStoredVideos))
        queue.async { [self] in
            revision &+= 1
            let savedRevision = revision
            pending[context] = PendingSave(revision: savedRevision, videos: boundedVideos, marker: lastSeenMarkerIndex)
            queue.asyncAfter(deadline: .now() + delay) { [self] in
                if pending[context]?.revision == savedRevision { flush(context: context) }
            }
        }
    }
    func load(context: HomeFeedSnapshotContext) async -> HomeFeedSnapshotRestore? {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                flush(context: context)
                continuation.resume(returning: read(context))
            }
        }
    }
    func loadForColdStart(context: HomeFeedSnapshotContext) async -> HomeFeedColdStartRestore? {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                flush(context: context)
                if let standby = readStandby(context), !standby.videos.isEmpty {
                    continuation.resume(
                        returning: HomeFeedColdStartRestore(restore: standby, isFromNextLaunchStandby: true))
                    return
                }
                guard let regular = read(context), !regular.videos.isEmpty else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(
                    returning: HomeFeedColdStartRestore(restore: regular, isFromNextLaunchStandby: false))
            }
        }
    }
    func saveNextLaunchStandby(videos: [VideoItem], context: HomeFeedSnapshotContext) {
        let boundedVideos = Array(videos.prefix(HomeFeedSnapshotCache.maximumStoredVideos))
        queue.async { [self] in
            if boundedVideos.isEmpty {
                removeStandby(context)
            } else {
                writeStandby(boundedVideos, context)
            }
        }
    }
    func clearNextLaunchStandby(context: HomeFeedSnapshotContext) {
        queue.async { [self] in
            removeStandby(context)
        }
    }
    func clear() {
        queue.async { [self] in
            pending.removeAll()
            removeAll()
        }
    }
    func flushPendingSaves() {
        queue.async { [self] in for context in Array(pending.keys) { flush(context: context) } }
    }
    func waitForPendingOperations() async {
        await withCheckedContinuation { continuation in queue.async { continuation.resume() } }
    }
    private func flush(context: HomeFeedSnapshotContext) {
        if let save = pending.removeValue(forKey: context) { write(save.videos, context, save.marker) }
    }
}
