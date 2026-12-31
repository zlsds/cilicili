import Foundation

nonisolated enum ResourceCacheLimitSettings {
    static let isEnabledKey = "ResourceCacheLimitSettings.isEnabled"
    static let megabytesKey = "ResourceCacheLimitSettings.limitMegabytes"
    static let defaultIsEnabled = true
    static let defaultLimitMegabytes = 1024
    static let minimumLimitMegabytes = 256
    static let maximumLimitMegabytes = 4096
    static let limitMegabytePresets = [256, 512, 1024, 2048, 4096]
    static var isEnabled: Bool { UserDefaults.standard.object(forKey: isEnabledKey) as? Bool ?? defaultIsEnabled }
    static var limitMegabytes: Int {
        let stored = UserDefaults.standard.integer(forKey: megabytesKey)
        return normalizedLimitMegabytes(stored > 0 ? stored : defaultLimitMegabytes)
    }
    static var limitBytes: Int? { isEnabled ? limitMegabytes * 1024 * 1024 : nil }
    static func clampedMegabytes(_ value: Int) -> Int { normalizedLimitMegabytes(value) }
    static func normalizedLimitMegabytes(_ value: Int) -> Int {
        let clampedValue = min(max(value, minimumLimitMegabytes), maximumLimitMegabytes)
        return limitMegabytePresets.min { abs($0 - clampedValue) < abs($1 - clampedValue) } ?? defaultLimitMegabytes
    }
}

nonisolated struct ResourceCacheCategoryBreakdown: Equatable, Sendable {
    let imageBytes: Int
    let videoBytes: Int
    let otherBytes: Int
    var totalBytes: Int { imageBytes + videoBytes + otherBytes }
    var imageFraction: Double { fraction(of: imageBytes) }
    var videoFraction: Double { fraction(of: videoBytes) }
    var otherFraction: Double { fraction(of: otherBytes) }
    init(imageBytes: Int, videoBytes: Int, otherBytes: Int) {
        self.imageBytes = max(0, imageBytes)
        self.videoBytes = max(0, videoBytes)
        self.otherBytes = max(0, otherBytes)
    }
    private func fraction(of part: Int) -> Double {
        let total = totalBytes
        guard total > 0 else { return 0 }
        return Double(part) / Double(total)
    }
}

nonisolated enum ResourceCacheByteFormatter {
    static func bytes(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
            .replacingOccurrences(of: " ", with: "\u{00A0}")
    }
    static func megabytes(_ megabytes: Int) -> String { bytes(megabytes * 1024 * 1024) }
}

/// Same cap semantics; each platform reports and trims only its actual cache owners.
nonisolated enum ResourceCacheLimitPolicy {
    static func availableBytes(limitBytes: Int, reservingBytes: Int) -> Int {
        max(0, max(0, limitBytes) - max(0, reservingBytes))
    }
    static func trimTarget(categoryBytes: Int, managedBytes: Int, limitBytes: Int) -> Int {
        let category = max(0, categoryBytes), managed = max(0, managedBytes), limit = max(0, limitBytes)
        return max(0, category - max(0, managed - limit))
    }
}
