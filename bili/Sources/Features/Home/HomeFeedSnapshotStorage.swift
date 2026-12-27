import Foundation

@MainActor struct HomeFeedSnapshotCoordinator {
    let libraryStore: LibraryStore
    let sessionStore: SessionStore
    let storage: any HomeFeedSnapshotStoring
    func context(mode: HomeFeedMode) -> HomeFeedSnapshotContext {
        HomeFeedSnapshotContext(
            mode: mode, guestModeEnabled: libraryStore.guestModeEnabled,
            recommendSource: mode == .recommend ? libraryStore.homeRecommendFeedSourcePreference : .web,
            accountIdentityKey: sessionStore.recommendCacheIdentityKey(guestModeEnabled: libraryStore.guestModeEnabled))
    }
    func load(mode: HomeFeedMode) async -> HomeFeedSnapshotRestore? {
        let requestedContext = context(mode: mode)
        let credentialVersion = sessionStore.playbackCredentialVersion
        let snapshot = await storage.load(context: requestedContext)
        guard !Task.isCancelled, credentialVersion == sessionStore.playbackCredentialVersion,
            requestedContext == context(mode: mode)
        else { return nil }
        return snapshot
    }
    func loadForColdStart(mode: HomeFeedMode) async -> HomeFeedColdStartRestore? {
        let requestedContext = context(mode: mode)
        let credentialVersion = sessionStore.playbackCredentialVersion
        let restored = await storage.loadForColdStart(context: requestedContext)
        guard !Task.isCancelled, credentialVersion == sessionStore.playbackCredentialVersion,
            requestedContext == context(mode: mode)
        else { return nil }
        return restored
    }
    func save(videos: [VideoItem], mode: HomeFeedMode, lastSeenMarkerIndex: Int? = nil) {
        storage.save(videos: videos, context: context(mode: mode), lastSeenMarkerIndex: lastSeenMarkerIndex)
    }
    func saveNextLaunchStandby(videos: [VideoItem], mode: HomeFeedMode) {
        storage.saveNextLaunchStandby(videos: videos, context: context(mode: mode))
    }
    func clearNextLaunchStandby(mode: HomeFeedMode) {
        storage.clearNextLaunchStandby(context: context(mode: mode))
    }
}
