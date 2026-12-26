import AppKit
import Metal
import QuartzCore
import SwiftUI

/// One-shot actual presentation observation. Arm only after the matching playback-restart
/// event; it is a conservative observed presentation latency, not a decoded-video PTS proof.
nonisolated final class MacMeasuredMetalLayer:CAMetalLayer,@unchecked Sendable{
    struct PresentationStats:Sendable{
        let presented:Int
        let windowMs:Double
        let fps:Double
        let p50Ms:Double?
        let p95Ms:Double?
        let maxMs:Double?
        let ge40:Int
        let ge60:Int
    }
    private let observationLock=NSLock()
    private var observation:(UUID,@Sendable(UUID,CFTimeInterval)->Void)?
    private var qualifiedObservation:(UUID,Double,@Sendable(UUID,Double,Double)->Void)?
    private var statsID:UUID?
    private var statsStartTime:CFTimeInterval?
    private var lastPresentedTime:CFTimeInterval?
    private var presentedCount=0
    private var intervals=[Double]()
    private var ge40Count=0
    private var ge60Count=0
    func arm(id:UUID,handler:@escaping @Sendable(UUID,CFTimeInterval)->Void){
        observationLock.withLock{
            observation=(id,handler)
            statsID=id
            statsStartTime=nil
            lastPresentedTime=nil
            presentedCount=0
            intervals.removeAll(keepingCapacity:true)
            ge40Count=0
            ge60Count=0
        }
    }
    func armQualified(id:UUID,at:Double,handler:@escaping @Sendable(UUID,Double,Double)->Void){
        observationLock.withLock{qualifiedObservation=(id,at,handler)}
    }
    func cancelQualified(){
        observationLock.withLock{qualifiedObservation=nil}
    }
    func clear(){
        observationLock.withLock{
            observation=nil
            qualifiedObservation=nil
            statsID=nil
            statsStartTime=nil
            lastPresentedTime=nil
            presentedCount=0
            intervals.removeAll(keepingCapacity:false)
            ge40Count=0
            ge60Count=0
        }
    }
    func snapshot(for id:UUID)->PresentationStats?{
        observationLock.withLock{
            guard statsID==id,let start=statsStartTime,let last=lastPresentedTime,presentedCount>0 else{return nil}
            let winMs=max(0,(last-start)*1000)
            let fps=winMs>0 ? Double(max(0,presentedCount-1))/(winMs/1000) : 0
            let sorted=intervals.sorted()
            func pct(_ f:Double)->Double?{
                guard !sorted.isEmpty else{return nil}
                let idx=max(0,min(sorted.count-1,Int(ceil(Double(sorted.count)*f))-1))
                return sorted[idx]
            }
            return .init(presented:presentedCount,windowMs:winMs,fps:fps,p50Ms:pct(0.5),p95Ms:pct(0.95),maxMs:sorted.last,ge40:ge40Count,ge60:ge60Count)
        }
    }
    override func nextDrawable()->CAMetalDrawable?{
        let drawable=super.nextDrawable()
        guard let drawable else{return nil}
        let captured=observationLock.withLock{(statsID,qualifiedObservation)}
        guard captured.0 != nil || captured.1 != nil else{return drawable}
        drawable.addPresentedHandler{[weak self] presented in
            let ts=presented.presentedTime,observedAt=CACurrentMediaTime()
            guard let self,ts.isFinite,ts>0 else{return}
            let callbacks=self.observationLock.withLock{()->((UUID,(@Sendable(UUID,CFTimeInterval)->Void))?,(UUID,(@Sendable(UUID,Double,Double)->Void))?) in
                var normal:(UUID,(@Sendable(UUID,CFTimeInterval)->Void))?
                var qualified:(UUID,(@Sendable(UUID,Double,Double)->Void))?
                if let id=captured.0,self.statsID==id{
                    if self.statsStartTime==nil{self.statsStartTime=ts}
                    if let prev=self.lastPresentedTime,ts>prev{
                        let dtMs=(ts-prev)*1000
                        if self.intervals.count>=1200{self.intervals.removeFirst(self.intervals.count-1199)}
                        self.intervals.append(dtMs)
                        if dtMs>=40-0.000001{self.ge40Count+=1}
                        if dtMs>=60-0.000001{self.ge60Count+=1}
                    }
                    self.lastPresentedTime=ts;self.presentedCount+=1
                    if let current=self.observation,current.0==id{normal=(id,current.1);self.observation=nil}
                }
                if let snapshot=captured.1,let current=self.qualifiedObservation,
                   current.0==snapshot.0,current.1==snapshot.1,
                   StartupDrawableQualification.acceptsDrawable(presentedAt:ts,armedAt:current.1,observedAt:observedAt){
                    qualified=(current.0,current.2);self.qualifiedObservation=nil
                }
                return(normal,qualified)
            }
            if let (id,callback)=callbacks.0{callback(id,ts)}
            if let (id,callback)=callbacks.1{callback(id,ts,observedAt)}
        }
        return drawable
    }
}

/// Native backing surface for the future shared libmpv lifecycle. The layer stays owned by the
/// view; a runtime owner must retain it until mpv has stopped and acknowledged detach.
/// This is deliberately not connected to the AVKit compatibility player.
@MainActor final class MacMPVMetalHostView: NSView {
    var onDrawableChange: ((CGSize) -> Void)?
    var onWindowAttachment: ((Bool) -> Void)?
    var onPlaybackInput: ((MacPlaybackInputCommand) -> Bool)?
    var onPointerActivity: (() -> Void)?
    var canConsumePlaybackSeek: (() -> Bool)?
    var playbackInputScope: MacPlaybackInputScope? {
        didSet { if oldValue != playbackInputScope { scrub.reset() } }
    }
    private var pointerTracking: NSTrackingArea?
    private var scrub = MacTrackpadScrubAccumulator()
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let pointerTracking { removeTrackingArea(pointerTracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited],
            owner: self, userInfo: nil)
        addTrackingArea(area)
        pointerTracking = area
    }

    override func mouseEntered(with event: NSEvent) { onPointerActivity?() }
    override func mouseMoved(with event: NSEvent) { onPointerActivity?() }

    override func mouseDown(with event: NSEvent) {
        // Focus only after a deliberate click in the video, never on a search
        // field, a menu, or a window activation. Native titlebar double-click is separate.
        window?.makeFirstResponder(self)
        onPointerActivity?()
        if event.clickCount == 2, onPlaybackInput?(.toggleFullscreen) == true { return }
        super.mouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        let modified = !event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
        guard let command = MacPlaybackKeyPolicy.command(keyCode: event.keyCode, modified: modified, repeated: event.isARepeat),
            onPlaybackInput?(command) == true else { super.keyDown(with: event); return }
        onPointerActivity?()
    }

    override func scrollWheel(with event: NSEvent) {
        guard canConsumePlaybackSeek?() == true else {
            scrub.reset()
            super.scrollWheel(with: event)
            return
        }
        let result = scrub.handle(event)
        if result.consumed { onPointerActivity?() }
        if let seek = result.seek { _ = onPlaybackInput?(.seek(seek)) }
        if !result.consumed { super.scrollWheel(with: event) }
    }
    private var lastSize: CGSize?
    private var lastAttached = false
    var metalLayer: MacMeasuredMetalLayer { layer as! MacMeasuredMetalLayer } // supplied exclusively in makeBackingLayer

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }
    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
    }
    override func makeBackingLayer() -> CALayer {
        let layer = MacMeasuredMetalLayer()
        layer.device = MTLCreateSystemDefaultDevice()
        layer.isOpaque = true
        layer.framebufferOnly = true
        layer.maximumDrawableCount = 3
        layer.presentsWithTransaction = false
        layer.backgroundColor = NSColor.black.cgColor
        return layer
    }
    override func layout() {
        super.layout()
        synchronizeSurface()
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let attached = window != nil
        if lastAttached != attached {
            lastAttached = attached
            if !attached { lastSize = nil; scrub.reset() }
            onWindowAttachment?(attached)
        }
        synchronizeSurface()
    }
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        synchronizeSurface()
    }
    func synchronizeSurface() {
        guard let window, let metal = layer as? CAMetalLayer else { return }
        let rect = convertToBacking(bounds)
        guard let pixels = Self.pixelSize(width:rect.width,height:rect.height) else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metal.contentsScale = window.backingScaleFactor
        if metal.drawableSize != pixels { metal.drawableSize = pixels }
        CATransaction.commit()
        if lastSize != pixels {
            lastSize = pixels
            onDrawableChange?(pixels)
        }
    }
    nonisolated static func pixelSize(width:CGFloat,height:CGFloat) -> CGSize? {
        guard width.isFinite, height.isFinite, width >= 2, height >= 2 else { return nil }
        return CGSize(width:width.rounded(.down),height:height.rounded(.down))
    }
}
