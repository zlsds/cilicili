import Foundation

/// Desktop has an image response cache, bounded metadata and home snapshots.
/// Its API URLSession uses no URLCache; the native relay has no persistent media
/// cache. Unobserved decoded objects/MPV buffers are never counted as file bytes.
nonisolated enum MacResourceCacheCategory: CaseIterable, Sendable {
    case images, playbackMetadata, recommendationSnapshots, all
}
nonisolated struct MacResourceCacheSummary: Sendable {
    let imageMemoryBytes, imageDiskBytes, recommendationSnapshotBytes, recommendationSnapshotCount: Int
    let readyStartupCount, pendingStartupCount, relatedReadyCount: Int
    let preloadTelemetry: MacPreloadTelemetrySnapshot
    let qualifiedTapCache: StartupQualifiedCacheOutcomes
    var managedBytes: Int { breakdown.totalBytes }
    var breakdown: ResourceCacheCategoryBreakdown {
        .init(imageBytes: imageMemoryBytes + imageDiskBytes, videoBytes: 0, otherBytes: recommendationSnapshotBytes)
    }
}
@MainActor enum MacResourceCacheCenter {
    private static var initialCheckScheduled = false
    static func scheduleInitialLimitCheck() {
        guard !initialCheckScheduled else { return }
        initialCheckScheduled = true
        Task(priority: .utility) {
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            await HomeFeedSnapshotStorage.shared.enforceDesktopConfiguredLimit()
        }
    }
    static func summary() async -> MacResourceCacheSummary {
        let metadata = await DesktopCatalog.shared.resourceMetadataCacheCounts()
        let snapshots = await HomeFeedSnapshotStorage.shared.cacheUsage()
        let images = MacPublicImageStore.cacheUsage()
        return .init(imageMemoryBytes: images.memoryBytes, imageDiskBytes: images.diskBytes,
            recommendationSnapshotBytes: snapshots.bytes, recommendationSnapshotCount: snapshots.count,
            readyStartupCount: metadata.ready, pendingStartupCount: metadata.pending, relatedReadyCount: metadata.related,
            preloadTelemetry: MacPreloadTelemetry.shared.snapshot(),
            qualifiedTapCache: StartupTapMeasurementLedger.shared.cacheOutcomeSnapshot())
    }
    @discardableResult static func enforceConfiguredLimit() async -> MacResourceCacheSummary {
        // The actual owner serializes this operation with saves and reads the
        // current limit; image URLCache's capacity is reserved during trimming.
        await HomeFeedSnapshotStorage.shared.enforceDesktopConfiguredLimit()
        return await summary()
    }
    @discardableResult static func clear(_ category: MacResourceCacheCategory) async -> MacResourceCacheSummary {
        switch category {
        case .all:
            MacPublicImageStore.clearCache()
            await DesktopCatalog.shared.clearResourceMetadataCaches()
            _ = await HomeFeedSnapshotStorage.shared.clearManagedSnapshots()
        case .images: MacPublicImageStore.clearCache()
        case .playbackMetadata: await DesktopCatalog.shared.clearResourceMetadataCaches()
        case .recommendationSnapshots: _ = await HomeFeedSnapshotStorage.shared.clearManagedSnapshots()
        }
        return await summary()
    }
}
