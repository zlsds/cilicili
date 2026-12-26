import CoreGraphics
import Foundation

nonisolated enum AppManualFontSize: Int, CaseIterable, Identifiable, Sendable {
    case extraSmall = 0
    case small = 1
    case medium = 2
    case standard = 3
    case large = 4
    case extraLarge = 5
    case extraExtraLarge = 6
    case accessibility = 7

    static let defaultValue: AppManualFontSize = .standard
    var id: Int { rawValue }

    var title: String {
        switch self {
        case .extraSmall: "最小"
        case .small: "较小"
        case .medium: "小"
        case .standard: "标准"
        case .large: "大"
        case .extraLarge: "较大"
        case .extraExtraLarge: "特大"
        case .accessibility: "辅助大字"
        }
    }

    var macScale: CGFloat {
        switch self {
        case .extraSmall: 0.85
        case .small: 0.88
        case .medium: 0.92
        case .standard: 1.00
        case .large: 1.12
        case .extraLarge: 1.23
        case .extraExtraLarge: 1.35
        case .accessibility: 1.62
        }
    }
}

nonisolated enum AppTypography {
    enum Role: String, Hashable, CaseIterable, Sendable {
        case pageTitle, navigationTitle, sectionTitle, videoDetailTitle, feedVideoTitle, compactVideoTitle
        case homeCardTitle, homeSingleTitle, dynamicBody, author, compactAuthor, homeCardAuthor, homeCardMeta
        case commentAuthor, commentPreviewAuthor, commentBody, commentMeta, videoDetailMetaAuthor, videoDetailBody
        case videoDetailEntryValue, relatedVideoTitle, metadata, tertiaryMetadata, action, badge, liveRoomTitle
        case liveChatName, liveChatBody, messageName, messagePreview, messageBody, settingsRow, settingsSubtitle
        case diagnostic, body, cardTitle, time
    }

    enum Preference: Equatable, Sendable {
        case system
        case manual(AppManualFontSize)

        static let followsSystemFontSizeKey = "cc.bili.appearance.followsSystemFontSize.v1"
        static let manualFontSizeKey = "cc.bili.appearance.manualFontSize.v1"
        static let followsSystemByDefault = true

        init(followsSystemFontSize: Bool, manualSize: AppManualFontSize) {
            self = followsSystemFontSize ? .system : .manual(manualSize)
        }
        static func stored(in defaults: UserDefaults = .standard) -> Self {
            let follows = defaults.object(forKey: followsSystemFontSizeKey) as? Bool ?? followsSystemByDefault
            let size = defaults.object(forKey: manualFontSizeKey) as? Int
            return .init(followsSystemFontSize: follows,
                manualSize: size.flatMap(AppManualFontSize.init(rawValue:)) ?? .defaultValue)
        }
    }

    struct MacPointSizes: Sendable {
        static let minimumPointSize: CGFloat = 10
        let page, video, section, body, card, author, meta, time: CGFloat

        init(preference: Preference) {
            let scale: CGFloat
            let bodyBase: CGFloat
            switch preference {
            case .system:
                scale = 1
                bodyBase = 13
            case .manual(let size):
                scale = size.macScale
                bodyBase = 14
            }
            let titleScale = 1 + (scale - 1) * 0.5
            body = bodyBase * scale
            card = max(body, 14 * scale)
            meta = max(Self.minimumPointSize, min(body - 1, 12 * scale))
            author = max(meta, 12 * titleScale)
            time = max(Self.minimumPointSize, min(meta, 11 * scale))
            section = max(15 * titleScale, body + 1)
            video = max(17 * titleScale, body + 3)
            page = max(22 * titleScale, video + 2)
        }

        func pointSize(for role: Role) -> CGFloat {
            switch role {
            case .pageTitle, .navigationTitle: page
            case .videoDetailTitle, .liveRoomTitle: video
            case .sectionTitle: section
            case .body, .dynamicBody, .commentBody, .videoDetailBody, .liveChatBody, .messageBody, .settingsRow, .action:
                body
            case .cardTitle, .feedVideoTitle, .compactVideoTitle, .homeCardTitle, .homeSingleTitle, .relatedVideoTitle,
                .messageName:
                card
            case .author, .compactAuthor, .homeCardAuthor, .commentAuthor, .commentPreviewAuthor, .videoDetailMetaAuthor,
                .liveChatName:
                author
            case .metadata, .tertiaryMetadata, .homeCardMeta, .commentMeta, .videoDetailEntryValue, .messagePreview,
                .settingsSubtitle, .diagnostic:
                meta
            case .time: time
            case .badge: Self.minimumPointSize
            }
        }
    }
}
