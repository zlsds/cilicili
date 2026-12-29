import Foundation
import os

nonisolated final class CancellableSessionTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storedTask: URLSessionTask?
    private var isCancelled = false
    func bind(_ task: URLSessionTask) {
        let shouldCancel = lock.withLock {
            storedTask = task
            return isCancelled
        }
        if shouldCancel { task.cancel() }
    }
    func cancel() {
        let task = lock.withLock { () -> URLSessionTask? in
            isCancelled = true
            return storedTask
        }
        task?.cancel()
    }
}

nonisolated struct BiliNetworkRetryPolicy: Sendable {
    let label: String
    let attempts: Int
    let baseDelayNanoseconds, maxDelayNanoseconds, jitterNanoseconds: UInt64
    let retryStatusCodes: Set<Int>
    let retryMethods: Set<String>
    let retriesEmptyData: Bool
    init(label: String = "custom", attempts: Int, baseDelayNanoseconds: UInt64, maxDelayNanoseconds: UInt64,
        jitterNanoseconds: UInt64, retryStatusCodes: Set<Int> = Self.defaultRetryStatusCodes,
        retryMethods: Set<String> = Self.defaultRetryMethods, retriesEmptyData: Bool = false) {
        self.label = label
        self.attempts = max(1, attempts)
        self.baseDelayNanoseconds = baseDelayNanoseconds
        self.maxDelayNanoseconds = max(baseDelayNanoseconds, maxDelayNanoseconds)
        self.jitterNanoseconds = jitterNanoseconds
        self.retryStatusCodes = retryStatusCodes
        self.retryMethods = retryMethods
        self.retriesEmptyData = retriesEmptyData
    }
    static let api = BiliNetworkRetryPolicy(label: "api", attempts: 2, baseDelayNanoseconds: 120_000_000,
        maxDelayNanoseconds: 260_000_000, jitterNanoseconds: 60_000_000, retriesEmptyData: true)
    static let idempotentMutation = BiliNetworkRetryPolicy(
        label: "idempotentMutation", attempts: 2, baseDelayNanoseconds: 160_000_000, maxDelayNanoseconds: 320_000_000,
        jitterNanoseconds: 60_000_000, retryMethods: ["POST"], retriesEmptyData: true)
    static let image = BiliNetworkRetryPolicy(label: "image", attempts: 2, baseDelayNanoseconds: 70_000_000,
        maxDelayNanoseconds: 180_000_000, jitterNanoseconds: 50_000_000)
    static let imageFailover = BiliNetworkRetryPolicy(
        label: "imageFailover", attempts: 1, baseDelayNanoseconds: 0, maxDelayNanoseconds: 0, jitterNanoseconds: 0)
    static let playbackProbe = BiliNetworkRetryPolicy(
        label: "playbackProbe", attempts: 2, baseDelayNanoseconds: 45_000_000, maxDelayNanoseconds: 120_000_000,
        jitterNanoseconds: 35_000_000)
    static let playbackShortResource = BiliNetworkRetryPolicy(
        label: "playbackShortResource", attempts: 2, baseDelayNanoseconds: 90_000_000, maxDelayNanoseconds: 220_000_000,
        jitterNanoseconds: 60_000_000, retriesEmptyData: true)
    private static let defaultRetryMethods: Set<String> = ["GET", "HEAD", "OPTIONS"]
    private static let defaultRetryStatusCodes: Set<Int> = [408, 425, 500, 502, 503, 504, 522, 523, 524]
    func delayNanoseconds(afterFailureAt attemptIndex: Int) -> UInt64 {
        let scaled = min(maxDelayNanoseconds, baseDelayNanoseconds * UInt64(max(attemptIndex + 1, 1)))
        let jitter = jitterNanoseconds > 0 ? UInt64.random(in: 0...jitterNanoseconds) : 0
        return min(maxDelayNanoseconds, scaled + jitter)
    }
    func canRetry(_ request: URLRequest) -> Bool { retryMethods.contains((request.httpMethod ?? "GET").uppercased()) }
    func shouldRetry(statusCode: Int) -> Bool { retryStatusCodes.contains(statusCode) }
}

nonisolated enum BiliNetworkRetry {
    static func data(session: URLSession, request: URLRequest, priority: Float = URLSessionTask.defaultPriority,
        priorityHandle: BiliNetworkTaskPriorityHandle? = nil, policy: BiliNetworkRetryPolicy,
        beforeStart: (@Sendable () throws -> Void)? = nil,
        beforeAttempt: (@Sendable () async throws -> Void)? = nil
    ) async throws -> (Data, URLResponse) {
        try await data(request: request, policy: policy) {
            try await beforeAttempt?()
            return try await dataOnce(session: session, request: request, priority: priority, priorityHandle: priorityHandle, beforeStart: beforeStart)
        }
    }
    static func data(sessionProvider: @escaping @Sendable () -> BiliPlaybackNetworkSessionLease, request: URLRequest,
        priority: Float = URLSessionTask.defaultPriority, priorityHandle: BiliNetworkTaskPriorityHandle? = nil,
        policy: BiliNetworkRetryPolicy) async throws -> (Data, URLResponse) {
        try await data(request: request, policy: policy) {
            let lease = sessionProvider()
            defer { withExtendedLifetime(lease) {} }
            return try await dataOnce(
                session: lease.session, request: request, priority: priority, priorityHandle: priorityHandle)
        }
    }
    private static func data(request: URLRequest, policy: BiliNetworkRetryPolicy,
        operation: @escaping @Sendable () async throws -> (Data, URLResponse)) async throws -> (Data, URLResponse) {
        let canRetryRequest = policy.canRetry(request)
        var lastError: Error?
        let startedAt = Date()
        for attempt in 0..<policy.attempts {
            try Task.checkCancellation()
            do {
                let (data, response) = try await operation()
                if canRetryRequest, attempt < policy.attempts - 1,
                    let reason = retryReason(data: data, response: response, policy: policy) {
                    guard let delay = retryDelayNanoseconds(response: response, policy: policy, attempt: attempt) else {
                        return (data, response)
                    }
                    logRetry(policy: policy, request: request, attempt: attempt, reason: reason, startedAt: startedAt,
                        delayNanoseconds: delay)
                    if delay > 0 { try await Task.sleep(nanoseconds: delay) }
                    continue
                }
                return (data, response)
            } catch {
                guard canRetryRequest, attempt < policy.attempts - 1, let reason = retryReason(error: error) else {
                    if !(error is CancellationError), (error as? URLError)?.code != .cancelled {
#if !os(macOS)
                        if !policy.label.hasPrefix("subtitle") {
                            PlayerMetricsLog.logger.error(
                            "networkRetryFinalFailure policy=\(policy.label, privacy: .public) attempt=\(attempt + 1, privacy: .public)/\(policy.attempts, privacy: .public) method=\(request.httpMethod ?? "GET", privacy: .public) host=\(request.url?.host ?? "-", privacy: .public) path=\(diagnosticPath(for: request.url), privacy: .public) elapsedMs=\(elapsedMilliseconds(since: startedAt), privacy: .public) error=\(String(describing: error), privacy: .public)"
                            )
                        }
#endif
                    }
                    throw error
                }
                lastError = error
                let delay = policy.delayNanoseconds(afterFailureAt: attempt)
                logRetry(policy: policy, request: request, attempt: attempt, reason: reason, startedAt: startedAt,
                    delayNanoseconds: delay)
                if delay > 0 { try await Task.sleep(nanoseconds: delay) }
            }
        }
        throw lastError ?? URLError(.unknown)
    }
    static func retryDelayNanoseconds(response: URLResponse, policy: BiliNetworkRetryPolicy, attempt: Int,
        now: Date = Date()) -> UInt64? {
        let fallback = policy.delayNanoseconds(afterFailureAt: attempt)
        guard let http = response as? HTTPURLResponse, http.statusCode == 429 || http.statusCode == 503,
            let header = http.value(forHTTPHeaderField: "Retry-After")?.trimmedNil
        else { return fallback }
        let seconds: TimeInterval
        if let integer = UInt64(header) {
            guard integer <= 2 else { return nil }
            seconds = TimeInterval(integer)
        } else {
            guard let date = RetryAfterHTTPDateParser.parse(header) else { return fallback }
            seconds = max(0, date.timeIntervalSince(now))
            guard seconds <= 2 else { return nil }
        }
        return max(fallback, UInt64((seconds * 1_000_000_000).rounded(.up)))
    }
    private static func dataOnce(session: URLSession, request: URLRequest, priority: Float,
        priorityHandle: BiliNetworkTaskPriorityHandle?,
        beforeStart: (@Sendable () throws -> Void)? = nil) async throws -> (Data, URLResponse) {
        let taskBox = CancellableSessionTaskBox()
        let traceContext = BiliPlayURLRequestTraceContext.current
        let traceMatchesIdentity = traceContext.map {
            BiliPlayURLRequestTraceContext.matchesIdentity(request, bvid: $0.expectedBVID, cid: $0.expectedCID)
        } ?? false
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                do { try beforeStart?() } catch { continuation.resume(throwing: error); return }
                let traceTokenBox: OSAllocatedUnfairLock<UUID?>? =
                    traceMatchesIdentity ? OSAllocatedUnfairLock(initialState: nil) : nil
                let task = session.dataTask(with: request) { data, response, error in
                    if let traceContext, let traceTokenBox {
                        let succeeded = error == nil && data != nil
                            && ((response as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? (response != nil))
                        traceContext.recordFinish(token: traceTokenBox.withLock { $0 }, succeeded: succeeded)
                    }
                    priorityHandle?.unbind()
                    if let error {
                        continuation.resume(throwing: error)
                    } else if let data, let response {
                        continuation.resume(returning: (data, response))
                    } else { continuation.resume(throwing: URLError(.badServerResponse)) }
                }
                priorityHandle?.bind(task: task, fallbackPriority: priority)
                if priorityHandle == nil { task.priority = priority }
                if let traceContext {
                    if let traceTokenBox {
                        let token = traceContext.beginResume(for: request)
                        traceTokenBox.withLock { $0 = token }
                    } else if BiliPlayURLRequestTraceContext.isUnprovenPGCPlayURLRequest(
                        request, cid: traceContext.expectedCID) {
                        traceContext.recordUnprovenPlayURLActivity()
                    }
                }
                taskBox.bind(task)
                task.resume()
            }
        } onCancel: { taskBox.cancel() }
    }
    private static func retryReason(data: Data, response: URLResponse, policy: BiliNetworkRetryPolicy) -> String? {
        if policy.retriesEmptyData, data.isEmpty { return "emptyData" }
        guard let http = response as? HTTPURLResponse, policy.shouldRetry(statusCode: http.statusCode) else {
            return nil
        }
        return "status=\(http.statusCode)"
    }
    private static func retryReason(error: Error) -> String? {
        guard !(error is CancellationError), let urlError = error as? URLError else { return nil }
        switch urlError.code {
        case .timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .networkConnectionLost,
            .notConnectedToInternet, .cannotLoadFromNetwork, .badServerResponse, .resourceUnavailable:
            return "urlError=\(urlError.code.rawValue)"
        default: return nil
        }
    }
    private static func logRetry(policy: BiliNetworkRetryPolicy, request: URLRequest, attempt: Int, reason: String,
        startedAt: Date, delayNanoseconds: UInt64) {
        let delayMs = Int((Double(delayNanoseconds) / 1_000_000).rounded())
#if !os(macOS)
        guard !policy.label.hasPrefix("subtitle") else{return}
        PlayerMetricsLog.logger.info(
            "networkRetry policy=\(policy.label, privacy: .public) attempt=\(attempt + 1, privacy: .public)/\(policy.attempts, privacy: .public) reason=\(reason, privacy: .public) method=\(request.httpMethod ?? "GET", privacy: .public) host=\(request.url?.host ?? "-", privacy: .public) path=\(diagnosticPath(for: request.url), privacy: .public) elapsedMs=\(elapsedMilliseconds(since: startedAt), privacy: .public) delayMs=\(delayMs, privacy: .public)"
        )
#endif
    }
    private static func elapsedMilliseconds(since start: Date) -> Int {
        max(0, Int((Date().timeIntervalSince(start) * 1000).rounded()))
    }
    private static func diagnosticPath(for url: URL?) -> String {
        guard let url else { return "-" }
        if url.host?.contains("bilibili.com") == true {
            switch url.path {
            case "/x/player/playurl", "/x/player/wbi/playurl": return "playurl"
            case "/x/web-interface/view": return "detail"
            case "/x/web-interface/archive/related": return "related"
            default: break
            }
        }
        return url.path.isEmpty ? "/" : url.path
    }
}

nonisolated final class BiliNetworkTaskPriorityHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionTask?
    private var requestedPriority: Float
    init(priority: Float) { requestedPriority = Self.normalized(priority) }
    var currentPriority: Float { lock.withLock { requestedPriority } }
    func promote(to priority: Float) { updatePriority(priority, onlyIfHigher: true) }
    func setPriority(_ priority: Float) { updatePriority(priority, onlyIfHigher: false) }
    private func updatePriority(_ priority: Float, onlyIfHigher: Bool) {
        let normalized = Self.normalized(priority)
        let boundTask: URLSessionTask? = lock.withLock {
            guard onlyIfHigher ? normalized > requestedPriority : normalized != requestedPriority else { return nil }
            requestedPriority = normalized
            return task
        }
        boundTask?.priority = normalized
    }
    func bind(task: URLSessionTask, fallbackPriority: Float) {
        let priority = lock.withLock { () -> Float in
            requestedPriority = max(requestedPriority, Self.normalized(fallbackPriority))
            self.task = task
            return requestedPriority
        }
        task.priority = priority
    }
    func unbind() { lock.withLock { task = nil } }
    private static func normalized(_ priority: Float) -> Float {
        min(max(priority, URLSessionTask.lowPriority), URLSessionTask.highPriority)
    }
}

/// The existing request digest still owns method/URL/headers/account. This
/// admission prefix prevents a different client or a newer observed network
/// path from joining the old owner's in-flight read.
nonisolated struct BiliReadCoalescingScope: Hashable, Sendable {
    let sourceID: UUID
    let networkGeneration: UInt64
    func key(for digest: String) -> String { "\(sourceID.uuidString)|\(networkGeneration)|\(digest)" }
}

/// Fixed endpoint labels only. Never log a URL, query, cookie, account ID,
/// response body, or server-provided error message.
nonisolated enum BiliAPIReadEndpointDiagnostics {
    private static let logger = Logger(subsystem: "cc.bili", category: "APIReadTransport")
    enum Endpoint: String, Sendable { case homeApp, homeWeb, popular, dynamic, dynamicPortal,
        dynamicFollowing, search, nav, spi, history }
    enum RejectionStage: String, Sendable { case apiResponse, riskCooldown }
    static func endpoint(for request: URLRequest) -> Endpoint? {
        guard (request.httpMethod ?? "GET").uppercased() == "GET",
              let url = request.url, url.scheme == "https" else { return nil }
        switch (url.host?.lowercased(), url.path) {
        case ("app.bilibili.com", "/x/v2/feed/index"): return .homeApp
        case ("api.bilibili.com", "/x/web-interface/wbi/index/top/feed/rcmd"): return .homeWeb
        case ("api.bilibili.com", "/x/web-interface/popular"): return .popular
        case ("api.bilibili.com", "/x/polymer/web-dynamic/v1/feed/all"): return .dynamic
        case ("api.bilibili.com", "/x/polymer/web-dynamic/v1/portal"): return .dynamicPortal
        case ("api.bilibili.com", "/x/relation/followings"): return .dynamicFollowing
        case ("api.bilibili.com", "/x/web-interface/wbi/search/type"): return .search
        case ("api.bilibili.com", "/x/web-interface/nav"): return .nav
        case ("api.bilibili.com", "/x/web-interface/spi"): return .spi
        case ("api.bilibili.com", "/x/web-interface/history/cursor"): return .history
        default: return nil
        }
    }
    static func shouldLogMetrics(totalMS: Int, httpStatus: Int, urlErrorCode: Int, hasTransaction: Bool) -> Bool {
        totalMS >= 1000 || !(200..<300).contains(httpStatus) || urlErrorCode != 0 || !hasTransaction
    }
    static func recordMetrics(endpoint: Endpoint, totalMS: Int, queueMS: Int, dnsMS: Int,
        connectMS: Int, tlsMS: Int, ttfbMS: Int, httpStatus: Int, urlErrorCode: Int,
        hasTransaction: Bool, completionGeneration: UInt64) {
        guard shouldLogMetrics(totalMS: totalMS, httpStatus: httpStatus,
            urlErrorCode: urlErrorCode, hasTransaction: hasTransaction) else { return }
        logger.info("endpoint=\(endpoint.rawValue, privacy: .public) stage=transport totalMs=\(totalMS, privacy: .public) queueMs=\(queueMS, privacy: .public) dnsMs=\(dnsMS, privacy: .public) connMs=\(connectMS, privacy: .public) tlsMs=\(tlsMS, privacy: .public) ttfbMs=\(ttfbMS, privacy: .public) http=\(httpStatus, privacy: .public) urlError=\(urlErrorCode, privacy: .public) tx=\(hasTransaction, privacy: .public) completionGeneration=\(completionGeneration, privacy: .public)")
    }
    static func recordAPIRejection(endpoint: Endpoint, code: Int, stage: RejectionStage) {
        logger.info("endpoint=\(endpoint.rawValue, privacy: .public) stage=\(stage.rawValue, privacy: .public) apiCode=\(code, privacy: .public)")
    }
}

actor BiliReadRequestCoalescer {
    static let shared = BiliReadRequestCoalescer()
    private struct Waiter {
        let priority: Float
        let continuation: CheckedContinuation<Data, Error>
    }
    private struct Entry {
        let id: UUID
        let task: Task<Void, Never>
        let priorityHandle: BiliNetworkTaskPriorityHandle
        var waiters: [UUID: Waiter]
    }
    private var entries: [String: Entry] = [:]
    func data(for key: String, operation: @escaping @Sendable () async throws -> Data) async throws -> Data {
        try await data(for: key, priority: URLSessionTask.defaultPriority) { _ in try await operation() }
    }
    func data(for key: String, priority: Float = URLSessionTask.defaultPriority,
        onJoin: (@Sendable () -> Void)? = nil,
        operation: @escaping @Sendable (BiliNetworkTaskPriorityHandle) async throws -> Data) async throws -> Data {
        try Task.checkCancellation()
        let startedAt = Date()
        let waiterID = UUID()
        let isShared = entries[key] != nil
        do {
            let data: Data = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    if var existing = entries[key] {
                        onJoin?()
                        existing.waiters[waiterID] = Waiter(priority: priority, continuation: continuation)
                        if let maxPriority = existing.waiters.values.map(\.priority).max() {
                            existing.priorityHandle.promote(to: maxPriority)
                        }
                        entries[key] = existing
                    } else {
                        let priorityHandle = BiliNetworkTaskPriorityHandle(priority: priority)
                        let entryID = UUID()
                        let createdTask = Task { [weak self, priorityHandle] in
                            let result: Result<Data, Error>
                            do { result = .success(try await operation(priorityHandle)) } catch {
                                result = .failure(error)
                            }
                            await self?.completeEntry(for: key, entryID: entryID, result: result)
                        }
                        entries[key] = Entry(id: entryID, task: createdTask, priorityHandle: priorityHandle,
                            waiters: [waiterID: Waiter(priority: priority, continuation: continuation)])
                    }
                }
            } onCancel: {
                Task { await self.cancelWaiter(waiterID, for: key) }
            }
#if !os(macOS)
            ResourceLoadingDiagnostics.shared.record(isShared ? .readRequestShared : .readRequestOwner,
                durationMilliseconds: elapsedMilliseconds(since: startedAt))
#endif
            return data
        } catch {
#if !os(macOS)
            ResourceLoadingDiagnostics.shared.record(
                .readRequestFailure, durationMilliseconds: elapsedMilliseconds(since: startedAt),
                details: ["role": isShared ? "shared" : "owner"])
#endif
            throw error
        }
    }
    private func completeEntry(for key: String, entryID: UUID, result: Result<Data, Error>) {
        guard let entry = entries[key], entry.id == entryID else { return }
        entries[key] = nil
        for waiter in entry.waiters.values { waiter.continuation.resume(with: result) }
    }
    private func cancelWaiter(_ waiterID: UUID, for key: String) {
        guard var entry = entries[key], let waiter = entry.waiters.removeValue(forKey: waiterID) else { return }
        if entry.waiters.isEmpty {
            entries[key] = nil
            entry.task.cancel()
        } else {
            if let maxPriority = entry.waiters.values.map(\.priority).max() {
                entry.priorityHandle.setPriority(maxPriority)
            }
            entries[key] = entry
        }
        waiter.continuation.resume(throwing: CancellationError())
    }
    private func elapsedMilliseconds(since startedAt: Date) -> Int {
        max(0, Int((Date().timeIntervalSince(startedAt) * 1_000).rounded()))
    }
}

nonisolated final class BiliPlaybackNetworkSessionLease: Sendable {
    let session: URLSession
    init(session: URLSession) { self.session = session }
    deinit { session.finishTasksAndInvalidate() }
}
