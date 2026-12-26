import XCTest
@testable import CiliciliMac
final class ShortcutTests:XCTestCase {
    func testDefaultsAndRejects() {
        var m=KeyMap(); XCTAssertEqual(m.values.count,DesktopCommand.allCases.count)
        XCTAssertFalse(m.set(BindingKey(","),for:.openFile))
        XCTAssertFalse(m.set(BindingKey("q"),for:.openFile))
        XCTAssertFalse(m.set(BindingKey("2"),for:.openFile))
        XCTAssertTrue(m.set(BindingKey("b",option:true),for:.openFile))
        XCTAssertEqual(KeyMap(data:m.data).values,m.values)
    }

    func testPlayerPresentationAndKeyPolicy() {
        var p = PlayerFullscreenPresentation()
        p.enter(hasMedia: false)
        XCTAssertFalse(p.isActive)
        p.enter(hasMedia: true)
        XCTAssertTrue(p.isActive)
        p.enter(hasMedia: true)
        XCTAssertTrue(p.isActive)
        p.exit()
        XCTAssertFalse(p.isActive)

        XCTAssertEqual(MacPlaybackKeyPolicy.command(keyCode: 49, modified: false, repeated: false), .togglePlayback)
        XCTAssertEqual(MacPlaybackKeyPolicy.command(keyCode: 49, modified: false, repeated: true), .ignore)
        XCTAssertEqual(MacPlaybackKeyPolicy.command(keyCode: 123, modified: false, repeated: false), .seek(-10))
        XCTAssertEqual(MacPlaybackKeyPolicy.command(keyCode: 124, modified: false, repeated: false), .seek(10))
        XCTAssertEqual(MacPlaybackKeyPolicy.command(keyCode: 53, modified: false, repeated: false), .exitPlayerFullscreen)
        XCTAssertNil(MacPlaybackKeyPolicy.command(keyCode: 49, modified: true, repeated: false))
    }

    @MainActor func testGestureAdapterSingleCommitAndReset() {
        var adapter = MacPlayerGestureAdapter()
        let activation = UUID()
        let context = MacPlayerGestureContext(
            activationID: activation,
            scope: .init(mediaID: "bv1", cid: 1, isReady: true),
            windowIsKey: true, videoSurfaceEligible: true, canSeek: true,
            canPinchFullscreen: true, isPlayerFullscreen: false,
            position: 20, duration: 100, surfaceWidth: 400
        )
        _ = adapter.scroll(.init(phase: .began, precise: true, deltaX: 0, deltaY: 0, invertedFromDevice: true, timestamp: 1), context: context)
        let preview = adapter.scroll(.init(phase: .changed, precise: true, deltaX: -24, deltaY: 0, invertedFromDevice: true, timestamp: 1.1), context: context)
        XCTAssertTrue(preview.consumed)
        XCTAssertNotNil(preview.previewSeconds)
        XCTAssertNil(preview.committedSeconds)
        let end = adapter.scroll(.init(phase: .ended, precise: true, deltaX: 0, deltaY: 0, invertedFromDevice: true, timestamp: 1.2), context: context)
        XCTAssertEqual(end.committedSeconds, preview.previewSeconds)
        XCTAssertTrue(end.clearPreview)
        let dup = adapter.scroll(.init(phase: .ended, precise: true, deltaX: 0, deltaY: 0, invertedFromDevice: true, timestamp: 1.3), context: context)
        XCTAssertNil(dup.committedSeconds)

        _ = adapter.scroll(.init(phase: .began, precise: true, deltaX: 0, deltaY: 0, invertedFromDevice: true, timestamp: 2), context: context)
        _ = adapter.scroll(.init(phase: .changed, precise: true, deltaX: -24, deltaY: 0, invertedFromDevice: true, timestamp: 2.1), context: context)
        let reset = adapter.reset()
        XCTAssertTrue(reset.clearPreview)
        XCTAssertNil(reset.committedSeconds)
    }

    @MainActor func testWindowStateGesturePreviewDoesNotTouchSliderEditing() {
        let state = WindowState()
        state.duration = 120
        state.position = 30
        state.ready = true
        state.updateGesturePreview(55)
        XCTAssertEqual(state.gesturePreviewSeconds, 55)
        XCTAssertFalse(state.editingSeek)
        XCTAssertEqual(state.sliderValue, 0)
        state.updateGesturePreview(nil)
        XCTAssertNil(state.gesturePreviewSeconds)
        XCTAssertFalse(state.editingSeek)
        state.enterPlayerFullscreen()
        XCTAssertFalse(state.isPlayerFullscreen)
        state.fileTitle = "sample.mp4"
        state.enterPlayerFullscreen()
        XCTAssertTrue(state.isPlayerFullscreen)
        state.exitPlayerFullscreen()
        XCTAssertFalse(state.isPlayerFullscreen)
    }
}
