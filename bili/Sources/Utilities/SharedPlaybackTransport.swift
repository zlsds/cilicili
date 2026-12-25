import Foundation

nonisolated enum SharedPlaybackTransport {
    static let mobileUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1"
    static func makeEphemeralConfig(maxConnections: Int, waits: Bool = false,
        serviceType: NSURLRequest.NetworkServiceType, requestTimeout: TimeInterval, resourceTimeout: TimeInterval,
        headers: [String: String]? = nil) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpMaximumConnectionsPerHost = maxConnections
        config.waitsForConnectivity = waits
        config.networkServiceType = serviceType
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = resourceTimeout
        if let headers { config.httpAdditionalHeaders = headers }
        return config
    }
    static func makePlaybackStreamingConfiguration() -> URLSessionConfiguration {
        makeEphemeralConfig(maxConnections: 8, serviceType: .video, requestTimeout: 4, resourceTimeout: 180,
            headers: playbackHeaders(referer: "https://www.bilibili.com/", cookieHeader: nil))
    }
    static func playbackHeaders(referer: String, cookieHeader: String?) -> [String: String] {
        var headers = ["User-Agent": mobileUserAgent, "Referer": referer, "Accept": "*/*",
            "Accept-Language": "zh-CN,zh;q=0.9"]
        if let cookieHeader, !cookieHeader.isEmpty { headers["Cookie"] = cookieHeader }
        return headers
    }
}

nonisolated enum SharedHTTPIdentity {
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
}

import QuartzCore
import os

/// Common relay telemetry boundary. The existing mobile diagnostic store is preserved;
/// desktop logs structured event names and keeps potentially signed context private.
nonisolated enum SharedRelayMetrics {
    enum Kind:String{case network,mediaCache,manifestStage}
    static let logger=Logger(subsystem:"cc.bili",category:"PlayerMetrics")
    static func elapsedMilliseconds(since start:CFTimeInterval)->Double{(CACurrentMediaTime()-start)*1000}
    @MainActor static func record(_ kind:Kind,metricsID:String,message:String?=nil){
#if os(iOS)
        switch kind{
        case .network:PlayerMetricsLog.record(.network,metricsID:metricsID,message:message)
        case .mediaCache:PlayerMetricsLog.record(.mediaCache,metricsID:metricsID,message:message)
        case .manifestStage:PlayerMetricsLog.record(.manifestStage,metricsID:metricsID,message:message)
        }
#else
        logger.info("relay event=\(kind.rawValue, privacy:.public) id=\(metricsID, privacy:.private) message=\(message ?? "", privacy:.private)")
#endif
    }
}

nonisolated enum PendingTaskDeadline {
    static func finishes<Value: Sendable, Failure: Error>(_ task: Task<Value, Failure>, within nanoseconds: UInt64)
        async -> Bool {
        guard nanoseconds > 0 else { return false }
        let (stream, continuation) = AsyncStream.makeStream(of: Bool.self, bufferingPolicy: .bufferingOldest(1))
        let completionWaiter = Task {
            _ = await task.result
            guard !Task.isCancelled else { return }
            continuation.yield(true)
            continuation.finish()
        }
        let timeoutWaiter = Task {
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard !Task.isCancelled else { return }
            continuation.yield(false)
            continuation.finish()
        }
        var iterator = stream.makeAsyncIterator()
        let didFinish = await iterator.next() ?? false
        completionWaiter.cancel()
        timeoutWaiter.cancel()
        continuation.finish()
        return didFinish
    }
    static func value<Value: Sendable>(within nanoseconds: UInt64,
        operation: @escaping @Sendable () async throws -> Value) async throws -> Value? {
        guard nanoseconds > 0 else { return nil }
        let operationTask = Task { try await operation() }
        guard await finishes(operationTask, within: nanoseconds) else {
            operationTask.cancel()
            return nil
        }
        return try await operationTask.value
    }
}

nonisolated enum SharedRelayHostLabel {
    static func cdnHostLabel(_ host: String?) -> String {
        guard let host, !host.isEmpty else { return "unknown" }
        let firstLabel = host.lowercased().split(separator: ".").first.map(String.init) ?? "unknown"
        let safeLabel = firstLabel.filter { $0.isLetter || $0.isNumber || $0 == "-" }
        return safeLabel.isEmpty ? "unknown" : String(safeLabel.prefix(32))
    }
}

/// Shared bounded, strict Content-Range validation. Each platform supplies its own existing
/// request session lease; no response semantics or health attribution are platform-specific.
nonisolated enum SharedBoundedPrefixProbe {
    static func read(_ request:URLRequest,limit:Int,smallBareHostLimit:Int=0,session:URLSession) async throws -> (response:HTTPURLResponse,count:Int){
        try Task.checkCancellation()
        let (bytes, response) = try await session.bytes(for: request)
        let task = bytes.task
        defer { task.cancel() }
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        let expected: Int
        if http.statusCode == 206,
           let value = http.value(forHTTPHeaderField: "Content-Range")?.lowercased(),
           value.hasPrefix("bytes ") {
            let parts = value.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2 else { return (http, 0) }
            let bounds = parts[0].split(separator: "-", omittingEmptySubsequences: false)
            guard bounds.count == 2, bounds[0] == "0", let end = Int(bounds[1]),
                  end >= 0, end < limit else { return (http, 0) }
            expected = end + 1
            if parts[1] == "*" {
                guard expected == limit else { return (http, 0) }
            } else {
                guard let total = Int(parts[1]), total > end, expected == min(total, limit) else { return (http, 0) }
            }
            if http.expectedContentLength >= 0, http.expectedContentLength != Int64(expected) { return (http, 0) }
        } else if http.statusCode == 200, smallBareHostLimit > 0,
                  http.expectedContentLength > 0, http.expectedContentLength <= Int64(smallBareHostLimit) {
            expected = Int(http.expectedContentLength)
        } else { return (http, 0) }
        return try await withTaskCancellationHandler {
            var count = 0
            for try await _ in bytes {
                count += 1
                if count == expected { break }
                if count % 4096 == 0 { try Task.checkCancellation() }
            }
            try Task.checkCancellation()
            return (http, count == expected ? count : 0)
        } onCancel: { task.cancel() }
    }
}
