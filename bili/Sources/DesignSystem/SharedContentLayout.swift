import CoreGraphics

nonisolated enum SharedContentLayout {
    static let readingLineHeightMultiple: CGFloat = 1.55
    static let readingMeasureInEm: ClosedRange<CGFloat> = 36...40
    static let readingColumnWidth: ClosedRange<CGFloat> = 480...720

    static func readingWidth(
        bodyPointSize: CGFloat, availableWidth: CGFloat, measureInEm: CGFloat = readingMeasureInEm.lowerBound
    ) -> CGFloat {
        let measure = min(max(measureInEm, readingMeasureInEm.lowerBound), readingMeasureInEm.upperBound)
        let target = min(max(bodyPointSize * measure, readingColumnWidth.lowerBound), readingColumnWidth.upperBound)
        return min(target, max(0, availableWidth))
    }

    enum ShellWidthClass: Equatable, Sendable {
        case compact, medium, expanded, wide

        static let mediumMinWidth: CGFloat = 600
        static let expandedMinWidth: CGFloat = 960
        static let wideMinWidth: CGFloat = 1280

        init(windowWidth: CGFloat) {
            if windowWidth >= Self.wideMinWidth {
                self = .wide
            } else if windowWidth >= Self.expandedMinWidth {
                self = .expanded
            } else if windowWidth >= Self.mediumMinWidth {
                self = .medium
            } else {
                self = .compact
            }
        }
    }

    static let playbackTwoColumnMinWidth: CGFloat = 952
    static let playbackTwoColumnLargeTextMinWidth: CGFloat = 1081
    static let playbackMainColumnMinWidth: CGFloat = 560
    static let playbackSideColumnMinWidth: CGFloat = 320
    static let playbackColumnSpacing: CGFloat = 16

    static func playbackAllowsTwoColumns(contentWidth: CGFloat, isLargeText: Bool) -> Bool {
        contentWidth >= (isLargeText ? playbackTwoColumnLargeTextMinWidth : playbackTwoColumnMinWidth)
    }

    static let dynamicTwoColumnMinWidth: CGFloat = 780
    static let dynamicTwoColumnMaxWidth: CGFloat = 1160

    static func dynamicImageColumnCount(imageCount: Int) -> Int {
        switch imageCount {
        case ...0: 0
        case 1: 1
        case 2, 4: 2
        default: 3
        }
    }
}

nonisolated enum SharedBrandTextColor {
    static let lightRGB: UInt32 = 0xAB2D58
    static let darkRGB: UInt32 = 0xFB7299
    static let darkElevatedRGB: UInt32 = 0xFF85AF
}
