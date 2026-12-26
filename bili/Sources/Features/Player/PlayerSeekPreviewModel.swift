import Combine
import Foundation
import QuartzCore
import SwiftUI
import UIKit

private enum PlayerRotationTransitionSnapshotTiming {
    static let releaseHoldDelayNanoseconds: UInt64 = 90_000_000
    static let stableSurfaceReleaseHoldDelayNanoseconds: UInt64 = 140_000_000
    static let seekReleaseHoldDelayNanoseconds: UInt64 = 60_000_000
    static let readinessPollDelayNanoseconds: UInt64 = 16_000_000
    static let maximumReadinessWaitNanoseconds: UInt64 = 720_000_000
    static let requiredStableReadySamples = 2
    static let requiredSeekReadySamples = 3
    static let fadeDuration: TimeInterval = 0.16
    static let stableSurfaceMaximumReadinessWaitNanoseconds: UInt64 = 1_200_000_000
    static let seekMaximumReadinessWaitNanoseconds: UInt64 = 1_500_000_000
    static let stableSurfaceFadeDuration: TimeInterval = 0.12
    static let seekFadeDuration: TimeInterval = 0
    static let removalDelayNanoseconds: UInt64 = 110_000_000
    static let stableSurfaceRemovalDelayNanoseconds: UInt64 = 180_000_000
    static let seekRemovalDelayNanoseconds: UInt64 = 90_000_000
}

@MainActor final class PlayerRotationTransitionSnapshotModel: ObservableObject {
    @Published var snapshot: PlaybackTransitionSnapshot?
    @Published var opacity = 0.0
    private var releaseTask: Task<Void, Never>?
    private var releaseGeneration = 0
    func hold(
        hasPresentedPlayback: Bool, surfaceLayoutGeneration _: Int, makeSnapshot: () -> PlaybackTransitionSnapshot?) {
        cancelReleaseTask()
        guard hasPresentedPlayback else {
            release(immediate: true)
            return }
        guard let nextSnapshot = makeSnapshot() else {
            if snapshot == nil { opacity = 0 }
            return }
        snapshot = nextSnapshot
        opacity = 1
    }
    func release(immediate: Bool, isReadyForReveal: @escaping @MainActor () -> Bool = { true },
        makeRevealSnapshot: (@MainActor () -> PlaybackTransitionSnapshot?)? = nil,
        onReleased: (@MainActor () -> Void)? = nil) {
        release(immediate: immediate,
            holdDelayNanoseconds: PlayerRotationTransitionSnapshotTiming.releaseHoldDelayNanoseconds,
            requiredStableReadySamples: PlayerRotationTransitionSnapshotTiming.requiredStableReadySamples,
            readinessPollDelayNanoseconds: PlayerRotationTransitionSnapshotTiming.readinessPollDelayNanoseconds,
            maximumReadinessWaitNanoseconds: PlayerRotationTransitionSnapshotTiming.maximumReadinessWaitNanoseconds,
            fadeDuration: PlayerRotationTransitionSnapshotTiming.fadeDuration,
            removalDelayNanoseconds: PlayerRotationTransitionSnapshotTiming.removalDelayNanoseconds,
            isReadyForReveal: isReadyForReveal, makeRevealSnapshot: makeRevealSnapshot, onReleased: onReleased)
    }
    private func release(immediate: Bool, holdDelayNanoseconds: UInt64, requiredStableReadySamples: Int,
        readinessPollDelayNanoseconds: UInt64, maximumReadinessWaitNanoseconds: UInt64, fadeDuration: TimeInterval,
        removalDelayNanoseconds: UInt64, requiresReadinessBeforeFade: Bool = false,
        isReadyForReveal: @escaping @MainActor () -> Bool,
        makeRevealSnapshot: (@MainActor () -> PlaybackTransitionSnapshot?)?, onReleased: (@MainActor () -> Void)? = nil
    ) {
        cancelReleaseTask()
        guard snapshot != nil || opacity > 0 else {
            onReleased?()
            return }
        PlayerMetricsLog.diagnostic(
            "rotationSnapshot release immediate=\(immediate) hasSnapshot=\(snapshot != nil) opacity=\(opacity)")
        if immediate {
            snapshot = nil
            opacity = 0
            onReleased?()
            return }
        let generation = advanceReleaseGeneration()
        releaseTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled, self.releaseGeneration == generation else { return }
            try? await Task.sleep(nanoseconds: holdDelayNanoseconds)
            guard !Task.isCancelled, self.releaseGeneration == generation else { return }
            let waitStartedAt = DispatchTime.now().uptimeNanoseconds
            var stableReadySamples = 0
            var didForceRevealAfterWait = false
            while stableReadySamples < requiredStableReadySamples {
                if DispatchTime.now().uptimeNanoseconds - waitStartedAt >= maximumReadinessWaitNanoseconds {
                    if requiresReadinessBeforeFade { didForceRevealAfterWait = true }
                    break
                }
                stableReadySamples = isReadyForReveal() ? stableReadySamples + 1 : 0
                guard stableReadySamples < requiredStableReadySamples else { break }
                try? await Task.sleep(nanoseconds: readinessPollDelayNanoseconds)
                guard !Task.isCancelled, self.releaseGeneration == generation else { return }
            }
            if didForceRevealAfterWait {
                PlayerMetricsLog.diagnostic("rotationSnapshot release forcedAfterReadinessTimeout")
            }
            if let revealSnapshot = makeRevealSnapshot?() {
                self.snapshot = revealSnapshot
                self.opacity = 1
                PlayerMetricsLog.diagnostic(
                    "rotationSnapshot releaseReveal hasSnapshot=true snapshotVideo=\(revealSnapshot.isVideoFrame)")
            } else { PlayerMetricsLog.diagnostic("rotationSnapshot releaseReveal hasSnapshot=false") }
            setOpacityToZero(duration: fadeDuration)
            try? await Task.sleep(nanoseconds: removalDelayNanoseconds)
            guard !Task.isCancelled, self.releaseGeneration == generation else { return }
            self.snapshot = nil
            self.clearReleaseTaskIfCurrent(generation: generation)
            onReleased?()
        }
    }
    func releaseForStableSurfaceTransition(isReadyForReveal: @escaping @MainActor () -> Bool = { true },
        makeRevealSnapshot: (@MainActor () -> PlaybackTransitionSnapshot?)? = nil) {
        release(immediate: false,
            holdDelayNanoseconds: PlayerRotationTransitionSnapshotTiming.stableSurfaceReleaseHoldDelayNanoseconds,
            requiredStableReadySamples: PlayerRotationTransitionSnapshotTiming.requiredStableReadySamples,
            readinessPollDelayNanoseconds: PlayerRotationTransitionSnapshotTiming.readinessPollDelayNanoseconds,
            maximumReadinessWaitNanoseconds: PlayerRotationTransitionSnapshotTiming
                .stableSurfaceMaximumReadinessWaitNanoseconds,
            fadeDuration: PlayerRotationTransitionSnapshotTiming.stableSurfaceFadeDuration,
            removalDelayNanoseconds: PlayerRotationTransitionSnapshotTiming.stableSurfaceRemovalDelayNanoseconds,
            isReadyForReveal: isReadyForReveal, makeRevealSnapshot: makeRevealSnapshot)
    }
    func releaseForSeekTransition(isReadyForReveal: @escaping @MainActor () -> Bool,
        makeRevealSnapshot: (@MainActor () -> PlaybackTransitionSnapshot?)? = nil,
        onReleased: (@MainActor () -> Void)? = nil) {
        release(immediate: false,
            holdDelayNanoseconds: PlayerRotationTransitionSnapshotTiming.seekReleaseHoldDelayNanoseconds,
            requiredStableReadySamples: PlayerRotationTransitionSnapshotTiming.requiredSeekReadySamples,
            readinessPollDelayNanoseconds: PlayerRotationTransitionSnapshotTiming.readinessPollDelayNanoseconds,
            maximumReadinessWaitNanoseconds: PlayerRotationTransitionSnapshotTiming.seekMaximumReadinessWaitNanoseconds,
            fadeDuration: PlayerRotationTransitionSnapshotTiming.seekFadeDuration,
            removalDelayNanoseconds: PlayerRotationTransitionSnapshotTiming.seekRemovalDelayNanoseconds,
            requiresReadinessBeforeFade: true, isReadyForReveal: isReadyForReveal,
            makeRevealSnapshot: makeRevealSnapshot, onReleased: onReleased)
    }
    func releaseForAppBackgroundPlaybackRecovery(
        isReadyForReveal: @escaping @MainActor () -> Bool, shouldKeepWaiting: @escaping @MainActor () -> Bool,
        onReleased: (@MainActor () -> Void)? = nil) {
        cancelReleaseTask()
        let generation = advanceReleaseGeneration()
        releaseTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await Task.yield()
            while shouldKeepWaiting(), !isReadyForReveal() {
                try? await Task.sleep(nanoseconds: PlayerRotationTransitionSnapshotTiming.readinessPollDelayNanoseconds)
                guard !Task.isCancelled, self.releaseGeneration == generation else { return }
            }
            guard shouldKeepWaiting(), isReadyForReveal(), !Task.isCancelled, self.releaseGeneration == generation
            else {
                self.snapshot = nil
                self.opacity = 0
                self.clearReleaseTaskIfCurrent(generation: generation)
                return }
            setOpacityToZero(duration: PlayerRotationTransitionSnapshotTiming.stableSurfaceFadeDuration)
            try? await Task.sleep(
                nanoseconds: PlayerRotationTransitionSnapshotTiming.stableSurfaceRemovalDelayNanoseconds)
            guard !Task.isCancelled, self.releaseGeneration == generation else { return }
            self.snapshot = nil
            self.clearReleaseTaskIfCurrent(generation: generation)
            onReleased?()
        }
    }
    @discardableResult private func advanceReleaseGeneration() -> Int {
        releaseGeneration += 1
        return releaseGeneration
    }
    private func cancelReleaseTask() {
        releaseTask?.cancel()
        releaseTask = nil
        advanceReleaseGeneration()
    }
    private func clearReleaseTaskIfCurrent(generation: Int) {
        if releaseGeneration == generation { releaseTask = nil }
    }
    private func setOpacityToZero(duration: TimeInterval) {
        if UIAccessibility.isReduceMotionEnabled {
            opacity = 0
        } else {
            withAnimation(.linear(duration: duration)) { opacity = 0 }
        }
    }
    deinit { releaseTask?.cancel() }
}

struct PlayerRotationTransitionSnapshotView: View {
    let snapshot: PlaybackTransitionSnapshot?
    let constrainsToVideoAspect: Bool
    var body: some View {
        GeometryReader { proxy in
            let stageSize = snapshotStageSize(in: proxy.size)
            ZStack { snapshotContent.frame(width: stageSize.width, height: stageSize.height).clipped() }
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .center)
        }.frame(maxWidth: .infinity, maxHeight: .infinity).clipped().accessibilityHidden(true)
    }
    @ViewBuilder private var snapshotContent: some View {
        if let image = snapshot?.image { Image(uiImage: image).resizable().scaledToFit() } else { Color.clear }
    }
    private func snapshotStageSize(in containerSize: CGSize) -> CGSize {
        guard constrainsToVideoAspect, containerSize.width > 1, containerSize.height > 1 else { return containerSize }
        let videoAspectRatio = CGFloat(16.0 / 9.0)
        if containerSize.width / containerSize.height > videoAspectRatio {
            return CGSize(width: containerSize.height * videoAspectRatio, height: containerSize.height)
        }
        return CGSize(width: containerSize.width, height: containerSize.width / videoAspectRatio)
    }
}

nonisolated struct PlayerSeekPreviewContext: Hashable, Sendable {
    let bvid: String
    let cid: Int
    init?(bvid: String, cid: Int?) {
        let normalizedBVID = bvid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedBVID.isEmpty, let cid, cid > 0 else { return nil }
        self.bvid = normalizedBVID
        self.cid = cid
    }
}

nonisolated struct VideoShotTile: Hashable, Sendable {
    let sourceURL: URL
    let frameIndex, column, row, columnCount, rowCount: Int
}

nonisolated struct VideoShotMetadata: Decodable, Equatable, Sendable {
    let imageColumnCount, imageRowCount: Int
    let imageColumnSize, imageRowSize: Double
    let imageURLs: [String]
    let index: [Int]
    private let isIndexSortedAscending: Bool
    init(imageColumnCount: Int, imageRowCount: Int, imageColumnSize: Double, imageRowSize: Double, imageURLs: [String],
        index: [Int]) {
        self.imageColumnCount = imageColumnCount
        self.imageRowCount = imageRowCount
        self.imageColumnSize = imageColumnSize
        self.imageRowSize = imageRowSize
        self.imageURLs = imageURLs
        self.index = index
        self.isIndexSortedAscending = Self.isSortedAscending(index)
    }
    enum CodingKeys: String, CodingKey {
        case imageColumnCount = "img_x_len"
        case imageRowCount = "img_y_len"
        case imageColumnSize = "img_x_size"
        case imageRowSize = "img_y_size"
        case imageURLs = "image"
        case index
    }
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        imageColumnCount = try container.decodeIfPresent(Int.self, forKey: .imageColumnCount) ?? 0
        imageRowCount = try container.decodeIfPresent(Int.self, forKey: .imageRowCount) ?? 0
        imageColumnSize = try container.decodeIfPresent(Double.self, forKey: .imageColumnSize) ?? 0
        imageRowSize = try container.decodeIfPresent(Double.self, forKey: .imageRowSize) ?? 0
        imageURLs = try container.decodeIfPresent([String].self, forKey: .imageURLs) ?? []
        let decodedIndex = try container.decodeIfPresent([Int].self, forKey: .index) ?? []
        index = decodedIndex
        isIndexSortedAscending = Self.isSortedAscending(decodedIndex)
    }
    private static func isSortedAscending(_ values: [Int]) -> Bool {
        guard values.count > 1 else { return true }
        for i in 1..<values.count where values[i] < values[i - 1] { return false }
        return true
    }
    private static func upperBoundCount(in values: [Int], seconds: TimeInterval) -> Int {
        var low = 0
        var high = values.count
        while low < high {
            let mid = (low + high) / 2
            if TimeInterval(values[mid]) <= seconds { low = mid + 1 } else { high = mid }
        }
        return low
    }
    var isUsable: Bool { imageColumnCount > 0 && imageRowCount > 0 && !imageURLs.isEmpty && !index.isEmpty }
    var previewAspectRatio: CGFloat? {
        imageColumnSize > 0 && imageRowSize > 0 ? CGFloat(imageColumnSize / imageRowSize) : nil
    }
    func tile(for seconds: TimeInterval) -> VideoShotTile? {
        guard isUsable else { return nil }
        let matchedIndexCount = isIndexSortedAscending ? Self.upperBoundCount(in: index, seconds: seconds)
            : index.lazy.filter { TimeInterval($0) <= seconds }.count
        let framesPerImage = imageColumnCount * imageRowCount
        guard framesPerImage > 0 else { return nil }
        let frameIndex = min(max(matchedIndexCount - 2, 0), imageURLs.count * framesPerImage - 1)
        let imageIndex = frameIndex / framesPerImage
        guard imageURLs.indices.contains(imageIndex), let sourceURL = URL(
                string: imageURLs[imageIndex].trimmingCharacters(in: .whitespacesAndNewlines).normalizedBiliURL())
        else { return nil }
        let frameInImage = frameIndex % framesPerImage
        return VideoShotTile(sourceURL: sourceURL, frameIndex: frameIndex, column: frameInImage % imageColumnCount,
            row: frameInImage / imageColumnCount, columnCount: imageColumnCount, rowCount: imageRowCount)
    }
}

nonisolated enum PlayerSeekPreviewFormatter {
    static func formattedDuration(_ value: TimeInterval) -> String {
        let seconds = max(Int(value.rounded()), 0)
        let hours = seconds / 3600
        let minutes = (seconds % 3600) / 60
        let remainingSeconds = seconds % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, remainingSeconds)
            : String(format: "%02d:%02d", minutes, remainingSeconds)
    }
    static func formattedDelta(currentTime: TimeInterval, anchorTime: TimeInterval) -> String? {
        let deltaSeconds = Int(currentTime.rounded()) - Int(anchorTime.rounded())
        guard deltaSeconds != 0 else { return nil }
        let sign = deltaSeconds > 0 ? "+" : "-"
        return "\(sign)\(formattedDuration(TimeInterval(abs(deltaSeconds))))"
    }
    static func fineScrubHint(for scale: Double) -> String? {
        guard scale.isFinite, scale < 0.99 else { return nil }
        if scale <= 0.30 { return "逐帧微调 · 0.25× 精确定位" }
        return "精细拖动 · 0.5× 半速定位"
    }
}

struct PlayerSeekPreviewPresentation {
    let progress: Double
    let duration: TimeInterval
    let image: UIImage?
    let imageAspectRatio: CGFloat?
    let isLoading, isCancelPending: Bool
    var anchorProgress: Double = 0
    var fineScrubScale: Double = 1.0
    var currentTime: TimeInterval { min(max(progress, 0), 1) * duration }
    var anchorTime: TimeInterval { min(max(anchorProgress, 0), 1) * duration }
    var deltaText: String? { PlayerSeekPreviewFormatter.formattedDelta(currentTime: currentTime, anchorTime: anchorTime) }
    var fineScrubHintText: String? { PlayerSeekPreviewFormatter.fineScrubHint(for: fineScrubScale) }
}

@MainActor final class PlayerSeekPreviewModelBox: ObservableObject { let model = PlayerSeekPreviewModel() }

@MainActor final class PlayerScrubChromeState: ObservableObject {
    @Published private(set) var activeSource: PlayerScrubInteractionSource?
    var isScrubbing: Bool { activeSource != nil }
    func update(source: PlayerScrubInteractionSource?) {
        if activeSource != source { activeSource = source }
    }
}

nonisolated enum PlayerSeekPreviewWarmupPolicy {
    static func hasSafeBuffer(time: TimeInterval, ranges: [PlayerBufferedRange]) -> Bool {
        guard time.isFinite, time >= 0 else { return false }
        // Contiguous real media already buffered; never sum across holes.
        return ranges.contains { $0.start <= time && $0.end - time >= 2.5 }
    }
}

@MainActor final class PlayerSeekPreviewModel: ObservableObject {
    @Published private(set) var presentation: PlayerSeekPreviewPresentation?
    let scrubState = PlayerScrubChromeState()
    private enum MetadataState {
        case idle, waiting, loading, unavailable
        case ready(VideoShotMetadata)
    }
    // A full-surface pan is already confirmed by the axis-lock threshold.
    // Progress controls begin at touch-down; keep a short tap guard there.
    nonisolated static func metadataDelayNanoseconds(for source: PlayerScrubInteractionSource?) -> UInt64 {
        source == .surfaceGesture ? 0 : 60_000_000
    }
    private let maximumCachedFrames = 16
    private var metadataState: MetadataState = .idle
    private var metadataContext, activeContext: PlayerSeekPreviewContext?
    private var activeSource: PlayerScrubInteractionSource?
    private var firstFrameStartedAt: CFTimeInterval?
    private var metadataWasReadyAtBegin = false
    private var activeTile: VideoShotTile?
    private var activeImage: UIImage?
    private var anchorProgress: Double = 0
    private var fineScrubScale: Double = 1.0
    private var frameCache = [VideoShotTile: UIImage]()
    private var frameCacheOrder = [VideoShotTile]()
    private var metadataLoadTask, imageLoadTask: Task<Void, Never>?
    private var metadataLoadGeneration = 0
    private var loadingSpriteURL: URL?
    private var imageLoadGeneration = 0
    private var warmSession: ObjectIdentifier?
    private var warmContext: PlayerSeekPreviewContext?
    private var warmMetadata = false
    private var warmSpriteURL: URL?
    private var warmSpriteTask, warmGuardTask: Task<Void, Never>?
    private var warmGeneration: UInt64 = 0
    deinit {
        metadataLoadTask?.cancel()
        imageLoadTask?.cancel()
        warmSpriteTask?.cancel()
        warmGuardTask?.cancel()
    }
    func beginScrub(
        api: BiliAPIClient?, context: PlayerSeekPreviewContext?, source: PlayerScrubInteractionSource, progress: Double,
        duration: TimeInterval) {
        guard duration > 0 else {
            endScrub()
            return }
        if warmContext == context {
            // Promote matching speculative metadata; the foreground drag owns it now.
            warmMetadata = false
        } else {
            cancelWarmup()
        }
        activeContext = context
        activeSource = source
        firstFrameStartedAt = CACurrentMediaTime()
        metadataWasReadyAtBegin = false
        if metadataContext == context, case .ready = metadataState { metadataWasReadyAtBegin = true }
        scrubState.update(source: source)
        activeTile = nil
        activeImage = nil
        anchorProgress = min(max(progress, 0), 1)
        fineScrubScale = 1.0
        publish(progress: progress, duration: duration, isCancelPending: false)
        guard let context, let api else { return }
        prepareMetadataIfNeeded(api: api, context: context)
    }
    func updateScrub(progress: Double, duration: TimeInterval) {
        guard duration > 0, let presentation else { return }
        let clampedProgress = min(max(progress, 0), 1)
        let nextRoundedSecond = Int((clampedProgress * duration).rounded())
        let currentRoundedSecond = Int(presentation.currentTime.rounded())
        let nextTile: VideoShotTile? = if case .ready(let metadata) = metadataState {
                metadata.tile(for: clampedProgress * duration)
            } else { nil }
        guard nextRoundedSecond != currentRoundedSecond || nextTile != activeTile else { return }
        // Time updates immediately, but an old tile must never represent the new target.
        if nextTile != activeTile { activeImage = nextTile.flatMap { frameCache[$0] } }
        publish(progress: clampedProgress, duration: duration, isCancelPending: presentation.isCancelPending)
        updateFrameIfPossible()
    }
    func setCancellationPending(_ isPending: Bool) {
        guard let presentation else { return }
        publish(progress: presentation.progress, duration: presentation.duration, isCancelPending: isPending)
    }
    func updateFineScrubScale(_ scale: Double) {
        let resolvedScale = scale.isFinite && scale > 0 ? scale : 1.0
        guard abs(resolvedScale - fineScrubScale) > 0.001 else { return }
        fineScrubScale = resolvedScale
        refreshPresentation()
    }
    func endScrub() {
        cancelWarmup()
        if case .waiting = metadataState {
            metadataLoadGeneration &+= 1
            metadataLoadTask?.cancel()
            metadataLoadTask = nil
            metadataState = .idle
        }
        presentation = nil
        activeContext = nil
        activeSource = nil
        firstFrameStartedAt = nil
        scrubState.update(source: nil)
        activeTile = nil
        activeImage = nil
        anchorProgress = 0
        fineScrubScale = 1.0
        imageLoadGeneration &+= 1
        imageLoadTask?.cancel()
        imageLoadTask = nil
    }
    /// One optional metadata request and one sprite page per visible playback session.
    func warmIfEligible(api: BiliAPIClient, context: PlayerSeekPreviewContext, player: PlayerStateViewModel) {
        let session = ObjectIdentifier(player)
        guard presentation == nil, warmSession != session || warmContext != context,
            player.canWarmSeekPreview else { return }
        cancelWarmup()
        warmSession = session
        warmContext = context
        resetMetadataContextIfNeeded(context)
        guard case .idle = metadataState else {
            // Interactive loading or a cached result already did the important work.
            return
        }
        warmMetadata = true
        warmGeneration &+= 1
        let generation = warmGeneration
        let network = NetworkPathSnapshot.shared.networkGeneration
        let binding = player.engineBindingRevision
        warmGuardTask = Task { @MainActor [weak self, weak player] in
            let deadline = CACurrentMediaTime() + 4
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard let self, !Task.isCancelled, self.warmGeneration == generation else { return }
                guard CACurrentMediaTime() < deadline, let player, player.engineBindingRevision == binding,
                    NetworkPathSnapshot.shared.networkGeneration == network,
                    player.canWarmSeekPreview else {
                    self.cancelWarmup()
                    return
                }
                if !self.warmMetadata, self.warmSpriteTask == nil {
                    self.warmGuardTask = nil
                    return
                }
            }
        }
        scheduleMetadataLoad(api: api, context: context, warming: true) { [weak player] in
            guard let player, player.engineBindingRevision == binding, player.canWarmSeekPreview,
                NetworkPathSnapshot.shared.networkGeneration == network else { return nil }
            return player.playbackClock.currentTime
        }
    }
    func cancelWarmup() {
        warmGeneration &+= 1
        warmGuardTask?.cancel()
        warmGuardTask = nil
        warmSpriteTask?.cancel()
        warmSpriteTask = nil
        warmSpriteURL = nil
        if warmMetadata {
            warmMetadata = false
            metadataLoadGeneration &+= 1
            metadataLoadTask?.cancel()
            metadataLoadTask = nil
            metadataState = .idle
        }
    }
    /// Visible chapter cards consume the same metadata, decoded sprite keys
    /// and bounded cropped-frame cache as the scrubber. Never create a scrub
    /// session or an independent metadata request just to render a shelf.
    func chapterFrame(
        api: BiliAPIClient?, context: PlayerSeekPreviewContext, time: TimeInterval, player: PlayerStateViewModel,
        isDemandCurrent: @MainActor () -> Bool
    ) async -> UIImage? {
        guard !Task.isCancelled, presentation == nil, !player.isTerminated,
            player.hasPresentedPlayback, time.isFinite, time >= 0, isDemandCurrent() else { return nil }
        let network = NetworkPathSnapshot.shared.networkGeneration
        let binding = player.engineBindingRevision
        if let api {
            if metadataContext != context {
                warmIfEligible(api: api, context: context, player: player)
            } else if case .idle = metadataState {
                warmIfEligible(api: api, context: context, player: player)
            }
        }
        if metadataContext == context, let pending = metadataLoadTask { await pending.value }
        func isCurrent() -> Bool {
            !Task.isCancelled && isDemandCurrent() && self.presentation == nil && self.metadataContext == context
                && !player.isTerminated && player.engineBindingRevision == binding
                && NetworkPathSnapshot.shared.networkGeneration == network
        }
        guard isCurrent(), case .ready(let metadata) = metadataState,
            let tile = metadata.tile(for: time) else { return nil }
        if let cached = frameCache[tile] { return cached }
        var sprite = await RemoteImageCache.shared.image(for: tile.sourceURL, scale: 1, targetPixelSize: nil)
        guard isCurrent() else { return nil }
        if sprite == nil {
            // Only visible card demand may use the shared cache loader, and
            // only while the same readiness/buffer gate permits extra traffic.
            guard player.canWarmSeekPreview else { return nil }
            sprite = await RemoteImageCache.shared.load(
                url: tile.sourceURL, scale: 1, targetPixelSize: nil, priority: .prefetch)
        }
        guard isCurrent(), let sprite else { return nil }
        if let cached = frameCache[tile] { return cached }
        let cropped = await Task.detached(priority: .utility) {
            PlayerSeekPreviewImageCropper.crop(sprite: sprite, tile: tile)
        }.value
        guard isCurrent(), let cropped else { return nil }
        cache(cropped, for: tile)
        return cropped
    }

    private func warmSprite(metadata: VideoShotMetadata, time: TimeInterval) {
        guard presentation == nil, let tile = metadata.tile(for: time) else { return }
        let generation = warmGeneration
        warmSpriteURL = tile.sourceURL
        warmSpriteTask = Task(priority: .utility) { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            _ = await RemoteImageCache.shared.load(url: tile.sourceURL, scale: 1,
                targetPixelSize: nil, priority: .prefetch)
            guard let self, !Task.isCancelled, self.warmGeneration == generation else { return }
            self.warmSpriteTask = nil
            self.warmSpriteURL = nil
        }
    }
    private func resetMetadataContextIfNeeded(_ context: PlayerSeekPreviewContext) {
        if metadataContext != context {
            metadataLoadGeneration &+= 1
            metadataLoadTask?.cancel()
            imageLoadGeneration &+= 1
            imageLoadTask?.cancel()
            metadataLoadTask = nil
            imageLoadTask = nil
            metadataContext = context
            metadataState = .idle
            frameCache.removeAll()
            frameCacheOrder.removeAll()
        }
    }
    private func prepareMetadataIfNeeded(api: BiliAPIClient, context: PlayerSeekPreviewContext) {
        resetMetadataContextIfNeeded(context)
        switch metadataState {
        case .ready: updateFrameIfPossible()
        case .waiting, .loading, .unavailable: break
        case .idle: scheduleMetadataLoad(api: api, context: context)
        }
    }
    private func scheduleMetadataLoad(api: BiliAPIClient, context: PlayerSeekPreviewContext, warming: Bool = false,
        warmTimeIfEligible: @escaping @MainActor () -> TimeInterval? = { nil }) {
        metadataLoadGeneration &+= 1
        let generation = metadataLoadGeneration
        metadataState = .waiting
        let delay = warming ? 0 : Self.metadataDelayNanoseconds(for: activeSource)
        record("preview source=\(activeSource?.rawValue ?? "-") state=waiting")
        metadataLoadTask = Task(priority: warming ? .utility : .userInitiated) { @MainActor [weak self, api, context] in
            do {
                if delay > 0 { try await Task.sleep(nanoseconds: delay) }
                guard let self, !Task.isCancelled, self.metadataLoadGeneration == generation,
                    self.metadataContext == context else { return }
                guard (self.activeContext == context && self.presentation != nil)
                    || (self.warmMetadata && warmTimeIfEligible() != nil) else {
                    if self.warmMetadata { self.cancelWarmup() }
                    return
                }
                self.metadataState = .loading
                self.refreshPresentation()
                self.record("preview state=metadataLoading")
                let requestStartedAt = CACurrentMediaTime()
                let metadata = try await api.fetchVideoShot(bvid: context.bvid, cid: context.cid)
                guard !Task.isCancelled, self.metadataLoadGeneration == generation, self.metadataContext == context
                else { return }
                self.metadataLoadTask = nil
                let wasWarm = self.warmMetadata
                let warmTime = wasWarm ? warmTimeIfEligible() : nil
                self.warmMetadata = false
                if wasWarm, warmTime == nil {
                    self.metadataState = .idle
                    self.cancelWarmup()
                    return
                }
                guard metadata.isUsable else {
                    self.metadataState = wasWarm ? .idle : .unavailable
                    self.refreshPresentation()
                    self.record("preview state=unavailable reason=emptyMetadata")
                    return }
                self.metadataState = .ready(metadata)
                self.refreshPresentation()
                self.record("preview state=metadataReady sprites=\(metadata.imageURLs.count) requestMs=\(String(format: "%.0f", (CACurrentMediaTime() - requestStartedAt) * 1_000))")
                if wasWarm, let time = warmTime {
                    self.warmSprite(metadata: metadata, time: time)
                }
                self.updateFrameIfPossible()
            } catch is CancellationError { return } catch {
                guard let self, self.metadataLoadGeneration == generation, self.metadataContext == context else {
                    return }
                self.metadataLoadTask = nil
                self.metadataState = self.warmMetadata ? .idle : .unavailable
                self.warmMetadata = false
                self.refreshPresentation()
                self.record("preview state=unavailable reason=metadataRequest")
            }
        }
    }
    private func updateFrameIfPossible() {
        guard let presentation, let activeContext, activeContext == metadataContext,
            case .ready(let metadata) = metadataState, let tile = metadata.tile(for: presentation.currentTime),
            activeTile != tile else { return }
        activeTile = tile
        if let warmSpriteURL, warmSpriteURL != tile.sourceURL { cancelWarmup() }
        if let cached = frameCache[tile] {
            activeImage = cached
            refreshPresentation()
            recordFirstFrame(path: "frameCache")
            return }
        activeImage = nil
        loadFrame(tile, metadata: metadata, context: activeContext)
        refreshPresentation()
    }
    private func loadFrame(_ tile: VideoShotTile, metadata: VideoShotMetadata, context: PlayerSeekPreviewContext) {
        // Neighboring tiles share one sprite. Let its request finish, then crop
        // whichever tile the finger is currently pointing at.
        if imageLoadTask != nil, loadingSpriteURL == tile.sourceURL { return }
        imageLoadGeneration &+= 1
        let generation = imageLoadGeneration
        imageLoadTask?.cancel()
        loadingSpriteURL = tile.sourceURL
        imageLoadTask = Task { @MainActor [weak self, tile, metadata, context] in
            let sprite = await RemoteImageCache.shared.load(
                url: tile.sourceURL, scale: 1, targetPixelSize: nil, priority: .visible)
            guard let self, !Task.isCancelled, self.imageLoadGeneration == generation,
                self.activeContext == context else { return }
            self.loadingSpriteURL = nil
            guard let currentTile = self.activeTile, currentTile.sourceURL == tile.sourceURL,
                self.activeImage == nil, let sprite else {
                self.imageLoadTask = nil
                self.refreshPresentation()
                return
            }
            let croppedFrame = await Task.detached(priority: .userInitiated) {
                PlayerSeekPreviewImageCropper.crop(sprite: sprite, tile: currentTile)
            }.value
            guard !Task.isCancelled, self.imageLoadGeneration == generation, self.activeContext == context else { return }
            self.imageLoadTask = nil
            guard self.activeTile == currentTile else { return }
            guard let frame = croppedFrame else {
                self.refreshPresentation()
                self.record("preview state=frameUnavailable")
                return }
            self.cache(frame, for: currentTile)
            self.activeImage = frame
            self.refreshPresentation()
            self.recordFirstFrame(path: "sprite")
            self.record(
                "preview state=frameReady frame=\(currentTile.frameIndex) grid=\(metadata.imageColumnCount)x\(metadata.imageRowCount)"
            )
        }
    }
    private func cache(_ image: UIImage, for tile: VideoShotTile) {
        frameCache[tile] = image
        frameCacheOrder.removeAll { $0 == tile }
        frameCacheOrder.append(tile)
        while frameCacheOrder.count > maximumCachedFrames { frameCache[frameCacheOrder.removeFirst()] = nil }
    }
    private func refreshPresentation() {
        guard let presentation else { return }
        publish(progress: presentation.progress, duration: presentation.duration,
            isCancelPending: presentation.isCancelPending)
    }
    private func publish(progress: Double, duration: TimeInterval, isCancelPending: Bool) {
        let metadata: VideoShotMetadata? = if case .ready(let value) = metadataState { value } else { nil }
        let isLoading: Bool = switch metadataState {
            case .loading: true
            case .ready: activeTile != nil && activeImage == nil && imageLoadTask != nil
            case .idle, .waiting, .unavailable: false
            }
        presentation = PlayerSeekPreviewPresentation(
            progress: min(max(progress, 0), 1), duration: duration, image: activeImage,
            imageAspectRatio: metadata?.previewAspectRatio, isLoading: isLoading, isCancelPending: isCancelPending,
            anchorProgress: anchorProgress, fineScrubScale: fineScrubScale)
    }
    private func recordFirstFrame(path: String) {
        guard let startedAt = firstFrameStartedAt else { return }
        firstFrameStartedAt = nil
        let elapsed = String(format: "%.0f", (CACurrentMediaTime() - startedAt) * 1_000)
        record("preview state=firstFrame source=\(activeSource?.rawValue ?? "-") elapsedMs=\(elapsed) metadataWarm=\(metadataWasReadyAtBegin) path=\(path)")
    }
    private func record(_ message: String) {
        guard let metricsID = activeContext?.bvid ?? metadataContext?.bvid, !metricsID.isEmpty else { return }
        PlayerMetricsLog.record(.seek, metricsID: metricsID, title: nil, message: message)
    }
}

nonisolated private enum PlayerSeekPreviewImageCropper {
    static func crop(sprite: UIImage, tile: VideoShotTile) -> UIImage? {
        guard let source = sprite.cgImage, tile.columnCount > 0, tile.rowCount > 0 else { return nil }
        let cellWidth = CGFloat(source.width) / CGFloat(tile.columnCount)
        let cellHeight = CGFloat(source.height) / CGFloat(tile.rowCount)
        guard cellWidth >= 1, cellHeight >= 1 else { return nil }
        let cropRect = CGRect(
            x: CGFloat(tile.column) * cellWidth, y: CGFloat(tile.row) * cellHeight, width: cellWidth, height: cellHeight
        ).integral
        guard let cropped = source.cropping(to: cropRect) else { return nil }
        let image = UIImage(cgImage: cropped, scale: sprite.scale, orientation: .up)
        return image.preparingForDisplay() ?? image
    }
}

struct PlayerSeekPreviewOverlay: View {
    let presentation: PlayerSeekPreviewPresentation
    var body: some View {
        VStack(spacing: 6) {
            if presentation.isCancelPending {
                Label("松开手指，取消进退", systemImage: "arrow.uturn.backward")
                    .font(.footnote.weight(.semibold))
                    .lineLimit(1)
            } else {
                previewImage
                HStack(spacing: 6) {
                    Text(timeText)
                        .font(.footnote.weight(.semibold))
                        .lineLimit(1)
                        .monospacedDigit()
                    if let deltaText = presentation.deltaText {
                        Text(deltaText)
                            .font(.caption2.weight(.bold))
                            .monospacedDigit()
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.white.opacity(0.20), in: Capsule())
                    }
                }
                if let fineHint = presentation.fineScrubHintText {
                    Label(fineHint, systemImage: "arrow.up.and.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(1)
                }
            }
        }.biliLiquidGlassForeground(shadowOpacity: 0.24).padding(.horizontal, 12).padding(.vertical, 9)
            .biliPlayerLegibleClearGlass(interactive: false, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .accessibilityElement(children: .combine)
            .accessibilityLabel(accessibilityDescription)
    }
    @ViewBuilder private var previewImage: some View {
        if let image = presentation.image {
            Image(uiImage: image).resizable().scaledToFit().frame(width: previewWidth, height: previewHeight)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        } else if presentation.isLoading {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous).fill(.black.opacity(0.24))
                ProgressView().controlSize(.small).tint(.white).accessibilityHidden(true)
            }.frame(width: previewWidth, height: previewHeight)
        }
    }
    private var previewWidth: CGFloat { 160 }
    private var previewHeight: CGFloat {
        let aspectRatio = presentation.imageAspectRatio ?? (16.0 / 9.0)
        return aspectRatio > 0 ? min(max(previewWidth / aspectRatio, 64), 112) : 90
    }
    private var timeText: String {
        "\(PlayerSeekPreviewFormatter.formattedDuration(presentation.currentTime)) / \(PlayerSeekPreviewFormatter.formattedDuration(presentation.duration))"
    }
    private var accessibilityDescription: String {
        if presentation.isCancelPending { return "松开手指，取消进退" }
        var parts = [timeText]
        if let delta = presentation.deltaText { parts.append(delta) }
        if let fineHint = presentation.fineScrubHintText { parts.append(fineHint) }
        return parts.joined(separator: "，")
    }
}

enum PlayerSpeedBoostPhase: Equatable { case idle, boosting, locked, restoring }

enum PlayerSpeedBoostEndReason: String {
    case gestureEnded, lockTapped, supersededBySeek, systemInterrupted
    case background, disappear, playerChanged, terminated
    var isInterruption: Bool { self != .gestureEnded && self != .lockTapped }
    var endsLockedBoost: Bool {
        switch self {
        case .lockTapped, .playerChanged, .terminated: true
        case .gestureEnded, .supersededBySeek, .systemInterrupted, .background, .disappear: false
        }
    }
    var shouldShowPlaybackControls: Bool { false }
}

nonisolated enum PlayerSpeedBoostPolicy {
    enum RejectionReason: String, Equatable { case terminated, live, paused, alreadyAtMaximumRate }
    static let defaultBoostRate: Double = 2.0
    static let minimumPressDuration: TimeInterval = 0.20
    static let allowableMovement: CGFloat = 32
    static let stepHorizontalDistance: CGFloat = 36
    static let hysteresisMargin: CGFloat = 6
    static let lockTriggerVerticalOffset: CGFloat = -40
    static let lockReleaseVerticalOffset: CGFloat = -28
    static let phaseAnimationDuration: TimeInterval = 0.09
    static func defaultBoostRate(for baselineRate: BiliPlaybackRate) -> Double {
        switch baselineRate {
        case .x20, .x30: 3.0
        case .x075, .x10, .x125, .x15: 2.0
        }
    }
    static func releaseDecelerationSteps(from _: Double, to targetRate: Double) -> [Double] { [targetRate] }
    static func rejectionReason(isTerminated: Bool, isLiveStream: Bool, isPlaying: Bool, currentRate: BiliPlaybackRate
    ) -> RejectionReason? {
        if isTerminated { return .terminated }
        if isLiveStream { return .live }
        if !isPlaying { return .paused }
        return currentRate == .x30 ? .alreadyAtMaximumRate : nil
    }
    static func allowsGestureStart(at locationX: CGFloat, containerWidth: CGFloat) -> Bool {
        guard containerWidth > 0 else { return true }
        let edgeGuard = min(max(containerWidth * 0.05, 14), 24)
        return locationX >= edgeGuard && locationX <= containerWidth - edgeGuard
    }
    static func availableBoostRates(for baselineRate: BiliPlaybackRate) -> [Double] {
        switch baselineRate {
        case .x075, .x10, .x125: [1.5, 2.0, 3.0]
        case .x15: [2.0, 3.0]
        case .x20, .x30: [3.0]
        }
    }
    static func resolvedBoostRate(
        forHorizontalOffset deltaX: CGFloat, baselineRate: BiliPlaybackRate, currentRate: Double) -> Double {
        let tiers = availableBoostRates(for: baselineRate)
        let startRate = defaultBoostRate(for: baselineRate)
        guard let defaultIndex = tiers.firstIndex(of: startRate) else { return startRate }
        let currentIndex = tiers.firstIndex(of: currentRate) ?? defaultIndex
        let rawStep = Int((deltaX / stepHorizontalDistance).rounded(.towardZero))
        let targetIndex = min(max(defaultIndex + rawStep, 0), tiers.count - 1)
        if targetIndex == currentIndex { return currentRate }
        if targetIndex > currentIndex {
            let threshold: CGFloat = currentIndex < defaultIndex
                ? CGFloat(currentIndex - defaultIndex) * stepHorizontalDistance + hysteresisMargin
                : CGFloat(currentIndex + 1 - defaultIndex) * stepHorizontalDistance
            if deltaX < threshold { return currentRate }
        } else {
            let threshold: CGFloat = currentIndex > defaultIndex
                ? CGFloat(currentIndex - defaultIndex) * stepHorizontalDistance - hysteresisMargin
                : CGFloat(currentIndex - 1 - defaultIndex) * stepHorizontalDistance
            if deltaX > threshold { return currentRate }
        }
        return tiers[targetIndex]
    }
    static func isLockTargetHighlighted(forVerticalOffset deltaY: CGFloat, currentlyHighlighted: Bool) -> Bool {
        abs(deltaY) >= abs(currentlyHighlighted ? lockReleaseVerticalOffset : lockTriggerVerticalOffset)
    }
    static func formattedRateTitle(_ rate: Double) -> String {
        "\(rate.formatted(.number.precision(.fractionLength(0...2))))x"
    }
}

@MainActor final class PlayerSpeedBoostModel: ObservableObject {
    @Published private(set) var phase: PlayerSpeedBoostPhase = .idle
    @Published private(set) var displayedRate: BiliPlaybackRate =
        BiliPlaybackRate(rawValue: PlayerSpeedBoostPolicy.defaultBoostRate) ?? .x20
    @Published private(set) var displayedRateValue: Double = PlayerSpeedBoostPolicy.defaultBoostRate
    @Published private(set) var isLockTargetHighlighted = false
    var displayedRateTitle: String { PlayerSpeedBoostPolicy.formattedRateTitle(displayedRateValue) }
    private var state: PlayerSpeedBoostState?
    private weak var boostedPlayerViewModel: PlayerStateViewModel?
    private var restoreTransitionTask: Task<Void, Never>?
    private var restoreTransitionGeneration = 0
    private let transitionDurationNanoseconds: UInt64 = 100_000_000
    var isIndicatorVisible: Bool { phase != .idle }
    var lockedStateSnapshot: (restoredRate: BiliPlaybackRate, activeBoostRate: Double)? {
        guard phase == .locked, let state else { return nil }
        return (state.restoredRate, state.activeBoostRate)
    }
    func restoreLockedState(
        restoredRate: BiliPlaybackRate, activeBoostRate: Double, playerViewModel: PlayerStateViewModel
    ) {
        cancelRestoreTransition()
        state = PlayerSpeedBoostState(
            restoredRate: restoredRate, beganAt: CACurrentMediaTime(), activeBoostRate: activeBoostRate,
            didCommitLockedMetadata: true)
        boostedPlayerViewModel = playerViewModel
        let matchedRate = BiliPlaybackRate(rawValue: activeBoostRate) ?? .x20
        if displayedRate != matchedRate { displayedRate = matchedRate }
        if displayedRateValue != activeBoostRate { displayedRateValue = activeBoostRate }
        if isLockTargetHighlighted { isLockTargetHighlighted = false }
        if phase != .locked { phase = .locked }
    }
    @discardableResult func beginIfNeeded(
        playerViewModel: PlayerStateViewModel, isSurfacePlaying: Bool, hidePlaybackControls: () -> Void) -> Bool {
        let baselineRate: BiliPlaybackRate
        let logsBeginEvent: Bool
        let didCommitLockedMetadata: Bool
        if let existingState = state {
            guard phase == .locked else { return phase == .boosting }
            cancelRestoreTransition()
            baselineRate = existingState.restoredRate
            logsBeginEvent = false
            didCommitLockedMetadata = existingState.didCommitLockedMetadata
        } else {
            baselineRate = playerViewModel.playbackRate
            logsBeginEvent = true
            didCommitLockedMetadata = false
        }
        let isPlaying = isSurfacePlaying || playerViewModel.isPlaying
        if let rejection = PlayerSpeedBoostPolicy.rejectionReason(
            isTerminated: playerViewModel.isTerminated, isLiveStream: playerViewModel.isLiveStream,
            isPlaying: isPlaying, currentRate: baselineRate) {
            playerViewModel.recordSpeedBoostMetric("event=ignored reason=\(rejection.rawValue)")
            return false
        }
        if logsBeginEvent { cancelRestoreTransition() }
        let beganAt = CACurrentMediaTime()
        let initialBoostRate = PlayerSpeedBoostPolicy.defaultBoostRate(for: baselineRate)
        state = PlayerSpeedBoostState(
            restoredRate: baselineRate, beganAt: beganAt, activeBoostRate: initialBoostRate,
            didCommitLockedMetadata: didCommitLockedMetadata)
        boostedPlayerViewModel = playerViewModel
        playerViewModel.setTemporaryPlaybackRate(initialBoostRate)
        let rateElapsed = PlayerMetricsLog.elapsedMilliseconds(since: beganAt)
        let matchedRate = BiliPlaybackRate(rawValue: initialBoostRate) ?? .x20
        if displayedRate != matchedRate { displayedRate = matchedRate }
        if displayedRateValue != initialBoostRate { displayedRateValue = initialBoostRate }
        if isLockTargetHighlighted { isLockTargetHighlighted = false }
        setPhase(.boosting)
        hidePlaybackControls()
        Haptics.medium()
        if logsBeginEvent {
            playerViewModel.recordSpeedBoostMetric(
                "event=begin phase=boosting restore=\(baselineRate.title) beginToRate=\(String(format: "%.0fms", rateElapsed))"
            )
        }
        return true
    }
    func updateGestureOffset(horizontalOffset: CGFloat, verticalOffset: CGFloat, playerViewModel: PlayerStateViewModel)
    {
        guard phase == .boosting, var currentState = state else { return }
        let targetPlayer = boostedPlayerViewModel ?? playerViewModel
        guard !targetPlayer.isTerminated else { return }
        let nextLockHighlighted = PlayerSpeedBoostPolicy.isLockTargetHighlighted(
            forVerticalOffset: verticalOffset, currentlyHighlighted: isLockTargetHighlighted)
        if nextLockHighlighted != isLockTargetHighlighted {
            isLockTargetHighlighted = nextLockHighlighted
            Haptics.light()
        }
        let nextRate = PlayerSpeedBoostPolicy.resolvedBoostRate(
            forHorizontalOffset: horizontalOffset, baselineRate: currentState.restoredRate,
            currentRate: currentState.activeBoostRate)
        if nextRate != currentState.activeBoostRate {
            currentState.activeBoostRate = nextRate
            state = currentState
            displayedRateValue = nextRate
            if let matched = BiliPlaybackRate(rawValue: nextRate) { displayedRate = matched }
            targetPlayer.setTemporaryPlaybackRate(nextRate)
            Haptics.light()
            targetPlayer.recordSpeedBoostMetric(
                "event=tierChange rate=\(PlayerSpeedBoostPolicy.formattedRateTitle(nextRate))")
        }
    }
    func unlock(playerViewModel: PlayerStateViewModel, showPlaybackControls: () -> Void) {
        guard phase == .locked else { return }
        end(reason: .lockTapped, playerViewModel: playerViewModel, showPlaybackControls: showPlaybackControls)
    }
    func clearForExplicitRateChange() {
        cancelRestoreTransition()
        state = nil
        boostedPlayerViewModel = nil
        if isLockTargetHighlighted { isLockTargetHighlighted = false }
        setPhase(.idle)
    }
    func end(reason: PlayerSpeedBoostEndReason, playerViewModel: PlayerStateViewModel, showPlaybackControls: () -> Void)
    {
        guard let state else { return }
        if phase == .boosting, reason == .gestureEnded, isLockTargetHighlighted {
            let targetPlayer = boostedPlayerViewModel ?? playerViewModel
            var lockedState = state
            lockedState.didCommitLockedMetadata = true
            self.state = lockedState
            isLockTargetHighlighted = false
            setPhase(.locked)
            targetPlayer.commitLockedPlaybackRate(lockedState.activeBoostRate)
            Haptics.success()
            targetPlayer.recordSpeedBoostMetric(
                "event=lock phase=locked rate=\(PlayerSpeedBoostPolicy.formattedRateTitle(lockedState.activeBoostRate))")
            return }
        if phase == .locked, !reason.endsLockedBoost { return }
        self.state = nil
        let targetPlayer = boostedPlayerViewModel ?? playerViewModel
        boostedPlayerViewModel = nil
        let releasedAt = CACurrentMediaTime()
        let holdElapsed = PlayerMetricsLog.elapsedMilliseconds(since: state.beganAt)
        guard !targetPlayer.isTerminated else {
            if isLockTargetHighlighted { isLockTargetHighlighted = false }
            if displayedRate != state.restoredRate { displayedRate = state.restoredRate }
            if displayedRateValue != state.restoredRate.rawValue { displayedRateValue = state.restoredRate.rawValue }
            setPhase(.restoring)
            targetPlayer.recordSpeedBoostMetric(
                "event=end phase=restoring reason=\(reason.rawValue) interrupted=true hold=\(String(format: "%.0fms", holdElapsed)) restoreSkipped=terminated"
            )
            scheduleIdleTransition()
            return }
        targetPlayer.setTemporaryPlaybackRate(state.restoredRate)
        if state.didCommitLockedMetadata {
            targetPlayer.syncRestoredPlaybackRateMetadata(state.restoredRate)
        }
        let restoreElapsed = PlayerMetricsLog.elapsedMilliseconds(since: releasedAt)
        if isLockTargetHighlighted { isLockTargetHighlighted = false }
        if displayedRate != state.restoredRate { displayedRate = state.restoredRate }
        if displayedRateValue != state.restoredRate.rawValue { displayedRateValue = state.restoredRate.rawValue }
        setPhase(.restoring)
        targetPlayer.recordSpeedBoostMetric(
            "event=end phase=restoring reason=\(reason.rawValue) interrupted=\(reason.isInterruption) hold=\(String(format: "%.0fms", holdElapsed)) releaseToRestore=\(String(format: "%.0fms", restoreElapsed)) restore=\(state.restoredRate.title)"
        )
        if reason.shouldShowPlaybackControls { showPlaybackControls() }
        scheduleIdleTransition()
    }
    private func cancelRestoreTransition() {
        restoreTransitionTask?.cancel()
        restoreTransitionTask = nil
        restoreTransitionGeneration &+= 1
    }
    private func scheduleIdleTransition() {
        restoreTransitionTask?.cancel()
        restoreTransitionGeneration &+= 1
        let generation = restoreTransitionGeneration
        restoreTransitionTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: self?.transitionDurationNanoseconds ?? 0)
            guard let self, !Task.isCancelled, self.restoreTransitionGeneration == generation, self.state == nil else {
                return }
            self.restoreTransitionTask = nil
            self.setPhase(.idle)
        }
    }
    private func setPhase(_ phase: PlayerSpeedBoostPhase) {
        guard self.phase != phase else { return }
        let update = { self.phase = phase }
        if UIAccessibility.isReduceMotionEnabled {
            update()
        } else {
            withAnimation(.easeOut(duration: PlayerSpeedBoostPolicy.phaseAnimationDuration), update)
        }
    }
}

private struct PlayerSpeedBoostState: Equatable {
    let restoredRate: BiliPlaybackRate
    let beganAt: CFTimeInterval
    var activeBoostRate: Double
    var didCommitLockedMetadata = false
}

struct PlayerSpeedBoostIndicator: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let phase: PlayerSpeedBoostPhase
    let displayedRate: BiliPlaybackRate
    var displayedRateTitle: String? = nil
    var isLockTargetHighlighted = false
    var onUnlock: (() -> Void)? = nil
    private var rateTitle: String { displayedRateTitle ?? displayedRate.title }
    var body: some View {
        let animation: Animation? = reduceMotion
            ? nil : .easeOut(duration: PlayerSpeedBoostPolicy.phaseAnimationDuration)
        Group {
            if phase == .locked, let onUnlock {
                Button(action: onUnlock) {
                    pillContent
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain)
            } else { pillContent }
        }.accessibilityElement(children: .combine).accessibilityLabel(accessibilityLabel)
            .accessibilityAddTraits(phase == .locked ? .isButton : .updatesFrequently)
            .accessibilityIdentifier("ui.player.speedBoostIndicator")
            .scaleEffect(reduceMotion || phase == .boosting || phase == .locked ? 1 : 0.96)
            .opacity(phase == .restoring ? 0.82 : 1)
            .animation(animation, value: phase).animation(animation, value: rateTitle)
            .animation(animation, value: isLockTargetHighlighted)
    }
    private var pillContent: some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage).font(.caption.weight(.bold))
            Text(primaryText).font(.caption.weight(.bold)).monospacedDigit()
                .contentTransition(reduceMotion ? .identity : .numericText())
        }.biliLiquidGlassForeground(shadowOpacity: 0.24).padding(.horizontal, 13).frame(height: 32)
            .biliPlayerLegibleClearGlass(interactive: phase == .locked && onUnlock != nil, in: Capsule()).overlay {
                if phase == .boosting && isLockTargetHighlighted {
                    Capsule().strokeBorder(Color.white.opacity(0.80), lineWidth: 1.2)
                }
            }
    }
    var primaryText: String { rateTitle }
    private var systemImage: String {
        switch phase {
        case .boosting: isLockTargetHighlighted ? "lock.fill" : "forward.fill"
        case .locked: "lock.fill"
        case .restoring, .idle: "arrow.uturn.backward"
        }
    }
    private var accessibilityLabel: String {
        switch phase {
        case .boosting: isLockTargetHighlighted ? "\(rateTitle) 播放中，松手锁定倍速" : "\(rateTitle) 加速播放中"
        case .locked: "\(rateTitle) 倍速已锁定，点击恢复原倍速"
        case .restoring, .idle: "已恢复 \(rateTitle) 播放"
        }
    }
}

nonisolated struct UserSeekRevealDeadline: Equatable, Sendable {
    let targetTime, readySince, settleDelay: Double
    let seekGeneration, surfaceGeneration: Int
    var deadline: Double { readySince + settleDelay }
    init?(targetTime: Double, readySince: Double, settleDelay: Double, seekGeneration: Int, surfaceGeneration: Int) {
        let deadline = readySince + settleDelay
        guard targetTime.isFinite, targetTime >= 0, readySince.isFinite, settleDelay.isFinite, settleDelay >= 0,
            deadline.isFinite else { return nil }
        self.targetTime = targetTime
        self.readySince = readySince
        self.settleDelay = settleDelay
        self.seekGeneration = seekGeneration
        self.surfaceGeneration = surfaceGeneration
    }
    func remainingDelay(at now: Double) -> Double? {
        guard now.isFinite, deadline > now else { return nil }
        let delay = deadline - now
        return delay.isFinite ? delay : nil
    }
    func matches(targetTime: Double?, readySince: Double?, seekGeneration: Int, surfaceGeneration: Int) -> Bool {
        targetTime == self.targetTime && readySince == self.readySince && seekGeneration == self.seekGeneration
            && surfaceGeneration == self.surfaceGeneration
    }
}

/// Scoped to one committed seek. An absent output sample does not invalidate
/// advancing target frames already verified during this settle window.
nonisolated struct UserSeekRevealSettling {
    private(set) var readySince: TimeInterval?
    private var hasVerifiedRenderedFrame = false
    private var firstRenderedVideoTime, firstRenderedAt, lastRenderedVideoTime: TimeInterval?
    private(set) var hasAdvancingRenderedFrames = false
    mutating func reset() {
        readySince = nil
        hasVerifiedRenderedFrame = false
        firstRenderedVideoTime = nil
        firstRenderedAt = nil
        lastRenderedVideoTime = nil
        hasAdvancingRenderedFrames = false
    }
    func canContinueAdvancingFrame(
        renderedVideoTime: TimeInterval?, currentTime: TimeInterval?, isPlaying: Bool, playbackRate: Double,
        at now: TimeInterval) -> Bool {
        guard readySince != nil, hasAdvancingRenderedFrames, isPlaying, playbackRate.isFinite, playbackRate > 0,
            now.isFinite, let firstRenderedAt, now >= firstRenderedAt, let firstRenderedVideoTime,
            let lastRenderedVideoTime, let frame = renderedVideoTime, frame.isFinite, frame >= 0,
            let playhead = currentTime, playhead.isFinite, playhead >= 0 else { return false }
        return frame >= lastRenderedVideoTime
            && frame <= firstRenderedVideoTime + (now - firstRenderedAt) * playbackRate + 0.5
            && abs(playhead - frame) <= 0.5
    }
    static func canContinueMissingSample(
        renderedVideoTime: TimeInterval?, requiresRenderedVideoTime: Bool, isPlaying: Bool, currentTime: TimeInterval?,
        playbackTimeNearTarget: Bool) -> Bool {
        renderedVideoTime == nil && requiresRenderedVideoTime && isPlaying
            && currentTime.map { $0.isFinite && $0 >= 0 } == true && playbackTimeNearTarget
    }
    mutating func observe(frameReady: Bool, renderedVideoTime: TimeInterval?, missingSampleCanContinue: Bool,
        requiresAdvancingVideo: Bool = false, at now: TimeInterval, settleDelay: TimeInterval) -> Bool {
        let preservingVerifiedFrame =
            !frameReady && renderedVideoTime == nil && missingSampleCanContinue && hasVerifiedRenderedFrame
        guard frameReady || preservingVerifiedFrame else {
            reset()
            return false
        }
        if frameReady, let time = renderedVideoTime, time.isFinite, time >= 0 {
            hasVerifiedRenderedFrame = true
            if let first = firstRenderedVideoTime {
                if let last = lastRenderedVideoTime, time < last - 0.001 {
                    readySince = nil
                    hasAdvancingRenderedFrames = false
                    firstRenderedVideoTime = time
                    firstRenderedAt = now
                } else if time > first + 0.001 { hasAdvancingRenderedFrames = true }
            } else {
                firstRenderedVideoTime = time
                firstRenderedAt = now
            }
            lastRenderedVideoTime = time
        }
        if requiresAdvancingVideo && !hasAdvancingRenderedFrames {
            readySince = nil
            return false
        }
        guard let readySince else {
            readySince = now
            return false
        }
        return now - readySince >= settleDelay
    }
}
