import Combine
import Foundation

enum PlaybackEnginePreference: String, CaseIterable, Codable, Identifiable, Sendable {
    case avPlayer
    case mpv
    nonisolated var id: String { rawValue }
    nonisolated static let storageKey = "cc.bili.playback.enginePreference.v1"
    nonisolated static let defaultValue: Self = .avPlayer
    nonisolated static func stored(in userDefaults: UserDefaults = .standard) -> Self {
        guard let rawValue = userDefaults.string(forKey: storageKey),
            let preference = Self(rawValue: rawValue)
        else { return defaultValue }
        return preference
    }
    nonisolated var title: String {
        switch self {
        case .avPlayer: "系统 AVPlayer"
        case .mpv: "mpv（实验）"
        }
    }
    nonisolated var detail: String {
        switch self {
        case .avPlayer: "使用系统 AVPlayer，支持画中画与隔空播放。"
        case .mpv: "使用 mpv（scaletempo2 丝滑变速），当前暂不支持画中画与隔空播放。"
        }
    }
}

@MainActor final class PlayerSettings: ObservableObject {
    static let shared = PlayerSettings()
    @Published private(set) var videoCodecPreference: VideoCodecPreference
    @Published private(set) var forceHardwareDecodeEnabled: Bool
    @Published private(set) var playbackEnginePreference: PlaybackEnginePreference
    private let userDefaults: UserDefaults
    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        self.videoCodecPreference = VideoCodecPreference.stored(in: userDefaults)
        self.forceHardwareDecodeEnabled = PlaybackHardwareDecodePolicy.stored(in: userDefaults)
        self.playbackEnginePreference = PlaybackEnginePreference.stored(in: userDefaults)
    }
    func setVideoCodecPreference(_ preference: VideoCodecPreference) {
        let resolvedPreference = preference.resolvedForCurrentDevice
        guard videoCodecPreference != resolvedPreference
                || userDefaults.string(forKey: VideoCodecPreference.storageKey) != resolvedPreference.rawValue
        else { return }
        videoCodecPreference = resolvedPreference
        userDefaults.set(resolvedPreference.rawValue, forKey: VideoCodecPreference.storageKey)
    }
    func setForceHardwareDecodeEnabled(_ isEnabled: Bool) {
        guard forceHardwareDecodeEnabled != isEnabled
                || PlaybackHardwareDecodePolicy.stored(in: userDefaults) != isEnabled else { return }
        forceHardwareDecodeEnabled = isEnabled
        userDefaults.set(isEnabled, forKey: PlaybackHardwareDecodePolicy.storageKey)
    }
    func setPlaybackEnginePreference(_ preference: PlaybackEnginePreference) {
        guard playbackEnginePreference != preference
                || PlaybackEnginePreference.stored(in: userDefaults) != preference else { return }
        playbackEnginePreference = preference
        userDefaults.set(preference.rawValue, forKey: PlaybackEnginePreference.storageKey)
    }
    func reload() {
        videoCodecPreference = VideoCodecPreference.stored(in: userDefaults)
        forceHardwareDecodeEnabled = PlaybackHardwareDecodePolicy.stored(in: userDefaults)
        playbackEnginePreference = PlaybackEnginePreference.stored(in: userDefaults)
    }
}

@MainActor protocol VideoPlayerProtocol: AnyObject {}

@MainActor final class AVPlayerAdapter: VideoPlayerProtocol {}

@MainActor final class CoreVideoPlayerManager {
    static let shared = CoreVideoPlayerManager()
    func makePlayer() -> VideoPlayerProtocol { AVPlayerAdapter() }
    func makeRenderingEngine() -> PlayerRenderingEngine { DefaultPlayerRenderingEngine.make() }
    nonisolated static func selectBestStream(from streams: [DashStream], preference: VideoCodecPreference,
        supportsAV1HardwareDecode: Bool = PlaybackCodecPolicy.canDecodeAV1) -> DashStream? {
        DashStreamDispatcher.selectBestStream(
            from: streams, preference: preference, supportsAV1HardwareDecode: supportsAV1HardwareDecode)
    }
}
