import CoreGraphics
import Foundation
import ImageIO
#if canImport(SwiftUI)
import SwiftUI
#endif
#if canImport(UIKit)
import UIKit
#endif

nonisolated enum AnimatedImageFrameTiming {
    static let defaultDelay: TimeInterval = 0.1
    static let minimumValidDelay: TimeInterval = 0.011
    static let maximumDelay: TimeInterval = 60.0
    static let singleFrameMaxPixelCap = 8_192
    static let animatedFrameMaxPixelCap = 1_600

    static func normalizedDelay(rawSeconds: Double?) -> TimeInterval {
        guard let rawSeconds, rawSeconds.isFinite, rawSeconds >= minimumValidDelay else {
            return defaultDelay
        }
        return min(maximumDelay, rawSeconds)
    }

    static func normalizedDelay(from properties: [CFString: Any]?) -> TimeInterval {
        guard let properties else { return defaultDelay }
        let gifDict = properties[kCGImagePropertyGIFDictionary] as? [CFString: Any]
        let webpDict = properties[kCGImagePropertyWebPDictionary] as? [CFString: Any]
        let rawDelay =
            (gifDict?[kCGImagePropertyGIFUnclampedDelayTime] as? NSNumber)?.doubleValue
            ?? (gifDict?[kCGImagePropertyGIFDelayTime] as? NSNumber)?.doubleValue
            ?? (webpDict?[kCGImagePropertyWebPUnclampedDelayTime] as? NSNumber)?.doubleValue
            ?? (webpDict?[kCGImagePropertyWebPDelayTime] as? NSNumber)?.doubleValue
        return normalizedDelay(rawSeconds: rawDelay)
    }

    static func targetMaxPixelSize(frameCount: Int, requestedMaxPixelSize: Int) -> Int {
        let clampedRequested = max(requestedMaxPixelSize, 1)
        let cap = frameCount > 1 ? animatedFrameMaxPixelCap : singleFrameMaxPixelCap
        return min(clampedRequested, cap)
    }
}

/// Bounded streaming single-frame GIF/WebP decoder inspired by LiLite's GalleryFrames actor.
/// Serializes ImageIO access per file and keeps only one decoded frame in memory at a time.
actor StreamingAnimatedImageDecoder {
    struct DecodedFrame: Sendable {
        let image: CGImage
        let count: Int
        let delay: TimeInterval
    }

    let fileURL: URL
    let maxPixelSize: Int
    private var source: CGImageSource?
    private var didOpenSource = false

    init(fileURL: URL, maxPixelSize: Int = AnimatedImageFrameTiming.animatedFrameMaxPixelCap) {
        self.fileURL = fileURL
        self.maxPixelSize = max(maxPixelSize, 1)
    }

    private func openSourceIfNeeded() -> CGImageSource? {
        if didOpenSource { return source }
        didOpenSource = true
        let opts: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldCacheImmediately: false,
        ]
        source = CGImageSourceCreateWithURL(fileURL as CFURL, opts as CFDictionary)
        return source
    }

    func frameCount() -> Int {
        guard let source = openSourceIfNeeded() else { return 0 }
        return CGImageSourceGetCount(source)
    }

    func releaseSource() {
        source = nil
        didOpenSource = false
    }

    func decodeFrame(at index: Int) -> DecodedFrame? {
        guard !Task.isCancelled, let source = openSourceIfNeeded() else { return nil }
        let count = CGImageSourceGetCount(source)
        guard index >= 0, index < count else { return nil }
        let effectiveCap = AnimatedImageFrameTiming.targetMaxPixelSize(
            frameCount: count, requestedMaxPixelSize: maxPixelSize)
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        let delay = count > 1 ? AnimatedImageFrameTiming.normalizedDelay(from: properties) : 0
        let width = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let height = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        let fitsWithinBudget = width > 0 && height > 0 && max(width, height) <= effectiveCap
        let cgImage: CGImage?
        if fitsWithinBudget {
            let imageOptions: [CFString: Any] = [
                kCGImageSourceShouldCache: false,
                kCGImageSourceShouldCacheImmediately: false,
            ]
            cgImage = CGImageSourceCreateImageAtIndex(source, index, imageOptions as CFDictionary)
        } else {
            let thumbnailOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: effectiveCap,
                kCGImageSourceShouldCache: false,
                kCGImageSourceShouldCacheImmediately: false,
            ]
            cgImage = CGImageSourceCreateThumbnailAtIndex(source, index, thumbnailOptions as CFDictionary)
        }
        guard let cgImage else { return nil }
        return DecodedFrame(image: cgImage, count: count, delay: delay)
    }
}

struct ZoomyAnimatedImageDecodeBudget: Equatable {
    let maximumFrameCount, maximumPixelSize, maximumDecodedPixels: Int
    static func current(targetPixelSize: Int) -> Self {
        let info = ProcessInfo.processInfo
        let isConstrained = info.isLowPowerModeEnabled || (info.thermalState != .nominal && info.thermalState != .fair)
        return make(targetPixelSize: targetPixelSize, isConstrained: isConstrained)
    }
    static func make(targetPixelSize: Int, isConstrained: Bool) -> Self {
        let target = max(targetPixelSize, 1)
        return isConstrained
            ? Self(maximumFrameCount: 14, maximumPixelSize: min(target, 900), maximumDecodedPixels: 9_000_000)
            : Self(maximumFrameCount: 24, maximumPixelSize: min(target, 1_280), maximumDecodedPixels: 18_000_000)
    }
}

nonisolated struct AnimatedImageMetadata: Equatable, Sendable {
    let frameCount: Int
    let width: Int
    let height: Int
    var isAnimated: Bool { frameCount > 1 }
    var canvasPixels: Int {
        guard width > 0, height > 0 else { return 0 }
        let (product, overflow) = width.multipliedReportingOverflow(by: height)
        return overflow ? Int.max : product
    }

    static func inspect(fileURL: URL) -> AnimatedImageMetadata? {
        let cacheKey = fileURL.path
        if let cached = AnimatedImageMetadataCache.shared.value(for: cacheKey) {
            return cached
        }
        let opts: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldCacheImmediately: false,
        ]
        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, opts as CFDictionary),
              let metadata = inspect(source: source)
        else { return nil }
        AnimatedImageMetadataCache.shared.store(metadata, for: cacheKey)
        return metadata
    }

    static func inspect(data: Data) -> AnimatedImageMetadata? {
        let opts: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldCacheImmediately: false,
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, opts as CFDictionary) else {
            return nil
        }
        return inspect(source: source)
    }

    static func storeCached(_ metadata: AnimatedImageMetadata, forFileURL fileURL: URL) {
        AnimatedImageMetadataCache.shared.store(metadata, for: fileURL.path)
    }

    private static func inspect(source: CGImageSource) -> AnimatedImageMetadata? {
        let count = CGImageSourceGetCount(source)
        guard count > 0 else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let width = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let height = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        return AnimatedImageMetadata(frameCount: count, width: width, height: height)
    }
}

private nonisolated final class AnimatedImageMetadataCache: @unchecked Sendable {
    static let shared = AnimatedImageMetadataCache()
    private static let maximumEntryCount = 512
    private let lock = NSLock()
    private var entries: [String: AnimatedImageMetadata] = [:]
    private var order: [String] = []

    func value(for key: String) -> AnimatedImageMetadata? {
        lock.withLock {
            guard let metadata = entries[key] else { return nil }
            if let index = order.firstIndex(of: key) {
                order.remove(at: index)
                order.append(key)
            }
            return metadata
        }
    }

    func store(_ metadata: AnimatedImageMetadata, for key: String) {
        lock.withLock {
            if entries[key] != nil {
                entries[key] = metadata
                if let index = order.firstIndex(of: key) {
                    order.remove(at: index)
                    order.append(key)
                }
                return
            }
            entries[key] = metadata
            order.append(key)
            while order.count > Self.maximumEntryCount {
                let evicted = order.removeFirst()
                entries.removeValue(forKey: evicted)
            }
        }
    }
}

nonisolated enum AnimatedImageAutoplayPolicy {
    static let normalInlineMaxBytes = SharedBiliImageTransport.inlineGIFAutoplayMaxBytes
    static let constrainedInlineMaxBytes = SharedBiliImageTransport.constrainedInlineGIFAutoplayMaxBytes
    static let fullscreenMaxBytes = SharedBiliImageTransport.fullscreenGIFMaxBytes
    static let inlineMaxCanvasPixels = 16_000_000
    static let fullscreenMaxCanvasPixels = 25_000_000
    static let normalInlineMaxFrameCount = 240
    static let constrainedInlineMaxFrameCount = 120
    static let normalMaxConcurrentInlinePlayers = 4
    static let constrainedMaxConcurrentInlinePlayers = 2
    static let normalInlineMaxPixelSize = 720
    static let constrainedInlineMaxPixelSize = 360

    static func isConstrainedEnvironment(
        isLowPowerMode: Bool,
        thermalState: ProcessInfo.ThermalState,
        isCellularOrConstrainedNetwork: Bool
    ) -> Bool {
        isLowPowerMode
            || isCellularOrConstrainedNetwork
            || (thermalState != .nominal && thermalState != .fair)
    }

    static var isCurrentlyConstrained: Bool {
        let env = PlaybackEnvironment.current
        return isConstrainedEnvironment(
            isLowPowerMode: env.isLowPowerModeEnabled,
            thermalState: ProcessInfo.processInfo.thermalState,
            isCellularOrConstrainedNetwork: env.networkClass == .cellular
                || env.networkClass == .constrained
                || env.isLowDataModeEnabled)
    }

    static func inlineMaxBytes(isConstrained: Bool) -> Int {
        isConstrained ? constrainedInlineMaxBytes : normalInlineMaxBytes
    }

    static func inlineMaxFrameCount(isConstrained: Bool) -> Int {
        isConstrained ? constrainedInlineMaxFrameCount : normalInlineMaxFrameCount
    }

    static func inlineMaxPixelSize(requested: Int?, isConstrained: Bool) -> Int {
        let cap = isConstrained ? constrainedInlineMaxPixelSize : normalInlineMaxPixelSize
        guard let requested, requested > 0 else { return min(480, cap) }
        return min(requested, cap)
    }

    static func maxConcurrentInlinePlayers(
        isConstrained: Bool,
        reduceMotion: Bool,
        isSceneActive: Bool
    ) -> Int {
        guard !reduceMotion, isSceneActive else { return 0 }
        return isConstrained ? constrainedMaxConcurrentInlinePlayers : normalMaxConcurrentInlinePlayers
    }

    static func allowsInlineAutoplay(metadata: AnimatedImageMetadata, isConstrained: Bool) -> Bool {
        guard metadata.isAnimated,
              metadata.frameCount <= inlineMaxFrameCount(isConstrained: isConstrained)
        else { return false }
        let pixels = metadata.canvasPixels
        return pixels > 0 && pixels <= inlineMaxCanvasPixels
    }
}

#if canImport(UIKit)
@MainActor final class AnimatedImagePlaybackCoordinator {
    static let shared = AnimatedImagePlaybackCoordinator()

    private var activeLeases: [UUID: () -> Void] = [:]
    private var leaseOrder: [UUID] = []
    private var resumeHandlers: [UUID: () -> Void] = [:]
    private var isSceneActive: Bool
    private var reduceMotion: Bool
    private var observers: [NSObjectProtocol] = []

    private init() {
        let appState = UIApplication.shared.applicationState
        isSceneActive = appState != .background
        reduceMotion = UIAccessibility.isReduceMotionEnabled
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isSceneActive = false
                self?.enforceLimit()
            }
        })
        observers.append(center.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isSceneActive = true
                self?.enforceLimit()
                self?.notifyResumableObservers()
            }
        })
        observers.append(center.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.enforceLimit()
                self?.notifyResumableObservers()
            }
        })
        observers.append(center.addObserver(
            forName: Notification.Name.NSProcessInfoPowerStateDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.enforceLimit()
                self?.notifyResumableObservers()
            }
        })
        observers.append(center.addObserver(
            forName: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reduceMotion = UIAccessibility.isReduceMotionEnabled
                self?.enforceLimit()
                self?.notifyResumableObservers()
            }
        })
    }

    func registerResumable(id: UUID, handler: @escaping () -> Void) {
        resumeHandlers[id] = handler
    }

    func unregisterResumable(id: UUID) {
        resumeHandlers.removeValue(forKey: id)
    }

    private func notifyResumableObservers() {
        guard maxConcurrentPlayers > 0 else { return }
        for handler in Array(resumeHandlers.values) {
            handler()
        }
    }

    var activePlayerCount: Int { activeLeases.count }

    var maxConcurrentPlayers: Int {
        AnimatedImageAutoplayPolicy.maxConcurrentInlinePlayers(
            isConstrained: AnimatedImageAutoplayPolicy.isCurrentlyConstrained,
            reduceMotion: reduceMotion,
            isSceneActive: isSceneActive)
    }

    func acquire(id: UUID, onRevoke: @escaping () -> Void) -> Bool {
        if activeLeases[id] != nil {
            activeLeases[id] = onRevoke
            return maxConcurrentPlayers > 0
        }
        let limit = maxConcurrentPlayers
        guard limit > 0, activeLeases.count < limit else { return false }
        activeLeases[id] = onRevoke
        leaseOrder.append(id)
        return true
    }

    func release(id: UUID) {
        activeLeases.removeValue(forKey: id)
        leaseOrder.removeAll { $0 == id }
    }

    private func enforceLimit() {
        let limit = maxConcurrentPlayers
        guard activeLeases.count > limit else { return }
        while activeLeases.count > limit, !leaseOrder.isEmpty {
            let evicted = leaseOrder.removeFirst()
            if let revoke = activeLeases.removeValue(forKey: evicted) {
                revoke()
            }
        }
    }
}

final class StreamingAnimatedUIImageView: UIView {
    private let imageView: UIImageView = {
        let view = UIImageView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.contentMode = .scaleAspectFit
        view.layer.magnificationFilter = .trilinear
        view.layer.minificationFilter = .trilinear
        return view
    }()

    private let leaseID = UUID()
    private var animatedFileURL: URL?
    private var animatedMaxPixelSize: Int = AnimatedImageAutoplayPolicy.normalInlineMaxPixelSize
    private var wantsAnimation = false
    private var hasLease = false
    private var animatedDecoder: StreamingAnimatedImageDecoder?
    private var animationTask: Task<Void, Never>?
    private var activeAnimationTaskID: UUID?
    private var animationFrameIndex = 0
    private var animationFrameDelay: TimeInterval = AnimatedImageFrameTiming.defaultDelay

    var image: UIImage? {
        didSet {
            guard image !== oldValue else { return }
            if animationTask == nil || imageView.image == nil {
                imageView.image = image
            }
        }
    }

    var displayContentMode: UIView.ContentMode = .scaleAspectFit {
        didSet { imageView.contentMode = displayContentMode }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        isOpaque = false
        backgroundColor = .clear
        addSubview(imageView)
        AnimatedImagePlaybackCoordinator.shared.registerResumable(id: leaseID) { [weak self] in
            self?.updatePlaybackState()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    isolated deinit {
        stopPlaybackAndReleaseLease()
        AnimatedImagePlaybackCoordinator.shared.unregisterResumable(id: leaseID)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        imageView.frame = bounds
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            stopPlaybackAndReleaseLease()
        } else {
            updatePlaybackState()
        }
    }

    func configureStreamingAnimation(fileURL: URL?, fallbackImage: UIImage? = nil, maxPixelSize: Int, isActive: Bool) {
        let clampedMaxPixelSize = max(maxPixelSize, 1)
        if animatedFileURL != fileURL || animatedMaxPixelSize != clampedMaxPixelSize {
            stopPlaybackAndReleaseLease()
            animatedFileURL = fileURL
            animatedMaxPixelSize = clampedMaxPixelSize
            animatedDecoder = fileURL.map {
                StreamingAnimatedImageDecoder(fileURL: $0, maxPixelSize: self.animatedMaxPixelSize)
            }
            animationFrameIndex = 0
            animationFrameDelay = AnimatedImageFrameTiming.defaultDelay
            if let fallbackImage {
                image = fallbackImage
                imageView.image = fallbackImage
            } else if fileURL == nil {
                imageView.image = image
            } else {
                imageView.image = nil
            }
        } else if let fallbackImage, image !== fallbackImage {
            image = fallbackImage
            if animationTask == nil {
                imageView.image = fallbackImage
            }
        }
        wantsAnimation = isActive && fileURL != nil
        updatePlaybackState()
    }

    func stopStreamingAnimation() {
        wantsAnimation = false
        stopPlaybackAndReleaseLease()
        animatedDecoder = nil
        animatedFileURL = nil
        animationFrameIndex = 0
    }

    private func updatePlaybackState() {
        guard wantsAnimation, window != nil, let decoder = animatedDecoder else {
            stopPlaybackAndReleaseLease()
            return
        }
        if !hasLease {
            hasLease = AnimatedImagePlaybackCoordinator.shared.acquire(id: leaseID) { [weak self] in
                guard let self else { return }
                self.hasLease = false
                self.activeAnimationTaskID = nil
                self.animationTask?.cancel()
                self.animationTask = nil
                if let decoder = self.animatedDecoder {
                    Task { await decoder.releaseSource() }
                }
            }
        }
        guard hasLease, animationTask == nil else { return }
        let taskID = UUID()
        activeAnimationTaskID = taskID
        animationTask = Task { [weak self] in
            defer {
                if let self, self.activeAnimationTaskID == taskID {
                    self.activeAnimationTaskID = nil
                    self.animationTask = nil
                    if self.hasLease {
                        AnimatedImagePlaybackCoordinator.shared.release(id: self.leaseID)
                        self.hasLease = false
                    }
                    if let decoder = self.animatedDecoder {
                        Task { await decoder.releaseSource() }
                    }
                }
            }
            let total = await decoder.frameCount()
            guard total > 1, !Task.isCancelled else { return }
            while !Task.isCancelled {
                guard let self, self.window != nil else { return }
                if RemoteImageLoadSuppressionGate.isFastScrollingNow {
                    do { try await Task.sleep(nanoseconds: 120_000_000) } catch { return }
                    continue
                }
                let delay = self.animationFrameDelay
                let deadline = ContinuousClock.now + .seconds(delay)
                let nextIndex = (self.animationFrameIndex + 1) % total
                guard let decoded = await decoder.decodeFrame(at: nextIndex), !Task.isCancelled else { return }
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                guard !Task.isCancelled, self.window != nil else { return }
                self.imageView.image = UIImage(cgImage: decoded.image, scale: 1, orientation: .up)
                self.animationFrameIndex = nextIndex
                self.animationFrameDelay = decoded.delay
            }
        }
    }

    private func stopPlaybackAndReleaseLease() {
        activeAnimationTaskID = nil
        animationTask?.cancel()
        animationTask = nil
        if hasLease {
            AnimatedImagePlaybackCoordinator.shared.release(id: leaseID)
            hasLease = false
        }
        if let decoder = animatedDecoder {
            Task { await decoder.releaseSource() }
        }
    }
}

struct StreamingAnimatedImageRepresentable: UIViewRepresentable {
    let fileURL: URL?
    let fallbackImage: UIImage?
    let maxPixelSize: Int
    let contentMode: UIView.ContentMode
    let isActive: Bool

    init(
        fileURL: URL?,
        fallbackImage: UIImage?,
        maxPixelSize: Int = AnimatedImageAutoplayPolicy.normalInlineMaxPixelSize,
        contentMode: UIView.ContentMode = .scaleAspectFit,
        isActive: Bool = true
    ) {
        self.fileURL = fileURL
        self.fallbackImage = fallbackImage
        self.maxPixelSize = maxPixelSize
        self.contentMode = contentMode
        self.isActive = isActive
    }

    func makeUIView(context _: Context) -> StreamingAnimatedUIImageView {
        let view = StreamingAnimatedUIImageView()
        view.displayContentMode = contentMode
        view.image = fallbackImage
        view.configureStreamingAnimation(
            fileURL: fileURL, fallbackImage: fallbackImage, maxPixelSize: maxPixelSize, isActive: isActive)
        return view
    }

    func updateUIView(_ view: StreamingAnimatedUIImageView, context _: Context) {
        view.displayContentMode = contentMode
        view.configureStreamingAnimation(
            fileURL: fileURL, fallbackImage: fallbackImage, maxPixelSize: maxPixelSize, isActive: isActive)
    }

    static func dismantleUIView(_ view: StreamingAnimatedUIImageView, coordinator _: ()) {
        view.stopStreamingAnimation()
    }
}
#endif
