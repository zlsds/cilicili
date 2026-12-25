import SwiftUI
import AppKit
// Only this visible scrub strip consumes precise horizontal finger movement. Vertical
// wheel events go to the scroll view, and inertia never causes a delayed second seek.
struct ScrubStrip: NSViewRepresentable {
    let onSeek: (Double) -> Void
    func makeNSView(context: Context) -> Surface { let v = Surface(); v.onSeek = onSeek; return v }
    func updateNSView(_ nsView: Surface, context: Context) { nsView.onSeek = onSeek }
    final class Surface: NSView {
        var onSeek: ((Double)->Void)?
        private var dx = 0.0, dy = 0.0
        private var engaged = false, vertical = false
        override func scrollWheel(with e:NSEvent) {
            guard e.hasPreciseScrollingDeltas, e.momentumPhase.isEmpty, !e.phase.isEmpty else { super.scrollWheel(with:e); return }
            if e.phase.contains(.began) { dx = 0; dy = 0; engaged = false; vertical = false }
            if e.phase.contains(.cancelled) { dx = 0; dy = 0; engaged = false; vertical = false; return }
            dx += e.scrollingDeltaX; dy += e.scrollingDeltaY
            if !engaged && !vertical {
                if abs(dx) > 8 && abs(dx) > 1.5 * abs(dy) { engaged = true }
                else if abs(dy) > 8 { vertical = true }
            }
            if e.phase.contains(.ended) {
                if engaged { onSeek?(max(-120,min(120,-dx/6))) }
                dx = 0; dy = 0
            }
            if !engaged { super.scrollWheel(with:e) }
        }
    }
}
