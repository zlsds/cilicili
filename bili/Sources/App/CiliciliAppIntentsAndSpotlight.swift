import AppIntents
import CoreSpotlight
import Foundation
import UniformTypeIdentifiers

extension Notification.Name {
    static let ciliciliAppIntentNavigation = Notification.Name("cc.bili.appIntentNavigation")
}

nonisolated enum CiliciliAppIntentDestination: String, Sendable, CaseIterable {
    case search
    case watchLater
    case dynamics

    static let userInfoKey = "destination"

    static func from(notification: Notification) -> CiliciliAppIntentDestination? {
        if let destination = notification.userInfo?[userInfoKey] as? CiliciliAppIntentDestination {
            return destination
        }
        guard let rawValue = notification.userInfo?[userInfoKey] as? String else { return nil }
        return CiliciliAppIntentDestination(rawValue: rawValue)
    }

    @MainActor
    func postNavigationNotification() {
        NotificationCenter.default.post(
            name: .ciliciliAppIntentNavigation,
            object: nil,
            userInfo: [Self.userInfoKey: self])
    }
}

nonisolated struct OpenCiliciliSearchIntent: AppIntent {
    static let title: LocalizedStringResource = "在cilicili中搜索"
    static let description = IntentDescription("打开cilicili并进入搜索页面。")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        CiliciliAppIntentDestination.search.postNavigationNotification()
        return .result()
    }
}

nonisolated struct OpenCiliciliWatchLaterIntent: AppIntent {
    static let title: LocalizedStringResource = "打开cilicili稍后再看"
    static let description = IntentDescription("打开cilicili并跳转到稍后再看列表。")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        CiliciliAppIntentDestination.watchLater.postNavigationNotification()
        return .result()
    }
}

nonisolated struct OpenCiliciliDynamicsIntent: AppIntent {
    static let title: LocalizedStringResource = "查看cilicili动态"
    static let description = IntentDescription("打开cilicili并切换到动态标签页。")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        CiliciliAppIntentDestination.dynamics.postNavigationNotification()
        return .result()
    }
}

nonisolated struct CiliciliAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: OpenCiliciliSearchIntent(),
            phrases: [
                "在\(.applicationName)中搜索",
                "Search in \(.applicationName)",
            ],
            shortTitle: "搜索",
            systemImageName: "magnifyingglass")
        AppShortcut(
            intent: OpenCiliciliWatchLaterIntent(),
            phrases: [
                "打开\(.applicationName)稍后再看",
                "Open \(.applicationName) Watch Later",
            ],
            shortTitle: "稍后再看",
            systemImageName: "clock")
        AppShortcut(
            intent: OpenCiliciliDynamicsIntent(),
            phrases: [
                "查看\(.applicationName)动态",
                "Open \(.applicationName) Dynamics",
            ],
            shortTitle: "动态",
            systemImageName: "bell")
    }
}

actor CiliciliSpotlightIndexer {
    nonisolated static let shared = CiliciliSpotlightIndexer()
    nonisolated static let domainIdentifier = "cc.bili.video"
    nonisolated static let identifierPrefix = "bvid:"

    private let index: CSSearchableIndex

    init(index: CSSearchableIndex = .default()) {
        self.index = index
    }

    nonisolated static func uniqueIdentifier(for bvid: String) -> String {
        "\(identifierPrefix)\(bvid.trimmingCharacters(in: .whitespacesAndNewlines))"
    }

    nonisolated static func bvid(fromUniqueIdentifier identifier: String) -> String? {
        guard identifier.hasPrefix(identifierPrefix) else { return nil }
        let value = String(identifier.dropFirst(identifierPrefix.count))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    nonisolated static func bvid(from userActivity: NSUserActivity) -> String? {
        guard userActivity.activityType == CSSearchableItemActionType,
            let identifier = userActivity.userInfo?[CSSearchableItemActivityIdentifier] as? String
        else { return nil }
        return bvid(fromUniqueIdentifier: identifier)
    }

    func indexVideo(
        bvid: String,
        title: String,
        author: String,
        durationSeconds: Int
    ) async throws {
        let normalizedBVID = bvid.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedAuthor = author.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedBVID.isEmpty, !normalizedTitle.isEmpty else { return }

        let attributeSet = CSSearchableItemAttributeSet(contentType: .audiovisualContent)
        attributeSet.title = normalizedTitle
        attributeSet.contentDescription = normalizedAuthor
        attributeSet.artist = normalizedAuthor
        attributeSet.creator = normalizedAuthor
        attributeSet.keywords = [normalizedTitle, normalizedAuthor, normalizedBVID].filter { !$0.isEmpty }
        if durationSeconds > 0 { attributeSet.duration = NSNumber(value: durationSeconds) }

        let item = CSSearchableItem(
            uniqueIdentifier: Self.uniqueIdentifier(for: normalizedBVID),
            domainIdentifier: Self.domainIdentifier,
            attributeSet: attributeSet)
        try await index.indexSearchableItems([item])
    }

    func removeVideo(bvid: String) async throws {
        let normalizedBVID = bvid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedBVID.isEmpty else { return }
        try await index.deleteSearchableItems(withIdentifiers: [Self.uniqueIdentifier(for: normalizedBVID)])
    }

    func clearAll() async throws {
        try await index.deleteSearchableItems(withDomainIdentifiers: [Self.domainIdentifier])
    }
}
