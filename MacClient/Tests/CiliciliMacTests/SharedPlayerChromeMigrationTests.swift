import XCTest
import SwiftUI
@testable import CiliciliMac

func sharedPlayerChromeFixtures(_ check:(Bool,String)->Void) {
    let testCases:[(CGFloat,CGFloat,Bool,CGFloat,CGFloat)] = [
        (1200,700,true,36,16),
        (900,500,true,36,15),
        (1000,600,false,44,18),
        (700,400,false,38,16),
        (400,225,false,32,14)
    ]
    for (width,height,fullscreen,control,icon) in testCases {
        let metrics=PlayerNativeControlMetrics.adaptiveDesktop(for:CGSize(width:width,height:height),isFullscreen:fullscreen)
        check(metrics.controlHeight==control,"accepted iPad geometry tier")
        check(metrics.iconSize==icon,"accepted iPad glyph scale")
        check(metrics.controlSpacing>0 && metrics.progressControlHeight>0,"valid control geometry")
        check(metrics.maxChromeWidth.map{$0<=960} ?? true,"shared bounded chrome")
    }
    check(PlayerNativeSelectorPresentation.speedTitle(rate:1)=="倍速","normal speed matches mobile button")
    check(PlayerNativeSelectorPresentation.speedTitle(rate:1.25).hasSuffix("x"),"selected speed label")
    check(PlayerNativeSelectorPresentation.fontSize(iconSize:15)==13,"selector uses mature mobile glyph size")
    check(PlayerNativeSelectorPresentation.fontSize(iconSize:10)==12,"selector minimum")
    check(PlayerClearGlassLegibilityPolicy.dimmingBackingOpacity==0.35,"shared original clear glass contrast")
    check(PlayerClearGlassLegibilityPolicy.reducedTransparencyBackingOpacity==0.82,"shared reduced transparency")
    check(PlayerClearGlassLegibilityPolicy.reducedTransparencyBorderOpacity==0.36,"shared high-contrast edge")
    check(!PlayerShelfTabAlignmentPolicy.showsInlineCloseButton,"shelf omits trailing close chevron")
    check(PlayerShelfTabAlignmentPolicy.resolvedPlaySlotWidth(isShelfExpanded:false,showsPlay:true,controlHeight:36,spacing:8)==44,"collapsed play slot keeps spacing")
    check(PlayerShelfTabAlignmentPolicy.resolvedPlaySlotWidth(isShelfExpanded:true,showsPlay:true,controlHeight:36,spacing:8)==0,"expanded shelf aligns tabs flush-left")
}
final class SharedPlayerChromeMigrationTests:XCTestCase {
    func testEmbeddedControlsReturnToCanvasEdgesAfterWindowLayoutChanges() {
        // A window can transiently report zero/narrow bounds on deactivation.
        // Placement is derived from the new canvas every time, independent of
        // playback/pause, and never retains an obsolete nested glass proposal.
        let wide = CGSize(width: 850, height: 480)
        let before = PlayerNativeControlMetrics.adaptiveDesktop(for: wide, isFullscreen:false)
        let transient = PlayerNativeControlMetrics.adaptiveDesktop(for: .zero, isFullscreen:false)
        let compact = PlayerNativeControlMetrics.adaptiveDesktop(for: CGSize(width: 420,height:260),isFullscreen:false)
        let returned = PlayerNativeControlMetrics.adaptiveDesktop(for: wide,isFullscreen:false)
        XCTAssertTrue(before.alignsEmbeddedTransportToContainer)
        XCTAssertEqual(before.embeddedTransportContentWidth, 810)
        XCTAssertNil(before.maxTransportChromeWidth)
        XCTAssertTrue(transient.alignsEmbeddedTransportToContainer)
        XCTAssertNil(transient.embeddedTransportContentWidth)
        XCTAssertNil(transient.maxTransportChromeWidth)
        XCTAssertTrue(compact.alignsEmbeddedTransportToContainer)
        XCTAssertEqual(compact.embeddedTransportContentWidth, 380)
        XCTAssertNil(compact.maxTransportChromeWidth)
        XCTAssertEqual(returned,before)
        let changed = PlayerNativeControlMetrics.adaptiveDesktop(for:CGSize(width:1000,height:550),isFullscreen:false)
        XCTAssertEqual(changed.embeddedTransportContentWidth,960)
        let fullscreen = PlayerNativeControlMetrics.adaptiveDesktop(for:wide,isFullscreen:true)
        XCTAssertFalse(fullscreen.alignsEmbeddedTransportToContainer)
        XCTAssertNil(fullscreen.embeddedTransportContentWidth)
        XCTAssertNil(fullscreen.maxTransportChromeWidth)
    }
    func testNativeMacAdapterUsesSharedMobileGeometry() { sharedPlayerChromeFixtures { XCTAssertTrue($0,$1) } }
}
