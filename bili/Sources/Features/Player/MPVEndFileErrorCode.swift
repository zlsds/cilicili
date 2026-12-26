import Foundation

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
