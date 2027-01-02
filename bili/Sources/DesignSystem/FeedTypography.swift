import os
import SwiftUI
import UIKit

extension AppManualFontSize {
    var contentSizeCategory: UIContentSizeCategory {
        switch self {
        case .extraSmall: .extraSmall
        case .small: .small
        case .medium: .medium
        case .standard: .large
        case .large: .extraLarge
        case .extraLarge: .extraExtraLarge
        case .extraExtraLarge: .extraExtraExtraLarge
        case .accessibility: .accessibilityMedium
        }
    }
}

extension AppTypography.Role {
    var pointSize: CGFloat {
        switch self {
        case .pageTitle: 34
        case .navigationTitle, .sectionTitle, .videoDetailTitle, .dynamicBody, .messageBody, .body: 17
        case .liveRoomTitle, .messageName, .settingsRow, .homeSingleTitle: 16
        case .feedVideoTitle, .author, .commentBody, .cardTitle: 15
        case .compactVideoTitle, .homeCardTitle, .commentAuthor, .liveChatBody, .messagePreview, .videoDetailBody,
            .videoDetailEntryValue, .relatedVideoTitle:
            14
        case .liveChatName, .homeCardAuthor, .settingsSubtitle, .commentPreviewAuthor, .videoDetailMetaAuthor, .time: 13
        case .compactAuthor, .metadata, .homeCardMeta, .commentMeta, .action, .diagnostic: 12
        case .tertiaryMetadata, .badge: 11
        }
    }
    var design: AppTypography.Design { self == .diagnostic ? .monospaced : .default }
    var nativeTextStyle: Font.TextStyle {
        switch self {
        case .pageTitle: .largeTitle
        case .videoDetailTitle, .navigationTitle, .sectionTitle, .feedVideoTitle, .homeSingleTitle, .liveRoomTitle,
            .messageName:
            .headline
        case .compactVideoTitle, .homeCardTitle, .commentAuthor, .commentBody, .liveChatBody, .messagePreview,
            .videoDetailBody, .videoDetailEntryValue, .relatedVideoTitle, .author, .action, .cardTitle:
            .subheadline
        case .dynamicBody, .messageBody, .settingsRow, .body: .body
        case .compactAuthor, .homeCardAuthor, .liveChatName, .videoDetailMetaAuthor, .metadata,
            .commentPreviewAuthor, .settingsSubtitle:
            .footnote
        case .commentMeta, .homeCardMeta, .tertiaryMetadata, .diagnostic, .time: .caption
        case .badge: .caption2
        }
    }
    var nativeUITextStyle: UIFont.TextStyle {
        switch self {
        case .pageTitle: .largeTitle
        case .videoDetailTitle, .navigationTitle, .sectionTitle, .feedVideoTitle, .homeSingleTitle, .liveRoomTitle,
            .messageName:
            .headline
        case .compactVideoTitle, .homeCardTitle, .commentAuthor, .commentBody, .liveChatBody, .messagePreview,
            .videoDetailBody, .videoDetailEntryValue, .relatedVideoTitle, .author, .action, .cardTitle:
            .subheadline
        case .dynamicBody, .messageBody, .settingsRow, .body: .body
        case .compactAuthor, .homeCardAuthor, .liveChatName, .videoDetailMetaAuthor, .metadata,
            .commentPreviewAuthor, .settingsSubtitle:
            .footnote
        case .commentMeta, .homeCardMeta, .tertiaryMetadata, .diagnostic, .time: .caption1
        case .badge: .caption2
        }
    }
    var nativeWeight: AppTypography.Weight? {
        switch self {
        case .pageTitle: .bold
        case .videoDetailTitle, .compactVideoTitle, .homeCardTitle, .homeSingleTitle, .commentAuthor, .badge,
            .videoDetailMetaAuthor, .cardTitle:
            .semibold
        case .liveChatName, .homeCardAuthor, .commentPreviewAuthor, .videoDetailEntryValue, .relatedVideoTitle:
            .medium
        default: nil
        }
    }
    var usesScaledCustomBase: Bool {
        switch self {
        case .commentAuthor, .videoDetailBody, .videoDetailEntryValue, .relatedVideoTitle, .homeCardTitle,
            .homeSingleTitle, .homeCardAuthor, .homeCardMeta:
            true
        default: false
        }
    }
    func nativeFont() -> Font {
        if let nativeWeight {
            return .system(nativeTextStyle, design: design.swiftUIDesign, weight: nativeWeight.swiftUIWeight)
        }
        return .system(nativeTextStyle, design: design.swiftUIDesign)
    }
    func uiFont(contentSizeCategory: UIContentSizeCategory) -> UIFont {
        Self.uiFontCache.font(for: self, contentSizeCategory: contentSizeCategory) {
            let traits = UITraitCollection(preferredContentSizeCategory: contentSizeCategory)
            if usesScaledCustomBase {
                let baseFont = UIFont.systemFont(ofSize: pointSize, weight: (nativeWeight ?? .regular).uiKitWeight)
                return UIFontMetrics(forTextStyle: nativeUITextStyle).scaledFont(for: baseFont, compatibleWith: traits)
            }
            let preferred = UIFont.preferredFont(forTextStyle: nativeUITextStyle, compatibleWith: traits)
            let weighted =
                nativeWeight.map { UIFont.systemFont(ofSize: preferred.pointSize, weight: $0.uiKitWeight) } ?? preferred
            guard let design = design.uiKitDesign, let descriptor = weighted.fontDescriptor.withDesign(design) else {
                return weighted
            }
            return UIFont(descriptor: descriptor, size: preferred.pointSize)
        }
    }

    nonisolated private final class UIFontCache: @unchecked Sendable {
        private struct CacheKey: Hashable, Sendable {
            let roleRawValue: String
            let categoryRawValue: String
        }
        private let lock = OSAllocatedUnfairLock<[CacheKey: UIFont]>(initialState: [:])
        private var observers: [NSObjectProtocol] = []
        init() {
            let center = NotificationCenter.default
            observers = [
                center.addObserver(forName: UIContentSizeCategory.didChangeNotification, object: nil, queue: nil) {
                    [weak self] _ in
                    self?.clear()
                },
                center.addObserver(forName: UIAccessibility.boldTextStatusDidChangeNotification, object: nil, queue: nil) {
                    [weak self] _ in
                    self?.clear()
                },
            ]
        }
        deinit {
            let center = NotificationCenter.default
            for observer in observers { center.removeObserver(observer) }
        }
        func font(for role: AppTypography.Role, contentSizeCategory: UIContentSizeCategory, build: () -> UIFont) -> UIFont {
            let key = CacheKey(roleRawValue: role.rawValue, categoryRawValue: contentSizeCategory.rawValue)
            if let cached = lock.withLock({ $0[key] }) { return cached }
            let computed = build()
            lock.withLock { storage in
                if storage.count >= 512 { storage.removeAll(keepingCapacity: true) }
                storage[key] = computed
            }
            return computed
        }
        func clear() {
            lock.withLock { $0.removeAll(keepingCapacity: true) }
        }
    }
    nonisolated private static let uiFontCache = UIFontCache()
}

extension AppTypography {
    enum Weight: Equatable {
        case regular, medium, semibold, bold
        var swiftUIWeight: Font.Weight {
            switch self {
            case .regular: .regular
            case .medium: .medium
            case .semibold: .semibold
            case .bold: .bold
            }
        }
        var uiKitWeight: UIFont.Weight {
            switch self {
            case .regular: .regular
            case .medium: .medium
            case .semibold: .semibold
            case .bold: .bold
            }
        }
    }
    enum Design {
        case `default`, monospaced
        var swiftUIDesign: Font.Design { self == .monospaced ? .monospaced : .default }
        var uiKitDesign: UIFontDescriptor.SystemDesign? { self == .monospaced ? .monospaced : nil }
    }
}

private struct AppTypographyModifier: ViewModifier {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let role: AppTypography.Role
    func body(content: Content) -> some View {
        if role.usesScaledCustomBase {
            content.font(Font(role.uiFont(contentSizeCategory: dynamicTypeSize.uiContentSizeCategory)))
        } else {
            content.font(role.nativeFont())
        }
    }
}

extension View {
    func appTypography(_ role: AppTypography.Role, fallback _: Font) -> some View {
        modifier(AppTypographyModifier(role: role))
    }
    func appTypography(_ role: AppTypography.Role) -> some View { modifier(AppTypographyModifier(role: role)) }
}

extension DynamicTypeSize {
    var uiContentSizeCategory: UIContentSizeCategory {
        switch self {
        case .xSmall: .extraSmall
        case .small: .small
        case .medium: .medium
        case .large: .large
        case .xLarge: .extraLarge
        case .xxLarge: .extraExtraLarge
        case .xxxLarge: .extraExtraExtraLarge
        case .accessibility1: .accessibilityMedium
        case .accessibility2: .accessibilityLarge
        case .accessibility3: .accessibilityExtraLarge
        case .accessibility4: .accessibilityExtraExtraLarge
        case .accessibility5: .accessibilityExtraExtraExtraLarge
        default: .large
        }
    }
}

enum FeedTypography {
    static let primaryTextSize: CGFloat = 15
    static let bodyLineSpacing: CGFloat = 3
    static let bodyFont: Font = .system(size: primaryTextSize, weight: .regular)
    static let titleFont: Font = .system(size: primaryTextSize, weight: .semibold)
    static let bodyUIFont = UIFont.systemFont(ofSize: primaryTextSize, weight: .regular)
    static let titleUIFont = UIFont.systemFont(ofSize: primaryTextSize, weight: .semibold)
}

extension EnvironmentValues {
    // Only the embedded iPad Mine panes opt in. Their real measured width was
    // already resolved by the parent; a whole-window/Duo projection is invalid.
    @Entry var mineSplitPaneHorizontalInset: CGFloat? = nil
}

private struct StandardPageHorizontalContentMarginsModifier: ViewModifier {
    nonisolated private struct Metrics: Equatable, Sendable { let leadingMargin, trailingChromeClearance: CGFloat }
    @Environment(\.mineSplitPaneHorizontalInset) private var mineSplitPaneHorizontalInset
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.isDuoFoldedCoverDisplay) private var isDuoFoldedCoverDisplay
    @Environment(\.isDuoUnfoldedInnerDisplay) private var isDuoUnfoldedInnerDisplay
    @State private var metrics: Metrics?
    let baseInset: CGFloat?
    let maxContentWidth: CGFloat
    @ViewBuilder func body(content: Content) -> some View {
        if let localInset = mineSplitPaneHorizontalInset {
            let effectiveMaxWidth = maxContentWidth
            let resolvedMargin = metrics?.leadingMargin ?? localInset
            content.onGeometryChange(for: Metrics.self) { proxy in
                let width = max(proxy.size.width, 0).rounded(.down)
                let margin = AdaptiveLayoutPolicy.readableHorizontalContentMargin(
                    containerWidth: width, baseInset: localInset, maxContentWidth: effectiveMaxWidth,
                    adaptiveEnabled: true)
                return Metrics(leadingMargin: margin, trailingChromeClearance: 0)
            } action: { newMetrics in
                if metrics != newMetrics { metrics = newMetrics }
            }
            .contentMargins(.leading, resolvedMargin, for: .scrollContent)
            .contentMargins(.trailing, resolvedMargin, for: .scrollContent)
        } else { standardMargins(content: content) }
    }
    @ViewBuilder private func standardMargins(content: Content) -> some View {
        let sizeClass = horizontalSizeClass
        let explicitBaseInset = baseInset
        let maxContentWidth = maxContentWidth
        let isDuoFullWidthDisplay = isDuoFoldedCoverDisplay || isDuoUnfoldedInnerDisplay
        let leadingMargin = metrics?.leadingMargin ?? explicitBaseInset ?? LibraryStore.standardPageHorizontalInset
        let trailingChromeClearance = metrics?.trailingChromeClearance ?? 0
        let styled = content.onGeometryChange(for: Metrics.self) { proxy in
            if !isDuoFullWidthDisplay && sizeClass == .compact {
                let width = max(
                    proxy.size.width - max(proxy.safeAreaInsets.leading, 0) - max(proxy.safeAreaInsets.trailing, 0),
                    0
                ).rounded(.down)
                let compactSize = CGSize(width: width, height: proxy.size.height)
                return Metrics(
                    leadingMargin: AdaptiveLayoutPolicy.standardPageLeadingMargin(
                        containerSize: compactSize, horizontalSizeClass: sizeClass,
                        explicitBaseInset: explicitBaseInset, maxContentWidth: maxContentWidth,
                        adaptiveEnabled: true),
                    trailingChromeClearance: 0)
            }
            let safeSize = AdaptiveLayoutPolicy.safeContentSize(for: proxy)
            return Metrics(
                leadingMargin: AdaptiveLayoutPolicy.standardPageLeadingMargin(
                    containerSize: safeSize, horizontalSizeClass: sizeClass, explicitBaseInset: explicitBaseInset,
                    maxContentWidth: maxContentWidth, adaptiveEnabled: true),
                trailingChromeClearance: AdaptiveLayoutPolicy.duoFoldedContentMarginsTrailingClearance(for: proxy))
        } action: { newMetrics in
            if metrics != newMetrics { metrics = newMetrics }
        }.contentMargins(.leading, leadingMargin, for: .scrollContent).contentMargins(
            .trailing, leadingMargin + trailingChromeClearance, for: .scrollContent
        )
        if isDuoFullWidthDisplay {
            styled.background {
                DuoCoverTrailingSafeAreaNeutralizer(isActive: true)
                    .frame(width: 0, height: 0).allowsHitTesting(false)
            }.ignoresSafeArea(.container, edges: .trailing)
        } else {
            styled
        }
    }
}

extension View {
    func standardPageHorizontalContentMargins(
        _ inset: CGFloat? = nil, maxContentWidth: CGFloat = AdaptiveLayoutPolicy.formListMaxWidth
    ) -> some View {
        modifier(StandardPageHorizontalContentMarginsModifier(baseInset: inset, maxContentWidth: maxContentWidth))
    }
}

enum CommentTypography { static let bodyLineSpacing: CGFloat = 3 }

enum CommentPalette {
    static let bodyTextUI = dynamicColor(
        light: UIColor(red: 20 / 255, green: 20 / 255, blue: 22 / 255, alpha: 1),
        lightHighContrast: .black,
        dark: UIColor(red: 242 / 255, green: 242 / 255, blue: 247 / 255, alpha: 1),
        darkHighContrast: .white)
    static let authorNameUI = metaColor(lightAlpha: 0.88, lightHighContrastAlpha: 0.96, darkAlpha: 0.86, darkHighContrastAlpha: 0.96)
    static let previewAuthorNameUI = metaColor(lightAlpha: 0.78, lightHighContrastAlpha: 0.88, darkAlpha: 0.74, darkHighContrastAlpha: 0.88)
    static let replyActionUI = metaColor(lightAlpha: 0.82, lightHighContrastAlpha: 0.92, darkAlpha: 0.80, darkHighContrastAlpha: 0.92)
    static let secondaryMetaUI = metaColor(lightAlpha: 0.78, lightHighContrastAlpha: 0.88, darkAlpha: 0.74, darkHighContrastAlpha: 0.86)
    static let tertiaryMetaUI = metaColor(lightAlpha: 0.56, lightHighContrastAlpha: 0.72, darkAlpha: 0.52, darkHighContrastAlpha: 0.70)
    static var bodyText: Color { Color(uiColor: bodyTextUI) }
    static var authorName: Color { Color(uiColor: authorNameUI) }
    static var previewAuthorName: Color { Color(uiColor: previewAuthorNameUI) }
    static var replyAction: Color { Color(uiColor: replyActionUI) }
    static var secondaryMeta: Color { Color(uiColor: secondaryMetaUI) }
    static var tertiaryMeta: Color { Color(uiColor: tertiaryMetaUI) }
    private static func metaColor(
        lightAlpha: CGFloat, lightHighContrastAlpha: CGFloat, darkAlpha: CGFloat, darkHighContrastAlpha: CGFloat
    ) -> UIColor {
        dynamicColor(
            light: UIColor(red: 60 / 255, green: 60 / 255, blue: 67 / 255, alpha: lightAlpha),
            lightHighContrast: UIColor(red: 60 / 255, green: 60 / 255, blue: 67 / 255, alpha: lightHighContrastAlpha),
            dark: UIColor(red: 235 / 255, green: 235 / 255, blue: 245 / 255, alpha: darkAlpha),
            darkHighContrast: UIColor(red: 235 / 255, green: 235 / 255, blue: 245 / 255, alpha: darkHighContrastAlpha))
    }
    private static func dynamicColor(
        light: UIColor, lightHighContrast: UIColor, dark: UIColor, darkHighContrast: UIColor
    ) -> UIColor {
        UIColor { traits in
            let isHigh = traits.accessibilityContrast == .high
            if traits.userInterfaceStyle == .dark { return isHigh ? darkHighContrast : dark }
            return isHigh ? lightHighContrast : light
        }
    }
}

struct CommentBodyText: View {
    @Environment(\.appThemeTintColor) private var appTintColor
    let content: CommentContent?
    var font: Font = .subheadline
    var textColor: Color = CommentPalette.bodyText
    var emoteSize: CGFloat = 22
    var leadingName: String? = nil
    var leadingNameColor: Color = CommentPalette.previewAuthorName
    var linkColor: Color? = nil
    var showsLeadingUPBadge = false
    var showsLinkButtons = true
    var typographyRole: AppTypography.Role? = .commentBody
    var leadingNameTypographyRole: AppTypography.Role? = nil
    var onNonLinkTap: (() -> Void)? = nil
    var onExpand: (() -> Void)? = nil
    var body: some View {
        BiliEmoteText(
            content: content, font: font, textColor: textColor, emoteSize: emoteSize, leadingName: leadingName,
            leadingNameColor: leadingNameColor, linkColor: linkColor ?? appTintColor,
            showsLeadingUPBadge: showsLeadingUPBadge, lineSpacing: CommentTypography.bodyLineSpacing,
            showsLinkButtons: showsLinkButtons, typographyRole: typographyRole,
            leadingNameTypographyRole: leadingNameTypographyRole, onNonLinkTap: onNonLinkTap, onExpand: onExpand)
    }
}
