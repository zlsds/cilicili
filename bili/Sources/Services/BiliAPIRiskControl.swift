import Foundation

/// Per-`BiliAPIClient` HTTP 412/429 risk-control cooldown tracker.
/// Scopes cooldowns by `(accountScope, host, normalizedPath, sessionEpoch)` so switching accounts,
/// toggling guest mode, or rotating roles immediately invalidates stale penalties while preventing
/// stale in-flight 412/429 responses from poisoning the new session epoch.
/// Bootstrap/login/WBI endpoints (`/x/web-interface/nav`, `/x/web-interface/spi`, `/x/passport-login/*`)
/// are exempt so WBI signing refresh and account recovery can never be self-deadlocked.
nonisolated struct BiliAPIRiskControlDecision: Equatable, Sendable {
    let isCoolingDown: Bool
    let retryAfterSeconds: TimeInterval
    let reasonCode: Int
}

actor BiliAPIRiskControl {
    static let maxEntries = 128
    static let minCooldownSeconds: TimeInterval = 1
    static let defaultCooldownSeconds: TimeInterval = 15
    static let maxCooldownSeconds: TimeInterval = 300
    static let riskHTTPStatusCodes: Set<Int> = [412, 429]

    private static let exemptExactPaths: Set<String> = [
        "/x/web-interface/nav",
        "/x/web-interface/spi",
    ]
    private static let exemptPathPrefixes: [String] = [
        "/x/passport-login/",
    ]

    private struct Entry: Sendable {
        let expiresAt: Date
        let reasonCode: Int
        let epoch: UInt64
    }

    private var entries: [String: Entry] = [:]
    private var sessionEpoch: UInt64 = 0

    init() {}

    var currentEpoch: UInt64 { sessionEpoch }

    /// Advances the session epoch (e.g. on account switch, role change, guest toggle, or logout),
    /// invalidating prior cooldowns and rejecting stale in-flight responses.
    @discardableResult
    func advanceSessionEpoch() -> UInt64 {
        sessionEpoch &+= 1
        entries.removeAll(keepingCapacity: true)
        return sessionEpoch
    }

    func reset() {
        entries.removeAll(keepingCapacity: false)
    }

    nonisolated static func isRiskHTTPStatus(_ statusCode: Int) -> Bool {
        riskHTTPStatusCodes.contains(statusCode)
    }

    nonisolated static func isExemptPath(_ normalizedPath: String) -> Bool {
        if exemptExactPaths.contains(normalizedPath) { return true }
        return exemptPathPrefixes.contains { normalizedPath.hasPrefix($0) }
    }

    nonisolated static func accountScope(for request: URLRequest) -> String {
        guard let cookieHeader = request.value(forHTTPHeaderField: "Cookie"), !cookieHeader.isEmpty else {
            return "anon"
        }
        if let mid = BiliSharedCookie.cookieValue(named: "DedeUserID", in: cookieHeader), !mid.isEmpty {
            return "mid:\(mid)"
        }
        if let sess = BiliSharedCookie.cookieValue(named: "SESSDATA", in: cookieHeader), !sess.isEmpty {
            return "auth"
        }
        return "anon"
    }

    nonisolated static func endpointKey(for url: URL?, accountScope: String = "anon") -> String? {
        guard let url, let host = url.host, !host.isEmpty else { return nil }
        var path = url.path
        if path.isEmpty {
            path = "/"
        } else {
            if !path.hasPrefix("/") { path = "/" + path }
            while path.count > 1 && path.hasSuffix("/") {
                path.removeLast()
            }
        }
        let lowerPath = path.lowercased()
        guard !isExemptPath(lowerPath) else { return nil }
        let normalizedScope = accountScope.isEmpty ? "anon" : accountScope
        return "\(normalizedScope)|\(host.lowercased())\(lowerPath)"
    }

    nonisolated static func parseRetryAfterSeconds(from headerValue: String?, now: Date = Date()) -> TimeInterval? {
        guard let raw = headerValue?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        if let seconds = Double(raw), seconds.isFinite {
            return seconds
        }
        if let date = RetryAfterHTTPDateParser.parse(raw) {
            let delta = date.timeIntervalSince(now)
            return delta.isFinite ? delta : nil
        }
        return nil
    }

    nonisolated static func resolvedCooldownSeconds(parsed: TimeInterval?) -> TimeInterval {
        guard let parsed, parsed.isFinite, parsed > 0 else {
            return defaultCooldownSeconds
        }
        return min(maxCooldownSeconds, max(minCooldownSeconds, parsed))
    }

    func checkCooldown(for request: URLRequest, now: Date = Date()) -> BiliAPIRiskControlDecision {
        checkCooldown(for: request.url, accountScope: Self.accountScope(for: request), now: now)
    }

    func checkCooldownAndEpoch(
        for request: URLRequest,
        now: Date = Date()
    ) -> (decision: BiliAPIRiskControlDecision, epoch: UInt64) {
        (checkCooldown(for: request, now: now), sessionEpoch)
    }

    func checkCooldown(
        for url: URL?,
        accountScope: String = "anon",
        now: Date = Date()
    ) -> BiliAPIRiskControlDecision {
        guard let key = Self.endpointKey(for: url, accountScope: accountScope), let entry = entries[key] else {
            return BiliAPIRiskControlDecision(isCoolingDown: false, retryAfterSeconds: 0, reasonCode: 0)
        }
        guard entry.epoch == sessionEpoch, entry.expiresAt > now else {
            entries.removeValue(forKey: key)
            return BiliAPIRiskControlDecision(isCoolingDown: false, retryAfterSeconds: 0, reasonCode: 0)
        }
        return BiliAPIRiskControlDecision(
            isCoolingDown: true,
            retryAfterSeconds: entry.expiresAt.timeIntervalSince(now),
            reasonCode: entry.reasonCode)
    }

    func recordHTTPResponse(
        _ response: HTTPURLResponse,
        for request: URLRequest,
        expectedEpoch: UInt64? = nil,
        now: Date = Date()
    ) {
        recordHTTPResponse(
            response,
            for: request.url,
            accountScope: Self.accountScope(for: request),
            expectedEpoch: expectedEpoch,
            now: now)
    }

    func recordHTTPResponse(
        _ response: HTTPURLResponse,
        for url: URL?,
        accountScope: String = "anon",
        expectedEpoch: UInt64? = nil,
        now: Date = Date()
    ) {
        if let expectedEpoch, expectedEpoch != sessionEpoch { return }
        guard Self.isRiskHTTPStatus(response.statusCode),
              let key = Self.endpointKey(for: url, accountScope: accountScope)
        else {
            return
        }
        let parsed = Self.parseRetryAfterSeconds(
            from: response.value(forHTTPHeaderField: "Retry-After"), now: now)
        let cooldown = Self.resolvedCooldownSeconds(parsed: parsed)
        storeEntry(key: key, expiresAt: now.addingTimeInterval(cooldown), reasonCode: -response.statusCode, now: now)
    }

    private func storeEntry(key: String, expiresAt: Date, reasonCode: Int, now: Date) {
        if let existing = entries[key], existing.epoch == sessionEpoch, existing.expiresAt > expiresAt {
            return
        }
        entries[key] = Entry(expiresAt: expiresAt, reasonCode: reasonCode, epoch: sessionEpoch)
        if entries.count > Self.maxEntries {
            prune(now: now)
        }
    }

    private func prune(now: Date) {
        entries = entries.filter { _, entry in
            entry.epoch == sessionEpoch && entry.expiresAt > now
        }
        if entries.count > Self.maxEntries {
            let overflow = entries.count - Self.maxEntries
            let oldestKeys = entries
                .sorted { $0.value.expiresAt < $1.value.expiresAt }
                .prefix(overflow)
                .map(\.key)
            for key in oldestKeys {
                entries.removeValue(forKey: key)
            }
        }
    }
}
