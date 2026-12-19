import Foundation

nonisolated struct PlaybackCDNProbeContext: Equatable, Sendable {
    let contextKey: String
    let networkEpoch: UInt64
    let networkGeneration: UInt64
}

nonisolated struct PlaybackCDNProbeEpochGate: Equatable, Sendable {
    private(set) var networkEpoch: UInt64 = 0

    mutating func noteNetworkContextChange() { networkEpoch &+= 1 }

    func makeContext(contextKey: String, networkGeneration: UInt64) -> PlaybackCDNProbeContext {
        PlaybackCDNProbeContext(
            contextKey: contextKey, networkEpoch: networkEpoch, networkGeneration: networkGeneration)
    }

    func accepts(_ context: PlaybackCDNProbeContext, currentContextKey: String, currentNetworkGeneration: UInt64)
        -> Bool
    {
        context.networkEpoch == networkEpoch && context.contextKey == currentContextKey
            && context.networkGeneration == currentNetworkGeneration
    }
}

nonisolated enum PlaybackCDNRouteEvidence: String, Equatable, Sendable { case selected, observedServing, unknown }

nonisolated struct PlaybackCDNRouteEndpoint: Equatable, Sendable {
    let host: String?
    let evidence: PlaybackCDNRouteEvidence
    let note: String?

    static let unknown = PlaybackCDNRouteEndpoint(host: nil, evidence: .unknown, note: "未知（未观测到实际响应）")

    static func hostOnly(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let candidate: String
        if let url = URL(string: trimmed), let host = url.host, !host.isEmpty {
            candidate = host
        } else if let url = URL(string: "https://\(trimmed)"), let host = url.host, !host.isEmpty {
            candidate = host
        } else {
            candidate = trimmed
        }
        let host = candidate.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        guard !host.isEmpty, !host.contains("/"), !host.contains("?"), !host.contains("#"), !host.contains("@") else {
            return nil
        }
        return host
    }

    static func selected(url: URL?) -> PlaybackCDNRouteEndpoint {
        guard let host = hostOnly(url?.absoluteString) else {
            return PlaybackCDNRouteEndpoint(host: nil, evidence: .selected, note: "未选择")
        }
        return PlaybackCDNRouteEndpoint(host: host, evidence: .selected, note: nil)
    }

    static func observedServing(url: URL?) -> PlaybackCDNRouteEndpoint {
        guard let host = hostOnly(url?.absoluteString) else { return .unknown }
        return PlaybackCDNRouteEndpoint(host: host, evidence: .observedServing, note: nil)
    }

    var displayText: String { host ?? note ?? "未知" }
}

nonisolated struct PlaybackCDNRouteAttribution: Equatable, Sendable {
    let selectedVideo, selectedAudio, servingVideo, servingAudio: PlaybackCDNRouteEndpoint

    init(
        engineName: String?, selectedVideoURL: URL?, selectedAudioURL: URL?, observedVideoServingURL: URL? = nil,
        observedAudioServingURL: URL? = nil
    ) {
        selectedVideo = .selected(url: selectedVideoURL)
        selectedAudio = .selected(url: selectedAudioURL)
        let isMPV = engineName?.uppercased().contains("MPV") == true
        if isMPV {
            let mpvUnknown = PlaybackCDNRouteEndpoint(host: nil, evidence: .unknown, note: "未知（mpv 未观测重定向）")
            servingVideo = mpvUnknown
            servingAudio = mpvUnknown
        } else {
            servingVideo = .observedServing(url: observedVideoServingURL)
            servingAudio = .observedServing(url: observedAudioServingURL)
        }
    }

    var selectedVideoText: String { selectedVideo.displayText }
    var selectedAudioText: String { selectedAudio.displayText }
    var servingVideoText: String { servingVideo.displayText }
    var servingAudioText: String { servingAudio.displayText }
}
