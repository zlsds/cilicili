import CoreGraphics

nonisolated enum SharedFeedHeaderLayout {
    enum Page: String, CaseIterable, Sendable {
        case recommend = "推荐"
        case popular = "热门"
        case dynamic = "动态"
        case profile = "我的"

        var allowsColumnDensity: Bool {
            self == .recommend || self == .popular
        }
    }

    // The width cap includes both horizontal insets.
    static let maxWidth: CGFloat = 1360
    static let horizontalInset: CGFloat = 24
    static let verticalInset: CGFloat = 12
    static let itemSpacing: CGFloat = 12
    static let macRefreshDiameter: CGFloat = 40
    static let titleRole: AppTypography.Role = .pageTitle
}
