# Mac Long-Press Speed Boost Wiring Guide (0-diff in `Desktop.swift`)

To avoid conflicting with parallel `Desktop.swift` detail UI work, this branch leaves `Desktop.swift` untouched. All new fields/callbacks have fail-closed defaults so `MacClient` builds and passes tests as-is.

## Exact 4-part hook for the integrator (`Desktop.swift`)

### 1. Pass playback state into `MacPlayerGestureContext` (`MacNativePlayerView.bindInput`, around line 1930)
```swift
return MacPlayerGestureContext(
    activationID: model.playbackInputActivationID,
    scope: MacPlaybackInputScope(
        mediaID: model.current?.id ?? model.fileTitle, cid: model.currentCID, isReady: model.ready && model.duration > 0),
    windowIsKey: view.window?.isKeyWindow == true,
    videoSurfaceEligible: !overlayBlocked,
    canSeek: model.ready && model.duration > 0,
    canPinchFullscreen: model.canTogglePlayerFullscreen,
    isPlayerFullscreen: model.isPlayerFullscreen,
    position: model.position,
    duration: model.duration,
    surfaceWidth: view.bounds.width,
    isPlaying: model.ready && !model.playbackPaused,
    isLiveStream: false,
    isTerminated: !model.ready,
    currentRate: model.speed
)
```

### 2. Wire `view.onSpeedBoostEvent` to `WindowState` (`MPVNativeSpeedABI` via `native.setSpeed`)
```swift
view.onSpeedBoostEvent = { [weak model] event in
    model?.applySpeedBoostEvent(event)
}
```
In `WindowState`:
```swift
@Published var speedBoostPhase: PlayerSpeedBoostPhase = .idle
@Published var speedBoostRate: Double = PlayerSpeedBoostPolicy.defaultBoostRate
@Published var isSpeedBoostLockHighlighted = false
private weak var lastSpeedHostView: MacMPVMetalHostView? // optional, for unlock/clear

func applySpeedBoostEvent(_ event: MacPlayerSpeedBoostEvent) {
    #if canImport(Libmpv)
    switch event {
    case .began(let rate, _):
        speedBoostPhase = .boosting
        speedBoostRate = rate
        isSpeedBoostLockHighlighted = false
        native.setSpeed(rate) // routes through MPVNativeSpeedABI.setSpeed
    case .tierChanged(let rate):
        speedBoostRate = rate
        native.setSpeed(rate)
    case .lockHighlightChanged(let highlighted):
        isSpeedBoostLockHighlighted = highlighted
    case .locked(let rate, _):
        speedBoostPhase = .locked
        speedBoostRate = rate
        isSpeedBoostLockHighlighted = false
        speed = rate
    case .restored(let rate, let didCommitLockedMetadata):
        speedBoostPhase = .idle
        isSpeedBoostLockHighlighted = false
        if ready { native.setSpeed(rate) }
        if didCommitLockedMetadata { speed = rate }
    case .clearedForExplicitRateChange:
        speedBoostPhase = .idle
        isSpeedBoostLockHighlighted = false
    case .rejected:
        break
    }
    #endif
}
```

### 3. Guard `readControls()` and explicit `setSpeed(_:)`
- In `readControls()` (around line 1007): skip overwriting `self.speed` while `speedBoostPhase == .boosting` so 250ms polls never clobber the logical baseline speed during a hold.
- In `setSpeed(_:)` (around line 1076): call `nativeSurface?.clearSpeedBoostForExplicitRateChange()` so picking a rate from the popover menu or pressing `[`/`]` clears any locked boost pill without reverting to the old baseline.

### 4. Optional floating speed-boost pill in `playerPane`
Show `PlayerSpeedBoostPolicy.formattedRateTitle(state.speedBoostRate)` with `forward.fill` / `lock.fill` while `state.speedBoostPhase != .idle`, and call `nativeSurface?.unlockSpeedBoost()` when clicked in `.locked` phase.

## Fullscreen flicker audit summary
- **No layer/handle teardown in source**: `MacPlayerDetailLayout` keeps `player(fullscreen)` at constant structural identity and `.zIndex(2)` across windowed ↔ immersive fullscreen; `MacNativePlayerView` retains the same `MacMPVMetalHostView` / `MacMeasuredMetalLayer` / `mpv_handle`.
- **No cover image in `playerPane`**: only `Color.black` + `MacNativePlayerView`.
- **Provable gaps fixed in `MacMPVMetalHostView.swift`** (matching iOS `MPVMetalLayer` + `MPVMetalHostView`):
  1. `MacMeasuredMetalLayer.contentsGravity` now defaults to `.resizeAspect` and rejects `.resize` (MoltenVK requests `.resize` on swapchain creation, stretching stale drawables during resize/fullscreen handoff).
  2. `MacMeasuredMetalLayer.drawableSize` setter now rejects non-finite or `<= 1` dimensions.
  3. `MacMeasuredMetalLayer.action(forKey:)` returns `NSNull()` to suppress implicit Core Animation transitions on bounds/position/contents/contentsScale during fullscreen resize.
  4. `MacMPVMetalHostView` sets `layerContentsRedrawPolicy = .duringViewResize`, `layerContentsPlacement = .scaleProportionallyToFit`, only writes `contentsScale` when changed, and uses `0.5px` tolerance on `drawableSize`.
- **Preserved intact**: `MacMPVBackend.swift` `ResizeCrop` logic (`mac-moltenvk-resize`).
- **Runtime-only suspects (not provable from source alone, pending live App capture)**:
  1. MoltenVK swapchain reconfig / 120ms debounce window (`MacMPVBackend.swift:283`) emitting a blank frame when `drawableSize` changes mid-animation.
  2. `NavigationSplitView` sidebar slide animation running alongside immediate `MacPlayerDetailLayout` frame/padding/cornerRadius jump.
  3. macOS `NSWindow.toggleFullScreen` transition snapshot crossfade timing.
