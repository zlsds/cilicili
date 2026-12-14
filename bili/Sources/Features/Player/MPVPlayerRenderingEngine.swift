import AVFoundation
import AVKit
import Foundation
import OSLog
import QuartzCore
import SwiftUI
import UIKit
import os

#if canImport(Libmpv)
    import Libmpv
#endif

// MARK: - Pure Configuration Helpers

nonisolated struct MPVHTTPHeaderConfiguration: Equatable, Sendable {
    let referrer: String?
    let userAgent: String?
    let headerFields: [String]
}

nonisolated struct MPVVideoAspectConfiguration: Equatable, Sendable {
    let keepAspect: Bool
    let panscan: Double
}

// MARK: - Metal Surface & MoltenVK Workarounds

nonisolated private final class WeakMPVMetalLayerBox: @unchecked Sendable {
    weak var layer: MPVMetalLayer?
    init(_ layer: MPVMetalLayer) { self.layer = layer }
}

/// CAMetalLayer subclass carrying two MoltenVK/libmpv iOS workarounds:
/// 1. Reject `<= 1` drawable dimensions to avoid MoltenVK 1x1 swapchain flicker (`mpv#13651`).
/// 2. Marshal `wantsExtendedDynamicRangeContent` mutations onto the main thread so
///    `target-colorspace-hint` EDR toggles from libmpv's render thread succeed reliably.
nonisolated final class MPVMetalLayer: CAMetalLayer {
    override var drawableSize: CGSize {
        get { super.drawableSize }
        set {
            guard newValue.width.isFinite, newValue.height.isFinite,
                  Int(newValue.width) > 1, Int(newValue.height) > 1
            else { return }
            super.drawableSize = newValue
        }
    }

    override var wantsExtendedDynamicRangeContent: Bool {
        get { super.wantsExtendedDynamicRangeContent }
        set {
            if Thread.isMainThread {
                super.wantsExtendedDynamicRangeContent = newValue
            } else {
                let box = WeakMPVMetalLayerBox(self)
                let value = newValue
                DispatchQueue.main.async {
                    box.layer?.applyExtendedDynamicRangeContentOnMain(value)
                }
            }
        }
    }

    private func applyExtendedDynamicRangeContentOnMain(_ value: Bool) {
        super.wantsExtendedDynamicRangeContent = value
    }
}

@MainActor final class MPVMetalHostView: UIView {
    override class var layerClass: AnyClass { MPVMetalLayer.self }

    var onDrawableSizeChanged: ((CGSize) -> Void)?

    var metalLayer: MPVMetalLayer {
        // Guaranteed by `layerClass`.
        layer as! MPVMetalLayer
    }

    var currentDrawablePixelSize: CGSize {
        metalLayer.drawableSize
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        configureView()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureView()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        syncMetalLayerGeometry()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        syncMetalLayerGeometry()
    }

    func syncMetalLayerGeometry() {
        let scale = resolvedDisplayScale
        var changedDrawableSize: CGSize?
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if contentScaleFactor != scale {
            contentScaleFactor = scale
        }
        metalLayer.contentsScale = scale
        if bounds.width > 1, bounds.height > 1 {
            let targetDrawableSize = CGSize(
                width: trunc(bounds.width * scale),
                height: trunc(bounds.height * scale))
            if Int(targetDrawableSize.width) > 1, Int(targetDrawableSize.height) > 1 {
                let currentSize = metalLayer.drawableSize
                if abs(currentSize.width - targetDrawableSize.width) > 0.5
                    || abs(currentSize.height - targetDrawableSize.height) > 0.5
                {
                    metalLayer.drawableSize = targetDrawableSize
                    changedDrawableSize = targetDrawableSize
                }
            }
        }
        CATransaction.commit()
        if let changedDrawableSize {
            onDrawableSizeChanged?(changedDrawableSize)
        }
    }

    private func configureView() {
        backgroundColor = .black
        clipsToBounds = true
        isUserInteractionEnabled = false
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        let scale = resolvedDisplayScale
        contentScaleFactor = scale
        metalLayer.contentsScale = scale
        metalLayer.contentsGravity = .resize
        metalLayer.framebufferOnly = true
        metalLayer.backgroundColor = UIColor.black.cgColor
        syncMetalLayerGeometry()
    }

    private var resolvedDisplayScale: CGFloat {
        if let scale = window?.windowScene?.screen.nativeScale, scale > 0 { return scale }
        let traitScale = traitCollection.displayScale
        if traitScale > 0 { return traitScale }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let activeScale = scenes.first(where: { $0.activationState == .foregroundActive })?.screen.nativeScale,
           activeScale > 0
        {
            return activeScale
        }
        if let fallbackScale = scenes.first?.screen.nativeScale, fallbackScale > 0 { return fallbackScale }
        return 3.0
    }
}

// MARK: - libmpv Runtime Event & Bridge

nonisolated private enum MPVRuntimeEvent: Sendable {
    case fileLoaded
    case videoReconfig
    case playbackRestart
    case endFileEOF
    case endFileError(String)
    case timePos(Double)
    case duration(Double)
    case pause(Bool)
    case pausedForCache(Bool)
    case eofReached(Bool)
    case demuxerCacheTime(Double)
    case videoWidth(Int)
    case videoHeight(Int)
    case hwdecCurrent(String?)
    case coreIdle(Bool)
    case videoSigPeak(Double)
}

nonisolated private struct MPVLoadRequest: Sendable {
    let primaryURL: String
    let audioFiles: [String]
    let headers: MPVHTTPHeaderConfiguration
    let resumeTime: TimeInterval
    let isVideoEnabled: Bool
    let forceHardwareDecode: Bool
    let playbackRate: Double
    let volumePercent: Double
    let isMuted: Bool
    let aspect: MPVVideoAspectConfiguration
    let generation: Int
}

#if canImport(Libmpv)
    nonisolated private enum MPVObservedProperty: UInt64, CaseIterable {
        case timePos = 1
        case duration = 2
        case pause = 3
        case pausedForCache = 4
        case eofReached = 5
        case demuxerCacheTime = 6
        case videoWidth = 7
        case videoHeight = 8
        case hwdecCurrent = 9
        case coreIdle = 10
        case videoSigPeak = 11

        var name: String {
            switch self {
            case .timePos: "time-pos"
            case .duration: "duration"
            case .pause: "pause"
            case .pausedForCache: "paused-for-cache"
            case .eofReached: "eof-reached"
            case .demuxerCacheTime: "demuxer-cache-time"
            case .videoWidth: "video-params/w"
            case .videoHeight: "video-params/h"
            case .hwdecCurrent: "hwdec-current"
            case .coreIdle: "core-idle"
            case .videoSigPeak: "video-params/sig-peak"
            }
        }

        var format: mpv_format {
            switch self {
            case .timePos, .duration, .demuxerCacheTime, .videoSigPeak: MPV_FORMAT_DOUBLE
            case .pause, .pausedForCache, .eofReached, .coreIdle: MPV_FORMAT_FLAG
            case .videoWidth, .videoHeight: MPV_FORMAT_INT64
            case .hwdecCurrent: MPV_FORMAT_STRING
            }
        }
    }

    nonisolated private enum MPVRuntimeError: LocalizedError {
        case createFailed
        case initializeFailed(Int32, String)

        var errorDescription: String? {
            switch self {
            case .createFailed:
                "无法创建 libmpv 播放实例"
            case let .initializeFailed(code, message):
                "libmpv 初始化失败 (\(code)): \(message)"
            }
        }
    }

    nonisolated private final class MPVWakeupBox: @unchecked Sendable {
        weak var bridge: MPVRuntimeBridge?
        init(_ bridge: MPVRuntimeBridge) { self.bridge = bridge }
    }

    nonisolated private final class RetainedMPVLayerBox: @unchecked Sendable {
        let layer: MPVMetalLayer
        init(_ layer: MPVMetalLayer) { self.layer = layer }
    }

    /// Serializes every libmpv C API call and event drain onto a dedicated queue so
    /// the main actor never blocks on libmpv or MoltenVK teardown.
    nonisolated private final class MPVRuntimeBridge: @unchecked Sendable {
        typealias EventBatchHandler = @Sendable (Int, [MPVRuntimeEvent]) -> Void

        private static let queueKey = DispatchSpecificKey<UInt8>()
        private static let queueValue: UInt8 = 1

        let queue = DispatchQueue(label: "cc.bili.mpv-engine", qos: .userInitiated)
        private let drainStateLock = OSAllocatedUnfairLock(initialState: false)
        private let eventHandler: EventBatchHandler

        // Accessed exclusively on `queue`.
        private var mpv: OpaquePointer?
        private var wakeupToken: UnsafeMutableRawPointer?
        private var retainedLayerBox: RetainedMPVLayerBox?
        private var currentGeneration: Int = 0
        private var isShutDown = false

        init(eventHandler: @escaping EventBatchHandler) {
            self.eventHandler = eventHandler
            queue.setSpecific(key: Self.queueKey, value: Self.queueValue)
        }

        func initializeIfNeeded(
            layerBox: RetainedMPVLayerBox,
            widValue: Int64,
            forceHardwareDecode: Bool,
            generation: Int
        ) async throws {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async { [weak self] in
                    guard let self, !self.isShutDown else {
                        continuation.resume(returning: ())
                        return
                    }
                    self.currentGeneration = generation
                    if self.mpv != nil {
                        continuation.resume(returning: ())
                        return
                    }
                    setenv("MVK_CONFIG_RESUME_LOST_DEVICE", "1", 1)
                    guard let handle = mpv_create() else {
                        continuation.resume(throwing: MPVRuntimeError.createFailed)
                        return
                    }

                    // Keep the CAMetalLayer strongly retained until after `mpv_terminate_destroy`.
                    self.retainedLayerBox = layerBox

                    var wid = widValue
                    mpv_set_option(handle, "wid", MPV_FORMAT_INT64, &wid)

                    // Metal via MoltenVK + gpu-next
                    Self.setOptionString(handle, "vo", "gpu-next")
                    Self.setOptionString(handle, "gpu-api", "vulkan")
                    Self.setOptionString(handle, "gpu-context", "moltenvk")
                    Self.setOptionString(handle, "hwdec", forceHardwareDecode ? "videotoolbox" : "auto")
                    Self.setOptionString(handle, "video-rotate", "no")
                    Self.setOptionString(handle, "keep-open", "yes")
                    Self.setOptionString(handle, "terminal", "no")
                    Self.setOptionString(handle, "osc", "no")
                    Self.setOptionString(handle, "osd-level", "0")
                    Self.setOptionString(handle, "input-default-bindings", "no")
                    Self.setOptionString(handle, "input-vo-keyboard", "no")
                    Self.setOptionString(handle, "ytdl", "no")
                    Self.setOptionString(handle, "load-scripts", "no")

                    // Smooth rate changes up to 4.0x with scaletempo2 (keeps 3.0x pitch-preserved).
                    Self.setOptionString(handle, "audio-pitch-correction", "yes")
                    Self.setOptionString(handle, "af", MPVPlayerRenderingEngine.audioFilterOption)

                    // Buffering & responsive high-resolution seeking
                    Self.setOptionString(handle, "cache", "yes")
                    Self.setOptionString(handle, "demuxer-max-bytes", "67108864")
                    Self.setOptionString(handle, "demuxer-max-back-bytes", "16777216")
                    Self.setOptionString(handle, "cache-secs", "20")
                    Self.setOptionString(handle, "hr-seek", "yes")
                    Self.setOptionString(handle, "hr-seek-framedrop", "yes")

                    // Always enable target-colorspace-hint once before mpv_initialize (never toggle at runtime).
                    Self.setOptionString(
                        handle,
                        "target-colorspace-hint",
                        MPVPlayerRenderingEngine.initialTargetColorspaceHintOption)

                    // Start paused until `play()` is explicitly invoked.
                    Self.setOptionString(handle, "pause", "yes")

                    let initStatus = mpv_initialize(handle)
                    guard initStatus >= 0 else {
                        let message = Self.errorString(initStatus)
                        mpv_terminate_destroy(handle)
                        self.releaseLayerBoxOnMain()
                        continuation.resume(throwing: MPVRuntimeError.initializeFailed(initStatus, message))
                        return
                    }

                    self.mpv = handle
                    for property in MPVObservedProperty.allCases {
                        mpv_observe_property(handle, property.rawValue, property.name, property.format)
                    }

                    let box = MPVWakeupBox(self)
                    let token = Unmanaged.passRetained(box).toOpaque()
                    self.wakeupToken = token
                    mpv_set_wakeup_callback(handle, { context in
                        guard let context else { return }
                        let wakeup = Unmanaged<MPVWakeupBox>.fromOpaque(context).takeUnretainedValue()
                        wakeup.bridge?.scheduleEventDrain()
                    }, token)

                    continuation.resume(returning: ())
                }
            }
        }

        func loadMedia(_ request: MPVLoadRequest) {
            queue.async { [weak self] in
                guard let self, !self.isShutDown, let handle = self.mpv else { return }
                // Discard stale events from any prior load before advancing generation.
                while let event = mpv_wait_event(handle, 0), event.pointee.event_id != MPV_EVENT_NONE {
                    if event.pointee.event_id == MPV_EVENT_SHUTDOWN { return }
                }

                self.currentGeneration = request.generation

                Self.setFlagProperty(handle, "pause", true)
                Self.setPropertyString(handle, "hwdec", request.forceHardwareDecode ? "videotoolbox" : "auto")
                Self.setPropertyString(handle, "vid", request.isVideoEnabled ? "auto" : "no")

                Self.setPropertyString(handle, "referrer", request.headers.referrer ?? "")
                if let userAgent = request.headers.userAgent {
                    Self.setPropertyString(handle, "user-agent", userAgent)
                }
                Self.setStringArray(handle, name: "http-header-fields", values: request.headers.headerFields)
                Self.setStringArray(handle, name: "audio-files", values: request.audioFiles)

                let startValue = request.resumeTime > 0.1
                    ? String(format: "%.3f", request.resumeTime)
                    : "none"
                Self.setPropertyString(handle, "start", startValue)

                Self.setDoubleProperty(handle, "speed", request.playbackRate)
                Self.setDoubleProperty(handle, "volume", request.volumePercent)
                Self.setFlagProperty(handle, "mute", request.isMuted)
                Self.setFlagProperty(handle, "keepaspect", request.aspect.keepAspect)
                Self.setDoubleProperty(handle, "panscan", request.aspect.panscan)
                Self.setPropertyString(handle, "video-crop", "")

                _ = Self.runCommand(handle, ["loadfile", request.primaryURL, "replace"])
            }
        }

        func setPaused(_ paused: Bool) {
            queue.async { [weak self] in
                guard let self, !self.isShutDown, let handle = self.mpv else { return }
                Self.setFlagProperty(handle, "pause", paused)
            }
        }

        func setSpeed(_ speed: Double) {
            queue.async { [weak self] in
                guard let self, !self.isShutDown, let handle = self.mpv else { return }
                Self.setDoubleProperty(handle, "speed", speed)
            }
        }

        func setAudioState(volumePercent: Double, isMuted: Bool) {
            queue.async { [weak self] in
                guard let self, !self.isShutDown, let handle = self.mpv else { return }
                Self.setDoubleProperty(handle, "volume", volumePercent)
                Self.setFlagProperty(handle, "mute", isMuted)
            }
        }

        func setAspect(_ aspect: MPVVideoAspectConfiguration) {
            queue.async { [weak self] in
                guard let self, !self.isShutDown, let handle = self.mpv else { return }
                Self.setFlagProperty(handle, "keepaspect", aspect.keepAspect)
                Self.setDoubleProperty(handle, "panscan", aspect.panscan)
            }
        }

        func setVideoTrackMode(_ mode: String) {
            queue.async { [weak self] in
                guard let self, !self.isShutDown, let handle = self.mpv else { return }
                Self.setPropertyString(handle, "vid", mode)
            }
        }

        func triggerSurfaceResizeReconfig(cropOption: String, refreshPausedFrame: Bool) {
            queue.async { [weak self] in
                guard let self, !self.isShutDown, let handle = self.mpv else { return }
                Self.setPropertyString(handle, "video-crop", cropOption)
                if refreshPausedFrame {
                    _ = Self.runCommand(handle, ["seek", "0", "relative+exact"])
                }
            }
        }

        func suspendVideoOutputSynchronously(pausePlayback: Bool, timeoutSeconds: TimeInterval = 1.5) {
            let work = {
                guard !self.isShutDown, let handle = self.mpv else { return }
                if pausePlayback {
                    Self.setFlagProperty(handle, "pause", true)
                }
                Self.setPropertyString(handle, "vid", "no")
            }
            if DispatchQueue.getSpecific(key: Self.queueKey) == Self.queueValue {
                work()
            } else {
                let semaphore = DispatchSemaphore(value: 0)
                queue.async { [weak self] in
                    defer { semaphore.signal() }
                    guard self != nil else { return }
                    work()
                }
                _ = semaphore.wait(timeout: .now() + timeoutSeconds)
            }
        }

        func seek(to target: TimeInterval, keyframesOnly: Bool = false, completion: (@Sendable () -> Void)? = nil) {
            let mode = keyframesOnly ? "absolute+keyframes" : "absolute"
            let targetString = String(format: "%.3f", max(target, 0))
            queue.async { [weak self] in
                defer { completion?() }
                guard let self, !self.isShutDown, let handle = self.mpv else { return }
                _ = Self.runCommand(handle, ["seek", targetString, mode])
            }
        }

        func shutdownAsync(onMainCleanup: (@MainActor @Sendable () -> Void)? = nil) {
            queue.async { [self] in
                guard !self.isShutDown else {
                    if let onMainCleanup {
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated { onMainCleanup() }
                        }
                    }
                    return
                }
                self.isShutDown = true
                if let handle = self.mpv {
                    mpv_set_wakeup_callback(handle, nil, nil)
                    self.mpv = nil
                    mpv_terminate_destroy(handle)
                }
                if let token = self.wakeupToken {
                    self.wakeupToken = nil
                    Unmanaged<MPVWakeupBox>.fromOpaque(token).release()
                }
                self.releaseLayerBoxOnMain(additionalCleanup: onMainCleanup)
            }
        }

        private func releaseLayerBoxOnMain(additionalCleanup: (@MainActor @Sendable () -> Void)? = nil) {
            let layerBox = retainedLayerBox
            retainedLayerBox = nil
            guard layerBox != nil || additionalCleanup != nil else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    additionalCleanup?()
                }
                _ = layerBox
            }
        }

        private func scheduleEventDrain() {
            let shouldSchedule = drainStateLock.withLock { isScheduled -> Bool in
                if isScheduled { return false }
                isScheduled = true
                return true
            }
            guard shouldSchedule else { return }
            queue.async { [weak self] in
                self?.drainEventsOnQueue()
            }
        }

        private func drainEventsOnQueue() {
            drainStateLock.withLock { $0 = false }
            guard !isShutDown, let handle = mpv else { return }

            var batch: [MPVRuntimeEvent] = []
            batch.reserveCapacity(16)

            while let eventPtr = mpv_wait_event(handle, 0) {
                let event = eventPtr.pointee
                switch event.event_id {
                case MPV_EVENT_NONE:
                    if !batch.isEmpty {
                        eventHandler(currentGeneration, batch)
                    }
                    return
                case MPV_EVENT_SHUTDOWN:
                    if !batch.isEmpty {
                        eventHandler(currentGeneration, batch)
                    }
                    return
                case MPV_EVENT_FILE_LOADED:
                    batch.append(.fileLoaded)
                case MPV_EVENT_VIDEO_RECONFIG:
                    batch.append(.videoReconfig)
                case MPV_EVENT_PLAYBACK_RESTART:
                    batch.append(.playbackRestart)
                case MPV_EVENT_END_FILE:
                    if let data = event.data {
                        let endFile = data.assumingMemoryBound(to: mpv_event_end_file.self).pointee
                        switch endFile.reason {
                        case MPV_END_FILE_REASON_EOF:
                            batch.append(.endFileEOF)
                        case MPV_END_FILE_REASON_ERROR:
                            batch.append(.endFileError(Self.errorString(endFile.error)))
                        default:
                            break
                        }
                    }
                case MPV_EVENT_PROPERTY_CHANGE:
                    if let mapped = Self.decodePropertyEvent(event) {
                        batch.append(mapped)
                    }
                default:
                    break
                }
            }

            if !batch.isEmpty {
                eventHandler(currentGeneration, batch)
            }
        }

        private static func decodePropertyEvent(_ event: mpv_event) -> MPVRuntimeEvent? {
            guard let propPtr = event.data else { return nil }
            let prop = propPtr.assumingMemoryBound(to: mpv_event_property.self).pointee
            guard let propertyID = MPVObservedProperty(rawValue: event.reply_userdata) else { return nil }

            switch propertyID {
            case .timePos:
                guard prop.format == MPV_FORMAT_DOUBLE, let data = prop.data else { return nil }
                return .timePos(data.assumingMemoryBound(to: Double.self).pointee)
            case .duration:
                guard prop.format == MPV_FORMAT_DOUBLE, let data = prop.data else { return nil }
                return .duration(data.assumingMemoryBound(to: Double.self).pointee)
            case .pause:
                guard prop.format == MPV_FORMAT_FLAG, let data = prop.data else { return nil }
                return .pause(data.assumingMemoryBound(to: Int32.self).pointee != 0)
            case .pausedForCache:
                guard prop.format == MPV_FORMAT_FLAG, let data = prop.data else { return nil }
                return .pausedForCache(data.assumingMemoryBound(to: Int32.self).pointee != 0)
            case .eofReached:
                guard prop.format == MPV_FORMAT_FLAG, let data = prop.data else { return nil }
                return .eofReached(data.assumingMemoryBound(to: Int32.self).pointee != 0)
            case .demuxerCacheTime:
                guard prop.format == MPV_FORMAT_DOUBLE, let data = prop.data else { return nil }
                return .demuxerCacheTime(data.assumingMemoryBound(to: Double.self).pointee)
            case .videoWidth:
                guard prop.format == MPV_FORMAT_INT64, let data = prop.data else { return nil }
                return .videoWidth(Int(data.assumingMemoryBound(to: Int64.self).pointee))
            case .videoHeight:
                guard prop.format == MPV_FORMAT_INT64, let data = prop.data else { return nil }
                return .videoHeight(Int(data.assumingMemoryBound(to: Int64.self).pointee))
            case .hwdecCurrent:
                if prop.format == MPV_FORMAT_NONE || prop.data == nil {
                    return .hwdecCurrent(nil)
                }
                guard prop.format == MPV_FORMAT_STRING, let data = prop.data else { return nil }
                // For MPV_FORMAT_STRING, `prop.data` is `char **`.
                let cStringPtr = data.assumingMemoryBound(to: UnsafePointer<CChar>?.self).pointee
                return .hwdecCurrent(cStringPtr.map { String(cString: $0) })
            case .coreIdle:
                guard prop.format == MPV_FORMAT_FLAG, let data = prop.data else { return nil }
                return .coreIdle(data.assumingMemoryBound(to: Int32.self).pointee != 0)
            case .videoSigPeak:
                guard prop.format == MPV_FORMAT_DOUBLE, let data = prop.data else { return nil }
                return .videoSigPeak(data.assumingMemoryBound(to: Double.self).pointee)
            }
        }

        @discardableResult
        private static func setOptionString(_ mpv: OpaquePointer, _ name: String, _ value: String) -> Int32 {
            mpv_set_option_string(mpv, name, value)
        }

        @discardableResult
        private static func setPropertyString(_ mpv: OpaquePointer, _ name: String, _ value: String) -> Int32 {
            mpv_set_property_string(mpv, name, value)
        }

        @discardableResult
        private static func setFlagProperty(_ mpv: OpaquePointer, _ name: String, _ value: Bool) -> Int32 {
            var flag: Int32 = value ? 1 : 0
            return mpv_set_property(mpv, name, MPV_FORMAT_FLAG, &flag)
        }

        @discardableResult
        private static func setDoubleProperty(_ mpv: OpaquePointer, _ name: String, _ value: Double) -> Int32 {
            var number = value
            return mpv_set_property(mpv, name, MPV_FORMAT_DOUBLE, &number)
        }

        @discardableResult
        private static func setStringArray(_ mpv: OpaquePointer, name: String, values: [String]) -> Int32 {
            var cStrings: [UnsafeMutablePointer<CChar>?] = values.map { strdup($0) }
            defer {
                for pointer in cStrings {
                    if let pointer { free(pointer) }
                }
            }
            var childNodes: [mpv_node] = cStrings.map { pointer in
                var node = mpv_node()
                node.format = MPV_FORMAT_STRING
                node.u.string = pointer
                return node
            }
            return childNodes.withUnsafeMutableBufferPointer { buffer in
                var list = mpv_node_list()
                list.num = Int32(buffer.count)
                list.values = buffer.baseAddress
                list.keys = nil
                return withUnsafeMutablePointer(to: &list) { listPointer in
                    var rootNode = mpv_node()
                    rootNode.format = MPV_FORMAT_NODE_ARRAY
                    rootNode.u.list = listPointer
                    return mpv_set_property(mpv, name, MPV_FORMAT_NODE, &rootNode)
                }
            }
        }

        @discardableResult
        private static func runCommand(_ mpv: OpaquePointer, _ args: [String]) -> Int32 {
            var cStrings: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) }
            defer {
                for pointer in cStrings {
                    if let pointer { free(pointer) }
                }
            }
            var constArgs: [UnsafePointer<CChar>?] = cStrings.map { $0.map { UnsafePointer($0) } }
            constArgs.append(nil)
            return constArgs.withUnsafeMutableBufferPointer { buffer in
                mpv_command(mpv, buffer.baseAddress)
            }
        }

        private static func errorString(_ code: Int32) -> String {
            mpv_error_string(code).map { String(cString: $0) } ?? "libmpv error (\(code))"
        }
    }
#endif

// MARK: - MPVPlayerRenderingEngine

@MainActor final class MPVPlayerRenderingEngine: PlayerRenderingEngine {
    private static let logger = Logger(subsystem: "cc.bili", category: "MPVPlayerRenderingEngine")
    nonisolated static let audioFilterOption = "scaletempo2=max-speed=4.0"
    nonisolated static let initialTargetColorspaceHintOption = "yes"

    private let audioSession: PlaybackAudioSession
    let hostView: MPVMetalHostView
    private weak var surfaceView: UIView?
    private weak var viewModel: PlayerStateViewModel?
    private nonisolated(unsafe) var lifecycleObservers: [NSObjectProtocol] = []

    #if canImport(Libmpv)
        private nonisolated(unsafe) var runtime: MPVRuntimeBridge?
    #endif

    private var source: PlayerStreamSource?
    private var playbackGeneration = 0
    private var audioSessionActivationGeneration = 0
    private var isAwaitingAudioSessionActivation = false

    private var isStopped = true
    private var hasLoadedOrLoadingMedia = false
    private var hasFileLoaded = false
    private var hasObservedPlaybackRestart = false
    private var didReportFirstFrame = false
    private var hasFailedCurrentMedia = false
    private var lastErrorMessage: String?
    private var lastPlaybackFailureReason: HLSBridgeFailureReason?

    private var wantsPlayback = false
    private var isMPVPaused = true
    private var isPausedForCache = false
    private var isCoreIdle = true
    private var isEOFReached = false
    private var lastPlaybackState: PlayerEnginePlaybackState = .idle

    private var cachedCurrentTime: TimeInterval?
    private var cachedRenderedVideoTime: TimeInterval?
    private var cachedDuration: TimeInterval?
    private var cachedDemuxerCacheEndTime: TimeInterval?
    private var cachedVideoWidth = 0
    private var cachedVideoHeight = 0
    private var cachedHwdecCurrent: String?

    private var currentRate: Double = 1.0
    private var targetVolume: Float = 1.0
    private var targetMuted = false
    private var isTemporaryAudioSuppressed = false
    private var videoGravity: AVLayerVideoGravity = .resizeAspect
    private var isBackgroundPlaybackEnabled = false
    private(set) var isVideoSurfaceSuspendedForBackgroundPlayback = false
    private var lastReconfiguredDrawableSize: CGSize = .zero
    private var usesAlternateResizeCrop = false
    private var pendingSurfaceResizeReconfig = false

    private var liveScrubGeneration = 0
    private var isLiveScrubInFlight = false
    private var pendingLiveScrubTarget: TimeInterval?

    // MARK: - PlayerRenderingEngine Properties

    var hasMedia: Bool { !isStopped && hasLoadedOrLoadingMedia }
    var needsMediaRecovery: Bool { !isStopped && hasFailedCurrentMedia }
    var playbackErrorMessage: String? { lastErrorMessage }
    var lastFailureReason: HLSBridgeFailureReason? { lastPlaybackFailureReason }
    var supportsPictureInPicture: Bool { false }
    var canHandOffToSystemPictureInPicture: Bool { false }
    var isPictureInPictureActive: Bool { false }
    var usesNativePlaybackControls: Bool { false }
    var prefersLocalHLSWarmup: Bool { false }
    var danmakuSyncPlayer: AVPlayer? { nil }
    var volume: Float { targetVolume }
    var isMuted: Bool { targetMuted }
    var isExternalPlaybackActive: Bool { false }

    var onPlaybackStateChange: (@MainActor (PlayerEnginePlaybackState) -> Void)?
    var onPlaybackIntentChange: (@MainActor (Bool) -> Void)?
    var onLoadingProgressChange: (@MainActor (Double) -> Void)?
    var onFirstFrame: (@MainActor (TimeInterval) -> Void)?
    var onExternalPlaybackActiveChange: (@MainActor (Bool) -> Void)?

    #if DEBUG
        var debugPlayerIdentity: ObjectIdentifier? { ObjectIdentifier(self) }
        var debugPlayerItemIdentity: ObjectIdentifier? { nil }
        func debugBeginRecoveryTrace(type _: String, at _: Double, fields _: [String: String]) {}
        func debugRecoveryEvent(_: String, fields _: [String: String]) {}
    #endif

    var isCurrentVideoSurfaceHealthyForDisplay: Bool {
        guard !isStopped, !isVideoSurfaceSuspendedForBackgroundPlayback else { return false }
        if let surfaceView {
            return hostView.superview === surfaceView
        }
        return true
    }

    var presentationSize: CGSize {
        if cachedVideoWidth > 0, cachedVideoHeight > 0 {
            return CGSize(width: cachedVideoWidth, height: cachedVideoHeight)
        }
        if let width = source?.videoStream?.width, let height = source?.videoStream?.height,
           width > 0, height > 0
        {
            return CGSize(width: width, height: height)
        }
        return .zero
    }

    var diagnostics: PlayerEngineDiagnostics {
        Self.makeDiagnostics(
            source: source,
            hwdecCurrent: cachedHwdecCurrent,
            forceHardwareDecode: PlayerSettings.shared.forceHardwareDecodeEnabled,
            cellularState: CellularBiliTrafficCompatibility.currentState,
            environmentSummary: PlaybackEnvironment.current.diagnosticSummary)
    }

    // MARK: - Lifecycle

    init(audioSession: PlaybackAudioSession = .shared) {
        self.audioSession = audioSession
        // Non-1x1 initial frame ensures MoltenVK has a valid initial geometry if prepared before attachSurface.
        self.hostView = MPVMetalHostView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        self.hostView.onDrawableSizeChanged = { [weak self] size in
            self?.handleMetalDrawableSizeChanged(size)
        }
        registerAppLifecycleObserversIfNeeded()
    }

    deinit {
        removeAppLifecycleObservers()
        #if canImport(Libmpv)
            if let activeRuntime = runtime {
                runtime = nil
                activeRuntime.shutdownAsync()
            }
        #endif
    }

    // MARK: - Pure Static Helpers (Unit-Testable)

    nonisolated static func shouldEnableExtendedDynamicRange(
        sigPeak: Double,
        isAudioOnly: Bool = false
    ) -> Bool {
        !isAudioOnly && sigPeak.isFinite && sigPeak > 1.0
    }

    nonisolated static func buildHTTPHeaderConfiguration(
        referer: String,
        httpHeaders: [String: String]
    ) -> MPVHTTPHeaderConfiguration {
        func sanitizeHeaderValue(_ raw: String) -> String? {
            let cleaned = raw
                .replacingOccurrences(of: "\r", with: "")
                .replacingOccurrences(of: "\n", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return cleaned.isEmpty ? nil : cleaned
        }

        var resolvedReferer = sanitizeHeaderValue(referer)
        var resolvedUserAgent: String?
        var remaining: [(key: String, value: String)] = []

        for key in httpHeaders.keys.sorted() {
            guard let cleanKey = sanitizeHeaderValue(key),
                  let rawValue = httpHeaders[key],
                  let cleanValue = sanitizeHeaderValue(rawValue)
            else { continue }

            let lowered = cleanKey.lowercased()
            if lowered == "referer" || lowered == "referrer" {
                if resolvedReferer == nil { resolvedReferer = cleanValue }
                continue
            }
            if lowered == "user-agent" {
                if resolvedUserAgent == nil { resolvedUserAgent = cleanValue }
                continue
            }
            remaining.append((key: cleanKey, value: cleanValue))
        }

        let headerFields = remaining.map { "\($0.key): \($0.value)" }
        return MPVHTTPHeaderConfiguration(
            referrer: resolvedReferer,
            userAgent: resolvedUserAgent,
            headerFields: headerFields)
    }

    nonisolated static func videoAspectConfiguration(
        for gravity: AVLayerVideoGravity
    ) -> MPVVideoAspectConfiguration {
        switch gravity {
        case .resizeAspectFill:
            MPVVideoAspectConfiguration(keepAspect: true, panscan: 1.0)
        case .resize:
            MPVVideoAspectConfiguration(keepAspect: false, panscan: 0.0)
        default:
            MPVVideoAspectConfiguration(keepAspect: true, panscan: 0.0)
        }
    }

    nonisolated static func surfaceResizeCropOption(
        videoWidth: Int,
        videoHeight: Int,
        useAlternateCrop: Bool
    ) -> String {
        guard useAlternateCrop, videoWidth > 2, videoHeight > 2 else { return "" }
        return "\(videoWidth - 1)x\(videoHeight)+0+0"
    }

    static func resolveDecodePath(
        hwdecCurrent: String?,
        isAudioOnly: Bool,
        forceHardwareDecode: Bool
    ) -> PlayerEngineDiagnostics.DecodePath {
        if isAudioOnly { return .mpvSoftware }
        if let normalized = hwdecCurrent?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !normalized.isEmpty
        {
            if normalized == "no" || normalized == "none" {
                return .mpvSoftware
            }
            return .mpvVideoToolbox
        }
        return forceHardwareDecode ? .mpvVideoToolbox : .mpvSoftware
    }

    static func makeDiagnostics(
        source: PlayerStreamSource?,
        hwdecCurrent: String?,
        forceHardwareDecode: Bool,
        cellularState: CellularBiliTrafficCompatibility.RuntimeState = .inactive,
        environmentSummary: String? = nil
    ) -> PlayerEngineDiagnostics {
        let isAudioOnly = source?.playbackContentMode == .audioOnly
        let decodePath = resolveDecodePath(
            hwdecCurrent: hwdecCurrent,
            isAudioOnly: isAudioOnly,
            forceHardwareDecode: forceHardwareDecode)
        let isHardwareCompatible: Bool? = isAudioOnly
            ? source?.audioStream?.isHardwareDecodingCompatibleAudio
            : source?.videoStream?.isHardwareDecodingCompatibleVideo

        return PlayerEngineDiagnostics(
            engineName: "MPV",
            playbackContentMode: source?.playbackContentMode ?? .video,
            decodePath: decodePath,
            playbackPipeline: .mpvDirect,
            codec: isAudioOnly ? source?.audioStream?.codecLabel : source?.videoStream?.codecLabel,
            videoCodecIdentifier: isAudioOnly ? nil : source?.videoStream?.codecs,
            audioCodecIdentifier: source?.audioStream?.codecs,
            videoCodecid: isAudioOnly ? nil : source?.videoStream?.codecid,
            audioCodecid: source?.audioStream?.codecid,
            resolution: isAudioOnly ? nil : source?.videoStream?.resolutionLabel,
            frameRate: isAudioOnly ? nil : source?.videoStream?.displayFrameRate,
            bandwidth: isAudioOnly ? source?.audioStream?.bandwidth : source?.videoStream?.bandwidth,
            dynamicRange: isAudioOnly ? .sdr : (source?.dynamicRange ?? .sdr),
            isDASH: source?.audioURL != nil,
            usesLocalHLSBridge: false,
            localPlaylistURL: nil,
            sourceVideoHost: isAudioOnly ? nil : source?.videoURL?.host,
            sourceAudioHost: source?.audioURL?.host,
            cellularBiliTrafficCompatibility: cellularState,
            hlsVideoVariantCount: 0,
            hlsVideoVariantQualities: [],
            hlsVideoVariantDetails: [],
            preferredForwardBufferDuration: 20,
            maxBufferDuration: nil,
            asynchronousDecompressionEnabled: false,
            hardwareDecodeRequested: !isAudioOnly && forceHardwareDecode,
            isHardwareDecodeCompatible: isHardwareCompatible,
            environmentSummary: environmentSummary)
    }

    // MARK: - Surface Management

    func attachSurface(_ surface: UIView) {
        surfaceView = surface
        if hostView.superview !== surface {
            hostView.removeFromSuperview()
            if surface.bounds.width > 1, surface.bounds.height > 1 {
                UIView.performWithoutAnimation {
                    hostView.frame = surface.bounds
                }
            }
            hostView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            surface.addSubview(hostView)
        }
        surface.bringSubviewToFront(hostView)
        hostView.isHidden = false
        refreshSurfaceLayout()
    }

    func detachSurface(_ surface: UIView) {
        if hostView.superview === surface {
            hostView.removeFromSuperview()
        }
        if surfaceView === surface {
            surfaceView = nil
        }
    }

    func refreshSurfaceLayout() {
        var hasValidSuperviewBounds = false
        UIView.performWithoutAnimation {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if let superview = hostView.superview,
               superview.bounds.width > 1, superview.bounds.height > 1
            {
                hasValidSuperviewBounds = true
                if hostView.frame != superview.bounds {
                    hostView.frame = superview.bounds
                }
            }
            hostView.layer.removeAllAnimations()
            hostView.layoutIfNeeded()
            hostView.syncMetalLayerGeometry()
            CATransaction.commit()
        }
        if hasValidSuperviewBounds {
            handleMetalDrawableSizeChanged(hostView.currentDrawablePixelSize)
        }
    }

    func recoverSurface() {
        guard !isStopped else { return }
        if let surfaceView, hostView.superview !== surfaceView {
            attachSurface(surfaceView)
        } else {
            refreshSurfaceLayout()
        }
        #if canImport(Libmpv)
            if !isVideoSurfaceSuspendedForBackgroundPlayback, source?.playbackContentMode != .audioOnly {
                runtime?.setVideoTrackMode("auto")
            }
        #endif
    }

    func recoverSurfaceForSeekResume() {
        recoverSurface()
    }

    @discardableResult func refreshVideoOutputForPlaybackRecovery() -> Bool {
        recoverSurface()
        return hasMedia && !isVideoSurfaceSuspendedForBackgroundPlayback
    }

    @discardableResult func rebuildPlayerItemForPlaybackRecovery(at time: TimeInterval) -> TimeInterval? {
        guard hasMedia else { return nil }
        recoverSurface()
        return seek(toTime: time)
    }

    @discardableResult func warmPausedPlaybackForRecovery() -> Bool {
        false
    }

    func setViewModel(_ viewModel: PlayerStateViewModel?) {
        self.viewModel = viewModel
    }

    func setVideoGravity(_ gravity: AVLayerVideoGravity) {
        guard videoGravity != gravity else { return }
        videoGravity = gravity
        let aspect = Self.videoAspectConfiguration(for: gravity)
        #if canImport(Libmpv)
            runtime?.setAspect(aspect)
        #else
            _ = aspect
        #endif
    }

    func setContentOverlay(_: AnyView?) {}
    func setDanmakuControls(isEnabled _: Bool, onToggle _: (() -> Void)?, onShowSettings _: (() -> Void)?) {}
    func setQualityControls(_: PlayerQualityControls?) {}
    func attachNativePlaybackController(_: AVPlayerViewController) {}
    func detachNativePlaybackController(_: AVPlayerViewController) {}

    // MARK: - Media Preparation

    func prepare(source: PlayerStreamSource) async throws {
        let isAudioOnly = source.playbackContentMode == .audioOnly
        let primaryURL: URL
        let audioFiles: [String]

        if isAudioOnly {
            guard let resolvedAudioURL = source.audioURL ?? source.videoURL else {
                throw PlayerEngineError.missingAudioURL
            }
            primaryURL = resolvedAudioURL
            audioFiles = []
        } else {
            guard let resolvedVideoURL = source.videoURL else {
                throw PlayerEngineError.missingVideoURL
            }
            primaryURL = resolvedVideoURL
            audioFiles = source.audioURL.map { [$0.absoluteString] } ?? []
        }

        playbackGeneration &+= 1
        let generation = playbackGeneration
        registerAppLifecycleObserversIfNeeded()

        isStopped = false
        hostView.isHidden = false
        hasLoadedOrLoadingMedia = true
        hasFileLoaded = false
        hasObservedPlaybackRestart = false
        didReportFirstFrame = false
        hasFailedCurrentMedia = false
        lastErrorMessage = nil
        lastPlaybackFailureReason = nil
        wantsPlayback = false
        isMPVPaused = true
        isPausedForCache = false
        isCoreIdle = true
        isEOFReached = false
        usesAlternateResizeCrop = false
        if UIApplication.shared.applicationState == .background {
            isVideoSurfaceSuspendedForBackgroundPlayback = true
        }
        cancelLiveScrubPreview()
        invalidateAudioSessionActivation()

        self.source = source
        // Pre-arm EDR on the main actor before the first HDR frame presents so MoltenVK has the right headroom.
        hostView.metalLayer.wantsExtendedDynamicRangeContent = !isAudioOnly && source.dynamicRange != .sdr
        cachedCurrentTime = source.resumeTime > 0.1 ? source.resumeTime : 0
        cachedRenderedVideoTime = nil
        cachedDuration = source.durationHint
        cachedDemuxerCacheEndTime = nil
        cachedVideoWidth = 0
        cachedVideoHeight = 0
        cachedHwdecCurrent = nil

        audioSession.prewarmIfNeeded()
        onLoadingProgressChange?(0.18)
        publishPlaybackState(.preparing)

        #if canImport(Libmpv)
            let forceHardwareDecode = PlayerSettings.shared.forceHardwareDecodeEnabled
            let bridge = ensureRuntimeBridge()
            let metalLayer = hostView.metalLayer
            let layerBox = RetainedMPVLayerBox(metalLayer)
            let widValue = Int64(Int(bitPattern: Unmanaged.passUnretained(metalLayer).toOpaque()))

            do {
                try await bridge.initializeIfNeeded(
                    layerBox: layerBox,
                    widValue: widValue,
                    forceHardwareDecode: forceHardwareDecode,
                    generation: generation)
            } catch {
                guard !Task.isCancelled, isCurrentGeneration(generation) else { return }
                hasFailedCurrentMedia = true
                lastErrorMessage = error.localizedDescription
                lastPlaybackFailureReason = HLSBridgeFailureReason(
                    layer: .local,
                    category: .decoderFailed,
                    statusCode: nil,
                    urlHost: primaryURL.host,
                    rangeDescription: nil,
                    underlyingDescription: error.localizedDescription)
                publishPlaybackState(.failed(error.localizedDescription))
                throw error
            }

            guard !Task.isCancelled, isCurrentGeneration(generation) else { return }

            let headers = Self.buildHTTPHeaderConfiguration(
                referer: source.referer,
                httpHeaders: source.httpHeaders)
            let effectiveAudio = resolvedMPVAudioState()
            let request = MPVLoadRequest(
                primaryURL: primaryURL.absoluteString,
                audioFiles: audioFiles,
                headers: headers,
                resumeTime: source.resumeTime,
                isVideoEnabled: !isAudioOnly && !isVideoSurfaceSuspendedForBackgroundPlayback,
                forceHardwareDecode: forceHardwareDecode,
                playbackRate: currentRate,
                volumePercent: effectiveAudio.volumePercent,
                isMuted: effectiveAudio.isMuted,
                aspect: Self.videoAspectConfiguration(for: videoGravity),
                generation: generation)

            let currentDrawableSize = hostView.currentDrawablePixelSize
            if currentDrawableSize.width.isFinite, currentDrawableSize.height.isFinite,
               currentDrawableSize.width > 1, currentDrawableSize.height > 1
            {
                lastReconfiguredDrawableSize = currentDrawableSize
                pendingSurfaceResizeReconfig = false
            }

            bridge.loadMedia(request)
            onLoadingProgressChange?(0.55)

            PlayerMetricsLog.record(
                .manifestStage,
                metricsID: source.metricsID,
                title: source.title,
                message: "mpvLoad video=\(source.videoStream?.codecs ?? "-")"
                    + " res=\(source.videoStream?.resolutionLabel ?? "-")"
                    + " audio=\(source.audioStream?.codecs ?? "-")"
                    + " dash=\(source.audioURL != nil)"
                    + " range=\(source.dynamicRange.rawValue)"
                    + " hwdec=\(forceHardwareDecode ? "videotoolbox" : "auto")")
        #else
            hasFailedCurrentMedia = true
            lastErrorMessage = PlayerEngineError.unsupportedMedia.localizedDescription
            publishPlaybackState(.failed(lastErrorMessage))
            throw PlayerEngineError.unsupportedMedia
        #endif
    }

    // MARK: - Transport & Audio Controls

    func play() {
        guard hasMedia else { return }
        wantsPlayback = true
        onPlaybackIntentChange?(true)
        configureAudioSession()

        guard !isAwaitingAudioSessionActivation else {
            publishPlaybackState(.buffering)
            return
        }
        startMPVPlaybackNow()
    }

    func pause() {
        pauseInternal(deactivatesAudioSession: true, notifiesStateChange: true)
    }

    func pauseForUserScrub() {
        pauseInternal(deactivatesAudioSession: false, notifiesStateChange: false)
    }

    func pauseForAppBackground() {
        guard !isStopped else { return }
        isVideoSurfaceSuspendedForBackgroundPlayback = true
        invalidateAudioSessionActivation()
        wantsPlayback = false
        onPlaybackIntentChange?(false)
        #if canImport(Libmpv)
            runtime?.suspendVideoOutputSynchronously(pausePlayback: true)
        #endif
        deactivateAudioSessionIfPossible()
        publishPlaybackState(.paused)
    }

    func pauseForNavigation() {
        pauseInternal(deactivatesAudioSession: false, notifiesStateChange: true)
    }

    func suspendForNavigation() {
        pauseInternal(deactivatesAudioSession: false, notifiesStateChange: true)
        setTemporaryAudioSuppressed(true)
    }

    func stop() {
        removeAppLifecycleObservers()
        playbackGeneration &+= 1
        let stopGeneration = playbackGeneration
        isStopped = true
        hasLoadedOrLoadingMedia = false
        hasFileLoaded = false
        hasObservedPlaybackRestart = false
        didReportFirstFrame = false
        hasFailedCurrentMedia = false
        lastErrorMessage = nil
        lastPlaybackFailureReason = nil
        wantsPlayback = false
        isMPVPaused = true
        isPausedForCache = false
        isCoreIdle = true
        isEOFReached = false
        isVideoSurfaceSuspendedForBackgroundPlayback = false
        lastReconfiguredDrawableSize = .zero
        usesAlternateResizeCrop = false
        pendingSurfaceResizeReconfig = false
        cancelLiveScrubPreview()
        invalidateAudioSessionActivation()

        source = nil
        cachedCurrentTime = nil
        cachedRenderedVideoTime = nil
        cachedDuration = nil
        cachedDemuxerCacheEndTime = nil
        cachedVideoWidth = 0
        cachedVideoHeight = 0
        cachedHwdecCurrent = nil

        hostView.isHidden = true
        surfaceView = nil
        deactivateAudioSessionIfPossible()

        #if canImport(Libmpv)
            if let activeRuntime = runtime {
                runtime = nil
                activeRuntime.suspendVideoOutputSynchronously(pausePlayback: true)
                let metalHostView = hostView
                activeRuntime.shutdownAsync { [weak self, weak metalHostView] in
                    guard self == nil || self?.playbackGeneration == stopGeneration else { return }
                    metalHostView?.removeFromSuperview()
                }
            } else {
                hostView.removeFromSuperview()
            }
        #else
            hostView.removeFromSuperview()
        #endif

        publishPlaybackState(.idle)
    }

    func setPlaybackRate(_ rate: Double) {
        let clamped = max(rate, 0.1)
        guard abs(currentRate - clamped) > 0.001 else { return }
        currentRate = clamped
        #if canImport(Libmpv)
            runtime?.setSpeed(clamped)
        #endif
    }

    func setTemporaryPlaybackRate(_ rate: Double) {
        setPlaybackRate(rate)
    }

    func syncPlaybackRateMetadata(_ rate: Double) {
        let clamped = max(rate, 0.1)
        currentRate = clamped
        #if canImport(Libmpv)
            runtime?.setSpeed(clamped)
        #endif
    }

    func setPreferredPeakBitRate(_: Double?) {}

    func setVolume(_ volume: Float) {
        targetVolume = min(max(volume, 0), 1)
        applyAudioStateToMPV()
    }

    func setMuted(_ isMuted: Bool) {
        targetMuted = isMuted
        applyAudioStateToMPV()
    }

    func setTemporaryAudioSuppressed(_ isSuppressed: Bool) {
        guard isTemporaryAudioSuppressed != isSuppressed else { return }
        isTemporaryAudioSuppressed = isSuppressed
        applyAudioStateToMPV()
    }

    func setPictureInPictureEnabled(_: Bool) {}
    func setAutomaticPictureInPictureFromInlineAllowed(_: Bool) {}

    func setBackgroundPlaybackEnabled(_ isEnabled: Bool) {
        isBackgroundPlaybackEnabled = isEnabled
    }

    func suspendVideoSurfaceForBackgroundPlayback() {
        isVideoSurfaceSuspendedForBackgroundPlayback = true
        #if canImport(Libmpv)
            runtime?.suspendVideoOutputSynchronously(pausePlayback: false)
        #endif
    }

    func restoreVideoSurfaceAfterBackgroundPlayback() {
        guard isVideoSurfaceSuspendedForBackgroundPlayback else { return }
        isVideoSurfaceSuspendedForBackgroundPlayback = false
        #if canImport(Libmpv)
            if !isStopped, source?.playbackContentMode != .audioOnly {
                runtime?.setVideoTrackMode("auto")
            }
        #endif
        refreshSurfaceLayout()
        pendingSurfaceResizeReconfig = true
        flushPendingSurfaceResizeReconfigIfNeeded()
    }

    // MARK: - Seeking & Buffering

    func seek(toTime time: TimeInterval) -> TimeInterval? {
        guard hasMedia else { return nil }
        cancelLiveScrubPreview()
        let target = clampSeekTime(time, durationHint: nil)
        cachedCurrentTime = target
        isEOFReached = false
        #if canImport(Libmpv)
            runtime?.seek(to: target)
        #endif
        if wantsPlayback { publishPlaybackState(.buffering) }
        return target
    }

    func seekToLiveEdge() -> TimeInterval? {
        guard hasMedia, let cacheEnd = cachedDemuxerCacheEndTime, cacheEnd.isFinite, cacheEnd > 0 else {
            return nil
        }
        let target = max(cacheEnd - 1.0, 0)
        return seek(toTime: target)
    }

    func seek(toProgress progress: Double, duration: TimeInterval?) -> TimeInterval? {
        guard hasMedia else { return nil }
        let resolvedDuration = effectiveDuration(durationHint: duration)
        guard resolvedDuration > 0 else { return nil }
        let target = min(max(progress, 0), 1) * resolvedDuration
        return seek(toTime: target)
    }

    func seek(by interval: TimeInterval, from currentTime: TimeInterval, duration: TimeInterval?) -> TimeInterval? {
        guard hasMedia else { return nil }
        let target = clampSeekTime(currentTime + interval, durationHint: duration)
        return seek(toTime: target)
    }

    func scrubLivePreview(toProgress progress: Double, duration: TimeInterval?) {
        guard hasMedia else { return }
        let resolvedDuration = effectiveDuration(durationHint: duration)
        guard resolvedDuration > 0 else { return }
        let target = min(max(progress, 0), 1) * resolvedDuration
        pendingLiveScrubTarget = target
        cachedCurrentTime = target
        guard !isLiveScrubInFlight else { return }
        dispatchNextLiveScrub()
    }

    func seekAfterUserScrub(toProgress progress: Double, duration: TimeInterval?) async -> TimeInterval? {
        guard hasMedia else { return nil }
        cancelLiveScrubPreview()
        let resolvedDuration = effectiveDuration(durationHint: duration)
        guard resolvedDuration > 0 else { return nil }
        let target = min(max(progress, 0), 1) * resolvedDuration
        let generation = playbackGeneration
        wantsPlayback = false
        isEOFReached = false
        cachedCurrentTime = target
        publishPlaybackState(.buffering)

        #if canImport(Libmpv)
            if let bridge = runtime {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    bridge.seek(to: target) {
                        continuation.resume()
                    }
                }
            }
        #endif

        guard isCurrentGeneration(generation), hasMedia else { return nil }
        return target
    }

    func isTimeBuffered(_ time: TimeInterval) -> Bool {
        guard hasMedia, time.isFinite, time >= 0 else { return false }
        let ranges = currentBufferedRanges()
        return ranges.contains { range in
            time >= range.start - 0.4 && time <= range.end - 0.1
        }
    }

    func snapshot(durationHint: TimeInterval?) -> PlayerPlaybackSnapshot {
        let resolvedDuration = effectiveDuration(durationHint: durationHint)
        let isActivelyPlaying = !isStopped && hasFileLoaded && !isMPVPaused && !isPausedForCache && !isCoreIdle
        return PlayerPlaybackSnapshot(
            currentTime: cachedCurrentTime,
            renderedVideoTime: cachedRenderedVideoTime ?? cachedCurrentTime,
            requiresRenderedVideoTimeForRecovery: false,
            duration: resolvedDuration > 0 ? resolvedDuration : durationHint,
            isPlaying: isActivelyPlaying,
            isSeekable: hasFileLoaded || resolvedDuration > 0,
            bufferedRanges: currentBufferedRanges(),
            bufferObservationAvailable: hasMedia)
    }

    func recoveryBufferSnapshot() -> PlayerPlaybackSnapshot? {
        guard hasMedia else { return nil }
        return snapshot(durationHint: nil)
    }

    func currentRenderedVideoTime() -> TimeInterval? {
        cachedRenderedVideoTime ?? cachedCurrentTime
    }

    func currentVideoFrameImage() -> UIImage? {
        nil
    }

    func currentSurfaceSnapshotImage() -> UIImage? {
        // Never invoke `drawHierarchy`/`layer.render` on a live `framebufferOnly = true` CAMetalLayer.
        nil
    }

    func pictureInPictureContentSource() -> AVPictureInPictureController.ContentSource? {
        nil
    }

    func togglePictureInPicture() {}
    func stopPictureInPictureIfNeeded() {}
    func invalidatePictureInPicturePlaybackState() {}
    func setExternalPlaybackAllowed(_: Bool) {}

    @discardableResult func switchToExternalDirectStream(url _: URL, headers _: [String: String]) -> Bool {
        false
    }

    // MARK: - Private Runtime Helpers

    #if canImport(Libmpv)
        private func ensureRuntimeBridge() -> MPVRuntimeBridge {
            if let existing = runtime { return existing }
            let bridge = MPVRuntimeBridge { [weak self] generation, events in
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        self?.handleRuntimeEventBatch(generation: generation, events: events)
                    }
                }
            }
            runtime = bridge
            return bridge
        }
    #endif

    private func handleRuntimeEventBatch(generation: Int, events: [MPVRuntimeEvent]) {
        guard !isStopped, isCurrentGeneration(generation) else { return }

        var shouldSyncState = false
        var shouldFlushSurfaceResizeReconfig = false
        for event in events {
            switch event {
            case .fileLoaded:
                hasFileLoaded = true
                hasFailedCurrentMedia = false
                usesAlternateResizeCrop = false
                if !pendingSurfaceResizeReconfig {
                    let currentSize = hostView.currentDrawablePixelSize
                    if currentSize.width.isFinite, currentSize.height.isFinite,
                       currentSize.width > 1, currentSize.height > 1
                    {
                        lastReconfiguredDrawableSize = currentSize
                    }
                }
                onLoadingProgressChange?(0.86)
                if source?.playbackContentMode == .audioOnly {
                    reportFirstFrameIfNeeded(at: cachedCurrentTime ?? 0)
                }
                if wantsPlayback {
                    startMPVPlaybackNow()
                } else {
                    publishPlaybackState(.ready)
                }
                shouldSyncState = true
                shouldFlushSurfaceResizeReconfig = true

            case .videoReconfig:
                if hasFileLoaded, !isVideoSurfaceSuspendedForBackgroundPlayback {
                    cachedRenderedVideoTime = cachedCurrentTime ?? cachedRenderedVideoTime
                }
                shouldFlushSurfaceResizeReconfig = true

            case .playbackRestart:
                hasObservedPlaybackRestart = true
                if hasFileLoaded {
                    let current = cachedCurrentTime ?? 0
                    cachedRenderedVideoTime = current
                    reportFirstFrameIfNeeded(at: current)
                }
                shouldSyncState = true
                shouldFlushSurfaceResizeReconfig = true

            case .endFileEOF:
                isEOFReached = true
                wantsPlayback = false
                publishPlaybackState(.ended)

            case let .endFileError(message):
                hasFailedCurrentMedia = true
                wantsPlayback = false
                lastErrorMessage = message
                lastPlaybackFailureReason = HLSBridgeFailureReason(
                    layer: .stream,
                    category: .unknown,
                    statusCode: nil,
                    urlHost: source?.videoURL?.host ?? source?.audioURL?.host,
                    rangeDescription: nil,
                    underlyingDescription: message)
                Self.logger.error("mpv playback error: \(message, privacy: .public)")
                publishPlaybackState(.failed(message))

            case let .timePos(seconds):
                guard seconds.isFinite, seconds >= 0 else { continue }
                let previous = cachedCurrentTime
                cachedCurrentTime = seconds
                if hasFileLoaded, !isMPVPaused || hasObservedPlaybackRestart {
                    cachedRenderedVideoTime = seconds
                }
                if hasFileLoaded, !didReportFirstFrame,
                   hasObservedPlaybackRestart || (seconds > 0 && previous != seconds)
                {
                    reportFirstFrameIfNeeded(at: seconds)
                }

            case let .duration(seconds):
                if seconds.isFinite, seconds > 0 {
                    cachedDuration = seconds
                }

            case let .pause(paused):
                isMPVPaused = paused
                shouldSyncState = true

            case let .pausedForCache(buffering):
                isPausedForCache = buffering
                shouldSyncState = true

            case let .eofReached(reached):
                isEOFReached = reached
                if reached, hasFileLoaded, !hasFailedCurrentMedia {
                    wantsPlayback = false
                    publishPlaybackState(.ended)
                } else {
                    shouldSyncState = true
                }

            case let .demuxerCacheTime(cacheEnd):
                if cacheEnd.isFinite, cacheEnd >= 0 {
                    cachedDemuxerCacheEndTime = cacheEnd
                }

            case let .videoWidth(width):
                if width > 0 {
                    cachedVideoWidth = width
                    shouldFlushSurfaceResizeReconfig = true
                }

            case let .videoHeight(height):
                if height > 0 {
                    cachedVideoHeight = height
                    shouldFlushSurfaceResizeReconfig = true
                }

            case let .hwdecCurrent(value):
                cachedHwdecCurrent = value

            case let .coreIdle(idle):
                isCoreIdle = idle
                shouldSyncState = true

            case let .videoSigPeak(sigPeak):
                applyObservedVideoSigPeak(sigPeak)
            }
        }

        if shouldFlushSurfaceResizeReconfig {
            flushPendingSurfaceResizeReconfigIfNeeded()
        }
        if shouldSyncState {
            syncDerivedPlaybackState()
        }
    }

    private func handleMetalDrawableSizeChanged(_ size: CGSize) {
        guard size.width.isFinite, size.height.isFinite, size.width > 1, size.height > 1 else { return }
        if !pendingSurfaceResizeReconfig,
           abs(size.width - lastReconfiguredDrawableSize.width) <= 1.0,
           abs(size.height - lastReconfiguredDrawableSize.height) <= 1.0
        {
            return
        }

        guard hasFileLoaded,
              !isVideoSurfaceSuspendedForBackgroundPlayback,
              source?.playbackContentMode != .audioOnly,
              cachedVideoWidth > 2,
              cachedVideoHeight > 2,
              !isStopped
        else {
            pendingSurfaceResizeReconfig = true
            return
        }

        lastReconfiguredDrawableSize = size
        pendingSurfaceResizeReconfig = false
        usesAlternateResizeCrop.toggle()
        let crop = Self.surfaceResizeCropOption(
            videoWidth: cachedVideoWidth,
            videoHeight: cachedVideoHeight,
            useAlternateCrop: usesAlternateResizeCrop)
        #if canImport(Libmpv)
            runtime?.triggerSurfaceResizeReconfig(
                cropOption: crop,
                refreshPausedFrame: isMPVPaused && !wantsPlayback)
        #else
            _ = crop
        #endif
    }

    private func flushPendingSurfaceResizeReconfigIfNeeded() {
        guard hasFileLoaded,
              !isVideoSurfaceSuspendedForBackgroundPlayback,
              source?.playbackContentMode != .audioOnly,
              cachedVideoWidth > 2,
              cachedVideoHeight > 2,
              !isStopped
        else { return }

        let currentSize = hostView.currentDrawablePixelSize
        guard currentSize.width.isFinite, currentSize.height.isFinite,
              currentSize.width > 1, currentSize.height > 1
        else { return }

        let differsFromLastReconfig =
            abs(currentSize.width - lastReconfiguredDrawableSize.width) > 1.0
            || abs(currentSize.height - lastReconfiguredDrawableSize.height) > 1.0
        guard pendingSurfaceResizeReconfig || differsFromLastReconfig else { return }
        handleMetalDrawableSizeChanged(currentSize)
    }

    func applyObservedVideoSigPeak(_ sigPeak: Double) {
        guard sigPeak.isFinite, sigPeak > 0 else { return }
        let wantsEDR = Self.shouldEnableExtendedDynamicRange(
            sigPeak: sigPeak,
            isAudioOnly: source?.playbackContentMode == .audioOnly)
        if hostView.metalLayer.wantsExtendedDynamicRangeContent != wantsEDR {
            hostView.metalLayer.wantsExtendedDynamicRangeContent = wantsEDR
        }
    }

    // MARK: - App Lifecycle GPU Protection

    private func registerAppLifecycleObserversIfNeeded() {
        guard lifecycleObservers.isEmpty else { return }
        let center = NotificationCenter.default
        let resignObserver = center.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.handleAppWillResignActive() }
            } else {
                DispatchQueue.main.sync {
                    MainActor.assumeIsolated { self?.handleAppWillResignActive() }
                }
            }
        }
        let backgroundObserver = center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.handleAppDidEnterBackground() }
            } else {
                DispatchQueue.main.sync {
                    MainActor.assumeIsolated { self?.handleAppDidEnterBackground() }
                }
            }
        }
        let activeObserver = center.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.handleAppDidBecomeActive() }
            } else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.handleAppDidBecomeActive() }
                }
            }
        }
        lifecycleObservers = [resignObserver, backgroundObserver, activeObserver]
    }

    nonisolated private func removeAppLifecycleObservers() {
        let observers = lifecycleObservers
        lifecycleObservers = []
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func handleAppWillResignActive() {
        // Keep video output alive across transient inactive overlays (Control Center,
        // Notification Center, Face ID, permission alerts). GPU suspension runs
        // synchronously on `didEnterBackground`, which is when iOS forbids Metal submits.
    }

    private func handleAppDidEnterBackground() {
        guard !isStopped else { return }
        isVideoSurfaceSuspendedForBackgroundPlayback = true
        #if canImport(Libmpv)
            runtime?.suspendVideoOutputSynchronously(pausePlayback: !isBackgroundPlaybackEnabled)
        #endif
    }

    private func handleAppDidBecomeActive() {
        guard !isStopped, isVideoSurfaceSuspendedForBackgroundPlayback else { return }
        isVideoSurfaceSuspendedForBackgroundPlayback = false
        #if canImport(Libmpv)
            if source?.playbackContentMode != .audioOnly {
                runtime?.setVideoTrackMode("auto")
            }
        #endif
        refreshSurfaceLayout()
        pendingSurfaceResizeReconfig = true
        flushPendingSurfaceResizeReconfigIfNeeded()
    }

    private func syncDerivedPlaybackState() {
        guard !isStopped, !hasFailedCurrentMedia else { return }
        if isEOFReached, hasFileLoaded {
            publishPlaybackState(.ended)
            return
        }
        guard hasFileLoaded else {
            publishPlaybackState(.preparing)
            return
        }
        if wantsPlayback {
            if isPausedForCache || isAwaitingAudioSessionActivation || isMPVPaused || isCoreIdle {
                publishPlaybackState(.buffering)
            } else {
                onLoadingProgressChange?(1.0)
                publishPlaybackState(.playing)
            }
        } else if lastPlaybackState != .ready, lastPlaybackState != .ended {
            publishPlaybackState(.paused)
        }
    }

    private func reportFirstFrameIfNeeded(at time: TimeInterval) {
        guard !didReportFirstFrame, !isStopped else { return }
        didReportFirstFrame = true
        let safeTime = time.isFinite && time >= 0 ? time : 0
        cachedRenderedVideoTime = safeTime
        onLoadingProgressChange?(1.0)
        onFirstFrame?(safeTime)
    }

    private func startMPVPlaybackNow() {
        guard hasMedia, wantsPlayback, !isAwaitingAudioSessionActivation else { return }
        applyAudioStateToMPV()
        #if canImport(Libmpv)
            runtime?.setSpeed(currentRate)
            runtime?.setPaused(false)
        #endif
        if hasFileLoaded, !isPausedForCache, !isCoreIdle {
            publishPlaybackState(.playing)
        } else {
            publishPlaybackState(.buffering)
        }
    }

    private func pauseInternal(deactivatesAudioSession: Bool, notifiesStateChange: Bool) {
        guard !isStopped else { return }
        invalidateAudioSessionActivation()
        wantsPlayback = false
        onPlaybackIntentChange?(false)
        #if canImport(Libmpv)
            runtime?.setPaused(true)
        #endif
        if deactivatesAudioSession {
            deactivateAudioSessionIfPossible()
        }
        if notifiesStateChange {
            publishPlaybackState(.paused)
        } else {
            lastPlaybackState = .paused
        }
    }

    private func dispatchNextLiveScrub() {
        guard hasMedia, let target = pendingLiveScrubTarget else { return }
        pendingLiveScrubTarget = nil
        isLiveScrubInFlight = true
        liveScrubGeneration &+= 1
        let scrubGen = liveScrubGeneration
        let playGen = playbackGeneration

        #if canImport(Libmpv)
            if let bridge = runtime {
                bridge.seek(to: target, keyframesOnly: true) { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self, self.isCurrentGeneration(playGen), self.liveScrubGeneration == scrubGen else {
                            return
                        }
                        self.isLiveScrubInFlight = false
                        if self.pendingLiveScrubTarget != nil {
                            self.dispatchNextLiveScrub()
                        }
                    }
                }
                return
            }
        #endif
        isLiveScrubInFlight = false
    }

    private func cancelLiveScrubPreview() {
        liveScrubGeneration &+= 1
        isLiveScrubInFlight = false
        pendingLiveScrubTarget = nil
    }

    private func resolvedMPVAudioState() -> (volumePercent: Double, isMuted: Bool) {
        if isTemporaryAudioSuppressed {
            return (0, true)
        }
        return (Double(targetVolume) * 100.0, targetMuted)
    }

    private func applyAudioStateToMPV() {
        let state = resolvedMPVAudioState()
        #if canImport(Libmpv)
            runtime?.setAudioState(volumePercent: state.volumePercent, isMuted: state.isMuted)
        #else
            _ = state
        #endif
    }

    private func effectiveDuration(durationHint: TimeInterval?) -> TimeInterval {
        if let cachedDuration, cachedDuration.isFinite, cachedDuration > 0 { return cachedDuration }
        if let durationHint, durationHint.isFinite, durationHint > 0 { return durationHint }
        if let sourceHint = source?.durationHint, sourceHint.isFinite, sourceHint > 0 { return sourceHint }
        return 0
    }

    private func clampSeekTime(_ time: TimeInterval, durationHint: TimeInterval?) -> TimeInterval {
        guard time.isFinite else { return 0 }
        let duration = effectiveDuration(durationHint: durationHint)
        if duration > 0 {
            return min(max(time, 0), duration)
        }
        return max(time, 0)
    }

    private func currentBufferedRanges() -> [PlayerBufferedRange] {
        guard let cacheEnd = cachedDemuxerCacheEndTime, cacheEnd.isFinite, cacheEnd > 0 else {
            return []
        }
        let start = max(min(cachedCurrentTime ?? 0, cacheEnd), 0)
        guard cacheEnd > start else { return [] }
        return [PlayerBufferedRange(start: start, end: cacheEnd)]
    }

    private func isCurrentGeneration(_ generation: Int) -> Bool {
        !isStopped && playbackGeneration == generation
    }

    private func publishPlaybackState(_ state: PlayerEnginePlaybackState) {
        guard lastPlaybackState != state else { return }
        lastPlaybackState = state
        onPlaybackStateChange?(state)
    }

    // MARK: - Audio Session Coordination

    private func invalidateAudioSessionActivation() {
        audioSessionActivationGeneration &+= 1
        isAwaitingAudioSessionActivation = false
    }

    private func configureAudioSession() {
        audioSessionActivationGeneration &+= 1
        let generation = audioSessionActivationGeneration
        var isReturningSynchronously = true
        isAwaitingAudioSessionActivation = true

        audioSession.activate(
            when: { [weak self] in
                guard let self, !self.isStopped, self.audioSessionActivationGeneration == generation else {
                    return false
                }
                if !isReturningSynchronously, let viewModel = self.viewModel {
                    let isActive = ActivePlaybackCoordinator.shared.isActive(viewModel)
                    if !isActive { self.isAwaitingAudioSessionActivation = false }
                    return isActive
                }
                return true
            },
            completion: { [weak self] _ in
                guard let self else { return }
                self.isAwaitingAudioSessionActivation = false
                if !isReturningSynchronously, self.wantsPlayback {
                    self.startMPVPlaybackNow()
                }
            })
        isReturningSynchronously = false
    }

    private func deactivateAudioSessionIfPossible() {
        guard let viewModel, ActivePlaybackCoordinator.shared.isActive(viewModel) else { return }
        let sampleID = viewModel.manualPauseAudioDeactivationSampleID
        audioSession.deactivate { [weak viewModel] milliseconds, succeeded in
            guard let sampleID else { return }
            viewModel?.recordManualPauseAudioDeactivation(
                milliseconds: milliseconds, succeeded: succeeded, sampleID: sampleID)
        }
    }
}
