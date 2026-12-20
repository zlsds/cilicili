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

    var changeToken: String {
        [resolution, dynamicRangeTitle, codec, frameRate, bitrateText, audioCodec]
            .map { $0 ?? "-" }
            .joined(separator: "|")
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

/// Lightweight 3-stage media format chip (0 hidden, 1 glyph circle, 2 expanded capsule) that
/// briefly announces codec, resolution/bitrate, and audio badge when the stream format changes.
struct PlayerFormatChip: View {
    let info: PlayerFormatChipInfo
    @State private var stage = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 8) {
            PlayerFormatChipGlyph(isShown: stage > 0)
                .frame(width: 20, height: 20)
            if stage == 2 {
                details
                    .fixedSize()
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .asymmetric(
                                insertion: .opacity.animation(.easeOut(duration: 0.18).delay(0.08)),
                                removal: .opacity.animation(.easeOut(duration: 0.1))
                            )
                    )
            }
        }
        .biliLiquidGlassForeground(shadowOpacity: 0.24)
        .padding(.leading, 9)
        .padding(.trailing, stage == 2 ? 14 : 9)
        .padding(.vertical, 6)
        .background {
            Color.clear
                .biliPlayerLegibleClearGlass(interactive: false, in: Capsule())
                .opacity(stage == 0 ? 0 : 1)
        }
        .clipShape(Capsule())
        .lineLimit(1)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(info.accessibilitySummary)
        .accessibilityIdentifier("ui.player.formatChip")
        .task(id: info.changeToken) {
            guard !info.isEmpty else {
                stage = 0
                return
            }
            if reduceMotion {
                withAnimation(.easeOut(duration: 0.14)) { stage = 2 }
                guard await pause(3.2) else { return }
                withAnimation(.easeOut(duration: 0.14)) { stage = 0 }
                return
            }
            stage = 0
            withAnimation(.easeOut(duration: 0.16)) { stage = 1 }
            guard await pause(0.22) else { return }
            withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) { stage = 2 }
            guard await pause(3.6) else { return }
            withAnimation(.spring(response: 0.36, dampingFraction: 0.92)) { stage = 1 }
            guard await pause(0.45) else { return }
            withAnimation(.easeOut(duration: 0.14)) { stage = 0 }
        }
    }

    private func pause(_ seconds: Double) async -> Bool {
        do {
            try await Task.sleep(for: .seconds(seconds))
            return !Task.isCancelled
        } catch {
            return false
        }
    }

    private var details: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(info.headline)
                    .font(.caption.weight(.semibold))
                if let detailLine = info.detailLine {
                    Text(detailLine)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.72))
                        .monospacedDigit()
                }
            }
            if let audioBadge = info.audioBadge, info.headline != audioBadge {
                Color.white.opacity(0.24)
                    .frame(width: 1, height: 18)
                    .accessibilityHidden(true)
                Text(audioBadge)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
            }
        }
    }
}

private struct PlayerFormatChipGlyph: View {
    let isShown: Bool

    var body: some View {
        let glyph = Image(systemName: "dot.radiowaves.forward")
            .font(.system(size: 13.5, weight: .semibold))
        if #available(iOS 26.0, *) {
            glyph.symbolEffect(.drawOn, isActive: !isShown)
        } else {
            glyph
                .opacity(isShown ? 1 : 0)
                .scaleEffect(isShown ? 1 : 0.6)
        }
    }
}
