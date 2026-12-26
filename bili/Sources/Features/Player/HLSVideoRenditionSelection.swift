import Foundation

nonisolated struct PlayerVideoRenditionSource: Equatable, Sendable {
    let quality: Int
    let title: String
    let videoURL: URL
    let videoStream: DASHStream
    let dynamicRange: BiliVideoDynamicRange
}

nonisolated enum HLSVideoRenditionSelection {
    static func progressiveFallbackVariant(
        startupVariant: PlayVariant, playURLData: PlayURLData?,
        variants: (PlayURLData) -> [PlayVariant]
    ) -> PlayVariant? {
        guard let playURLData, startupVariant.audioURL != nil else { return nil }
        return variants(playURLData).first {
            $0.isPlayable && $0.isProgressiveFastStart && $0.quality == startupVariant.quality
                && $0.id != startupVariant.id
        }
    }

    static func codecFallbackVariant(
        startupVariant: PlayVariant, rendition: PlayerVideoRenditionSource?
    ) -> PlayVariant? {
        guard let rendition else { return nil }
        let dynamicRange = rendition.dynamicRange
        return PlayVariant(
            quality: startupVariant.quality, title: startupVariant.title, videoURL: rendition.videoURL,
            audioURL: startupVariant.audioURL, videoStream: rendition.videoStream,
            audioStream: startupVariant.audioStream, codec: rendition.videoStream.codecLabel,
            resolution: rendition.videoStream.resolutionLabel, frameRate: rendition.videoStream.frameRate,
            bandwidth: rendition.videoStream.bandwidth, isHDR: dynamicRange.isHDR,
            badge: dynamicRange.isHDR ? startupVariant.badge : nil, dynamicRangeOverride: dynamicRange)
    }

    static func codecFallbackRenditions(
        startupVariant: PlayVariant, playURLData: PlayURLData?, codecPreference: VideoCodecPreference,
        limit: Int, allowsHDRStartupFallback: Bool = false,
        makeVideoURLResolver: () -> (DASHStream) -> URL?
    ) -> [PlayerVideoRenditionSource] {
        guard limit > 0, startupVariant.dynamicRange == .sdr || allowsHDRStartupFallback, let playURLData,
            let startupURL = startupVariant.videoURL, startupVariant.audioURL != nil,
            let startupFamily = codecFamily(for: startupVariant)
        else { return [] }
        let order = codecPreference.codecOrder
        guard let startupIndex = order.firstIndex(of: startupFamily) else { return [] }
        let fallbackFamilies = Set(order.dropFirst(startupIndex + 1).filter { $0 != .unknown })
        guard !fallbackFamilies.isEmpty else { return [] }
        let startupIsHighFrameRate = isHighFrameRate(
            quality: startupVariant.quality, title: startupVariant.title, badge: startupVariant.badge,
            frameRate: startupVariant.frameRate)

        let resolvedURL = makeVideoURLResolver()
        var seenURLs = Set([startupURL])
        return (playURLData.dash?.video ?? []).filter { stream in
            guard stream.id == startupVariant.quality, stream.isHardwareDecodingCompatibleVideo,
                fallbackFamilies.contains(stream.videoCodecFamily),
                let url = resolvedURL(stream), seenURLs.insert(url).inserted
            else { return false }
            return isHighFrameRate(
                quality: startupVariant.quality, title: startupVariant.title, badge: startupVariant.badge,
                frameRate: stream.frameRate) == startupIsHighFrameRate
        }.sorted { lhs, rhs in
            let lIdx = order.firstIndex(of: lhs.videoCodecFamily) ?? Int.max
            let rIdx = order.firstIndex(of: rhs.videoCodecFamily) ?? Int.max
            return lIdx != rIdx ? lIdx < rIdx : (lhs.bandwidth ?? 0) > (rhs.bandwidth ?? 0)
        }.prefix(limit).compactMap { stream in
            guard let url = resolvedURL(stream) else { return nil }
            let range: BiliVideoDynamicRange =
                stream.isDolbyVisionVideoCodec
                ? .dolbyVision : (stream.videoCodecFamily == .h264 ? .sdr : startupVariant.dynamicRange)
            return PlayerVideoRenditionSource(
                quality: startupVariant.quality, title: startupVariant.title, videoURL: url, videoStream: stream,
                dynamicRange: range)
        }
    }

    private static func codecFamily(for variant: PlayVariant) -> VideoCodecFamily? {
        if let videoStream = variant.videoStream { return videoStream.videoCodecFamily }
        let codec = (variant.codec ?? "").lowercased()
        if codec.contains("av01") { return .av1 }
        if codec.contains("hvc1") || codec.contains("hev1") || codec.contains("dvh1") || codec.contains("dvhe") {
            return .hevc
        }
        if codec.contains("avc1") || codec.contains("avc3") || codec.contains("avc") { return .h264 }
        return nil
    }
    private static func isHighFrameRate(quality: Int, title: String, badge: String?, frameRate: String?) -> Bool {
        if let frameRate = DASHStream.numericFrameRate(from: frameRate) { return frameRate >= 50 }
        return [116, 74].contains(quality) || title.contains("高帧") || title.contains("60")
            || badge?.contains("高帧") == true || badge?.contains("60") == true
    }
}
