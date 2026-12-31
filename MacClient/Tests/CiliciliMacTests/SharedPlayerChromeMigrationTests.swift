import XCTest
import SwiftUI
@testable import CiliciliMac

func sharedPlayerChromeFixtures(_ check:(Bool,String)->Void) {
    let testCases:[(CGFloat,CGFloat,Bool,CGFloat,CGFloat)] = [
        (1200,700,true,44,17),
        (900,500,true,44,17),
        (1000,600,false,44,18),
        (700,400,false,38,16),
        (400,225,false,32,14)
    ]
    for (width,height,fullscreen,control,icon) in testCases {
        let metrics=PlayerNativeControlMetrics.adaptiveDesktop(for:CGSize(width:width,height:height),isFullscreen:fullscreen)
        check(metrics.controlHeight==control,"accepted iPad geometry tier")
        check(metrics.iconSize==icon,"accepted iPad glyph scale")
        if fullscreen {
            check(PlayerFullscreenChromeMetricsPolicy.topBarControlHeight(metrics:metrics,isFullscreen:true)==metrics.controlHeight,
                  "top and bottom fullscreen chrome heights match")
            check(PlayerFullscreenChromeMetricsPolicy.topBarIconSize(diameter:metrics.controlHeight,metrics:metrics,usesIndependentGlass:true)==metrics.iconSize,
                  "top and bottom fullscreen icon sizes match")
        }
        check(metrics.controlSpacing>0 && metrics.progressControlHeight>0,"valid control geometry")
        check(metrics.maxChromeWidth.map{$0<=960} ?? true,"shared bounded chrome")
    }
    let fullOrder = PlayerShelfTabAlignmentPolicy.orderedSections(hasWatching: true, hasChapters: true, hasEpisodes: true)
    check(fullOrder == [.info, .watching, .chapters, .episodes], "episodes stays rightmost in full shelf order")
    check(PlayerShelfTabAlignmentPolicy.orderedSections(hasWatching: false, hasChapters: true, hasEpisodes: true) == [.info, .chapters, .episodes], "episodes stays rightmost without watching")
    check(PlayerShelfTabAlignmentPolicy.orderedSections(hasWatching: true, hasChapters: false, hasEpisodes: true) == [.info, .watching, .episodes], "episodes stays rightmost without chapters")
    check(!PlayerShelfTabAlignmentPolicy.showsInlineCloseButton, "shelf omits trailing close button")
    check(!PlayerShelfTabAlignmentPolicy.usesOuterTabWrapper, "shelf tabs are independent capsules without outer wrapper")
    check(PlayerShelfTabAlignmentPolicy.usesSolidWhiteSelectionPill(isSelected: true), "selected shelf tab uses solid white pill")
    check(!PlayerShelfTabAlignmentPolicy.usesSolidWhiteSelectionPill(isSelected: false), "unselected shelf tab stays dark glass")
    check(PlayerNativeSelectorPresentation.speedTitle(rate:1)=="倍速","normal speed matches mobile button")
    check(PlayerNativeSelectorPresentation.speedTitle(rate:1.25).hasSuffix("x"),"selected speed label")
    check(PlayerNativeSelectorPresentation.fontSize(iconSize:15)==13,"selector uses mature mobile glyph size")
    check(PlayerNativeSelectorPresentation.fontSize(iconSize:10)==12,"selector minimum")
    check(PlayerClearGlassLegibilityPolicy.dimmingBackingOpacity==0.35,"shared original clear glass contrast")
    check(PlayerClearGlassLegibilityPolicy.reducedTransparencyBackingOpacity==0.82,"shared reduced transparency")
    check(PlayerClearGlassLegibilityPolicy.reducedTransparencyBorderOpacity==0.36,"shared high-contrast edge")
}
final class SharedPlayerChromeMigrationTests:XCTestCase {
    func testNativeMacAdapterUsesSharedMobileGeometry() { sharedPlayerChromeFixtures { XCTAssertTrue($0,$1) } }
}
