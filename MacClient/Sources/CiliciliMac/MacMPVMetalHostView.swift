import AppKit
import Metal
import QuartzCore
import SwiftUI

/// Diagnostic-only raw drawable evidence, independent of qualified advancement.
nonisolated struct MacRawDrawableObservation: Sendable {
    static var experimentEnabled:Bool {
#if DEBUG
        UserDefaults.standard.bool(forKey:"experimentalRawDrawableObservation")
#else
        false
#endif
    }
    enum Kind: String, Sendable { case firstAfterNativeLoadfile, firstPresentedAfterNativeReady }
    struct Ticket: Equatable, Sendable { let id: UUID; let armedAt: Double }
    struct Sample: Sendable {
        let kind: Kind
        let ticket: Ticket
        let checkoutAt, presentedAt, observedAt: Double
        let readyAt: Double?
        static let presentationEvidence = "unverifiedDrawableNotVideoPTS"
    }
    let ticket: Ticket
    private(set) var readyAt: Double?
    private var firstEmitted = false
    private var afterReadyEmitted = false
    var finished: Bool { firstEmitted && afterReadyEmitted }
    init(id: UUID, armedAt: Double) { ticket = .init(id: id, armedAt: armedAt) }
    mutating func markReady(id: UUID, at: Double) {
        guard id == ticket.id, readyAt == nil, at.isFinite, at >= ticket.armedAt else { return }
        readyAt = at
    }
    func acceptsCheckout(at: Double) -> Bool {
        !finished && at.isFinite && at >= ticket.armedAt && at - ticket.armedAt <= 30
    }
    mutating func observe(ticket captured: Ticket, checkoutAt: Double, presentedAt: Double, observedAt: Double) -> [Sample] {
        guard captured == ticket, acceptsCheckout(at: checkoutAt),
              StartupDrawableQualification.acceptsDrawable(presentedAt: presentedAt, armedAt: checkoutAt, observedAt: observedAt),
              observedAt - ticket.armedAt <= 30 else { return [] }
        var result: [Sample] = []
        func sample(_ kind: Kind) -> Sample {
            .init(kind: kind, ticket: ticket, checkoutAt: checkoutAt, presentedAt: presentedAt, observedAt: observedAt, readyAt: readyAt)
        }
        if !firstEmitted {
            firstEmitted = true
            result.append(sample(.firstAfterNativeLoadfile))
        }
        // Capture a drawable already checked out before the gate if it
        // actually presents afterwards; never require another fresh GPU draw.
        if !afterReadyEmitted, let readyAt, presentedAt >= readyAt {
            afterReadyEmitted = true
            result.append(sample(.firstPresentedAfterNativeReady))
        }
        return result
    }
}

/// One-shot actual presentation observation. Arm only after the matching playback-restart
/// event; it is a conservative observed presentation latency, not a decoded-video PTS proof.
nonisolated final class MacMeasuredMetalLayer:CAMetalLayer,@unchecked Sendable{
    struct PresentationStats:Sendable, Equatable{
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
    private var prearmedQualifiedID:UUID?
    private var qualifiedObservation:(UUID,Double,@Sendable(UUID,Double,Double)->Void)?
    private var rawObservation: (state: MacRawDrawableObservation, handler: @Sendable(MacRawDrawableObservation.Sample)->Void)?
    private var statsID:UUID?
    private var statsStartTime:CFTimeInterval?
    private var lastPresentedTime:CFTimeInterval?
    private var presentedCount=0
    private static let intervalRingCapacity = 1200
    private var intervalRing = [Double](repeating: 0, count: 1200)
    private var intervalWriteIndex = 0
    private var intervalCount = 0
    private var ge40Count=0
    private var ge60Count=0
    func arm(id:UUID,handler:@escaping @Sendable(UUID,CFTimeInterval)->Void){
        observationLock.withLock{
            observation=(id,handler)
            statsID=id
            statsStartTime=nil
            lastPresentedTime=nil
            presentedCount=0
            intervalWriteIndex=0
            intervalCount=0
            ge40Count=0
            ge60Count=0
        }
    }
    func prearmQualified(id:UUID){
        observationLock.withLock{
            prearmedQualifiedID=id
            if qualifiedObservation?.0 != id { qualifiedObservation=nil }
        }
    }
    func armQualified(id:UUID,at:Double,handler:@escaping @Sendable(UUID,Double,Double)->Void){
        observationLock.withLock{
            prearmedQualifiedID=id
            qualifiedObservation=(id,at,handler)
        }
    }
    func cancelPrearmedQualified(id:UUID){
        observationLock.withLock{
            if prearmedQualifiedID==id { prearmedQualifiedID=nil }
            if qualifiedObservation?.0==id { qualifiedObservation=nil }
        }
    }
    func armRaw(id: UUID, at: Double, handler: @escaping @Sendable(MacRawDrawableObservation.Sample)->Void) {
        observationLock.withLock { rawObservation = (.init(id:id,armedAt:at),handler) }
    }
    func markRawReady(id: UUID, at: Double) {
        observationLock.withLock { rawObservation?.state.markReady(id:id,at:at) }
    }
    func cancelRaw(id: UUID) {
        observationLock.withLock { if rawObservation?.state.ticket.id == id { rawObservation = nil } }
    }
    #if DEBUG
    func debugRawObservationTicket() -> MacRawDrawableObservation.Ticket? {
        observationLock.withLock { rawObservation?.state.ticket }
    }
    func debugCheckoutQualifiedOwnerID() -> UUID? {
        observationLock.withLock { qualifiedObservation?.0 ?? prearmedQualifiedID }
    }
    @discardableResult
    func debugDeliverQualifiedPresentation(checkoutOwnerID: UUID, presentedAt: Double, observedAt: Double) -> Bool {
        guard presentedAt.isFinite, presentedAt > 0 else { return false }
        let qualified: (UUID, @Sendable (UUID, Double, Double) -> Void)? = observationLock.withLock {
            guard let current = self.qualifiedObservation,
                  current.0 == checkoutOwnerID,
                  StartupDrawableQualification.acceptsDrawable(
                      presentedAt: presentedAt,
                      armedAt: current.1,
                      observedAt: observedAt)
            else { return nil }
            self.qualifiedObservation = nil
            if self.prearmedQualifiedID == checkoutOwnerID { self.prearmedQualifiedID = nil }
            return (current.0, current.2)
        }
        if let (id, callback) = qualified {
            callback(id, presentedAt, observedAt)
            return true
        }
        return false
    }
    #endif
    func cancelQualified(){
        observationLock.withLock{prearmedQualifiedID=nil;qualifiedObservation=nil;rawObservation=nil}
    }
    func clear(){
        observationLock.withLock{
            observation=nil
            prearmedQualifiedID=nil
            qualifiedObservation=nil
            rawObservation=nil
            statsID=nil
            statsStartTime=nil
            lastPresentedTime=nil
            presentedCount=0
            intervalWriteIndex=0
            intervalCount=0
            ge40Count=0
            ge60Count=0
        }
    }
    func snapshot(for id:UUID)->PresentationStats?{
        let raw: (presented: Int, start: CFTimeInterval, last: CFTimeInterval, ge40: Int, ge60: Int, samples: [Double])? = observationLock.withLock {
            guard statsID==id,let start=statsStartTime,let last=lastPresentedTime,presentedCount>0 else{return nil}
            let count = intervalCount
            var samples = [Double]()
            samples.reserveCapacity(count)
            if count == Self.intervalRingCapacity {
                samples.append(contentsOf: intervalRing[intervalWriteIndex..<Self.intervalRingCapacity])
                samples.append(contentsOf: intervalRing[0..<intervalWriteIndex])
            } else if count > 0 {
                samples.append(contentsOf: intervalRing[0..<count])
            }
            return (presentedCount, start, last, ge40Count, ge60Count, samples)
        }
        guard let raw else { return nil }
        let winMs=max(0,(raw.last-raw.start)*1000)
        let fps=winMs>0 ? Double(max(0,raw.presented-1))/(winMs/1000) : 0
        let sorted=raw.samples.sorted()
        func pct(_ f:Double)->Double?{
            guard !sorted.isEmpty else{return nil}
            let idx=max(0,min(sorted.count-1,Int(ceil(Double(sorted.count)*f))-1))
            return sorted[idx]
        }
        return .init(presented:raw.presented,windowMs:winMs,fps:fps,p50Ms:pct(0.5),p95Ms:pct(0.95),maxMs:sorted.last,ge40:raw.ge40,ge60:raw.ge60)
    }
    override func nextDrawable()->CAMetalDrawable?{
        let drawable=super.nextDrawable()
        guard let drawable else{return nil}
        let captured=observationLock.withLock{
            let checkoutAt = rawObservation != nil ? CACurrentMediaTime():0
            if let rawObservation, !rawObservation.state.acceptsCheckout(at:checkoutAt) { self.rawObservation=nil }
            return (statsID,qualifiedObservation?.0 ?? prearmedQualifiedID,rawObservation?.state.ticket,checkoutAt)
        }
        guard captured.0 != nil || captured.1 != nil || captured.2 != nil else{return drawable}
        drawable.addPresentedHandler{[weak self] presented in
            let ts=presented.presentedTime,observedAt=CACurrentMediaTime()
            guard let self,ts.isFinite,ts>0 else{return}
            let callbacks=self.observationLock.withLock{()->((UUID,(@Sendable(UUID,CFTimeInterval)->Void))?,(UUID,(@Sendable(UUID,Double,Double)->Void))?,([MacRawDrawableObservation.Sample],@Sendable(MacRawDrawableObservation.Sample)->Void)?) in
                var normal:(UUID,(@Sendable(UUID,CFTimeInterval)->Void))?
                var qualified:(UUID,(@Sendable(UUID,Double,Double)->Void))?
                if let id=captured.0,self.statsID==id{
                    if self.statsStartTime==nil{self.statsStartTime=ts}
                    if let prev=self.lastPresentedTime,ts>prev{
                        let dtMs=(ts-prev)*1000
                        self.intervalRing[self.intervalWriteIndex]=dtMs
                        self.intervalWriteIndex=(self.intervalWriteIndex+1) % Self.intervalRingCapacity
                        if self.intervalCount<Self.intervalRingCapacity{self.intervalCount+=1}
                        if dtMs>=40-0.000001{self.ge40Count+=1}
                        if dtMs>=60-0.000001{self.ge60Count+=1}
                    }
                    self.lastPresentedTime=ts;self.presentedCount+=1
                    if let current=self.observation,current.0==id{normal=(id,current.1);self.observation=nil}
                }
                if let ownerID=captured.1,let current=self.qualifiedObservation,
                   current.0==ownerID,
                   StartupDrawableQualification.acceptsDrawable(presentedAt:ts,armedAt:current.1,observedAt:observedAt){
                    qualified=(current.0,current.2);self.qualifiedObservation=nil
                    if self.prearmedQualifiedID==ownerID { self.prearmedQualifiedID=nil }
                }
                var raw: ([MacRawDrawableObservation.Sample], @Sendable(MacRawDrawableObservation.Sample)->Void)?
                if let capturedTicket=captured.2,var current=self.rawObservation,current.state.ticket==capturedTicket {
                    let samples=current.state.observe(ticket:capturedTicket,checkoutAt:captured.3,presentedAt:ts,observedAt:observedAt)
                    if !samples.isEmpty { raw=(samples,current.handler) }
                    self.rawObservation=current.state.finished ? nil:current
                }
                return(normal,qualified,raw)
            }
            // Raw sidecar is emitted once per kind, independent of the strict
            // qualified callback. No new draw or pacing sample is generated.
            if let (samples,callback)=callbacks.2{for sample in samples{callback(sample)}}
            if let (id,callback)=callbacks.0{callback(id,ts)}
            if let (id,callback)=callbacks.1{callback(id,ts,observedAt)}
        }
        return drawable
    }

    // Match iOS MPVMetalLayer: MoltenVK may request .resize on swapchain creation, which stretches
    // a stale drawable across fullscreen/exit bounds transitions. Always keep aspect fit.
    override var contentsGravity: CALayerContentsGravity {
        get { super.contentsGravity }
        set { super.contentsGravity = newValue == .resize ? .resizeAspect : newValue }
    }

    override var drawableSize: CGSize {
        get { super.drawableSize }
        set {
            guard newValue.width.isFinite, newValue.height.isFinite,
                  Int(newValue.width) > 1, Int(newValue.height) > 1
            else { return }
            super.drawableSize = newValue
        }
    }

    // Suppress implicit Core Animation transitions on bounds/position/contents during fullscreen resize.
    override func action(forKey event: String) -> (any CAAction)? { NSNull() }
}

/// Native backing surface for the future shared libmpv lifecycle. The layer stays owned by the
/// view; a runtime owner must retain it until mpv has stopped and acknowledged detach.
/// This is deliberately not connected to the AVKit compatibility player.
@MainActor final class MacMPVMetalHostView: NSView, NSGestureRecognizerDelegate {
    var onDrawableChange: ((CGSize) -> Void)?
    var onWindowAttachment: ((Bool) -> Void)?
    var retireStartupVideoHandoff: (() -> Void)?
    var onPlaybackInput: ((MacPlaybackInputCommand) -> Bool)?
    var onPointerActivity: (() -> Void)?
    var onGesturePreview: ((Double?) -> Void)?
    var onSpeedBoostEvent: ((MacPlayerSpeedBoostEvent) -> Void)?
    var gestureContextProvider: (() -> MacPlayerGestureContext?)?
    var speedBoostPhase: PlayerSpeedBoostPhase { gestureAdapter.speedBoostPhase }
    var speedBoostRate: Double { gestureAdapter.speedBoostRate }
    var isSpeedBoostLockHighlighted: Bool { gestureAdapter.isSpeedBoostLockHighlighted }
    private var _playbackInputActivationID: UUID?
    private var _playbackInputScope: MacPlaybackInputScope?
    var playbackInputActivationID: UUID? {
        get { _playbackInputActivationID }
        set {
            guard _playbackInputActivationID != newValue else { return }
            _playbackInputActivationID = newValue
            resetGestures(reason: .playerChanged)
        }
    }
    var playbackInputScope: MacPlaybackInputScope? {
        get { _playbackInputScope }
        set {
            guard _playbackInputScope != newValue else { return }
            let playbackChanged = _playbackInputScope?.mediaID != newValue?.mediaID
                || _playbackInputScope?.cid != newValue?.cid
            _playbackInputScope = newValue
            resetGestures(reason: playbackChanged ? .playerChanged : .systemInterrupted)
        }
    }
    func updateGestureBinding(activationID: UUID, scope: MacPlaybackInputScope, overlayBlocked: Bool) {
        let playbackChanged = _playbackInputActivationID != activationID
            || _playbackInputScope?.mediaID != scope.mediaID
            || _playbackInputScope?.cid != scope.cid
        let changed = playbackChanged || _playbackInputScope != scope
        _playbackInputActivationID = activationID
        _playbackInputScope = scope
        if playbackChanged {
            resetGestures(reason: .playerChanged, deferPreviewClear: true)
        } else if changed || overlayBlocked {
            resetGestures(reason: .systemInterrupted, deferPreviewClear: true)
        }
    }
    private var pointerTracking: NSTrackingArea?
    private var gestureAdapter = MacPlayerGestureAdapter()
    private var magnificationRecognizer: NSMagnificationGestureRecognizer?
    private var pressRecognizer: NSPressGestureRecognizer?
    nonisolated(unsafe) private var resignKeyObserver: NSObjectProtocol?
    nonisolated(unsafe) private var occlusionObserver: NSObjectProtocol?
    nonisolated(unsafe) private var appResignObserver: NSObjectProtocol?
    nonisolated(unsafe) private var screenLockObserver: NSObjectProtocol?
    var hasStrictStartupForegroundRetirement:Bool {
        window != nil && retireStartupVideoHandoff != nil && resignKeyObserver != nil &&
            occlusionObserver != nil && appResignObserver != nil && screenLockObserver != nil
    }
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    deinit {
        if let resignKeyObserver { NotificationCenter.default.removeObserver(resignKeyObserver) }
        if let occlusionObserver { NotificationCenter.default.removeObserver(occlusionObserver) }
        if let appResignObserver { NotificationCenter.default.removeObserver(appResignObserver) }
        if let screenLockObserver { DistributedNotificationCenter.default().removeObserver(screenLockObserver) }
    }

    private var previewRevision: UInt64 = 0
    func resetGestures(reason: PlayerSpeedBoostEndReason = .systemInterrupted, deferPreviewClear: Bool = false) {
        let update = gestureAdapter.reset(reason: reason)
        if deferPreviewClear {
            if update.clearPreview, let callback = onGesturePreview {
                previewRevision &+= 1
                let expected = previewRevision
                DispatchQueue.main.async { [weak self] in
                    guard self?.previewRevision == expected else { return }
                    callback(nil)
                }
            }
            for event in update.speedBoostEvents { onSpeedBoostEvent?(event) }
        } else {
            applyGestureUpdate(update)
        }
    }

    func unlockSpeedBoost(isTerminated: Bool = false) {
        applyGestureUpdate(gestureAdapter.unlockSpeedBoost(isTerminated: isTerminated))
    }

    func clearSpeedBoostForExplicitRateChange() {
        applyGestureUpdate(gestureAdapter.clearSpeedBoostForExplicitRateChange())
    }

    private func setupGestures() {
        let recognizer = NSMagnificationGestureRecognizer(target: self, action: #selector(handleMagnification(_:)))
        recognizer.delegate = self
        addGestureRecognizer(recognizer)
        magnificationRecognizer = recognizer
        let press = NSPressGestureRecognizer(target: self, action: #selector(handlePress(_:)))
        press.minimumPressDuration = PlayerSpeedBoostPolicy.minimumPressDuration
        press.allowableMovement = PlayerSpeedBoostPolicy.allowableMovement
        press.buttonMask = 0x1
        press.delegate = self
        addGestureRecognizer(press)
        pressRecognizer = press
        appResignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.retireStartupVideoHandoff?()
                self?.resetGestures(reason: .background)
            }
        }
        screenLockObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.retireStartupVideoHandoff?()
                self?.resetGestures(reason: .systemInterrupted)
            }
        }
    }

    private var isSurfaceAvailableForCapturedInput: Bool {
        window?.isKeyWindow == true && window?.attachedSheet == nil
            && !isHiddenOrHasHiddenAncestor && alphaValue > 0.01
    }

    private func isSurfaceHitEligible(windowPoint: NSPoint) -> Bool {
        guard let window, isSurfaceAvailableForCapturedInput else { return false }
        let local = convert(windowPoint, from: nil)
        guard bounds.contains(local) else { return false }
        if let contentView = window.contentView {
            let superPoint = contentView.superview?.convert(windowPoint, from: nil) ?? windowPoint
            guard let hit = contentView.hitTest(superPoint), hit === self || hit.isDescendant(of: self) else {
                return false
            }
        }
        return true
    }

    private func resolvedGestureContext(windowPoint: NSPoint, continuingPress: Bool = false) -> MacPlayerGestureContext? {
        guard let base = gestureContextProvider?() else { return nil }
        // Once the native press has captured a valid picture, crossing a control
        // or the view boundary while dragging must not cancel tier/lock adjustment.
        let hitEligible = continuingPress ? isSurfaceAvailableForCapturedInput
            : isSurfaceHitEligible(windowPoint: windowPoint)
        return MacPlayerGestureContext(
            activationID: base.activationID,
            scope: base.scope,
            windowIsKey: base.windowIsKey && (window?.isKeyWindow == true),
            videoSurfaceEligible: base.videoSurfaceEligible && hitEligible,
            canSeek: base.canSeek,
            canPinchFullscreen: base.canPinchFullscreen,
            isPlayerFullscreen: base.isPlayerFullscreen,
            position: base.position,
            duration: base.duration,
            surfaceWidth: bounds.width,
            surfaceHeight: bounds.height,
            isPlaying: base.isPlaying,
            isLiveStream: base.isLiveStream,
            isTerminated: base.isTerminated,
            currentRate: base.currentRate
        )
    }

    private func applyGestureUpdate(_ update: MacPlayerGestureUpdate) {
        if update.consumed { onPointerActivity?() }
        if let preview = update.previewSeconds {
            previewRevision &+= 1
            onGesturePreview?(preview)
        } else if update.clearPreview {
            previewRevision &+= 1
            onGesturePreview?(nil)
        }
        if let committed = update.committedSeconds {
            _ = onPlaybackInput?(.seekAbsolute(committed))
        }
        if let direction = update.fullscreenDirection {
            switch direction {
            case .enterFullscreen: _ = onPlaybackInput?(.enterPlayerFullscreen)
            case .exitFullscreen: _ = onPlaybackInput?(.exitPlayerFullscreen)
            }
        }
        for event in update.speedBoostEvents {
            onSpeedBoostEvent?(event)
        }
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: NSGestureRecognizer) -> Bool {
        if gestureRecognizer === pressRecognizer {
            guard !gestureAdapter.isSpeedBoostActive,
                !gestureAdapter.isPinchActive,
                !gestureAdapter.isScrubEngaged
            else { return false }
            let local = gestureRecognizer.location(in: self)
            let windowPoint = convert(local, to: nil)
            guard let context = resolvedGestureContext(windowPoint: windowPoint),
                context.acceptsSurfaceInput, context.scope.isReady, !context.isTerminated,
                bounds.contains(local)
            else { return false }
            return PlayerSpeedBoostPolicy.rejectionReason(
                isTerminated: context.isTerminated, isLiveStream: context.isLiveStream,
                isPlaying: context.isPlaying, currentRate: context.currentRate
            ) == nil
        }
        if gestureRecognizer === magnificationRecognizer {
            return !gestureAdapter.isSpeedBoostActive
                && CiliPlaybackPreferenceStorage.pinchEnabled(defaultValue: true)
        }
        return true
    }

    @objc private func handlePress(_ recognizer: NSPressGestureRecognizer) {
        let windowPoint = convert(recognizer.location(in: self), to: nil)
        let continuing = gestureAdapter.isSpeedBoostActive && recognizer.state != .began
        guard let context = resolvedGestureContext(windowPoint: windowPoint, continuingPress: continuing) else {
            resetGestures(reason: .systemInterrupted)
            return
        }
        applyGestureUpdate(gestureAdapter.press(recognizer, context: context))
    }

    @objc private func handleMagnification(_ recognizer: NSMagnificationGestureRecognizer) {
        let windowPoint = convert(recognizer.location(in: self), to: nil)
        guard let context = resolvedGestureContext(windowPoint: windowPoint) else {
            resetGestures(reason: .systemInterrupted)
            return
        }
        applyGestureUpdate(gestureAdapter.magnify(recognizer, context: context))
    }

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
        guard let context = resolvedGestureContext(windowPoint: event.locationInWindow) else {
            resetGestures()
            super.scrollWheel(with: event)
            return
        }
        let update = gestureAdapter.scroll(event, context: context)
        applyGestureUpdate(update)
        if !update.consumed { super.scrollWheel(with: event) }
    }
    private var lastSize: CGSize?
    private var lastAttached = false
    var metalLayer: MacMeasuredMetalLayer { layer as! MacMeasuredMetalLayer } // supplied exclusively in makeBackingLayer

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
        layerContentsPlacement = .scaleProportionallyToFit
        setupGestures()
    }
    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
        layerContentsPlacement = .scaleProportionallyToFit
        setupGestures()
    }
    override func makeBackingLayer() -> CALayer {
        let layer = MacMeasuredMetalLayer()
        layer.device = MTLCreateSystemDefaultDevice()
        layer.isOpaque = true
        layer.contentsGravity = .resizeAspect
        layer.framebufferOnly = true
        layer.maximumDrawableCount = 3
        layer.presentsWithTransaction = false
        layer.backgroundColor = NSColor.black.cgColor
        return layer
    }
    func configureDynamicRange(isHDR: Bool) {
        if metalLayer.wantsExtendedDynamicRangeContent != isHDR {
            metalLayer.wantsExtendedDynamicRangeContent = isHDR
        }
    }
    override func layout() {
        super.layout()
        synchronizeSurface()
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let resignKeyObserver {
            NotificationCenter.default.removeObserver(resignKeyObserver)
            self.resignKeyObserver = nil
        }
        if let occlusionObserver {
            NotificationCenter.default.removeObserver(occlusionObserver);self.occlusionObserver=nil
        }
        if let window {
            if MPVAudioStartupPrecheck.strictReadyAudioHandoffEnabled {
                occlusionObserver = NotificationCenter.default.addObserver(
                    forName:NSWindow.didChangeOcclusionStateNotification,object:window,queue:.main
                ){[weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self,let window=self.window,
                              !window.isVisible || !window.occlusionState.contains(.visible) else{return}
                        self.retireStartupVideoHandoff?()
                    }
                }
            }
            resignKeyObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.retireStartupVideoHandoff?()
                    self?.resetGestures(reason: .systemInterrupted)
                }
            }
        }
        let attached = window != nil
        if lastAttached != attached {
            lastAttached = attached
            if !attached { retireStartupVideoHandoff?();lastSize = nil; resetGestures(reason: .disappear) }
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
        let scale = window.backingScaleFactor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if metal.contentsScale != scale { metal.contentsScale = scale }
        let currentSize = metal.drawableSize
        if abs(currentSize.width - pixels.width) > 0.5 || abs(currentSize.height - pixels.height) > 0.5 {
            metal.drawableSize = pixels
        }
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
