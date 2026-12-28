import AVFoundation
@preconcurrency import AVKit
import CoreMedia
import CoreVideo
import Foundation
import QuartzCore
import UIKit

nonisolated enum StandbyPictureInPictureClipCache {
    private static let cacheFileName = "mpv-pip-standby-v1.mp4"
    private static let minimumValidFileSize: Int64 = 512
    private static let videoWidth = 128
    private static let videoHeight = 72
    private static let frameCount = 10

    nonisolated enum GenerationError: LocalizedError {
        case cachesDirectoryUnavailable
        case cannotStartWriting(Error?)
        case pixelBufferPoolUnavailable
        case pixelBufferCreationFailed(CVReturn)
        case appendFailed(Error?)
        case finishWritingFailed(Error?)

        var errorDescription: String? {
            switch self {
            case .cachesDirectoryUnavailable:
                "无法定位 Caches 目录"
            case .cannotStartWriting(let error):
                "无法启动画中画占位视频写入：\(error?.localizedDescription ?? "unknown")"
            case .pixelBufferPoolUnavailable:
                "画中画占位视频像素缓冲池不可用"
            case .pixelBufferCreationFailed(let status):
                "创建画中画占位视频帧失败（\(status)）"
            case .appendFailed(let error):
                "写入画中画占位视频帧失败：\(error?.localizedDescription ?? "unknown")"
            case .finishWritingFailed(let error):
                "完成画中画占位视频写入失败：\(error?.localizedDescription ?? "unknown")"
            }
        }
    }

    static func cacheFileURL() throws -> URL {
        guard let cachesDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            throw GenerationError.cachesDirectoryUnavailable
        }
        return cachesDir.appendingPathComponent(cacheFileName)
    }

    private actor GenerationCoordinator {
        private var inFlightTask: Task<URL, Error>?

        func ensureClipURL(targetURL: URL) async throws -> URL {
            if StandbyPictureInPictureClipCache.isValidCachedClip(at: targetURL) {
                return targetURL
            }
            if let existing = inFlightTask {
                return try await existing.value
            }
            let task = Task.detached(priority: .utility) { () async throws -> URL in
                if StandbyPictureInPictureClipCache.isValidCachedClip(at: targetURL) {
                    return targetURL
                }
                let directory = targetURL.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let tempURL = directory.appendingPathComponent("mpv-pip-standby-v1-\(UUID().uuidString).mp4")
                defer {
                    if FileManager.default.fileExists(atPath: tempURL.path) {
                        try? FileManager.default.removeItem(at: tempURL)
                    }
                }

                try await StandbyPictureInPictureClipCache.writeBlackClip(to: tempURL)

                do {
                    try FileManager.default.moveItem(at: tempURL, to: targetURL)
                } catch {
                    if StandbyPictureInPictureClipCache.isValidCachedClip(at: targetURL) {
                        return targetURL
                    }
                    _ = try FileManager.default.replaceItemAt(targetURL, withItemAt: tempURL)
                }
                return targetURL
            }
            inFlightTask = task
            defer { inFlightTask = nil }
            return try await task.value
        }
    }

    private static let coordinator = GenerationCoordinator()

    static func ensureClipURL() async throws -> URL {
        let targetURL = try cacheFileURL()
        if isValidCachedClip(at: targetURL) {
            return targetURL
        }
        return try await coordinator.ensureClipURL(targetURL: targetURL)
    }

    private static func isValidCachedClip(at url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
            let size = attrs[.size] as? NSNumber
        else {
            return false
        }
        return size.int64Value > minimumValidFileSize
    }

    private static func writeBlackClip(to outputURL: URL) async throws {
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        let outputSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: videoWidth,
            AVVideoHeightKey: videoHeight,
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: outputSettings)
        input.expectsMediaDataInRealTime = false

        let pixelBufferAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: videoWidth,
            kCVPixelBufferHeightKey as String: videoHeight,
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: pixelBufferAttributes
        )
        writer.add(input)

        guard writer.startWriting() else {
            throw GenerationError.cannotStartWriting(writer.error)
        }
        defer {
            if writer.status == .writing {
                writer.cancelWriting()
            }
        }
        writer.startSession(atSourceTime: .zero)

        for frameIndex in 0..<frameCount {
            try Task.checkCancellation()
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            guard let pool = adaptor.pixelBufferPool else {
                writer.cancelWriting()
                throw GenerationError.pixelBufferPoolUnavailable
            }
            var pixelBuffer: CVPixelBuffer?
            let status = CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer)
            guard status == kCVReturnSuccess, let buffer = pixelBuffer else {
                writer.cancelWriting()
                throw GenerationError.pixelBufferCreationFailed(status)
            }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let baseAddress = CVPixelBufferGetBaseAddress(buffer) {
                let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
                baseAddress.initializeMemory(as: UInt8.self, repeating: 0, count: bytesPerRow * videoHeight)
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])

            let presentationTime = CMTime(value: Int64(frameIndex), timescale: 1)
            guard adaptor.append(buffer, withPresentationTime: presentationTime) else {
                writer.cancelWriting()
                throw GenerationError.appendFailed(writer.error)
            }
        }

        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: Int64(frameCount), timescale: 1))
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw GenerationError.finishWritingFailed(writer.error)
        }
    }
}

@MainActor final class MPVStandbyPictureInPictureAnchor {
    let player: AVPlayer
    let playerLayer: AVPlayerLayer
    private(set) var pictureInPictureController: AVPictureInPictureController?
    private var loopObserver: NSObjectProtocol?
    private var isLoopingEnabled = false
    private var clipLoadTask: Task<Void, Never>?
    private(set) var isPrepared = false
    private(set) var isHandedOff = false
    private(set) var desiredPlaying = false

    init() {
        let player = AVPlayer()
        player.isMuted = false
        player.allowsExternalPlayback = false
        player.preventsDisplaySleepDuringVideoPlayback = false
        player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        player.actionAtItemEnd = .none
        self.player = player

        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspect
        layer.isHidden = false
        layer.opacity = 1.0
        layer.needsDisplayOnBoundsChange = false
        layer.actions = ["bounds": NSNull(), "position": NSNull(), "frame": NSNull()]
        self.playerLayer = layer
    }

    isolated deinit {
        clipLoadTask?.cancel()
        clipLoadTask = nil
        if let observer = loopObserver {
            NotificationCenter.default.removeObserver(observer)
            loopObserver = nil
        }
    }

    func arm(
        in drawableView: UIView,
        delegate: AVPictureInPictureControllerDelegate,
        allowsAutomaticInline: Bool
    ) {
        guard !isHandedOff else { return }

        reattachIfNeeded(to: drawableView)

        if pictureInPictureController == nil, AVPictureInPictureController.isPictureInPictureSupported() {
            pictureInPictureController = AVPictureInPictureController(
                contentSource: .init(playerLayer: playerLayer)
            )
        }
        pictureInPictureController?.delegate = delegate
        pictureInPictureController?.canStartPictureInPictureAutomaticallyFromInline = allowsAutomaticInline

        guard !isPrepared, clipLoadTask == nil else { return }
        clipLoadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.clipLoadTask = nil }
            do {
                let clipURL = try await StandbyPictureInPictureClipCache.ensureClipURL()
                guard !Task.isCancelled, !self.isHandedOff else { return }

                let item = AVPlayerItem(url: clipURL)
                self.installLoopObserver(for: item)
                self.player.actionAtItemEnd = .none
                self.player.replaceCurrentItem(with: item)
                self.isPrepared = true

                if self.desiredPlaying {
                    self.player.play()
                } else {
                    self.player.pause()
                }

                PlayerMetricsLog.diagnostic(
                    "mpvStandbyPiP armed readyForDisplay=\(self.playerLayer.isReadyForDisplay) possible=\(self.pictureInPictureController?.isPictureInPicturePossible ?? false) desiredPlaying=\(self.desiredPlaying)"
                )
            } catch {
                guard !Task.isCancelled else { return }
                PlayerMetricsLog.diagnostic(
                    "mpvStandbyPiP clipLoadFailed err=\(error.localizedDescription)"
                )
            }
        }
    }

    func setPlaying(_ playing: Bool) {
        desiredPlaying = playing
        guard isPrepared, !isHandedOff else { return }
        if playing {
            player.play()
        } else {
            player.pause()
        }
    }

    func reattachIfNeeded(to drawableView: UIView) {
        guard !isHandedOff else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if playerLayer.superlayer !== drawableView.layer || drawableView.layer.sublayers?.first !== playerLayer {
            playerLayer.removeFromSuperlayer()
            drawableView.layer.insertSublayer(playerLayer, at: 0)
        }
        if playerLayer.frame != drawableView.bounds {
            playerLayer.frame = drawableView.bounds
        }
        CATransaction.commit()
    }

    func disableLooping() {
        isLoopingEnabled = false
        if let observer = loopObserver {
            NotificationCenter.default.removeObserver(observer)
            loopObserver = nil
        }
        player.actionAtItemEnd = .pause
    }

    func detachAndTakeOwnershipForHandoff()
        -> (player: AVPlayer, layer: AVPlayerLayer, controller: AVPictureInPictureController)?
    {
        guard !isHandedOff, let controller = pictureInPictureController else { return nil }
        isHandedOff = true
        clipLoadTask?.cancel()
        clipLoadTask = nil
        pictureInPictureController = nil
        return (player, playerLayer, controller)
    }

    func tearDown() {
        clipLoadTask?.cancel()
        clipLoadTask = nil
        isLoopingEnabled = false
        if let observer = loopObserver {
            NotificationCenter.default.removeObserver(observer)
            loopObserver = nil
        }
        if !isHandedOff {
            pictureInPictureController?.canStartPictureInPictureAutomaticallyFromInline = false
            pictureInPictureController?.delegate = nil
            pictureInPictureController = nil
            player.pause()
            player.replaceCurrentItem(with: nil)
            playerLayer.player = nil
            playerLayer.removeFromSuperlayer()
        }
        isPrepared = false
    }

    private func installLoopObserver(for item: AVPlayerItem) {
        if let existing = loopObserver {
            NotificationCenter.default.removeObserver(existing)
            loopObserver = nil
        }
        isLoopingEnabled = true
        loopObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isLoopingEnabled else { return }
                let shouldContinueLooping = self.isHandedOff || self.desiredPlaying
                guard shouldContinueLooping else { return }
                self.player.seek(to: .zero) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, self.isLoopingEnabled else { return }
                        if self.isHandedOff || self.desiredPlaying {
                            self.player.play()
                        }
                    }
                }
            }
        }
    }
}
