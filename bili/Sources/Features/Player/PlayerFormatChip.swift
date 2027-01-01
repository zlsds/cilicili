import SwiftUI

nonisolated struct PlayerFormatChipInfo: Equatable, Sendable {
    let resolution: String?
    let dynamicRangeTitle: String?
    let codec: String?
    let frameRate: String?
    let bitrateBPS: Int?
    let audioCodec: String?

    init(
        resolution: String? = nil,
        dynamicRangeTitle: String? = nil,
        codec: String? = nil,
        frameRate: String? = nil,
        bitrateBPS: Int? = nil,
        audioCodec: String? = nil
    ) {
        self.resolution = Self.nonEmptyTrimmed(resolution)
        self.dynamicRangeTitle = Self.nonEmptyTrimmed(dynamicRangeTitle)
        self.codec = Self.normalizedCodecName(codec)
        self.frameRate = Self.nonEmptyTrimmed(frameRate)
        self.bitrateBPS = (bitrateBPS ?? 0) > 0 ? bitrateBPS : nil
        self.audioCodec = Self.normalizedCodecName(audioCodec)
    }

    var isEmpty: Bool {
        resolution == nil && dynamicRangeTitle == nil && codec == nil && bitrateText == nil && audioCodec == nil
    }

    var bitrateText: String? {
        Self.formattedBitrate(bitrateBPS)
    }

    var headline: String {
        let primary = [resolution, dynamicRangeTitle].compactMap { $0 }
        if !primary.isEmpty { return primary.joined(separator: " · ") }
        if let codec { return codec }
        return audioCodec ?? ""
    }

    var detailLine: String? {
        let parts: [String]
        if resolution != nil || dynamicRangeTitle != nil {
            parts = [codec, frameRate, bitrateText].compactMap { $0 }
        } else if codec != nil {
            parts = [frameRate, bitrateText].compactMap { $0 }
        } else {
            parts = []
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var audioBadge: String? {
        audioCodec
    }

    var accessibilitySummary: String {
        [headline, detailLine, audioBadge.map { "音频 \($0)" }]
            .compactMap { $0?.isEmpty == false ? $0 : nil }
            .joined(separator: "，")
    }

    var compactInlineSummary: String {
        [headline, detailLine, audioBadge]
            .compactMap { $0?.isEmpty == false ? $0 : nil }
            .joined(separator: " · ")
    }

    static func from(diagnostics: PlayerEngineDiagnostics) -> PlayerFormatChipInfo? {
        let info = PlayerFormatChipInfo(
            resolution: diagnostics.resolution,
            dynamicRangeTitle: dynamicRangeLabel(diagnostics.dynamicRange),
            codec: diagnostics.codec ?? diagnostics.videoCodecIdentifier,
            frameRate: diagnostics.frameRate,
            bitrateBPS: diagnostics.bandwidth,
            audioCodec: diagnostics.audioCodecIdentifier
        )
        return info.isEmpty ? nil : info
    }

    static func dynamicRangeLabel(_ range: BiliVideoDynamicRange) -> String? {
        switch range {
        case .sdr: nil
        case .hdr10: "HDR"
        case .hlg: "HLG"
        case .dolbyVision: "杜比视界"
        }
    }

    static func formattedBitrate(_ bps: Int?) -> String? {
        guard let bps, bps > 0 else { return nil }
        if bps >= 1_000_000 {
            let mbps = Double(bps) / 1_000_000
            return String(format: "%.1f Mbps", mbps)
        }
        if bps >= 1_000 {
            let kbps = Int((Double(bps) / 1_000).rounded())
            return "\(kbps) kbps"
        }
        return "\(bps) bps"
    }

    static func normalizedCodecName(_ raw: String?) -> String? {
        guard let trimmed = nonEmptyTrimmed(raw) else { return nil }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("avc") || lower == "h264" || lower == "h.264" { return "H.264" }
        if lower.hasPrefix("hev") || lower.hasPrefix("hvc") || lower == "h265" || lower == "h.265" { return "HEVC" }
        if lower.hasPrefix("av01") || lower == "av1" { return "AV1" }
        if lower.hasPrefix("dvh") || lower.hasPrefix("dva") { return "Dolby Vision" }
        if lower.hasPrefix("vp09") || lower == "vp9" { return "VP9" }
        if lower.hasPrefix("mp4a") || lower == "aac" { return "AAC" }
        if lower.hasPrefix("flac") { return "FLAC" }
        if lower.hasPrefix("ec-3") || lower == "eac3" { return "Dolby Digital+" }
        if lower.hasPrefix("ac-3") || lower == "ac3" { return "Dolby Digital" }
        if lower.hasPrefix("opus") { return "Opus" }
        return trimmed
    }

    private static func nonEmptyTrimmed(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
