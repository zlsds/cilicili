import Foundation
import Network
import os
import QuartzCore
import Security

/// Feature gate for the opt-in MPV video-only stable HTTP Range relay.
/// Default is OFF so direct MPV playback remains unchanged unless explicitly enabled.
nonisolated enum MPVStableVideoRangeRelayPolicy {
    static let storageKey = "cc.bili.playback.mpvStableVideoRangeRelayEnabled.v1"
    static let defaultIsEnabled = false
    static let maxActiveConnections = 4
    static let maxHeaderBytes = 64 * 1024
    static let maxTotalSessionResumes = 6
    static let maxRedirects = 5
    static let preflightTimeoutNanoseconds: UInt64 = 2_500_000_000
    /// Strictly below downstream MPV `stream-lavf-o` `rw_timeout=6s` (shared audio/video, untouched).
    static let remoteStallTimeoutSeconds: TimeInterval = 2.2
    /// Total fault-relative recovery budget leaving margin before downstream MPV `rw_timeout=6s`.
    static let recoveryBudgetSeconds: TimeInterval = 4.2
    /// Streaming resource timeout (7 days): prevents URLSession's shared 18s absolute cap
    /// from aborting healthy long-lived buffered/backpressured MPV video downloads.
    static let streamingResourceTimeoutSeconds: TimeInterval = 604_800

    static func stored(in userDefaults: UserDefaults = .standard) -> Bool {
        userDefaults.object(forKey: storageKey) as? Bool ?? defaultIsEnabled
    }
}

/// Explicit representation and session scope bound to a single relay instance.
/// Approved URLs come strictly from the selected `DASHStream` representation.
nonisolated struct MPVStableVideoRangeRelayScope: Equatable, Sendable {
    let sessionID: String
    let accountScope: String?
    let representationID: String
    let approvedURLs: [URL]

    static func make(
        source: PlayerStreamSource,
        selectedVideoURL: URL,
        sessionID: String = UUID().uuidString,
        accountScope: String? = nil
    ) -> MPVStableVideoRangeRelayScope? {
        guard source.playbackContentMode == .video,
              !source.isLiveStream,
              let stream = source.videoStream,
              DASHAudioRecovery.accepts(selectedVideoURL)
        else { return nil }

        let advertised = ([URL(string: stream.baseURL)].compactMap { $0 } + stream.backupPlayURLs)
        guard advertised.contains(selectedVideoURL) else { return nil }

        var seen = Set<URL>()
        let approved = ([selectedVideoURL] + advertised).filter {
            DASHAudioRecovery.accepts($0) && seen.insert($0).inserted
        }
        guard !approved.isEmpty else { return nil }

        let repID = "id=\(stream.id.map(String.init) ?? "-");codecs=\(stream.codecs ?? "-");bw=\(stream.bandwidth.map(String.init) ?? "-")"
        return MPVStableVideoRangeRelayScope(
            sessionID: sessionID, accountScope: accountScope, representationID: repID, approvedURLs: approved)
    }
}

/// Minimal video-only loopback HTTP Range relay for MPV.
/// Reuses `HLSLoopbackEndpointPolicy`, `HLSProxyRequest`, `HLSProxyHTTPResponseBuilder`, `HTTPByteRange`,
/// `HLSRemoteRangeStreamer.streamResilient`, `HLSRemoteRangeSystemTransport`, `HLSRemoteObjectIdentityValidator`,
/// and `DASHAudioRecovery` (no duplicated URLSession delegate, parser, or cache; `cacheLimit: 0`).
nonisolated final class MPVStableVideoRangeRelay: @unchecked Sendable {
    let scope: MPVStableVideoRangeRelayScope
    private let routePath: String
    private let upstreamHeaders: [String: String]
    private let listener: NWListener
    private let queue: DispatchQueue
    private let transport: any HLSRemoteRangeTransport
    private let ownedTransport: MPVRelayRangeTransport?

    /// Immutable identity pinned once from the approved anchor URL before exposing the local relay URL.
    nonisolated struct PinnedObjectDescriptor: Equatable, Sendable {
        let anchorURL: URL
        let totalLength: Int64
        let strongETag: String
        let contentType: String?
    }

    private struct State: Sendable {
        var isClosed = false
        var isStarted = false
        var startContinuation: CheckedContinuation<URL, Error>?
        var startDeadlineWorkItem: DispatchWorkItem?
        var activeTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
        var activeConnections: [ObjectIdentifier: NWConnection] = [:]
        var pinnedDescriptor: PinnedObjectDescriptor?
        var stickyURL: URL?
        var totalSessionResumes = 0
    }
    private let localPaceMeter = HLSTransferPaceMeter()
    private let stateLock = OSAllocatedUnfairLock(initialState: State())

    private struct NWOutputSink: HLSRangeOutputSink {
        let connection: NWConnection
        func write(_ data: Data) async throws {
            guard !data.isEmpty else { return }
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                connection.send(content: data, completion: .contentProcessed { error in
                    if let error { cont.resume(throwing: error) } else { cont.resume() }
                })
            }
        }
        func close() { connection.cancel() }
    }

    init(
        scope: MPVStableVideoRangeRelayScope,
        httpHeaders: [String: String],
        transport: (any HLSRemoteRangeTransport)? = nil
    ) throws {
        self.scope = scope
        self.routePath = "/mpv-video/\(Self.generateToken()).mp4"
        self.upstreamHeaders = DASHAudioRecovery.mediaHeaders(httpHeaders)
        self.listener = try NWListener(using: HLSLoopbackEndpointPolicy.tcpListenerParameters(), on: .any)
        self.queue = DispatchQueue(label: "cc.bili.mpv-range-relay", qos: .userInitiated)
        if let transport {
            self.transport = transport
            self.ownedTransport = nil
        } else {
            let relayTransport = MPVRelayRangeTransport()
            self.transport = relayTransport
            self.ownedTransport = relayTransport
        }
    }

    deinit { stop() }

    private func finishStart(_ result: Result<URL, Error>) {
        let claimed = stateLock.withLock { state -> (CheckedContinuation<URL, Error>?, DispatchWorkItem?) in
            let cont = state.startContinuation
            state.startContinuation = nil
            let item = state.startDeadlineWorkItem
            state.startDeadlineWorkItem = nil
            return (cont, item)
        }
        claimed.1?.cancel()
        claimed.0?.resume(with: result)
    }

    func start() async throws -> URL {
        let claimedStart = stateLock.withLock { state -> Bool in
            guard !state.isClosed, !state.isStarted else { return false }
            state.isStarted = true
            return true
        }
        guard claimedStart else {
            throw CancellationError()
        }
        let wholeStartDeadlineAt = CACurrentMediaTime() + (Double(MPVStableVideoRangeRelayPolicy.preflightTimeoutNanoseconds) / 1_000_000_000)
        // Probe the approved anchor URL once with a strict short total deadline before opening
        // the loopback listener. If it fails or lacks a strong quoted ETag + valid total, fail
        // closed so MPV falls back to the unchanged direct path (for the current generation only).
        var descriptor: PinnedObjectDescriptor?
        do {
            let timed = try await withTaskCancellationHandler {
                try await PendingTaskDeadline.value(within: MPVStableVideoRangeRelayPolicy.preflightTimeoutNanoseconds) {
                    await self.probeAnchor()
                }
            } onCancel: {
                self.stop()
            }
            if let outer = timed, let resolved = outer {
                descriptor = resolved
            }
        } catch {
            descriptor = nil
        }
        guard let descriptor else {
            stop()
            throw PlayerEngineError.unsupportedMedia
        }
        let remainingNanoseconds = UInt64(max(0.05, wholeStartDeadlineAt - CACurrentMediaTime()) * 1_000_000_000)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let shouldStart = stateLock.withLock { state -> Bool in
                    guard !state.isClosed, !Task.isCancelled, state.pinnedDescriptor == nil else { return false }
                    state.pinnedDescriptor = descriptor
                    state.stickyURL = descriptor.anchorURL
                    state.startContinuation = continuation
                    let deadlineItem = DispatchWorkItem { [weak self] in
                        self?.stop()
                    }
                    state.startDeadlineWorkItem = deadlineItem
                    queue.asyncAfter(deadline: .now() + .nanoseconds(Int(clamping: remainingNanoseconds)), execute: deadlineItem)
                    return true
                }
                guard shouldStart else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                listener.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        let isClosed = self.stateLock.withLock { $0.isClosed }
                        guard !isClosed,
                              let port = self.listener.port,
                              let url = URL(string: "http://127.0.0.1:\(port.rawValue)\(self.routePath)") else {
                            self.stop()
                            return
                        }
                        self.finishStart(.success(url))
                    case .failed(let error):
                        self.finishStart(.failure(error))
                        self.stop()
                    case .waiting(let error):
                        self.finishStart(.failure(error))
                        self.stop()
                    case .cancelled:
                        self.finishStart(.failure(CancellationError()))
                    default: break
                    }
                }
                listener.newConnectionHandler = { [weak self] in self?.handleConnection($0) }
                listener.start(queue: queue)
            }
        } onCancel: {
            self.stop()
        }
    }

    func stop() {
        let toCancel = stateLock.withLock { state -> (
            [Task<Void, Never>], [NWConnection], CheckedContinuation<URL, Error>?, DispatchWorkItem?
        ) in
            guard !state.isClosed else { return ([], [], nil, nil) }
            state.isClosed = true
            let tasks = Array(state.activeTasks.values)
            let conns = Array(state.activeConnections.values)
            state.activeTasks.removeAll(keepingCapacity: false)
            state.activeConnections.removeAll(keepingCapacity: false)
            let cont = state.startContinuation
            state.startContinuation = nil
            let item = state.startDeadlineWorkItem
            state.startDeadlineWorkItem = nil
            return (tasks, conns, cont, item)
        }
        toCancel.3?.cancel()
        toCancel.2?.resume(throwing: CancellationError())
        toCancel.0.forEach { $0.cancel() }
        toCancel.1.forEach { $0.stateUpdateHandler = nil; $0.cancel() }
        listener.stateUpdateHandler = nil
        listener.newConnectionHandler = nil
        listener.cancel()
        ownedTransport?.invalidate()
    }

    private func handleConnection(_ connection: NWConnection) {
        guard HLSLoopbackEndpointPolicy.allows(connection.endpoint) else { return connection.cancel() }
        let id = ObjectIdentifier(connection)
        let accepted = stateLock.withLock { state -> Bool in
            guard !state.isClosed, state.activeConnections.count < MPVStableVideoRangeRelayPolicy.maxActiveConnections
            else { return false }
            state.activeConnections[id] = connection
            return true
        }
        guard accepted else { return connection.cancel() }
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            if case .cancelled = state { connection?.stateUpdateHandler = nil; self?.releaseConnection(id) }
            else if case .failed = state { connection?.stateUpdateHandler = nil; self?.releaseConnection(id) }
        }
        connection.start(queue: queue)
        receiveHeaders(from: connection, id: id, buffer: Data())
    }

    private func releaseConnection(_ id: ObjectIdentifier) {
        let removed = stateLock.withLock { ( $0.activeTasks.removeValue(forKey: id), $0.activeConnections.removeValue(forKey: id) ) }
        removed.0?.cancel()
        removed.1?.stateUpdateHandler = nil
        removed.1?.cancel()
    }

    private func receiveHeaders(from connection: NWConnection, id: ObjectIdentifier, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return connection.cancel() }
            if error != nil { return self.releaseConnection(id) }
            var acc = buffer
            if let data { acc.append(data) }
            if let end = acc.range(of: Data("\r\n\r\n".utf8)) {
                let raw = Data(acc[..<end.upperBound])
                let task = Task(priority: .userInitiated) { [weak self] in
                    guard let self else { return }
                    await self.serve(rawRequest: raw, connection: connection)
                    self.releaseConnection(id)
                }
                let cancelNow = self.stateLock.withLock { state -> Bool in
                    guard !state.isClosed, state.activeConnections[id] != nil else { return true }
                    state.activeTasks[id] = task
                    return false
                }
                if cancelNow { task.cancel() }
            } else if isComplete || acc.count > MPVStableVideoRangeRelayPolicy.maxHeaderBytes {
                Task { await self.sendError(400, reason: "Bad Request", to: connection); self.releaseConnection(id) }
            } else {
                self.receiveHeaders(from: connection, id: id, buffer: acc)
            }
        }
    }

    private func serve(rawRequest: Data, connection: NWConnection) async {
        guard let request = HLSProxyRequest(data: rawRequest) else {
            return await sendError(400, reason: "Bad Request", to: connection)
        }
        guard Self.constantTimeEquals(request.path, routePath) else {
            return await sendError(404, reason: "Not Found", to: connection)
        }
        guard request.method == "GET" || request.method == "HEAD" else {
            return await sendError(405, reason: "Method Not Allowed", to: connection)
        }
        guard !Self.hasInvalidRawRangeHeader(rawRequest) else {
            return await sendError(416, reason: "Range Not Satisfiable", to: connection)
        }
        let snapshot = stateLock.withLock { ($0.pinnedDescriptor, $0.stickyURL, $0.totalSessionResumes) }
        guard let descriptor = snapshot.0 else {
            return await sendError(502, reason: "Bad Gateway", to: connection)
        }
        guard let resolved = Self.resolveRange(request.range, totalLength: descriptor.totalLength) else {
            return await sendError(416, reason: "Range Not Satisfiable", to: connection)
        }

        let response = HLSProxyHTTPResponseBuilder.dataResponse(
            contentType: descriptor.contentType ?? "video/mp4",
            request: request,
            responseLength: resolved.length,
            totalLength: request.range == nil ? nil : descriptor.totalLength,
            servedRange: request.range == nil ? nil : resolved,
            closesConnection: true)
        var headerData = response.headerData
        if let rangeEnd = headerData.range(of: Data("\r\n\r\n".utf8)) {
            headerData.insert(contentsOf: "\r\nETag: \(descriptor.strongETag)".utf8, at: rangeEnd.lowerBound)
        }

        let sink = NWOutputSink(connection: connection)
        if request.method == "HEAD" {
            try? await sink.write(headerData)
            sink.close()
            return
        }

        let preferredPrimary = snapshot.1.flatMap { scope.approvedURLs.contains($0) ? $0 : nil } ?? descriptor.anchorURL
        let fallbackURLs = scope.approvedURLs.filter { $0 != preferredPrimary }
        let approvedSet = Set(scope.approvedURLs)
        let chargeResume: @Sendable () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.stateLock.withLock { state in
                guard !state.isClosed, state.totalSessionResumes < MPVStableVideoRangeRelayPolicy.maxTotalSessionResumes
                else { return false }
                state.totalSessionResumes += 1
                return true
            }
        }
        let markSticky: @Sendable (URL) -> Void = { [weak self] verifiedURL in
            guard let self, approvedSet.contains(verifiedURL) else { return }
            self.stateLock.withLock { state in
                if !state.isClosed { state.stickyURL = verifiedURL }
            }
        }
        let policy = HLSRemoteIdentityPolicy(
            expectedTotalLength: descriptor.totalLength,
            expectedStrongETag: descriptor.strongETag,
            requireStrongETagForResume: true,
            requireStrict206: true,
            recoveryBudgetSeconds: MPVStableVideoRangeRelayPolicy.recoveryBudgetSeconds,
            disableProgressSlowdown: true,
            recordGlobalPaceMetrics: false,
            maxResumes: HLSMidStreamResumePolicy.maxMidStreamResumes,
            stallTimeoutSeconds: MPVStableVideoRangeRelayPolicy.remoteStallTimeoutSeconds,
            requestTimeoutSeconds: MPVStableVideoRangeRelayPolicy.remoteStallTimeoutSeconds,
            onBeforeResumeAttempt: chargeResume,
            onVerifiedLegDelivered: markSticky)
        do {
            // Cache intentionally omitted (cacheLimit: 0): VideoRangeCache.shared keys by URL path only.
            _ = try await HLSRemoteRangeStreamer.streamResilient(
                range: resolved,
                from: preferredPrimary,
                fallbackURLs: fallbackURLs,
                headers: upstreamHeaders,
                responseHeader: headerData,
                sink: sink,
                cacheLimit: 0,
                closesConnection: true,
                paceMeter: localPaceMeter,
                transport: transport,
                identityPolicy: policy)
        } catch HLSRangeStreamError.responseAlreadyStarted {
            sink.close()
        } catch is CancellationError {
            sink.close()
        } catch {
            await sendError(502, reason: "Bad Gateway", to: connection)
        }
    }

    private func probeAnchor() async -> PinnedObjectDescriptor? {
        guard !Task.isCancelled, let anchorURL = scope.approvedURLs.first else { return nil }
        let probeRange = HTTPByteRange(start: 0, endInclusive: 0)
        let req = HLSRemoteRangeStreamer.makeRangeRequest(
            url: anchorURL, range: probeRange, headers: upstreamHeaders, forceIdentityEncoding: true)
        let leg = transport.start(request: req)
        defer { leg.cancel() }
        guard let response = try? await leg.response(),
              let validated = try? HLSRemoteObjectIdentityValidator.validateStrict(
                  response, requestedRange: probeRange, expectedTotalLength: nil,
                  expectedStrongETag: nil, requireStrongETag: true, requireStrict206: true),
              let strongETag = validated.strongETag,
              let total = validated.totalLength, total > 0
        else { return nil }
        return PinnedObjectDescriptor(
            anchorURL: anchorURL, totalLength: total, strongETag: strongETag, contentType: validated.contentType)
    }

    /// Resolves `HTTPByteRange` strictly against `totalLength`, returning `nil` (416) instead of clamping out-of-bounds starts.
    static func resolveRange(_ range: HTTPByteRange?, totalLength: Int64) -> HTTPByteRange? {
        guard totalLength > 0 else { return nil }
        guard let range else { return HTTPByteRange(start: 0, endInclusive: totalLength - 1) }
        if range.start < 0 && range.endInclusive == -1 {
            let suffix = min(-range.start, totalLength)
            return suffix > 0 ? HTTPByteRange(start: totalLength - suffix, endInclusive: totalLength - 1) : nil
        }
        guard range.start >= 0, range.start < totalLength, range.endInclusive >= range.start else { return nil }
        return HTTPByteRange(start: range.start, endInclusive: min(range.endInclusive, totalLength - 1))
    }

    private static func hasInvalidRawRangeHeader(_ rawRequest: Data) -> Bool {
        guard let text = String(data: rawRequest, encoding: .utf8) else { return true }
        var rangeValues: [String] = []
        for line in text.components(separatedBy: "\r\n").dropFirst() {
            guard !line.isEmpty, let colon = line.firstIndex(of: ":") else { continue }
            if line[..<colon].trimmingCharacters(in: .whitespaces).lowercased() == "range" {
                rangeValues.append(line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
            }
        }
        guard !rangeValues.isEmpty else { return false }
        guard rangeValues.count == 1 else { return true }
        let value = rangeValues[0]
        guard value.utf8.count > 6, value.prefix(6).lowercased() == "bytes=" else { return true }
        let spec = String(value.dropFirst(6))
        guard !spec.isEmpty, !spec.contains(","), !spec.contains("+"),
              spec.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2D })
        else { return true }
        return HTTPByteRange(httpHeaderValue: value) == nil
    }

    private func sendError(_ statusCode: Int, reason: String, to connection: NWConnection) async {
        let built = HLSProxyHTTPResponseBuilder.errorResponse(statusCode: statusCode, reason: reason)
        var packet = built.response.headerData
        packet.append(built.body)
        try? await NWOutputSink(connection: connection).write(packet)
        connection.cancel()
    }

    private static func generateToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8), b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count { diff |= a[i] ^ b[i] }
        return diff == 0
    }
}

/// MPV-only streaming `HLSRemoteRangeTransport` reusing `HLSRemoteRangeStreamHandler`.
/// Removes the shared 18s absolute `timeoutIntervalForResource` cap for healthy long-lived
/// buffered downloads and enforces an explicit HTTPS/host allowlist on redirects without
/// altering `HLSRemoteRangeSystemTransport.shared` (AVPlayer HLS).
nonisolated private final class MPVRelayRangeTransport: NSObject, URLSessionDataDelegate, HLSRemoteRangeTransport, @unchecked Sendable {
    private struct Registry {
        var isInvalidated = false
        var handlers: [ObjectIdentifier: HLSRemoteRangeStreamHandler] = [:]
        var redirectCounts: [ObjectIdentifier: Int] = [:]
    }
    private let registry = OSAllocatedUnfairLock(initialState: Registry())
    private let delegateQueue: OperationQueue
    private var activeSession: URLSession!

    override init() {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 2
        queue.qualityOfService = .userInitiated
        self.delegateQueue = queue
        super.init()
        let config = BiliURLSessionFactory.makePlaybackStreamingConfiguration()
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.timeoutIntervalForRequest = MPVStableVideoRangeRelayPolicy.remoteStallTimeoutSeconds
        config.timeoutIntervalForResource = MPVStableVideoRangeRelayPolicy.streamingResourceTimeoutSeconds
        self.activeSession = URLSession(configuration: config, delegate: self, delegateQueue: queue)
    }

    private final class StreamHandle: HLSRemoteRangeTransportStream, @unchecked Sendable {
        let task: URLSessionDataTask
        let handler: HLSRemoteRangeStreamHandler
        weak var owner: MPVRelayRangeTransport?
        private let cancelled = OSAllocatedUnfairLock(initialState: false)
        init(task: URLSessionDataTask, handler: HLSRemoteRangeStreamHandler, owner: MPVRelayRangeTransport) {
            self.task = task
            self.handler = handler
            self.owner = owner
        }
        var chunks: AsyncThrowingStream<Data, Error> { handler.chunks }
        func response() async throws -> URLResponse {
            try await withTaskCancellationHandler {
                try await handler.response()
            } onCancel: {
                cancel()
            }
        }
        func cancel() {
            guard cancelled.withLock({ guard !$0 else { return false }; $0 = true; return true }) else { return }
            handler.cancelStream()
            task.cancel()
            owner?.finish(task: task)
        }
        deinit { cancel() }
    }

    func start(request: URLRequest) -> any HLSRemoteRangeTransportStream {
        let task = activeSession.dataTask(with: request)
        let handler = HLSRemoteRangeStreamHandler(task: task)
        let rejected = registry.withLock { state -> Bool in
            guard !state.isInvalidated else { return true }
            let key = ObjectIdentifier(task)
            state.handlers[key] = handler
            state.redirectCounts[key] = 0
            return false
        }
        if rejected {
            handler.cancelStream()
            task.cancel()
        } else {
            task.resume()
        }
        return StreamHandle(task: task, handler: handler, owner: self)
    }

    func finish(task: URLSessionTask) {
        let removed = registry.withLock { state -> HLSRemoteRangeStreamHandler? in
            let key = ObjectIdentifier(task)
            state.redirectCounts.removeValue(forKey: key)
            return state.handlers.removeValue(forKey: key)
        }
        removed?.cancelStream()
    }

    func invalidate() {
        let all = registry.withLock { state -> [HLSRemoteRangeStreamHandler] in
            state.isInvalidated = true
            let values = Array(state.handlers.values)
            state.handlers.removeAll(keepingCapacity: false)
            state.redirectCounts.removeAll(keepingCapacity: false)
            return values
        }
        all.forEach { $0.cancelStream() }
        activeSession.invalidateAndCancel()
    }

    func urlSession(
        _: URLSession, task: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let targetURL = request.url, DASHAudioRecovery.accepts(targetURL) else {
            return completionHandler(nil)
        }
        let allowed = registry.withLock { state -> Bool in
            let key = ObjectIdentifier(task)
            let next = (state.redirectCounts[key] ?? 0) + 1
            guard next <= MPVStableVideoRangeRelayPolicy.maxRedirects else { return false }
            state.redirectCounts[key] = next
            return true
        }
        guard allowed else { return completionHandler(nil) }
        var sanitized = request
        sanitized.httpShouldHandleCookies = false
        completionHandler(sanitized)
    }

    func urlSession(
        _: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let handler = registry.withLock({ $0.handlers[ObjectIdentifier(dataTask)] }) else {
            return completionHandler(.cancel)
        }
        handler.receive(response: response)
        completionHandler(.allow)
    }

    func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        registry.withLock({ $0.handlers[ObjectIdentifier(dataTask)] })?.receive(data: data)
    }

    func urlSession(_: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let removed = registry.withLock { state -> HLSRemoteRangeStreamHandler? in
            let key = ObjectIdentifier(task)
            state.redirectCounts.removeValue(forKey: key)
            return state.handlers.removeValue(forKey: key)
        }
        removed?.complete(error: error)
    }
}
