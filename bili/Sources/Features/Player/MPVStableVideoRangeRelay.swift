import Foundation
import Network
import Security

/// Feature gate for the opt-in MPV video-only stable HTTP Range relay.
/// Default is OFF so direct MPV playback remains unchanged unless explicitly enabled.
nonisolated enum MPVStableVideoRangeRelayPolicy {
    static let storageKey = "cc.bili.playback.mpvStableVideoRangeRelayEnabled.v1"
    static let defaultIsEnabled = false
    static let maxActiveConnections = 4
    static let maxHeaderBytes = 64 * 1024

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

    private struct State: Sendable {
        var isClosed = false
        var activeTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
        var activeConnections: [ObjectIdentifier: NWConnection] = [:]
        var pinnedTotalLength: Int64?
        var pinnedStrongETag: String?
        var pinnedContentType: String?
    }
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
        transport: any HLSRemoteRangeTransport = HLSRemoteRangeSystemTransport.shared
    ) throws {
        self.scope = scope
        self.routePath = "/mpv-video/\(Self.generateToken()).mp4"
        self.upstreamHeaders = DASHAudioRecovery.mediaHeaders(httpHeaders)
        self.listener = try NWListener(using: HLSLoopbackEndpointPolicy.tcpListenerParameters(), on: .any)
        self.queue = DispatchQueue(label: "cc.bili.mpv-range-relay", qos: .userInitiated)
        self.transport = transport
    }

    deinit { stop() }

    func start() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            func resumeOnce(_ result: Result<URL, Error>) {
                guard resumed.withLock({ guard !$0 else { return false }; $0 = true; return true }) else { return }
                continuation.resume(with: result)
            }
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return resumeOnce(.failure(PlayerEngineError.unsupportedMedia)) }
                switch state {
                case .ready:
                    guard let port = self.listener.port,
                          let url = URL(string: "http://127.0.0.1:\(port.rawValue)\(self.routePath)") else {
                        self.stop()
                        return resumeOnce(.failure(PlayerEngineError.unsupportedMedia))
                    }
                    resumeOnce(.success(url))
                case .failed(let error):
                    self.stop()
                    resumeOnce(.failure(error))
                case .cancelled:
                    resumeOnce(.failure(CancellationError()))
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] in self?.handleConnection($0) }
            listener.start(queue: queue)
        }
    }

    func stop() {
        let toCancel = stateLock.withLock { state -> ([Task<Void, Never>], [NWConnection]) in
            guard !state.isClosed else { return ([], []) }
            state.isClosed = true
            let pair = (Array(state.activeTasks.values), Array(state.activeConnections.values))
            state.activeTasks.removeAll(keepingCapacity: false)
            state.activeConnections.removeAll(keepingCapacity: false)
            return pair
        }
        toCancel.0.forEach { $0.cancel() }
        toCancel.1.forEach { $0.stateUpdateHandler = nil; $0.cancel() }
        listener.stateUpdateHandler = nil
        listener.newConnectionHandler = nil
        listener.cancel()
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
        guard let meta = await ensurePinnedMetadata() else {
            return await sendError(502, reason: "Bad Gateway", to: connection)
        }
        guard let resolved = Self.resolveRange(request.range, totalLength: meta.totalLength) else {
            return await sendError(416, reason: "Range Not Satisfiable", to: connection)
        }

        let response = HLSProxyHTTPResponseBuilder.dataResponse(
            contentType: meta.contentType ?? "video/mp4",
            request: request,
            responseLength: resolved.length,
            totalLength: request.range == nil ? nil : meta.totalLength,
            servedRange: request.range == nil ? nil : resolved,
            closesConnection: true)
        var headerData = response.headerData
        if let etag = meta.strongETag,
           let rangeEnd = headerData.range(of: Data("\r\n\r\n".utf8))
        {
            headerData.insert(contentsOf: "\r\nETag: \(etag)".utf8, at: rangeEnd.lowerBound)
        }

        let sink = NWOutputSink(connection: connection)
        if request.method == "HEAD" {
            try? await sink.write(headerData)
            sink.close()
            return
        }

        guard let primaryURL = scope.approvedURLs.first else {
            return await sendError(502, reason: "Bad Gateway", to: connection)
        }
        let policy = HLSRemoteIdentityPolicy(
            expectedTotalLength: meta.totalLength,
            expectedStrongETag: meta.strongETag,
            requireStrongETagForResume: true,
            requireStrict206: true)
        do {
            // Cache intentionally omitted (cacheLimit: 0): VideoRangeCache.shared keys by URL path only.
            _ = try await HLSRemoteRangeStreamer.streamResilient(
                range: resolved,
                from: primaryURL,
                fallbackURLs: Array(scope.approvedURLs.dropFirst()),
                headers: upstreamHeaders,
                responseHeader: headerData,
                sink: sink,
                cacheLimit: 0,
                closesConnection: true,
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

    private func ensurePinnedMetadata() async -> (totalLength: Int64, strongETag: String?, contentType: String?)? {
        let current = stateLock.withLock { ($0.pinnedTotalLength, $0.pinnedStrongETag, $0.pinnedContentType) }
        if let total = current.0, total > 0 { return (total, current.1, current.2) }
        let probeRange = HTTPByteRange(start: 0, endInclusive: 0)
        for url in scope.approvedURLs {
            guard !Task.isCancelled else { return nil }
            let req = HLSRemoteRangeStreamer.makeRangeRequest(
                url: url, range: probeRange, headers: upstreamHeaders, forceIdentityEncoding: true)
            let leg = transport.start(request: req)
            defer { leg.cancel() }
            guard let response = try? await leg.response(),
                  let validated = try? HLSRemoteObjectIdentityValidator.validateStrict(
                      response, requestedRange: probeRange, expectedTotalLength: nil,
                      expectedStrongETag: nil, requireStrongETag: false, requireStrict206: true),
                  let total = validated.totalLength, total > 0
            else { continue }
            stateLock.withLock { state in
                if state.pinnedTotalLength == nil { state.pinnedTotalLength = total }
                if state.pinnedStrongETag == nil { state.pinnedStrongETag = validated.strongETag }
                if state.pinnedContentType == nil { state.pinnedContentType = validated.contentType }
            }
            return (total, validated.strongETag, validated.contentType)
        }
        return nil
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
