import Foundation

/// Exact attempt-local proof of a video-only native open failure. A general
/// load command failure or a combined A/V open is not proof against a video URL.
nonisolated struct MPVDirectVideoOpenReceipt: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    enum Attempt: Sendable, Equatable { case mobile(Int), desktop(UUID) }
    let exactURL: URL
    let attempt: Attempt
    let playlistEntryID: Int64
    var description: String { "MPVDirectVideoOpenReceipt(redacted)" }
    var debugDescription: String { description }

    static func make(candidate: URL?, attempt: Attempt, expectedEntryID: Int64?, activeEntryID: Int64?,
        endingEntryID: Int64, errorCode: Int32, fileLoaded: Bool, externalAttachPending: Bool) -> Self? {
        guard errorCode == MPVEndFileErrorCode.loadingFailed, !fileLoaded, !externalAttachPending,
              let candidate, BiliDeclaredMediaPolicy.acceptsRelay(candidate),
              endingEntryID > 0, expectedEntryID == endingEntryID, activeEntryID == endingEntryID
        else { return nil }
        return .init(exactURL: candidate, attempt: attempt, playlistEntryID: endingEntryID)
    }
}

nonisolated enum MPVEndFileErrorCode {
    static let nomem: Int32 = -2
    static let loadingFailed: Int32 = -13
    static let aoInitFailed: Int32 = -14
    static let voInitFailed: Int32 = -15
    static let nothingToPlay: Int32 = -16
    static let unknownFormat: Int32 = -17
    static let unsupported: Int32 = -18
    static let generic: Int32 = -20

    static func classifyEndFileError(
        code: Int32,
        message: String,
        hasFileLoaded: Bool,
        didReportFirstFrame: Bool
    ) -> HLSBridgeFailureReason {
        let phase = didReportFirstFrame ? "postFirstFrame" : (hasFileLoaded ? "postFileLoad" : "preFileLoad")
        switch code {
        case aoInitFailed, voInitFailed:
            return HLSBridgeFailureReason(
                layer: .local,
                category: .unknown,
                statusCode: nil,
                urlHost: nil,
                rangeDescription: nil,
                underlyingDescription: "mpvError=\(code) kind=outputInit phase=\(phase) \(message)")
        case unsupported:
            return HLSBridgeFailureReason(
                layer: .local,
                category: .unknown,
                statusCode: nil,
                urlHost: nil,
                rangeDescription: nil,
                underlyingDescription: "mpvError=\(code) kind=unsupported phase=\(phase) \(message)")
        case loadingFailed where !hasFileLoaded && !didReportFirstFrame:
            return HLSBridgeFailureReason(
                layer: .stream,
                category: .openFailureUnknownTrack,
                statusCode: nil,
                urlHost: nil,
                rangeDescription: nil,
                underlyingDescription: "mpvError=\(code) phase=preFileLoad \(message)")
        default:
            return HLSBridgeFailureReason(
                layer: .stream,
                category: .unknown,
                statusCode: nil,
                urlHost: nil,
                rangeDescription: nil,
                underlyingDescription: "mpvError=\(code) phase=\(phase) \(message)")
        }
    }
}
