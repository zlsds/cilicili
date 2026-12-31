import AVFoundation
import Foundation
import Network
import QuartzCore
import os

typealias HLSRemoteFailureHandler = @MainActor @Sendable (HLSBridgeFailureReason) -> Void

nonisolated struct HLSBridgeRemoteFailure: LocalizedError, Sendable {
    let category: HLSBridgeRemoteFailureCategory
    let statusCode: Int?
    let urlHost, rangeDescription, underlyingDescription: String?
    var isPolicyExclusion:Bool = false
    // Preserve typed temporary transport evidence when URLSession errors are
    // wrapped; generic .network must not make certificate failures retryable.
    var isTransientTransportFailure: Bool = false
    var reason: HLSBridgeFailureReason {
        HLSBridgeFailureReason(layer: isPolicyExclusion ? .local : .remoteRange, category: category, statusCode: statusCode, urlHost: urlHost,
            rangeDescription: rangeDescription, underlyingDescription: underlyingDescription)
    }
    var errorDescription: String? { isPolicyExclusion ? "当前线路已按播放设置排除 MCDN" : reason.playbackMessage }
    static func excludedMCDN(statusCode:Int?=nil)->Self {
        .init(category:.unknown,statusCode:statusCode,urlHost:nil,rangeDescription:nil,
              underlyingDescription:"excludedBiliMCDN",isPolicyExclusion:true)
    }
    static func httpStatus(_ statusCode: Int, url: URL?, range: HTTPByteRange?) -> HLSBridgeRemoteFailure {
        HLSBridgeRemoteFailure(
            category: category(forHTTPStatus: statusCode), statusCode: statusCode, urlHost: normalizedHost(url),
            rangeDescription: range.map(rangeDescription(for:)), underlyingDescription: "HTTP \(statusCode)")
    }
    static func urlSession(_ error: URLError, url: URL?, range: HTTPByteRange?) -> HLSBridgeRemoteFailure {
        HLSBridgeRemoteFailure(
            category: category(forURLErrorCode: error.code), statusCode: nil, urlHost: normalizedHost(url),
            rangeDescription: range.map(rangeDescription(for:)), underlyingDescription: error.localizedDescription,
            isTransientTransportFailure: PlaybackTransientRouteEvidence.isTemporaryConnectionError(error.code))
    }
    static func invalidRangeResponse(statusCode: Int, url: URL?, range: HTTPByteRange) -> HLSBridgeRemoteFailure {
        HLSBridgeRemoteFailure(category: .rangeUnsupported, statusCode: statusCode, urlHost: normalizedHost(url),
            rangeDescription: rangeDescription(for: range), underlyingDescription: "Range ignored by CDN")
    }
    static func emptyResponse(url: URL?, range: HTTPByteRange) -> HLSBridgeRemoteFailure {
        HLSBridgeRemoteFailure(category: .invalidResponse, statusCode: nil, urlHost: normalizedHost(url),
            rangeDescription: rangeDescription(for: range), underlyingDescription: "Empty range response")
    }
    static func midStreamStall(url: URL?, range: HTTPByteRange, stallSeconds: TimeInterval) -> HLSBridgeRemoteFailure {
        HLSBridgeRemoteFailure(
            category: .timeout, statusCode: nil, urlHost: normalizedHost(url),
            rangeDescription: rangeDescription(for: range),
            underlyingDescription: String(format: "Mid-stream stall (%.1fs)", stallSeconds))
    }
    static func midStreamSlowdown(url: URL?, range: HTTPByteRange) -> HLSBridgeRemoteFailure {
        HLSBridgeRemoteFailure(
            category: .timeout, statusCode: nil, urlHost: normalizedHost(url),
            rangeDescription: rangeDescription(for: range),
            underlyingDescription: "Mid-stream slowdown missed playback deadline")
    }
    static func truncatedResponse(url: URL?, range: HTTPByteRange, receivedBytes: Int64) -> HLSBridgeRemoteFailure {
        HLSBridgeRemoteFailure(
            category: .network, statusCode: nil, urlHost: normalizedHost(url),
            rangeDescription: rangeDescription(for: range),
            underlyingDescription: "Truncated range response (\(receivedBytes)/\(range.length)B)",
            isTransientTransportFailure: receivedBytes > 0)
    }
    static func playbackMessage(forHTTPStatus statusCode: Int) -> String? {
        reason(forHTTPStatus: statusCode)?.playbackMessage
    }
    static func allowsSameSourceRecovery(forHTTPStatus statusCode: Int) -> Bool {
        reason(forHTTPStatus: statusCode)?.allowsSameSourceRecovery ?? true
    }
    static func allowsSameSourceRecovery(forPlaybackMessage message: String) -> Bool {
        let terminalCategories: [HLSBridgeRemoteFailureCategory] = [.urlExpired, .authDenied, .rangeUnsupported, .rateLimited]
        return !terminalCategories.contains { message.contains($0.playbackMessage) }
    }
    static func proxyHTTPStatus(for error: Error) -> (statusCode: Int, reason: String) {
        reason(for: error).proxyHTTPStatus
    }
    static func shouldRecordSourceFailure(_ reason: HLSBridgeFailureReason, forRequestedURL url: URL) -> Bool {
        guard reason.shouldRecordSourceFailure, let requestedHost = normalizedHost(url) else { return false }
        // Fallback still sees the failed attempt. But a redirect's HTTP error is
        // not evidence that the original request host deserves a health penalty.
        if let failureHost = reason.urlHost { return failureHost.lowercased() == requestedHost }
        return reason.statusCode == nil
    }
    static func reason(for error: Error) -> HLSBridgeFailureReason {
        if error is HLSRangeLocalCacheError {
            return HLSBridgeFailureReason(layer:.local,category:.unknown,statusCode:nil,urlHost:nil,
                rangeDescription:nil,underlyingDescription:"rangeCacheWriteFailed")
        }
        if let local = error as? HLSRangeLocalConnectionError {
            let cancelled = local.underlying is CancellationError || (local.underlying as? URLError)?.code == .cancelled
            return HLSBridgeFailureReason(layer:.local,category:cancelled ? .cancelled:.unknown,statusCode:nil,urlHost:nil,
                rangeDescription:nil,underlyingDescription:cancelled ? "loopbackCancelled":"loopbackWriteFailed")
        }
        if let failure = error as? HLSBridgeRemoteFailure { return failure.reason }
        if let reason = reasonForAVFoundationError(error) { return reason }
        if let streamError = error as? HLSRangeStreamError {
            switch streamError {
            case .responseAlreadyStarted(let underlying):
                let underlyingReason = reason(for: underlying)
                if underlyingReason.layer == .local { return underlyingReason }
                return HLSBridgeFailureReason(
                    layer: .stream, category: underlyingReason.category, statusCode: underlyingReason.statusCode,
                    urlHost: underlyingReason.urlHost, rangeDescription: underlyingReason.rangeDescription,
                    underlyingDescription: underlyingReason.underlyingDescription)
            case .notCacheable: return HLSBridgeFailureReason(
                    layer: .stream, category: .invalidResponse, statusCode: nil, urlHost: nil, rangeDescription: nil,
                    underlyingDescription: streamError.localizedDescription)
            }
        }
        if error is CancellationError {
            return HLSBridgeFailureReason(
                layer: .local, category: .cancelled, statusCode: nil, urlHost: nil, rangeDescription: nil,
                underlyingDescription: error.localizedDescription)
        }
        if let urlError = error as? URLError {
            return HLSBridgeFailureReason(
                layer: .remoteRange, category: category(forURLErrorCode: urlError.code), statusCode: nil, urlHost: nil,
                rangeDescription: nil, underlyingDescription: urlError.localizedDescription)
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            return HLSBridgeFailureReason(
                layer: .remoteRange, category: category(forURLErrorCode: URLError.Code(rawValue: nsError.code)),
                statusCode: nil, urlHost: nil, rangeDescription: nil,
                underlyingDescription: nsError.localizedDescription)
        }
        return HLSBridgeFailureReason(
            layer: .local, category: .unknown, statusCode: nil, urlHost: nil, rangeDescription: nil,
            underlyingDescription: error.localizedDescription)
    }
    static func reason(forHTTPStatus statusCode: Int) -> HLSBridgeFailureReason? {
        switch statusCode {
        case 401, 403, 404, 410, 412, 416, 429, 500...599: HLSBridgeFailureReason(
                layer: .remoteRange, category: category(forHTTPStatus: statusCode), statusCode: statusCode,
                urlHost: nil, rangeDescription: nil, underlyingDescription: "HTTP \(statusCode)")
        default: nil
        }
    }
    private static func reasonForAVFoundationError(_ error: Error) -> HLSBridgeFailureReason? {
        let nsError = error as NSError
        guard nsError.domain == AVFoundationErrorDomain else { return nil }
        let category: HLSBridgeRemoteFailureCategory
        switch nsError.code {
        case AVError.Code.decoderNotFound.rawValue, AVError.Code.decoderTemporarilyUnavailable.rawValue:
            category = .decoderFailed
        case AVError.Code.fileFormatNotRecognized.rawValue, AVError.Code.unsupportedOutputSettings.rawValue:
            category = .codecUnsupported
        case AVError.Code.contentIsNotAuthorized.rawValue: category = .authDenied
        case AVError.Code.contentIsUnavailable.rawValue: category = .invalidResponse
        default: return nil
        }
        return HLSBridgeFailureReason(
            layer: .avPlayerItem, category: category, statusCode: nil, urlHost: nil, rangeDescription: nil,
            underlyingDescription: nsError.localizedDescription)
    }
    private static func category(forHTTPStatus statusCode: Int) -> HLSBridgeRemoteFailureCategory {
        switch statusCode {
        case 401, 403: .authDenied
        case 404, 410, 412: .urlExpired
        case 416: .rangeUnsupported
        case 429: .rateLimited
        case 500...599: .serverUnavailable
        default: .invalidResponse
        }
    }
    private static func category(forURLErrorCode code: URLError.Code) -> HLSBridgeRemoteFailureCategory {
        switch code {
        case .cancelled: .cancelled
        case .timedOut: .timeout
        default: .network
        }
    }
    private static func normalizedHost(_ url: URL?) -> String? {
        guard let host = url?.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !host.isEmpty else {
            return nil
        }
        return host
    }
    private static func rangeDescription(for range: HTTPByteRange) -> String { "\(range.start)-\(range.endInclusive)" }
}

enum HLSRangeStreamError: LocalizedError {
    case responseAlreadyStarted(Error)
    case notCacheable
    nonisolated var isRetryable: Bool {
        if case .notCacheable = self { return true }
        return false
    }
    nonisolated var errorDescription: String? {
        switch self {
        case .responseAlreadyStarted(let error): error.localizedDescription
        case .notCacheable: "range is too large to cache"
        }
    }
}

enum HLSByteRangeFetchStrategy: Sendable {
    case sequential, fastFallback
    nonisolated var isFastFallback: Bool { self == .fastFallback }
    nonisolated var logLabel: String { self == .sequential ? "sequential" : "fastFallback" }
}

struct HLSBootstrapFetchPolicy: Sendable {
    let fetchStrategy: HLSByteRangeFetchStrategy
    let remoteRequestPolicy: HLSRemoteByteRangeRequestPolicy
}

struct HLSRemoteByteRangeRequestPolicy: Sendable {
    let attempts: Int
    let smallRangeTimeout, largeRangeTimeout: TimeInterval
    let retryDelayNanoseconds, firstFallbackDelayNanoseconds, additionalFallbackDelayNanoseconds: UInt64
    nonisolated static func `default`(for range: HTTPByteRange) -> HLSRemoteByteRangeRequestPolicy {
        HLSRemoteByteRangeRequestPolicy(
            attempts: 2, smallRangeTimeout: 1.6, largeRangeTimeout: 2.4, retryDelayNanoseconds: 90_000_000,
            firstFallbackDelayNanoseconds: 55_000_000, additionalFallbackDelayNanoseconds: 45_000_000)
    }
    nonisolated static func startupIndex(urlCount: Int) -> HLSRemoteByteRangeRequestPolicy {
        urlCount > 1 ? HLSRemoteByteRangeRequestPolicy(
                attempts: 1, smallRangeTimeout: 0.78, largeRangeTimeout: 1.05, retryDelayNanoseconds: 0,
                firstFallbackDelayNanoseconds: 18_000_000, additionalFallbackDelayNanoseconds: 22_000_000)
            : HLSRemoteByteRangeRequestPolicy(
                attempts: 2, smallRangeTimeout: 0.85, largeRangeTimeout: 1.1, retryDelayNanoseconds: 45_000_000,
                firstFallbackDelayNanoseconds: 55_000_000, additionalFallbackDelayNanoseconds: 45_000_000)
    }
    nonisolated static func cellularStartupIndex(urlCount: Int) -> HLSRemoteByteRangeRequestPolicy {
        guard urlCount > 1 else { return startupIndex(urlCount: urlCount) }
        return HLSRemoteByteRangeRequestPolicy(
            attempts: 1, smallRangeTimeout: 0.78, largeRangeTimeout: 1.05, retryDelayNanoseconds: 0,
            firstFallbackDelayNanoseconds: 220_000_000, additionalFallbackDelayNanoseconds: 180_000_000)
    }
    nonisolated static func bootstrapFetchPolicy(urlCount: Int, environment: PlaybackEnvironment
    ) -> HLSBootstrapFetchPolicy {
        if !environment.shouldPreferConservativePlayback {
            return HLSBootstrapFetchPolicy(
                fetchStrategy: .fastFallback, remoteRequestPolicy: .startupIndex(urlCount: urlCount))
        }
        if environment.networkClass == .cellular, !environment.isLowPowerModeEnabled,
            !environment.isThermallyConstrained {
            return HLSBootstrapFetchPolicy(
                fetchStrategy: .fastFallback, remoteRequestPolicy: .cellularStartupIndex(urlCount: urlCount))
        }
        return HLSBootstrapFetchPolicy(
            fetchStrategy: .sequential, remoteRequestPolicy: .startupIndex(urlCount: urlCount))
    }
    nonisolated func timeoutInterval(for range: HTTPByteRange) -> TimeInterval {
        range.length > 1_500_000 ? largeRangeTimeout : smallRangeTimeout
    }
    nonisolated func fastFallbackDelayNanoseconds(forSourceIndex index: Int) -> UInt64 {
        index > 0 ? firstFallbackDelayNanoseconds + UInt64(max(index - 1, 0)) * additionalFallbackDelayNanoseconds : 0
    }
}

extension VideoRangeExternalFetchReservation {
    nonisolated var isReserved: Bool {
        if case .reserved = self { return true }
        return false
    }
}

struct HLSRenditionTimelineOffset: Sendable { let baseMediaDecodeTimeTicks: UInt64 }

actor HLSProxyStartupMetrics {
    static let shared = HLSProxyStartupMetrics()
    private let maxSessionCount = 36
    private var sessions: [String: Session] = [:]
    private var order: [String] = []
    func reset(metricsID: String?) {
        guard let metricsID, !metricsID.isEmpty else { return }
        sessions[metricsID] = nil
        order.removeAll { $0 == metricsID }
    }
    func summary(metricsID: String?) -> String? {
        guard let metricsID, !metricsID.isEmpty, let session = sessions[metricsID], session.hasEntries else {
            return nil
        }
        return session.summary
    }
    func record(metricsID: String?, path: String, bytes: Int, elapsedMilliseconds: Double, source: String) async {
        guard let metricsID, !metricsID.isEmpty, let bucket = StartupBucket(path: path) else { return }
        var session = sessions[metricsID] ?? Session()
        guard session.record(bucket, bytes: bytes, elapsedMilliseconds: elapsedMilliseconds, source: source) else {
            return }
        if sessions[metricsID] == nil { order.append(metricsID) }
        sessions[metricsID] = session
        if order.count > maxSessionCount {
            let overflow = order.count - maxSessionCount
            for key in order.prefix(overflow) { sessions[key] = nil }
            order.removeFirst(overflow)
        }
        let message = session.summary
        SharedRelayMetrics.logger.info(
            "hlsProxyStartup id=\(metricsID, privacy: .public) path=\(path, privacy: .public) source=\(source, privacy: .public) elapsedMs=\(elapsedMilliseconds, format: .fixed(precision: 1), privacy: .public) bytes=\(bytes, privacy: .public) summary=\(message, privacy: .public)"
        )
        await SharedRelayMetrics.record(.network, metricsID: metricsID, message: message)
    }
    private struct Session: Sendable {
        private var entries: [StartupBucket: Entry] = [:]
        var hasEntries: Bool { !entries.isEmpty }
        var summary: String {
            ["HLS", "m:\(value(.masterPlaylist))", "v/a:\(value(.videoPlaylist))/\(value(.audioPlaylist))",
                "init:\(value(.videoInit))/\(value(.audioInit))",
                "seg0:\(value(.videoSegment0))/\(value(.audioSegment0))",
                "seg1:\(value(.videoSegment1))/\(value(.audioSegment1))", ].joined(separator: " ")
        }
        mutating func record(_ bucket: StartupBucket, bytes: Int, elapsedMilliseconds: Double, source: String) -> Bool {
            let rounded = max(0, Int(elapsedMilliseconds.rounded()))
            if let existing = entries[bucket], existing.elapsedMilliseconds <= rounded { return false }
            entries[bucket] = Entry(bytes: bytes, elapsedMilliseconds: rounded, source: source)
            return true
        }
        private func value(_ bucket: StartupBucket) -> String { entries[bucket].map { "\($0.elapsedMilliseconds)" } ?? "-" }
    }
    private struct Entry: Sendable {
        let bytes, elapsedMilliseconds: Int
        let source: String
    }
    private enum StartupBucket: Hashable, Sendable {
        case masterPlaylist, videoPlaylist, audioPlaylist, videoInit, audioInit
        case videoSegment0, audioSegment0, videoSegment1, audioSegment1
        init?(path: String) {
            let normalizedPath = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
            switch normalizedPath {
            case "/master.m3u8": self = .masterPlaylist
            case "/audio.m3u8": self = .audioPlaylist
            default:
                let components = normalizedPath.split(separator: "/").map(String.init)
                if components.count == 1, components[0].hasPrefix("video"), components[0].hasSuffix(".m3u8") {
                    self = .videoPlaylist
                    return }
                guard components.count == 3, components[0] == "media" else { return nil }
                let isVideo = components[1].hasPrefix("video")
                let isAudio = components[1] == "audio"
                switch (isVideo, isAudio, components[2]) {
                case (true, false, "init.mp4"): self = .videoInit
                case (false, true, "init.mp4"): self = .audioInit
                case (true, false, "segment-0.m4s"): self = .videoSegment0
                case (false, true, "segment-0.m4s"): self = .audioSegment0
                case (true, false, "segment-1.m4s"): self = .videoSegment1
                case (false, true, "segment-1.m4s"): self = .audioSegment1
                default: return nil
                }
            }
        }
    }
}

actor HLSProxyCacheMetrics {
    static let shared = HLSProxyCacheMetrics()
    private let maxSessionCount = 36
    private var sessions: [String: Session] = [:]
    private var order: [String] = []
    private var updateCounts: [String: Int] = [:]
    func record(metricsID: String?, path: String, source: String, bytes: Int, elapsedMilliseconds: Double) async {
        guard let metricsID, !metricsID.isEmpty else { return }
        var session = sessions[metricsID] ?? Session()
        if sessions[metricsID] == nil { order.append(metricsID) }
        session.record(source: source, bytes: bytes, elapsedMilliseconds: elapsedMilliseconds)
        sessions[metricsID] = session
        if order.count > maxSessionCount {
            let overflow = order.count - maxSessionCount
            for key in order.prefix(overflow) {
                sessions[key] = nil
                updateCounts[key] = nil
            }
            order.removeFirst(overflow)
        }
        let message = session.summary
        SharedRelayMetrics.logger.info(
            "hlsProxyCache id=\(metricsID, privacy: .public) path=\(path, privacy: .public) source=\(source, privacy: .public) elapsedMs=\(elapsedMilliseconds, format: .fixed(precision: 1), privacy: .public) bytes=\(bytes, privacy: .public) summary=\(message, privacy: .public)"
        )
        let count = (updateCounts[metricsID] ?? 0) + 1
        updateCounts[metricsID] = count
        if count <= 2 || count.isMultiple(of: 12) {
            await SharedRelayMetrics.record(.mediaCache, metricsID: metricsID, message: message)
        }
    }
    private struct Session: Sendable {
        private var cacheHits = 0
        private var remoteFetches = 0
        private var streamedRanges = 0
        private var joinedRanges = 0
        private var totalBytes = 0
        private var bestElapsedMilliseconds: Int?
        var summary: String {
            ["Cache", "hit:\(cacheHits)", "fetch:\(remoteFetches)", "stream:\(streamedRanges)",
                "join:\(joinedRanges)", "bytes:\(totalBytes / 1024)KB",
                "best:\(bestElapsedMilliseconds.map { "\($0)ms" } ?? "-")", ].joined(separator: " ")
        }
        mutating func record(source: String, bytes: Int, elapsedMilliseconds: Double) {
            if source.contains("Cache") || source == "cache" {
                cacheHits += 1
            } else if source == "streamJoin" {
                joinedRanges += 1
            } else if source == "stream" {
                streamedRanges += 1
            } else { remoteFetches += 1 }
            totalBytes += max(bytes, 0)
            let roundedElapsed = max(0, Int(elapsedMilliseconds.rounded()))
            if roundedElapsed > 0, bestElapsedMilliseconds.map({ roundedElapsed < $0 }) ?? true {
                bestElapsedMilliseconds = roundedElapsed
            }
        }
    }
}

nonisolated final class HLSProxyFailureStore: @unchecked Sendable {
    private let lock = NSLock()
    nonisolated(unsafe) private var value: (reason: HLSBridgeFailureReason, date: Date)?
    nonisolated func record(_ error: Error, now: Date = Date()) {
        record(HLSBridgeRemoteFailure.reason(for: error), now: now)
    }
    nonisolated func record(_ reason: HLSBridgeFailureReason, now: Date = Date()) {
        lock.lock()
        value = (reason, now)
        lock.unlock()
    }
    nonisolated func clear() {
        lock.lock();value=nil;lock.unlock()
    }
    nonisolated func recentReason(maxAge: TimeInterval = 12, now: Date = Date()) -> HLSBridgeFailureReason? {
        lock.lock()
        defer { lock.unlock() }
        guard let value, now.timeIntervalSince(value.date) <= maxAge else { return nil }
        return value.reason
    }
}

extension Array { nonisolated subscript(safe index: Index) -> Element? { indices.contains(index) ? self[index] : nil } }

struct HLSProxyRequest: Sendable {
    let method, path: String
    let range: HTTPByteRange?
    let shouldCloseConnection: Bool
    nonisolated init?(data: Data) {
        guard let rawRequest = String(data: data, encoding: .utf8), !rawRequest.isEmpty else { return nil }
        var lineStart = rawRequest.startIndex
        guard let firstLineRange = Self.nextLine(in: rawRequest, from: &lineStart) else { return nil }
        let requestLine = rawRequest[firstLineRange]
        guard let firstSpace = requestLine.firstIndex(of: " ") else { return nil }
        let parsedMethod = String(requestLine[..<firstSpace])
        guard !parsedMethod.isEmpty else { return nil }
        var afterFirstSpace = requestLine.index(after: firstSpace)
        while afterFirstSpace < requestLine.endIndex && requestLine[afterFirstSpace] == " " {
            afterFirstSpace = requestLine.index(after: afterFirstSpace)
        }
        guard afterFirstSpace < requestLine.endIndex else { return nil }
        let pathEnd: String.Index
        let isHTTP11: Bool
        if let secondSpace = requestLine[afterFirstSpace...].firstIndex(of: " ") {
            pathEnd = secondSpace
            let versionStart = requestLine.index(after: secondSpace)
            isHTTP11 = Self.asciiEqualsIgnoreCase(Self.trimmedASCII(requestLine[versionStart...]), "http/1.1")
        } else {
            pathEnd = requestLine.endIndex
            isHTTP11 = false
        }
        method = parsedMethod
        let rawPath = requestLine[afterFirstSpace..<pathEnd]
        path = Self.normalizedRequestPath(rawPath)
        var parsedRange: HTTPByteRange?
        var hasClose = false
        var hasKeepAlive = false
        while let headerLineRange = Self.nextLine(in: rawRequest, from: &lineStart) {
            let line = rawRequest[headerLineRange]
            if line.isEmpty { break }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = Self.trimmedASCII(line[..<colon])
            let valueStart = line.index(after: colon)
            if Self.asciiEqualsIgnoreCase(key, "range") {
                let value = Self.trimmedASCII(line[valueStart...])
                parsedRange = HTTPByteRange(httpHeaderValue: String(value))
            } else if Self.asciiEqualsIgnoreCase(key, "connection") {
                let value = Self.trimmedASCII(line[valueStart...]).lowercased()
                if value.contains("close") { hasClose = true }
                if value.contains("keep-alive") { hasKeepAlive = true }
            }
        }
        range = parsedRange
        if hasClose {
            shouldCloseConnection = true
        } else if isHTTP11 {
            shouldCloseConnection = false
        } else {
            shouldCloseConnection = !hasKeepAlive
        }
    }
    private nonisolated static func nextLine(in text: String, from cursor: inout String.Index) -> Range<String.Index>? {
        guard cursor < text.endIndex else { return nil }
        let start = cursor
        var idx = start
        while idx < text.endIndex {
            let ch = text[idx]
            if ch == "\r\n" || ch == "\n" || ch == "\r" {
                let end = idx
                cursor = text.index(after: idx)
                return start..<end
            }
            idx = text.index(after: idx)
        }
        cursor = text.endIndex
        return start..<text.endIndex
    }
    @inline(__always) private nonisolated static func trimmedASCII(_ slice: Substring) -> Substring {
        var s = slice.startIndex
        var e = slice.endIndex
        while s < e && (slice[s] == " " || slice[s] == "\t") { s = slice.index(after: s) }
        while e > s {
            let prev = slice.index(before: e)
            if slice[prev] == " " || slice[prev] == "\t" { e = prev } else { break }
        }
        return slice[s..<e]
    }
    @inline(__always) private nonisolated static func asciiEqualsIgnoreCase(_ lhs: Substring, _ lowercaseTarget: StaticString)
        -> Bool
    {
        let utf8 = lhs.utf8
        guard utf8.count == lowercaseTarget.utf8CodeUnitCount else { return false }
        var idx = utf8.startIndex
        return lowercaseTarget.withUTF8Buffer { target in
            for targetByte in target {
                var b = utf8[idx]
                if b >= 0x41 && b <= 0x5A { b &+= 32 }
                if b != targetByte { return false }
                utf8.formIndex(after: &idx)
            }
            return true
        }
    }
    private nonisolated static func normalizedRequestPath(_ rawPath: Substring) -> String {
        if !rawPath.utf8.contains(where: { $0 == 0x3F || $0 == 0x23 || $0 == 0x25 }) {  // '?', '#', '%'
            return String(rawPath)
        }
        if let path = URLComponents(string: "http://127.0.0.1\(rawPath)")?.path { return path }
        return String(rawPath)
    }
}

struct HLSProxyHTTPResponse: Sendable {
    let statusLine: String
    let headers: [String: String]
    nonisolated var headerData: Data {
        var data = Data()
        data.reserveCapacity(statusLine.utf8.count + headers.count * 36 + 6)
        data.append(contentsOf: statusLine.utf8)
        let crlf: [UInt8] = [0x0D, 0x0A]
        let colonSpace: [UInt8] = [0x3A, 0x20]
        for (key, value) in headers {
            data.append(contentsOf: crlf)
            data.append(contentsOf: key.utf8)
            data.append(contentsOf: colonSpace)
            data.append(contentsOf: value.utf8)
        }
        data.append(contentsOf: crlf)
        data.append(contentsOf: crlf)
        return data
    }
}

enum HLSProxyHTTPResponseBuilder {
    nonisolated static func dataResponse(
        contentType: String, request: HLSProxyRequest, responseLength: Int64, totalLength: Int64? = nil,
        servedRange: HTTPByteRange? = nil, closesConnection: Bool = true) -> HLSProxyHTTPResponse {
        var headers = [
            "Content-Type": contentType, "Content-Length": "\(max(responseLength, 0))", "Accept-Ranges": "bytes",
            "Cache-Control": request.path.hasSuffix(".m3u8") ? "no-cache" : "public, max-age=3600",
            "Connection": closesConnection ? "close" : "keep-alive", ]
        let statusLine: String
        if let servedRange, let totalLength {
            statusLine = "HTTP/1.1 206 Partial Content"
            headers["Content-Range"] = "bytes \(servedRange.start)-\(servedRange.endInclusive)/\(totalLength)"
        } else { statusLine = "HTTP/1.1 200 OK" }
        return HLSProxyHTTPResponse(statusLine: statusLine, headers: headers)
    }
    nonisolated static func errorResponse(statusCode: Int, reason: String
    ) -> (response: HLSProxyHTTPResponse, body: Data) {
        let body = Data(reason.utf8)
        let response = HLSProxyHTTPResponse(statusLine: "HTTP/1.1 \(statusCode) \(reason)", headers: [
                "Content-Type": "text/plain; charset=utf-8", "Content-Length": "\(body.count)", "Connection": "close",])
        return (response, body)
    }
}

enum HLSLoopbackEndpointPolicy {
    nonisolated static func tcpListenerParameters() throws -> NWParameters {
        guard let address = IPv4Address("127.0.0.1") else { throw PlayerEngineError.unsupportedMedia }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(address), port: .any)
        return parameters
    }
    nonisolated static func allows(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        let value = "\(host)".lowercased()
        return value == "127.0.0.1" || value == "::1" || value == "localhost"
    }
}

nonisolated struct HLSRemoteDeterministicIdentityError: Error, Sendable {
    let underlying: HLSBridgeRemoteFailure
}

/// Preserves positively identified clean transport reset (`networkConnectionLost` / `ECONNRESET` / `EPIPE`)
/// for MPV-only same-origin reconnect logic before `HLSBridgeRemoteFailure.urlSession` discards the code.
nonisolated struct HLSRemoteCleanTransportResetError: Error, Sendable {
    let underlying: Error
}

nonisolated struct HLSRemoteIdentityPolicy: Sendable {
    var expectedTotalLength: Int64?
    var expectedStrongETag: String?
    var requireStrongETagForResume = true
    var requireStrict206 = true
    /// Total downstream silence budget measured from the last verified byte written to the local sink
    /// (paused during local sink writes so MPV backpressure never consumes remote recovery budget).
    var downstreamSilentDeadlineSeconds: TimeInterval = 4.8
    /// Disable still-making-progress slowdown switching so buffered/backpressured MPV streams never churn.
    var disableProgressSlowdown = true
    /// Do not record transfer throughput into the global `HLSTransferPaceMeter` singleton.
    var recordGlobalPaceMetrics = false
    /// Flush each untransformed validated upstream chunk immediately (avoids 32 KiB coalescing stalls).
    var flushEachValidatedChunk = true
    /// Optional explicit upper bound on resumes per recovery episode (clamped to `maxMidStreamResumes`).
    var maxResumes: Int? = nil
    /// Minimum verified bytes delivered since the last failure before resetting the episode retry counter.
    var stableProgressResetBytes: Int64 = 256 * 1024
    /// Minimum continuous verified seconds delivered since the last failure before resetting the episode retry counter.
    var stableProgressResetSeconds: TimeInterval = 3.0
    /// Optional remote-only stall timeout (bypasses `.startupDefault` 1.4s urgency).
    var stallTimeoutSeconds: TimeInterval? = 1.6
    /// Optional dynamic remote-only stall timeout evaluated live by the watchdog
    /// (e.g., 0.40s before startup audio acceptance, relaxing to 1.6s mid-playback).
    var dynamicStallTimeoutSeconds: (@Sendable () -> TimeInterval)? = nil
    /// Permits post-acceptance single-source streams (e.g. pinned local audio relay)
    /// to resume on the same verified origin across transient stalls and network
    /// generation transitions, still bounded by ETag/length/budget/silent-deadline.
    var allowSingleSourceTransientResume: Bool = false
    /// Optional per-request URLRequest timeout (overrides hardcoded 2.0/3.2s when provided).
    var requestTimeoutSeconds: TimeInterval? = nil
    /// Captures the current network path generation per actual upstream leg attempt.
    var currentNetworkGeneration: (@Sendable () -> UInt64)? = nil
    /// Returns a monotonic attempt sequence per actual upstream leg.
    var nextAttemptSequence: (@Sendable () -> UInt64)? = nil
    /// Returns whether a candidate URL is already deterministically rejected in the given epoch.
    var isCandidateRejectedInEpoch: (@Sendable (URL, UInt64) -> Bool)? = nil
    /// Records deterministic validator mismatch strictly for this pinned object and epoch.
    var onDeterministicIdentityFailure: (@Sendable (URL, UInt64, String?) -> Void)? = nil
    /// Atomically charges one recovery attempt before opening an alternate leg (returns false to stop).
    var onBeforeResumeAttempt: (@Sendable (UInt64) -> Bool)? = nil
    /// Collection is scoped to an admitted initial native GET, not a transport policy.
    var collectsInitialNativeVideoBody: Bool = false
    /// Reports the validated strong ETag (or `nil` if absent) observed on a verified leg.
    var onVerifiedLegStrongETag: (@Sendable (URL, UInt64, String?) -> Void)? = nil
    /// Invoked once a leg delivers strict verified bytes; optional duration is first observed positive raw body, not server TTFB.
    var onVerifiedLegDelivered: (@Sendable (URL, UInt64, UInt64, Int?) -> Void)? = nil
    /// Reports sustained verified output for bounded rolling budget replenishment (with cooldown).
    var onSustainedVerifiedDelivery: (@Sendable (Int64) -> Void)? = nil
}

nonisolated enum HLSRemoteObjectIdentityValidator {
    struct ValidatedHeaders: Equatable, Sendable {
        let statusCode: Int
        let strongETag: String?
        let totalLength: Int64?
        let contentType: String?
    }
    static func strongQuotedETag(_ rawETag: String?) -> String? {
        guard let candidate = SharedHTTPIdentity.normalizedStrongIfRangeETag(rawETag) else { return nil }
        let bytes = Array(candidate.utf8)
        guard bytes.count >= 3, bytes.first == 0x22, bytes.last == 0x22 else { return nil }
        for b in bytes[1..<(bytes.count - 1)] {
            guard b == 0x21 || (b >= 0x23 && b <= 0x7E) || b >= 0x80 else { return nil }
        }
        return candidate
    }
    static func strictContentRange(_ raw: String?) -> (range: HTTPByteRange, totalLength: Int64)? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              trimmed.utf8.count > 6,
              trimmed.prefix(6).lowercased() == "bytes "
        else { return nil }
        let parts = trimmed.dropFirst(6).split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, let total = parseStrictUInt64(parts[1]), total > 0 else { return nil }
        let bounds = parts[0].split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard bounds.count == 2,
              let start = parseStrictUInt64(bounds[0]),
              let end = parseStrictUInt64(bounds[1]),
              start <= end, end < total
        else { return nil }
        return (HTTPByteRange(start: start, endInclusive: end), total)
    }
    private static func parseStrictUInt64<S: StringProtocol>(_ value: S) -> Int64? {
        guard !value.isEmpty, value.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
        return Int64(value)
    }
    static func isIdentityContentEncoding(_ raw: String?) -> Bool {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !trimmed.isEmpty else {
            return true
        }
        return trimmed == "identity"
    }
    static func validateStrict(
        _ response: URLResponse, requestedRange: HTTPByteRange, expectedTotalLength: Int64?,
        expectedStrongETag: String?, requireStrongETag: Bool, requireStrict206: Bool = true
    ) throws -> ValidatedHeaders {
        guard let http = response as? HTTPURLResponse else {
            throw HLSBridgeRemoteFailure.invalidRangeResponse(statusCode: 0, url: response.url, range: requestedRange)
        }
        guard (200...299).contains(http.statusCode) else {
            throw HLSBridgeRemoteFailure.httpStatus(http.statusCode, url: http.url, range: requestedRange)
        }
        guard isIdentityContentEncoding(http.value(forHTTPHeaderField: "Content-Encoding")) else {
            throw HLSRemoteDeterministicIdentityError(
                underlying: HLSBridgeRemoteFailure.invalidRangeResponse(
                    statusCode: http.statusCode, url: http.url, range: requestedRange))
        }
        let strongETag = strongQuotedETag(http.value(forHTTPHeaderField: "ETag"))
        if let expectedStrongETag {
            guard strongETag == expectedStrongETag else {
                throw HLSRemoteDeterministicIdentityError(
                    underlying: HLSBridgeRemoteFailure.invalidRangeResponse(
                        statusCode: http.statusCode, url: http.url, range: requestedRange))
            }
        } else if requireStrongETag && strongETag == nil {
            throw HLSRemoteDeterministicIdentityError(
                underlying: HLSBridgeRemoteFailure.invalidRangeResponse(
                    statusCode: http.statusCode, url: http.url, range: requestedRange))
        }
        let rawCL = http.value(forHTTPHeaderField: "Content-Length")?.trimmingCharacters(in: .whitespacesAndNewlines)
        if http.statusCode == 206 {
            guard let parsed = strictContentRange(http.value(forHTTPHeaderField: "Content-Range")),
                  parsed.range == requestedRange,
                  expectedTotalLength == nil || parsed.totalLength == expectedTotalLength
            else {
                throw HLSRemoteDeterministicIdentityError(
                    underlying: HLSBridgeRemoteFailure.invalidRangeResponse(
                        statusCode: 206, url: http.url, range: requestedRange))
            }
            if let rawCL, !rawCL.isEmpty, parseStrictUInt64(rawCL) != parsed.range.length {
                throw HLSRemoteDeterministicIdentityError(
                    underlying: HLSBridgeRemoteFailure.invalidRangeResponse(
                        statusCode: 206, url: http.url, range: requestedRange))
            }
            return ValidatedHeaders(
                statusCode: 206, strongETag: strongETag, totalLength: parsed.totalLength,
                contentType: http.value(forHTTPHeaderField: "Content-Type"))
        }
        if http.statusCode == 200 && !requireStrict206 && requestedRange.start == 0 {
            if let rawCL, !rawCL.isEmpty {
                guard let len = parseStrictUInt64(rawCL), len == requestedRange.length,
                      expectedTotalLength == nil || len == expectedTotalLength
                else {
                    throw HLSRemoteDeterministicIdentityError(
                        underlying: HLSBridgeRemoteFailure.invalidRangeResponse(
                            statusCode: 200, url: http.url, range: requestedRange))
                }
                return ValidatedHeaders(
                    statusCode: 200, strongETag: strongETag, totalLength: len,
                    contentType: http.value(forHTTPHeaderField: "Content-Type"))
            }
            return ValidatedHeaders(
                statusCode: 200, strongETag: strongETag, totalLength: expectedTotalLength,
                contentType: http.value(forHTTPHeaderField: "Content-Type"))
        }
        throw HLSRemoteDeterministicIdentityError(
            underlying: HLSBridgeRemoteFailure.invalidRangeResponse(
                statusCode: http.statusCode, url: http.url, range: requestedRange))
    }
    /// Permits a single same-origin reconnect only after positively identified clean transport loss
    /// or premature EOF following validated byte delivery on the same network epoch.
    /// Never for generic `.network`, timeouts, identity/TLS/401/403/429/5xx/cancel.
    static func shouldRetrySameOriginOnce(error: Error, didDeliverVerifiedBytes: Bool, sameEpoch: Bool = true) -> Bool {
        guard didDeliverVerifiedBytes, sameEpoch else { return false }
        if error is HLSRemoteDeterministicIdentityError || error is CancellationError { return false }
        if let cleanReset = error as? HLSRemoteCleanTransportResetError {
            return isCleanTransportReset(cleanReset.underlying)
        }
        if let failure = error as? HLSBridgeRemoteFailure {
            if failure.category == .network,
               let desc = failure.underlyingDescription?.lowercased(),
               desc.contains("truncated")
            { return true }
            return false
        }
        return isCleanTransportReset(error)
    }
    static func isCleanTransportReset(_ error: Error) -> Bool {
        if let urlError = error as? URLError {
            return urlError.code == .networkConnectionLost
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            return ns.code == URLError.Code.networkConnectionLost.rawValue
        }
        if ns.domain == NSPOSIXErrorDomain {
            return ns.code == Int(ECONNRESET) || ns.code == Int(EPIPE)
        }
        return false
    }
}

enum HLSRemoteRangeResponseValidator {
    nonisolated static func validate(_ response: URLResponse, requestedRange: HTTPByteRange, url: URL? = nil,
        excludeBiliMCDN:Bool=SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN()) throws {
        guard let httpResponse = response as? HTTPURLResponse else { return }
        if [301,302,303,307,308].contains(httpResponse.statusCode),
           let location=httpResponse.value(forHTTPHeaderField:"Location"),
           let target=URL(string:location.trimmingCharacters(in:.whitespacesAndNewlines),relativeTo:httpResponse.url ?? url)?.absoluteURL,
           !SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL(target,excludeBiliMCDN:excludeBiliMCDN) {
            throw HLSBridgeRemoteFailure.excludedMCDN(statusCode:httpResponse.statusCode)
        }
        guard (200...299).contains(httpResponse.statusCode) else {
            // Attribute HTTP status to the responder, not the pre-redirect request URL.
            throw HLSBridgeRemoteFailure.httpStatus(httpResponse.statusCode, url: httpResponse.url, range: requestedRange)
        }
        if httpResponse.statusCode == 200 {
            let matchesFullObject = requestedRange.start == 0
                && httpResponse.expectedContentLength > 0
                && httpResponse.expectedContentLength == requestedRange.length
            if !matchesFullObject {
                throw HLSBridgeRemoteFailure.invalidRangeResponse(
                    statusCode: httpResponse.statusCode, url: httpResponse.url, range: requestedRange)
            }
        } else if httpResponse.statusCode == 206 && contentRange(from: httpResponse) != requestedRange {
            throw HLSBridgeRemoteFailure.invalidRangeResponse(
                statusCode: httpResponse.statusCode, url: httpResponse.url, range: requestedRange)
        }
    }
    private nonisolated static func contentRange(from response: HTTPURLResponse) -> HTTPByteRange? {
        guard let value = response.value(forHTTPHeaderField: "Content-Range")?
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), value.hasPrefix("bytes ")
        else { return nil }
        return HTTPByteRange(rawValue: value.dropFirst("bytes ".count).split(separator: "/", maxSplits: 1).first.map(String.init))
    }
}

nonisolated protocol HLSRemoteRangeTransportStream: Sendable {
    func response() async throws -> URLResponse
    var chunks: AsyncThrowingStream<Data, Error> { get }
    /// Nil means the actual transport does not have a live redirect receipt.
    var observedNoRedirects: Bool? { get }
    var didExceedParkedLimit: Bool { get }
    func cancel()
    func releaseParkedLimit()->Bool
}
nonisolated extension HLSRemoteRangeTransportStream {
    var observedNoRedirects: Bool? { nil }
    var didExceedParkedLimit: Bool { false }
    func releaseParkedLimit()->Bool {false}
}

nonisolated protocol HLSRemoteRangeTransport: Sendable {
    func start(request: URLRequest) -> any HLSRemoteRangeTransportStream
    func startParked(request:URLRequest,maximumBytes:Int)->(any HLSRemoteRangeTransportStream)?
}
nonisolated extension HLSRemoteRangeTransport {
    func startParked(request:URLRequest,maximumBytes:Int)->(any HLSRemoteRangeTransportStream)? {nil}
}

nonisolated protocol HLSRangeOutputSink: Sendable {
    func write(_ data: Data) async throws
    func close()
}

nonisolated private struct HLSRangeLocalConnectionError: Error {
    let underlying: Error
}

nonisolated private struct HLSRangeLocalCacheError: Error {
    let underlying:Error
}

/// Existing cache collector contract; optional injection is only a deterministic
/// failure seam. Native MPV continues to pass cacheLimit=0.
nonisolated protocol HLSRangeCacheCollecting:Sendable {
    func append(_ chunk:Data)throws
    func finish()throws->VideoRangeStreamCachePayload?
    func cancel()
}

nonisolated struct NWConnectionRangeSink: HLSRangeOutputSink {
    let connection: NWConnection
    func write(_ data: Data) async throws {
        guard !data.isEmpty else { return }
        try ReferenceStandbyNetworkAuthorization.check()
        let authorization=ReferenceStandbyNetworkAuthorization.current
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard authorization?() != false else { continuation.resume(throwing:CancellationError()); return }
                connection.send(content: data, completion: .contentProcessed { error in
                    if authorization?()==false { continuation.resume(throwing:CancellationError()) }
                    else if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                })
            }
        } catch {
            throw HLSRangeLocalConnectionError(underlying: error)
        }
    }
    func close() { connection.cancel() }
}

nonisolated private final class HLSRemoteRangeSessionTransportStream: HLSRemoteRangeTransportStream, @unchecked Sendable {
    let task: URLSessionDataTask
    let handler: HLSRemoteRangeStreamHandler
    private let cancelled = OSAllocatedUnfairLock(initialState: false)
    init(task: URLSessionDataTask, handler: HLSRemoteRangeStreamHandler) {
        self.task = task
        self.handler = handler
    }
    var chunks: AsyncThrowingStream<Data, Error> { handler.chunks }
    func response() async throws -> URLResponse {
        try await withTaskCancellationHandler {
            try await handler.response()
        } onCancel: {
            cancel()
        }
    }
    var didExceedParkedLimit: Bool { handler.didExceedParkedLimit }
    func releaseParkedLimit()->Bool {handler.releaseParkedLimit()}
    func cancel() {
        let shouldCancel = cancelled.withLock { state -> Bool in
            guard !state else { return false }
            state = true
            return true
        }
        guard shouldCancel else { return }
        handler.cancelStream()
        task.cancel()
        HLSRemoteRangeStreamingSession.shared.finish(task: task)
    }
    deinit { cancel() }
}

nonisolated struct HLSRemoteRangeSystemTransport: HLSRemoteRangeTransport {
    static let shared = HLSRemoteRangeSystemTransport()
    func startParked(request:URLRequest,maximumBytes:Int)->(any HLSRemoteRangeTransportStream)? {
        let started=HLSRemoteRangeStreamingSession.shared.start(request:request,maximumParkedBytes:maximumBytes)
        return HLSRemoteRangeSessionTransportStream(task:started.task,handler:started.handler)
    }
    func start(request: URLRequest) -> any HLSRemoteRangeTransportStream {
        let started = HLSRemoteRangeStreamingSession.shared.start(request: request)
        return HLSRemoteRangeSessionTransportStream(task: started.task, handler: started.handler)
    }
}

/// Offline feasibility seam only. There is no production caller, fetch, cache or feature flag.
/// A prefix is an immutable, strictly verified contiguous [0, count) object slice.
nonisolated struct HLSVerifiedStartupPrefix: Sendable {
    static let maximumBytes = 64 * 1024

    struct Owner: Equatable, Sendable {
        let scope: MPVStableVideoRangeRelayScope
        let networkGeneration: UInt64
        let seekGeneration: UInt64
        /// Captured from the exact PlayURL scope's conservative reusable expiration.
        let reusableUntil: Date

        func permits(_ url: URL, now: Date = Date()) -> Bool {
            guard !scope.sessionID.isEmpty, !scope.representationID.isEmpty,
                  let account = scope.accountScope, !account.isEmpty,
                  scope.approvedURLs.contains(where: { $0.absoluteString == url.absoluteString }),
                  DASHAudioRecovery.accepts(url),
                  SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL(url),
                  PlayURLMediaExpiration.isReusable(expirationDate: reusableUntil, now: now)
            else { return false }
            if let expiry = PlayURLMediaExpiration.expirationTimestamp(in: url.absoluteString) {
                return expiry.isFinite &&
                    expiry - now.timeIntervalSince1970 > PlayURLMediaExpiration.safetyMargin
            }
            return true
        }
    }

    enum VerificationFailure: Error { case bodyLengthMismatch, responderMismatch }
    let owner: Owner
    let source: URL
    let totalLength: Int64
    let strongETag: String
    private let bytes: Data
    var byteCount:Int { bytes.count }

    /// Captured BEFORE the actual Mac precheck launches, never recovered from
    /// whichever account/manifest happens to be current when the probe finishes.
    nonisolated struct MacWinnerOrigin:Equatable,Sendable,CustomStringConvertible,CustomDebugStringConvertible {
        let mediaID:UUID
        let attempt:UUID
        let tapID:UUID
        let accountMID:Int?
        let credentialVersion:Int
        let network:PlaybackCDNRouteHealthScope
        let networkSelection:SharedDeclaredPlaybackNetworkSelection
        let streamSource:PlaybackStreamSourcePreference
        let bvid:String
        let cid:Int
        let seekEpoch:UInt64
        let reusableUntil:Date
        let video:DASHStream
        let audio:DASHStream
        var accountScope:String {(accountMID.map(String.init) ?? "guest")+"|"+String(credentialVersion)}
        var description:String {"MacAudioWinnerOrigin(redacted)"}
        var debugDescription:String {description}

        func bindingOwner(videoScope:MPVStableVideoRangeRelayScope,winner:URL)->MPVAudioRelayBindingExperiment.Owner? {
            let rep="id=\(video.id.map(String.init) ?? "-");codecs=\(video.codecs ?? "-");bw=\(video.bandwidth.map(String.init) ?? "-")"
            guard seekEpoch==0,cid>0,!bvid.isEmpty,networkSelection.isAutomatic,
                  videoScope.sessionID==attempt.uuidString,videoScope.accountScope==accountScope,
                  videoScope.isAutomaticSelection,videoScope.representationID==rep,
                  ([audio.baseURL]+(audio.backupURL ?? [])).contains(winner.absoluteString),
                  networkSelection.permitsDeclaredMediaURL(winner) else{return nil}
            let audioScope=MPVStableVideoRangeRelayScope(sessionID:videoScope.sessionID,accountScope:accountScope,
                representationID:MPVStableVideoRangeRelay.experimentalAudioRepresentationID(audio),
                approvedURLs:[winner],isAutomaticSelection:true)
            return .init(attempt:.desktop(attempt),seekEpoch:seekEpoch,mediaBVID:bvid,cid:cid,
                sourceScope:.init(accountScope:accountScope,networkGeneration:network.networkGeneration),
                relayScope:audioScope,selectedAudio:audio,reusableUntil:reusableUntil)
        }
    }

    /// One immutable owner and one consumable bounded payload. A retained
    /// completed precheck Task cannot retain bytes indefinitely, even if no
    /// native caller reaches the ready-only gate. Expiry does not revoke an
    /// already transferred accepted body; owner invalidation is explicit.
    nonisolated final class MacWinnerLease:@unchecked Sendable {
        struct Bound:Sendable {
            let owner:MPVAudioRelayBindingExperiment.Owner
            let prefix:HLSVerifiedStartupPrefix
        }
        let origin:MacWinnerOrigin
        private struct Storage {
            var payload:SharedBoundedPrefixProbe.VerifiedPayload?
            var invalidated=false
        }
        private let lock:OSAllocatedUnfairLock<Storage>
        /// Same owner/liveness token for a real open-range lease; no bounded
        /// payload or synthetic prefix is constructed in this mode.
        init(origin:MacWinnerOrigin){
            self.origin=origin
            lock=OSAllocatedUnfairLock(initialState:Storage(payload:nil))
        }
        init(origin:MacWinnerOrigin,payload:SharedBoundedPrefixProbe.VerifiedPayload) {
            self.origin=origin
            lock=OSAllocatedUnfairLock(initialState:Storage(payload:payload))
            let expires=payload.verifiedAt.advanced(by:.seconds(1))
            Task.detached { [weak self] in
                try? await Task.sleep(until:expires,clock:.continuous)
                self?.expireUnused()
            }
        }
        var isLive:Bool {lock.withLock{!$0.invalidated}}
        func expireUnused(now:ContinuousClock.Instant=ContinuousClock.now) {
            lock.withLock{state in
                if let payload=state.payload,now>=payload.verifiedAt.advanced(by:.seconds(1)){state.payload=nil}
            }
        }
        func discard() {lock.withLock{$0.invalidated=true;$0.payload=nil}}

        /// Compare actual current identity to captured origin before consuming.
        /// The typed receipt must be the exact same admitted strict winner, no
        /// native command yet. No raw payload escapes this one-shot conversion.
        func bind(current:MacWinnerOrigin,videoScope:MPVStableVideoRangeRelayScope,
            winner:URL,receipt:SharedAudioAttemptReceipt,currentNetworkGeneration:UInt64,
            now:Date=Date())->Bound? {
            guard current==origin,currentNetworkGeneration==origin.network.networkGeneration,
                  receipt.isValid,receipt.decodedURL==nil,receipt.nativeSubmittedURLs.isEmpty,
                  receipt.matchesDeclaredStream(origin.audio),
                  receipt.admittedURLs.contains(where:{$0.absoluteString==winner.absoluteString}),
                  !receipt.exactFailedURLs.contains(winner),
                  let owner=origin.bindingOwner(videoScope:videoScope,winner:winner) else{return nil}
            let prefixOwner=Owner(scope:owner.relayScope,networkGeneration:origin.network.networkGeneration,
                seekGeneration:origin.seekEpoch,reusableUntil:origin.reusableUntil)
            return lock.withLock {state in
                guard !state.invalidated,let payload=state.payload,payload.isFresh,
                      payload.source.absoluteString==winner.absoluteString,prefixOwner.permits(winner,now:now)
                else{return nil}
                state.payload=nil
                let prefix=HLSVerifiedStartupPrefix(owner:prefixOwner,source:winner,totalLength:payload.totalLength,
                    strongETag:payload.strongETag,bytes:payload.bytes)
                guard MPVStableVideoRangeRelay.permitsExperimentalAudioPrefix(prefix,owner:owner,videoScope:videoScope,now:now)
                else{return nil}
                return Bound(owner:owner,prefix:prefix)
            }
        }
    }

    /// Consumes an already-started, owner-scoped Range stream; never starts a request.
    /// Existing transport still owns redirect/TLS/MCDN fencing. Exact responder equality
    /// here intentionally excludes even otherwise permitted redirects for this experiment.
    static func verify(
        stream: any HLSRemoteRangeTransportStream, request: URLRequest, owner: Owner,
        totalLength: Int64, strongETag: String, deadlineAt: CFTimeInterval,
        isCurrentOwner: @escaping @Sendable () -> Bool,
        currentNetworkGeneration: @escaping @Sendable () -> UInt64
    ) async throws -> Self? {
        try await verifyBounded(stream:stream,request:request,owner:owner,
            expectedTotal:totalLength,expectedETag:strongETag,limit:maximumBytes,
            deadlineAt:deadlineAt,isCurrentOwner:isCurrentOwner,currentNetworkGeneration:currentNetworkGeneration)
    }

    /// Offline audio experiment: an existing strict bounded initializer request
    /// has no prior ETag. Learn it from the actual strict 206 + complete clean EOF,
    /// never pretend the first request had If-Range or was an open-ended full body.
    static func verifyInitialAudioProbe(
        stream:any HLSRemoteRangeTransportStream,request:URLRequest,owner:Owner,
        deadlineAt:CFTimeInterval,isCurrentOwner:@escaping @Sendable ()->Bool,
        currentNetworkGeneration:@escaping @Sendable ()->UInt64
    ) async throws -> Self? {
        try await verifyBounded(stream:stream,request:request,owner:owner,
            expectedTotal:nil,expectedETag:nil,limit:MPVAudioStartupPrecheck.maxInitializationProbeBytes,
            deadlineAt:deadlineAt,isCurrentOwner:isCurrentOwner,currentNetworkGeneration:currentNetworkGeneration)
    }

    private static func verifyBounded(
        stream:any HLSRemoteRangeTransportStream,request:URLRequest,owner:Owner,
        expectedTotal:Int64?,expectedETag:String?,limit:Int,deadlineAt:CFTimeInterval,
        isCurrentOwner:@escaping @Sendable ()->Bool,currentNetworkGeneration:@escaping @Sendable ()->UInt64
    ) async throws -> Self? {
        try await withTaskCancellationHandler {
            var reachedCleanExactEOF = false
            defer { if !reachedCleanExactEOF { stream.cancel() } }
            try Task.checkCancellation()
            guard isCurrentOwner(), currentNetworkGeneration() == owner.networkGeneration,
                  let url = request.url, owner.permits(url),
                  request.httpMethod == "GET", !request.httpShouldHandleCookies,
                  request.httpBody == nil, request.httpBodyStream == nil,
                  request.value(forHTTPHeaderField: "Cookie") == nil,
                  request.value(forHTTPHeaderField: "Authorization") == nil,
                  request.value(forHTTPHeaderField: "Proxy-Authorization") == nil,
                  request.value(forHTTPHeaderField: "Accept-Encoding") == "identity",
                  expectedETag.map({HLSRemoteObjectIdentityValidator.strongQuotedETag($0)==$0}) ?? (expectedTotal==nil),
                  request.value(forHTTPHeaderField: "If-Range") == expectedETag,
                  let range = HTTPByteRange(httpHeaderValue: request.value(forHTTPHeaderField: "Range")),
                  range.start == 0, range.endInclusive >= 0,
                  range.endInclusive < Int64(limit),
                  expectedTotal.map({range.endInclusive < $0}) ?? (range.endInclusive > 0),
                  request.value(forHTTPHeaderField: "Range") == "bytes=0-\(range.endInclusive)"
            else { return nil }
            let now = CACurrentMediaTime()
            guard deadlineAt.isFinite, deadlineAt > now else { return nil }
            // This is the experiment's bounded proof waiter, not a player/startup timeout.
            let deadline = min(deadlineAt, now + 1)
            let payload = try await PendingTaskDeadline.value(within: UInt64((deadline - now) * 1_000_000_000)) {
                let response = try await stream.response()
                try Task.checkCancellation()
                guard isCurrentOwner(), currentNetworkGeneration() == owner.networkGeneration else {
                    throw CancellationError()
                }
                let validated = try HLSRemoteObjectIdentityValidator.validateStrict(
                    response, requestedRange: range, expectedTotalLength: expectedTotal,
                    expectedStrongETag: expectedETag, requireStrongETag: true)
                guard let total=validated.totalLength,let strong=validated.strongETag else {
                    throw VerificationFailure.bodyLengthMismatch
                }
                guard response.url?.absoluteString == url.absoluteString else {
                    throw VerificationFailure.responderMismatch
                }
                var complete = Data()
                complete.reserveCapacity(Int(range.length))
                for try await chunk in stream.chunks {
                    try Task.checkCancellation()
                    guard isCurrentOwner(), currentNetworkGeneration() == owner.networkGeneration else {
                        throw CancellationError()
                    }
                    guard chunk.count <= Int(range.length) - complete.count else {
                        throw VerificationFailure.bodyLengthMismatch
                    }
                    complete.append(chunk)
                }
                try Task.checkCancellation()
                guard complete.count == Int(range.length) else {
                    throw VerificationFailure.bodyLengthMismatch
                }
                return (complete,total,strong)
            }
            // A full naturally finished iterator has no transport left to cancel.
            reachedCleanExactEOF = payload != nil
            try Task.checkCancellation()
            guard let payload, CACurrentMediaTime() <= deadline,
                  isCurrentOwner(), currentNetworkGeneration() == owner.networkGeneration,
                  owner.permits(url) else { return nil }
            return Self(owner: owner, source: url, totalLength: payload.1, strongETag: payload.2, bytes: payload.0)
        } onCancel: {
            stream.cancel()
        }
    }

    struct Admission: Sendable {
        let prefix: HLSVerifiedStartupPrefix
        let currentOwner: Owner
        /// The actual relay/native owner must cancel its own active stream on invalidation.
        /// This guard is rechecked before handing off bytes and throughout the continuation.
        let isCurrentOwner: @Sendable () -> Bool

        // Only unused bytes are epoch-bound. Once written to the exact downstream
        // connection, existing strict If-Range recovery must survive network handoffs.
        func canAdmit(policy: HLSRemoteIdentityPolicy) -> Bool {
            isCurrentOwner() && policy.currentNetworkGeneration?() == currentOwner.networkGeneration
        }

        func overlap(
            range: HTTPByteRange, primary: URL, urls: [URL],
            policy: HLSRemoteIdentityPolicy
        ) -> Data? {
            guard prefix.owner == currentOwner, canAdmit(policy: policy),
                  prefix.source.absoluteString == primary.absoluteString,
                  urls.allSatisfy({ currentOwner.permits($0) }),
                  policy.requireStrict206, policy.requireStrongETagForResume,
                  !policy.recordGlobalPaceMetrics, policy.flushEachValidatedChunk,
                  policy.expectedStrongETag == prefix.strongETag,
                  policy.expectedTotalLength == prefix.totalLength,
                  policy.isCandidateRejectedInEpoch?(primary, currentOwner.networkGeneration) != true,
                  range.start >= 0, range.endInclusive >= range.start,
                  range.endInclusive < prefix.totalLength,
                  range.start < Int64(prefix.bytes.count)
            else { return nil }
            let end = min(range.endInclusive + 1, Int64(prefix.bytes.count))
            return Data(prefix.bytes[Int(range.start)..<Int(end)])
        }
    }
}

/// Offline confirmed-demand audio tail handoff. No listener, real producer, or
/// production caller. The existing shared streamer owns any claimed stream.
nonisolated final class HLSAudioTailHandoffExperiment:HLSRemoteRangeTransport,@unchecked Sendable {
    static let maximumParkedBytes=512*1024
    private struct CachedHeaderStream:HLSRemoteRangeTransportStream {
        let upstream:any HLSRemoteRangeTransportStream
        let header:HTTPURLResponse
        func response() async throws -> URLResponse {try Task.checkCancellation();return header}
        var chunks:AsyncThrowingStream<Data,Error>{upstream.chunks}
        func cancel(){upstream.cancel()}
    }
    /// The shared transport can follow a policy-allowed redirect. Experimental
    /// audio pins one exact origin, so every cold leg must validate the responder
    /// before the streamer can write any of that leg's bytes.
    struct ExactResponderStream:HLSRemoteRangeTransportStream {
        let upstream:any HLSRemoteRangeTransportStream
        let expectedURL:URL
        // Only the new actual-open audio route supplies the request owner.
        // Preserve legacy C3 cold semantics when absent.
        var ownsRequest:(@Sendable ()->Bool)?=nil
        /// When enabled, permits responses delivered after a policy-allowed signed redirect
        /// (e.g., official Bilibili UPOS -> approved edge partner), while still rejecting
        /// any unapproved/foreign responder URL.
        var allowPermittedRedirects:Bool=false
        private func checkOwner() throws {
            if let ownsRequest,Task.isCancelled || !ownsRequest(){upstream.cancel();throw CancellationError()}
        }
        func response() async throws -> URLResponse {
            try checkOwner()
            let response=try await upstream.response()
            try checkOwner()
            let responderURL=response.url
            let exactMatch=responderURL?.absoluteString==expectedURL.absoluteString
            let permittedRedirect=allowPermittedRedirects && upstream.observedNoRedirects==false &&
                SharedMediaProbeRedirectFence.permitsRedirect(original:expectedURL,target:responderURL)
            guard exactMatch || permittedRedirect else {
                upstream.cancel()
                throw HLSExperimentalPrefixResponderRefusal()
            }
            return response
        }
        private final class CurrentIterator:@unchecked Sendable {
            var iterator:AsyncThrowingStream<Data,Error>.Iterator
            init(_ stream:AsyncThrowingStream<Data,Error>){iterator=stream.makeAsyncIterator()}
            func next() async throws -> Data?{try await iterator.next()}
        }
        var chunks:AsyncThrowingStream<Data,Error>{
            guard ownsRequest != nil else{return upstream.chunks}
            let iterator=CurrentIterator(upstream.chunks)
            return AsyncThrowingStream(unfolding:{
                try checkOwner()
                let next:Data?
                do{next=try await iterator.next()}
                catch{try checkOwner();throw error}
                try checkOwner()
                return next
            })
        }
        func cancel(){upstream.cancel()}
    }
    private struct CancelledStream:HLSRemoteRangeTransportStream {
        func response() async throws -> URLResponse {throw CancellationError()}
        var chunks:AsyncThrowingStream<Data,Error>{AsyncThrowingStream{$0.finish(throwing:CancellationError())}}
        func cancel(){}
    }
    private let reservedRequest:URLRequest
    private let prefix:HLSVerifiedStartupPrefix
    private let base:any HLSRemoteRangeTransport
    private let isCurrentOwner:@Sendable ()->Bool
    private let currentNetworkGeneration:@Sendable ()->UInt64
    private let pending:OSAllocatedUnfairLock<CachedHeaderStream?>
    private let unusedDeadline:CFTimeInterval

    private init(request:URLRequest,prefix:HLSVerifiedStartupPrefix,base:any HLSRemoteRangeTransport,
        stream:CachedHeaderStream,isCurrentOwner:@escaping @Sendable ()->Bool,
        currentNetworkGeneration:@escaping @Sendable ()->UInt64) {
        reservedRequest=request;self.prefix=prefix;self.base=base
        self.isCurrentOwner=isCurrentOwner;self.currentNetworkGeneration=currentNetworkGeneration
        pending=OSAllocatedUnfairLock(initialState:Optional(stream))
        // An unclaimed confirmed-demand lease may not occupy a live transport
        // indefinitely. The real owner must also call cancelUnused on invalidation.
        unusedDeadline=CACurrentMediaTime()+1
    }

    /// Background-only operation. A real caller must inspect a completed result
    /// at native demand, not await this function then. New tail starts only on
    /// the exact approved original winner. Header proof is not body/EOF proof.
    static func prepare(prefix:HLSVerifiedStartupPrefix,headers:[String:String],
        base:any HLSRemoteRangeTransport,deadlineAt:CFTimeInterval,
        requestTimeoutInterval:TimeInterval?=nil,isCurrentOwner:@escaping @Sendable ()->Bool,
        currentNetworkGeneration:@escaping @Sendable ()->UInt64,
        admissionDate:@Sendable ()->Date={Date()},
        isCurrentAdmission:(@Sendable ()->Bool)?=nil) async throws -> Self? {
        try Task.checkCancellation()
        let now=CACurrentMediaTime()
        guard isCurrentOwner(),isCurrentAdmission?() ?? true,currentNetworkGeneration()==prefix.owner.networkGeneration,
              prefix.owner.permits(prefix.source,now:admissionDate()),prefix.byteCount>1,
              prefix.byteCount<=MPVAudioStartupPrecheck.maxInitializationProbeBytes,
              Int64(prefix.byteCount)<prefix.totalLength,deadlineAt.isFinite,deadlineAt>now,
              !headers.keys.contains(where:{["cookie","authorization","proxy-authorization"].contains($0.lowercased())}) else{return nil}
        let range=HTTPByteRange(start:Int64(prefix.byteCount),endInclusive:prefix.totalLength-1)
        let request=HLSRemoteRangeStreamer.makeRangeRequest(url:prefix.source,range:range,headers:headers,
            ifRangeStrongETag:prefix.strongETag,forceIdentityEncoding:true,requestTimeoutInterval:requestTimeoutInterval)
        let deadline=min(deadlineAt,now+1)
        try Task.checkCancellation()
        guard isCurrentOwner(),isCurrentAdmission?() ?? true,currentNetworkGeneration()==prefix.owner.networkGeneration,
              prefix.owner.permits(prefix.source,now:admissionDate()) else{return nil}
        // The shared transport enforces this cap from before task resume.
        // No unbounded ordinary socket is opened just to speculate.
        guard let stream=base.startParked(request:request,maximumBytes:maximumParkedBytes) else{return nil}
        // One terminal decision: preparation either cancels or transfers ownership.
        let terminal=OSAllocatedUnfairLock(initialState:false)
        let abandon:@Sendable ()->Void={
            if terminal.withLock({value in guard !value else{return false};value=true;return true}){stream.cancel()}
        }
        return try await withTaskCancellationHandler {
            defer{abandon()}
            let response=try await PendingTaskDeadline.value(within:UInt64((deadline-now)*1_000_000_000)){
                let response=try await stream.response()
                _ = try HLSRemoteObjectIdentityValidator.validateStrict(response,requestedRange:range,
                    expectedTotalLength:prefix.totalLength,expectedStrongETag:prefix.strongETag,requireStrongETag:true)
                guard let http=response as? HTTPURLResponse,http.url?.absoluteString==prefix.source.absoluteString else {
                    throw HLSVerifiedStartupPrefix.VerificationFailure.responderMismatch
                }
                return http
            }
            try Task.checkCancellation()
            guard let response,CACurrentMediaTime()<=deadline,isCurrentOwner(),isCurrentAdmission?() ?? true,
                  currentNetworkGeneration()==prefix.owner.networkGeneration,
              prefix.owner.permits(prefix.source,now:admissionDate()) else{return nil}
            guard terminal.withLock({value in guard !value else{return false};value=true;return true}) else {return nil}
            let handoff=Self(request:request,prefix:prefix,base:base,stream:.init(upstream:stream,header:response),
                isCurrentOwner:isCurrentOwner,currentNetworkGeneration:currentNetworkGeneration)
            Task.detached { [weak handoff] in
                try? await Task.sleep(for:.seconds(1))
                handoff?.expireUnused()
            }
            return handoff
        } onCancel:{abandon()}
    }

    private static func matchesProfile(_ lhs:URLRequest,_ rhs:URLRequest)->Bool {
        func normalizedHeaders(_ request:URLRequest)->[String:String] {
            (request.allHTTPHeaderFields ?? [:]).reduce(into:[String:String]()){
                if $1.key.lowercased() != "range" {$0[$1.key.lowercased()]=$1.value}
            }
        }
        return lhs.url?.absoluteString==rhs.url?.absoluteString && lhs.httpMethod==rhs.httpMethod &&
            lhs.httpShouldHandleCookies==rhs.httpShouldHandleCookies && lhs.cachePolicy==rhs.cachePolicy &&
            lhs.timeoutInterval==rhs.timeoutInterval && lhs.networkServiceType==rhs.networkServiceType &&
            lhs.allowsCellularAccess==rhs.allowsCellularAccess &&
            lhs.allowsExpensiveNetworkAccess==rhs.allowsExpensiveNetworkAccess &&
            lhs.allowsConstrainedNetworkAccess==rhs.allowsConstrainedNetworkAccess &&
            lhs.assumesHTTP3Capable==rhs.assumesHTTP3Capable &&
            lhs.httpBody==nil && lhs.httpBodyStream==nil && rhs.httpBody==nil && rhs.httpBodyStream==nil &&
            normalizedHeaders(lhs)==normalizedHeaders(rhs)
    }

    private func permitsNewRequest(_ request:URLRequest,now:Date)->Bool {
        !Task.isCancelled && isCurrentOwner() && prefix.owner.permits(prefix.source,now:now) &&
            Self.matchesProfile(request,reservedRequest)
    }

    func start(request:URLRequest)->any HLSRemoteRangeTransportStream {
        start(request:request,now:Date())
    }

    // Deterministic admission clock for offline expiry tests.
    func start(request:URLRequest,now:Date)->any HLSRemoteRangeTransportStream {
        // This context is for one exact winning representation + origin only.
        guard permitsNewRequest(request,now:now),request.url?.absoluteString==prefix.source.absoluteString,
              request.httpMethod=="GET",!request.httpShouldHandleCookies,
              request.value(forHTTPHeaderField:"Accept-Encoding")=="identity",
              request.value(forHTTPHeaderField:"If-Range")==prefix.strongETag,
              let range=HTTPByteRange(httpHeaderValue:request.value(forHTTPHeaderField:"Range")),
              range.start>=0,range.endInclusive>=range.start,range.endInclusive<prefix.totalLength,
              request.value(forHTTPHeaderField:"Range")=="bytes=\(range.start)-\(range.endInclusive)",
              request.value(forHTTPHeaderField:"Cookie")==nil,
              request.value(forHTTPHeaderField:"Authorization")==nil,
              request.value(forHTTPHeaderField:"Proxy-Authorization")==nil else {
            cancelUnused();return CancelledStream()
        }
        expireUnused()
        let existing=pending.withLock{state in let old=state;state=nil;return old}
        if let existing {
            if currentNetworkGeneration()==prefix.owner.networkGeneration,
               request.value(forHTTPHeaderField:"Range")==reservedRequest.value(forHTTPHeaderField:"Range"),
               permitsNewRequest(request,now:now),CACurrentMediaTime()<unusedDeadline,
               existing.upstream.releaseParkedLimit() {
                return existing // exact single claim; normal demand watermarks restored
            }
            existing.cancel()
        }
        guard permitsNewRequest(request,now:now) else{return CancelledStream()}
        // Nonmatching ranges and retries retain strict same-origin identity.
        // A previously admitted downstream stream may continue across an epoch
        // change; new downstream HEAD/GET and token admission are separately fenced.
        return ExactResponderStream(upstream:base.start(request:request),expectedURL:prefix.source)
    }
    var hasUnclaimedPreparedStream:Bool {
        expireUnused()
        return pending.withLock{$0 != nil}
    }

    func expireUnused(now:CFTimeInterval=CACurrentMediaTime()) {
        if now>=unusedDeadline || !isCurrentOwner() || currentNetworkGeneration() != prefix.owner.networkGeneration ||
           !prefix.owner.permits(prefix.source) {cancelUnused()}
    }
    func cancelUnused(){pending.withLock{state in let old=state;state=nil;return old}?.cancel()}
    deinit{cancelUnused()}
}

/// A different actual responder on an experiment's pinned-origin request.
/// This is an experiment-only refusal, not failed object identity, CDN health, or a stall.
private nonisolated struct HLSExperimentalPrefixResponderRefusal: Error, Sendable {}

enum HLSRemoteRangeStreamer {
    struct StreamResult: Sendable {
        let cachePayload: VideoRangeStreamCachePayload?
        let keptConnectionAlive: Bool
        let bytesReceived: Int
        var responderURL: URL? = nil
        let finalSourceURL: URL
        let resumedCount: Int
        let stalledURLs: [URL]
        let finalLegBytes: Int64
        /// Offline-only prefix bytes; never an upstream transfer or route-health sample.
        var verifiedPrefixBytes: Int = 0
    }
    struct HedgedStreamResult: Sendable {
        let sourceURL: URL
        let responderURL: URL?
        let sourceIndex: Int
        let cachePayload: VideoRangeStreamCachePayload?
        let keptConnectionAlive: Bool
        let bytesReceived: Int
        let firstChunkElapsedMilliseconds: Double
        let resumedCount: Int
        let stalledURLs: [URL]
        let finalLegBytes: Int64
    }
    struct HedgedCandidateOutcome: Sendable {
        let requestedURL: URL
        let responderHost: String?
        let completed: Bool
        let succeeded: Bool
        let bytesReceived: Int
        let elapsedMilliseconds: Double
        let cancelled: Bool
        let cancelledByHedge: Bool
        let started: Bool
        let failureHost: String?
        let hedgeDelayMilliseconds: Double
    }
    private struct ResponderFailure: Error {
        let underlying: Error
        let responderHost: String?
    }
    private final class LockedBool: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.withLock { value = true } }
        var isSet: Bool { lock.withLock { value } }
    }
    private enum WatchdogTrigger: Sendable {
        case stall(TimeInterval)
        case slowdown
    }
    private final class LegWatchdogState: @unchecked Sendable {
        struct Snapshot {
            var lastActivityAt: CFTimeInterval
            var lastDownstreamByteAt: CFTimeInterval
            var legBytesReceived: Int64 = 0
            var isWritingLocalSink = false
            var trigger: WatchdogTrigger?
        }
        private let lock: OSAllocatedUnfairLock<Snapshot>
        init(startedAt: CFTimeInterval, lastDownstreamByteAt: CFTimeInterval? = nil) {
            self.lock = OSAllocatedUnfairLock(initialState: Snapshot(
                lastActivityAt: startedAt,
                lastDownstreamByteAt: lastDownstreamByteAt ?? startedAt))
        }
        func recordBytes(_ count: Int, at now: CFTimeInterval) {
            lock.withLock {
                $0.lastActivityAt = now
                $0.legBytesReceived += Int64(count)
            }
        }
        func recordBytesAndBeginLocalSinkWrite(_ count: Int, at now: CFTimeInterval) {
            lock.withLock {
                $0.lastActivityAt = now
                $0.legBytesReceived += Int64(count)
                $0.isWritingLocalSink = true
            }
        }
        func recordDownstreamByte(at now: CFTimeInterval) {
            lock.withLock {
                $0.lastActivityAt = now
                $0.lastDownstreamByteAt = now
            }
        }
        func finishLocalSinkWrite(at now: CFTimeInterval) {
            lock.withLock {
                $0.isWritingLocalSink = false
                $0.lastActivityAt = now
                $0.lastDownstreamByteAt = now
            }
        }
        func setWritingLocalSink(_ writing: Bool, at now: CFTimeInterval) {
            lock.withLock {
                $0.isWritingLocalSink = writing
                $0.lastActivityAt = now
                if !writing { $0.lastDownstreamByteAt = now }
            }
        }
        func snapshot() -> Snapshot { lock.withLock { $0 } }
        func triggerIfUnset(_ reason: WatchdogTrigger) -> Bool {
            lock.withLock { state in
                guard state.trigger == nil else { return false }
                state.trigger = reason
                return true
            }
        }
        func currentTrigger() -> WatchdogTrigger? { lock.withLock { $0.trigger } }
    }

    private nonisolated static func isCancellationError(_ error:Error)->Bool {
        if error is CancellationError || (error as? URLError)?.code == .cancelled {return true}
        if let remote=error as? HLSBridgeRemoteFailure {return remote.category == .cancelled}
        if let local=error as? HLSRangeLocalConnectionError {return isCancellationError(local.underlying)}
        if case .responseAlreadyStarted(let underlying)? = error as? HLSRangeStreamError {return isCancellationError(underlying)}
        return false
    }

    /// Cancellation before response is not a remote failure. Once any part
    /// of a response may have reached the sink, no second header/retry.
    private nonisolated static func enforceCancellationBoundary(didStartResponse:Bool,
        sink:any HLSRangeOutputSink,cache:(any HLSRangeCacheCollecting)?,error:Error?=nil)throws {
        guard Task.isCancelled || error.map(isCancellationError)==true else{return}
        cache?.cancel();sink.close()
        if didStartResponse {throw HLSRangeStreamError.responseAlreadyStarted(CancellationError())}
        throw CancellationError()
    }

    /// Call only AFTER a successful downstream write. A local cache failure
    /// can never rewind the sent offset or leave already delivered bytes queued.
    private nonisolated static func accountDeliveredBody(_ outboundCount:Int,
        pending:inout Data,total:inout Int64,cache:(any HLSRangeCacheCollecting)?,directRaw:Data?=nil)throws {
        total += Int64(outboundCount)
        guard let cache else {
            if directRaw==nil {pending.removeAll(keepingCapacity:true)}
            try Task.checkCancellation()
            return
        }
        let raw=directRaw ?? pending
        if directRaw==nil {pending.removeAll(keepingCapacity:true)}
        try Task.checkCancellation()
        do {try cache.append(raw)}
        catch {cache.cancel();throw HLSRangeLocalCacheError(underlying:error)}
    }

    private nonisolated static func writeToSink(_ data: Data, sink: any HLSRangeOutputSink) async throws {
        do {
            try await sink.write(data)
        } catch let localError as HLSRangeLocalConnectionError {
            throw localError
        } catch {
            throw HLSRangeLocalConnectionError(underlying: error)
        }
    }
    nonisolated static func makeRangeRequest(
        url: URL, range: HTTPByteRange, headers: [String: String],
        ifRangeStrongETag: String? = nil, forceIdentityEncoding: Bool = false,
        requestTimeoutInterval: TimeInterval? = nil
    ) -> URLRequest {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        // Keep CFNetwork request timeout >= 12s so smart stall watchdogs own stall attribution.
        request.timeoutInterval = requestTimeoutInterval ?? (range.length > 1_500_000 ? 15.0 : 12.0)
        headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        if forceIdentityEncoding {
            request.httpShouldHandleCookies = false
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        }
        if let etag = ifRangeStrongETag, HLSRemoteObjectIdentityValidator.strongQuotedETag(etag) != nil {
            request.setValue(etag, forHTTPHeaderField: "If-Range")
        }
        request.setValue("bytes=\(range.start)-\(range.endInclusive)", forHTTPHeaderField: "Range")
        return request
    }
    nonisolated static let minimumStartupChunkSize = 8 * 1024
    nonisolated static let maximumStartupChunkSize = 96 * 1024
    nonisolated static func clampedStartupChunkSize(_ requestedSize: Int) -> Int {
        min(max(requestedSize, minimumStartupChunkSize), maximumStartupChunkSize)
    }
    nonisolated static func coalescedFirstPacket(responseHeader: Data, firstChunk: Data) -> Data {
        guard !responseHeader.isEmpty else { return firstChunk }
        guard !firstChunk.isEmpty else { return responseHeader }
        var combined = Data()
        combined.reserveCapacity(responseHeader.count + firstChunk.count)
        combined.append(responseHeader)
        combined.append(firstChunk)
        return combined
    }
    nonisolated static func stream(
        range: HTTPByteRange, from url: URL, fallbackURLs: [URL] = [], headers: [String: String], responseHeader: Data,
        connection: NWConnection, cacheLimit: Int64, startupChunkSize: Int = 32 * 1024,
        transform: HLSMediaSegmentTransform? = nil, closesConnection: Bool = true,
        transferSnapshot: HLSPlaybackTransferSnapshot = .startupDefault,
        environment: PlaybackEnvironment = .current,
        paceMeter: HLSTransferPaceMeter = .shared,
        onFirstByteReceived: (@Sendable (URL, Int, Double, CFTimeInterval) -> Void)? = nil,
        onFirstChunkSent: (@Sendable (Int) async -> Void)? = nil) async throws -> StreamResult {
        try await streamResilient(
            range: range, from: url, fallbackURLs: fallbackURLs, headers: headers, responseHeader: responseHeader,
            sink: NWConnectionRangeSink(connection: connection), cacheLimit: cacheLimit,
            startupChunkSize: startupChunkSize, transform: transform, closesConnection: closesConnection,
            transferSnapshot: transferSnapshot, environment: environment, paceMeter: paceMeter,
            transport: HLSRemoteRangeSystemTransport.shared, onFirstByteReceived: onFirstByteReceived,
            onFirstChunkSent: onFirstChunkSent)
    }

    /// Optional, bounded Relay diagnostics. No response, URL, payload or headers escape.
    nonisolated struct StartupLegObservation: Sendable {
        enum Phase: String, Sendable { case firstByte, terminal }
        let phase: Phase
        let legIndex: Int
        let range: HTTPByteRange
        let headerValidatedMilliseconds: Int?
        let elapsedMilliseconds: Int
        let receivedBytes: Int64
        let observedEOF: Bool
        let succeeded: Bool

        var cleanExactEOF: Bool { observedEOF && succeeded && receivedBytes == range.length }
        var shortEOF: Bool { observedEOF && receivedBytes < range.length }
    }

    nonisolated static func streamResilient(
        range: HTTPByteRange, from url: URL, fallbackURLs: [URL] = [], headers: [String: String], responseHeader: Data,
        sink: any HLSRangeOutputSink, cacheLimit: Int64, startupChunkSize: Int = 32 * 1024,
        transform: HLSMediaSegmentTransform? = nil, closesConnection: Bool = true,
        transferSnapshot: HLSPlaybackTransferSnapshot = .startupDefault,
        environment: PlaybackEnvironment = .current,
        paceMeter: HLSTransferPaceMeter = .shared,
        transport: any HLSRemoteRangeTransport = HLSRemoteRangeSystemTransport.shared,
        stallCheckIntervalNanoseconds: UInt64 = 200_000_000,
        stallTimeoutOverrideSeconds: TimeInterval? = nil,
        identityPolicy: HLSRemoteIdentityPolicy? = nil,
        onFirstByteReceived: (@Sendable (URL, Int, Double, CFTimeInterval) -> Void)? = nil,
        onFirstChunkSent: (@Sendable (Int) async -> Void)? = nil,
        onStartupLegObservation: (@Sendable (StartupLegObservation) -> Void)? = nil,
        experimentalPrefix: HLSVerifiedStartupPrefix.Admission? = nil,
        cacheCollectorOverride:(any HLSRangeCacheCollecting)?=nil) async throws -> StreamResult {
        let allURLs = ([url] + fallbackURLs).removingDuplicates()
        let cacheCollector:(any HLSRangeCacheCollecting)? = cacheLimit > 0
            ? (cacheCollectorOverride ?? VideoRangeStreamCacheCollector(range:range,cacheLimit:cacheLimit)):nil
        let chunkSize = HLSRemoteRangeStreamer.clampedStartupChunkSize(startupChunkSize)
        let overallStart = CACurrentMediaTime()

        var didStartResponse = false
        var didNotifyFirstChunk = false
        var didApplyTransform = false
        var totalBodyBytesSent: Int64 = 0
        var activeURLIndex = 0
        var resumeCount = 0
        var didDeliverAnyVerifiedBytes = false
        var stalledURLs: [URL] = []
        var lastLegBytes: Int64 = 0
        var lastResponderURL: URL?
        var pinnedStrongETag = identityPolicy?.expectedStrongETag
        var pinnedTotalLength = identityPolicy?.expectedTotalLength
        var lastDownstreamByteAt = overallStart
        var bytesSinceLastFailure: Int64 = 0
        var lastFailureAt: CFTimeInterval?
        var episodeResumeCount = 0
        var sameOriginRetriedURLs: Set<URL> = []
        var pendingResumeCharge = false
        var pendingResumeError: Error?
        var observedLegCount = 0
        let flushImmediately = (identityPolicy?.flushEachValidatedChunk ?? false) && transform == nil
        let maxAllowedResumes = identityPolicy?.maxResumes.map {
            min(max($0, 0), HLSMidStreamResumePolicy.maxMidStreamResumes)
        } ?? HLSMidStreamResumePolicy.maxMidStreamResumes

        var admittedPrefix: HLSVerifiedStartupPrefix.Admission?
        // Exact per-GET, per-epoch exclusions. Never persist speculative refusals
        // into the Relay's shared deterministic failure or route-health store.
        var prefixRejectedEpochs: [String: UInt64] = [:]
        var identityRejectedEpochs: [URL: UInt64] = [:]
        var verifiedPrefixBytes = 0
        if let experimentalPrefix, let identityPolicy,
           cacheLimit == 0, transform == nil,
           !headers.keys.contains(where: { ["cookie", "authorization", "proxy-authorization"].contains($0.lowercased()) }) {
            if !experimentalPrefix.canAdmit(policy: identityPolicy) {
                sink.close()
                throw CancellationError()
            }
            if let prefixBytes = experimentalPrefix.overlap(
                range: range, primary: url, urls: allURLs, policy: identityPolicy),
               !prefixBytes.isEmpty
            {
                try Task.checkCancellation()
                guard experimentalPrefix.canAdmit(policy: identityPolicy) else {
                    sink.close()
                    throw CancellationError()
                }
                // Single response header, exact contiguous overlap from the requested start.
                // Even a partial write means no further header or 502 may be sent.
                do {
                    try await writeToSink(coalescedFirstPacket(responseHeader: responseHeader, firstChunk: prefixBytes), sink: sink)
                } catch {
                    sink.close()
                    throw HLSRangeStreamError.responseAlreadyStarted(
                        (error as? HLSRangeLocalConnectionError)?.underlying ?? error)
                }
                didStartResponse = true
                // Leave the first *network* byte/chunk callbacks unconsumed.
                // A fully contained request has no such callback at all.
                totalBodyBytesSent = Int64(prefixBytes.count)
                verifiedPrefixBytes = prefixBytes.count
                lastDownstreamByteAt = CACurrentMediaTime()
                admittedPrefix = experimentalPrefix
            }
        }

        while true {
            try enforceCancellationBoundary(didStartResponse:didStartResponse,sink:sink,cache:cacheCollector)
            if let admittedPrefix,!admittedPrefix.isCurrentOwner() {
                sink.close()
                throw HLSRangeStreamError.responseAlreadyStarted(CancellationError())
            }
            guard let legRange = totalBodyBytesSent == 0
                ? range
                : HLSMidStreamResumePolicy.remainingRange(originalRange: range, sentBytes: totalBodyBytesSent)
            else { break }

            let legEpoch = identityPolicy?.currentNetworkGeneration?() ?? 0
            if identityPolicy?.isCandidateRejectedInEpoch != nil || admittedPrefix != nil || !identityRejectedEpochs.isEmpty {
                if let nextValidIdx = (0..<allURLs.count).first(where: { offset in
                    let candidateIdx = (activeURLIndex + offset) % allURLs.count
                    let candidate = allURLs[candidateIdx]
                    return identityRejectedEpochs[candidate] != legEpoch
                        && identityPolicy?.isCandidateRejectedInEpoch?(candidate, legEpoch) != true
                        && prefixRejectedEpochs[candidate.absoluteString] != legEpoch
                }) {
                    activeURLIndex = (activeURLIndex + nextValidIdx) % allURLs.count
                } else {
                    cacheCollector?.cancel()
                    let fail = HLSBridgeRemoteFailure.invalidRangeResponse(
                        statusCode: 0, url: allURLs[activeURLIndex], range: legRange)
                    if didStartResponse {
                        sink.close()
                        throw HLSRangeStreamError.responseAlreadyStarted(fail)
                    }
                    throw fail
                }
            }
            let currentURL = allURLs[activeURLIndex]
            let legSequence = identityPolicy?.nextAttemptSequence?() ?? 0
            let hasAlternateSource = allURLs.count > 1
            let legStart = CACurrentMediaTime()
            let silentBudget: TimeInterval? = identityPolicy.map { max($0.downstreamSilentDeadlineSeconds, 0.25) }
            let remainingSilence: TimeInterval? = silentBudget.map { budget in
                max(0, budget - (legStart - lastDownstreamByteAt))
            }
            if let remainingSilence, remainingSilence <= 0.15 {
                cacheCollector?.cancel()
                let timeoutErr = HLSBridgeRemoteFailure.midStreamStall(
                    url: currentURL, range: legRange, stallSeconds: silentBudget ?? 0)
                if didStartResponse {
                    sink.close()
                    throw HLSRangeStreamError.responseAlreadyStarted(timeoutErr)
                }
                throw timeoutErr
            }
            // Keep CFNetwork URLRequest timeout decoupled as a safety fallback when `identityPolicy`
            // provides one; the backpressure-aware watchdog enforces `1.6s` / `4.8s` separately.
            let effectiveRequestTimeout = identityPolicy?.requestTimeoutSeconds
            let request = makeRangeRequest(
                url: currentURL, range: legRange, headers: headers,
                ifRangeStrongETag: identityPolicy != nil ? pinnedStrongETag : nil,
                forceIdentityEncoding: identityPolicy != nil,
                requestTimeoutInterval: effectiveRequestTimeout)
            // Charge scheduled MPV retry immediately before transport.start (after cancel, eligibility, and deadline checks).
            try enforceCancellationBoundary(didStartResponse:didStartResponse,sink:sink,cache:cacheCollector)
            if pendingResumeCharge {
                pendingResumeCharge = false
                let chargeError = pendingResumeError
                pendingResumeError = nil
                if let identityPolicy, !(identityPolicy.onBeforeResumeAttempt?(legEpoch) ?? true) {
                    cacheCollector?.cancel()
                    let err = chargeError ?? HLSBridgeRemoteFailure.midStreamStall(
                        url: currentURL, range: legRange, stallSeconds: silentBudget ?? 0)
                    if didStartResponse {
                        sink.close()
                        throw HLSRangeStreamError.responseAlreadyStarted(err)
                    }
                    throw err
                }
            }
            try enforceCancellationBoundary(didStartResponse:didStartResponse,sink:sink,cache:cacheCollector)
            if let admittedPrefix,!admittedPrefix.isCurrentOwner() {
                sink.close()
                throw HLSRangeStreamError.responseAlreadyStarted(CancellationError())
            }
            // Only the first two legs of an explicitly sampled downstream request.
            let observeLeg = observedLegCount < 2 ? onStartupLegObservation : nil
            if observeLeg != nil { observedLegCount += 1 }
            let observedLegIndex = observedLegCount
            var observedHeaderMilliseconds: Int?
            var observedRawBytes: Int64 = 0
            var observedEOF = false
            var exitedBodyEarly = false
            let legStream = transport.start(request: request)
            let watchdogState = LegWatchdogState(startedAt: legStart, lastDownstreamByteAt: lastDownstreamByteAt)
            let baseStallTimeout = identityPolicy?.stallTimeoutSeconds
                ?? stallTimeoutOverrideSeconds
                ?? paceMeter.midStreamStallTimeoutSeconds(
                    rangeLength: legRange.length, hasAlternateSource: hasAlternateSource,
                    snapshot: transferSnapshot, environment: environment)
            let stallTimeout = remainingSilence.map { min(baseStallTimeout, max(0.25, $0)) } ?? baseStallTimeout
            let disablesProgressSlowdown = identityPolicy?.disableProgressSlowdown ?? false

            let watchdogTask = Task(priority: .utility) {
                let baseSleepNanos = stallCheckIntervalNanoseconds
                let maxAdaptiveSleepNanos: UInt64 = 500_000_000
                var nextSleepNanos = baseSleepNanos
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: nextSleepNanos)
                    if Task.isCancelled { return }
                    let now = CACurrentMediaTime()
                    let state = watchdogState.snapshot()
                    // Local loopback sink backpressure must never be misclassified as a remote stall.
                    if state.isWritingLocalSink {
                        nextSleepNanos = baseSleepNanos
                        continue
                    }
                    let currentBaseStall = identityPolicy?.dynamicStallTimeoutSeconds?() ?? baseStallTimeout
                    let effectiveStallTimeout = remainingSilence.map { min(currentBaseStall, max(0.25, $0)) } ?? currentBaseStall
                    let elapsedSinceActivity = now - state.lastActivityAt
                    let hitSilentDeadline = silentBudget.map { now - state.lastDownstreamByteAt >= $0 } ?? false
                    if hitSilentDeadline || (elapsedSinceActivity >= effectiveStallTimeout) {
                        let reportedTimeout = hitSilentDeadline ? (silentBudget ?? effectiveStallTimeout) : effectiveStallTimeout
                        if watchdogState.triggerIfUnset(.stall(reportedTimeout)) {
                            legStream.cancel()
                        }
                        return
                    }
                    if !disablesProgressSlowdown, hasAlternateSource,
                        paceMeter.shouldSwitchForMidStreamSlowdown(
                            receivedBytes: state.legBytesReceived,
                            totalBytes: legRange.length,
                            elapsedSeconds: max(now - legStart, 0.001),
                            snapshot: transferSnapshot,
                            hasAlternateSource: true,
                            environment: environment)
                    {
                        if watchdogState.triggerIfUnset(.slowdown) {
                            legStream.cancel()
                        }
                        return
                    }
                    if baseSleepNanos >= 100_000_000, elapsedSinceActivity < effectiveStallTimeout * 0.5 {
                        let halfStallNanos = UInt64(max(0.1, min(0.5, effectiveStallTimeout * 0.5)) * 1_000_000_000)
                        nextSleepNanos = max(baseSleepNanos, min(maxAdaptiveSleepNanos, halfStallNanos))
                    } else {
                        nextSleepNanos = baseSleepNanos
                    }
                }
            }

            var pendingChunk = Data()
            if !flushImmediately {
                pendingChunk.reserveCapacity(chunkSize)
            }
            var didNotifyFirstByte = false
            var didNotifyVerifiedLeg = false
            var legBytesReceived: Int64 = 0
            var nativeVideoFirstBodyMilliseconds: Int?

            let legError: Error? = await {
                defer {
                    watchdogTask.cancel()
                    legStream.cancel()
                }
                do {
                    let response: URLResponse
                    do {
                        response = try await legStream.response()
                    } catch let error as URLError {
                        if let trigger = watchdogState.currentTrigger() {
                            throw watchdogFailure(trigger, url: currentURL, range: legRange)
                        }
                        if identityPolicy != nil && error.code == .networkConnectionLost {
                            throw HLSRemoteCleanTransportResetError(underlying: error)
                        }
                        throw HLSBridgeRemoteFailure.urlSession(error, url: currentURL, range: legRange)
                    } catch {
                        // Outer owner cancellation beats an internal watchdog
                        // trigger. A watchdog cancelling its own transport still
                        // remains a real stall when the enclosing GET is live.
                        if Task.isCancelled {throw CancellationError()}
                        if let trigger = watchdogState.currentTrigger() {
                            throw watchdogFailure(trigger, url: currentURL, range: legRange)
                        }
                        if identityPolicy != nil && HLSRemoteObjectIdentityValidator.isCleanTransportReset(error) {
                            throw HLSRemoteCleanTransportResetError(underlying: error)
                        }
                        throw error
                    }
                    try Task.checkCancellation()
                    if let admittedPrefix,!admittedPrefix.isCurrentOwner() {throw CancellationError()}
                    if let identityPolicy {
                        let isContinuation = totalBodyBytesSent > 0
                        let validated = try HLSRemoteObjectIdentityValidator.validateStrict(
                            response,
                            requestedRange: legRange,
                            expectedTotalLength: pinnedTotalLength,
                            expectedStrongETag: pinnedStrongETag,
                            requireStrongETag: isContinuation && identityPolicy.requireStrongETagForResume,
                            requireStrict206: identityPolicy.requireStrict206 || isContinuation)
                        if pinnedStrongETag == nil { pinnedStrongETag = validated.strongETag }
                        if pinnedTotalLength == nil { pinnedTotalLength = validated.totalLength }
                    } else {
                        try HLSRemoteRangeResponseValidator.validate(response, requestedRange: legRange, url: currentURL)
                    }
                    // Strict status/range/total/ETag validation above is authoritative.
                    // Exact-responder restriction applies only until the first real tail
                    // bytes reach the local connection, not minutes of ongoing playback.
                    if admittedPrefix != nil, totalBodyBytesSent == Int64(verifiedPrefixBytes),
                       response.url?.absoluteString != currentURL.absoluteString {
                        throw HLSExperimentalPrefixResponderRefusal()
                    }
                    if observeLeg != nil {
                        observedHeaderMilliseconds = Int(max(0, (CACurrentMediaTime() - legStart) * 1_000))
                    }
                    lastResponderURL = response.url
                    // Read the existing task redirect receipt once after verified headers.
                    // A completed/retired/foreign transport may no longer have it: leave unknown.
                    let observesNativeBody = identityPolicy?.collectsInitialNativeVideoBody == true &&
                        identityPolicy?.requireStrict206 == true && admittedPrefix == nil &&
                        legSequence == 1 && legRange.start == 0 && legRange.endInclusive > 0 &&
                        (response as? HTTPURLResponse)?.statusCode == 206 &&
                        response.url?.absoluteString == currentURL.absoluteString && legStream.observedNoRedirects == true
                    watchdogState.recordBytes(0, at: CACurrentMediaTime())

                    for try await rawData in legStream.chunks {
                        try Task.checkCancellation()
                        if let admittedPrefix, !admittedPrefix.isCurrentOwner() { throw CancellationError() }
                        guard !rawData.isEmpty else { continue }
                        if let observeLeg {
                            let first = observedRawBytes == 0
                            observedRawBytes += Int64(rawData.count)
                            if first {
                                observeLeg(.init(phase: .firstByte, legIndex: observedLegIndex, range: legRange,
                                    headerValidatedMilliseconds: observedHeaderMilliseconds,
                                    elapsedMilliseconds: Int(max(0, (CACurrentMediaTime() - legStart) * 1_000)),
                                    receivedBytes: observedRawBytes, observedEOF: false, succeeded: false))
                            }
                        }
                        let remainingAllowed = range.length - totalBodyBytesSent - Int64(pendingChunk.count)
                        if remainingAllowed <= 0 {
                            exitedBodyEarly = true
                            break
                        }
                        let data: Data = rawData.count > Int(remainingAllowed)
                            ? Data(rawData.prefix(Int(remainingAllowed)))
                            : rawData
                        let now = CACurrentMediaTime()
                        if observesNativeBody,legBytesReceived == 0,!data.isEmpty {
                            let ms = (now-legStart)*1_000
                            if ms.isFinite, (0...60_000).contains(ms) { nativeVideoFirstBodyMilliseconds = Int(ms.rounded()) }
                        }
                        legBytesReceived += Int64(data.count)
                        if !didNotifyFirstByte, totalBodyBytesSent == Int64(verifiedPrefixBytes) {
                            didNotifyFirstByte = true
                            onFirstByteReceived?(
                                currentURL, data.count, max((now - legStart) * 1_000, 0), now)
                        }
                        // Zero-copy fast path when flushing directly with no pending bytes or transform.
                        let directFastPath = flushImmediately && pendingChunk.isEmpty && transform == nil
                        let outboundChunk: Data?
                        if directFastPath {
                            outboundChunk = data
                        } else {
                            watchdogState.recordBytes(data.count, at: now)
                            pendingChunk.append(data)
                            if flushImmediately || pendingChunk.count >= chunkSize {
                                outboundChunk = resolveOutboundChunk(
                                    pendingChunk, transform: transform, didApplyTransform: &didApplyTransform,
                                    allowIncomplete: flushImmediately)
                            } else {
                                outboundChunk = nil
                            }
                        }
                        if let outboundChunk {
                            if directFastPath {
                                if identityPolicy != nil {
                                    watchdogState.recordBytesAndBeginLocalSinkWrite(data.count, at: now)
                                } else {
                                    watchdogState.recordBytes(data.count, at: now)
                                }
                            } else if identityPolicy != nil {
                                watchdogState.setWritingLocalSink(true, at: now)
                            }
                            do {
                                try Task.checkCancellation()
                                if !didStartResponse {
                                    // A partial header write is already a response boundary.
                                    didStartResponse = true
                                    if outboundChunk.count <= maximumStartupChunkSize {
                                        try await writeToSink(
                                            coalescedFirstPacket(
                                                responseHeader: responseHeader, firstChunk: outboundChunk),
                                            sink: sink)
                                    } else {
                                        try await writeToSink(responseHeader,sink:sink)
                                        try Task.checkCancellation()
                                        try await writeToSink(outboundChunk,sink:sink)
                                    }
                                } else {
                                    try await writeToSink(outboundChunk, sink: sink)
                                }
                            } catch {
                                if identityPolicy != nil {
                                    watchdogState.setWritingLocalSink(false, at: CACurrentMediaTime())
                                }
                                throw error
                            }
                            try accountDeliveredBody(outboundChunk.count,pending:&pendingChunk,total:&totalBodyBytesSent,
                                cache:cacheCollector,directRaw:directFastPath ? outboundChunk:nil)
                            try Task.checkCancellation()
                            // The exact connection may have been invalidated during the await.
                            // Do not attribute its delivery to a stale owner or start another leg.
                            if let admittedPrefix,
                               Task.isCancelled || !admittedPrefix.isCurrentOwner() {
                                throw CancellationError()
                            }
                            let wroteAt = CACurrentMediaTime()
                            lastDownstreamByteAt = wroteAt
                            if identityPolicy != nil {
                                watchdogState.finishLocalSinkWrite(at: wroteAt)
                            } else {
                                watchdogState.recordDownstreamByte(at: wroteAt)
                            }
                            bytesSinceLastFailure += Int64(outboundChunk.count)
                            identityPolicy?.onSustainedVerifiedDelivery?(bytesSinceLastFailure)
                            if let identityPolicy, episodeResumeCount > 0,
                               bytesSinceLastFailure >= identityPolicy.stableProgressResetBytes
                               || (bytesSinceLastFailure >= 32 * 1024 && (lastFailureAt.map { wroteAt - $0 >= identityPolicy.stableProgressResetSeconds } ?? false))
                            {
                                episodeResumeCount = 0
                                lastFailureAt = nil
                                sameOriginRetriedURLs.removeAll(keepingCapacity: false)
                            }
                            if !didNotifyVerifiedLeg {
                                didNotifyVerifiedLeg = true
                                didDeliverAnyVerifiedBytes = true
                                identityPolicy?.onVerifiedLegStrongETag?(currentURL, legEpoch, pinnedStrongETag)
                                identityPolicy?.onVerifiedLegDelivered?(currentURL, legEpoch, legSequence, Task.isCancelled ? nil : nativeVideoFirstBodyMilliseconds)
                            }
                            if !didNotifyFirstChunk {
                                didNotifyFirstChunk = true
                                await onFirstChunkSent?(outboundChunk.count)
                            }
                        }
                    }

                    if !pendingChunk.isEmpty,
                        let outboundChunk = resolveOutboundChunk(
                            pendingChunk, transform: transform, didApplyTransform: &didApplyTransform,
                            allowIncomplete: true)
                    {
                        if identityPolicy != nil { watchdogState.setWritingLocalSink(true, at: CACurrentMediaTime()) }
                        do {
                            try Task.checkCancellation()
                            if !didStartResponse {
                                // A partial header write is already a response boundary.
                                didStartResponse = true
                                if outboundChunk.count <= maximumStartupChunkSize {
                                    try await writeToSink(
                                        coalescedFirstPacket(
                                            responseHeader: responseHeader, firstChunk: outboundChunk),
                                        sink: sink)
                                } else {
                                    try await writeToSink(responseHeader,sink:sink)
                                    try Task.checkCancellation()
                                    try await writeToSink(outboundChunk,sink:sink)
                                }
                            } else {
                                try await writeToSink(outboundChunk, sink: sink)
                            }
                        } catch {
                            if identityPolicy != nil {
                                watchdogState.setWritingLocalSink(false, at: CACurrentMediaTime())
                            }
                            throw error
                        }
                        try accountDeliveredBody(outboundChunk.count,pending:&pendingChunk,total:&totalBodyBytesSent,cache:cacheCollector)
                        try Task.checkCancellation()
                        let wroteAt = CACurrentMediaTime()
                        lastDownstreamByteAt = wroteAt
                        if identityPolicy != nil {
                            watchdogState.finishLocalSinkWrite(at: wroteAt)
                        } else {
                            watchdogState.recordDownstreamByte(at: wroteAt)
                        }
                        bytesSinceLastFailure += Int64(outboundChunk.count)
                        if let identityPolicy, episodeResumeCount > 0,
                           bytesSinceLastFailure >= identityPolicy.stableProgressResetBytes
                           || (bytesSinceLastFailure >= 32 * 1024 && (lastFailureAt.map { wroteAt - $0 >= identityPolicy.stableProgressResetSeconds } ?? false))
                        {
                            episodeResumeCount = 0
                            lastFailureAt = nil
                            sameOriginRetriedURLs.removeAll(keepingCapacity: false)
                        }
                        if !didNotifyVerifiedLeg {
                            didNotifyVerifiedLeg = true
                            didDeliverAnyVerifiedBytes = true
                            identityPolicy?.onVerifiedLegStrongETag?(currentURL, legEpoch, pinnedStrongETag)
                            identityPolicy?.onVerifiedLegDelivered?(currentURL, legEpoch, legSequence, Task.isCancelled ? nil : nativeVideoFirstBodyMilliseconds)
                        }
                        if !didNotifyFirstChunk {
                            didNotifyFirstChunk = true
                            await onFirstChunkSent?(outboundChunk.count)
                        }
                    }

                    if observeLeg != nil {
                        observedEOF = !exitedBodyEarly && !Task.isCancelled && watchdogState.currentTrigger() == nil
                    }
                    if let trigger = watchdogState.currentTrigger() {
                        throw watchdogFailure(trigger, url: currentURL, range: legRange)
                    }
                    if !didNotifyFirstChunk {
                        throw HLSBridgeRemoteFailure.emptyResponse(url: currentURL, range: legRange)
                    }
                    if totalBodyBytesSent < range.length {
                        throw HLSBridgeRemoteFailure.truncatedResponse(
                            url: currentURL, range: legRange, receivedBytes: legBytesReceived)
                    }
                    return nil
                } catch {
                    if Task.isCancelled {return CancellationError()}
                    if let trigger = watchdogState.currentTrigger(), !(error is HLSRangeLocalConnectionError),
                       !(error is HLSRangeLocalCacheError) {
                        return watchdogFailure(trigger,url:currentURL,range:legRange)
                    }
                    return error
                }
            }()

            // No buffered flush/recovery/health failure for a retired GET.
            // A true watchdog-triggered transport cancellation was already
            // translated above while the enclosing task was still live.
            try enforceCancellationBoundary(didStartResponse:didStartResponse,sink:sink,cache:cacheCollector,error:legError)
            if let admittedPrefix,!admittedPrefix.isCurrentOwner() {
                sink.close()
                throw HLSRangeStreamError.responseAlreadyStarted(CancellationError())
            }
            let legElapsedMs = max((CACurrentMediaTime() - legStart) * 1_000, 0)
            if let observeLeg {
                observeLeg(.init(phase: .terminal, legIndex: observedLegIndex, range: legRange,
                    headerValidatedMilliseconds: observedHeaderMilliseconds,
                    elapsedMilliseconds: Int(legElapsedMs), receivedBytes: observedRawBytes,
                    observedEOF: observedEOF, succeeded: legError == nil))
            }
            // Diagnostics/callbacks may themselves observe a retired owner.
            try enforceCancellationBoundary(didStartResponse:didStartResponse,sink:sink,cache:cacheCollector)
            lastLegBytes = legBytesReceived

            guard let legError else {
                // Leg finished the full advertised Content-Length cleanly!
                if identityPolicy?.recordGlobalPaceMetrics ?? true {
                    paceMeter.recordTransfer(bytes: legBytesReceived, elapsedMilliseconds: legElapsedMs)
                }
                break
            }

            if legError is HLSRangeLocalConnectionError || legError is HLSRangeLocalCacheError {
                cacheCollector?.cancel()
                sink.close()
                throw HLSRangeStreamError.responseAlreadyStarted(legError)
            }

            // Before interrupting, flush any valid contiguous buffered bytes already received
            // on an already-started stream so the continuation offset is 100% exact.
            if didStartResponse && !pendingChunk.isEmpty && (transform == nil || didApplyTransform) {
                try enforceCancellationBoundary(didStartResponse:true,sink:sink,cache:cacheCollector)
                do {
                    if identityPolicy != nil { watchdogState.setWritingLocalSink(true, at: CACurrentMediaTime()) }
                    defer {
                        if identityPolicy != nil { watchdogState.setWritingLocalSink(false, at: CACurrentMediaTime()) }
                    }
                    try Task.checkCancellation()
                    try await writeToSink(pendingChunk,sink:sink)
                    try accountDeliveredBody(pendingChunk.count,pending:&pendingChunk,total:&totalBodyBytesSent,cache:cacheCollector)
                    try Task.checkCancellation()
                    let wroteAt = CACurrentMediaTime()
                    lastDownstreamByteAt = wroteAt
                    if !didNotifyVerifiedLeg {
                        didNotifyVerifiedLeg = true
                        didDeliverAnyVerifiedBytes = true
                        identityPolicy?.onVerifiedLegStrongETag?(currentURL, legEpoch, pinnedStrongETag)
                        identityPolicy?.onVerifiedLegDelivered?(currentURL, legEpoch, legSequence, Task.isCancelled ? nil : nativeVideoFirstBodyMilliseconds)
                    }
                } catch let localError as HLSRangeLocalConnectionError {
                    cacheCollector?.cancel()
                    sink.close()
                    throw HLSRangeStreamError.responseAlreadyStarted(localError)
                } catch {
                    cacheCollector?.cancel()
                    sink.close()
                    throw HLSRangeStreamError.responseAlreadyStarted(error)
                }
            }

            let hasEligibleAlternate: (UInt64) -> Bool = { epoch in
                guard hasAlternateSource else { return false }
                return allURLs.contains { candidate in
                    candidate != currentURL &&
                        identityRejectedEpochs[candidate] != epoch &&
                        identityPolicy?.isCandidateRejectedInEpoch?(candidate, epoch) != true &&
                        prefixRejectedEpochs[candidate.absoluteString] != epoch
                }
            }

            let deterministicError = legError as? HLSRemoteDeterministicIdentityError
            let responderRefusal = legError is HLSExperimentalPrefixResponderRefusal
            if deterministicError != nil || responderRefusal {
                if admittedPrefix != nil {
                    prefixRejectedEpochs[currentURL.absoluteString] = legEpoch
                }
                // Actual object validation failures retain the existing attribution.
                // A valid redirected 206 was not a validator rejection or a stalled CDN.
                if deterministicError != nil, let onReject = identityPolicy?.onDeterministicIdentityFailure {
                    identityRejectedEpochs[currentURL] = legEpoch
                    onReject(currentURL, legEpoch, request.value(forHTTPHeaderField: "If-Range"))
                }
                let rejection: Error = deterministicError.map { $0.underlying as Error } ?? legError
                let latestEpochForNext = identityPolicy?.currentNetworkGeneration?() ?? legEpoch
                if !didStartResponse {
                    let remaining = identityPolicy.map {
                        max(0, max($0.downstreamSilentDeadlineSeconds, 0.25) - (CACurrentMediaTime() - lastDownstreamByteAt))
                    } ?? 0
                    if identityPolicy != nil,
                       hasEligibleAlternate(latestEpochForNext),
                       episodeResumeCount < maxAllowedResumes,
                       remaining > 0.15
                    {
                        if !responderRefusal { stalledURLs.append(currentURL) }
                        resumeCount += 1
                        episodeResumeCount += 1
                        pendingResumeCharge = true
                        pendingResumeError = rejection
                        activeURLIndex = (activeURLIndex + 1) % allURLs.count
                        continue
                    }
                    cacheCollector?.cancel()
                    throw rejection
                }
                // Deterministic identity mismatch after body already started: never retry same URL;
                // only continue via an eligible verified alternate if strong identity is pinned.
                if let identityPolicy,
                   pinnedStrongETag != nil,
                   hasEligibleAlternate(latestEpochForNext),
                   episodeResumeCount < maxAllowedResumes,
                   (max(identityPolicy.downstreamSilentDeadlineSeconds, 0.25) - (CACurrentMediaTime() - lastDownstreamByteAt)) > 0.15
                {
                    if !responderRefusal { stalledURLs.append(currentURL) }
                    resumeCount += 1
                    episodeResumeCount += 1
                    pendingResumeCharge = true
                    pendingResumeError = rejection
                    activeURLIndex = (activeURLIndex + 1) % allURLs.count
                    continue
                }
                cacheCollector?.cancel()
                sink.close()
                throw HLSRangeStreamError.responseAlreadyStarted(rejection)
            }

            let surfacedLegError: Error = (legError as? HLSRemoteCleanTransportResetError)?.underlying ?? legError

            if !didStartResponse {
                // Headers from a leg that never delivered bytes cannot anchor a fresh request.
                pinnedStrongETag = identityPolicy?.expectedStrongETag
                let latestEpochForNext = identityPolicy?.currentNetworkGeneration?() ?? legEpoch
                let canRetrySingleSourcePreResponse: Bool = {
                    guard identityPolicy?.allowSingleSourceTransientResume == true,
                          !hasAlternateSource,
                          !(legError is HLSRemoteDeterministicIdentityError),
                          !(legError is CancellationError),
                          !(legError is HLSExperimentalPrefixResponderRefusal),
                          (surfacedLegError as? HLSBridgeRemoteFailure)?.isPolicyExclusion != true,
                          identityPolicy?.expectedTotalLength != nil,
                          identityPolicy?.expectedStrongETag != nil
                    else { return false }
                    if let failure = surfacedLegError as? HLSBridgeRemoteFailure {
                        return failure.category == .network || failure.category == .timeout || failure.category == .serverUnavailable
                    }
                    return true
                }()
                if let identityPolicy,
                   (hasEligibleAlternate(latestEpochForNext) || canRetrySingleSourcePreResponse),
                   episodeResumeCount < maxAllowedResumes,
                   HLSBridgeRemoteFailure.reason(for: surfacedLegError).category != .cancelled
                {
                    let now = CACurrentMediaTime()
                    lastFailureAt = now
                    bytesSinceLastFailure = 0
                    let budget = max(identityPolicy.downstreamSilentDeadlineSeconds, 0.25)
                    let remaining = max(0, budget - (now - lastDownstreamByteAt))
                    if remaining > 0.15 {
                        if hasAlternateSource, (surfacedLegError as? HLSBridgeRemoteFailure)?.isPolicyExclusion != true { stalledURLs.append(currentURL) }
                        resumeCount += 1
                        episodeResumeCount += 1
                        pendingResumeCharge = true
                        pendingResumeError = surfacedLegError
                        if hasAlternateSource { activeURLIndex = (activeURLIndex + 1) % allURLs.count }
                        continue
                    }
                }
                cacheCollector?.cancel()
                throw surfacedLegError
            }

            if let identityPolicy, identityPolicy.requireStrongETagForResume, pinnedStrongETag == nil {
                cacheCollector?.cancel()
                sink.close()
                throw HLSRangeStreamError.responseAlreadyStarted(surfacedLegError)
            }

            let elapsedForResume: TimeInterval
            let withinIdentityBudget: Bool
            let latestEpochForResume = identityPolicy?.currentNetworkGeneration?() ?? legEpoch
            let sameEpochForResume = (latestEpochForResume == legEpoch)
            let remainingForResume: TimeInterval
            if let identityPolicy {
                let now = CACurrentMediaTime()
                lastFailureAt = now
                bytesSinceLastFailure = 0
                let budget = max(identityPolicy.downstreamSilentDeadlineSeconds, 0.25)
                remainingForResume = max(0, budget - (now - lastDownstreamByteAt))
                withinIdentityBudget = remainingForResume > 0.15 && episodeResumeCount < maxAllowedResumes
                // Silence deadline enforced directly against lastDownstreamByteAt; keep HLSMidStreamResumePolicy invariants intact.
                elapsedForResume = 0
            } else {
                remainingForResume = 0
                withinIdentityBudget = true
                elapsedForResume = CACurrentMediaTime() - overallStart
            }

            let preserveAlternateChance = !hasEligibleAlternate(latestEpochForResume)
                || remainingForResume > (identityPolicy?.stallTimeoutSeconds ?? 1.6) + 0.5
            let canRetrySameOrigin = identityPolicy != nil
                && sameEpochForResume
                && preserveAlternateChance
                && !sameOriginRetriedURLs.contains(currentURL)
                && HLSRemoteObjectIdentityValidator.shouldRetrySameOriginOnce(
                    error: legError, didDeliverVerifiedBytes: didNotifyVerifiedLeg, sameEpoch: sameEpochForResume)
            let canRetrySingleSourceTransient: Bool = {
                guard identityPolicy?.allowSingleSourceTransientResume == true,
                      !hasAlternateSource,
                      (didNotifyVerifiedLeg || didDeliverAnyVerifiedBytes),
                      !(legError is HLSRemoteDeterministicIdentityError),
                      !(legError is CancellationError),
                      !(legError is HLSExperimentalPrefixResponderRefusal),
                      (surfacedLegError as? HLSBridgeRemoteFailure)?.isPolicyExclusion != true
                else { return false }
                if let failure = surfacedLegError as? HLSBridgeRemoteFailure {
                    return failure.category == .network || failure.category == .timeout || failure.category == .serverUnavailable
                }
                return true
            }()
            let hasAnyEligibleNext = identityPolicy == nil || canRetrySameOrigin || canRetrySingleSourceTransient || hasEligibleAlternate(latestEpochForResume)

            let canResume = withinIdentityBudget && hasAnyEligibleNext && HLSMidStreamResumePolicy.canResumeMidStream(
                didStartResponse: didStartResponse,
                totalBodyBytesSent: totalBodyBytesSent,
                expectedLength: range.length,
                transform: transform,
                didApplyTransform: didApplyTransform,
                resumeCount: identityPolicy != nil ? episodeResumeCount : resumeCount,
                elapsedSinceStart: elapsedForResume,
                hasAlternateSource: hasEligibleAlternate(latestEpochForResume),
                isLocalConnectionError: false,
                error: surfacedLegError)

            guard canResume else {
                cacheCollector?.cancel()
                sink.close()
                throw HLSRangeStreamError.responseAlreadyStarted(surfacedLegError)
            }

            if (surfacedLegError as? HLSBridgeRemoteFailure)?.isPolicyExclusion != true { stalledURLs.append(currentURL) }
            resumeCount += 1
            episodeResumeCount += 1
            if identityPolicy != nil {
                pendingResumeCharge = true
                pendingResumeError = surfacedLegError
            }
            let nextIndex: Int
            if canRetrySameOrigin {
                sameOriginRetriedURLs.insert(currentURL)
                nextIndex = activeURLIndex
            } else {
                nextIndex = hasAlternateSource ? (activeURLIndex + 1) % allURLs.count : activeURLIndex
            }
            let switchedSource = nextIndex != activeURLIndex
            activeURLIndex = nextIndex
            SharedRelayMetrics.logger.info(
                "hlsProxyMidStreamResume attempt=\(resumeCount, privacy: .public) switched=\(switchedSource, privacy: .public) sent=\(totalBodyBytesSent, privacy: .public)/\(range.length, privacy: .public) fromHost=\(currentURL.host ?? "-", privacy: .public) toHost=\(allURLs[activeURLIndex].host ?? "-", privacy: .public) reason=\(legError.localizedDescription, privacy: .private)"
            )
            let retryDelay = HLSMidStreamResumePolicy.retryDelayNanoseconds(
                resumeAttempt: resumeCount, switchedSource: switchedSource)
            if retryDelay > 0 {
                do {
                    try await Task.sleep(nanoseconds: retryDelay)
                } catch {
                    try enforceCancellationBoundary(didStartResponse:didStartResponse,sink:sink,cache:cacheCollector,error:error)
                    throw error
                }
            }
        }

        try enforceCancellationBoundary(didStartResponse:didStartResponse,sink:sink,cache:cacheCollector)
        if let admittedPrefix,!admittedPrefix.isCurrentOwner() {
            sink.close()
            throw HLSRangeStreamError.responseAlreadyStarted(CancellationError())
        }
        let keptConnectionAlive = !closesConnection && totalBodyBytesSent == range.length
        if !keptConnectionAlive { sink.close() }
        let cachePayload:VideoRangeStreamCachePayload?
        do {cachePayload=try cacheCollector?.finish()}
        catch {
            cacheCollector?.cancel();sink.close()
            throw HLSRangeStreamError.responseAlreadyStarted(HLSRangeLocalCacheError(underlying:error))
        }
        return StreamResult(
            cachePayload: cachePayload,
            keptConnectionAlive: keptConnectionAlive,
            bytesReceived: Int(clamping: totalBodyBytesSent),
            responderURL: lastResponderURL,
            finalSourceURL: allURLs[activeURLIndex],
            resumedCount: resumeCount,
            stalledURLs: stalledURLs,
            finalLegBytes: lastLegBytes, verifiedPrefixBytes: verifiedPrefixBytes)
    }

    private nonisolated static func watchdogFailure(
        _ trigger: WatchdogTrigger, url: URL?, range: HTTPByteRange
    ) -> HLSBridgeRemoteFailure {
        switch trigger {
        case .stall(let seconds):
            return HLSBridgeRemoteFailure.midStreamStall(url: url, range: range, stallSeconds: seconds)
        case .slowdown:
            return HLSBridgeRemoteFailure.midStreamSlowdown(url: url, range: range)
        }
    }

    nonisolated static func streamHedged(
        range: HTTPByteRange, from urls: [URL], headers: [String: String], responseHeader: Data,
        connection: NWConnection, cacheLimit: Int64, startupChunkSize: Int = 32 * 1024,
        transform: HLSMediaSegmentTransform? = nil, closesConnection: Bool = true, hedgeDelayNanoseconds: UInt64,
        transferSnapshot: HLSPlaybackTransferSnapshot = .startupDefault,
        environment: PlaybackEnvironment = .current,
        paceMeter: HLSTransferPaceMeter = .shared,
        onFirstByteReceived: (@Sendable (URL, Int, Double, CFTimeInterval) -> Void)? = nil,
        onCandidateOutcome: (@Sendable (HedgedCandidateOutcome) async -> Void)? = nil,
        onFirstChunkSent: (@Sendable (Int) async -> Void)? = nil
    ) async throws -> HedgedStreamResult {
        let sourceURLs = urls.removingDuplicates()
        guard let firstURL = sourceURLs.first else { throw PlayerEngineError.unsupportedMedia }
        let hedgeDelayMilliseconds = Double(hedgeDelayNanoseconds) / 1_000_000
        guard sourceURLs.count > 1 else {
            let start = CACurrentMediaTime()
            let result = try await stream(
                range: range, from: firstURL, headers: headers, responseHeader: responseHeader, connection: connection,
                cacheLimit: cacheLimit, startupChunkSize: startupChunkSize, transform: transform,
                closesConnection: closesConnection, transferSnapshot: transferSnapshot, environment: environment,
                paceMeter: paceMeter, onFirstByteReceived: onFirstByteReceived, onFirstChunkSent: onFirstChunkSent)
            return HedgedStreamResult(sourceURL: result.finalSourceURL, responderURL: result.responderURL,
                sourceIndex: 0, cachePayload: result.cachePayload,
                keptConnectionAlive: result.keptConnectionAlive, bytesReceived: result.bytesReceived,
                firstChunkElapsedMilliseconds: SharedRelayMetrics.elapsedMilliseconds(since: start),
                resumedCount: result.resumedCount, stalledURLs: result.stalledURLs,
                finalLegBytes: result.finalLegBytes)
        }
        let candidate = try await withThrowingTaskGroup(of: Result<HLSRemoteRangePreparedCandidate, Error>.self
        ) { group -> HLSRemoteRangePreparedCandidate in
            let hedgeWinnerSelected = LockedBool()
            for (index, url) in sourceURLs.enumerated() {
                group.addTask(priority: .userInitiated) {
                    if index > 0 {
                        do {
                            try await Task.sleep(nanoseconds: hedgeDelayNanoseconds + UInt64(index - 1) * 40_000_000)
                        } catch {
                            return .failure(error)
                        }
                    }
                    let candidateStart = CACurrentMediaTime()
                    do {
                        let candidate = try await prepareCandidate(
                                range: range, url: url, sourceIndex: index, headers: headers, cacheLimit: cacheLimit,
                                startupChunkSize: startupChunkSize, transform: transform)
                        return .success(candidate)
                    } catch {
                        let wrapped = error as? ResponderFailure
                        let underlying = wrapped?.underlying ?? error
                        let cancelled =
                            Task.isCancelled || underlying is CancellationError
                            || (underlying as? URLError)?.code == .cancelled
                        let failure = HLSBridgeRemoteFailure.reason(for: underlying)
                        let responderHost = wrapped?.responderHost ?? failure.urlHost
                        let failureHost: String? = (!cancelled && failure.shouldRecordSourceFailure)
                            ? PlaybackCDNStartupEvidencePolicy.attributionHost(
                                requestedURL: url, responderHost: responderHost) : nil
                        let cancelledByHedge = cancelled && hedgeWinnerSelected.isSet
                        await onCandidateOutcome?(
                            HedgedCandidateOutcome(
                                requestedURL: url, responderHost: responderHost, completed: false, succeeded: false,
                                bytesReceived: 0,
                                elapsedMilliseconds: SharedRelayMetrics.elapsedMilliseconds(since: candidateStart),
                                cancelled: cancelled, cancelledByHedge: cancelledByHedge, started: true,
                                failureHost: failureHost,
                                hedgeDelayMilliseconds: hedgeDelayMilliseconds))
                        return .failure(underlying)
                    }
                }
            }
            var lastError: Error?
            while let candidateResult = try await group.next() {
                switch candidateResult {
                case .success(let candidate):
                    hedgeWinnerSelected.set()
                    group.cancelAll()
                    #if DEBUG
                        onFirstByteReceived?(
                            candidate.responderURL ?? candidate.sourceURL, candidate.firstByteCount,
                            candidate.firstByteElapsedMilliseconds, candidate.firstByteAt)
                    #endif
                    do {
                        let alternateURLs = sourceURLs.filter { $0 != candidate.sourceURL }
                        let payload = try await finishCandidate(
                            candidate, alternateURLs: alternateURLs, headers: headers, responseHeader: responseHeader,
                            sink: NWConnectionRangeSink(connection: connection), closesConnection: closesConnection,
                            transferSnapshot: transferSnapshot, environment: environment, paceMeter: paceMeter,
                            onFirstChunkSent: onFirstChunkSent)
                        candidate.finishedPayload = payload.cachePayload
                        candidate.keptConnectionAlive = payload.keptConnectionAlive
                        candidate.finishedByteCount = payload.bytesReceived
                        candidate.finalSourceURL = payload.finalSourceURL
                        candidate.resumedCount = payload.resumedCount
                        candidate.stalledURLs = payload.stalledURLs
                        candidate.finalLegBytes = payload.finalLegBytes
                        await onCandidateOutcome?(
                            HedgedCandidateOutcome(
                                requestedURL: payload.finalSourceURL,
                                responderHost: payload.responderURL?.host ?? candidate.responderHost,
                                completed: true, succeeded: true, bytesReceived: payload.bytesReceived,
                                elapsedMilliseconds: SharedRelayMetrics.elapsedMilliseconds(since: candidate.startedAt),
                                cancelled: false, cancelledByHedge: false, started: true, failureHost: nil,
                                hedgeDelayMilliseconds: hedgeDelayMilliseconds))
                        return candidate
                    } catch {
                        let wrapped = error as? ResponderFailure
                        let underlying = wrapped?.underlying ?? error
                        let reason = HLSBridgeRemoteFailure.reason(for: underlying)
                        let cancelled =
                            Task.isCancelled || underlying is CancellationError
                            || (underlying as? URLError)?.code == .cancelled
                        let failureHost: String? = (!cancelled && reason.shouldRecordSourceFailure)
                            ? PlaybackCDNStartupEvidencePolicy.attributionHost(
                                requestedURL: candidate.sourceURL,
                                responderHost: wrapped?.responderHost ?? candidate.responderHost ?? reason.urlHost)
                            : nil
                        await onCandidateOutcome?(
                            HedgedCandidateOutcome(
                                requestedURL: candidate.sourceURL, responderHost: candidate.responderHost,
                                completed: false, succeeded: false, bytesReceived: candidate.receivedByteCount,
                                elapsedMilliseconds: SharedRelayMetrics.elapsedMilliseconds(since: candidate.startedAt),
                                cancelled: cancelled, cancelledByHedge: false, started: true,
                                failureHost: failureHost,
                                hedgeDelayMilliseconds: hedgeDelayMilliseconds))
                        lastError = underlying
                    }
                case .failure(let error): lastError = error
                }
            }
            throw lastError ?? PlayerEngineError.unsupportedMedia
        }
        return HedgedStreamResult(
            sourceURL: candidate.finalSourceURL ?? candidate.sourceURL, responderURL: candidate.responderURL,
            sourceIndex: candidate.sourceIndex,
            cachePayload: candidate.finishedPayload, keptConnectionAlive: candidate.keptConnectionAlive,
            bytesReceived: candidate.finishedByteCount,
            firstChunkElapsedMilliseconds: candidate.firstChunkElapsedMilliseconds,
            resumedCount: candidate.resumedCount, stalledURLs: candidate.stalledURLs,
            finalLegBytes: candidate.finalLegBytes)
    }
    fileprivate nonisolated static func resolveOutboundChunk(
        _ chunk: Data, transform: HLSMediaSegmentTransform?, didApplyTransform: inout Bool, allowIncomplete: Bool
    ) -> Data? {
        guard let transform, !didApplyTransform else { return chunk }
        let transformResult = transform.applyResult(to: chunk)
        guard transformResult.didNormalizeTiming || allowIncomplete else { return nil }
        didApplyTransform = true
        return transformResult.data
    }
    private nonisolated static func prepareCandidate(
        range: HTTPByteRange, url: URL, sourceIndex: Int, headers: [String: String], cacheLimit: Int64,
        startupChunkSize: Int, transform: HLSMediaSegmentTransform?) async throws -> HLSRemoteRangePreparedCandidate {
        let request = makeRangeRequest(url: url, range: range, headers: headers)
        let requestStart = CACurrentMediaTime()
        let stream = HLSRemoteRangeStreamingSession.shared.start(request: request)
        var responderHost: String?
        do {
            let response: URLResponse
            do {
                response = try await withTaskCancellationHandler {
                    try await stream.handler.response()
                } onCancel: { stream.task.cancel() }
            } catch let error as URLError { throw HLSBridgeRemoteFailure.urlSession(error, url: url, range: range) }
            responderHost = response.url?.host
            try HLSRemoteRangeResponseValidator.validate(response, requestedRange: range, url: url)
            let candidate = HLSRemoteRangePreparedCandidate(
                sourceURL: url, responderURL: response.url, sourceIndex: sourceIndex, task: stream.task,
                handler: stream.handler,
                cacheCollector: VideoRangeStreamCacheCollector(range: range, cacheLimit: cacheLimit), range: range,
                startedAt: requestStart)
            try await candidate.prepareFirstChunk(
                startupChunkSize: startupChunkSize, transform: transform, startedAt: requestStart)
            return candidate
        } catch {
            stream.task.cancel()
            HLSRemoteRangeStreamingSession.shared.finish(task: stream.task)
            if let responderHost, !(error is ResponderFailure) {
                throw ResponderFailure(underlying: error, responderHost: responderHost)
            }
            throw error
        }
    }
    private nonisolated static func finishCandidate(
        _ candidate: HLSRemoteRangePreparedCandidate, alternateURLs: [URL], headers: [String: String],
        responseHeader: Data, sink: any HLSRangeOutputSink, closesConnection: Bool,
        transferSnapshot: HLSPlaybackTransferSnapshot, environment: PlaybackEnvironment,
        paceMeter: HLSTransferPaceMeter,
        onFirstChunkSent: (@Sendable (Int) async -> Void)?) async throws -> StreamResult {
        var didStartResponse = false
        var totalBodyBytesSent: Int64 = 0
        let overallStart = CACurrentMediaTime()
        let watchdogState = LegWatchdogState(startedAt: overallStart)
        watchdogState.recordBytes(candidate.firstOutboundChunk.count, at: overallStart)
        let hasAlternateSource = !alternateURLs.isEmpty
        let stallTimeout = paceMeter.midStreamStallTimeoutSeconds(
            rangeLength: candidate.range.length, hasAlternateSource: hasAlternateSource,
            snapshot: transferSnapshot, environment: environment)
        let watchdogTask = Task(priority: .utility) {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 200_000_000)
                if Task.isCancelled { return }
                let now = CACurrentMediaTime()
                let state = watchdogState.snapshot()
                if now - state.lastActivityAt >= stallTimeout {
                    if watchdogState.triggerIfUnset(.stall(stallTimeout)) {
                        candidate.task.cancel()
                        HLSRemoteRangeStreamingSession.shared.finish(task: candidate.task)
                    }
                    return
                }
                if hasAlternateSource,
                    paceMeter.shouldSwitchForMidStreamSlowdown(
                        receivedBytes: state.legBytesReceived,
                        totalBytes: candidate.range.length,
                        elapsedSeconds: max(now - overallStart, 0.001),
                        snapshot: transferSnapshot,
                        hasAlternateSource: true,
                        environment: environment)
                {
                    if watchdogState.triggerIfUnset(.slowdown) {
                        candidate.task.cancel()
                        HLSRemoteRangeStreamingSession.shared.finish(task: candidate.task)
                    }
                    return
                }
            }
        }
        defer { watchdogTask.cancel() }

        var pendingChunk = Data()
        pendingChunk.reserveCapacity(candidate.startupChunkSize)
        var initialError: Error?

        do {
            if candidate.firstOutboundChunk.count <= maximumStartupChunkSize {
                try await writeToSink(
                    coalescedFirstPacket(
                        responseHeader: responseHeader, firstChunk: candidate.firstOutboundChunk),
                    sink: sink)
            } else {
                try await writeToSink(responseHeader, sink: sink)
                try await writeToSink(candidate.firstOutboundChunk, sink: sink)
            }
            didStartResponse = true
            totalBodyBytesSent += Int64(candidate.firstOutboundChunk.count)
            await onFirstChunkSent?(candidate.firstOutboundChunk.count)
            let chunkSize = candidate.startupChunkSize
            while let rawData = try await candidate.nextChunk() {
                try Task.checkCancellation()
                guard !rawData.isEmpty else { continue }
                let remainingAllowed = candidate.range.length - totalBodyBytesSent - Int64(pendingChunk.count)
                if remainingAllowed <= 0 { break }
                let data: Data = rawData.count > Int(remainingAllowed)
                    ? Data(rawData.prefix(Int(remainingAllowed)))
                    : rawData
                watchdogState.recordBytes(data.count, at: CACurrentMediaTime())
                pendingChunk.append(data)
                if pendingChunk.count >= chunkSize, let outboundChunk = resolveOutboundChunk(
                        pendingChunk, transform: candidate.transform, didApplyTransform: &candidate.didApplyTransform,
                        allowIncomplete: false) {
                    try await writeToSink(outboundChunk, sink: sink)
                    try candidate.cacheCollector?.append(pendingChunk)
                    totalBodyBytesSent += Int64(outboundChunk.count)
                    pendingChunk.removeAll(keepingCapacity: true)
                }
            }
            if !pendingChunk.isEmpty, let outboundChunk = resolveOutboundChunk(
                    pendingChunk, transform: candidate.transform, didApplyTransform: &candidate.didApplyTransform,
                    allowIncomplete: true) {
                try await writeToSink(outboundChunk, sink: sink)
                try candidate.cacheCollector?.append(pendingChunk)
                totalBodyBytesSent += Int64(outboundChunk.count)
                pendingChunk.removeAll(keepingCapacity: true)
            }
            if let trigger = watchdogState.currentTrigger() {
                initialError = watchdogFailure(trigger, url: candidate.sourceURL, range: candidate.range)
            } else if totalBodyBytesSent < candidate.range.length {
                initialError = HLSBridgeRemoteFailure.truncatedResponse(
                    url: candidate.sourceURL, range: candidate.range, receivedBytes: totalBodyBytesSent)
            }
        } catch let localError as HLSRangeLocalConnectionError {
            candidate.task.cancel()
            candidate.cacheCollector?.cancel()
            sink.close()
            throw HLSRangeStreamError.responseAlreadyStarted(localError.underlying)
        } catch {
            if let trigger = watchdogState.currentTrigger() {
                initialError = watchdogFailure(trigger, url: candidate.sourceURL, range: candidate.range)
            } else {
                initialError = error
            }
        }

        watchdogTask.cancel()

        guard let initialError else {
            let elapsedMs = max((CACurrentMediaTime() - overallStart) * 1_000, 0)
            paceMeter.recordTransfer(bytes: totalBodyBytesSent, elapsedMilliseconds: elapsedMs)
            let keptConnectionAlive = !closesConnection && totalBodyBytesSent == candidate.range.length
            if !keptConnectionAlive { sink.close() }
            return StreamResult(
                cachePayload: try candidate.cacheCollector?.finish(),
                keptConnectionAlive: keptConnectionAlive,
                bytesReceived: Int(clamping: totalBodyBytesSent),
                responderURL: candidate.responderURL,
                finalSourceURL: candidate.sourceURL,
                resumedCount: 0,
                stalledURLs: [],
                finalLegBytes: totalBodyBytesSent)
        }

        candidate.task.cancel()
        HLSRemoteRangeStreamingSession.shared.finish(task: candidate.task)

        // Flush any valid contiguous buffered bytes before transparent Range continuation.
        if didStartResponse && !pendingChunk.isEmpty && (candidate.transform == nil || candidate.didApplyTransform) {
            do {
                try await writeToSink(pendingChunk, sink: sink)
                try candidate.cacheCollector?.append(pendingChunk)
                totalBodyBytesSent += Int64(pendingChunk.count)
                pendingChunk.removeAll(keepingCapacity: true)
            } catch let localError as HLSRangeLocalConnectionError {
                candidate.cacheCollector?.cancel()
                sink.close()
                throw HLSRangeStreamError.responseAlreadyStarted(localError.underlying)
            } catch {
                candidate.cacheCollector?.cancel()
                sink.close()
                throw HLSRangeStreamError.responseAlreadyStarted(error)
            }
        }

        let canResume = HLSMidStreamResumePolicy.canResumeMidStream(
            didStartResponse: didStartResponse,
            totalBodyBytesSent: totalBodyBytesSent,
            expectedLength: candidate.range.length,
            transform: candidate.transform,
            didApplyTransform: candidate.didApplyTransform,
            resumeCount: 0,
            elapsedSinceStart: CACurrentMediaTime() - overallStart,
            hasAlternateSource: hasAlternateSource,
            isLocalConnectionError: false,
            error: initialError)

        guard canResume,
            let remainingRange = HLSMidStreamResumePolicy.remainingRange(
                originalRange: candidate.range, sentBytes: totalBodyBytesSent)
        else {
            candidate.cacheCollector?.cancel()
            if didStartResponse {
                sink.close()
                throw HLSRangeStreamError.responseAlreadyStarted(initialError)
            }
            throw initialError
        }

        // Transparently continue the remaining tail onto the same open NWConnection & cacheCollector.
        let continuationURLs = alternateURLs.isEmpty ? [candidate.sourceURL] : (alternateURLs + [candidate.sourceURL])
        var resumeCount = 1
        var stalledURLs: [URL] = (initialError as? HLSBridgeRemoteFailure)?.isPolicyExclusion == true ? [] : [candidate.sourceURL]
        var activeIndex = 0
        var lastLegBytes: Int64 = 0
        var lastResponderURL: URL? = candidate.responderURL
        var activeRemaining = remainingRange

        while true {
            try Task.checkCancellation()
            let currentURL = continuationURLs[activeIndex]
            let legStart = CACurrentMediaTime()
            let legStream = HLSRemoteRangeSystemTransport.shared.start(
                request: makeRangeRequest(url: currentURL, range: activeRemaining, headers: headers))
            let legWatchdog = LegWatchdogState(startedAt: legStart)
            let legTimeout = paceMeter.midStreamStallTimeoutSeconds(
                rangeLength: activeRemaining.length, hasAlternateSource: continuationURLs.count > 1,
                snapshot: transferSnapshot, environment: environment)
            let legWatchdogTask = Task(priority: .utility) {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    if Task.isCancelled { return }
                    if CACurrentMediaTime() - legWatchdog.snapshot().lastActivityAt >= legTimeout {
                        if legWatchdog.triggerIfUnset(.stall(legTimeout)) { legStream.cancel() }
                        return
                    }
                }
            }

            var legBytes: Int64 = 0
            var legBuffer = Data()
            legBuffer.reserveCapacity(candidate.startupChunkSize)
            let legErr: Error? = await {
                defer {
                    legWatchdogTask.cancel()
                    legStream.cancel()
                }
                do {
                    let response = try await legStream.response()
                    try HLSRemoteRangeResponseValidator.validate(response, requestedRange: activeRemaining, url: currentURL)
                    lastResponderURL = response.url
                    legWatchdog.recordBytes(0, at: CACurrentMediaTime())
                    for try await rawData in legStream.chunks {
                        try Task.checkCancellation()
                        guard !rawData.isEmpty else { continue }
                        let allowed = candidate.range.length - totalBodyBytesSent - Int64(legBuffer.count)
                        if allowed <= 0 { break }
                        let data: Data = rawData.count > Int(allowed) ? Data(rawData.prefix(Int(allowed))) : rawData
                        legBytes += Int64(data.count)
                        legWatchdog.recordBytes(data.count, at: CACurrentMediaTime())
                        legBuffer.append(data)
                        if legBuffer.count >= candidate.startupChunkSize {
                            try await writeToSink(legBuffer, sink: sink)
                            try candidate.cacheCollector?.append(legBuffer)
                            totalBodyBytesSent += Int64(legBuffer.count)
                            legBuffer.removeAll(keepingCapacity: true)
                        }
                    }
                    if !legBuffer.isEmpty {
                        try await writeToSink(legBuffer, sink: sink)
                        try candidate.cacheCollector?.append(legBuffer)
                        totalBodyBytesSent += Int64(legBuffer.count)
                        legBuffer.removeAll(keepingCapacity: true)
                    }
                    if let trigger = legWatchdog.currentTrigger() {
                        throw watchdogFailure(trigger, url: currentURL, range: activeRemaining)
                    }
                    if totalBodyBytesSent < candidate.range.length {
                        throw HLSBridgeRemoteFailure.truncatedResponse(
                            url: currentURL, range: activeRemaining, receivedBytes: legBytes)
                    }
                    return nil
                } catch {
                    if let trigger = legWatchdog.currentTrigger(), !(error is HLSRangeLocalConnectionError) {
                        return watchdogFailure(trigger, url: currentURL, range: activeRemaining)
                    }
                    return error
                }
            }()

            lastLegBytes = legBytes
            guard let legErr else {
                let legElapsedMs = max((CACurrentMediaTime() - legStart) * 1_000, 0)
                paceMeter.recordTransfer(bytes: legBytes, elapsedMilliseconds: legElapsedMs)
                break
            }

            if let localError = legErr as? HLSRangeLocalConnectionError {
                candidate.cacheCollector?.cancel()
                sink.close()
                throw HLSRangeStreamError.responseAlreadyStarted(localError.underlying)
            }
            if !legBuffer.isEmpty {
                do {
                    try await writeToSink(legBuffer, sink: sink)
                    try candidate.cacheCollector?.append(legBuffer)
                    totalBodyBytesSent += Int64(legBuffer.count)
                    legBuffer.removeAll(keepingCapacity: true)
                } catch {
                    candidate.cacheCollector?.cancel()
                    sink.close()
                    throw HLSRangeStreamError.responseAlreadyStarted(error)
                }
            }
            guard HLSMidStreamResumePolicy.canResumeMidStream(
                didStartResponse: true, totalBodyBytesSent: totalBodyBytesSent, expectedLength: candidate.range.length,
                transform: candidate.transform, didApplyTransform: candidate.didApplyTransform,
                resumeCount: resumeCount, elapsedSinceStart: CACurrentMediaTime() - overallStart,
                hasAlternateSource: continuationURLs.count > 1, isLocalConnectionError: false, error: legErr),
                let nextRange = HLSMidStreamResumePolicy.remainingRange(
                    originalRange: candidate.range, sentBytes: totalBodyBytesSent)
            else {
                candidate.cacheCollector?.cancel()
                sink.close()
                throw HLSRangeStreamError.responseAlreadyStarted(legErr)
            }
            if (legErr as? HLSBridgeRemoteFailure)?.isPolicyExclusion != true { stalledURLs.append(currentURL) }
            resumeCount += 1
            activeIndex = (activeIndex + 1) % continuationURLs.count
            activeRemaining = nextRange
        }

        let keptConnectionAlive = !closesConnection && totalBodyBytesSent == candidate.range.length
        if !keptConnectionAlive { sink.close() }
        return StreamResult(
            cachePayload: try candidate.cacheCollector?.finish(),
            keptConnectionAlive: keptConnectionAlive,
            bytesReceived: Int(clamping: totalBodyBytesSent),
            responderURL: lastResponderURL,
            finalSourceURL: continuationURLs[activeIndex],
            resumedCount: resumeCount,
            stalledURLs: stalledURLs,
            finalLegBytes: lastLegBytes)
    }

    /// Head-first bounded parallel multi-chunk Range downloader with strict ordered progressive
    /// delivery onto the local loopback connection. Spreads sub-ranges across distinct CDN URLs,
    /// retries stalled/failed pieces transparently, applies optional in-place `tfdt` normalization
    /// on piece 0, and assembles the full raw segment in `VideoRangeStreamCacheCollector`.
    nonisolated static func streamParallel(
        range: HTTPByteRange, plan: HLSParallelChunkPlan, from urls: [URL], headers: [String: String],
        responseHeader: Data, connection: NWConnection, cacheLimit: Int64,
        transform: HLSMediaSegmentTransform? = nil, closesConnection: Bool = true,
        transferSnapshot: HLSPlaybackTransferSnapshot = .startupDefault,
        environment: PlaybackEnvironment = .current,
        paceMeter: HLSTransferPaceMeter = .shared,
        onFirstByteReceived: (@Sendable (URL, Int, Double, CFTimeInterval) -> Void)? = nil,
        onFirstChunkSent: (@Sendable (Int) async -> Void)? = nil) async throws -> StreamResult {
        try await streamParallel(
            range: range, plan: plan, from: urls, headers: headers, responseHeader: responseHeader,
            sink: NWConnectionRangeSink(connection: connection), cacheLimit: cacheLimit,
            transform: transform, closesConnection: closesConnection, transferSnapshot: transferSnapshot,
            environment: environment, paceMeter: paceMeter, transport: HLSRemoteRangeSystemTransport.shared,
            onFirstByteReceived: onFirstByteReceived, onFirstChunkSent: onFirstChunkSent)
    }

    nonisolated static func streamParallel(
        range: HTTPByteRange, plan: HLSParallelChunkPlan, from urls: [URL], headers: [String: String],
        responseHeader: Data, sink: any HLSRangeOutputSink, cacheLimit: Int64,
        transform: HLSMediaSegmentTransform? = nil, closesConnection: Bool = true,
        transferSnapshot: HLSPlaybackTransferSnapshot = .startupDefault,
        environment: PlaybackEnvironment = .current,
        paceMeter: HLSTransferPaceMeter = .shared,
        transport: any HLSRemoteRangeTransport = HLSRemoteRangeSystemTransport.shared,
        stallCheckIntervalNanoseconds: UInt64 = 200_000_000,
        stallTimeoutOverrideSeconds: TimeInterval? = nil,
        onFirstByteReceived: (@Sendable (URL, Int, Double, CFTimeInterval) -> Void)? = nil,
        onFirstChunkSent: (@Sendable (Int) async -> Void)? = nil) async throws -> StreamResult {
        let allURLs = urls.removingDuplicates()
        guard let primaryURL = allURLs.first, !plan.pieces.isEmpty else {
            throw PlayerEngineError.unsupportedMedia
        }

        struct CompletedPiece: Sendable {
            let index: Int
            let data: Data
            let sourceURL: URL
            let stalledURLs: [URL]
            let retries: Int
        }

        let pieces = plan.pieces
        let maxConcurrency = max(1, min(plan.maxConcurrency, pieces.count))
        let cacheCollector = VideoRangeStreamCacheCollector(range: range, cacheLimit: cacheLimit)

        var didStartResponse = false
        var didApplyTransform = false
        var totalBodyBytesSent: Int64 = 0
        var nextToEmit = 0
        var completedByIndex: [Int: Data] = [:]
        var allStalledURLs: [URL] = []
        var totalRetries = 0
        var lastWinnerURL = primaryURL
        var lastLegBytes: Int64 = 0

        do {
            try await withThrowingTaskGroup(of: CompletedPiece.self) { group in
                var nextToSchedule = 0
                func scheduleNext() {
                    guard nextToSchedule < pieces.count else { return }
                    let pieceIndex = nextToSchedule
                    let pieceRange = pieces[pieceIndex]
                    nextToSchedule += 1
                    group.addTask(priority: .userInitiated) {
                        let fetched = try await fetchSingleParallelPiece(
                            pieceIndex: pieceIndex, pieceRange: pieceRange, allURLs: allURLs, headers: headers,
                            transferSnapshot: transferSnapshot, environment: environment, paceMeter: paceMeter,
                            transport: transport, stallCheckIntervalNanoseconds: stallCheckIntervalNanoseconds,
                            stallTimeoutOverrideSeconds: stallTimeoutOverrideSeconds,
                            onFirstByteReceived: pieceIndex == 0 ? onFirstByteReceived : nil)
                        return CompletedPiece(
                            index: pieceIndex, data: fetched.data, sourceURL: fetched.sourceURL,
                            stalledURLs: fetched.stalledURLs, retries: fetched.retries)
                    }
                }

                for _ in 0..<maxConcurrency {
                    scheduleNext()
                }

                while let completed = try await group.next() {
                    try Task.checkCancellation()
                    completedByIndex[completed.index] = completed.data
                    allStalledURLs.append(contentsOf: completed.stalledURLs)
                    totalRetries += completed.retries
                    lastWinnerURL = completed.sourceURL
                    lastLegBytes = Int64(completed.data.count)

                    while let readyRawData = completedByIndex.removeValue(forKey: nextToEmit) {
                        let outboundData: Data
                        if nextToEmit == 0, let transform {
                            guard let normalized = resolveOutboundChunk(
                                readyRawData, transform: transform, didApplyTransform: &didApplyTransform,
                                allowIncomplete: true)
                            else {
                                throw HLSBridgeRemoteFailure.emptyResponse(url: completed.sourceURL, range: range)
                            }
                            outboundData = normalized
                        } else {
                            outboundData = readyRawData
                        }
                        if !didStartResponse {
                            try await writeToSink(responseHeader, sink: sink)
                            didStartResponse = true
                        }
                        try await writeToSink(outboundData, sink: sink)
                        try cacheCollector?.append(readyRawData)
                        totalBodyBytesSent += Int64(outboundData.count)
                        if nextToEmit == 0 {
                            await onFirstChunkSent?(outboundData.count)
                        }
                        nextToEmit += 1
                    }

                    // Keep sliding window fed while avoiding unbounded out-of-order RAM buffering.
                    while nextToSchedule < pieces.count && completedByIndex.count < maxConcurrency {
                        let inFlight = nextToSchedule - nextToEmit - completedByIndex.count
                        guard inFlight < maxConcurrency else { break }
                        scheduleNext()
                    }
                }
            }
        } catch let localError as HLSRangeLocalConnectionError {
            cacheCollector?.cancel()
            sink.close()
            throw HLSRangeStreamError.responseAlreadyStarted(localError.underlying)
        } catch {
            cacheCollector?.cancel()
            if didStartResponse {
                sink.close()
                throw HLSRangeStreamError.responseAlreadyStarted(error)
            }
            throw error
        }

        guard totalBodyBytesSent == range.length else {
            cacheCollector?.cancel()
            sink.close()
            throw HLSRangeStreamError.responseAlreadyStarted(
                HLSBridgeRemoteFailure.truncatedResponse(
                    url: lastWinnerURL, range: range, receivedBytes: totalBodyBytesSent))
        }

        let keptConnectionAlive = !closesConnection && totalBodyBytesSent == range.length
        if !keptConnectionAlive { sink.close() }
        return StreamResult(
            cachePayload: try cacheCollector?.finish(),
            keptConnectionAlive: keptConnectionAlive,
            bytesReceived: Int(clamping: totalBodyBytesSent),
            finalSourceURL: lastWinnerURL,
            resumedCount: totalRetries,
            stalledURLs: allStalledURLs,
            finalLegBytes: lastLegBytes)
    }

    private nonisolated static func fetchSingleParallelPiece(
        pieceIndex: Int, pieceRange: HTTPByteRange, allURLs: [URL], headers: [String: String],
        transferSnapshot: HLSPlaybackTransferSnapshot, environment: PlaybackEnvironment,
        paceMeter: HLSTransferPaceMeter, transport: any HLSRemoteRangeTransport,
        stallCheckIntervalNanoseconds: UInt64, stallTimeoutOverrideSeconds: TimeInterval?,
        onFirstByteReceived: (@Sendable (URL, Int, Double, CFTimeInterval) -> Void)?
    ) async throws -> (data: Data, sourceURL: URL, stalledURLs: [URL], retries: Int) {
        let allURLs=allURLs.filter{SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL($0)}
        guard !allURLs.isEmpty else { throw HLSBridgeRemoteFailure.excludedMCDN() }
        let maxAttempts = 3
        var stalledURLs: [URL] = []
        var lastError: Error?

        for attempt in 0..<maxAttempts {
            try Task.checkCancellation()
            let urlIndex = (pieceIndex + attempt) % allURLs.count
            let currentURL = allURLs[urlIndex]
            let legStart = CACurrentMediaTime()
            let request = makeRangeRequest(url: currentURL, range: pieceRange, headers: headers)
            let legStream = transport.start(request: request)
            let watchdogState = LegWatchdogState(startedAt: legStart)
            let stallTimeout = stallTimeoutOverrideSeconds
                ?? paceMeter.midStreamStallTimeoutSeconds(
                    rangeLength: pieceRange.length, hasAlternateSource: allURLs.count > 1,
                    snapshot: transferSnapshot, environment: environment)

            let watchdogTask = Task(priority: .utility) {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: stallCheckIntervalNanoseconds)
                    if Task.isCancelled { return }
                    if CACurrentMediaTime() - watchdogState.snapshot().lastActivityAt >= stallTimeout {
                        if watchdogState.triggerIfUnset(.stall(stallTimeout)) {
                            legStream.cancel()
                        }
                        return
                    }
                }
            }

            let attemptResult: Result<Data, Error> = await {
                defer {
                    watchdogTask.cancel()
                    legStream.cancel()
                }
                do {
                    let response: URLResponse
                    do {
                        response = try await legStream.response()
                    } catch let error as URLError {
                        if let trigger = watchdogState.currentTrigger() {
                            throw watchdogFailure(trigger, url: currentURL, range: pieceRange)
                        }
                        throw HLSBridgeRemoteFailure.urlSession(error, url: currentURL, range: pieceRange)
                    }
                    try HLSRemoteRangeResponseValidator.validate(response, requestedRange: pieceRange, url: currentURL)
                    watchdogState.recordBytes(0, at: CACurrentMediaTime())

                    var buffer = Data()
                    buffer.reserveCapacity(Int(pieceRange.length))
                    var didNotifyFirstByte = false

                    for try await rawData in legStream.chunks {
                        try Task.checkCancellation()
                        guard !rawData.isEmpty else { continue }
                        let remaining = Int(pieceRange.length) - buffer.count
                        if remaining <= 0 { break }
                        let slice = rawData.count > remaining ? Data(rawData.prefix(remaining)) : rawData
                        let now = CACurrentMediaTime()
                        watchdogState.recordBytes(slice.count, at: now)
                        if !didNotifyFirstByte {
                            didNotifyFirstByte = true
                            onFirstByteReceived?(currentURL, slice.count, max((now - legStart) * 1_000, 0), now)
                        }
                        buffer.append(slice)
                    }

                    if let trigger = watchdogState.currentTrigger() {
                        throw watchdogFailure(trigger, url: currentURL, range: pieceRange)
                    }
                    guard Int64(buffer.count) == pieceRange.length else {
                        throw HLSBridgeRemoteFailure.truncatedResponse(
                            url: currentURL, range: pieceRange, receivedBytes: Int64(buffer.count))
                    }
                    return .success(buffer)
                } catch {
                    if let trigger = watchdogState.currentTrigger() {
                        return .failure(watchdogFailure(trigger, url: currentURL, range: pieceRange))
                    }
                    return .failure(error)
                }
            }()

            switch attemptResult {
            case .success(let data):
                let elapsedMs = max((CACurrentMediaTime() - legStart) * 1_000, 0)
                paceMeter.recordTransfer(bytes: Int64(data.count), elapsedMilliseconds: elapsedMs)
                return (data, currentURL, stalledURLs, attempt)
            case .failure(let error):
                if error is CancellationError { throw error }
                if let urlError = error as? URLError, urlError.code == .cancelled { throw error }
                if (error as? HLSBridgeRemoteFailure)?.isPolicyExclusion == true {
                    guard allURLs.count>1 else { throw error }
                } else { stalledURLs.append(currentURL) }
                lastError = error
                if attempt + 1 < maxAttempts {
                    let switched = allURLs.count > 1
                    let delay = HLSMidStreamResumePolicy.retryDelayNanoseconds(
                        resumeAttempt: attempt + 1, switchedSource: switched)
                    if delay > 0 {
                        try await Task.sleep(nanoseconds: delay)
                    }
                }
            }
        }
        throw lastError ?? PlayerEngineError.unsupportedMedia
    }
}

nonisolated private final class HLSRemoteRangePreparedCandidate: @unchecked Sendable {
    let sourceURL: URL
    let responderURL: URL?
    let sourceIndex: Int
    let startedAt: CFTimeInterval
    let task: URLSessionDataTask
    let handler: HLSRemoteRangeStreamHandler
    let cacheCollector: VideoRangeStreamCacheCollector?
    let range: HTTPByteRange
    private(set) var startupChunkSize: Int
    private(set) var transform: HLSMediaSegmentTransform?
    private(set) var firstChunkElapsedMilliseconds: Double = 0
    private(set) var firstOutboundChunk = Data()
    private(set) var receivedByteCount = 0
    private(set) var firstByteCount = 0
    private(set) var firstByteElapsedMilliseconds: Double = 0
    private(set) var firstByteAt: CFTimeInterval = 0
    var finishedByteCount = 0
    private var iterator: AsyncThrowingStream<Data, Error>.Iterator
    var didApplyTransform = false
    var finishedPayload: VideoRangeStreamCachePayload?
    var keptConnectionAlive = false
    var responderHost: String? { responderURL?.host ?? sourceURL.host }
    var finalSourceURL: URL?
    var resumedCount = 0
    var stalledURLs: [URL] = []
    var finalLegBytes: Int64 = 0
    init(sourceURL: URL, responderURL: URL?, sourceIndex: Int, task: URLSessionDataTask,
        handler: HLSRemoteRangeStreamHandler,
        cacheCollector: VideoRangeStreamCacheCollector?, range: HTTPByteRange, startupChunkSize: Int = 32 * 1024,
        transform: HLSMediaSegmentTransform? = nil, startedAt: CFTimeInterval) {
        self.sourceURL = sourceURL
        self.responderURL = responderURL
        self.sourceIndex = sourceIndex
        self.startedAt = startedAt
        self.task = task
        self.handler = handler
        self.cacheCollector = cacheCollector
        self.range = range
        self.startupChunkSize = HLSRemoteRangeStreamer.clampedStartupChunkSize(startupChunkSize)
        self.transform = transform
        self.iterator = handler.chunks.makeAsyncIterator()
    }
    func prepareFirstChunk(startupChunkSize: Int, transform: HLSMediaSegmentTransform?, startedAt: CFTimeInterval)
        async throws {
        self.startupChunkSize = HLSRemoteRangeStreamer.clampedStartupChunkSize(startupChunkSize)
        self.transform = transform
        var chunk = Data()
        chunk.reserveCapacity(self.startupChunkSize)
        var didNotifyFirstByte = false
        let task = self.task
        try await withTaskCancellationHandler {
            while let data = try await iterator.next() {
                try Task.checkCancellation()
                if !data.isEmpty {
                    receivedByteCount += data.count
                    if !didNotifyFirstByte {
                        didNotifyFirstByte = true
                        firstByteCount = data.count
                        firstByteAt = CACurrentMediaTime()
                        firstByteElapsedMilliseconds = max((firstByteAt - startedAt) * 1_000, 0)
                    }
                }
                try cacheCollector?.append(data)
                chunk.append(data)
                guard chunk.count >= self.startupChunkSize, let outbound = HLSRemoteRangeStreamer.resolveOutboundChunk(
                        chunk, transform: transform, didApplyTransform: &didApplyTransform, allowIncomplete: false)
                else { continue }
                firstOutboundChunk = outbound
                firstChunkElapsedMilliseconds = SharedRelayMetrics.elapsedMilliseconds(since: startedAt)
                return
            }
            guard !chunk.isEmpty, let outbound = HLSRemoteRangeStreamer.resolveOutboundChunk(
                    chunk, transform: transform, didApplyTransform: &didApplyTransform, allowIncomplete: true)
            else { throw HLSBridgeRemoteFailure.emptyResponse(url: sourceURL, range: range) }
            firstOutboundChunk = outbound
            firstChunkElapsedMilliseconds = SharedRelayMetrics.elapsedMilliseconds(since: startedAt)
        } onCancel: {
            task.cancel()
        }
    }
    func nextChunk() async throws -> Data? {
        let task = self.task
        let data = try await withTaskCancellationHandler {
            try await iterator.next()
        } onCancel: {
            task.cancel()
        }
        receivedByteCount += data?.count ?? 0
        return data
    }
    deinit {
        task.cancel()
        HLSRemoteRangeStreamingSession.shared.finish(task: task)
        cacheCollector?.cancel()
    }
}

nonisolated enum PlaybackRangeStreamingSessionCoordinator {
    static func refreshForNetworkPathChange() {
        HLSRemoteRangeStreamingSession.shared.refreshForNetworkPathChange()
        HLSTransferPaceMeter.shared.reset()
        HLSRequestPriorityScheduler.shared.updateConfiguration(.forEnvironment(.current))
    }
}

nonisolated final class HLSRemoteRangeStreamingSession: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = HLSRemoteRangeStreamingSession()
    private let lock = NSLock()
    private let delegateQueue: OperationQueue
    private var session: URLSession!
    private var handlers: [ObjectIdentifier: HLSRemoteRangeStreamHandler] = [:]
    private override init() {
        delegateQueue = OperationQueue()
        // Serialize URLSession delegate delivery, not the transfers themselves.
        delegateQueue.maxConcurrentOperationCount = 1
        delegateQueue.qualityOfService = .userInitiated
        super.init()
        session = URLSession(configuration: SharedPlaybackTransport.makePlaybackStreamingConfiguration(), delegate: self,
            delegateQueue: delegateQueue)
    }
    func start(request: URLRequest,maximumParkedBytes:Int?=nil) -> (task: URLSessionDataTask, handler: HLSRemoteRangeStreamHandler) {
        lock.lock()
        let task = session!.dataTask(with: request)
        let authorization=ReferenceStandbyNetworkAuthorization.current
        let handler = HLSRemoteRangeStreamHandler(task:task,maximumParkedBytes:maximumParkedBytes,authorization:authorization)
        if let url=request.url,!SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL(url) {
            lock.unlock()
            handler.complete(error:HLSBridgeRemoteFailure.excludedMCDN())
            task.cancel()
            return (task,handler)
        }
        handlers[ObjectIdentifier(task)] = handler
        lock.unlock()
        guard authorization?() != false else{
            lock.withLock {handlers.removeValue(forKey:ObjectIdentifier(task))}
            handler.complete(error:CancellationError());task.cancel()
            return (task,handler)
        }
        task.resume()
        return (task, handler)
    }
    func finish(task: URLSessionTask) {
        lock.lock()
        let removed = handlers.removeValue(forKey: ObjectIdentifier(task))
        lock.unlock()
        removed?.cancelStream()
    }
    func refreshForNetworkPathChange() {
        lock.lock()
        let oldSession = session!
        session = URLSession(configuration: SharedPlaybackTransport.makePlaybackStreamingConfiguration(), delegate: self,
            delegateQueue: delegateQueue)
        lock.unlock()
        oldSession.finishTasksAndInvalidate()
    }
    nonisolated func invalidateForNetworkTransition() {
        lock.lock()
        let oldSession = session!
        let oldHandlers = Array(handlers.values)
        handlers.removeAll(keepingCapacity: false)
        session = URLSession(configuration: SharedPlaybackTransport.makePlaybackStreamingConfiguration(), delegate: self,
            delegateQueue: delegateQueue)
        lock.unlock()
        let transitionError = URLError(.networkConnectionLost)
        for handler in oldHandlers {
            handler.complete(error: transitionError)
        }
        oldSession.invalidateAndCancel()
    }
    func urlSession(_:URLSession,task:URLSessionTask,willPerformHTTPRedirection response:HTTPURLResponse,
        newRequest request:URLRequest,completionHandler:@escaping @Sendable(URLRequest?)->Void) {
        if handler(for:task)?.allowsRequest==false {
            let rejected=lock.withLock{handlers.removeValue(forKey:ObjectIdentifier(task))}
            rejected?.complete(error:CancellationError());completionHandler(nil);task.cancel();return
        }
        guard let url=request.url else { completionHandler(nil);return }
        let origin = task.originalRequest?.url ?? response.url ?? url
        let mcdnRejected = !SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL(url)
        let redirectRejected = !SharedMediaProbeRedirectFence.permitsRedirect(original: origin, target: url)
        if mcdnRejected || redirectRejected {
            lock.lock()
            let rejected=handlers.removeValue(forKey:ObjectIdentifier(task))
            lock.unlock()
            // The exact policy result wins before URLSession can deliver a 302
            // or an ordinary cancelled error to the range caller.
            let failure: HLSBridgeRemoteFailure = mcdnRejected
                ? .excludedMCDN(statusCode: response.statusCode)
                : .httpStatus(response.statusCode, url: url, range: nil)
            rejected?.complete(error: failure)
            completionHandler(nil)
            task.cancel()
            return
        }
        var sanitized = request
        sanitized.httpShouldHandleCookies = false
        sanitized.setValue(nil, forHTTPHeaderField: "Cookie")
        sanitized.setValue(nil, forHTTPHeaderField: "Authorization")
        sanitized.setValue(nil, forHTTPHeaderField: "Proxy-Authorization")
        completionHandler(sanitized)
    }
    func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let handler = handler(for: dataTask) else {
            completionHandler(.cancel)
            return }
        guard handler.allowsRequest else{
            lock.withLock{handlers.removeValue(forKey:ObjectIdentifier(dataTask))}
            handler.cancelStream();completionHandler(.cancel);return
        }
        handler.receive(response: response)
        completionHandler(.allow)
    }
    func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let handler=handler(for:dataTask) else{return}
        guard handler.allowsRequest else{
            lock.withLock{handlers.removeValue(forKey:ObjectIdentifier(dataTask))}
            handler.cancelStream();return
        }
        handler.receive(data:data)
    }
    func urlSession(_: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let removed = handlers.removeValue(forKey: ObjectIdentifier(task))
        lock.unlock()
        if let removed {
            if removed.allowsRequest{removed.complete(error:error)}else{removed.cancelStream()}
        }
    }
    private func handler(for task: URLSessionTask) -> HLSRemoteRangeStreamHandler? {
        lock.lock()
        defer { lock.unlock() }
        return handlers[ObjectIdentifier(task)]
    }
}

nonisolated final class HLSRemoteRangeStreamHandler: @unchecked Sendable {
    private static let highWaterMarkBytes = 2 * 1024 * 1024
    private static let lowWaterMarkBytes = 512 * 1024
    private static let coalesceTargetBytes = 128 * 1024
    private let lock = NSLock()
    private weak var dataTask: URLSessionDataTask?
    private var responseContinuation: CheckedContinuation<URLResponse, Error>?
    private var responseResult: Result<URLResponse, Error>?
    private var cachedChunks: AsyncThrowingStream<Data, Error>?
    private var bufferedChunks: [Data] = []
    private var bufferHeadIndex = 0
    private var queuedBytes = 0
    private var desiredSuspended = false
    private var appliedSuspended = false
    private var isAdjustingSuspension = false
    private var isFinished = false
    private var terminalError: Error?
    private var consumerContinuation: CheckedContinuation<Data?, Error>?
    // Count all parked bytes, including the prefix already consumed by a lease.
    // A racing oversized delegate chunk is discarded, not retained.
    private var maximumParkedBytes:Int?
    private var parkedBytes=0
    private var parkedLimitFailed=false
    private var observedNoRedirectsValue: Bool?
    var observedNoRedirects: Bool? {
        lock.lock()
        defer { lock.unlock() }
        return observedNoRedirectsValue
    }
    func recordObservedNoRedirects(_ value: Bool) {
        lock.lock()
        if observedNoRedirectsValue == nil { observedNoRedirectsValue = value }
        lock.unlock()
    }
    var didExceedParkedLimit: Bool {
        lock.lock()
        defer { lock.unlock() }
        return parkedLimitFailed
    }
    private let authorization:(@Sendable()->Bool)?
    var allowsRequest:Bool {authorization?() != false}
    init(task:URLSessionDataTask,maximumParkedBytes:Int?=nil,authorization:(@Sendable()->Bool)?=nil) {
        self.dataTask=task;self.maximumParkedBytes=maximumParkedBytes;self.authorization=authorization
    }
    func releaseParkedLimit()->Bool {
        lock.lock()
        guard maximumParkedBytes != nil,!parkedLimitFailed,terminalError==nil else{lock.unlock();return false}
        maximumParkedBytes=nil
        let resume=desiredSuspended && !isFinished && queuedBytes<=Self.lowWaterMarkBytes
        if resume{desiredSuspended=false}
        lock.unlock()
        if resume{syncTaskSuspensionIfNeeded()}
        return true
    }
    var chunks: AsyncThrowingStream<Data, Error> {
        lock.lock()
        defer { lock.unlock() }
        if let cachedChunks { return cachedChunks }
        let stream = AsyncThrowingStream<Data, Error> { [weak self] in
            guard let self else { return nil }
            return try await self.consumeNextChunk()
        }
        cachedChunks = stream
        return stream
    }
    func response() async throws -> URLResponse {
        guard allowsRequest else{cancelStream();throw CancellationError()}
        let result:URLResponse=try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if let responseResult {
                    lock.unlock()
                    continuation.resume(with: responseResult)
                    return }
                responseContinuation = continuation
                lock.unlock()
            }
        } onCancel: {
            self.cancelStream()
        }
        guard allowsRequest else{cancelStream();throw CancellationError()}
        return result
    }
    func receive(response: URLResponse) {
        guard allowsRequest else{cancelStream();return}
        completeResponse(.success(response))
    }
    func receive(data: Data) {
        guard allowsRequest else{cancelStream();return}
        guard !data.isEmpty else { return }
        var continuationToResume: CheckedContinuation<Data?, Error>?
        var shouldSyncSuspension = false
        lock.lock()
        if isFinished {
            lock.unlock()
            return
        }
        if let limit=maximumParkedBytes {
            guard data.count<=limit-parkedBytes else{
                parkedLimitFailed=true;lock.unlock();cancelStream();return
            }
            parkedBytes+=data.count
            // Suspend early (16 KiB) to preserve generous headroom for in-flight HTTP/2 delegate delivery.
            if !desiredSuspended,parkedBytes>=min(max(1,limit/2),16*1024){
                desiredSuspended=true;shouldSyncSuspension=true
            }
        }
        if let consumer = consumerContinuation {
            consumerContinuation = nil
            continuationToResume = consumer
        } else {
            bufferedChunks.append(data)
            queuedBytes += data.count
            if !desiredSuspended, queuedBytes >= Self.highWaterMarkBytes {
                desiredSuspended = true
                shouldSyncSuspension = true
            }
        }
        lock.unlock()
        if shouldSyncSuspension {
            syncTaskSuspensionIfNeeded()
        }
        if allowsRequest {continuationToResume?.resume(returning:data)}
        else{continuationToResume?.resume(throwing:CancellationError());cancelStream()}
    }
    func complete(error: Error?) {
        guard allowsRequest else{cancelStream();return}
        if let error {
            completeResponse(.failure(error))
        } else {
            completeResponse(.failure(PlayerEngineError.unsupportedMedia))
        }
        var consumerToResume: CheckedContinuation<Data?, Error>?
        var shouldSyncSuspension = false
        lock.lock()
        if desiredSuspended || appliedSuspended {
            desiredSuspended = false
            shouldSyncSuspension = true
        }
        if !isFinished {
            isFinished = true
            terminalError = error
            consumerToResume = consumerContinuation
            consumerContinuation = nil
        }
        lock.unlock()
        if shouldSyncSuspension {
            syncTaskSuspensionIfNeeded()
        }
        if let consumerToResume {
            if let error {
                consumerToResume.resume(throwing: error)
            } else {
                consumerToResume.resume(returning: nil)
            }
        }
    }
    private func consumeNextChunk() async throws -> Data? {
        guard allowsRequest else{cancelStream();throw CancellationError()}
        let result:Data?=try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                var immediateResult: Result<Data?, Error>?
                var shouldSyncSuspension = false
                lock.lock()
                if bufferHeadIndex < bufferedChunks.count {
                    let availableCount = bufferedChunks.count - bufferHeadIndex
                    let chunk: Data
                    if availableCount == 1 || bufferedChunks[bufferHeadIndex].count >= Self.coalesceTargetBytes {
                        chunk = bufferedChunks[bufferHeadIndex]
                        bufferedChunks[bufferHeadIndex] = Data()
                        bufferHeadIndex += 1
                    } else {
                        var drainEndIndex = bufferHeadIndex
                        var coalescedBytes = 0
                        while drainEndIndex < bufferedChunks.count {
                            let nextCount = bufferedChunks[drainEndIndex].count
                            if coalescedBytes > 0 && coalescedBytes + nextCount > Self.coalesceTargetBytes {
                                break
                            }
                            coalescedBytes += nextCount
                            drainEndIndex += 1
                            if coalescedBytes >= Self.coalesceTargetBytes {
                                break
                            }
                        }
                        if drainEndIndex - bufferHeadIndex == 1 {
                            chunk = bufferedChunks[bufferHeadIndex]
                            bufferedChunks[bufferHeadIndex] = Data()
                            bufferHeadIndex += 1
                        } else {
                            var merged = Data()
                            merged.reserveCapacity(coalescedBytes)
                            for idx in bufferHeadIndex..<drainEndIndex {
                                merged.append(bufferedChunks[idx])
                                bufferedChunks[idx] = Data()
                            }
                            bufferHeadIndex = drainEndIndex
                            chunk = merged
                        }
                    }
                    if bufferHeadIndex >= bufferedChunks.count {
                        bufferedChunks.removeAll(keepingCapacity: true)
                        bufferHeadIndex = 0
                    } else if bufferHeadIndex >= 32, bufferHeadIndex * 2 >= bufferedChunks.count {
                        bufferedChunks.removeFirst(bufferHeadIndex)
                        bufferHeadIndex = 0
                    }
                    queuedBytes = max(0, queuedBytes - chunk.count)
                    if desiredSuspended, maximumParkedBytes==nil, !isFinished, queuedBytes <= Self.lowWaterMarkBytes {
                        desiredSuspended = false
                        shouldSyncSuspension = true
                    }
                    immediateResult = .success(chunk)
                } else if isFinished {
                    if let terminalError {
                        immediateResult = .failure(terminalError)
                    } else {
                        immediateResult = .success(nil)
                    }
                } else if consumerContinuation != nil {
                    immediateResult = .failure(CancellationError())
                } else {
                    consumerContinuation = continuation
                }
                lock.unlock()
                if shouldSyncSuspension {
                    syncTaskSuspensionIfNeeded()
                }
                if let immediateResult {
                    continuation.resume(with: immediateResult)
                }
            }
        } onCancel: {
            self.cancelStream()
        }
        guard allowsRequest else{cancelStream();throw CancellationError()}
        return result
    }
    func cancelStream() {
        completeResponse(.failure(CancellationError()))
        var consumerToResume: CheckedContinuation<Data?, Error>?
        var taskToCancel: URLSessionDataTask?
        var shouldSyncSuspension = false
        lock.lock()
        if !isFinished {
            isFinished = true
            terminalError = CancellationError()
        }
        bufferedChunks.removeAll(keepingCapacity: false)
        bufferHeadIndex = 0
        queuedBytes = 0
        if desiredSuspended || appliedSuspended {
            desiredSuspended = false
            shouldSyncSuspension = true
        }
        consumerToResume = consumerContinuation
        consumerContinuation = nil
        taskToCancel = dataTask
        lock.unlock()
        if shouldSyncSuspension {
            syncTaskSuspensionIfNeeded()
        }
        taskToCancel?.cancel()
        consumerToResume?.resume(throwing: CancellationError())
    }
    private func syncTaskSuspensionIfNeeded() {
        while true {
            var transition: (task: URLSessionDataTask, suspend: Bool)?
            lock.lock()
            if isAdjustingSuspension {
                lock.unlock()
                return
            }
            if desiredSuspended != appliedSuspended, let task = dataTask {
                isAdjustingSuspension = true
                let nextSuspended = desiredSuspended
                appliedSuspended = nextSuspended
                transition = (task, nextSuspended)
            } else {
                lock.unlock()
                return
            }
            lock.unlock()
            if let transition {
                if transition.suspend {
                    transition.task.suspend()
                } else {
                    if allowsRequest{transition.task.resume()}else{transition.task.cancel()}
                }
            }
            lock.lock()
            isAdjustingSuspension = false
            let needsAnotherPass = desiredSuspended != appliedSuspended && dataTask != nil
            lock.unlock()
            if !needsAnotherPass { return }
        }
    }
    private func completeResponse(_ result: Result<URLResponse, Error>) {
        lock.lock()
        guard responseResult == nil else {
            lock.unlock()
            return }
        responseResult = result
        let continuation = responseContinuation
        responseContinuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}

enum VideoRangeStreamCachePayload: Sendable {
    case data(Data)
    case file(URL)
    nonisolated var byteCount: Int {
        switch self {
        case .data(let data): data.count
        case .file(let url): (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        }
    }
    nonisolated func loadData() throws -> Data {
        switch self {
        case .data(let data): data
        case .file(let url): try Data(contentsOf: url, options: .mappedIfSafe)
        }
    }
    nonisolated func cleanup() {
        if case .file(let url) = self { try? FileManager.default.removeItem(at: url) }
    }
}

nonisolated final class VideoRangeStreamCacheCollector: HLSRangeCacheCollecting, @unchecked Sendable {
    private let fileURL: URL?
    private var data: Data?
    private var handle: FileHandle?
    private var isFinished = false
    init?(range: HTTPByteRange, cacheLimit: Int64) {
        guard range.length <= cacheLimit else { return nil }
        if range.length > 1_500_000 {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
                "cc.bili.hls-stream-cache", isDirectory: true)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let candidateURL = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("tmp")
            FileManager.default.createFile(atPath: candidateURL.path, contents: nil)
            if let handle = try? FileHandle(forWritingTo: candidateURL) {
                self.fileURL = candidateURL
                self.handle = handle
                self.data = nil
            } else {
                self.fileURL = nil
                self.handle = nil
                self.data = Data()
            }
        } else {
            self.fileURL = nil
            self.handle = nil
            var buffer = Data()
            buffer.reserveCapacity(Int(range.length))
            self.data = buffer
        }
    }
    func append(_ chunk: Data) throws {
        if let handle { try handle.write(contentsOf: chunk) } else { data?.append(chunk) }
    }
    func finish() throws -> VideoRangeStreamCachePayload? {
        guard !isFinished else { return nil }
        isFinished = true
        if let handle {
            try handle.close()
            self.handle = nil
        }
        return fileURL.map { .file($0) } ?? data.map { .data($0) }
    }
    func cancel() {
        guard !isFinished else { return }
        isFinished = true
        try? handle?.close()
        handle = nil
        if let fileURL { try? FileManager.default.removeItem(at: fileURL) }
        data = nil
    }
    deinit { cancel() }
}

enum VideoRangeStreamCacheMaintenance {
    @discardableResult
    nonisolated static func cleanupOrphanedFiles(olderThan maxAge: TimeInterval = 3600) -> Int {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "cc.bili.hls-stream-cache", isDirectory: true)
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .creationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        let cutoff = Date().addingTimeInterval(-max(maxAge, 0))
        var removedCount = 0
        for fileURL in urls where fileURL.pathExtension == "tmp" {
            let values = try? fileURL.resourceValues(
                forKeys: [.contentModificationDateKey, .creationDateKey, .isRegularFileKey])
            guard values?.isRegularFile != false else { continue }
            let fileDate = values?.contentModificationDate ?? values?.creationDate ?? .distantPast
            guard fileDate < cutoff else { continue }
            if (try? fm.removeItem(at: fileURL)) != nil {
                removedCount += 1
            }
        }
        return removedCount
    }
}
