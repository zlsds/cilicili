import Foundation

/// Current-attempt reachability failures are not proof that the declared
/// representation/host is permanently unplayable. Do not classify rate
/// limits, authentication, certificate, local policy or deterministic range
/// identity rejection as temporary evidence.
nonisolated enum PlaybackTransientRouteEvidence {
    static func isTemporaryHTTPStatus(_ status: Int) -> Bool {
        [408, 500, 502, 503, 504].contains(status)
    }
    static func isTemporaryConnectionError(_ code: URLError.Code) -> Bool {
        switch code {
        case .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost,
             .networkConnectionLost, .notConnectedToInternet: true
        default: false
        }
    }
}

nonisolated enum HLSBridgeRemoteFailureCategory: String, Sendable {
    case authDenied, urlExpired, rangeUnsupported, rateLimited, serverUnavailable, timeout, network
    case invalidResponse, codecUnsupported, hardwareDecodeRejected, decoderFailed, terminalStall, cancelled
    case externalAudioExhausted, openFailureUnknownTrack, unknown

    var playbackMessage: String {
        switch self {
        case .authDenied: "播放鉴权失败，请刷新登录态或重新获取播放地址"
        case .urlExpired: "播放地址已过期，请重新获取播放地址"
        case .rangeUnsupported: "当前 CDN 不支持分片 Range 请求，正在切换线路"
        case .rateLimited: "当前 CDN 请求过于频繁，正在切换线路"
        case .serverUnavailable: "当前 CDN 临时不可用，正在切换线路"
        case .timeout: "当前 CDN 响应超时，正在切换线路"
        case .network: "网络连接中断，正在切换线路"
        case .invalidResponse: "CDN 返回异常数据，正在切换线路"
        case .codecUnsupported, .hardwareDecodeRejected, .decoderFailed: "当前视频流暂不支持 AVPlayer 解码，正在切换兼容格式"
        case .terminalStall: "播放长时间无进展，正在切换播放器"
        case .cancelled: "播放请求已取消"
        case .externalAudioExhausted: DASHAudioRecovery.exhausted
        case .openFailureUnknownTrack: "当前线路打开失败，正在尝试备用线路"
        case .unknown: PlayerEngineError.unsupportedMedia.localizedDescription
        }
    }
}

nonisolated struct HLSBridgeFailureReason: Sendable, Equatable {
    enum Layer: String, Sendable { case remoteRange, proxy, stream, avPlayerItem, local }
    let layer: Layer
    let category: HLSBridgeRemoteFailureCategory
    let statusCode: Int?
    let urlHost, rangeDescription, underlyingDescription: String?
    // Attempt-local, exact signed evidence. Never include in diagnostic serialization.
    var audioAttemptReceipt: SharedAudioAttemptReceipt? = nil
    var directVideoOpenReceipt: MPVDirectVideoOpenReceipt? = nil
    var playbackMessage: String { category.playbackMessage }
    var allowsSameSourceRecovery: Bool {
        switch category {
        case .authDenied, .urlExpired, .rangeUnsupported, .rateLimited, .codecUnsupported, .hardwareDecodeRejected,
            .decoderFailed, .externalAudioExhausted, .cancelled:
            false
        case .serverUnavailable, .timeout, .network, .invalidResponse, .terminalStall, .openFailureUnknownTrack,
            .unknown:
            true
        }
    }
    var shouldFailPlaybackImmediately: Bool { category != .cancelled && !allowsSameSourceRecovery }
    var isRecoverableByRebuild: Bool {
        switch category {
        case .cancelled, .authDenied, .urlExpired, .rateLimited, .externalAudioExhausted: false
        default: true
        }
    }
    var shouldRecordSourceFailure: Bool {
        switch layer {
        case .remoteRange, .proxy, .stream:
            category != .cancelled && category != .openFailureUnknownTrack
                && category != .externalAudioExhausted
                && !(layer == .stream && category == .unknown)
        case .avPlayerItem, .local: false
        }
    }
    var sourceAvoidanceReason: String { "\(category.rawValue)\(statusCode.map { "-\($0)" } ?? "")" }
    var sourceAvoidancePenaltyMultiplier: Int {
        switch category {
        case .authDenied, .urlExpired, .rateLimited: 3
        case .rangeUnsupported, .serverUnavailable: 2
        case .cancelled, .openFailureUnknownTrack, .externalAudioExhausted: 0
        default: 1
        }
    }
    var proxyHTTPStatus: (statusCode: Int, reason: String) {
        switch category {
        case .authDenied: (403, "Forbidden")
        case .urlExpired: (410, "Gone")
        case .rangeUnsupported: (416, "Range Not Satisfiable")
        case .rateLimited: (429, "Too Many Requests")
        case .timeout: (504, "Gateway Timeout")
        case .cancelled: (499, "Client Closed Request")
        default: (502, "Bad Gateway")
        }
    }
}
