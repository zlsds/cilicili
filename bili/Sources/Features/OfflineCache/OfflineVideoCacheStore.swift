import Combine
import Foundation
import os

private nonisolated struct OfflineManifestPayload: Codable, Sendable {
    var version: Int = 1
    var entries: [OfflineVideoEntry]
}

private actor OfflineManifestWriter {
    private var latestGeneration: UInt64 = 0

    func write(
        entries: [OfflineVideoEntry],
        generation: UInt64,
        manifestURL: URL,
        backupURL: URL
    ) {
        guard generation >= latestGeneration else { return }
        latestGeneration = generation
        let fm = FileManager.default
        let dir = manifestURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(OfflineManifestPayload(entries: entries)) else { return }
        try? data.write(to: manifestURL, options: .atomic)
        try? data.write(to: backupURL, options: .atomic)
    }
}

@MainActor final class OfflineVideoCacheStore: ObservableObject {
    static let shared = OfflineVideoCacheStore()

    nonisolated static let manifestFileName = "manifest.json"
    nonisolated static let manifestBackupFileName = "manifest.backup.json"
    nonisolated static let videoFileName = "video.mp4"
    nonisolated static let audioFileName = "audio.m4a"
    nonisolated static let progressiveMovieFileName = "movie.mp4"
    nonisolated static let coverFileName = "cover.jpg"
    nonisolated static let danmakuDirectoryName = "danmaku"

    let rootDirectory: URL
    @Published private(set) var entries: [OfflineVideoEntry] = []
    @Published private(set) var progressByID: [String: Double] = [:]

    private let manifestWriter = OfflineManifestWriter()
    private var writeGeneration: UInt64 = 0
    private var pendingWriteTask: Task<Void, Never>?
    private var cidToEntryID: [Int: String] = [:]
    private var lastPositionPersistAtByID: [String: Date] = [:]

    private var manifestURL: URL {
        rootDirectory.appendingPathComponent(Self.manifestFileName, isDirectory: false)
    }

    private var manifestBackupURL: URL {
        rootDirectory.appendingPathComponent(Self.manifestBackupFileName, isDirectory: false)
    }

    init(rootDirectory: URL? = nil) {
        if let rootDirectory {
            self.rootDirectory = rootDirectory
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.rootDirectory = base.appendingPathComponent("OfflineVideos", isDirectory: true)
        }
        ensureRootDirectoryExcludedFromBackup()
        loadAndReconcileFromDisk()
    }

    private func ensureRootDirectoryExcludedFromBackup() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: rootDirectory.path) {
            try? fm.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        }
        var targetURL = rootDirectory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? targetURL.setResourceValues(values)
    }

    private func decodeManifest(at url: URL) -> [OfflineVideoEntry]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let payload = try? decoder.decode(OfflineManifestPayload.self, from: data) {
            return payload.entries
        }
        return try? decoder.decode([OfflineVideoEntry].self, from: data)
    }

    private func loadAndReconcileFromDisk() {
        let loaded: [OfflineVideoEntry]
        if let primary = decodeManifest(at: manifestURL) {
            loaded = primary
        } else if let backup = decodeManifest(at: manifestBackupURL) {
            loaded = backup
        } else {
            loaded = []
        }

        var reconciled = loaded
        var didMutate = false
        let fm = FileManager.default
        for idx in reconciled.indices {
            if reconciled[idx].status == .downloading || reconciled[idx].status == .queued {
                reconciled[idx].status = .paused
                reconciled[idx].updatedAt = Date()
                didMutate = true
            }
            if reconciled[idx].status == .completed {
                let videoURL = localVideoURL(for: reconciled[idx])
                guard let videoURL, fm.fileExists(atPath: videoURL.path) else {
                    reconciled[idx].status = .failed
                    reconciled[idx].errorMessage = "本地缓存文件缺失，请重新缓存"
                    reconciled[idx].updatedAt = Date()
                    didMutate = true
                    continue
                }
                if let audioTrack = reconciled[idx].audioTrack {
                    let audioURL = entryDirectory(for: reconciled[idx])
                        .appendingPathComponent(audioTrack.relativeFileName, isDirectory: false)
                    if !fm.fileExists(atPath: audioURL.path) {
                        reconciled[idx].status = .failed
                        reconciled[idx].errorMessage = "本地音轨文件缺失，请重新缓存"
                        reconciled[idx].updatedAt = Date()
                        didMutate = true
                    }
                }
            }
        }

        entries = reconciled
        rebuildIndexes()
        var initialProgress: [String: Double] = [:]
        for item in entries {
            initialProgress[item.id] = item.progressFraction
        }
        progressByID = initialProgress

        if didMutate {
            scheduleManifestWrite()
        }
    }

    private func rebuildIndexes() {
        var map: [Int: String] = [:]
        for entry in entries where entry.status == .completed {
            map[entry.cid] = entry.id
        }
        cidToEntryID = map
    }

    private func scheduleManifestWrite() {
        writeGeneration &+= 1
        let generation = writeGeneration
        let snapshot = entries
        let manifestURL = manifestURL
        let backupURL = manifestBackupURL
        let writer = manifestWriter
        pendingWriteTask = Task.detached(priority: .utility) {
            await writer.write(
                entries: snapshot,
                generation: generation,
                manifestURL: manifestURL,
                backupURL: backupURL)
        }
    }

    /// Awaits any in-flight asynchronous manifest persistence (useful in unit tests or backgrounding).
    func flushPendingSaves() async {
        await pendingWriteTask?.value
    }

    // MARK: - Queries

    func entry(id: String) -> OfflineVideoEntry? {
        entries.first { $0.id == id }
    }

    func entry(bvid: String, cid: Int) -> OfflineVideoEntry? {
        let targetID = OfflineVideoEntry.entryID(bvid: bvid, cid: cid)
        return entry(id: targetID)
    }

    func completedEntry(bvid: String, cid: Int) -> OfflineVideoEntry? {
        guard let found = entry(bvid: bvid, cid: cid), found.status == .completed else { return nil }
        guard localVideoURL(for: found) != nil else { return nil }
        return found
    }

    func completedEntry(for bvid: String) -> OfflineVideoEntry? {
        entries
            .filter { $0.bvid == bvid && $0.status == .completed && localVideoURL(for: $0) != nil }
            .sorted { $0.pageIndex < $1.pageIndex }
            .first
    }

    func completedEntries(for bvid: String) -> [OfflineVideoEntry] {
        entries
            .filter { $0.bvid == bvid && $0.status == .completed && localVideoURL(for: $0) != nil }
            .sorted { $0.pageIndex < $1.pageIndex }
    }

    func groupedCompletedEntries() -> [OfflineVideoGroup] {
        let completed = entries.filter { $0.status == .completed }
        return OfflineVideoGroup.grouped(from: completed)
    }

    func siblingPages(for bvid: String) -> [VideoPage] {
        completedEntries(for: bvid).map {
            VideoPage(
                cid: $0.cid,
                page: $0.pageIndex,
                part: $0.partTitle,
                duration: $0.durationSeconds,
                dimension: nil)
        }
    }

    // MARK: - File Paths

    func entryDirectory(bvid: String, cid: Int) -> URL {
        rootDirectory.appendingPathComponent(OfflineVideoEntry.entryID(bvid: bvid, cid: cid), isDirectory: true)
    }

    func entryDirectory(for entry: OfflineVideoEntry) -> URL {
        rootDirectory.appendingPathComponent(entry.id, isDirectory: true)
    }

    func ensureEntryDirectory(for entry: OfflineVideoEntry) -> URL {
        ensureRootDirectoryExcludedFromBackup()
        let dir = entryDirectory(for: entry)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    func localVideoURL(for entry: OfflineVideoEntry) -> URL? {
        guard let relative = entry.videoTrack?.relativeFileName, !relative.isEmpty else { return nil }
        let url = entryDirectory(for: entry).appendingPathComponent(relative, isDirectory: false)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func localAudioURL(for entry: OfflineVideoEntry) -> URL? {
        guard let relative = entry.audioTrack?.relativeFileName, !relative.isEmpty else { return nil }
        let url = entryDirectory(for: entry).appendingPathComponent(relative, isDirectory: false)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func localCoverURL(for entry: OfflineVideoEntry) -> URL? {
        guard let relative = entry.coverRelativePath, !relative.isEmpty else { return nil }
        let url = entryDirectory(for: entry).appendingPathComponent(relative, isDirectory: false)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func danmakuSegmentURL(for entry: OfflineVideoEntry, segmentIndex: Int) -> URL {
        entryDirectory(for: entry)
            .appendingPathComponent(Self.danmakuDirectoryName, isDirectory: true)
            .appendingPathComponent("\(max(1, segmentIndex)).json", isDirectory: false)
    }

    // MARK: - Danmaku Persistence

    func saveDanmakuSegment(_ items: [DanmakuItem], for entry: OfflineVideoEntry, segmentIndex: Int) async throws {
        let targetURL = danmakuSegmentURL(for: entry, segmentIndex: segmentIndex)
        let records = items.map(OfflineDanmakuRecord.init)
        try await Task.detached(priority: .utility) {
            let dir = targetURL.deletingLastPathComponent()
            if !FileManager.default.fileExists(atPath: dir.path) {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            let data = try JSONEncoder().encode(records)
            try data.write(to: targetURL, options: .atomic)
        }.value
    }

    func loadDanmakuSegment(cid: Int, segmentIndex: Int) -> [DanmakuItem]? {
        guard let entryID = cidToEntryID[cid],
              let entry = entry(id: entryID),
              entry.status == .completed
        else { return nil }
        let url = danmakuSegmentURL(for: entry, segmentIndex: segmentIndex)
        guard let data = try? Data(contentsOf: url),
              let records = try? JSONDecoder().decode([OfflineDanmakuRecord].self, from: data)
        else { return nil }
        return records.map { $0.toDanmakuItem() }
    }

    // MARK: - Mutations

    func upsertEntry(_ entry: OfflineVideoEntry, persist: Bool = true) {
        if let idx = entries.firstIndex(where: { $0.id == entry.id }) {
            entries[idx] = entry
        } else {
            entries.insert(entry, at: 0)
        }
        rebuildIndexes()
        progressByID[entry.id] = entry.progressFraction
        if persist {
            scheduleManifestWrite()
        }
    }

    func updateProgress(
        id: String,
        fraction: Double,
        downloadedVideoBytes: Int64? = nil,
        downloadedAudioBytes: Int64? = nil,
        expectedVideoBytes: Int64? = nil,
        expectedAudioBytes: Int64? = nil,
        totalBytes: Int64? = nil
    ) {
        let clamped = min(max(fraction.isFinite ? fraction : 0, 0), 1)
        let previous = progressByID[id] ?? -1
        if abs(clamped - previous) >= 0.01 || clamped == 0 || clamped == 1 {
            progressByID[id] = clamped
        }
        guard let idx = entries.firstIndex(where: { $0.id == id }) else { return }
        if let downloadedVideoBytes {
            entries[idx].videoTrack?.downloadedBytes = downloadedVideoBytes
        }
        if let expectedVideoBytes {
            entries[idx].videoTrack?.expectedBytes = expectedVideoBytes
        }
        if let downloadedAudioBytes {
            entries[idx].audioTrack?.downloadedBytes = downloadedAudioBytes
        }
        if let expectedAudioBytes {
            entries[idx].audioTrack?.expectedBytes = expectedAudioBytes
        }
        if let totalBytes {
            entries[idx].totalBytes = totalBytes
        } else {
            entries[idx].totalBytes = entries[idx].downloadedBytes
        }
        entries[idx].updatedAt = Date()
    }

    func updateStatus(id: String, status: OfflineCacheStatus, errorMessage: String? = nil) {
        guard let idx = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[idx].status = status
        entries[idx].errorMessage = errorMessage
        entries[idx].updatedAt = Date()
        if status == .completed {
            progressByID[id] = 1.0
        }
        rebuildIndexes()
        scheduleManifestWrite()
    }

    func updatePlaybackPosition(id: String, seconds: TimeInterval) {
        guard seconds.isFinite, seconds >= 0, let idx = entries.firstIndex(where: { $0.id == id }) else { return }
        guard abs(entries[idx].lastPlaybackPosition - seconds) >= 1.0 else { return }
        entries[idx].lastPlaybackPosition = seconds
        entries[idx].updatedAt = Date()
        let now = Date()
        let lastPersist = lastPositionPersistAtByID[id] ?? .distantPast
        if now.timeIntervalSince(lastPersist) >= 5.0 {
            lastPositionPersistAtByID[id] = now
            scheduleManifestWrite()
        }
    }

    func remove(ids: Set<String>) {
        guard !ids.isEmpty else { return }
        let fm = FileManager.default
        let removedEntries = entries.filter { ids.contains($0.id) }
        for item in removedEntries {
            let dir = entryDirectory(for: item)
            try? fm.removeItem(at: dir)
            progressByID.removeValue(forKey: item.id)
            lastPositionPersistAtByID.removeValue(forKey: item.id)
        }
        entries.removeAll { ids.contains($0.id) }
        rebuildIndexes()
        scheduleManifestWrite()
    }

    func clearAll() {
        let fm = FileManager.default
        for item in entries {
            let dir = entryDirectory(for: item)
            try? fm.removeItem(at: dir)
        }
        entries.removeAll()
        progressByID.removeAll()
        cidToEntryID.removeAll()
        lastPositionPersistAtByID.removeAll()
        if let contents = try? fm.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles])
        {
            for url in contents {
                let name = url.lastPathComponent
                if name == Self.manifestFileName || name == Self.manifestBackupFileName { continue }
                try? fm.removeItem(at: url)
            }
        }
        scheduleManifestWrite()
    }

    func reconcileDiskState() {
        var didMutate = false
        let fm = FileManager.default
        for idx in entries.indices where entries[idx].status == .completed {
            guard let videoURL = localVideoURL(for: entries[idx]), fm.fileExists(atPath: videoURL.path) else {
                entries[idx].status = .failed
                entries[idx].errorMessage = "本地缓存文件缺失，请重新缓存"
                entries[idx].updatedAt = Date()
                didMutate = true
                continue
            }
            if let audioTrack = entries[idx].audioTrack {
                let audioURL = entryDirectory(for: entries[idx])
                    .appendingPathComponent(audioTrack.relativeFileName, isDirectory: false)
                if !fm.fileExists(atPath: audioURL.path) {
                    entries[idx].status = .failed
                    entries[idx].errorMessage = "本地音轨文件缺失，请重新缓存"
                    entries[idx].updatedAt = Date()
                    didMutate = true
                }
            }
        }
        if didMutate {
            rebuildIndexes()
            scheduleManifestWrite()
        }
    }

    // MARK: - Storage Accounting

    func totalStorageBytes() -> Int64 {
        Self.computeTotalStorageBytes(at: rootDirectory)
    }

    func totalStorageBytesAsync() async -> Int64 {
        let directory = rootDirectory
        return await Task.detached(priority: .utility) {
            Self.computeTotalStorageBytes(at: directory)
        }.value
    }

    nonisolated static func computeTotalStorageBytes(at rootDirectory: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: rootDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles])
        else { return 0 }

        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize
            else { continue }
            total += Int64(size)
        }
        return total
    }

    // MARK: - Local PlayVariant Reconstruction

    func resolveOfflinePlayVariant(for entry: OfflineVideoEntry) -> PlayVariant? {
        guard entry.status == .completed,
              let videoTrack = entry.videoTrack,
              let localVideoURL = localVideoURL(for: entry)
        else { return nil }

        let localAudioURL = localAudioURL(for: entry)
        let reconstructedVideoStream: DASHStream?
        let reconstructedAudioStream: DASHStream?

        if videoTrack.initializationRange != nil, videoTrack.indexRange != nil {
            reconstructedVideoStream = OfflineDownloadValidationPolicy.reconstructDASHStream(
                from: videoTrack, localURL: localVideoURL, qualityID: entry.quality)
        } else {
            reconstructedVideoStream = nil
        }

        if let audioTrack = entry.audioTrack, let localAudioURL {
            reconstructedAudioStream = OfflineDownloadValidationPolicy.reconstructDASHStream(
                from: audioTrack, localURL: localAudioURL, qualityID: entry.audioQuality)
        } else {
            reconstructedAudioStream = nil
        }

        let resolution: String? = {
            guard let w = videoTrack.width, let h = videoTrack.height, w > 0, h > 0 else { return nil }
            return "\(w)x\(h)"
        }()

        return PlayVariant(
            quality: entry.quality,
            title: entry.qualityLabel,
            videoURL: localVideoURL,
            audioURL: localAudioURL,
            videoStream: reconstructedVideoStream,
            audioStream: reconstructedAudioStream,
            codec: videoTrack.codec,
            resolution: resolution,
            frameRate: videoTrack.frameRate,
            bandwidth: videoTrack.bandwidth,
            isHDR: entry.dynamicRange.isHDR,
            badge: "离线",
            dynamicRangeOverride: entry.dynamicRange,
            isAvailabilityPending: false)
    }

    private nonisolated static let byteCountFormatterLock = OSAllocatedUnfairLock()
    private nonisolated(unsafe) static let byteCountFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useMB, .useGB, .useKB]
        formatter.countStyle = .file
        formatter.includesUnit = true
        return formatter
    }()

    nonisolated static func formatByteCount(_ bytes: Int64) -> String {
        byteCountFormatterLock.withLock {
            byteCountFormatter.string(fromByteCount: max(0, bytes))
        }
    }
}
