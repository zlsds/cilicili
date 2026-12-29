import Foundation
import Network
import QuartzCore
import os

/// Policy deciding when a live HLS stream should route through the local loopback
/// fMP4 segment prefetch proxy. AirPlay / DLNA casting continues to resolve the
/// original remote stream URL directly.
nonisolated enum LiveHLSLocalPrefetchPolicy {
    static let maxPrefetchMediaSegments = 2
    static let startupPrefetchMediaSegments = 3
    static let maxPrefetchConcurrency = 4
    static let maxCachedEntries = 14
    static let maxCachedBytes = 24 * 1024 * 1024
    static let mediaSegmentTTL: TimeInterval = 30
    static let initSegmentTTL: TimeInterval = 120
    static let warmPlaylistTTL: TimeInterval = 3.0

    static func shouldUsePrefetchProxy(
        url: URL,
        isLiveStream: Bool,
        isLiveHLS: Bool,
        formatName: String?,
        environment: PlaybackEnvironment
    ) -> Bool {
        guard isLiveStream,
            isLiveHLS,
            formatName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "fmp4",
            !environment.isLowPowerModeEnabled,
            !environment.isThermallyConstrained,
            environment.networkClass != .constrained
        else { return false }
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        let host = (url.host ?? "").lowercased()
        guard !host.isEmpty, host != "127.0.0.1", host != "localhost", host != "::1" else { return false }
        return true
    }
}

/// Multi-node health & session circuit breaker for live HLS streams (inspired by BTR `live-core.js`):
/// tracks per-host first-byte speed, cools down flaky hosts on first failure, bans a host for
/// the live session after 2 consecutive failures, and reopens gracefully if all hosts fail.
nonisolated final class LiveHLSNodeHealthTracker: @unchecked Sendable {
    struct HostHealth: Equatable, Sendable {
        var ewmaMilliseconds: Double?
        var consecutiveFailures: Int = 0
        var cooldownUntil: CFTimeInterval = 0
        var isBanned: Bool = false
    }

    private struct State {
        var candidates: [URL]
        var healthByHost: [String: HostHealth] = [:]
        var failovers: Int = 0
    }

    static let singleFailureCooldownSeconds: TimeInterval = 30
    static let consecutiveFailuresToBan = 2

    private let lock: OSAllocatedUnfairLock<State>

    init(candidates: [URL]) {
        let unique = candidates.removingDuplicates()
        self.lock = OSAllocatedUnfairLock(initialState: State(candidates: unique))
    }

    func orderedCandidates(now: CFTimeInterval = CACurrentMediaTime()) -> [URL] {
        lock.withLock { state in
            let all = state.candidates
            guard all.count > 1 else { return all }
            let open = all.filter { url in
                let h = state.healthByHost[Self.hostKey(for: url)]
                return (h?.isBanned != true) && ((h?.cooldownUntil ?? 0) <= now)
            }
            let activePool = open.isEmpty ? all : open
            let rankedOpen = activePool.enumerated().sorted { lhs, rhs in
                let lh = state.healthByHost[Self.hostKey(for: lhs.element)]
                let rh = state.healthByHost[Self.hostKey(for: rhs.element)]
                switch (lh?.ewmaMilliseconds, rh?.ewmaMilliseconds) {
                case (let lms?, let rms?) where abs(lms - rms) > 15:
                    return lms < rms
                case (_?, nil):
                    return true
                case (nil, _?):
                    return false
                default:
                    return lhs.offset < rhs.offset
                }
            }.map(\.element)
            let tail = all.filter { !rankedOpen.contains($0) }
            return rankedOpen + tail
        }
    }

    func recordSuccess(url: URL, elapsedMilliseconds: Double) {
        let key = Self.hostKey(for: url)
        lock.withLock { state in
            var health = state.healthByHost[key] ?? HostHealth()
            health.consecutiveFailures = 0
            health.cooldownUntil = 0
            health.isBanned = false
            if elapsedMilliseconds.isFinite, elapsedMilliseconds >= 0 {
                if let prev = health.ewmaMilliseconds {
                    health.ewmaMilliseconds = prev * 0.65 + elapsedMilliseconds * 0.35
                } else {
                    health.ewmaMilliseconds = elapsedMilliseconds
                }
            }
            state.healthByHost[key] = health
        }
    }

    func recordFailure(url: URL, now: CFTimeInterval = CACurrentMediaTime()) {
        let key = Self.hostKey(for: url)
        lock.withLock { state in
            var health = state.healthByHost[key] ?? HostHealth()
            health.consecutiveFailures += 1
            if health.consecutiveFailures >= Self.consecutiveFailuresToBan {
                health.isBanned = true
            } else {
                health.cooldownUntil = now + Self.singleFailureCooldownSeconds
            }
            state.healthByHost[key] = health
            state.failovers += 1
        }
    }

    func health(for url: URL) -> HostHealth {
        let key = Self.hostKey(for: url)
        return lock.withLock { $0.healthByHost[key] ?? HostHealth() }
    }

    var failoverCount: Int {
        lock.withLock { $0.failovers }
    }

    private static func hostKey(for url: URL) -> String {
        (url.host ?? url.absoluteString).lowercased()
    }
}

/// Pure M3U8 parser & local-loopback URI rewriter for Bilibili Live fMP4 HLS playlists.
nonisolated enum LiveHLSManifestRewriter {
    struct PrefetchTarget: Equatable, Sendable {
        let url: URL
        let isInit: Bool
    }

    struct RewriteResult: Equatable, Sendable {
        let rewrittenPlaylist: String
        let isMasterPlaylist: Bool
        let isFMP4MediaPlaylist: Bool
        let initMapURL: URL?
        let mediaSegmentURLs: [URL]
        let prefetchTargets: [PrefetchTarget]
    }

    static func rewrite(
        playlistText: String,
        resolvedPlaylistURL: URL,
        maxPrefetchMediaSegments: Int = LiveHLSLocalPrefetchPolicy.maxPrefetchMediaSegments,
        registerPlaylist: (URL) -> String,
        registerResource: (URL, Bool) -> String
    ) -> RewriteResult {
        let rawLines = playlistText.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)

        var outputLines: [String] = []
        outputLines.reserveCapacity(rawLines.count)

        var isMasterPlaylist = false
        var expectingVariantURI = false
        var initMapURL: URL?
        var mediaSegmentURLs: [URL] = []

        for line in rawLines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                outputLines.append(line)
                continue
            }

            if trimmed.hasPrefix("#") {
                if trimmed.hasPrefix("#EXT-X-STREAM-INF") {
                    isMasterPlaylist = true
                    expectingVariantURI = true
                    outputLines.append(line)
                    continue
                }
                if trimmed.hasPrefix("#EXT-X-MAP:"),
                    let rewrittenLine = rewriteQuotedURIAttribute(
                        in: line, baseURL: resolvedPlaylistURL,
                        transform: { remoteURL in
                            initMapURL = remoteURL
                            return registerResource(remoteURL, true)
                        })
                {
                    outputLines.append(rewrittenLine)
                    continue
                }
                if trimmed.hasPrefix("#EXT-X-MEDIA:"),
                    let rewrittenLine = rewriteQuotedURIAttribute(
                        in: line, baseURL: resolvedPlaylistURL,
                        transform: { remoteURL in
                            isMasterPlaylist = true
                            return registerPlaylist(remoteURL)
                        })
                {
                    outputLines.append(rewrittenLine)
                    continue
                }
                outputLines.append(line)
                continue
            }

            guard let resolvedURI = resolveURI(trimmed, relativeTo: resolvedPlaylistURL) else {
                outputLines.append(line)
                expectingVariantURI = false
                continue
            }

            if expectingVariantURI {
                expectingVariantURI = false
                outputLines.append(registerPlaylist(resolvedURI))
            } else {
                mediaSegmentURLs.append(resolvedURI)
                outputLines.append(registerResource(resolvedURI, false))
            }
        }

        let hasFMP4Segments = mediaSegmentURLs.contains { url in
            let ext = url.pathExtension.lowercased()
            return ext == "m4s" || ext == "mp4" || ext == "m4a" || ext == "m4v"
        }
        let isFMP4Media = !isMasterPlaylist && (initMapURL != nil || hasFMP4Segments)

        var prefetchTargets: [PrefetchTarget] = []
        if isFMP4Media {
            if let initMapURL {
                prefetchTargets.append(PrefetchTarget(url: initMapURL, isInit: true))
            }
            if maxPrefetchMediaSegments > 0 && !mediaSegmentURLs.isEmpty {
                for segmentURL in mediaSegmentURLs.suffix(maxPrefetchMediaSegments) {
                    prefetchTargets.append(PrefetchTarget(url: segmentURL, isInit: false))
                }
            }
        }

        return RewriteResult(
            rewrittenPlaylist: outputLines.joined(separator: "\n"),
            isMasterPlaylist: isMasterPlaylist,
            isFMP4MediaPlaylist: isFMP4Media,
            initMapURL: initMapURL,
            mediaSegmentURLs: mediaSegmentURLs,
            prefetchTargets: prefetchTargets)
    }

    private static func resolveURI(_ raw: String, relativeTo baseURL: URL) -> URL? {
        if raw.hasPrefix("//"), let scheme = baseURL.scheme {
            return URL(string: "\(scheme):\(raw)")
        }
        return URL(string: raw, relativeTo: baseURL)?.absoluteURL
    }

    private static func rewriteQuotedURIAttribute(
        in line: String, baseURL: URL, transform: (URL) -> String
    ) -> String? {
        guard let marker = line.range(of: "URI=\"") else { return nil }
        let afterOpen = marker.upperBound
        guard let closeQuote = line[afterOpen...].firstIndex(of: "\"") else { return nil }
        let rawURI = String(line[afterOpen..<closeQuote])
        guard let resolved = resolveURI(rawURI, relativeTo: baseURL) else { return nil }
        let replacement = transform(resolved)
        return String(line[..<afterOpen]) + replacement + String(line[closeQuote...])
    }
}

/// Upstream HTTP abstraction for `LiveHLSLocalPrefetchProxy` so tests can exercise
/// real loopback proxying, prefetch coalescing, and failover deterministically.
nonisolated struct LiveHLSUpstreamResponse: Sendable {
    let data: Data
    let finalURL: URL
    let statusCode: Int
    let contentType: String
}

nonisolated protocol LiveHLSUpstreamFetcher: Sendable {
    func fetch(url: URL, headers: [String: String], timeout: TimeInterval) async throws -> LiveHLSUpstreamResponse
}

nonisolated struct LiveHLSWarmPlaylist: Equatable, Sendable {
    let requestedURL: URL
    let finalURL: URL
    let playlistText: String
    let fetchedAt: CFTimeInterval
}

nonisolated struct LiveHLSWarmStartupPayload: Equatable, Sendable {
    let playlist: LiveHLSWarmPlaylist
    let prefetchStore: LiveHLSSegmentPrefetchStore

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.playlist == rhs.playlist && lhs.prefetchStore === rhs.prefetchStore
    }
}

nonisolated final class URLSessionLiveHLSFetcher: LiveHLSUpstreamFetcher, @unchecked Sendable {
    static let shared = URLSessionLiveHLSFetcher(ownsSession: false)

    private let session: URLSession
    private let ownsSession: Bool

    var underlyingSession: URLSession { session }

    init(ownsSession: Bool = true) {
        let config = BiliURLSessionFactory.makePlaybackStreamingConfiguration()
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.urlCache = nil
        self.session = URLSession(configuration: config)
        self.ownsSession = ownsSession
    }

    init(session: URLSession, ownsSession: Bool = false) {
        self.session = session
        self.ownsSession = ownsSession
    }

    deinit {
        if ownsSession {
            session.invalidateAndCancel()
        }
    }

    func fetch(url: URL, headers: [String: String], timeout: TimeInterval) async throws -> LiveHLSUpstreamResponse {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.timeoutInterval = timeout
        headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        let contentType = http.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream"
        return LiveHLSUpstreamResponse(
            data: data, finalURL: http.url ?? url, statusCode: http.statusCode, contentType: contentType)
    }
}

nonisolated struct LiveHLSPrefetchMetrics: Equatable, Sendable {
    let playlistCount: Int
    let cacheHits: Int
    let coalescedHits: Int
    let onDemandMisses: Int
    let prefetchCompleted: Int
    let cachedEntryCount: Int
    let cachedBytes: Int
    let failovers: Int
}

/// A proxy closes permanently. This synchronous fence starts at stop(), not
/// after its asynchronous cache cleanup, and is shared with actual admissions.
nonisolated final class LiveHLSProxyLifetime: @unchecked Sendable {
    private let lock = NSLock()
    private var closed = false
    var isClosed: Bool { lock.withLock { closed } }
    @discardableResult func close() -> Bool {
        lock.withLock {
            guard !closed else { return false }
            closed = true
            return true
        }
    }
    func check() throws {
        guard !isClosed else { throw CancellationError() }
    }
}

/// Bounded, redacted observations owned by one actual loopback proxy.
nonisolated final class LiveHLSPlaybackTelemetry: @unchecked Sendable {
    let ownerID = UUID().uuidString
    private let room: String
    private let lock = NSLock()
    private var sequence = 0
    private static let maximumEvents = 600

    init(metricsID: String) { room = Self.safeMetricsID(metricsID) }
    static func safeMetricsID(_ metricsID: String) -> String {
        let suffix = metricsID.dropFirst(5)
        return metricsID.hasPrefix("live-") && !suffix.isEmpty && suffix.allSatisfy(\.isNumber)
            ? metricsID : "unknown"
    }
    static func hostClass(_ url: URL) -> String {
        let host = (url.host ?? "").lowercased()
        if host == "localhost" || host == "127.0.0.1" || host == "::1" { return "loopback" }
        if host.hasSuffix(".bilivideo.com") || host == "bilivideo.com" {
            if host.hasPrefix("cn-") { return "biliRegional" }
            if host.hasPrefix("upos-") { return "biliUPOS" }
            if host.contains("gotcha") { return "biliLiveEdge" }
            return "biliVideo"
        }
        if host.hasSuffix(".bilivideo.cn") || host == "bilivideo.cn" { return "biliVideoCN" }
        return host.isEmpty ? "unknown" : "other"
    }
    static func failureClass(_ error: Error) -> String {
        if error is CancellationError { return "cancelled" }
        if let urlError = error as? URLError { return "urlError:\(urlError.code.rawValue)" }
        return "unknown"
    }
    private func emit(_ event: String, _ fields: String) {
        let ordinal = lock.withLock { () -> Int in
            guard sequence <= Self.maximumEvents else { return 0 }
            sequence += 1
            return sequence
        }
        guard ordinal > 0 else { return }
        let message = ordinal <= Self.maximumEvents ? "\(event) \(fields)" : "liveProxyTelemetryLimit limit=\(Self.maximumEvents)"
        PlayerMetricsLog.diagnostic("\(message) proxyOwner=\(ownerID) metricsID=\(room) ordinal=\(ordinal) monoMs=\(Int(CACurrentMediaTime()*1000))")
    }
    enum RequestKind: String, Sendable { case playlist, initialization, media }
    enum RequestOrigin: String, Sendable { case playlist, prefetch, onDemand }
    func fetch(_ fetcher: any LiveHLSUpstreamFetcher, url: URL, headers: [String:String],
        timeout: TimeInterval, kind: RequestKind, origin: RequestOrigin, lifetime: LiveHLSProxyLifetime) async throws -> LiveHLSUpstreamResponse {
        let started = CACurrentMediaTime()
        do {
            let result = try await fetcher.fetch(url: url, headers: headers, timeout: timeout)
            emit("liveUpstreamV1", "kind=\(kind.rawValue) origin=\(origin.rawValue) hostClass=\(Self.hostClass(url)) finalHostClass=\(Self.hostClass(result.finalURL)) ttfbMs=unknown elapsedMs=\(Int((CACurrentMediaTime()-started)*1000)) bytes=\(result.data.count) status=\(result.statusCode) retired=\(lifetime.isClosed)")
            return result
        } catch {
            emit("liveUpstreamV1", "kind=\(kind.rawValue) origin=\(origin.rawValue) hostClass=\(Self.hostClass(url)) finalHostClass=unknown ttfbMs=unknown elapsedMs=\(Int((CACurrentMediaTime()-started)*1000)) bytes=unknown status=unknown failure=\(Self.failureClass(error)) retired=\(lifetime.isClosed)")
            throw error
        }
    }
    func warmPlaylist(ageMilliseconds: Int) {
        emit("livePlaylistCacheV1", "result=warmHit ageMs=\(ageMilliseconds) upstreamObservation=unavailable")
    }
    func cache(_ result: String, isInit: Bool, startedAt: CFTimeInterval, storedAt: CFTimeInterval?) {
        let now = CACurrentMediaTime()
        let age = storedAt.map { String(Int(max(0, now-$0)*1000)) } ?? "unknown"
        emit("liveSegmentCacheV1", "kind=\(isInit ? "initialization":"media") result=\(result) waitMs=\(Int(max(0,now-startedAt)*1000)) ageMs=\(age)")
    }
}

/// Bounded in-memory segment prefetch store with in-flight deduplication (`fetchOrJoin`).
/// Guarantees zero duplicate upstream downloads when `AVPlayer` requests a segment that
/// is already being prefetched or has just landed in memory.
actor LiveHLSSegmentPrefetchStore {
    struct CachedSegment: Sendable {
        let data: Data
        let contentType: String
        let isInit: Bool
        let storedAt: CFTimeInterval
    }

    private let maxEntries: Int
    private let maxBytes: Int
    private let mediaTTL: TimeInterval
    private let initTTL: TimeInterval
    private let maxPrefetchConcurrency: Int

    private var entries: [URL: CachedSegment] = [:]
    private var totalBytes = 0
    private var pending: [URL: Task<CachedSegment, Error>] = [:]
    private var activePrefetches = 0
    private var generation: UInt64 = 0

    private var cacheHits = 0
    private var coalescedHits = 0
    private var onDemandMisses = 0
    private var prefetchCompleted = 0

    init(
        maxEntries: Int = LiveHLSLocalPrefetchPolicy.maxCachedEntries,
        maxBytes: Int = LiveHLSLocalPrefetchPolicy.maxCachedBytes,
        mediaTTL: TimeInterval = LiveHLSLocalPrefetchPolicy.mediaSegmentTTL,
        initTTL: TimeInterval = LiveHLSLocalPrefetchPolicy.initSegmentTTL,
        maxPrefetchConcurrency: Int = LiveHLSLocalPrefetchPolicy.maxPrefetchConcurrency
    ) {
        self.maxEntries = max(maxEntries, 2)
        self.maxBytes = max(maxBytes, 1024 * 1024)
        self.mediaTTL = mediaTTL
        self.initTTL = initTTL
        self.maxPrefetchConcurrency = max(maxPrefetchConcurrency, 1)
    }

    @discardableResult func schedulePrefetch(
        url: URL, isInit: Bool, lifetime: LiveHLSProxyLifetime? = nil,
        fetcher: @escaping @Sendable () async throws -> (data: Data, contentType: String)
    ) -> Task<Void, Never>? {
        guard lifetime?.isClosed != true else { return nil }
        let now = CACurrentMediaTime()
        trimExpired(now: now)
        guard entries[url] == nil, pending[url] == nil else { return nil }
        guard isInit || activePrefetches < maxPrefetchConcurrency else { return nil }

        activePrefetches += 1
        let task = Task<CachedSegment, Error>(priority: .utility) {
            try lifetime?.check()
            let fetched = try await fetcher()
            return CachedSegment(
                data: fetched.data, contentType: fetched.contentType, isInit: isInit, storedAt: CACurrentMediaTime())
        }
        pending[url] = task

        // Return the existing completion observer for deterministic owner tests.
        return Task(priority: .utility) {
            do {
                let segment = try await task.value
                self.completePrefetch(url: url, task: task, lifetime: lifetime, result: .success(segment))
            } catch {
                self.completePrefetch(url: url, task: task, lifetime: lifetime, result: .failure(error))
            }
        }
    }

    func fetchOrJoin(
        url: URL, isInit: Bool, lifetime: LiveHLSProxyLifetime? = nil,
        telemetry: LiveHLSPlaybackTelemetry? = nil,
        fetcher: @escaping @Sendable () async throws -> (data: Data, contentType: String)
    ) async throws -> CachedSegment {
        try lifetime?.check()
        let now = CACurrentMediaTime()
        trimExpired(now: now)
        if let hit = entries[url] {
            cacheHits += 1
            telemetry?.cache("hit", isInit: isInit, startedAt: now, storedAt: hit.storedAt)
            return hit
        }
        let admittedGeneration = generation
        if let existingTask = pending[url] {
            coalescedHits += 1
            do {
                let segment = try await existingTask.value
                guard admittedGeneration == generation, lifetime?.isClosed != true else { throw CancellationError() }
                // A normal owner may already have published; never restore a
                // completed segment over a new owner after eviction/replacement.
                if pending[url] == existingTask { store(segment, for: url) }
                telemetry?.cache("joined", isInit: isInit, startedAt: now, storedAt: segment.storedAt)
                return segment
            } catch {
                guard admittedGeneration == generation, lifetime?.isClosed != true else { throw CancellationError() }
                telemetry?.cache("joinFailed", isInit: isInit, startedAt: now, storedAt: nil)
                throw error
            }
        }

        onDemandMisses += 1
        let task = Task<CachedSegment, Error>(priority: .userInitiated) {
            try lifetime?.check()
            let fetched = try await fetcher()
            return CachedSegment(
                data: fetched.data, contentType: fetched.contentType, isInit: isInit, storedAt: CACurrentMediaTime())
        }
        pending[url] = task
        do {
            let segment = try await task.value
            guard admittedGeneration == generation, pending[url] == task, lifetime?.isClosed != true else {
                throw CancellationError()
            }
            pending[url] = nil
            store(segment, for: url)
            telemetry?.cache("miss", isInit: isInit, startedAt: now, storedAt: segment.storedAt)
            return segment
        } catch {
            guard admittedGeneration == generation else { throw CancellationError() }
            if pending[url] == task { pending[url] = nil }
            try lifetime?.check()
            telemetry?.cache("missFailed", isInit: isInit, startedAt: now, storedAt: nil)
            throw error
        }
    }

    func invalidateAll() {
        generation &+= 1
        for task in pending.values { task.cancel() }
        pending.removeAll()
        entries.removeAll()
        totalBytes = 0
        activePrefetches = 0
    }

    func metrics(playlistCount: Int, failovers: Int) -> LiveHLSPrefetchMetrics {
        LiveHLSPrefetchMetrics(
            playlistCount: playlistCount,
            cacheHits: cacheHits,
            coalescedHits: coalescedHits,
            onDemandMisses: onDemandMisses,
            prefetchCompleted: prefetchCompleted,
            cachedEntryCount: entries.count,
            cachedBytes: totalBytes,
            failovers: failovers)
    }

    private func completePrefetch(url: URL, task: Task<CachedSegment, Error>,
        lifetime: LiveHLSProxyLifetime?, result: Result<CachedSegment, Error>) {
        // A canceled fetch can ignore cancellation and return data later.
        // Its old observer must not publish or debit a new owner's budget.
        guard pending[url] == task else { return }
        activePrefetches = max(0, activePrefetches - 1)
        pending[url] = nil
        if lifetime?.isClosed != true, case .success(let segment) = result {
            prefetchCompleted += 1
            store(segment, for: url)
        }
    }

    private func store(_ segment: CachedSegment, for url: URL) {
        if let existing = entries[url] {
            totalBytes = max(0, totalBytes - existing.data.count)
        }
        entries[url] = segment
        totalBytes += segment.data.count
        trimCapacity()
    }

    private func trimExpired(now: CFTimeInterval) {
        for (url, entry) in entries {
            let ttl = entry.isInit ? initTTL : mediaTTL
            if now - entry.storedAt > ttl {
                entries.removeValue(forKey: url)
                totalBytes = max(0, totalBytes - entry.data.count)
            }
        }
    }

    private func trimCapacity() {
        while entries.count > maxEntries || totalBytes > maxBytes {
            // Prefer evicting the oldest non-init media segment first so `EXT-X-MAP` stays warm.
            let candidate =
                entries.filter { !$0.value.isInit }.min { $0.value.storedAt < $1.value.storedAt }
                ?? entries.min { $0.value.storedAt < $1.value.storedAt }
            guard let (evictURL, evicted) = candidate else { break }
            entries.removeValue(forKey: evictURL)
            totalBytes = max(0, totalBytes - evicted.data.count)
        }
    }
}

/// Local 127.0.0.1 loopback proxy for Bilibili Live fMP4 HLS streams.
/// Intercepts live `.m3u8` refreshes, immediately prefetches `EXT-X-MAP` + the latest 2
/// announced fMP4 segments into bounded memory, serves `AVPlayer` requests from memory
/// or coalesced in-flight prefetch tasks, and fails over across alternate live CDN hosts.
nonisolated final class LiveHLSLocalPrefetchProxy: @unchecked Sendable {
    private struct ResourceRoute: Sendable {
        let remoteURL: URL
        let isInit: Bool
    }

    private struct RouteTableState {
        var nextID: UInt64 = 0
        var pathByResourceURL: [URL: String] = [:]
        var resourceByPath: [String: ResourceRoute] = [:]
        var pathByPlaylistURL: [URL: String] = [:]
        var playlistByPath: [String: URL] = [:]
        var playlistRequestCount: Int = 0
        var resourceOrder: [String] = []
        var initialWarmPlaylist: LiveHLSWarmPlaylist? = nil
    }

    private let listener: NWListener
    private let queue: DispatchQueue
    private let headers: [String: String]
    private let metricsID: String
    private let telemetry: LiveHLSPlaybackTelemetry
    var diagnosticOwnerID: String { telemetry.ownerID }
    private let healthTracker: LiveHLSNodeHealthTracker
    private let prefetchStore: LiveHLSSegmentPrefetchStore
    private let fetcher: any LiveHLSUpstreamFetcher
    private let routeLock = OSAllocatedUnfairLock(initialState: RouteTableState())
    private let maxTrackedResourceRoutes = 96

    nonisolated(unsafe) private var activeConnections: [ObjectIdentifier: NWConnection] = [:]
    nonisolated(unsafe) private var isStarted = false
    private let lifetime = LiveHLSProxyLifetime()
    private var isClosed: Bool { lifetime.isClosed }
    nonisolated(unsafe) private var baseURL: URL?

    init(
        primaryURL: URL,
        fallbackURLs: [URL] = [],
        headers: [String: String],
        metricsID: String,
        warmStartup: LiveHLSWarmStartupPayload? = nil,
        fetcher: any LiveHLSUpstreamFetcher = URLSessionLiveHLSFetcher.shared
    ) throws {
        self.listener = try NWListener(using: HLSLoopbackEndpointPolicy.tcpListenerParameters(), on: .any)
        self.queue = DispatchQueue(label: "cc.bili.local-live-hls", qos: .userInitiated)
        self.headers = headers
        self.metricsID = metricsID
        self.telemetry = LiveHLSPlaybackTelemetry(metricsID: metricsID)
        self.healthTracker = LiveHLSNodeHealthTracker(candidates: [primaryURL] + fallbackURLs)
        self.prefetchStore = warmStartup?.prefetchStore ?? LiveHLSSegmentPrefetchStore()
        self.fetcher = fetcher
        if let warmPlaylist = warmStartup?.playlist {
            self.routeLock.withLock { $0.initialWarmPlaylist = warmPlaylist }
        }
    }

    deinit {
        listener.cancel()
        activeConnections.values.forEach { $0.cancel() }
    }

    func start() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [weak self] in
                guard let self, !self.isClosed else {
                    continuation.resume(throwing: PlayerEngineError.unsupportedMedia)
                    return
                }
                guard !self.isStarted else {
                    if let baseURL = self.baseURL {
                        continuation.resume(returning: baseURL.appendingPathComponent("live.m3u8"))
                    } else {
                        continuation.resume(throwing: PlayerEngineError.unsupportedMedia)
                    }
                    return
                }
                self.isStarted = true
                let claimed = OSAllocatedUnfairLock(initialState: false)
                self.listener.stateUpdateHandler = { [weak self] state in
                    switch state {
                    case .ready:
                        guard claimed.withLock({ let was = $0; $0 = true; return !was }) else { return }
                        guard let self, !self.isClosed, let port = self.listener.port,
                            let root = URL(string: "http://127.0.0.1:\(port.rawValue)")
                        else {
                            self?.listener.cancel()
                            continuation.resume(throwing: PlayerEngineError.unsupportedMedia)
                            return
                        }
                        self.baseURL = root
                        continuation.resume(returning: root.appendingPathComponent("live.m3u8"))
                    case .failed(let error):
                        guard claimed.withLock({ let was = $0; $0 = true; return !was }) else { return }
                        continuation.resume(throwing: error)
                    case .cancelled:
                        guard claimed.withLock({ let was = $0; $0 = true; return !was }) else { return }
                        continuation.resume(throwing: CancellationError())
                    default:
                        break
                    }
                }
                self.listener.newConnectionHandler = { [weak self] conn in self?.handleConnection(conn) }
                self.listener.start(queue: self.queue)
            }
        }
    }

    func stop() {
        guard lifetime.close() else { return }
        let store = prefetchStore
        let tracker = healthTracker
        let id = metricsID
        let playlistCount = routeLock.withLock { $0.playlistRequestCount }
        Task(priority: .utility) {
            let stats = await store.metrics(playlistCount: playlistCount, failovers: tracker.failoverCount)
            if stats.playlistCount > 0 {
                PlayerMetricsLog.logger.info(
                    "[LiveHLSProxy] stop id=\(id, privacy: .public) playlists=\(stats.playlistCount, privacy: .public) hits=\(stats.cacheHits, privacy: .public) joined=\(stats.coalescedHits, privacy: .public) misses=\(stats.onDemandMisses, privacy: .public) failovers=\(stats.failovers, privacy: .public)"
                )
            }
            await store.invalidateAll()
        }
        queue.async { [weak self] in
            guard let self else { return }
            self.isStarted = false
            self.listener.cancel()
            self.activeConnections.values.forEach { $0.cancel() }
            self.activeConnections.removeAll(keepingCapacity: false)
        }
    }

    func metricsSnapshot() async -> LiveHLSPrefetchMetrics {
        let playlistCount = routeLock.withLock { $0.playlistRequestCount }
        return await prefetchStore.metrics(playlistCount: playlistCount, failovers: healthTracker.failoverCount)
    }

    private func handleConnection(_ connection: NWConnection) {
        guard !isClosed, HLSLoopbackEndpointPolicy.allows(connection.endpoint) else {
            connection.cancel()
            return
        }
        let id = ObjectIdentifier(connection)
        activeConnections[id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.activeConnections.removeValue(forKey: id)
            default:
                break
            }
        }
        connection.start(queue: queue)
        receiveRequest(from: connection, accumulatedData: Data())
    }

    private func receiveRequest(from connection: NWConnection, accumulatedData: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) {
            [weak self] data, _, isComplete, error in
            guard let self, !self.isClosed else {
                connection.cancel()
                return
            }
            if error != nil {
                connection.cancel()
                return
            }
            var buffer = accumulatedData
            if let data { buffer.append(data) }
            if let endRange = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let singleRequest = Data(buffer[..<endRange.upperBound])
                self.dispatchRequest(singleRequest, to: connection)
            } else if isComplete || buffer.count > 64 * 1024 {
                connection.cancel()
            } else {
                self.receiveRequest(from: connection, accumulatedData: buffer)
            }
        }
    }

    private func dispatchRequest(_ requestData: Data, to connection: NWConnection) {
        guard let request = HLSProxyRequest(data: requestData) else {
            sendError(400, reason: "Bad Request", to: connection)
            return
        }
        guard request.method == "GET" || request.method == "HEAD" else {
            sendError(405, reason: "Method Not Allowed", to: connection)
            return
        }
        let path = request.path
        if path == "/live.m3u8" {
            Task.detached(priority: .userInitiated) { [weak self] in
                guard let self else { return }
                await self.servePlaylist(explicitURL: nil, request: request, to: connection)
            }
            return
        }
        if let nestedPlaylistURL = routeLock.withLock({ $0.playlistByPath[path] }) {
            Task.detached(priority: .userInitiated) { [weak self] in
                guard let self else { return }
                await self.servePlaylist(explicitURL: nestedPlaylistURL, request: request, to: connection)
            }
            return
        }
        if let resource = routeLock.withLock({ $0.resourceByPath[path] }) {
            Task.detached(priority: .userInitiated) { [weak self] in
                guard let self else { return }
                await self.serveResource(resource, request: request, to: connection)
            }
            return
        }
        sendError(404, reason: "Not Found", to: connection)
    }

    // Same lifetime is checked around the real upstream playlist fetch;
    // a response arriving after stop is never admitted for rewrite/prefetch.
    func fetchPlaylistCandidate(_ url: URL) async throws -> LiveHLSUpstreamResponse {
        try lifetime.check()
        let response = try await telemetry.fetch(fetcher, url: url, headers: headers,
            timeout: 4.0, kind: .playlist, origin: .playlist, lifetime: lifetime)
        try lifetime.check()
        return response
    }

    private func servePlaylist(explicitURL: URL?, request: HLSProxyRequest, to connection: NWConnection) async {
        guard !isClosed else { connection.cancel(); return }
        let (requestNumber, warmPlaylist): (Int, LiveHLSWarmPlaylist?) = routeLock.withLock { state in
            state.playlistRequestCount += 1
            let warm = (explicitURL == nil && state.playlistRequestCount == 1) ? state.initialWarmPlaylist : nil
            if explicitURL == nil && state.playlistRequestCount == 1 {
                state.initialWarmPlaylist = nil
            }
            return (state.playlistRequestCount, warm)
        }
        let prefetchCount =
            (explicitURL == nil && requestNumber == 1)
            ? LiveHLSLocalPrefetchPolicy.startupPrefetchMediaSegments
            : LiveHLSLocalPrefetchPolicy.maxPrefetchMediaSegments
        let candidates = explicitURL.map { [$0] } ?? healthTracker.orderedCandidates()

        if let warm = warmPlaylist,
            candidates.first == warm.requestedURL,
            CACurrentMediaTime() - warm.fetchedAt <= LiveHLSLocalPrefetchPolicy.warmPlaylistTTL,
            warm.playlistText.contains("#EXTM3U")
        {
            healthTracker.recordSuccess(url: warm.requestedURL, elapsedMilliseconds: 0)
            let rewritten = LiveHLSManifestRewriter.rewrite(
                playlistText: warm.playlistText,
                resolvedPlaylistURL: warm.finalURL,
                maxPrefetchMediaSegments: prefetchCount,
                registerPlaylist: { [weak self] url in
                    self?.registerPlaylistRoute(for: url) ?? url.absoluteString
                },
                registerResource: { [weak self] url, isInit in
                    self?.registerResourceRoute(for: url, isInit: isInit) ?? url.absoluteString
                })
            if rewritten.isFMP4MediaPlaylist {
                for target in rewritten.prefetchTargets {
                    let targetURL = target.url
                    let isInit = target.isInit
                    let fetcher = self.fetcher
                    let headers = self.headers
                    let telemetry = self.telemetry, lifetime = self.lifetime
                    await prefetchStore.schedulePrefetch(url: targetURL, isInit: isInit, lifetime: lifetime) {
                        let res = try await telemetry.fetch(fetcher, url: targetURL, headers: headers, timeout: 5.0,
                            kind: isInit ? .initialization : .media, origin: .prefetch, lifetime: lifetime)
                        guard (200...299).contains(res.statusCode), !res.data.isEmpty else {
                            throw URLError(.badServerResponse)
                        }
                        return (res.data, Self.resolvedSegmentContentType(url: targetURL, headerType: res.contentType))
                    }
                }
            }
            let ageMs = max(0, Int(((CACurrentMediaTime() - warm.fetchedAt) * 1_000).rounded()))
            telemetry.warmPlaylist(ageMilliseconds: ageMs)
            PlayerMetricsLog.logger.info(
                "[LiveHLSProxy] warmPlaylistHit id=\(self.metricsID, privacy: .public) ageMs=\(ageMs, privacy: .public)"
            )
            let body = Data(rewritten.rewrittenPlaylist.utf8)
            sendBody(
                body, contentType: "application/vnd.apple.mpegurl", request: request,
                extraHeaders: [("Cache-Control", "no-store")], to: connection)
            return
        }

        var lastStatus = 502

        for candidateURL in candidates {
            guard !isClosed else { connection.cancel(); return }
            let start = CACurrentMediaTime()
            do {
                let response = try await fetchPlaylistCandidate(candidateURL)
                guard (200...299).contains(response.statusCode),
                    let playlistText = String(data: response.data, encoding: .utf8),
                    playlistText.contains("#EXTM3U")
                else {
                    lastStatus = response.statusCode
                    if explicitURL == nil { healthTracker.recordFailure(url: candidateURL) }
                    continue
                }
                let elapsedMs = max((CACurrentMediaTime() - start) * 1_000, 0)
                if explicitURL == nil { healthTracker.recordSuccess(url: candidateURL, elapsedMilliseconds: elapsedMs) }

                let rewritten = LiveHLSManifestRewriter.rewrite(
                    playlistText: playlistText,
                    resolvedPlaylistURL: response.finalURL,
                    maxPrefetchMediaSegments: prefetchCount,
                    registerPlaylist: { [weak self] url in
                        self?.registerPlaylistRoute(for: url) ?? url.absoluteString
                    },
                    registerResource: { [weak self] url, isInit in
                        self?.registerResourceRoute(for: url, isInit: isInit) ?? url.absoluteString
                    })

                // Immediately prefetch init map + latest 2 fMP4 segments in the background so
                // `AVPlayer`'s follow-up GET hits local memory or joins the in-flight transfer.
                if rewritten.isFMP4MediaPlaylist {
                    for target in rewritten.prefetchTargets {
                        let targetURL = target.url
                        let isInit = target.isInit
                        let fetcher = self.fetcher
                        let headers = self.headers
                        let telemetry = self.telemetry, lifetime = self.lifetime
                        await prefetchStore.schedulePrefetch(url: targetURL, isInit: isInit, lifetime: lifetime) {
                            let res = try await telemetry.fetch(fetcher, url: targetURL, headers: headers, timeout: 5.0,
                                kind: isInit ? .initialization : .media, origin: .prefetch, lifetime: lifetime)
                            guard (200...299).contains(res.statusCode), !res.data.isEmpty else {
                                throw URLError(.badServerResponse)
                            }
                            return (res.data, Self.resolvedSegmentContentType(url: targetURL, headerType: res.contentType))
                        }
                    }
                }

                let body = Data(rewritten.rewrittenPlaylist.utf8)
                sendBody(
                    body, contentType: "application/vnd.apple.mpegurl", request: request,
                    extraHeaders: [("Cache-Control", "no-store")], to: connection)
                return
            } catch {
                guard !isClosed, !Task.isCancelled, !(error is CancellationError) else { connection.cancel(); return }
                if explicitURL == nil { healthTracker.recordFailure(url: candidateURL) }
            }
        }
        sendError(lastStatus == 404 ? 404 : 502, reason: "Bad Gateway", to: connection)
    }

    private func serveResource(_ route: ResourceRoute, request: HLSProxyRequest, to connection: NWConnection) async {
        let remoteURL = route.remoteURL
        let isInit = route.isInit
        let fetcher = self.fetcher
        let headers = self.headers
        let telemetry = self.telemetry, lifetime = self.lifetime

        for attempt in 0..<2 {
            guard !isClosed, !Task.isCancelled else { connection.cancel(); return }
            do {
                let segment = try await prefetchStore.fetchOrJoin(url: remoteURL, isInit: isInit, lifetime: lifetime, telemetry: telemetry) {
                    let res = try await telemetry.fetch(fetcher, url: remoteURL, headers: headers, timeout: 6.0,
                        kind: isInit ? .initialization : .media, origin: .onDemand, lifetime: lifetime)
                    guard (200...299).contains(res.statusCode), !res.data.isEmpty else {
                        throw URLError(.badServerResponse)
                    }
                    return (res.data, Self.resolvedSegmentContentType(url: remoteURL, headerType: res.contentType))
                }
                sendBody(segment.data, contentType: segment.contentType, request: request, extraHeaders: [], to: connection)
                return
            } catch {
                guard !isClosed, !Task.isCancelled, !(error is CancellationError) else { connection.cancel(); return }
                if attempt == 0 {
                    try? await Task.sleep(nanoseconds: 120_000_000)
                }
            }
        }
        sendError(502, reason: "Bad Gateway", to: connection)
    }

    private func registerPlaylistRoute(for url: URL) -> String {
        routeLock.withLock { state in
            if let existing = state.pathByPlaylistURL[url] { return existing }
            state.nextID &+= 1
            let path = "/playlist/\(state.nextID).m3u8"
            state.pathByPlaylistURL[url] = path
            state.playlistByPath[path] = url
            return path
        }
    }

    private func registerResourceRoute(for url: URL, isInit: Bool) -> String {
        routeLock.withLock { state in
            if let existing = state.pathByResourceURL[url] { return existing }
            state.nextID &+= 1
            let ext = url.pathExtension.isEmpty ? (isInit ? "mp4" : "m4s") : url.pathExtension.lowercased()
            let prefix = isInit ? "/init/" : "/seg/"
            let path = "\(prefix)\(state.nextID).\(ext)"
            state.pathByResourceURL[url] = path
            state.resourceByPath[path] = ResourceRoute(remoteURL: url, isInit: isInit)
            if !isInit {
                state.resourceOrder.append(path)
                while state.resourceOrder.count > maxTrackedResourceRoutes {
                    let oldestPath = state.resourceOrder.removeFirst()
                    if let removed = state.resourceByPath.removeValue(forKey: oldestPath) {
                        state.pathByResourceURL.removeValue(forKey: removed.remoteURL)
                    }
                }
            }
            return path
        }
    }

    static func resolvedSegmentContentType(url: URL, headerType: String) -> String {
        let trimmed = headerType.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, trimmed.lowercased() != "application/octet-stream" { return trimmed }
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "m4s", "mp4", "m4v": return "video/mp4"
        case "m4a": return "audio/mp4"
        case "ts": return "video/mp2t"
        default: return "video/mp4"
        }
    }

    private func sendBody(
        _ data: Data, contentType: String, request: HLSProxyRequest,
        extraHeaders: [(String, String)], to connection: NWConnection
    ) {
        guard !isClosed else { connection.cancel(); return }
        let bodyData: Data
        let servedRange: HTTPByteRange?
        if let reqRange = request.range?.clamped(toLength: Int64(data.count)),
            let lower = Int(exactly: reqRange.start),
            let upper = Int(exactly: reqRange.endInclusive),
            lower >= 0, upper >= lower, upper < data.count
        {
            bodyData = Data(data[lower...upper])
            servedRange = reqRange
        } else {
            bodyData = data
            servedRange = nil
        }

        let responseBody = request.method == "HEAD" ? Data() : bodyData
        let built = HLSProxyHTTPResponseBuilder.dataResponse(
            contentType: contentType, request: request, responseLength: Int64(bodyData.count),
            totalLength: Int64(data.count), servedRange: servedRange, closesConnection: true)
        var headers = built.headers
        for (key, value) in extraHeaders { headers[key] = value }
        var raw = HLSProxyHTTPResponse(statusLine: built.statusLine, headers: headers).headerData
        raw.append(responseBody)
        queue.async { [weak self] in
            guard let self, !self.isClosed else { connection.cancel(); return }
            connection.send(content: raw, completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }

    private func sendError(_ statusCode: Int, reason: String, to connection: NWConnection) {
        guard !isClosed else { connection.cancel(); return }
        let built = HLSProxyHTTPResponseBuilder.errorResponse(statusCode: statusCode, reason: reason)
        var raw = built.response.headerData
        raw.append(built.body)
        queue.async { [weak self] in
            guard let self, !self.isClosed else { connection.cancel(); return }
            connection.send(content: raw, completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }
}
