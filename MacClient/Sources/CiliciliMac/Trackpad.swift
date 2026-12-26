import AppKit

struct MacPlaybackInputScope: Equatable {
    let mediaID: String?
    let cid: Int?
    let isReady: Bool
}

enum MacPlaybackInputCommand: Equatable {
    case togglePlayback, seek(Double), seekAbsolute(Double), enterPlayerFullscreen, exitPlayerFullscreen, toggleFullscreen, ignore
}

enum MacPlaybackKeyPolicy {
    // The video surface must have keyboard focus; never use a global event monitor.
    static func command(keyCode: UInt16, modified: Bool, repeated: Bool) -> MacPlaybackInputCommand? {
        guard !modified else { return nil }
        switch keyCode {
        case 49: return repeated ? .ignore : .togglePlayback // Space
        case 123: return .seek(-10)
        case 124: return .seek(10)
        case 53: return .exitPlayerFullscreen
        default: return nil
        }
    }
}
