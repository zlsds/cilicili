import Combine
import Foundation

nonisolated enum OfflineDownloadError: LocalizedError, Sendable {
    case noCandidateURLs
    case invalidHTTPStatus(Int)
    case invalidContentRange
    case invalidMediaHeader
    case missingSourceMetadata
    case identityMismatch
    case cancelled

    var errorDescription: String? {
        switch self {
        case .noCandidateURLs: "没有可用的下载地址"
        case .invalidHTTPStatus(let code): "下载请求失败 (HTTP \(code))"
        case .invalidContentRange: "服务器返回的分片范围无效"
        case .invalidMediaHeader: "下载的文件不是有效的音视频文件"
        case .missingSourceMetadata: "请连接网络后重新获取下载地址"
        case .identityMismatch: "视频流已变更，正在重新下载"
        case .cancelled: "已取消下载"
        }
    }
}

nonisolated struct OfflineDownloadResult: Sendable {
    let finalURL: URL
    let downloadedBytes: Int64
    let expectedBytes: Int64?
    let etag: String?
}

nonisolated protocol OfflineStreamTask: AnyObject, Sendable {
    func suspend()
    func resume()
    func cancel()
}

extension URLSessionDataTask: OfflineStreamTask {}

nonisolated final class OfflineChunkedStreamTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private static let highWaterBufferedBytes = 4 * 1024 * 1024
    private static let lowWaterBufferedBytes = 1 * 1024 * 1024

    struct OpenedStream: Sendable {
        let response: HTTPURLResponse
        let chunks: AsyncThrowingStream<Data, Error>
        private let activeStream: ActiveStream

        fileprivate init(
            response: HTTPURLResponse,
            chunks: AsyncThrowingStream<Data, Error>,
            activeStream: ActiveStream
        ) {
            self.response = response
            self.chunks = chunks
            self.activeStream = activeStream
        }

        func didConsume(byteCount: Int) {
            activeStream.didConsumeChunk(byteCount: byteCount)
        }

        func cancel() {
            activeStream.cancel()
        }
    }

    nonisolated final class ActiveStream: @unchecked Sendable {
        private let lock = NSLock()
        private var responseContinuation: CheckedContinuation<HTTPURLResponse, Error>?
        private var chunkContinuation: AsyncThrowingStream<Data, Error>.Continuation?
        private weak var task: (any OfflineStreamTask)?
        private var bufferedBytes = 0
        private var desiredSuspended = false
        private var appliedSuspended = false
        private var isAdjustingSuspension = false
        private var isCancelled = false
        private var isFinished = false

        init(
            responseContinuation: CheckedContinuation<HTTPURLResponse, Error>?,
            chunkContinuation: AsyncThrowingStream<Data, Error>.Continuation
        ) {
            self.responseContinuation = responseContinuation
            self.chunkContinuation = chunkContinuation
        }

        func bind(task: any OfflineStreamTask) {
            lock.withLock {
                self.task = task
                // URLSession creates suspended tasks. Never start a pre-cancelled request.
                appliedSuspended = !isCancelled
            }
            syncTaskSuspensionIfNeeded()
        }

        func receive(response: URLResponse) -> URLSession.ResponseDisposition {
            guard let http = response as? HTTPURLResponse else {
                complete(error: OfflineDownloadError.invalidHTTPStatus(-1))
                return .cancel
            }
            let continuation = lock.withLock {
                defer { responseContinuation = nil }
                return responseContinuation
            }
            guard let continuation else { return .cancel }
            continuation.resume(returning: http)
            return .allow
        }

        func receive(data: Data) {
            guard !data.isEmpty else { return }
            let cont: AsyncThrowingStream<Data, Error>.Continuation? = lock.withLock {
                guard !isFinished, let chunkContinuation else { return nil }
                bufferedBytes += data.count
                if bufferedBytes >= OfflineChunkedStreamTransfer.highWaterBufferedBytes {
                    desiredSuspended = true
                }
                return chunkContinuation
            }
            cont?.yield(data)
            syncTaskSuspensionIfNeeded()
        }

        func didConsumeChunk(byteCount: Int) {
            let needsResume = lock.withLock {
                guard !isFinished else { return false }
                bufferedBytes = max(0, bufferedBytes - byteCount)
                guard desiredSuspended, bufferedBytes <= OfflineChunkedStreamTransfer.lowWaterBufferedBytes
                else { return false }
                desiredSuspended = false
                return true
            }
            if needsResume { syncTaskSuspensionIfNeeded() }
        }

        // One caller owns all task transitions. While a URLSession call is outside
        // the lock, other callers only update the desired state for its next pass.
        private func syncTaskSuspensionIfNeeded() {
            lock.lock()
            guard !isAdjustingSuspension else {
                lock.unlock()
                return
            }
            isAdjustingSuspension = true
            while let task {
                if isCancelled && !appliedSuspended {
                    self.task = nil
                    lock.unlock()
                    task.cancel()
                    lock.lock()
                    break
                }
                guard desiredSuspended != appliedSuspended else { break }
                let suspend = desiredSuspended
                lock.unlock()
                if suspend {
                    task.suspend()
                } else {
                    task.resume()
                }
                lock.lock()
                appliedSuspended = suspend
            }
            isAdjustingSuspension = false
            lock.unlock()
        }

        func complete(error: Error?) {
            let (respCont, chunkCont): (
                CheckedContinuation<HTTPURLResponse, Error>?,
                AsyncThrowingStream<Data, Error>.Continuation?
            ) = lock.withLock {
                guard !isFinished else { return (nil, nil) }
                isFinished = true
                task = nil
                let r = responseContinuation
                let c = chunkContinuation
                responseContinuation = nil
                chunkContinuation = nil
                return (r, c)
            }
            if let error {
                respCont?.resume(throwing: error)
                chunkCont?.finish(throwing: error)
            } else {
                respCont?.resume(throwing: OfflineDownloadError.invalidHTTPStatus(-1))
                chunkCont?.finish()
            }
        }

        func cancel() {
            let (respCont, chunkCont): (
                CheckedContinuation<HTTPURLResponse, Error>?,
                AsyncThrowingStream<Data, Error>.Continuation?
            ) = lock.withLock {
                guard !isFinished else { return (nil, nil) }
                isFinished = true
                isCancelled = true
                desiredSuspended = false
                defer {
                    responseContinuation = nil
                    chunkContinuation = nil
                }
                return (responseContinuation, chunkContinuation)
            }
            respCont?.resume(throwing: CancellationError())
            chunkCont?.finish(throwing: CancellationError())
            syncTaskSuspensionIfNeeded()
        }
    }

    private let lock = NSLock()
    private let delegateQueue: OperationQueue
    private var session: URLSession!
    private var activeStreams: [Int: ActiveStream] = [:]

    init(configuration: URLSessionConfiguration) {
        let queue = OperationQueue()
        queue.name = "cc.bili.offline.chunked-stream"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .utility
        self.delegateQueue = queue
        super.init()
        self.session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }

    func invalidate() {
        let streams = lock.withLock { () -> [ActiveStream] in
            let current = Array(activeStreams.values)
            activeStreams.removeAll()
            return current
        }
        streams.forEach { $0.cancel() }
        session.invalidateAndCancel()
    }

    func start(request: URLRequest) async throws -> OpenedStream {
        let (chunks, chunkContinuation) = AsyncThrowingStream.makeStream(of: Data.self, throwing: Error.self)
        let streamBox = ActiveStreamBox()

        let response: HTTPURLResponse = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { responseContinuation in
                let activeStream = ActiveStream(
                    responseContinuation: responseContinuation,
                    chunkContinuation: chunkContinuation)
                streamBox.set(activeStream)
                chunkContinuation.onTermination = { _ in
                    activeStream.cancel()
                }
                let task = session.dataTask(with: request)
                lock.withLock {
                    activeStreams[task.taskIdentifier] = activeStream
                }
                activeStream.bind(task: task)
            }
        } onCancel: {
            streamBox.cancel()
        }

        guard let activeStream = streamBox.current else {
            throw CancellationError()
        }
        return OpenedStream(response: response, chunks: chunks, activeStream: activeStream)
    }

    private final class ActiveStreamBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stream: ActiveStream?
        private var cancelledBeforeSet = false

        var current: ActiveStream? { lock.withLock { stream } }

        func set(_ stream: ActiveStream) {
            let shouldCancel = lock.withLock { () -> Bool in
                self.stream = stream
                return cancelledBeforeSet
            }
            if shouldCancel {
                stream.cancel()
            }
        }

        func cancel() {
            let target = lock.withLock { () -> ActiveStream? in
                cancelledBeforeSet = true
                return stream
            }
            target?.cancel()
        }
    }

    func urlSession(
        _: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let stream = lock.withLock({ activeStreams[dataTask.taskIdentifier] }) else {
            completionHandler(.cancel)
            return
        }
        let disposition = stream.receive(response: response)
        if disposition == .cancel {
            _ = lock.withLock { activeStreams.removeValue(forKey: dataTask.taskIdentifier) }
        }
        completionHandler(disposition)
    }

    func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let stream = lock.withLock({ activeStreams[dataTask.taskIdentifier] }) else { return }
        stream.receive(data: data)
    }

    func urlSession(_: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let stream = lock.withLock { activeStreams.removeValue(forKey: task.taskIdentifier) }
        stream?.complete(error: error)
    }
}

actor OfflineChunkWriter {
    let directory: URL
    let finalFileName: String
    let partialURL: URL
    let finalURL: URL
    let resumeURL: URL
    let identityHash: String

    private var fileHandle: FileHandle?
    private(set) var committedBytes: Int64 = 0
    private(set) var expectedBytes: Int64?
    private(set) var etag: String?

    init(directory: URL, finalFileName: String, identityHash: String) {
        self.directory = directory
        self.finalFileName = finalFileName
        self.finalURL = directory.appendingPathComponent(finalFileName, isDirectory: false)
        self.partialURL = directory.appendingPathComponent("\(finalFileName).partial", isDirectory: false)
        self.resumeURL = directory.appendingPathComponent("\(finalFileName).resume.json", isDirectory: false)
        self.identityHash = identityHash
    }

    func prepareForResume() -> OfflineResumeState? {
        let fm = FileManager.default
        if !fm.fileExists(atPath: directory.path) {
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        guard let data = try? Data(contentsOf: resumeURL),
              let state = try? JSONDecoder().decode(OfflineResumeState.self, from: data),
              state.identityHash == identityHash,
              state.committedBytes > 0,
              fm.fileExists(atPath: partialURL.path),
              let attrs = try? fm.attributesOfItem(atPath: partialURL.path),
              let fileSize = (attrs[.size] as? NSNumber)?.int64Value,
              fileSize >= state.committedBytes
        else {
            resetTempFiles()
            return nil
        }
        committedBytes = state.committedBytes
        expectedBytes = state.expectedBytes
        etag = state.etag
        return state
    }

    func resetForFreshDownload() {
        closeHandle()
        resetTempFiles()
        committedBytes = 0
        expectedBytes = nil
        etag = nil
    }

    func appendChunk(
        data: Data,
        statusCode: Int,
        contentRangeHeader: String?,
        etagHeader: String?,
        requestedOffset: Int64,
        contentLengthHeader: Int64?
    ) throws -> (committed: Int64, total: Int64?) {
        guard statusCode == 200 || statusCode == 206 else {
            throw OfflineDownloadError.invalidHTTPStatus(statusCode)
        }

        let effectiveOffset: Int64
        let resolvedTotal: Int64?

        if statusCode == 206 {
            guard let parsed = OfflineDownloadValidationPolicy.matchesContentRange(
                contentRangeHeader, expectedOffset: requestedOffset)
            else {
                throw OfflineDownloadError.invalidContentRange
            }
            effectiveOffset = parsed.start
            resolvedTotal = parsed.total
        } else {
            // HTTP 200 returns the full resource from byte 0
            if requestedOffset > 0 {
                resetForFreshDownload()
            }
            effectiveOffset = 0
            resolvedTotal = contentLengthHeader
        }

        if effectiveOffset == 0, !OfflineDownloadValidationPolicy.hasValidMediaMagicHeader(data) {
            throw OfflineDownloadError.invalidMediaHeader
        }

        let fm = FileManager.default
        if !fm.fileExists(atPath: partialURL.path) {
            fm.createFile(atPath: partialURL.path, contents: nil)
        }
        let handle = try openHandleIfNeeded()
        try handle.truncate(atOffset: UInt64(effectiveOffset))
        try handle.seek(toOffset: UInt64(effectiveOffset))
        try handle.write(contentsOf: data)
        try handle.synchronize()

        committedBytes = effectiveOffset + Int64(data.count)
        if let resolvedTotal, resolvedTotal > 0 {
            expectedBytes = resolvedTotal
        }
        if let etagHeader, !etagHeader.isEmpty {
            etag = etagHeader
        }
        persistResumeState()
        return (committedBytes, expectedBytes)
    }

    func appendStreaming200Chunk(
        data: Data,
        isFirstChunk: Bool,
        etagHeader: String?,
        contentLengthHeader: Int64?
    ) throws -> (committed: Int64, total: Int64?) {
        guard !data.isEmpty else {
            return (committedBytes, expectedBytes)
        }
        if isFirstChunk {
            if !OfflineDownloadValidationPolicy.hasValidMediaMagicHeader(data) {
                throw OfflineDownloadError.invalidMediaHeader
            }
            resetForFreshDownload()
        }

        let fm = FileManager.default
        if !fm.fileExists(atPath: partialURL.path) {
            fm.createFile(atPath: partialURL.path, contents: nil)
        }
        let handle = try openHandleIfNeeded()
        if isFirstChunk {
            try handle.truncate(atOffset: 0)
            try handle.seek(toOffset: 0)
        } else {
            try handle.seek(toOffset: UInt64(committedBytes))
        }
        try handle.write(contentsOf: data)
        try handle.synchronize()

        committedBytes = (isFirstChunk ? 0 : committedBytes) + Int64(data.count)
        if let contentLengthHeader, contentLengthHeader > 0 {
            expectedBytes = contentLengthHeader
        }
        if let etagHeader, !etagHeader.isEmpty {
            etag = etagHeader
        }
        persistResumeState()
        return (committedBytes, expectedBytes)
    }

    func finalize() throws -> OfflineDownloadResult {
        closeHandle()
        let fm = FileManager.default
        guard fm.fileExists(atPath: partialURL.path) else {
            throw OfflineDownloadError.invalidMediaHeader
        }
        if fm.fileExists(atPath: finalURL.path) {
            _ = try fm.replaceItemAt(finalURL, withItemAt: partialURL)
        } else {
            try fm.moveItem(at: partialURL, to: finalURL)
        }
        try? fm.removeItem(at: resumeURL)
        return OfflineDownloadResult(
            finalURL: finalURL,
            downloadedBytes: committedBytes,
            expectedBytes: expectedBytes ?? committedBytes,
            etag: etag)
    }

    func cleanupTempFiles() {
        closeHandle()
        resetTempFiles()
    }

    private func openHandleIfNeeded() throws -> FileHandle {
        if let fileHandle { return fileHandle }
        let handle = try FileHandle(forUpdating: partialURL)
        fileHandle = handle
        return handle
    }

    private func closeHandle() {
        try? fileHandle?.close()
        fileHandle = nil
    }

    private func resetTempFiles() {
        let fm = FileManager.default
        try? fm.removeItem(at: partialURL)
        try? fm.removeItem(at: resumeURL)
    }

    private func persistResumeState() {
        let state = OfflineResumeState(
            identityHash: identityHash,
            committedBytes: committedBytes,
            expectedBytes: expectedBytes,
            etag: etag)
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? data.write(to: resumeURL, options: .atomic)
    }
}

@MainActor final class OfflineVideoDownloadManager: ObservableObject {
    static let shared = OfflineVideoDownloadManager()

    nonisolated static let defaultChunkSizeBytes: Int64 = 4 * 1024 * 1024
    nonisolated static let defaultMaxConcurrentDownloads = 2
    nonisolated static let danmakuSegmentDuration: TimeInterval = 6 * 60
    nonisolated static let maxConcurrentDanmakuSegments = 3

    nonisolated struct DownloadSpec: Sendable {
        let bvid: String
        let cid: Int
        let pageNumber: Int?
        let preferredQuality: Int
        let videoCandidates: [URL]
        let audioCandidates: [URL]
        let coverURL: URL?
        let includeExtras: Bool
        let referer: String
        let api: BiliAPIClient?
    }

    typealias EntryDownloadExecutor = @Sendable (
        OfflineVideoEntry,
        DownloadSpec,
        URL,
        @escaping @Sendable (Double, Int64, Int64, Int64?, Int64?) -> Void
    ) async throws -> (
        videoResult: OfflineDownloadResult,
        audioResult: OfflineDownloadResult?
    )

    let store: OfflineVideoCacheStore
    let maxConcurrentDownloads: Int
    @Published private(set) var activeDownloadIDs: Set<String> = []

    private let session: URLSession
    private let streamTransfer: OfflineChunkedStreamTransfer
    private let chunkSizeBytes: Int64
    private let customExecutor: EntryDownloadExecutor?

    private var specsByID: [String: DownloadSpec] = [:]
    private var activeTasks: [String: Task<Void, Never>] = [:]
    private var resumeTasks: [String: Task<Void, Never>] = [:]
    private var extrasTasks: [String: Task<Void, Never>] = [:]
    private var pendingQueue: [String] = []
    private var pausedOrCancelledIDs: Set<String> = []

    init(
        store: OfflineVideoCacheStore = .shared,
        maxConcurrentDownloads: Int = OfflineVideoDownloadManager.defaultMaxConcurrentDownloads,
        chunkSizeBytes: Int64 = OfflineVideoDownloadManager.defaultChunkSizeBytes,
        session: URLSession? = nil,
        customExecutor: EntryDownloadExecutor? = nil
    ) {
        self.store = store
        self.maxConcurrentDownloads = max(1, maxConcurrentDownloads)
        self.chunkSizeBytes = max(64 * 1024, chunkSizeBytes)
        self.customExecutor = customExecutor
        let resolvedSession: URLSession
        if let session {
            resolvedSession = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.httpShouldSetCookies = false
            config.httpCookieStorage = nil
            config.urlCredentialStorage = nil
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = 600
            config.httpMaximumConnectionsPerHost = 4
            resolvedSession = URLSession(configuration: config)
        }
        self.session = resolvedSession
        self.streamTransfer = OfflineChunkedStreamTransfer(configuration: resolvedSession.configuration)
    }

    isolated deinit {
        streamTransfer.invalidate()
    }

    // MARK: - Enqueue

    func enqueue(
        video: VideoItem,
        cid: Int,
        partTitle: String?,
        pageIndex: Int,
        pageCount: Int,
        playURLData: PlayURLData?,
        variant: PlayVariant,
        includeExtras: Bool,
        api: BiliAPIClient?
    ) {
        let bvid = video.bvid
        let id = OfflineVideoEntry.entryID(bvid: bvid, cid: cid)
        if let existing = store.entry(id: id), existing.status == .completed {
            return
        }

        let videoCandidates: [URL] = {
            if let stream = variant.videoStream {
                return stream.playbackURLCandidates(cdnPreference: .automatic)
            }
            return [variant.videoURL].compactMap { $0 }
        }()
        let audioCandidates: [URL] = {
            if let stream = variant.audioStream {
                return stream.playbackURLCandidates(cdnPreference: .automatic)
            }
            return [variant.audioURL].compactMap { $0 }
        }()

        let (videoTrack, audioTrack) = Self.makeTrackMetadata(
            from: variant,
            videoCandidates: videoCandidates,
            audioCandidates: audioCandidates)

        let durationSeconds = video.pages?.first(where: { $0.cid == cid })?.duration ?? video.duration
        let coverURL = video.pic.flatMap { URL(string: $0.normalizedBiliURL()) }

        let entry = OfflineVideoEntry(
            bvid: bvid,
            aid: video.aid,
            cid: cid,
            title: video.title,
            partTitle: partTitle,
            pageIndex: pageIndex,
            pageCount: pageCount,
            uploaderName: video.owner?.name,
            uploaderMID: video.owner?.mid,
            durationSeconds: durationSeconds,
            quality: variant.quality,
            qualityLabel: BiliVideoQuality.title(for: variant.quality),
            audioQuality: variant.audioStream?.id,
            dynamicRangeRawValue: variant.dynamicRange.rawValue,
            coverRelativePath: nil,
            hasDanmaku: false,
            danmakuSegmentCount: 0,
            status: .queued,
            errorMessage: nil,
            createdAt: store.entry(id: id)?.createdAt ?? Date(),
            updatedAt: Date(),
            videoTrack: videoTrack,
            audioTrack: audioTrack,
            totalBytes: 0,
            lastPlaybackPosition: store.entry(id: id)?.lastPlaybackPosition ?? 0)

        let spec = DownloadSpec(
            bvid: bvid,
            cid: cid,
            pageNumber: pageIndex > 1 ? pageIndex : nil,
            preferredQuality: variant.quality,
            videoCandidates: videoCandidates,
            audioCandidates: audioCandidates,
            coverURL: coverURL,
            includeExtras: includeExtras,
            referer: "https://www.bilibili.com/video/\(bvid)/",
            api: api)

        _ = playURLData
        enqueue(entry: entry, spec: spec)
    }

    func enqueue(entry: OfflineVideoEntry, spec: DownloadSpec) {
        pausedOrCancelledIDs.remove(entry.id)
        resumeTasks.removeValue(forKey: entry.id)?.cancel()
        extrasTasks.removeValue(forKey: entry.id)?.cancel()
        specsByID[entry.id] = spec
        store.upsertEntry(entry)
        if activeTasks[entry.id] == nil, !pendingQueue.contains(entry.id) {
            pendingQueue.append(entry.id)
        }
        startNextIfCapacityAvailable()
    }

    nonisolated static func makeTrackMetadata(
        from variant: PlayVariant,
        videoCandidates: [URL],
        audioCandidates: [URL]
    ) -> (videoTrack: OfflineTrackMetadata, audioTrack: OfflineTrackMetadata?) {
        let isDASH = variant.audioURL != nil || variant.videoStream != nil
        let videoFileName = isDASH
            ? OfflineVideoCacheStore.videoFileName
            : OfflineVideoCacheStore.progressiveMovieFileName

        let videoHash = OfflineDownloadValidationPolicy.computeTrackIdentityHash(
            urlPath: videoCandidates.first?.path ?? "",
            id: variant.videoStream?.id ?? variant.quality,
            codecs: variant.videoStream?.codecs ?? variant.codec,
            bandwidth: variant.videoStream?.bandwidth ?? variant.bandwidth,
            initRange: variant.videoStream?.segmentBase?.initialization,
            indexRange: variant.videoStream?.segmentBase?.indexRange)

        let videoTrack = OfflineTrackMetadata(
            relativeFileName: videoFileName,
            expectedBytes: nil,
            downloadedBytes: 0,
            codec: variant.videoStream?.codecs ?? variant.codec,
            codecid: variant.videoStream?.codecid,
            bandwidth: variant.videoStream?.bandwidth ?? variant.bandwidth,
            width: variant.videoStream?.width,
            height: variant.videoStream?.height,
            frameRate: variant.videoStream?.frameRate ?? variant.frameRate,
            mimeType: variant.videoStream?.mimeType,
            initializationRange: variant.videoStream?.segmentBase?.initialization,
            indexRange: variant.videoStream?.segmentBase?.indexRange,
            etag: nil,
            identityHash: videoHash)

        let audioTrack: OfflineTrackMetadata? = {
            guard !audioCandidates.isEmpty else { return nil }
            let audioHash = OfflineDownloadValidationPolicy.computeTrackIdentityHash(
                urlPath: audioCandidates.first?.path ?? "",
                id: variant.audioStream?.id,
                codecs: variant.audioStream?.codecs,
                bandwidth: variant.audioStream?.bandwidth,
                initRange: variant.audioStream?.segmentBase?.initialization,
                indexRange: variant.audioStream?.segmentBase?.indexRange)
            return OfflineTrackMetadata(
                relativeFileName: OfflineVideoCacheStore.audioFileName,
                expectedBytes: nil,
                downloadedBytes: 0,
                codec: variant.audioStream?.codecs,
                codecid: variant.audioStream?.codecid,
                bandwidth: variant.audioStream?.bandwidth,
                width: nil,
                height: nil,
                frameRate: nil,
                mimeType: variant.audioStream?.mimeType,
                initializationRange: variant.audioStream?.segmentBase?.initialization,
                indexRange: variant.audioStream?.segmentBase?.indexRange,
                etag: nil,
                identityHash: audioHash)
        }()

        return (videoTrack, audioTrack)
    }

    // MARK: - Lifecycle Controls

    func pause(id: String) {
        pausedOrCancelledIDs.insert(id)
        pendingQueue.removeAll { $0 == id }
        resumeTasks.removeValue(forKey: id)?.cancel()
        if let task = activeTasks.removeValue(forKey: id) {
            task.cancel()
        }
        activeDownloadIDs.remove(id)
        if let existing = store.entry(id: id), existing.status == .downloading || existing.status == .queued {
            store.updateStatus(id: id, status: .paused, errorMessage: nil)
        }
        startNextIfCapacityAvailable()
    }

    func resume(id: String, api: BiliAPIClient? = nil) {
        guard let existing = store.entry(id: id), existing.status != .completed else { return }
        pausedOrCancelledIDs.remove(id)
        resumeTasks.removeValue(forKey: id)?.cancel()
        if let existingSpec = specsByID[id] {
            if let api, existingSpec.api == nil {
                specsByID[id] = DownloadSpec(
                    bvid: existingSpec.bvid,
                    cid: existingSpec.cid,
                    pageNumber: existingSpec.pageNumber,
                    preferredQuality: existingSpec.preferredQuality,
                    videoCandidates: existingSpec.videoCandidates,
                    audioCandidates: existingSpec.audioCandidates,
                    coverURL: existingSpec.coverURL,
                    includeExtras: existingSpec.includeExtras,
                    referer: existingSpec.referer,
                    api: api)
            }
            store.updateStatus(id: id, status: .queued, errorMessage: nil)
            if activeTasks[id] == nil, !pendingQueue.contains(id) {
                pendingQueue.append(id)
            }
            startNextIfCapacityAvailable()
            return
        }

        // After process restart, signed CDN URLs are intentionally not persisted; refresh via API.
        guard let api else {
            store.updateStatus(id: id, status: .failed, errorMessage: OfflineDownloadError.missingSourceMetadata.localizedDescription)
            return
        }
        store.updateStatus(id: id, status: .queued, errorMessage: nil)
        let resumeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.resumeTasks.removeValue(forKey: id) }
            do {
                let data = try await api.fetchPlayURL(
                    bvid: existing.bvid,
                    cid: existing.cid,
                    page: existing.pageIndex > 1 ? existing.pageIndex : nil,
                    preferredQuality: existing.quality)
                guard !Task.isCancelled, !self.pausedOrCancelledIDs.contains(id), var latestEntry = self.store.entry(id: id) else {
                    return
                }
                let variants = data.playVariants(
                    cdnPreference: .automatic,
                    codecPreference: .auto,
                    requiresHardwareDecode: false,
                    prefersBackupAudioURL: false)
                guard let chosen = variants.first(where: { $0.isPlayable && $0.quality == latestEntry.quality })
                    ?? variants.first(where: \.isPlayable)
                else {
                    self.store.updateStatus(id: id, status: .failed, errorMessage: OfflineDownloadError.noCandidateURLs.localizedDescription)
                    return
                }
                let videoCandidates = chosen.videoStream?.playbackURLCandidates(cdnPreference: .automatic)
                    ?? [chosen.videoURL].compactMap { $0 }
                let audioCandidates = chosen.audioStream?.playbackURLCandidates(cdnPreference: .automatic)
                    ?? [chosen.audioURL].compactMap { $0 }
                let (newVideoTrack, newAudioTrack) = Self.makeTrackMetadata(
                    from: chosen,
                    videoCandidates: videoCandidates,
                    audioCandidates: audioCandidates)

                let videoChanged = latestEntry.videoTrack?.identityHash != newVideoTrack.identityHash
                    || latestEntry.videoTrack?.relativeFileName != newVideoTrack.relativeFileName
                let audioChanged = latestEntry.audioTrack?.identityHash != newAudioTrack?.identityHash
                    || latestEntry.audioTrack?.relativeFileName != newAudioTrack?.relativeFileName

                if videoChanged || audioChanged {
                    let entryDir = self.store.entryDirectory(for: latestEntry)
                    let fm = FileManager.default
                    let staleFiles = [
                        latestEntry.videoTrack?.relativeFileName,
                        latestEntry.audioTrack?.relativeFileName,
                        newVideoTrack.relativeFileName,
                        newAudioTrack?.relativeFileName,
                    ].compactMap { $0 }
                    for fileName in Set(staleFiles) {
                        try? fm.removeItem(at: entryDir.appendingPathComponent("\(fileName).partial", isDirectory: false))
                        try? fm.removeItem(at: entryDir.appendingPathComponent("\(fileName).resume.json", isDirectory: false))
                        if videoChanged, fileName == latestEntry.videoTrack?.relativeFileName || fileName == newVideoTrack.relativeFileName {
                            try? fm.removeItem(at: entryDir.appendingPathComponent(fileName, isDirectory: false))
                        }
                        if audioChanged, fileName == latestEntry.audioTrack?.relativeFileName || fileName == newAudioTrack?.relativeFileName {
                            try? fm.removeItem(at: entryDir.appendingPathComponent(fileName, isDirectory: false))
                        }
                    }
                    latestEntry.quality = chosen.quality
                    latestEntry.qualityLabel = BiliVideoQuality.title(for: chosen.quality)
                    latestEntry.audioQuality = chosen.audioStream?.id
                    latestEntry.dynamicRangeRawValue = chosen.dynamicRange.rawValue
                    latestEntry.videoTrack = newVideoTrack
                    latestEntry.audioTrack = newAudioTrack
                    latestEntry.totalBytes = 0
                    latestEntry.updatedAt = Date()
                    self.store.upsertEntry(latestEntry)
                }

                let spec = DownloadSpec(
                    bvid: latestEntry.bvid,
                    cid: latestEntry.cid,
                    pageNumber: latestEntry.pageIndex > 1 ? latestEntry.pageIndex : nil,
                    preferredQuality: latestEntry.quality,
                    videoCandidates: videoCandidates,
                    audioCandidates: audioCandidates,
                    coverURL: nil,
                    includeExtras: latestEntry.hasDanmaku || latestEntry.coverRelativePath != nil,
                    referer: "https://www.bilibili.com/video/\(latestEntry.bvid)/",
                    api: api)
                self.specsByID[id] = spec
                if self.activeTasks[id] == nil, !self.pendingQueue.contains(id) {
                    self.pendingQueue.append(id)
                }
                self.startNextIfCapacityAvailable()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, !self.pausedOrCancelledIDs.contains(id), self.store.entry(id: id) != nil else {
                    return
                }
                self.store.updateStatus(id: id, status: .failed, errorMessage: error.localizedDescription)
            }
        }
        resumeTasks[id] = resumeTask
    }

    func retry(id: String, api: BiliAPIClient? = nil) {
        resume(id: id, api: api)
    }

    func cancel(id: String) {
        pausedOrCancelledIDs.insert(id)
        pendingQueue.removeAll { $0 == id }
        resumeTasks.removeValue(forKey: id)?.cancel()
        extrasTasks.removeValue(forKey: id)?.cancel()
        if let task = activeTasks.removeValue(forKey: id) {
            task.cancel()
        }
        activeDownloadIDs.remove(id)
        specsByID.removeValue(forKey: id)
        store.remove(ids: [id])
        startNextIfCapacityAvailable()
    }

    func delete(ids: Set<String>) {
        for id in ids {
            pausedOrCancelledIDs.insert(id)
            pendingQueue.removeAll { $0 == id }
            resumeTasks.removeValue(forKey: id)?.cancel()
            extrasTasks.removeValue(forKey: id)?.cancel()
            if let task = activeTasks.removeValue(forKey: id) {
                task.cancel()
            }
            activeDownloadIDs.remove(id)
            specsByID.removeValue(forKey: id)
        }
        store.remove(ids: ids)
        startNextIfCapacityAvailable()
    }

    func clearAll() {
        for (_, task) in resumeTasks {
            task.cancel()
        }
        resumeTasks.removeAll()
        for (_, task) in extrasTasks {
            task.cancel()
        }
        extrasTasks.removeAll()
        for (_, task) in activeTasks {
            task.cancel()
        }
        activeTasks.removeAll()
        activeDownloadIDs.removeAll()
        pendingQueue.removeAll()
        specsByID.removeAll()
        pausedOrCancelledIDs.removeAll()
        store.clearAll()
    }

    // MARK: - Scheduler

    private func startNextIfCapacityAvailable() {
        while activeTasks.count < maxConcurrentDownloads, !pendingQueue.isEmpty {
            let nextID = pendingQueue.removeFirst()
            guard !pausedOrCancelledIDs.contains(nextID),
                  let entry = store.entry(id: nextID),
                  entry.status != .completed,
                  let spec = specsByID[nextID]
            else {
                continue
            }
            startDownload(entry: entry, spec: spec)
        }
    }

    private func startDownload(entry: OfflineVideoEntry, spec: DownloadSpec) {
        let id = entry.id
        store.updateStatus(id: id, status: .downloading, errorMessage: nil)
        activeDownloadIDs.insert(id)
        let entryDir = store.ensureEntryDirectory(for: entry)
        let chunkSize = chunkSizeBytes
        let streamTransfer = streamTransfer
        let customExecutor = customExecutor

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let results: (videoResult: OfflineDownloadResult, audioResult: OfflineDownloadResult?)
                if let customExecutor {
                    results = try await customExecutor(entry, spec, entryDir) { [weak self] fraction, vDone, aDone, vExp, aExp in
                        Task { @MainActor [weak self] in
                            self?.store.updateProgress(
                                id: id,
                                fraction: fraction,
                                downloadedVideoBytes: vDone,
                                downloadedAudioBytes: aDone,
                                expectedVideoBytes: vExp,
                                expectedAudioBytes: aExp,
                                totalBytes: vDone + aDone)
                        }
                    }
                } else {
                    results = try await self.executeDefaultDownload(
                        entry: entry,
                        spec: spec,
                        entryDir: entryDir,
                        streamTransfer: streamTransfer,
                        chunkSizeBytes: chunkSize)
                }

                try Task.checkCancellation()
                guard !self.pausedOrCancelledIDs.contains(id), var updated = self.store.entry(id: id) else {
                    return
                }

                updated.videoTrack?.downloadedBytes = results.videoResult.downloadedBytes
                updated.videoTrack?.expectedBytes = results.videoResult.expectedBytes
                updated.videoTrack?.etag = results.videoResult.etag
                var totalBytes = results.videoResult.downloadedBytes
                if let audioResult = results.audioResult {
                    updated.audioTrack?.downloadedBytes = audioResult.downloadedBytes
                    updated.audioTrack?.expectedBytes = audioResult.expectedBytes
                    updated.audioTrack?.etag = audioResult.etag
                    totalBytes += audioResult.downloadedBytes
                }
                updated.totalBytes = totalBytes
                updated.status = .completed
                updated.errorMessage = nil
                updated.updatedAt = Date()
                self.store.upsertEntry(updated)
                self.activeTasks.removeValue(forKey: id)
                self.activeDownloadIDs.remove(id)
                self.specsByID.removeValue(forKey: id)
                self.startNextIfCapacityAvailable()

                if spec.includeExtras {
                    self.extrasTasks.removeValue(forKey: id)?.cancel()
                    let extrasTask = Task { @MainActor [weak self] in
                        guard let self else { return }
                        defer { self.extrasTasks.removeValue(forKey: id) }
                        await self.downloadExtrasSafely(for: updated, spec: spec, entryDir: entryDir)
                    }
                    self.extrasTasks[id] = extrasTask
                }
            } catch is CancellationError {
                self.activeTasks.removeValue(forKey: id)
                self.activeDownloadIDs.remove(id)
                self.startNextIfCapacityAvailable()
            } catch {
                self.activeTasks.removeValue(forKey: id)
                self.activeDownloadIDs.remove(id)
                if !self.pausedOrCancelledIDs.contains(id), self.store.entry(id: id) != nil {
                    self.store.updateStatus(id: id, status: .failed, errorMessage: error.localizedDescription)
                }
                self.startNextIfCapacityAvailable()
            }
        }
        activeTasks[id] = task
    }

    private func executeDefaultDownload(
        entry: OfflineVideoEntry,
        spec: DownloadSpec,
        entryDir: URL,
        streamTransfer: OfflineChunkedStreamTransfer,
        chunkSizeBytes: Int64
    ) async throws -> (videoResult: OfflineDownloadResult, audioResult: OfflineDownloadResult?) {
        guard let videoTrack = entry.videoTrack else {
            throw OfflineDownloadError.noCandidateURLs
        }
        let id = entry.id
        let hasAudioTrack = entry.audioTrack != nil
        let progressAccumulator = OfflineTrackProgressAccumulator(
            videoExpected: videoTrack.expectedBytes,
            audioExpected: entry.audioTrack?.expectedBytes,
            hasAudioTrack: hasAudioTrack)

        let videoResult = try await Self.downloadTrackWithFallback(
            candidates: spec.videoCandidates,
            referer: spec.referer,
            directory: entryDir,
            fileName: videoTrack.relativeFileName,
            identityHash: videoTrack.identityHash,
            chunkSizeBytes: chunkSizeBytes,
            streamTransfer: streamTransfer
        ) { [weak self] done, total in
            Task { [weak self] in
                let snapshot = await progressAccumulator.updateVideo(downloaded: done, expected: total)
                await MainActor.run { [weak self] in
                    self?.store.updateProgress(
                        id: id,
                        fraction: snapshot.fraction,
                        downloadedVideoBytes: snapshot.videoDone,
                        downloadedAudioBytes: snapshot.audioDone,
                        expectedVideoBytes: snapshot.videoExpected,
                        expectedAudioBytes: snapshot.audioExpected,
                        totalBytes: snapshot.videoDone + snapshot.audioDone)
                }
            }
        }

        var audioResult: OfflineDownloadResult?
        if let audioTrack = entry.audioTrack, !spec.audioCandidates.isEmpty {
            audioResult = try await Self.downloadTrackWithFallback(
                candidates: spec.audioCandidates,
                referer: spec.referer,
                directory: entryDir,
                fileName: audioTrack.relativeFileName,
                identityHash: audioTrack.identityHash,
                chunkSizeBytes: chunkSizeBytes,
                streamTransfer: streamTransfer
            ) { [weak self] done, total in
                Task { [weak self] in
                    let snapshot = await progressAccumulator.updateAudio(downloaded: done, expected: total)
                    await MainActor.run { [weak self] in
                        self?.store.updateProgress(
                            id: id,
                            fraction: snapshot.fraction,
                            downloadedVideoBytes: snapshot.videoDone,
                            downloadedAudioBytes: snapshot.audioDone,
                            expectedVideoBytes: snapshot.videoExpected,
                            expectedAudioBytes: snapshot.audioExpected,
                            totalBytes: snapshot.videoDone + snapshot.audioDone)
                    }
                }
            }
        }

        return (videoResult, audioResult)
    }

    private nonisolated static func downloadTrackWithFallback(
        candidates: [URL],
        referer: String,
        directory: URL,
        fileName: String,
        identityHash: String,
        chunkSizeBytes: Int64,
        streamTransfer: OfflineChunkedStreamTransfer,
        onProgress: @escaping @Sendable (Int64, Int64?) -> Void
    ) async throws -> OfflineDownloadResult {
        guard !candidates.isEmpty else {
            throw OfflineDownloadError.noCandidateURLs
        }
        let writer = OfflineChunkWriter(directory: directory, finalFileName: fileName, identityHash: identityHash)
        var lastError: Error = OfflineDownloadError.noCandidateURLs

        for url in candidates {
            try Task.checkCancellation()
            do {
                let result = try await downloadTrackFromURL(
                    url: url,
                    referer: referer,
                    writer: writer,
                    chunkSizeBytes: chunkSizeBytes,
                    streamTransfer: streamTransfer,
                    onProgress: onProgress)
                return result
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    private nonisolated static func downloadTrackFromURL(
        url: URL,
        referer: String,
        writer: OfflineChunkWriter,
        chunkSizeBytes: Int64,
        streamTransfer: OfflineChunkedStreamTransfer,
        onProgress: @escaping @Sendable (Int64, Int64?) -> Void
    ) async throws -> OfflineDownloadResult {
        let resumeState = await writer.prepareForResume()
        var offset = resumeState?.committedBytes ?? 0
        var totalBytes = resumeState?.expectedBytes
        var etag = resumeState?.etag

        if let totalBytes, offset >= totalBytes, totalBytes > 0 {
            return try await writer.finalize()
        }

        var didResetAfter416 = false
        let streamingFlushThreshold = Int(min(chunkSizeBytes, 512 * 1024))

        while true {
            try Task.checkCancellation()
            let endInclusive: Int64
            if let totalBytes, totalBytes > 0 {
                endInclusive = min(offset + chunkSizeBytes - 1, totalBytes - 1)
            } else {
                endInclusive = offset + chunkSizeBytes - 1
            }

            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue(referer, forHTTPHeaderField: "Referer")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            request.setValue("bytes=\(offset)-\(endInclusive)", forHTTPHeaderField: "Range")
            if offset > 0, let strongETag = Self.normalizedStrongIfRangeETag(etag) {
                request.setValue(strongETag, forHTTPHeaderField: "If-Range")
            }

            let transfer = try await streamTransfer.start(request: request)
            defer { transfer.cancel() }
            let http = transfer.response

            if http.statusCode == 416 {
                if let totalBytes, totalBytes > 0, offset >= totalBytes {
                    return try await writer.finalize()
                }
                let contentRange = http.value(forHTTPHeaderField: "Content-Range")
                if let slash = contentRange?.split(separator: "/").last,
                   let serverTotal = Int64(slash.trimmingCharacters(in: .whitespaces)),
                   serverTotal > 0, offset >= serverTotal
                {
                    return try await writer.finalize()
                }
                guard !didResetAfter416 else {
                    throw OfflineDownloadError.invalidHTTPStatus(416)
                }
                didResetAfter416 = true
                await writer.resetForFreshDownload()
                offset = 0
                totalBytes = nil
                etag = nil
                continue
            }

            guard http.statusCode == 200 || http.statusCode == 206 else {
                throw OfflineDownloadError.invalidHTTPStatus(http.statusCode)
            }

            let contentRange = http.value(forHTTPHeaderField: "Content-Range")
            let etagHeader = http.value(forHTTPHeaderField: "ETag")
            let contentLength: Int64? = {
                if let raw = http.value(forHTTPHeaderField: "Content-Length"), let parsed = Int64(raw) {
                    return parsed
                }
                return http.expectedContentLength > 0 ? http.expectedContentLength : nil
            }()

            if http.statusCode == 200 {
                var buffer = Data()
                buffer.reserveCapacity(streamingFlushThreshold)
                var isFirstChunk = true
                var receivedAnyBytes = false

                for try await chunk in transfer.chunks {
                    transfer.didConsume(byteCount: chunk.count)
                    try Task.checkCancellation()
                    guard !chunk.isEmpty else { continue }
                    buffer.append(chunk)
                    if buffer.count >= streamingFlushThreshold {
                        let progress = try await writer.appendStreaming200Chunk(
                            data: buffer,
                            isFirstChunk: isFirstChunk,
                            etagHeader: etagHeader,
                            contentLengthHeader: contentLength)
                        isFirstChunk = false
                        receivedAnyBytes = true
                        offset = progress.committed
                        if let total = progress.total {
                            totalBytes = total
                        }
                        if let etagHeader, !etagHeader.isEmpty {
                            etag = etagHeader
                        }
                        onProgress(offset, totalBytes)
                        buffer.removeAll(keepingCapacity: true)
                    }
                }

                if !buffer.isEmpty {
                    let progress = try await writer.appendStreaming200Chunk(
                        data: buffer,
                        isFirstChunk: isFirstChunk,
                        etagHeader: etagHeader,
                        contentLengthHeader: contentLength)
                    receivedAnyBytes = true
                    offset = progress.committed
                    if let total = progress.total {
                        totalBytes = total
                    }
                    if let etagHeader, !etagHeader.isEmpty {
                        etag = etagHeader
                    }
                    onProgress(offset, totalBytes)
                }

                guard receivedAnyBytes, offset > 0 else {
                    throw OfflineDownloadError.invalidMediaHeader
                }
                if let contentLength, contentLength > 0, offset < contentLength {
                    throw OfflineDownloadError.invalidContentRange
                }
                return try await writer.finalize()
            }

            let maxChunkBytes = Int(min(chunkSizeBytes * 2, 16 * 1024 * 1024))
            var data = Data()
            if let contentLength, contentLength > 0, contentLength <= Int64(maxChunkBytes) {
                data.reserveCapacity(Int(contentLength))
            }
            for try await chunk in transfer.chunks {
                transfer.didConsume(byteCount: chunk.count)
                try Task.checkCancellation()
                guard !chunk.isEmpty else { continue }
                if data.count + chunk.count > maxChunkBytes {
                    throw OfflineDownloadError.invalidContentRange
                }
                data.append(chunk)
            }

            if data.isEmpty {
                throw OfflineDownloadError.invalidContentRange
            }

            let progress = try await writer.appendChunk(
                data: data,
                statusCode: http.statusCode,
                contentRangeHeader: contentRange,
                etagHeader: etagHeader,
                requestedOffset: offset,
                contentLengthHeader: contentLength)

            offset = progress.committed
            if let total = progress.total {
                totalBytes = total
            }
            if let etagHeader, !etagHeader.isEmpty {
                etag = etagHeader
            }
            onProgress(offset, totalBytes)

            if let totalBytes, totalBytes > 0, offset >= totalBytes {
                return try await writer.finalize()
            }
        }
    }

    // MARK: - Extras (Cover & Danmaku — best-effort, never fail video)

    /// Validates an ETag for `If-Range` per RFC 9110 §13.1.5 (trims whitespace, rejects weak `W/`/`w/` and control/CRLF bytes).
    nonisolated static func normalizedStrongIfRangeETag(_ rawETag: String?) -> String? {
        guard let trimmed = rawETag?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              !trimmed.hasPrefix("W/"),
              !trimmed.hasPrefix("w/"),
              !trimmed.utf8.contains(where: { $0 < 0x20 || $0 == 0x7F })
        else {
            return nil
        }
        return trimmed
    }

    private func isEntryStillActiveForExtras(_ id: String) -> Bool {
        !Task.isCancelled && !pausedOrCancelledIDs.contains(id) && store.entry(id: id) != nil
    }

    private func downloadExtrasSafely(for entry: OfflineVideoEntry, spec: DownloadSpec, entryDir: URL) async {
        guard isEntryStillActiveForExtras(entry.id) else { return }
        var coverRelativePath = entry.coverRelativePath
        var savedDanmakuCount = entry.danmakuSegmentCount

        if let coverURL = spec.coverURL, isEntryStillActiveForExtras(entry.id) {
            do {
                var request = URLRequest(url: coverURL)
                request.setValue(spec.referer, forHTTPHeaderField: "Referer")
                let (data, response) = try await session.data(for: request)
                guard isEntryStillActiveForExtras(entry.id) else { return }
                if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), !data.isEmpty {
                    let coverFile = entryDir.appendingPathComponent(OfflineVideoCacheStore.coverFileName, isDirectory: false)
                    try await Task.detached(priority: .utility) {
                        try data.write(to: coverFile, options: .atomic)
                    }.value
                    coverRelativePath = OfflineVideoCacheStore.coverFileName
                }
            } catch {
                // Best-effort: cover download failure never fails cached video.
            }
        }

        if let api = spec.api, isEntryStillActiveForExtras(entry.id) {
            let duration = Double(entry.durationSeconds ?? 0)
            let segmentCount = max(1, duration > 0 ? Int(ceil(duration / Self.danmakuSegmentDuration)) : 1)
            let boundedCount = min(segmentCount, 30)
            let cid = entry.cid
            let entryID = entry.id
            let store = self.store
            let snapshotEntry = entry

            var succeededSegments = 0
            var nextIndex = 1
            while nextIndex <= boundedCount {
                guard isEntryStillActiveForExtras(entryID) else { return }
                let batchEnd = min(nextIndex + Self.maxConcurrentDanmakuSegments - 1, boundedCount)
                let batch = Array(nextIndex...batchEnd)
                nextIndex = batchEnd + 1
                await withTaskGroup(of: Bool.self) { group in
                    for segIndex in batch {
                        group.addTask(priority: .utility) { [weak self] in
                            do {
                                let result = try await api.fetchDanmakuSegmentWithState(
                                    cid: cid,
                                    segmentIndex: segIndex,
                                    priority: URLSessionTask.lowPriority)
                                let stillAlive = await MainActor.run { [weak self] in
                                    self?.isEntryStillActiveForExtras(entryID) ?? false
                                }
                                guard stillAlive else { return false }
                                try await store.saveDanmakuSegment(result.items, for: snapshotEntry, segmentIndex: segIndex)
                                return true
                            } catch {
                                return false
                            }
                        }
                    }
                    for await ok in group where ok {
                        succeededSegments += 1
                    }
                }
            }
            savedDanmakuCount = succeededSegments
        }

        guard isEntryStillActiveForExtras(entry.id), var latest = store.entry(id: entry.id) else { return }
        latest.coverRelativePath = coverRelativePath
        latest.hasDanmaku = savedDanmakuCount > 0
        latest.danmakuSegmentCount = savedDanmakuCount
        latest.updatedAt = Date()
        store.upsertEntry(latest)
    }
}

private nonisolated struct OfflineProgressSnapshot: Sendable {
    let fraction: Double
    let videoDone: Int64
    let audioDone: Int64
    let videoExpected: Int64?
    let audioExpected: Int64?
}

private actor OfflineTrackProgressAccumulator {
    private var videoDone: Int64 = 0
    private var audioDone: Int64 = 0
    private var videoExpected: Int64?
    private var audioExpected: Int64?
    private let hasAudioTrack: Bool

    init(videoExpected: Int64?, audioExpected: Int64?, hasAudioTrack: Bool) {
        self.videoExpected = videoExpected
        self.audioExpected = audioExpected
        self.hasAudioTrack = hasAudioTrack
    }

    func updateVideo(downloaded: Int64, expected: Int64?) -> OfflineProgressSnapshot {
        videoDone = downloaded
        if let expected { videoExpected = expected }
        return makeSnapshot()
    }

    func updateAudio(downloaded: Int64, expected: Int64?) -> OfflineProgressSnapshot {
        audioDone = downloaded
        if let expected { audioExpected = expected }
        return makeSnapshot()
    }

    private func makeSnapshot() -> OfflineProgressSnapshot {
        let fraction: Double
        if let vE = videoExpected, let aE = audioExpected, (vE + aE) > 0 {
            fraction = Double(videoDone + audioDone) / Double(vE + aE)
        } else if !hasAudioTrack, let vE = videoExpected, vE > 0 {
            fraction = Double(videoDone) / Double(vE)
        } else if let vE = videoExpected, vE > 0 {
            fraction = (Double(videoDone) / Double(vE)) * 0.85
        } else {
            fraction = 0
        }
        return OfflineProgressSnapshot(
            fraction: fraction,
            videoDone: videoDone,
            audioDone: audioDone,
            videoExpected: videoExpected,
            audioExpected: audioExpected)
    }
}
