import Combine
import CryptoKit
import Foundation
import QuartzCore

#if DEBUG
    import OSLog
    private let dynamicContentFilterLogger = Logger(subsystem: "cc.bili", category: "DynamicDiagnostics")
#endif

nonisolated struct DynamicFeedQuery: Hashable {
    let kind: DynamicFeedKind
    let hostMID: Int?
    init(kind: DynamicFeedKind, hostMID: Int? = nil) {
        self.kind = kind
        self.hostMID = (hostMID ?? 0) > 0 ? hostMID : nil
    }
}

nonisolated struct DynamicFollowingPage: Decodable {
    let list: [DynamicPortalUpItem]
    let total: Int
    enum CodingKeys: CodingKey { case list, total }
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        list = try container.decodeIfPresent([DynamicPortalUpItem].self, forKey: .list) ?? []
        total = container.decodeLossyIntIfPresent(forKey: .total) ?? 0
    }
}

struct DynamicFeedContentFilter {
    let libraryStore: LibraryStore
    func displayable(_ items: [DynamicFeedItem]?) -> [DynamicFeedItem] {
        (items ?? []).filter { item in
            let isDisplayable =
                item.displayText?.isEmpty == false || item.archive != nil || item.live != nil || item.paidContent != nil
                || !item.imageItems.isEmpty || item.original?.hasDisplayableContent == true || item.pgc != nil
                || item.article != nil
            #if DEBUG
                if !isDisplayable, item.author != nil {
                    dynamicContentFilterLogger.debug(
                        "Dropped empty dynamic: \(item.contentDiagnosticSummary, privacy: .public)")
                }
            #endif
            return isDisplayable
        }
    }
    func filtered(_ items: [DynamicFeedItem]) -> [DynamicFeedItem] {
        let blocksAds = libraryStore.blocksAdDynamics
        let blocksGoods = libraryStore.blocksGoodsDynamics
        let blocksCharging = libraryStore.blocksChargingVideos
        let keywordMatcher = DynamicKeywordMatcher(keywords: libraryStore.blockedDynamicKeywords)
        let checksKeywords = !keywordMatcher.isEmpty
        guard blocksAds || blocksGoods || blocksCharging || checksKeywords else { return items }
        return items.filter { item in
            if blocksAds && item.containsDynamicAdPromotion { return false }
            if blocksGoods && item.containsGoodsPromotion { return false }
            if blocksCharging && item.isChargingVideo { return false }
            if checksKeywords && item.matchesBlockedDynamicKeywords(using: keywordMatcher) { return false }
            return true
        }
    }
    func uniqueAppendItems(_ more: [DynamicFeedItem], to items: [DynamicFeedItem]) -> [DynamicFeedItem] {
        var existing = Set(items.map(\.id))
        return items + more.filter { existing.insert($0.id).inserted }
    }
}

// MARK: - Warm Cache & Disk Snapshot Store

actor DynamicFeedWarmCache {
    static let shared = DynamicFeedWarmCache()
    private let freshnessInterval: TimeInterval = 90
    private var cachedPage: DynamicFeedData?
    private var cachedAt: Date?
    private var cachedIdentityKey: String?
    private var warmTask: Task<DynamicFeedData, Error>?
    private var warmTaskIdentityKey: String?
    private var warmTaskToken: UUID?
    private var clearEpoch: UInt64 = 0
    func page(
        api: BiliAPIClient,
        identityKey: String,
        isIdentityValid: (@Sendable () -> Bool)? = nil
    ) async throws -> DynamicFeedData {
        let validateIdentity: @Sendable () -> Bool = isIdentityValid ?? {
            let snapshot = api.dynamicFeedAuthSnapshot()
            return snapshot.isLoggedIn && snapshot.identityKey == identityKey
        }
        guard validateIdentity() else { throw CancellationError() }
        if let cachedPage = cachedPage(identityKey: identityKey) {
            guard validateIdentity() else { throw CancellationError() }
            return cachedPage
        }
        if let warmTask, warmTaskIdentityKey == identityKey, !warmTask.isCancelled {
            let startEpoch = clearEpoch
            let page = try await warmTask.value
            try Task.checkCancellation()
            guard clearEpoch == startEpoch, validateIdentity() else { throw CancellationError() }
            return page
        }
        warmTask?.cancel()
        let token = UUID()
        let startEpoch = clearEpoch
        let task = Task(priority: .utility) {
            guard validateIdentity() else { throw CancellationError() }
            return try await api.fetchDynamicFeed(expectedAccountIdentityKey: identityKey)
        }
        warmTask = task
        warmTaskIdentityKey = identityKey
        warmTaskToken = token
        do {
            let page = try await task.value
            let canCommit =
                warmTaskToken == token
                && clearEpoch == startEpoch
                && validateIdentity()
            if warmTaskToken == token {
                clearWarmTask()
            }
            guard canCommit else { throw CancellationError() }
            store(page, identityKey: identityKey)
            try Task.checkCancellation()
            return page
        } catch {
            if warmTaskToken == token { clearWarmTask() }
            throw error
        }
    }
    func prewarm(api: BiliAPIClient, identityKey: String) async {
        guard cachedPage(identityKey: identityKey) == nil else { return }
        _ = try? await page(api: api, identityKey: identityKey)
    }
    func cachedPage(identityKey: String) -> DynamicFeedData? {
        guard let cachedPage, let cachedAt, cachedIdentityKey == identityKey,
            Date().timeIntervalSince(cachedAt) < freshnessInterval
        else { return nil }
        return cachedPage
    }
    func store(_ page: DynamicFeedData, identityKey: String) {
        cachedPage = page
        cachedAt = Date()
        cachedIdentityKey = identityKey
    }
    func clear(forIdentityKey identityKey: String) {
        guard !identityKey.isEmpty else { return }
        let affectsTask = warmTaskIdentityKey == identityKey
        let affectsCache = cachedIdentityKey == identityKey
        guard affectsTask || affectsCache else { return }
        clearEpoch &+= 1
        if affectsTask {
            warmTask?.cancel()
            clearWarmTask()
        }
        if affectsCache {
            cachedPage = nil
            cachedAt = nil
            cachedIdentityKey = nil
        }
    }
    func clear() {
        clearEpoch &+= 1
        warmTask?.cancel()
        clearWarmTask()
        cachedPage = nil
        cachedAt = nil
        cachedIdentityKey = nil
    }
    private func clearWarmTask() {
        warmTask = nil
        warmTaskIdentityKey = nil
        warmTaskToken = nil
    }
}

actor DynamicFeedDiskSnapshotStore {
    static let shared = DynamicFeedDiskSnapshotStore()
    private let directory: URL
    private let freshnessInterval: TimeInterval
    private let maximumSnapshotCount: Int
    private let fileManager: FileManager
    init(
        directory: URL = URL.cachesDirectory.appending(path: "DynamicFeedSnapshots", directoryHint: .isDirectory),
        freshnessInterval: TimeInterval = 180, maximumSnapshotCount: Int = 4, fileManager: FileManager = .default
    ) {
        self.directory = directory
        self.freshnessInterval = max(freshnessInterval, 0)
        self.maximumSnapshotCount = max(maximumSnapshotCount, 1)
        self.fileManager = fileManager
    }
    nonisolated static func accountIdentity(for userMID: Int?) -> String? {
        guard let userMID, userMID > 0 else { return nil }
        return "account-\(userMID)"
    }
    func freshData(for identityKey: String, now: Date = Date()) -> Data? {
        let startedAt = Date()
        guard let fileURL = fileURL(for: identityKey),
            let modifiedAt = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate
        else {
            ResourceLoadingDiagnostics.shared.record(
                .dynamicSnapshotMiss, durationMilliseconds: elapsedMilliseconds(since: startedAt))
            return nil
        }
        let age = now.timeIntervalSince(modifiedAt)
        guard age <= freshnessInterval else {
            try? fileManager.removeItem(at: fileURL)
            ResourceLoadingDiagnostics.shared.record(
                .dynamicSnapshotExpired, durationMilliseconds: Int((age * 1_000).rounded()))
            return nil
        }
        guard let data = try? Data(contentsOf: fileURL, options: .mappedIfSafe) else {
            ResourceLoadingDiagnostics.shared.record(
                .dynamicSnapshotMiss, durationMilliseconds: elapsedMilliseconds(since: startedAt))
            return nil
        }
        ResourceLoadingDiagnostics.shared.record(
            .dynamicSnapshotHit, durationMilliseconds: Int((age * 1_000).rounded()),
            details: ["bytes": data.count.formatted()])
        return data
    }
    func store(_ data: Data, for identityKey: String) {
        guard !data.isEmpty, let fileURL = fileURL(for: identityKey) else { return }
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: fileURL, options: .atomic)
            if let files = try? fileManager.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]),
                files.count > maximumSnapshotCount
            {
                let modDate: (URL) -> Date = {
                    (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                        ?? .distantPast
                }
                files.sorted { modDate($0) > modDate($1) }.dropFirst(maximumSnapshotCount).forEach {
                    try? fileManager.removeItem(at: $0)
                }
            }
            ResourceLoadingDiagnostics.shared.record(
                .dynamicSnapshotSaved, value: data.count, details: ["bytes": data.count.formatted()])
        } catch {}
    }
    func removeData(for identityKey: String) {
        if let fileURL = fileURL(for: identityKey) { try? fileManager.removeItem(at: fileURL) }
    }
    func clear() { try? fileManager.removeItem(at: directory) }
    private func fileURL(for identityKey: String) -> URL? {
        guard let trimmedKey = identityKey.trimmedNil else { return nil }
        let digest = BiliFastHexEncoder.sha256LowercaseHex(trimmedKey)
        return directory.appending(path: "\(digest).json")
    }
    private func elapsedMilliseconds(since startedAt: Date) -> Int {
        max(0, Int((Date().timeIntervalSince(startedAt) * 1_000).rounded()))
    }
}

nonisolated struct DynamicCoverPrefetchProfile: Equatable, Sendable {
    let layoutMode: DynamicFeedLayoutMode
    let contentWidth: CGFloat
    let columnCount: Int
    let displayScale: CGFloat
    let videoCoverAspectRatio: VideoCoverAspectRatio

    init(
        layoutMode: DynamicFeedLayoutMode, contentWidth: CGFloat, columnCount: Int, displayScale: CGFloat,
        videoCoverAspectRatio: VideoCoverAspectRatio, isAccessibilitySize: Bool = false
    ) {
        self.layoutMode = layoutMode
        self.contentWidth = contentWidth.rounded(.down)
        self.columnCount = DynamicFeedLayoutGeometry.effectiveColumnCount(
            rawColumns: columnCount, isAccessibilitySize: isAccessibilitySize)
        self.displayScale = max(displayScale, 1)
        self.videoCoverAspectRatio = videoCoverAspectRatio
    }

    var usesMultiColumnLookahead: Bool {
        layoutMode.usesMultiColumnFeed && columnCount > 1
    }
}

private struct DynamicImageLookaheadRequest: Equatable {
    let rootID: String
    let startIndex: Int
    let profile: DynamicCoverPrefetchProfile?
}

// MARK: - Lifecycle & Prefetch Coordinators

@MainActor final class DynamicFeedResourcePrefetchCoordinator {
    private static let pressPreloadCooldownSeconds: TimeInterval = 2.0
    private static let lookaheadDebounceNanoseconds: UInt64 = 30_000_000
    private let api: BiliAPIClient
    private let libraryStore: LibraryStore
    private var imagePrefetchTask, imageLookaheadTask, playbackPreloadTask: Task<Void, Never>?
    private let resourcePrefetchDebouncer = TaskDebouncer()
    private var coverPrefetchProfile: DynamicCoverPrefetchProfile?
    private var imageLookaheadRequest: DynamicImageLookaheadRequest?
    private var isPageActive = true
    private var pendingResourceItems: [DynamicFeedItem]?
    var hasPendingImageLookahead: Bool { imageLookaheadTask != nil }
    private var pressedPreloadTimestamps: [String: TimeInterval] = [:]
    init(api: BiliAPIClient, libraryStore: LibraryStore) {
        self.api = api
        self.libraryStore = libraryStore
    }
    deinit {
        imagePrefetchTask?.cancel()
        imageLookaheadTask?.cancel()
        playbackPreloadTask?.cancel()
    }
    func setPageActive(_ isActive: Bool) {
        guard isPageActive != isActive else { return }
        isPageActive = isActive
        if !isActive {
            cancelImageLookahead()
            imagePrefetchTask?.cancel()
            imagePrefetchTask = nil
            resourcePrefetchDebouncer.cancel()
            playbackPreloadTask?.cancel()
            playbackPreloadTask = nil
        } else if let pending = pendingResourceItems {
            scheduleResourcePrefetch(for: pending, initialDelay: 0.15)
        }
    }
    func updateCoverPrefetchProfile(_ profile: DynamicCoverPrefetchProfile, items: [DynamicFeedItem]) {
        guard coverPrefetchProfile != profile else { return }
        coverPrefetchProfile = profile
        cancelImageLookahead()
        if isPageActive, !items.isEmpty { scheduleImagePrefetch(for: items) }
    }
    private func cancelImageLookahead() {
        imageLookaheadTask?.cancel()
        imageLookaheadTask = nil
        imageLookaheadRequest = nil
    }
    func beginPressedPreloadIfNeeded(for video: VideoItem) {
        let bvid = video.bvid
        guard !bvid.isEmpty, !bvid.hasPrefix("av") else { return }
        let now = CACurrentMediaTime()
        if let lastPressedAt = pressedPreloadTimestamps[bvid],
            now - lastPressedAt < Self.pressPreloadCooldownSeconds
        {
            return
        }
        if pressedPreloadTimestamps.count >= 64 {
            pressedPreloadTimestamps = pressedPreloadTimestamps.filter {
                now - $0.value < Self.pressPreloadCooldownSeconds * 2
            }
        }
        pressedPreloadTimestamps[bvid] = now
        let api = self.api
        let preferredQuality = libraryStore.effectivePreferredVideoQuality
        let cdnPreference = libraryStore.effectivePlaybackCDNPreference
        let accountScope = PlaybackAccountScopeIdentity.make(
            libraryStore: libraryStore, sessionStore: api.sessionStore)
        Task.detached(priority: .userInitiated) {
            await VideoPreloadCenter.shared.updatePlaybackPreferences(
                preferredQuality: preferredQuality, cdnPreference: cdnPreference,
                expectedAccountScope: accountScope)
            await VideoPreloadCenter.shared.preloadPlayInfo(
                video, api: api, preferredQuality: preferredQuality, cdnPreference: cdnPreference,
                priority: .userInitiated, warmsMedia: true, mediaWarmupDelay: 0, preloadSource: "dynamicPress",
                expectedAccountScope: accountScope)
            await VideoPreloadCenter.shared.prioritizePlayback(for: video)
        }
    }
    func scheduleImageLookahead(for items: [DynamicFeedItem], visibleIndex: Int) {
        guard isPageActive, items.indices.contains(visibleIndex) else { return }
        let conservative = PlaybackEnvironment.current.shouldPreferConservativePlayback
        let usesMultiColumn = coverPrefetchProfile?.usesMultiColumnLookahead ?? false
        let startIndex = visibleIndex + (usesMultiColumn ? 4 : 3)
        guard startIndex < items.count else { return }
        let request = DynamicImageLookaheadRequest(
            rootID: items.first?.id ?? "", startIndex: startIndex, profile: coverPrefetchProfile)
        guard request != imageLookaheadRequest else { return }
        imageLookaheadTask?.cancel()
        imageLookaheadRequest = request
        let limit = conservative ? 4 : (usesMultiColumn ? 12 : 8)
        let slice = Array(items.dropFirst(startIndex).prefix(limit))
        let profile = coverPrefetchProfile
        imageLookaheadTask = Task(priority: .utility) { [weak self] in
            do { try await Task.sleep(nanoseconds: Self.lookaheadDebounceNanoseconds) } catch { return }
            guard !Task.isCancelled, let self, self.isPageActive else { return }
            await self.prefetchImages(for: slice, conservative: conservative, profile: profile)
            if !Task.isCancelled, self.imageLookaheadRequest == request {
                self.imageLookaheadTask = nil
            }
        }
    }
    func scheduleResourcePrefetch(for items: [DynamicFeedItem], initialDelay: TimeInterval) {
        let environment = PlaybackEnvironment.current
        let snapshot = Array(items.prefix(environment.shouldPreferConservativePlayback ? 5 : 12))
        pendingResourceItems = snapshot
        guard isPageActive else { return }
        if initialDelay <= 0.12 {
            Task { await ResourceLoadingForegroundPriorityGate.shared.beginFirstScreenPriorityWindow(for: .dynamic) }
        }
        let adaptiveDelay = initialDelay + (environment.shouldPreferConservativePlayback ? 0.30 : 0.04)
        resourcePrefetchDebouncer.schedule(delay: .milliseconds(max(Int64((adaptiveDelay * 1000).rounded()), 40))) {
            [weak self] in
            guard !Task.isCancelled, let self, self.isPageActive else { return }
            self.pendingResourceItems = nil
            self.scheduleImagePrefetch(for: snapshot)
            if !environment.shouldPreferConservativePlayback {
                self.schedulePlaybackPreload(for: snapshot, initialDelay: 0.15)
            }
        }
    }
    private func scheduleImagePrefetch(for items: [DynamicFeedItem]) {
        imagePrefetchTask?.cancel()
        let conservative = PlaybackEnvironment.current.shouldPreferConservativePlayback
        let profile = coverPrefetchProfile
        let slice = Array(items.prefix(conservative ? 5 : 10))
        imagePrefetchTask = Task(priority: .utility) { [weak self] in
            guard !Task.isCancelled, let self, self.isPageActive else { return }
            await self.prefetchImages(for: slice, conservative: conservative, profile: profile)
        }
    }
    private func prefetchImages(
        for items: [DynamicFeedItem], conservative: Bool, profile: DynamicCoverPrefetchProfile?
    ) async {
        let plan = dynamicImagePrefetchPlan(for: items, conservative: conservative, profile: profile)
        guard !plan.avatars.isEmpty || !plan.compact.isEmpty || !plan.expanded.isEmpty || !plan.coverGroups.isEmpty
        else { return }
        let compactSize = DynamicImageThumbnailSizing.targetPixelSize(
            usesExpandedImage: false, usesCompactImages: conservative)
        let expandedSize = DynamicImageThumbnailSizing.targetPixelSize(
            usesExpandedImage: true, usesCompactImages: conservative)
        let maxConcurrency = conservative ? 2 : 6
        async let compactImages: Void = RemoteImageCache.shared.prefetch(
            plan.compact, targetPixelSize: compactSize, maximumConcurrentLoads: maxConcurrency)
        async let covers: Void = {
            for group in plan.coverGroups {
                guard !Task.isCancelled else { return }
                await RemoteImageCache.shared.prefetch(
                    group.sources, targetPixelSize: group.targetPixelSize, maximumConcurrentLoads: maxConcurrency)
            }
        }()
        async let expandedImages: Void = RemoteImageCache.shared.prefetch(
            plan.expanded, targetPixelSize: expandedSize, maximumConcurrentLoads: conservative ? 1 : 3)
        async let avatars: Void = RemoteImageCache.shared.prefetch(
            plan.avatars, targetPixelSize: 96, maximumConcurrentLoads: conservative ? 1 : 3)
        _ = await (compactImages, covers, expandedImages, avatars)
    }
    private func dynamicImagePrefetchPlan(
        for items: [DynamicFeedItem], conservative: Bool, profile: DynamicCoverPrefetchProfile?
    ) -> (
        avatars: [RemoteImageSource], compact: [RemoteImageSource], expanded: [RemoteImageSource],
        coverGroups: [(targetPixelSize: Int, sources: [RemoteImageSource])]
    ) {
        var avatars = [RemoteImageSource]()
        var compact = [RemoteImageSource]()
        var expanded = [RemoteImageSource]()
        var coverBuckets = [Int: [RemoteImageSource]]()
        var seenURLs = Set<String>()

        if let profile, profile.layoutMode.usesMultiColumnFeed, profile.contentWidth > 0 {
            let cardWidth = DynamicGridCardMetrics.cardWidth(
                contentWidth: profile.contentWidth, columnCount: profile.columnCount)
            let isUniform = profile.layoutMode == .uniformGrid
            for item in items {
                let display = DynamicFeedCardDisplayModel(item: item)
                guard let coverSource = DynamicWaterfallLayoutPlanner.resolveCoverSource(
                    for: item, display: display)
                else { continue }
                let ratio =
                    isUniform
                    ? profile.videoCoverAspectRatio.ratio
                    : DynamicWaterfallLayoutPlanner.visualAspectRatio(
                        for: item, display: display, videoCoverAspectRatio: profile.videoCoverAspectRatio)
                guard let ratio, ratio > 0,
                    let request = DynamicWaterfallCoverThumbnailSizing.resolveCoverRequest(
                        rawURLString: coverSource.rawURL, isDrawPhoto: coverSource.isDrawPhoto,
                        cardWidth: cardWidth, mediaHeight: (cardWidth / ratio).rounded(),
                        aspectRatio: ratio, displayScale: profile.displayScale),
                    seenURLs.insert(request.url.absoluteString).inserted
                else { continue }
                coverBuckets[request.targetPixelSize, default: []].append(
                    RemoteImageSource(url: request.url, fallbackURL: request.fallbackURL))
            }
            let coverGroups = coverBuckets.map { (targetPixelSize: $0.key, sources: $0.value) }
            return (avatars, compact, expanded, coverGroups)
        }

        let expandedSize = DynamicImageThumbnailSizing.targetPixelSize(
            usesExpandedImage: true, usesCompactImages: conservative)
        let listCoverWidth = max(profile?.contentWidth ?? 360, 200)
        let listAspectRatio = profile?.videoCoverAspectRatio ?? libraryStore.videoCoverAspectRatio
        let listDisplayScale = profile?.displayScale ?? 3
        let listCoverSize = CGSize(width: listCoverWidth, height: listCoverWidth * listAspectRatio.heightToWidthRatio)
        let listMaxSidePixelSize = String.biliThumbnailMaxPixelSide(
            fitting: listCoverSize, scale: listDisplayScale, maximumPixelLength: 1280)
        var scheduledImageCount = 0

        func appendListVideoCover(_ rawSource: String?) {
            guard let source = rawSource, !source.isEmpty, seenURLs.insert(source).inserted else { return }
            let thumbString = source.biliImageThumbnailURL(
                fitting: listCoverSize, scale: listDisplayScale, maximumPixelLength: 1280)
            guard let coverURL = URL(string: thumbString) else { return }
            coverBuckets[listMaxSidePixelSize, default: []].append(
                RemoteImageSource(url: coverURL, fallbackURL: URL(string: source)))
        }

        for item in items.prefix(conservative ? 5 : 8) {
            if let source = item.author?.face?.normalizedBiliURL(), seenURLs.insert(source).inserted,
                let avatarURL = URL(string: source.biliAvatarThumbnailURL(size: 96))
            {
                avatars.append(RemoteImageSource(url: avatarURL, fallbackURL: URL(string: source)))
            }
            for image in item.imageItems.prefix(conservative ? 2 : 3) {
                guard scheduledImageCount < (conservative ? 4 : 6), let sourceURL = image.normalizedURL,
                    seenURLs.insert(sourceURL).inserted,
                    let request = DynamicImageThumbnailSizing.prefetchRequest(
                        for: image, imageCount: item.imageItems.count, usesCompactImages: conservative)
                else { continue }
                if request.targetPixelSize == expandedSize {
                    expanded.append(request.source)
                } else {
                    compact.append(request.source)
                }
                scheduledImageCount += 1
            }
            appendListVideoCover(item.archive?.asVideoItem(author: item.author)?.pic?.normalizedBiliURL())
            appendListVideoCover(item.paidContent?.normalizedCoverURL)
        }
        let coverGroups = coverBuckets.map { (targetPixelSize: $0.key, sources: $0.value) }
        return (avatars, compact, expanded, coverGroups)
    }
    private func schedulePlaybackPreload(for items: [DynamicFeedItem], initialDelay: TimeInterval) {
        playbackPreloadTask?.cancel()
        guard isPageActive, !PlaybackEnvironment.current.shouldPreferConservativePlayback else {
            playbackPreloadTask = nil
            return
        }
        var seenBVIDs = Set<String>()
        var candidates = [VideoItem]()
        candidates.reserveCapacity(4)
        for item in items {
            let directVideo = item.archive?.asVideoItem(author: item.author)
            let forwardedVideo = item.original?.archive?.asVideoItem(author: item.original?.author ?? item.author)
            guard let video = directVideo ?? forwardedVideo,
                !video.bvid.isEmpty,
                !video.bvid.hasPrefix("av"),
                seenBVIDs.insert(video.bvid).inserted
            else { continue }
            candidates.append(video)
            if candidates.count >= 4 { break }
        }
        guard !candidates.isEmpty else {
            playbackPreloadTask = nil
            return
        }
        let preferredQuality = libraryStore.effectivePreferredVideoQuality
        let cdnPreference = libraryStore.effectivePlaybackCDNPreference
        let api = self.api
        let accountScope = PlaybackAccountScopeIdentity.make(
            libraryStore: libraryStore, sessionStore: api.sessionStore)
        playbackPreloadTask = Task(priority: .utility) { [weak self] in
            if initialDelay > 0 { try? await Task.sleep(nanoseconds: UInt64(initialDelay * 1_000_000_000)) }
            let foregroundDelay = await ResourceLoadingForegroundPriorityGate.shared.backgroundDelayNanoseconds(
                for: .dynamic)
            if foregroundDelay > 0 { try? await Task.sleep(nanoseconds: foregroundDelay) }
            guard !Task.isCancelled else { return }
            let stillActive = await MainActor.run { self?.isPageActive ?? false }
            guard stillActive else { return }
            await VideoPreloadCenter.shared.updatePlaybackPreferences(
                preferredQuality: preferredQuality, cdnPreference: cdnPreference,
                expectedAccountScope: accountScope)
            await withTaskGroup(of: Void.self) { group in
                let maxConcurrency = 3
                var iterator = candidates.enumerated().makeIterator()
                var inFlight = 0
                while inFlight < maxConcurrency, let (index, video) = iterator.next() {
                    inFlight += 1
                    let isPrimary = index == 0
                    group.addTask {
                        guard !Task.isCancelled else { return }
                        await VideoPreloadCenter.shared.preloadPlayInfo(
                            video, api: api, preferredQuality: preferredQuality, cdnPreference: cdnPreference,
                            priority: .utility, warmsMedia: isPrimary,
                            mediaWarmupMode: isPrimary ? .full : .routePlanOnly,
                            mediaWarmupDelay: isPrimary ? 0.15 : 0.25, preloadSource: "dynamic",
                            expectedAccountScope: accountScope)
                    }
                }
                while await group.next() != nil {
                    guard !Task.isCancelled, let (index, video) = iterator.next() else { continue }
                    let isPrimary = index == 0
                    group.addTask {
                        guard !Task.isCancelled else { return }
                        await VideoPreloadCenter.shared.preloadPlayInfo(
                            video, api: api, preferredQuality: preferredQuality, cdnPreference: cdnPreference,
                            priority: .utility, warmsMedia: isPrimary,
                            mediaWarmupMode: isPrimary ? .full : .routePlanOnly,
                            mediaWarmupDelay: isPrimary ? 0.15 : 0.25, preloadSource: "dynamic",
                            expectedAccountScope: accountScope)
                    }
                }
            }
        }
    }
}

@MainActor final class DynamicFeedLifecycleCoordinator {
    private let api: BiliAPIClient
    private let sessionStore: SessionStore
    private let libraryStore: LibraryStore
    private let contentFilter: DynamicFeedContentFilter
    private let resourcePrefetchCoordinator: DynamicFeedResourcePrefetchCoordinator
    private let feedKind: DynamicFeedKind
    private let hostMID: Int?
    private let accountIdentity: String
    private var requestGeneration = 0
    private var rawItems: [DynamicFeedItem] = []
    private var offset = ""
    private var hasMore = true
    private var seenCursors = Set<String>()
    private var topUploaderStripTask: Task<Void, Never>?
    var isLoggedIn: Bool { sessionStore.isLoggedIn }
    var hasMoreItems: Bool { hasMore }
    init(
        api: BiliAPIClient, sessionStore: SessionStore, libraryStore: LibraryStore,
        contentFilter: DynamicFeedContentFilter, resourcePrefetchCoordinator: DynamicFeedResourcePrefetchCoordinator,
        feedKind: DynamicFeedKind = .all, hostMID: Int? = nil
    ) {
        self.api = api
        self.sessionStore = sessionStore
        self.libraryStore = libraryStore
        self.contentFilter = contentFilter
        self.resourcePrefetchCoordinator = resourcePrefetchCoordinator
        self.feedKind = feedKind
        self.hostMID = hostMID
        accountIdentity = sessionStore.accountCacheIdentityKey(
            for: .dynamicFeed, multiAccountEnabled: libraryStore.multiAccountEnabled)
    }
    deinit { topUploaderStripTask?.cancel() }
    func setPageActive(_ isActive: Bool) {
        resourcePrefetchCoordinator.setPageActive(isActive)
    }
    func updateCoverPrefetchProfile(_ profile: DynamicCoverPrefetchProfile, items: [DynamicFeedItem]) {
        resourcePrefetchCoordinator.updateCoverPrefetchProfile(profile, items: items)
    }
    func scheduleImageLookahead(for items: [DynamicFeedItem], visibleIndex: Int) {
        resourcePrefetchCoordinator.scheduleImageLookahead(for: items, visibleIndex: visibleIndex)
    }
    func beginPressedPreloadIfNeeded(for video: VideoItem) {
        resourcePrefetchCoordinator.beginPressedPreloadIfNeeded(for: video)
    }
    func prepareLoggedOutState() {
        requestGeneration &+= 1
        topUploaderStripTask?.cancel()
        topUploaderStripTask = nil
        rawItems = []
        seenCursors = []
        offset = ""
        hasMore = false
    }
    func cancelInFlightRequests() {
        requestGeneration &+= 1
        topUploaderStripTask?.cancel()
        topUploaderStripTask = nil
    }
    func loadInitialPage() async throws -> [DynamicFeedItem] {
        resetPagination()
        let generation = requestGeneration
        let page: DynamicFeedData
        let hasHostMID = (hostMID ?? 0) > 0
        if feedKind == .all, !hasHostMID {
            let authSnapshot = api.dynamicFeedAuthSnapshot()
            guard authSnapshot.isLoggedIn, authSnapshot.identityKey == accountIdentity else {
                throw CancellationError()
            }
            page = try await DynamicFeedWarmCache.shared.page(api: api, identityKey: authSnapshot.identityKey)
        } else if feedKind == .up || feedKind == .all, let hostMID, hostMID > 0 {
            let authSnapshot = api.dynamicFeedAuthSnapshot()
            guard authSnapshot.isLoggedIn, authSnapshot.identityKey == accountIdentity else {
                throw CancellationError()
            }
            page = try await DynamicAuthorFirstPagePrefetchCache.shared.page(
                api: api, identityKey: authSnapshot.identityKey, hostMID: hostMID)
        } else {
            page = try await api.fetchDynamicFeed(kind: feedKind, hostMID: hostMID)
        }
        try validate(generation)
        return try await applyBatch(first: page, appending: false, generation: generation)
    }
    func cachedInitialPage() async -> [DynamicFeedItem]? {
        let generation = requestGeneration
        let page: DynamicFeedData?
        if feedKind == .all, (hostMID ?? 0) <= 0 {
            let authSnapshot = api.dynamicFeedAuthSnapshot()
            guard authSnapshot.isLoggedIn, authSnapshot.identityKey == accountIdentity else { return nil }
            page = await DynamicFeedWarmCache.shared.cachedPage(identityKey: authSnapshot.identityKey)
        } else if feedKind == .up || feedKind == .all, let hostMID, hostMID > 0 {
            let authSnapshot = api.dynamicFeedAuthSnapshot()
            guard authSnapshot.isLoggedIn, authSnapshot.identityKey == accountIdentity else { return nil }
            page = await DynamicAuthorFirstPagePrefetchCache.shared.cachedPage(
                identityKey: authSnapshot.identityKey, hostMID: hostMID)
        } else {
            return nil
        }
        guard let page, (try? validate(generation)) != nil else { return nil }
        let displayable = contentFilter.displayable(page.items)
        let candidateRawItems = contentFilter.uniqueAppendItems(displayable, to: [])
        let filteredItems = contentFilter.filtered(candidateRawItems.filter { feedKind.includes($0) })
        if (hostMID ?? 0) > 0, filteredItems.isEmpty {
            return nil
        }
        resetPagination()
        rawItems = candidateRawItems
        if !filteredItems.isEmpty { StageOneBaselineMetricsStore.shared.markDynamicFirstData() }
        resourcePrefetchCoordinator.scheduleResourcePrefetch(for: filteredItems, initialDelay: 0)
        offset = page.offset ?? ""
        hasMore = page.hasMore == true && !offset.isEmpty
        seenCursors = offset.isEmpty ? [] : [offset]
        return filteredItems
    }
    func refreshPage() async throws -> [DynamicFeedItem] {
        requestGeneration &+= 1
        let generation = requestGeneration
        let authSnapshot = api.dynamicFeedAuthSnapshot()
        let identityKey = authSnapshot.identityKey
        guard authSnapshot.isLoggedIn, identityKey == accountIdentity else { throw CancellationError() }
        let usesAuthorPrefetchCache = (feedKind == .up || feedKind == .all) && (hostMID ?? 0) > 0
        let refreshGeneration: UInt64? =
            if usesAuthorPrefetchCache, let hostMID, hostMID > 0 {
                await DynamicAuthorFirstPagePrefetchCache.shared.beginForcedRefresh(
                    identityKey: identityKey, hostMID: hostMID)
            } else { nil }
        let page = try await api.fetchDynamicFeed(
            kind: feedKind, hostMID: hostMID, bypassCache: true,
            expectedAccountIdentityKey: identityKey)
        try validate(generation)
        if feedKind == .all, (hostMID ?? 0) <= 0 {
            let post = api.dynamicFeedAuthSnapshot()
            if post.isLoggedIn, post.identityKey == identityKey {
                await DynamicFeedWarmCache.shared.store(page, identityKey: identityKey)
            }
        } else if usesAuthorPrefetchCache, let hostMID, hostMID > 0, let refreshGeneration {
            let apiClient = api
            await DynamicAuthorFirstPagePrefetchCache.shared.completeForcedRefresh(
                page, identityKey: identityKey, hostMID: hostMID, generation: refreshGeneration
            ) {
                let post = apiClient.dynamicFeedAuthSnapshot()
                return post.isLoggedIn && post.identityKey == identityKey
            }
        }
        return try await applyBatch(first: page, appending: false, generation: generation)
    }
    func loadMorePage() async throws -> [DynamicFeedItem] {
        let generation = requestGeneration
        let authSnapshot = api.dynamicFeedAuthSnapshot()
        guard authSnapshot.isLoggedIn, authSnapshot.identityKey == accountIdentity else { throw CancellationError() }
        let page = try await api.fetchDynamicFeed(
            offset: offset, kind: feedKind, hostMID: hostMID,
            expectedAccountIdentityKey: authSnapshot.identityKey)
        try validate(generation)
        return try await applyBatch(first: page, appending: true, generation: generation)
    }
    func filteredCurrentItems() -> [DynamicFeedItem] {
        contentFilter.filtered(rawItems.filter { feedKind.includes($0) })
    }
    func refreshTopUploaderStripItems(setItems: @escaping ([DynamicTopUploaderStripItem]) -> Void) {
        let generation = requestGeneration
        topUploaderStripTask?.cancel()
        topUploaderStripTask = Task { [weak self, api] in
            let portal = try? await api.fetchDynamicPortal()
            guard !Task.isCancelled else { return }
            let items = Self.makeTopUploaderStripItems(portal: portal, limit: 10)
            await MainActor.run {
                guard let self, !Task.isCancelled, (try? self.validate(generation)) != nil else { return }
                setItems(items)
            }
        }
    }
    private func resetPagination() {
        requestGeneration &+= 1
        offset = ""
        hasMore = true
        seenCursors = []
    }
    private var cacheIdentityKey: String {
        sessionStore.accountCacheIdentityKey(for: .dynamicFeed, multiAccountEnabled: libraryStore.multiAccountEnabled)
    }
    private func validate(_ generation: Int) throws {
        try Task.checkCancellation()
        guard generation == requestGeneration, cacheIdentityKey == accountIdentity else { throw CancellationError() }
    }
    private func applyBatch(first: DynamicFeedData, appending: Bool, generation: Int) async throws -> [DynamicFeedItem]
    {
        let base = appending ? rawItems : []
        let baseIDs = Set(base.map(\.id))
        var accumulated = base
        var cursor = appending ? offset : ""
        var visited = appending ? seenCursors : Set<String>()
        if !cursor.isEmpty { visited.insert(cursor) }
        var page = first
        var more = false
        for attempt in 0..<3 {
            try validate(generation)
            accumulated = contentFilter.uniqueAppendItems(contentFilter.displayable(page.items), to: accumulated)
            let next = page.offset ?? ""
            more = page.hasMore == true && !next.isEmpty && visited.insert(next).inserted
            cursor = next
            let visibleNew = contentFilter.filtered(
                accumulated.filter { !baseIDs.contains($0.id) && feedKind.includes($0) })
            guard visibleNew.isEmpty, more, attempt < 2 else { break }
            page = try await api.fetchDynamicFeed(offset: cursor, kind: feedKind, hostMID: hostMID)
        }
        try validate(generation)
        rawItems = accumulated
        offset = cursor
        hasMore = more
        seenCursors = visited
        let visible = filteredCurrentItems()
        resourcePrefetchCoordinator.scheduleResourcePrefetch(
            for: visible.filter { !baseIDs.contains($0.id) }, initialDelay: appending ? 0.15 : 0.05)
        if !visible.isEmpty { StageOneBaselineMetricsStore.shared.markDynamicFirstData() }
        return visible
    }
    private nonisolated static func makeTopUploaderStripItems(portal: DynamicPortalData?, limit: Int)
        -> [DynamicTopUploaderStripItem]
    {
        var items: [DynamicTopUploaderStripItem] = []
        var usedMIDs = Set<Int>()
        for liveUser in portal?.liveUsers?.items ?? [] {
            let owner = liveUser.owner
            guard owner.mid <= 0 || usedMIDs.insert(owner.mid).inserted else { continue }
            items.append(DynamicTopUploaderStripItem(owner: owner, liveRoom: liveUser.liveRoom))
            if items.count >= limit { return items }
        }
        for upItem in portal?.upList?.items ?? [] {
            let owner = upItem.owner
            guard owner.mid > 0, usedMIDs.insert(owner.mid).inserted else { continue }
            items.append(DynamicTopUploaderStripItem(owner: owner, liveRoom: nil))
            if items.count >= limit { break }
        }
        return items
    }
}

// MARK: - ViewModel & Holder

@MainActor final class DynamicViewModel: ObservableObject {
    let feedKind: DynamicFeedKind
    let query: DynamicFeedQuery
    var savedScrollOffset: CGFloat = 0
    @Published var items: [DynamicFeedItem] = [] {
        didSet {
            cells = cellStore.update(with: items)
            itemsRevision &+= 1
        }
    }
    private(set) var cells: [DynamicFeedCellModel] = []
    private(set) var cellStore = DynamicFeedCellStore()
    @Published private(set) var topUploaderStripItems: [DynamicTopUploaderStripItem] = [] {
        didSet { topUploaderStripRevision &+= 1 }
    }
    @Published private(set) var isTopUploaderStripLoading = false
    @Published private(set) var isRefreshing = false
    @Published var state: LoadingState = .idle
    @Published private(set) var itemsRevision = 0
    @Published private(set) var topUploaderStripRevision = 0
    private let lifecycleCoordinator: DynamicFeedLifecycleCoordinator
    private var filterCancellable: AnyCancellable?
    private var loadRequestRevision = 0
    // Keep a prepared page's first request owned by its model across view remounts.
    private var activeInitialTask: Task<Void, Never>?
    private var transientInitialFailure = false
    var shouldResumeInitialLoadOnActivation: Bool {
        guard items.isEmpty else { return false }
        if case .failed = state { return transientInitialFailure }
        return state == .idle
    }
    private var cachedInitialRefreshTask, activeRefreshTask: Task<Void, Never>?
    var hasMoreItems: Bool { lifecycleCoordinator.hasMoreItems }
    init(
        api: BiliAPIClient, libraryStore: LibraryStore, sessionStore: SessionStore, feedKind: DynamicFeedKind = .all,
        hostMID: Int? = nil
    ) {
        self.feedKind = feedKind
        query = DynamicFeedQuery(kind: feedKind, hostMID: hostMID)
        lifecycleCoordinator = DynamicFeedLifecycleCoordinator(
            api: api, sessionStore: sessionStore, libraryStore: libraryStore,
            contentFilter: DynamicFeedContentFilter(libraryStore: libraryStore),
            resourcePrefetchCoordinator: DynamicFeedResourcePrefetchCoordinator(api: api, libraryStore: libraryStore),
            feedKind: feedKind, hostMID: query.hostMID)
        filterCancellable = libraryStore.$blocksAdDynamics.combineLatest(
            libraryStore.$blocksGoodsDynamics, libraryStore.$blocksChargingVideos
        ).combineLatest(libraryStore.$blockedDynamicKeywords).removeDuplicates { lhs, rhs in
            lhs.0.0 == rhs.0.0 && lhs.0.1 == rhs.0.1 && lhs.0.2 == rhs.0.2 && lhs.1 == rhs.1
        }.dropFirst().sink { [weak self] _ in self?.items = self?.lifecycleCoordinator.filteredCurrentItems() ?? [] }
    }
    deinit {
        activeInitialTask?.cancel()
        cachedInitialRefreshTask?.cancel()
        activeRefreshTask?.cancel()
    }
    func loadInitial() async {
        guard !Task.isCancelled else { return }
        if let existing = activeInitialTask {
            await existing.value
            return
        }
        guard items.isEmpty, !state.isLoading, state != .loaded else { return }
        guard lifecycleCoordinator.isLoggedIn else {
            prepareLoggedOutState()
            return
        }
        loadRequestRevision &+= 1
        let requestRevision = loadRequestRevision
        transientInitialFailure = false
        state = .loading
        let task = Task { @MainActor [weak self] in
            defer {
                if let self, requestRevision == self.loadRequestRevision {
                    self.activeInitialTask = nil
                    if self.state.isLoading && self.items.isEmpty {
                        self.state = .idle
                    }
                }
            }
            guard let self, !Task.isCancelled, requestRevision == self.loadRequestRevision else { return }
            await self.performInitialLoad(requestRevision: requestRevision)
        }
        activeInitialTask = task
        await task.value
    }
    private static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }
    private func performInitialLoad(requestRevision: Int) async {
        if let cachedItems = await lifecycleCoordinator.cachedInitialPage() {
            guard !Task.isCancelled, requestRevision == loadRequestRevision else { return }
            items = cachedItems
            state = .loaded
            if (query.hostMID ?? 0) <= 0 {
                refreshCachedInitialPage(requestRevision: requestRevision)
            }
            return
        }
        guard !Task.isCancelled, requestRevision == loadRequestRevision else { return }
        do {
            let loadedItems = try await lifecycleCoordinator.loadInitialPage()
            guard requestRevision == loadRequestRevision else { return }
            items = loadedItems
            state = .loaded
        } catch where Self.isCancellation(error) {
            if requestRevision == loadRequestRevision {
                transientInitialFailure = false
                state = .idle
            }
        } catch {
            guard requestRevision == loadRequestRevision else { return }
            if let code = (error as? URLError)?.code {
                transientInitialFailure = [.timedOut, .networkConnectionLost, .notConnectedToInternet,
                    .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed].contains(code)
            }
            state = .failed(error.localizedDescription)
        }
    }
    private func cancelActiveInitialLoad() {
        activeInitialTask?.cancel()
        activeInitialTask = nil
        transientInitialFailure = false
    }
    func refresh() async {
        guard lifecycleCoordinator.isLoggedIn else {
            prepareLoggedOutState()
            return
        }
        if let existingTask = activeRefreshTask {
            await existingTask.value
            return
        }
        loadRequestRevision &+= 1
        let requestRevision = loadRequestRevision
        cancelActiveInitialLoad()
        cachedInitialRefreshTask?.cancel()
        cachedInitialRefreshTask = nil
        isRefreshing = true
        state = .loading
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if requestRevision == self.loadRequestRevision {
                    self.isRefreshing = false
                    self.activeRefreshTask = nil
                }
            }
            do {
                let refreshedItems = try await self.lifecycleCoordinator.refreshPage()
                guard requestRevision == self.loadRequestRevision else { return }
                self.cellStore.invalidate()
                self.items = refreshedItems
                self.state = .loaded
            } catch where Self.isCancellation(error) {
                if requestRevision == self.loadRequestRevision { self.state = self.items.isEmpty ? .idle : .loaded }
            } catch {
                if requestRevision == self.loadRequestRevision {
                    self.state = self.items.isEmpty ? .failed(error.localizedDescription) : .loaded
                }
            }
        }
        activeRefreshTask = task
        await task.value
    }
    func loadMoreIfNeeded(current item: DynamicFeedItem?) async {
        guard let item, let index = items.lastIndex(where: { $0.id == item.id }), index >= max(0, items.count - 4)
        else { return }
        await loadMore()
    }
    func loadMore() async {
        guard lifecycleCoordinator.isLoggedIn else {
            prepareLoggedOutState()
            return
        }
        guard lifecycleCoordinator.hasMoreItems, !state.isLoading, cachedInitialRefreshTask == nil else { return }
        let requestRevision = loadRequestRevision
        state = .loading
        do {
            let loadedItems = try await lifecycleCoordinator.loadMorePage()
            guard requestRevision == loadRequestRevision else { return }
            items = loadedItems
            state = .loaded
        } catch where Self.isCancellation(error) {
            if requestRevision == loadRequestRevision { state = items.isEmpty ? .idle : .loaded }
        } catch { if requestRevision == loadRequestRevision { state = .failed(error.localizedDescription) } }
    }
    func cancelInFlightRequests() {
        loadRequestRevision &+= 1
        cancelActiveInitialLoad()
        cachedInitialRefreshTask?.cancel()
        cachedInitialRefreshTask = nil
        activeRefreshTask?.cancel()
        activeRefreshTask = nil
        isRefreshing = false
        lifecycleCoordinator.cancelInFlightRequests()
        if state.isLoading { state = items.isEmpty ? .idle : .loaded }
    }
    private func prepareLoggedOutState() {
        loadRequestRevision &+= 1
        cancelActiveInitialLoad()
        cachedInitialRefreshTask?.cancel()
        cachedInitialRefreshTask = nil
        activeRefreshTask?.cancel()
        activeRefreshTask = nil
        isRefreshing = false
        lifecycleCoordinator.prepareLoggedOutState()
        cellStore.invalidate()
        items = []
        savedScrollOffset = 0
        topUploaderStripItems = []
        isTopUploaderStripLoading = false
        state = .idle
    }
    func invalidateAccount() { prepareLoggedOutState() }
    func setPageActive(_ isActive: Bool) {
        lifecycleCoordinator.setPageActive(isActive)
    }
    func updateCoverPrefetchProfile(_ profile: DynamicCoverPrefetchProfile) {
        lifecycleCoordinator.updateCoverPrefetchProfile(profile, items: items)
    }
    func scheduleImageLookahead(visibleIndex: Int) {
        lifecycleCoordinator.scheduleImageLookahead(for: items, visibleIndex: visibleIndex)
    }
    func scheduleImageLookahead(visibleID: String) {
        guard let index = items.firstIndex(where: { $0.id == visibleID }) else { return }
        lifecycleCoordinator.scheduleImageLookahead(for: items, visibleIndex: index)
    }
    func beginPressedPreloadIfNeeded(for video: VideoItem) {
        lifecycleCoordinator.beginPressedPreloadIfNeeded(for: video)
    }
    private func refreshCachedInitialPage(requestRevision: Int) {
        cachedInitialRefreshTask?.cancel()
        cachedInitialRefreshTask = Task { [weak self] in
            guard let self else { return }
            do {
                let refreshedItems = try await lifecycleCoordinator.refreshPage()
                guard !Task.isCancelled, requestRevision == loadRequestRevision else { return }
                items = refreshedItems
                state = .loaded
            } catch is CancellationError { return } catch {}
            if requestRevision == loadRequestRevision { cachedInitialRefreshTask = nil }
        }
    }
    func loadTopUploaderStripIfNeeded() {
        if topUploaderStripItems.isEmpty, !isTopUploaderStripLoading { refreshTopUploaderStrip() }
    }
    func refreshTopUploaderStrip() {
        guard feedKind == .all, (query.hostMID ?? 0) <= 0, lifecycleCoordinator.isLoggedIn else { return }
        isTopUploaderStripLoading = true
        lifecycleCoordinator.refreshTopUploaderStripItems { [weak self] items in
            self?.topUploaderStripItems = items
            self?.isTopUploaderStripLoading = false
        }
    }
}

@MainActor final class DynamicViewModelHolder: ObservableObject {
    @Published var viewModel: DynamicViewModel?
    private(set) var followingListStore: DynamicFollowingListStore?
    private(set) var selectionState = DynamicFeedSelectionCoordinatorState()
    private var cancellable: AnyCancellable?
    private var followingEntriesCancellable: AnyCancellable?
    private var snapshotRefreshTask: Task<Void, Never>?
    private var lastSnapshot: DynamicRenderSnapshot?
    private var viewModels: [DynamicFeedQuery: DynamicViewModel] = [:]
    private var recentHostMIDs: [Int] = []
    private var recentPagerHostMIDs: [Int] = []
    private static let maxRecentPagerHostMIDs = 8
    private let authorPrefetchController = DynamicAuthorFirstPagePrefetchController()
    private var activeAPI: BiliAPIClient?
    private var activeLibraryStore: LibraryStore?
    private var activeSessionStore: SessionStore?
    var topUploaderStripViewModel: DynamicViewModel? { viewModels[DynamicFeedQuery(kind: .all)] }
    init(api: BiliAPIClient? = nil, libraryStore: LibraryStore? = nil, sessionStore: SessionStore? = nil) {
        if let api, let libraryStore, let sessionStore {
            activeAPI = api
            activeLibraryStore = libraryStore
            activeSessionStore = sessionStore
            let store = DynamicFollowingListStore(
                api: api, libraryStore: libraryStore, sessionStore: sessionStore)
            followingListStore = store
            observeFollowingListStore(store)
            _ = selectionState.resetForAccount(
                accountIdentityKey: sessionStore.accountCacheIdentityKey(
                    for: .dynamicFeed, multiAccountEnabled: libraryStore.multiAccountEnabled))
            observe(DynamicViewModel(api: api, libraryStore: libraryStore, sessionStore: sessionStore))
        }
    }
    func configure(api: BiliAPIClient, libraryStore: LibraryStore, sessionStore: SessionStore) {
        activeAPI = api
        activeLibraryStore = libraryStore
        activeSessionStore = sessionStore
        if followingListStore == nil {
            let store = DynamicFollowingListStore(
                api: api, libraryStore: libraryStore, sessionStore: sessionStore)
            followingListStore = store
            observeFollowingListStore(store)
        }
        if viewModel == nil {
            _ = selectionState.resetForAccount(
                accountIdentityKey: sessionStore.accountCacheIdentityKey(
                    for: .dynamicFeed, multiAccountEnabled: libraryStore.multiAccountEnabled))
            observe(DynamicViewModel(api: api, libraryStore: libraryStore, sessionStore: sessionStore))
        }
    }
    func reconfigure(api: BiliAPIClient, libraryStore: LibraryStore, sessionStore: SessionStore) {
        let previousAccountKey = selectionState.accountIdentityKey
        let nextAccountKey = sessionStore.accountCacheIdentityKey(
            for: .dynamicFeed, multiAccountEnabled: libraryStore.multiAccountEnabled)
        authorPrefetchController.resetForAccountChange(previousAccountIdentityKey: previousAccountKey)
        if !previousAccountKey.isEmpty, previousAccountKey != nextAccountKey {
            Task { await DynamicFeedWarmCache.shared.clear(forIdentityKey: previousAccountKey) }
        }
        activeAPI = api
        activeLibraryStore = libraryStore
        activeSessionStore = sessionStore
        snapshotRefreshTask?.cancel()
        snapshotRefreshTask = nil
        cancellable = nil
        viewModel = nil
        lastSnapshot = nil
        viewModels.values.forEach { $0.invalidateAccount() }
        viewModels.removeAll()
        recentHostMIDs = []
        recentPagerHostMIDs = []
        if let followingListStore {
            followingListStore.reconfigure(api: api, libraryStore: libraryStore, sessionStore: sessionStore)
            observeFollowingListStore(followingListStore)
        } else {
            let store = DynamicFollowingListStore(
                api: api, libraryStore: libraryStore, sessionStore: sessionStore)
            followingListStore = store
            observeFollowingListStore(store)
        }
        _ = selectionState.resetForAccount(
            accountIdentityKey: sessionStore.accountCacheIdentityKey(
                for: .dynamicFeed, multiAccountEnabled: libraryStore.multiAccountEnabled))
        observe(DynamicViewModel(api: api, libraryStore: libraryStore, sessionStore: sessionStore))
    }
    private func observeFollowingListStore(_ store: DynamicFollowingListStore) {
        followingEntriesCancellable = store.$entries
            .map { $0.map(\.mid) }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
    }
    /// Non-destructive lookup/creation for pager pages so mounting or preparing a neighbor kind
    /// does not cancel in-flight requests on the currently active page.
    func viewModel(
        for kind: DynamicFeedKind, hostMID: Int? = nil, api: BiliAPIClient, libraryStore: LibraryStore,
        sessionStore: SessionStore
    ) -> DynamicViewModel {
        let query = DynamicFeedQuery(kind: kind, hostMID: hostMID)
        if let existing = viewModels[query] { return existing }
        let model = DynamicViewModel(
            api: api, libraryStore: libraryStore, sessionStore: sessionStore, feedKind: kind, hostMID: query.hostMID)
        viewModels[query] = model
        return model
    }
    func recordPagerHostMID(_ mid: Int) {
        guard mid > 0 else { return }
        recentPagerHostMIDs.removeAll { $0 == mid }
        recentPagerHostMIDs.append(mid)
        while recentPagerHostMIDs.count > Self.maxRecentPagerHostMIDs {
            let evictedMID = recentPagerHostMIDs.removeFirst()
            guard !recentHostMIDs.contains(evictedMID), viewModel?.query.hostMID != evictedMID else { continue }
            let evictedKeys = viewModels.keys.filter { $0.hostMID == evictedMID }
            for key in evictedKeys {
                viewModels.removeValue(forKey: key)?.invalidateAccount()
            }
        }
    }
    func selectFeed(
        _ kind: DynamicFeedKind, hostMID: Int? = nil, api: BiliAPIClient, libraryStore: LibraryStore,
        sessionStore: SessionStore
    ) {
        let query = DynamicFeedQuery(kind: kind, hostMID: hostMID)
        if let resolvedHostMID = query.hostMID {
            followingListStore?.markUploaderReadOnTap(mid: resolvedHostMID)
        }
        guard kind != .up || query.hostMID != nil, viewModel?.query != query else { return }
        let target: DynamicFeedSelectionTarget =
            if let resolvedHostMID = query.hostMID {
                .uploader(mid: resolvedHostMID)
            } else {
                switch kind {
                case .all: .all
                case .up: .uploader(mid: 0)
                case .video, .pgc, .article: .category(kind.rawValue)
                }
            }
        guard selectionState.select(target) != nil else { return }
        activeAPI = api
        activeLibraryStore = libraryStore
        activeSessionStore = sessionStore
        authorPrefetchController.noteSelection(
            kind: kind, hostMID: query.hostMID, entries: followingListStore?.entries ?? [])
        viewModel?.cancelInFlightRequests()
        snapshotRefreshTask?.cancel()
        snapshotRefreshTask = nil
        cancellable = nil
        let model =
            viewModels[query]
            ?? DynamicViewModel(
                api: api, libraryStore: libraryStore, sessionStore: sessionStore, feedKind: kind, hostMID: query.hostMID)
        observe(model)
        if let resolvedHostMID = query.hostMID {
            recordRecentHostMID(resolvedHostMID)
            scheduleAdjacentAuthorPrefetchIfEligible(for: model)
        }
    }
    private func recordRecentHostMID(_ mid: Int) {
        recentHostMIDs.removeAll { $0 == mid }
        recentHostMIDs.append(mid)
        while recentHostMIDs.count > 3 {
            let evictedMID = recentHostMIDs.removeFirst()
            let evictedKeys = viewModels.keys.filter { $0.hostMID == evictedMID }
            for key in evictedKeys {
                viewModels.removeValue(forKey: key)?.invalidateAccount()
            }
        }
    }
    func cancelAdjacentAuthorPrefetch() {
        authorPrefetchController.cancel(keepingHostMID: nil)
    }
    private func scheduleAdjacentAuthorPrefetchIfEligible(for model: DynamicViewModel) {
        guard model === viewModel,
            let api = activeAPI,
            let libraryStore = activeLibraryStore,
            let sessionStore = activeSessionStore
        else { return }
        if model.isRefreshing {
            authorPrefetchController.cancel(keepingHostMID: model.query.hostMID)
            return
        }
        let authSnapshot = api.dynamicFeedAuthSnapshot()
        guard authSnapshot.isLoggedIn else {
            authorPrefetchController.cancel(keepingHostMID: nil)
            return
        }
        let accountKey = authSnapshot.identityKey
        let loadedUPMIDs = Set(
            viewModels.compactMap { query, vm -> Int? in
                guard let mid = query.hostMID, mid > 0, query.kind == .up || query.kind == .all,
                    vm.state == .loaded, !vm.items.isEmpty
                else { return nil }
                return mid
            })
        authorPrefetchController.scheduleIfEligible(
            isLoggedIn: authSnapshot.isLoggedIn,
            accountIdentityKey: accountKey,
            feedKind: model.feedKind,
            hostMID: model.query.hostMID,
            isCurrentFirstPageLoaded: model.state == .loaded,
            isRefreshing: model.isRefreshing,
            entries: followingListStore?.entries ?? [],
            excludingMIDs: loadedUPMIDs,
            api: api)
    }
    private func observe(_ viewModel: DynamicViewModel) {
        viewModels[viewModel.query] = viewModel
        self.viewModel = viewModel
        lastSnapshot = DynamicRenderSnapshot(viewModel)
        cancellable = viewModel.objectWillChange.sink { [weak self] _ in self?.scheduleSnapshotRefresh(for: viewModel) }
    }
    private func scheduleSnapshotRefresh(for viewModel: DynamicViewModel) {
        guard snapshotRefreshTask == nil else { return }
        snapshotRefreshTask = Task { @MainActor [weak self, weak viewModel] in
            try? await Task.sleep(nanoseconds: 16_000_000)
            guard let self, let viewModel, !Task.isCancelled else { return }
            self.snapshotRefreshTask = nil
            let snapshot = DynamicRenderSnapshot(viewModel)
            guard snapshot != self.lastSnapshot else { return }
            self.lastSnapshot = snapshot
            self.objectWillChange.send()
            self.scheduleAdjacentAuthorPrefetchIfEligible(for: viewModel)
        }
    }
    deinit { snapshotRefreshTask?.cancel() }
}

private struct DynamicRenderSnapshot: Equatable {
    let state: LoadingState
    let hasMoreItems: Bool
    let topUploaderStripRevision: Int
    let isTopUploaderStripLoading: Bool
    let itemCount: Int
    let firstItemID, lastItemID: String?
    let itemsRevision: Int
    init(_ viewModel: DynamicViewModel) {
        state = viewModel.state
        hasMoreItems = viewModel.hasMoreItems
        topUploaderStripRevision = viewModel.topUploaderStripRevision
        isTopUploaderStripLoading = viewModel.isTopUploaderStripLoading
        itemCount = viewModel.items.count
        firstItemID = viewModel.items.first?.id
        lastItemID = viewModel.items.last?.id
        itemsRevision = viewModel.itemsRevision
    }
}
