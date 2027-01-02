import SwiftUI
import UIKit

enum OfflineCacheFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case completed = "已缓存"
    case active = "下载中"

    var id: String { rawValue }
}

struct OfflineCacheManagementView: View {
    private struct StorageRefreshKey: Equatable {
        let entryCount: Int
        let completedIDs: [String]
        let failedCount: Int
        let pausedCount: Int
        let clearRevision: Int
    }

    @ObservedObject private var store = OfflineVideoCacheStore.shared
    @ObservedObject private var manager = OfflineVideoDownloadManager.shared
    @EnvironmentObject private var dependencies: AppDependencies
    @Environment(\.openOfflineVideoRouteAction) private var openOfflineVideoRouteAction
    @Environment(\.appThemeTintColor) private var appTintColor
    @Environment(\.displayScale) private var displayScale
    @Environment(\.isEmbeddedMineRoot) private var isEmbeddedMineRoot

    @State private var selectedFilter: OfflineCacheFilter = .all
    @State private var expandedGroupBVIDs: Set<String> = []
    @State private var showsClearConfirmation = false
    @State private var cachedTotalStorageBytes: Int64 = 0
    @State private var clearRevision = 0

    private var activeEntries: [OfflineVideoEntry] {
        store.entries
            .filter { $0.status != .completed }
            .sorted { lhs, rhs in
                if lhs.status.isActive != rhs.status.isActive { return lhs.status.isActive }
                return lhs.updatedAt > rhs.updatedAt
            }
    }

    private var completedGroups: [OfflineVideoGroup] {
        store.groupedCompletedEntries()
    }

    private var storageRefreshKey: StorageRefreshKey {
        var completedIDs: [String] = []
        var failedCount = 0
        var pausedCount = 0
        for entry in store.entries {
            switch entry.status {
            case .completed: completedIDs.append(entry.id)
            case .failed: failedCount += 1
            case .paused: pausedCount += 1
            case .queued, .downloading: break
            }
        }
        return StorageRefreshKey(
            entryCount: store.entries.count,
            completedIDs: completedIDs,
            failedCount: failedCount,
            pausedCount: pausedCount,
            clearRevision: clearRevision
        )
    }

    var body: some View {
        let activeEntries = self.activeEntries
        let completedGroups = self.completedGroups
        let completedCount = completedGroups.reduce(0) { $0 + $1.entries.count }
        let activeInProgressCount = activeEntries.reduce(0) { $0 + ($1.status.isActive ? 1 : 0) }
        let showsActiveSection = (selectedFilter == .all || selectedFilter == .active) && !activeEntries.isEmpty
        let showsCompletedSection = (selectedFilter == .all || selectedFilter == .completed) && !completedGroups.isEmpty

        List {
            summaryHeaderSection(completedCount: completedCount, activeInProgressCount: activeInProgressCount)
            filterBarSection

            if showsActiveSection {
                Section("下载队列（\(activeEntries.count)）") {
                    ForEach(activeEntries) { entry in
                        activeDownloadRow(entry)
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    manager.cancel(id: entry.id)
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                    }
                }
            }

            if showsCompletedSection {
                Section("已缓存视频（\(completedCount)）") {
                    ForEach(completedGroups) { group in
                        if group.isMultiPart {
                            multiPartGroupRow(group)
                        } else if let entry = group.primaryEntry {
                            completedEntryRow(entry, isIndented: false)
                                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                    Button(role: .destructive) {
                                        manager.delete(ids: [entry.id])
                                    } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                }
                        }
                    }
                }
            }

            if !showsActiveSection && !showsCompletedSection {
                Section {
                    emptyStateView
                        .listRowBackground(Color.clear)
                }
            }
        }
        .listStyle(.insetGrouped)
        .standardPageHorizontalContentMargins()
        .contentMargins(.top, isEmbeddedMineRoot ? 0 : nil, for: .scrollContent)
        .nativeTopScrollEdgeEffect(hidesRootNavigationTitle: false)
        .oledPureBlackBackground()
        .navigationTitle(isEmbeddedMineRoot ? "" : "离线缓存")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: storageRefreshKey) {
            let bytes = await store.totalStorageBytesAsync()
            guard !Task.isCancelled else { return }
            cachedTotalStorageBytes = bytes
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("清空全部", role: .destructive) {
                    showsClearConfirmation = true
                }
                .disabled(store.entries.isEmpty && cachedTotalStorageBytes == 0)
            }
        }
        .confirmationDialog(
            "确认清空全部离线缓存？",
            isPresented: $showsClearConfirmation,
            titleVisibility: .visible
        ) {
            Button("清空全部（\(OfflineVideoCacheStore.formatByteCount(cachedTotalStorageBytes))）", role: .destructive) {
                Haptics.medium()
                manager.clearAll()
                OfflineLocalCoverThumbnailCache.shared.removeAll()
                clearRevision &+= 1
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将移除所有已缓存视频、封面、弹幕与未完成的下载任务。")
        }
    }

    private func summaryHeaderSection(completedCount: Int, activeInProgressCount: Int) -> some View {
        Section {
            HStack(spacing: 14) {
                Image(systemName: "internaldrive.fill")
                    .font(.title2)
                    .foregroundStyle(appTintColor)
                    .frame(width: 44, height: 44)
                    .background(appTintColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    Text("已占用 \(OfflineVideoCacheStore.formatByteCount(cachedTotalStorageBytes))")
                        .font(.headline.monospacedDigit())
                    Text("已缓存 \(completedCount) 个 · 进行中 \(activeInProgressCount) 个")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 0)
            }
            .padding(.vertical, 4)
        }
    }

    private var filterBarSection: some View {
        Section {
            HStack(spacing: 8) {
                ForEach(OfflineCacheFilter.allCases) { filter in
                    let isSelected = selectedFilter == filter
                    Button {
                        Haptics.light()
                        selectedFilter = filter
                    } label: {
                        Text(filter.rawValue)
                            .font(.subheadline.weight(isSelected ? .semibold : .regular))
                            .foregroundStyle(isSelected ? Color.white : Color.primary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(
                                isSelected ? appTintColor : Color(uiColor: .tertiarySystemFill),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 2)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
        }
    }

    private func activeDownloadRow(_ entry: OfflineVideoEntry) -> some View {
        let progress = store.progressByID[entry.id] ?? entry.progressFraction
        let percent = Int((min(max(progress, 0), 1) * 100).rounded())
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.title)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(2)
                    Text(entry.displaySubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                statusTag(for: entry.status)
            }

            ProgressView(value: min(max(progress, 0), 1))
                .tint(entry.status == .failed ? .red : (entry.status == .paused ? .orange : appTintColor))

            HStack(spacing: 10) {
                Text(progressDescription(for: entry, percent: percent))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer(minLength: 8)

                actionControls(for: entry)
            }

            if let errorMessage = entry.errorMessage, entry.status == .failed {
                Text(errorMessage)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func actionControls(for entry: OfflineVideoEntry) -> some View {
        HStack(spacing: 12) {
            switch entry.status {
            case .downloading, .queued:
                Button {
                    Haptics.light()
                    manager.pause(id: entry.id)
                } label: {
                    Image(systemName: "pause.circle.fill")
                        .font(.title3)
                        .foregroundStyle(appTintColor)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("暂停")
            case .paused:
                Button {
                    Haptics.light()
                    manager.resume(id: entry.id, api: dependencies.api)
                } label: {
                    Image(systemName: "play.circle.fill")
                        .font(.title3)
                        .foregroundStyle(appTintColor)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("继续下载")
            case .failed:
                Button {
                    Haptics.light()
                    manager.retry(id: entry.id, api: dependencies.api)
                } label: {
                    Image(systemName: "arrow.clockwise.circle.fill")
                        .font(.title3)
                        .foregroundStyle(appTintColor)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("重试")
            case .completed:
                EmptyView()
            }

            Button {
                Haptics.light()
                manager.cancel(id: entry.id)
            } label: {
                Image(systemName: "xmark.circle")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("取消并删除")
        }
    }

    @ViewBuilder
    private func multiPartGroupRow(_ group: OfflineVideoGroup) -> some View {
        let isExpanded = expandedGroupBVIDs.contains(group.bvid)
        let leadCoverURL = group.primaryEntry.flatMap { store.expectedCoverURL(for: $0) }
        Button {
            Haptics.light()
            if isExpanded {
                expandedGroupBVIDs.remove(group.bvid)
            } else {
                expandedGroupBVIDs.insert(group.bvid)
            }
        } label: {
            HStack(spacing: 12) {
                localCoverThumbnail(url: leadCoverURL)
                VStack(alignment: .leading, spacing: 4) {
                    Text(group.title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    HStack(spacing: 6) {
                        badgePill(text: "\(group.entries.count) P", color: appTintColor)
                        if !group.qualitySummary.isEmpty {
                            badgePill(text: group.qualitySummary, color: .secondary)
                        }
                        if group.hasDanmaku {
                            badgePill(text: "弹幕", color: .green)
                        }
                    }
                    Text("\(group.uploaderName ?? group.bvid) · \(OfflineVideoCacheStore.formatByteCount(group.totalBytes))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button(role: .destructive) {
                manager.delete(ids: Set(group.entries.map(\.id)))
            } label: {
                Label("删除全部", systemImage: "trash")
            }
        }

        if isExpanded {
            ForEach(group.entries) { entry in
                completedEntryRow(entry, isIndented: true)
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        Button(role: .destructive) {
                            manager.delete(ids: [entry.id])
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
            }
        }
    }

    private func completedEntryRow(_ entry: OfflineVideoEntry, isIndented: Bool) -> some View {
        let coverURL = store.expectedCoverURL(for: entry)
        return Button {
            Haptics.light()
            openOfflineVideo(entry)
        } label: {
            HStack(spacing: 12) {
                if isIndented {
                    Image(systemName: "play.circle")
                        .font(.title3)
                        .foregroundStyle(appTintColor)
                        .frame(width: 32, height: 32)
                        .padding(.leading, 8)
                } else {
                    localCoverThumbnail(url: coverURL)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(isIndented ? entry.displaySubtitle : entry.title)
                        .font(.subheadline.weight(isIndented ? .regular : .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(2)

                    HStack(spacing: 6) {
                        badgePill(text: entry.qualityLabel, color: appTintColor)
                        if entry.hasDanmaku {
                            badgePill(text: "弹幕", color: .green)
                        }
                        if let duration = entry.durationSeconds, duration > 0 {
                            Text(BiliFormatters.duration(duration))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }

                    Text("\(isIndented ? "" : "\(entry.uploaderName ?? entry.bvid) · ")\(OfflineVideoCacheStore.formatByteCount(entry.totalBytes))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)
            }
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func localCoverThumbnail(url: URL?) -> some View {
        OfflineLocalCoverThumbnailView(url: url, displayScale: displayScale)
    }

    private func statusTag(for status: OfflineCacheStatus) -> some View {
        let color: Color = {
            switch status {
            case .completed: .green
            case .downloading, .queued: appTintColor
            case .paused: .orange
            case .failed: .red
            }
        }()
        return Text(status.displayTitle)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(color.opacity(0.14), in: Capsule())
    }

    private func badgePill(text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(color.opacity(0.12), in: Capsule())
    }

    private func progressDescription(for entry: OfflineVideoEntry, percent: Int) -> String {
        let done = OfflineVideoCacheStore.formatByteCount(entry.downloadedBytes)
        if let expected = entry.expectedTotalBytes, expected > 0 {
            return "\(done) / \(OfflineVideoCacheStore.formatByteCount(expected)) · \(percent)%"
        }
        return "\(done) · \(percent)%"
    }

    private var emptyStateView: some View {
        let title: String
        let description: String
        let symbol: String
        switch selectedFilter {
        case .all:
            title = "暂无离线缓存"
            description = "在视频详情页的「更多」菜单中选择「离线缓存」，即可在无网络时观看。"
            symbol = "arrow.down.circle"
        case .completed:
            title = "暂无已缓存视频"
            description = "缓存完成的视频会显示在这里。"
            symbol = "checkmark.circle"
        case .active:
            title = "暂无下载任务"
            description = "当前没有正在下载、排队或失败的任务。"
            symbol = "tray"
        }
        return ContentUnavailableView(title, systemImage: symbol, description: Text(description))
            .frame(maxWidth: .infinity, minHeight: 220)
    }

    private func openOfflineVideo(_ entry: OfflineVideoEntry) {
        let coverURL = store.localCoverURL(for: entry)
        let siblings = store.siblingPages(for: entry.bvid)
        let item = entry.toVideoItem(coverFileURL: coverURL, siblingPages: siblings.isEmpty ? nil : siblings)
        // Pass the selected completed download, not a general VOD route.
        openOfflineVideoRouteAction?(item,entry.cid)
    }
}

@MainActor
private final class OfflineLocalCoverThumbnailCache {
    static let shared = OfflineLocalCoverThumbnailCache()
    private let cache = NSCache<NSString, UIImage>()

    private init() {
        cache.countLimit = 240
        cache.totalCostLimit = 32 * 1024 * 1024
    }

    func image(forKey key: String) -> UIImage? {
        cache.object(forKey: key as NSString)
    }

    func store(_ image: UIImage, forKey key: String) {
        let pixelCost: Int
        if let cgImage = image.cgImage {
            pixelCost = cgImage.bytesPerRow * cgImage.height
        } else {
            let scale = max(1, image.scale)
            pixelCost = Int(image.size.width * scale * image.size.height * scale * 4)
        }
        cache.setObject(image, forKey: key as NSString, cost: max(1, pixelCost))
    }

    func removeAll() {
        cache.removeAllObjects()
    }
}

private struct OfflineLocalCoverThumbnailView: View {
    let url: URL?
    let displayScale: CGFloat

    @State private var image: UIImage?
    @State private var loadedKey: String?

    private var requestKey: String? {
        guard let url else { return nil }
        return "\(url.path)@\(Int(max(1, displayScale).rounded()))"
    }

    var body: some View {
        let resolvedImage: UIImage? = {
            guard let requestKey else { return nil }
            if loadedKey == requestKey, let image { return image }
            return OfflineLocalCoverThumbnailCache.shared.image(forKey: requestKey)
        }()

        Group {
            if let resolvedImage {
                Image(uiImage: resolvedImage)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    Color(uiColor: .tertiarySystemFill)
                    Image(systemName: "film")
                        .font(.headline)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: 96, height: 54)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .task(id: requestKey) {
            guard let url, let requestKey else {
                image = nil
                loadedKey = nil
                return
            }
            if let cached = OfflineLocalCoverThumbnailCache.shared.image(forKey: requestKey) {
                image = cached
                loadedKey = requestKey
                return
            }
            let decoded = await RemoteImageDecodePool.readAndDecodeFromDisk(
                fileURL: url,
                scale: max(1, displayScale),
                targetPixelSize: 288,
                priority: .visible
            )
            guard !Task.isCancelled else { return }
            if let decodedImage = decoded?.image {
                OfflineLocalCoverThumbnailCache.shared.store(decodedImage, forKey: requestKey)
                image = decodedImage
                loadedKey = requestKey
            } else {
                image = nil
                loadedKey = requestKey
            }
        }
    }
}
