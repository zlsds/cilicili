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
        backupURL: URL,
        writeBackup: Bool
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
        if writeBackup {
            try? data.write(to: backupURL, options: .atomic)
        }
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
    private var initialLoadTask: Task<Void, Never>?
    private var hasLoadedManifest = false
    private var hasDeferredManifestWrite = false
    private struct ByteSnapshot {
        var downloadedVideoBytes: Int64?
        var expectedVideoBytes: Int64?
        var downloadedAudioBytes: Int64?
        var expectedAudioBytes: Int64?
        var totalBytes: Int64?
        var updatedAt: Date
    }

    private var cidToEntryID: [Int: String] = [:]
    private var lastPositionPersistAtByID: [String: Date] = [:]
    private var latestByteSnapshotByID: [String: ByteSnapshot] = [:]

    private var manifestURL: URL {
        rootDirectory.appendingPathComponent(Self.manifestFileName, isDirectory: false)
    }

    private var manifestBackupURL: URL {
        rootDirectory.appendingPathComponent(Self.manifestBackupFileName, isDirectory: false)
    }

    init(rootDirectory: URL? = nil, loadsSynchronously: Bool? = nil) {
        if let rootDirectory {
            self.rootDirectory = rootDirectory
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.rootDirectory = base.appendingPathComponent("OfflineVideos", isDirectory: true)
        }
        let shouldLoadSynchronously = loadsSynchronously ?? (rootDirectory != nil)
        if shouldLoadSynchronously {
            Self.ensureRootDirectoryExcludedFromBackup(at: self.rootDirectory)
            loadAndReconcileFromDisk()
        } else {
            let directory = self.rootDirectory
            let primaryURL = directory.appendingPathComponent(Self.manifestFileName, isDirectory: false)
            let backupURL = directory.appendingPathComponent(Self.manifestBackupFileName, isDirectory: false)
            let read = Task.detached(priority: .userInitiated) {
                Self.ensureRootDirectoryExcludedFromBackup(at: directory)
                return Self.loadAndReconcileEntries(
                    rootDirectory: directory, manifestURL: primaryURL, backupURL: backupURL)
            }
            initialLoadTask = Task { @MainActor [weak self] in
                let result = await read.value
                guard let self else { return }
                self.initialLoadTask = nil
                self.applyInitialManifest(result)
            }
        }
    }

    func waitForInitialLoad() async {
        await initialLoadTask?.value
    }

    private func ensureRootDirectoryExcludedFromBackup() {
        Self.ensureRootDirectoryExcludedFromBackup(at: rootDirectory)
    }

    nonisolated private static func ensureRootDirectoryExcludedFromBackup(at rootDirectory: URL) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: rootDirectory.path) {
            try? fm.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        }
        var targetURL = rootDirectory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? targetURL.setResourceValues(values)
    }

    // Only two genuinely absent manifests indicate a new store. Protected or
    // malformed data must never authorize replacing both files with an empty list.
    nonisolated private static func readManifest(primary: URL, backup: URL) -> [OfflineVideoEntry]? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var readFailed = false
        for url in [primary, backup] {
            do {
                let data = try Data(contentsOf: url)
                if let payload = try? decoder.decode(OfflineManifestPayload.self, from: data) {
                    return payload.entries
                }
                return try decoder.decode([OfflineVideoEntry].self, from: data)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                continue
            } catch {
                readFailed = true
            }
        }
        return readFailed ? nil : []
    }

    nonisolated private static func loadAndReconcileEntries(
        rootDirectory: URL,
        manifestURL: URL,
        backupURL: URL
    ) -> (entries: [OfflineVideoEntry], didMutate: Bool)? {
        guard var reconciled = readManifest(primary: manifestURL, backup: backupURL) else { return nil }
        var didMutate = false
        let fm = FileManager.default
        for idx in reconciled.indices {
            if reconciled[idx].status == .downloading || reconciled[idx].status == .queued {
                reconciled[idx].status = .paused
                reconciled[idx].updatedAt = Date()
                didMutate = true
            }
            if reconciled[idx].status == .completed {
                let entryDir = rootDirectory.appendingPathComponent(reconciled[idx].id, isDirectory: true)
                guard let videoRelative = reconciled[idx].videoTrack?.relativeFileName,
                    !videoRelative.isEmpty,
                    fm.fileExists(
                        atPath: entryDir.appendingPathComponent(videoRelative, isDirectory: false).path)
                else {
                    reconciled[idx].status = .failed
                    reconciled[idx].errorMessage = "本地缓存文件缺失，请重新缓存"
                    reconciled[idx].updatedAt = Date()
                    didMutate = true
                    continue
                }
                if let audioTrack = reconciled[idx].audioTrack {
                    let audioURL = entryDir.appendingPathComponent(audioTrack.relativeFileName, isDirectory: false)
                    if !fm.fileExists(atPath: audioURL.path) {
                        reconciled[idx].status = .failed
                        reconciled[idx].errorMessage = "本地音轨文件缺失，请重新缓存"
                        reconciled[idx].updatedAt = Date()
                        didMutate = true
                    }
                }
            }
        }
        return (reconciled, didMutate)
    }

    private func loadAndReconcileFromDisk() {
        guard !hasLoadedManifest else { return }
        applyInitialManifest(Self.loadAndReconcileEntries(
            rootDirectory: rootDirectory, manifestURL: manifestURL, backupURL: manifestBackupURL))
    }

    private func applyInitialManifest(_ result: (entries: [OfflineVideoEntry], didMutate: Bool)?) {
        // A synchronous remove/clear may already have hydrated and mutated the store.
        guard !hasLoadedManifest, let result else { return }
        hasLoadedManifest = true
        let liveIDs = Set(entries.map(\.id))
        entries.append(contentsOf: result.entries.filter { !liveIDs.contains($0.id) })
        rebuildIndexes()
        var progress = progressByID
        for item in entries where progress[item.id] == nil {
            progress[item.id] = item.progressFraction
        }
        progressByID = progress
        if result.didMutate || hasDeferredManifestWrite {
            hasDeferredManifestWrite = false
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

    private func scheduleManifestWrite(writeBackup: Bool = true) {
        guard hasLoadedManifest else {
            hasDeferredManifestWrite = true
            if initialLoadTask == nil { loadAndReconcileFromDisk() }
            return
        }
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
                backupURL: backupURL,
                writeBackup: writeBackup)
        }
    }

    /// Awaits any in-flight asynchronous manifest persistence (useful in unit tests or backgrounding).
    func flushPendingSaves() async {
        await waitForInitialLoad()
        if hasDeferredManifestWrite { loadAndReconcileFromDisk() }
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

    /// Pure path builder for list rows — avoids synchronous `FileManager.fileExists` on `@MainActor`.
    func expectedCoverURL(for entry: OfflineVideoEntry) -> URL? {
        guard let relative = entry.coverRelativePath, !relative.isEmpty else { return nil }
        return entryDirectory(for: entry).appendingPathComponent(relative, isDirectory: false)
    }

    func localCoverURL(for entry: OfflineVideoEntry) -> URL? {
        guard let url = expectedCoverURL(for: entry) else { return nil }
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

    func loadDanmakuSegmentAsync(cid: Int, segmentIndex: Int) async -> [DanmakuItem]? {
        guard let entryID = cidToEntryID[cid],
              let entry = entry(id: entryID),
              entry.status == .completed
        else { return nil }
        let url = danmakuSegmentURL(for: entry, segmentIndex: segmentIndex)
        return await Task.detached(priority: .userInitiated) {
            guard let data = try? Data(contentsOf: url),
                  let records = try? JSONDecoder().decode([OfflineDanmakuRecord].self, from: data)
            else { return nil }
            return records.map { $0.toDanmakuItem() }
        }.value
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
        latestByteSnapshotByID.removeValue(forKey: entry.id)
        if persist {
            scheduleManifestWrite()
        }
    }

    private func applyByteSnapshot(_ snapshot: ByteSnapshot, to entry: inout OfflineVideoEntry) {
        if let downloadedVideoBytes = snapshot.downloadedVideoBytes {
            entry.videoTrack?.downloadedBytes = downloadedVideoBytes
        }
        if let expectedVideoBytes = snapshot.expectedVideoBytes {
            entry.videoTrack?.expectedBytes = expectedVideoBytes
        }
        if let downloadedAudioBytes = snapshot.downloadedAudioBytes {
            entry.audioTrack?.downloadedBytes = downloadedAudioBytes
        }
        if let expectedAudioBytes = snapshot.expectedAudioBytes {
            entry.audioTrack?.expectedBytes = expectedAudioBytes
        }
        if let totalBytes = snapshot.totalBytes {
            entry.totalBytes = totalBytes
        } else {
            entry.totalBytes = entry.downloadedBytes
        }
        entry.updatedAt = snapshot.updatedAt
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
        guard let idx = entries.firstIndex(where: { $0.id == id }) else { return }
        let clamped = min(max(fraction.isFinite ? fraction : 0, 0), 1)
        var snapshot = latestByteSnapshotByID[id] ?? ByteSnapshot(updatedAt: Date())
        if let downloadedVideoBytes { snapshot.downloadedVideoBytes = downloadedVideoBytes }
        if let expectedVideoBytes { snapshot.expectedVideoBytes = expectedVideoBytes }
        if let downloadedAudioBytes { snapshot.downloadedAudioBytes = downloadedAudioBytes }
        if let expectedAudioBytes { snapshot.expectedAudioBytes = expectedAudioBytes }
        if let totalBytes {
            snapshot.totalBytes = totalBytes
        }
        snapshot.updatedAt = Date()
        latestByteSnapshotByID[id] = snapshot

        let previous = progressByID[id] ?? -1
        let shouldPublish = abs(clamped - previous) >= 0.01 || clamped == 0 || clamped == 1
        guard shouldPublish else { return }
        progressByID[id] = clamped
        var updated = entries[idx]
        applyByteSnapshot(snapshot, to: &updated)
        entries[idx] = updated
        latestByteSnapshotByID.removeValue(forKey: id)
    }

    func updateStatus(id: String, status: OfflineCacheStatus, errorMessage: String? = nil) {
        guard let idx = entries.firstIndex(where: { $0.id == id }) else { return }
        var updated = entries[idx]
        if let snapshot = latestByteSnapshotByID.removeValue(forKey: id) {
            applyByteSnapshot(snapshot, to: &updated)
        }
        updated.status = status
        updated.errorMessage = errorMessage
        updated.updatedAt = Date()
        entries[idx] = updated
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
            scheduleManifestWrite(writeBackup: false)
        }
    }

    private func quarantineAndDeleteAsync(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let fm = FileManager.default
        var seenPaths = Set<String>()
        let uniqueURLs = urls.filter { seenPaths.insert($0.standardizedFileURL.path).inserted }
        let existingURLs = uniqueURLs.filter { fm.fileExists(atPath: $0.path) }
        guard !existingURLs.isEmpty else { return }

        let parentDir = rootDirectory.deletingLastPathComponent()
        let siblingQuarantine = parentDir.appendingPathComponent(
            ".offline-cache-quarantine-\(UUID().uuidString)", isDirectory: true)
        let fallbackQuarantine = rootDirectory.appendingPathComponent(
            ".offline-cache-quarantine-\(UUID().uuidString)", isDirectory: true)
        let quarantineDir: URL
        if (try? fm.createDirectory(at: siblingQuarantine, withIntermediateDirectories: true)) != nil {
            quarantineDir = siblingQuarantine
        } else if (try? fm.createDirectory(at: fallbackQuarantine, withIntermediateDirectories: true)) != nil {
            quarantineDir = fallbackQuarantine
        } else {
            return
        }

        var didMoveAny = false
        for url in existingURLs {
            let slotDir = quarantineDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
            guard (try? fm.createDirectory(at: slotDir, withIntermediateDirectories: true)) != nil else { continue }
            let destination = slotDir.appendingPathComponent(url.lastPathComponent)
            if (try? fm.moveItem(at: url, to: destination)) != nil {
                didMoveAny = true
            }
        }
        guard didMoveAny else {
            try? fm.removeItem(at: quarantineDir)
            return
        }
        Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: quarantineDir)
        }
    }

    func remove(ids: Set<String>) {
        guard !ids.isEmpty else { return }
        loadAndReconcileFromDisk()
        guard hasLoadedManifest else { return }
        let removedEntries = entries.filter { ids.contains($0.id) }
        let directoriesToDelete = removedEntries.map { entryDirectory(for: $0) }
        quarantineAndDeleteAsync(directoriesToDelete)
        for item in removedEntries {
            progressByID.removeValue(forKey: item.id)
            lastPositionPersistAtByID.removeValue(forKey: item.id)
            latestByteSnapshotByID.removeValue(forKey: item.id)
        }
        entries.removeAll { ids.contains($0.id) }
        rebuildIndexes()
        scheduleManifestWrite()
    }

    func clearAll() {
        loadAndReconcileFromDisk()
        guard hasLoadedManifest else { return }
        let root = rootDirectory
        let manifestName = Self.manifestFileName
        let backupName = Self.manifestBackupFileName
        var urlsToQuarantine = entries.map { entryDirectory(for: $0) }
        if let contents = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles])
        {
            for url in contents {
                let name = url.lastPathComponent
                if name == manifestName || name == backupName { continue }
                urlsToQuarantine.append(url)
            }
        }
        quarantineAndDeleteAsync(urlsToQuarantine)
        entries.removeAll()
        progressByID.removeAll()
        cidToEntryID.removeAll()
        lastPositionPersistAtByID.removeAll()
        latestByteSnapshotByID.removeAll()
        scheduleManifestWrite()
    }

    // MARK: - Storage Accounting

    #if DEBUG
    func totalStorageBytes() -> Int64 {
        Self.computeTotalStorageBytes(at: rootDirectory)
    }
    #endif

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
