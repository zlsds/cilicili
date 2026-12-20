import SwiftUI

struct OfflineCacheSelectionSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appThemeTintColor) private var appTintColor
    @ObservedObject private var store = OfflineVideoCacheStore.shared
    @ObservedObject private var manager = OfflineVideoDownloadManager.shared

    let video: VideoItem
    let currentCID: Int?
    let playVariants: [PlayVariant]
    let currentVariant: PlayVariant?
    let currentPlayURLData: PlayURLData?
    let api: BiliAPIClient?
    var onStarted: ((Int) -> Void)? = nil

    @State private var selectedQuality: Int
    @State private var selectedCIDs: Set<Int>
    @State private var includeExtras = true
    @State private var isEnqueueing = false
    @State private var errorMessage: String?

    init(
        video: VideoItem,
        currentCID: Int?,
        playVariants: [PlayVariant],
        currentVariant: PlayVariant?,
        currentPlayURLData: PlayURLData?,
        api: BiliAPIClient?,
        onStarted: ((Int) -> Void)? = nil
    ) {
        self.video = video
        self.currentCID = currentCID
        self.playVariants = playVariants
        self.currentVariant = currentVariant
        self.currentPlayURLData = currentPlayURLData
        self.api = api
        self.onStarted = onStarted

        let initialQuality = currentVariant?.quality
            ?? playVariants.first(where: { $0.isPlayable && $0.videoURL?.isFileURL != true })?.quality
            ?? playVariants.first?.quality
            ?? 80
        _selectedQuality = State(initialValue: initialQuality)

        let defaultCID = currentCID ?? video.cid ?? video.pages?.first?.cid
        if let defaultCID {
            _selectedCIDs = State(initialValue: [defaultCID])
        } else {
            _selectedCIDs = State(initialValue: [])
        }
    }

    private var pages: [VideoPage] {
        if let pages = video.pages, !pages.isEmpty {
            return pages
        }
        guard let fallbackCID = currentCID ?? video.cid else { return [] }
        return [
            VideoPage(
                cid: fallbackCID,
                page: 1,
                part: nil,
                duration: video.duration,
                dimension: video.dimension)
        ]
    }

    private var availableOnlineVariants: [PlayVariant] {
        let online = playVariants.filter { $0.isPlayable && $0.videoURL?.isFileURL != true }
        var seenQualities = Set<Int>()
        return online
            .sorted {
                if $0.quality != $1.quality { return $0.quality > $1.quality }
                return ($0.bandwidth ?? 0) > ($1.bandwidth ?? 0)
            }
            .filter { seenQualities.insert($0.quality).inserted }
    }

    private var selectableCIDs: Set<Int> {
        Set(pages.map(\.cid).filter { cid in
            guard let existing = store.entry(bvid: video.bvid, cid: cid) else { return true }
            return existing.status != .completed
        })
    }

    private var chosenCIDsCount: Int {
        selectedCIDs.intersection(selectableCIDs).count
    }

    private var isMultiPart: Bool {
        pages.count > 1
    }

    private var canStartCaching: Bool {
        !isEnqueueing && chosenCIDsCount > 0 && (availableOnlineVariants.isEmpty == false || api != nil)
    }

    var body: some View {
        NavigationStack {
            List {
                videoHeaderSection
                qualitySection
                extrasSection
                partsSection
                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .oledPureBlackBackground()
            .navigationTitle("离线缓存")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                        .disabled(isEnqueueing)
                }
                if isMultiPart && !selectableCIDs.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("缓存全部") {
                            selectedCIDs = selectableCIDs
                            startCaching()
                        }
                        .disabled(isEnqueueing)
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                bottomActionBar
            }
        }
    }

    private var videoHeaderSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text(video.title)
                    .font(.headline)
                    .lineLimit(2)
                if let owner = video.owner?.name, !owner.isEmpty {
                    Text(owner)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private var qualitySection: some View {
        Section("选择画质") {
            if availableOnlineVariants.isEmpty {
                HStack {
                    Text(BiliVideoQuality.title(for: selectedQuality))
                        .font(.subheadline)
                    Spacer()
                    Text("将在线获取")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(availableOnlineVariants) { variant in
                    let isSelected = variant.quality == selectedQuality
                    Button {
                        Haptics.light()
                        selectedQuality = variant.quality
                    } label: {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(BiliVideoQuality.title(for: variant.quality))
                                        .font(.subheadline.weight(isSelected ? .semibold : .regular))
                                        .foregroundStyle(.primary)
                                    if let badge = variant.qualityBadge {
                                        Text(badge)
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(appTintColor)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1.5)
                                            .background(appTintColor.opacity(0.14), in: Capsule())
                                    }
                                }
                                if !variant.subtitle.isEmpty {
                                    Text(variant.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            Spacer()
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .font(.title3)
                                .foregroundStyle(isSelected ? appTintColor : Color.secondary.opacity(0.45))
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var extrasSection: some View {
        Section {
            Toggle(isOn: $includeExtras) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("同时缓存封面与弹幕")
                        .font(.subheadline)
                    Text("缓存完成后自动后台下载，失败不影响视频播放")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .tint(appTintColor)
        }
    }

    private var partsSection: some View {
        Section {
            ForEach(Array(pages.enumerated()), id: \.element.cid) { index, page in
                let existing = store.entry(bvid: video.bvid, cid: page.cid)
                let isCompleted = existing?.status == .completed
                let isSelected = selectedCIDs.contains(page.cid) && !isCompleted
                let pageNumber = page.page ?? (index + 1)
                let partTitle = page.part?.trimmingCharacters(in: .whitespacesAndNewlines)

                Button {
                    guard !isCompleted else { return }
                    Haptics.light()
                    if selectedCIDs.contains(page.cid) {
                        selectedCIDs.remove(page.cid)
                    } else {
                        selectedCIDs.insert(page.cid)
                    }
                } label: {
                    HStack(spacing: 10) {
                        Image(
                            systemName: isCompleted
                                ? "checkmark.circle.fill"
                                : (isSelected ? "checkmark.circle.fill" : "circle")
                        )
                        .font(.title3)
                        .foregroundStyle(
                            isCompleted
                                ? Color.green
                                : (isSelected ? appTintColor : Color.secondary.opacity(0.45))
                        )

                        VStack(alignment: .leading, spacing: 2) {
                            Text(partTitle?.isEmpty == false ? "P\(pageNumber) · \(partTitle!)" : (isMultiPart ? "P\(pageNumber)" : video.title))
                                .font(.subheadline)
                                .foregroundStyle(isCompleted ? .secondary : .primary)
                                .lineLimit(2)
                            if let duration = page.duration, duration > 0 {
                                Text(BiliFormatters.duration(duration))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Spacer(minLength: 8)

                        if let existing {
                            statusBadge(for: existing)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isCompleted)
            }
        } header: {
            HStack {
                Text(isMultiPart ? "选择分 P（共 \(pages.count) P）" : "缓存内容")
                Spacer()
                if isMultiPart && !selectableCIDs.isEmpty {
                    let allSelected = selectableCIDs.isSubset(of: selectedCIDs)
                    Button(allSelected ? "全不选" : "全选") {
                        Haptics.light()
                        if allSelected {
                            selectedCIDs.subtract(selectableCIDs)
                        } else {
                            selectedCIDs.formUnion(selectableCIDs)
                        }
                    }
                    .font(.caption.weight(.medium))
                    .textCase(nil)
                }
            }
        }
    }

    @ViewBuilder
    private func statusBadge(for entry: OfflineVideoEntry) -> some View {
        let color: Color = {
            switch entry.status {
            case .completed: .green
            case .downloading, .queued: appTintColor
            case .paused: .orange
            case .failed: .red
            }
        }()
        Text(entry.status.displayTitle)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(color.opacity(0.14), in: Capsule())
    }

    private var bottomActionBar: some View {
        VStack(spacing: 0) {
            Divider().opacity(0.35)
            Button(action: startCaching) {
                HStack(spacing: 8) {
                    if isEnqueueing {
                        ProgressView()
                            .tint(.white)
                    } else {
                        Image(systemName: "arrow.down.circle.fill")
                    }
                    Text(primaryButtonTitle)
                        .font(.subheadline.weight(.semibold))
                }
                .frame(maxWidth: .infinity, minHeight: 46)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .tint(appTintColor)
            .disabled(!canStartCaching)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .background(.ultraThinMaterial)
    }

    private var primaryButtonTitle: String {
        if isEnqueueing { return "正在加入缓存队列…" }
        if chosenCIDsCount == 0 {
            return selectableCIDs.isEmpty ? "已全部缓存" : "请选择要缓存的分 P"
        }
        return chosenCIDsCount == 1 ? "开始缓存" : "开始缓存（\(chosenCIDsCount) 个分 P）"
    }

    private func startCaching() {
        let targets = pages.enumerated().filter { _, page in
            selectedCIDs.contains(page.cid) && selectableCIDs.contains(page.cid)
        }
        guard !targets.isEmpty else { return }

        isEnqueueing = true
        errorMessage = nil
        let targetQuality = selectedQuality
        let onlineVariants = availableOnlineVariants
        let currentPartCID = currentCID
        let currentPlayData = currentPlayURLData
        let extras = includeExtras
        let apiClient = api
        let videoSnapshot = video
        let totalPages = pages.count

        Task { @MainActor in
            var enqueuedCount = 0
            var firstError: String?

            for (index, page) in targets {
                let pageNumber = page.page ?? (index + 1)
                let isCurrentPart = (page.cid == currentPartCID)
                if isCurrentPart,
                   let directVariant = onlineVariants.first(where: { $0.quality == targetQuality })
                       ?? onlineVariants.first
                {
                    manager.enqueue(
                        video: videoSnapshot,
                        cid: page.cid,
                        partTitle: page.part,
                        pageIndex: pageNumber,
                        pageCount: totalPages,
                        playURLData: currentPlayData,
                        variant: directVariant,
                        includeExtras: extras,
                        api: apiClient)
                    enqueuedCount += 1
                    continue
                }

                guard let apiClient else {
                    firstError = firstError ?? "缺少网络接口，无法获取分 P 下载地址"
                    continue
                }
                do {
                    let fetched = try await apiClient.fetchPlayURL(
                        bvid: videoSnapshot.bvid,
                        cid: page.cid,
                        page: pageNumber > 1 ? pageNumber : nil,
                        preferredQuality: targetQuality)
                    let candidates = fetched.playVariants(
                        cdnPreference: .automatic,
                        codecPreference: .auto,
                        requiresHardwareDecode: false,
                        prefersBackupAudioURL: false)
                    guard let chosen = candidates.first(where: { $0.isPlayable && $0.quality == targetQuality })
                        ?? candidates.first(where: \.isPlayable)
                    else {
                        firstError = firstError ?? "P\(pageNumber) 暂无可缓存地址"
                        continue
                    }
                    manager.enqueue(
                        video: videoSnapshot,
                        cid: page.cid,
                        partTitle: page.part,
                        pageIndex: pageNumber,
                        pageCount: totalPages,
                        playURLData: fetched,
                        variant: chosen,
                        includeExtras: extras,
                        api: apiClient)
                    enqueuedCount += 1
                } catch {
                    firstError = firstError ?? error.localizedDescription
                }
            }

            isEnqueueing = false
            if enqueuedCount > 0 {
                Haptics.success()
                onStarted?(enqueuedCount)
                dismiss()
            } else {
                errorMessage = firstError ?? "无法加入缓存队列"
            }
        }
    }
}
