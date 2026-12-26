import Foundation

nonisolated enum BiliCommentChannelPolicy {
    enum Channel: Equatable, Sendable {
        case grpc, web
    }

    struct Cursor: Equatable, Sendable {
        let channel: Channel
        let offset: String

        init?(channel: Channel, offset: String) {
            guard !offset.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            self.channel = channel
            self.offset = offset
        }
    }

    enum Page: Equatable, Sendable {
        case first
        case continuation(Cursor)

        func channel(grpcEligible: Bool) -> Channel? {
            switch self {
            case .first: grpcEligible ? .grpc : .web
            case .continuation(let cursor): cursor.channel == .grpc && !grpcEligible ? nil : cursor.channel
            }
        }

        // Cancellation and closed comments are handled before considering transport fallback.
        func webFallbackAllowed(after attemptedChannel: Channel) -> Bool {
            self == .first && attemptedChannel == .grpc
        }
    }

    static func canUseGRPC(guestModeEnabled: Bool, hasAppAccessKey: Bool, hasWebSessionCookie: Bool) -> Bool {
        guestModeEnabled || hasAppAccessKey || !hasWebSessionCookie
    }
}
