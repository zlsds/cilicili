import Combine
import CoreGraphics
import Foundation
import SwiftUI
import UIKit

@MainActor struct LivePlaybackDiagnosticsSheet: View {
    @ObservedObject var viewModel: LiveRoomViewModel
    var embedsNavigationStack = true
    @ObservedObject private var performanceStore = PlayerPerformanceStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var didCopyDiagnostics = false
    private var metricsID: String { "live-\(viewModel.roomID)" }
    private var performanceSession: PlayerPerformanceSession? { performanceStore.session(for: metricsID) }
    private var currentCandidate: LiveStreamURLCandidate? {
        viewModel.streamCandidates.indices.contains(viewModel.currentCandidateIndex)
            ? viewModel.streamCandidates[viewModel.currentCandidateIndex] : nil
    }
    var body: some View {
        Group {
            if embedsNavigationStack {
                NavigationStack {
                    diagnosticsForm.appNativeSheetRootChrome(title: "直播播放诊断") {
                        dismiss()
                    } trailing: {
                        copyButton
                    }
                }
            } else {
                diagnosticsForm.appNativeSheetSubpageChrome(title: "直播播放诊断") {
                    dismiss()
                } trailing: {
                    copyButton
                }
            }
        }
        .onAppear { performanceStore.beginDiagnosticsObservation() }
        .onDisappear { performanceStore.endDiagnosticsObservation() }
    }
    private var copyButton: some View {
        Button {
            UIPasteboard.general.string = LivePlaybackDiagnosticsTextBuilder(
                viewModel: viewModel, performanceSession: performanceSession
            ).text
            didCopyDiagnostics = true
        } label: {
            Image(systemName: "doc.on.doc")
        }.tint(.primary).accessibilityLabel("复制直播播放诊断")
    }
    private var diagnosticsForm: some View {
        Form {
                if didCopyDiagnostics {
                    Section { Label("诊断信息已复制", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
                }
                Section("当前直播") {
                    row("直播间", value: viewModel.title)
                    row("房间号", value: String(viewModel.roomID), monospaced: true)
                    row("加载状态", value: viewModel.state.liveDiagnosticsTitle)
                    row("当前线路", value: viewModel.currentStreamTitle ?? "未确定")
                    row("候选线路", value: currentCandidate == nil
                            ? "未确定" : "\(viewModel.currentCandidateIndex + 1) / \(viewModel.streamCandidates.count)",
                        monospaced: true)
                    row("慢启动换线", value: viewModel.slowStartupRouteSwitchStatus)
                    if let currentCandidate {
                        row("节点", value: currentCandidate.url.host ?? "未确定", monospaced: true)
                        row("协议", value: currentCandidate.protocolName ?? "未确定", monospaced: true)
                        row("封装", value: currentCandidate.formatName ?? "未确定", monospaced: true)
                        row("编码", value: currentCandidate.codecName ?? "未确定", monospaced: true)
                    }
                    if let streamFallbackMessage = viewModel.streamFallbackMessage {
                        row("切换提示", value: streamFallbackMessage)
                    }
                }
                Section("候选线路") {
                    if viewModel.streamCandidates.isEmpty {
                        ContentUnavailableView("等待线路信息", systemImage: "point.3.connected.trianglepath.dotted",
                            description: Text("取流完成后会显示官方返回的候选节点。"))
                    } else {
                        ForEach(Array(viewModel.streamCandidates.enumerated()), id: \.offset) { entry in
                            row(
                                "线路 \(entry.offset + 1)\(entry.offset == viewModel.currentCandidateIndex ? "（当前）" : "")",
                                value: liveCandidateDiagnosticsSummary(entry.element), monospaced: true)
                        }
                    }
                }
                Section("播放器") {
                    if let playerViewModel = viewModel.playerViewModel {
                        LivePlaybackDiagnosticsPlayerRows(playerViewModel: playerViewModel)
                    } else {
                        ContentUnavailableView(
                            "等待播放器", systemImage: "play.rectangle", description: Text("直播流尚未创建或已停止。"))
                    }
                }
                Section("性能记录") { performanceRows }
                Section("旋转") { LivePlaybackDiagnosticsRotationRows(state: viewModel.liveRotationSurfaceAlignmentState) }
                Section("弹幕") { LivePlaybackDiagnosticsDanmakuRows(store: viewModel.liveDanmakuRenderStore) }
            }
    }
    @ViewBuilder private var performanceRows: some View {
        if let session = performanceSession {
            row("总首帧", value: msText(session.firstFrameTotalMilliseconds), monospaced: true)
            row("播放器首帧", value: msText(session.firstFramePlayerMilliseconds), monospaced: true)
            row("取流", value: msText(session.playURLMilliseconds), monospaced: true)
            row("准备", value: msText(session.prepareMilliseconds), monospaced: true)
            row("缓冲", value: "\(session.bufferCount) 次", monospaced: true)
            if let accessLogMessage = session.accessLogMessage {
                row("AccessLog", value: accessLogMessage, monospaced: true)
            }
            if let networkMessage = session.networkMessage { row("播放反馈", value: networkMessage, monospaced: true) }
            if let failureMessage = session.failureMessage { row("失败", value: failureMessage) }
        } else {
            ContentUnavailableView(
                "等待性能事件", systemImage: "chart.xyaxis.line", description: Text("开始加载直播后会自动写入首帧和缓冲数据。"))
        }
    }
    private func row(_ title: String, value: String, monospaced: Bool = false) -> some View {
        LivePlaybackDiagnosticsRow(title, value: value, monospaced: monospaced)
    }
}

private func msText(_ value: Int?) -> String { PlayerPerformanceCopyTextFormatter.millisecondsText(value) }

private func livePresentationSizeText(_ size: CGSize) -> String {
    size.width > 0 && size.height > 0 ? "\(Int(size.width.rounded()))x\(Int(size.height.rounded()))" : "-"
}

private struct LivePlaybackDiagnosticsPlayerRows: View {
    var playerViewModel: PlayerStateViewModel
    var body: some View {
        let diagnostics = playerViewModel.engineDiagnostics
        let spec = [diagnostics.codec, diagnostics.resolution, diagnostics.frameRate.map { "\($0) fps" },
            diagnostics.dynamicRange.rawValue.uppercased(), ].compactMap { $0?.nilIfEmpty }.joined(separator: " · ")
        LivePlaybackDiagnosticsRow("阶段", value: playerViewModel.playbackPhase.diagnosticTitle)
        LivePlaybackDiagnosticsRow("首帧", value: msText(playerViewModel.firstFrameElapsedMilliseconds), monospaced: true)
        LivePlaybackDiagnosticsRow("Prepare", value: msText(playerViewModel.prepareElapsedMilliseconds), monospaced: true)
        LivePlaybackDiagnosticsRow("缓冲", value: "\(playerViewModel.bufferingCount) 次", monospaced: true)
        LivePlaybackDiagnosticsRow(
            "最近缓冲", value: msText(playerViewModel.lastBufferingElapsedMilliseconds), monospaced: true)
        LivePlaybackDiagnosticsRow("播放器", value: diagnostics.engineName)
        LivePlaybackDiagnosticsRow("播放链路", value: diagnostics.playbackPipeline.title)
        LivePlaybackDiagnosticsRow("解码", value: diagnostics.decodePath.title)
        LivePlaybackDiagnosticsRow("规格", value: spec, monospaced: true)
        LivePlaybackDiagnosticsRow(
            "实际画幅", value: livePresentationSizeText(playerViewModel.videoPresentationSize), monospaced: true)
        LivePlaybackDiagnosticsRow("视频节点", value: diagnostics.sourceVideoHost ?? "未确定", monospaced: true)
        LivePlaybackDiagnosticsRow("音频节点", value: diagnostics.sourceAudioHost ?? "未确定", monospaced: true)
        if let errorMessage = playerViewModel.errorMessage { LivePlaybackDiagnosticsRow("错误", value: errorMessage) }
    }
}

private struct LivePlaybackDiagnosticsDanmakuRows: View {
    @ObservedObject var store: LiveDanmakuRenderStore
    var body: some View {
        LivePlaybackDiagnosticsRow("开关", value: store.isEnabled ? "已开启" : "已关闭")
        LivePlaybackDiagnosticsRow("连接", value: store.connectionPhase.title)
        LivePlaybackDiagnosticsRow("聊天消息", value: "\(store.chatItems.count) 条", monospaced: true)
        LivePlaybackDiagnosticsRow("屏幕弹幕", value: "\(store.items.count) 条", monospaced: true)
        LivePlaybackDiagnosticsRow(
            "历史", value: store.isLoadingHistory ? "加载中" : (store.historyError != nil ? "失败" : "已完成"))
        if let connectionError = store.connectionError { LivePlaybackDiagnosticsRow("连接错误", value: connectionError) }
        if let historyError = store.historyError { LivePlaybackDiagnosticsRow("历史错误", value: historyError) }
    }
}

private struct LivePlaybackDiagnosticsRotationRows: View {
    @ObservedObject var state: LiveRotationSurfaceAlignmentState
    var body: some View {
        let snapshot = state.snapshot
        LivePlaybackDiagnosticsRow("旋转保护", value: "固定开启")
        LivePlaybackDiagnosticsRow("状态", value: snapshot.isBareSurfaceTransitionActive ? "旋转中，叠层暂存" : "运行中")
        LivePlaybackDiagnosticsRow("真实画幅", value: snapshot.presentationSizeText, monospaced: true)
        LivePlaybackDiagnosticsRow(
            "画幅比", value: snapshot.videoAspectRatio.map { String(format: "%.3f", Double($0)) } ?? "-", monospaced: true)
        LivePlaybackDiagnosticsRow("旋转次数", value: "\(snapshot.rotationTransitionCount)", monospaced: true)
        LivePlaybackDiagnosticsRow("最近暂存", value: msText(
                snapshot.lastBareSurfaceDurationMilliseconds > 0 ? snapshot.lastBareSurfaceDurationMilliseconds : nil),
            monospaced: true)
        LivePlaybackDiagnosticsRow("屏幕弹幕暂存", value: "\(snapshot.overlayDeferredCount)", monospaced: true)
        LivePlaybackDiagnosticsRow("屏幕弹幕合并", value: "\(snapshot.overlayFlushCount)", monospaced: true)
        LivePlaybackDiagnosticsRow("聊天暂存", value: "\(snapshot.chatDeferredCount)", monospaced: true)
        LivePlaybackDiagnosticsRow("聊天合并", value: "\(snapshot.chatFlushCount)", monospaced: true)
        LivePlaybackDiagnosticsRow("最近事件", value: snapshot.lastEvent)
    }
}

private struct LivePlaybackDiagnosticsRow: View {
    let title, value: String
    var monospaced = false
    init(_ title: String, value: String, monospaced: Bool = false) {
        self.title = title
        self.value = value
        self.monospaced = monospaced
    }
    var body: some View {
        LabeledContent(title) {
            Text(value).font(monospaced ? .body.monospaced() : .body).foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing).lineLimit(4)
        }
    }
}

@MainActor struct LivePlaybackDiagnosticsTextBuilder {
    let viewModel: LiveRoomViewModel
    let performanceSession: PlayerPerformanceSession?
    var text: String {
        let metricsID = "live-\(viewModel.roomID)"
        let candidate = viewModel.streamCandidates.indices.contains(viewModel.currentCandidateIndex)
            ? viewModel.streamCandidates[viewModel.currentCandidateIndex] : nil
        let candidatePos =
            candidate == nil ? "-" : "\(viewModel.currentCandidateIndex + 1)/\(viewModel.streamCandidates.count)"
        let danmakuStore = viewModel.liveDanmakuRenderStore
        var lines = [
            "CiliCili 直播播放诊断", "generated: \(Self.dateFormatter.string(from: Date()))", "metricsID: \(metricsID)",
            "roomID: \(viewModel.roomID)", "title: \(sanitized(viewModel.title))",
            "loadState: \(viewModel.state.liveDiagnosticsTitle)",
            "currentStream: \(viewModel.currentStreamTitle ?? "-")", "candidate: \(candidatePos)",
            "sourceHost: \(candidate?.url.host ?? "-")", "protocol: \(candidate?.protocolName ?? "-")",
            "format: \(candidate?.formatName ?? "-")", "codec: \(candidate?.codecName ?? "-")",
            "quality: \(candidate?.currentQN.map(String.init) ?? "-")",
            "slowStartupRouteSwitch: \(sanitized(viewModel.slowStartupRouteSwitchStatus))", "candidates:", ]
        if viewModel.streamCandidates.isEmpty {
            lines.append("  -")
        } else {
            for (index, item) in viewModel.streamCandidates.enumerated() {
                let selected = index == viewModel.currentCandidateIndex ? " selected" : ""
                lines.append("  \(index + 1): \(liveCandidateDiagnosticsSummary(item))\(selected)")
            }
        }
        if let playerViewModel = viewModel.playerViewModel {
            let diagnostics = playerViewModel.engineDiagnostics
            lines += ["playerState: \(playerViewModel.playbackPhase.diagnosticTitle)",
                "playerFirstFrame: \(msText(playerViewModel.firstFrameElapsedMilliseconds))",
                "prepare: \(msText(playerViewModel.prepareElapsedMilliseconds))",
                "bufferingCount: \(playerViewModel.bufferingCount)",
                "lastBuffering: \(msText(playerViewModel.lastBufferingElapsedMilliseconds))",
                "engine: \(diagnostics.engineName)", "decodePath: \(diagnostics.decodePath.title)",
                "playbackPipeline: \(diagnostics.playbackPipeline.title)",
                "engineCompact: \(diagnostics.compactDescription)",
                "sourceDynamicRange: \(diagnostics.dynamicRange.rawValue)", "actualCodec: \(diagnostics.codec ?? "-")",
                "actualVideoCodecs: \(diagnostics.videoCodecIdentifier ?? "-")",
                "actualAudioCodecs: \(diagnostics.audioCodecIdentifier ?? "-")",
                "actualResolution: \(diagnostics.resolution ?? "-")",
                "actualFrameRate: \(diagnostics.frameRate ?? "-")",
                "actualBandwidth: \(diagnostics.bandwidth.map(String.init) ?? "-")",
                "actualPresentationSize: \(livePresentationSizeText(playerViewModel.videoPresentationSize))",
                "usesLocalHLSBridge: \(diagnostics.usesLocalHLSBridge ? "true" : "false")",
                "sourceHosts: video=\(diagnostics.sourceVideoHost ?? "-") audio=\(diagnostics.sourceAudioHost ?? "-")",]
        }
        let rotationSnapshot = viewModel.liveRotationSurfaceAlignmentState.snapshot
        let historyState = danmakuStore.isLoadingHistory ? "loading" : (danmakuStore.historyError == nil ? "ready" : "failed")
        lines += ["直播优化:", "  parallelStartup: fixed", "  adaptiveCDN: fixed", "  slowStartupRouteSwitch: fixed",
            "  hlsFastStart: fixed", "  danmakuBatching: fixed", "  rotationSurfaceAlignment: fixed",
            "直播旋转:", "  active: \(rotationSnapshot.isBareSurfaceTransitionActive ? "on" : "off")",
            "  transitions: \(rotationSnapshot.rotationTransitionCount)",
            "  presentationSize: \(rotationSnapshot.presentationSizeText)",
            "  aspectRatio: \(rotationSnapshot.videoAspectRatio.map { String(format: "%.3f", Double($0)) } ?? "-")",
            "  overlayDeferred/flush: \(rotationSnapshot.overlayDeferredCount)/\(rotationSnapshot.overlayFlushCount)",
            "  chatDeferred/flush: \(rotationSnapshot.chatDeferredCount)/\(rotationSnapshot.chatFlushCount)",
            "  lastBareSurface: \(msText(rotationSnapshot.lastBareSurfaceDurationMilliseconds > 0 ? rotationSnapshot.lastBareSurfaceDurationMilliseconds : nil))",
            "直播弹幕:", "  enabled: \(danmakuStore.isEnabled ? "on" : "off")",
            "  connection: \(danmakuStore.connectionPhase.title)", "  chatItems: \(danmakuStore.chatItems.count)",
            "  overlayItems: \(danmakuStore.items.count)", "  history: \(historyState)", ]
        if let connectionError = danmakuStore.connectionError {
            lines.append("  connectionError: \(sanitized(connectionError))")
        }
        if let historyError = danmakuStore.historyError { lines.append("  historyError: \(sanitized(historyError))") }
        if let streamFallbackMessage = viewModel.streamFallbackMessage {
            lines.append("streamFallback: \(sanitized(streamFallbackMessage))")
        }
        lines += ["",
            PlayerPerformanceCopyTextFormatter.performanceCopyText(metricsID: metricsID, session: performanceSession),
            "", "隐私: 不包含播放 URL、签名参数、Cookie 或账号信息。", ]
        return PlayerPerformanceCopyTextFormatter.redactedDiagnosticText(lines.joined(separator: "\n"))
    }
    private func sanitized(_ value: String) -> String { value.replacingOccurrences(of: "\n", with: " ") }
    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()
}

@MainActor private func liveCandidateDiagnosticsSummary(_ candidate: LiveStreamURLCandidate) -> String {
    let health = LiveStreamStartupHealthMemory.shared.snapshot(for: candidate)?.diagnosticsTitle ?? "暂无记录"
    return ["host=\(candidate.url.host ?? "-")", "protocol=\(candidate.protocolName ?? "-")",
        "format=\(candidate.formatName ?? "-")", "codec=\(candidate.codecName ?? "-")", "health=\(health)",
    ].joined(separator: " · ")
}

extension LoadingState {
    fileprivate var liveDiagnosticsTitle: String {
        switch self {
        case .idle: return "空闲"
        case .loading: return "加载中"
        case .loaded: return "已加载"
        case .failed(let message): return "失败：\(message)"
        }
    }
}

nonisolated enum LivePlaybackPolicy {
    static let auxiliaryLoadDelayNanoseconds: UInt64 = 180_000_000
    static let auxiliaryFallbackDelayNanoseconds: UInt64 = 2_500_000_000
    static let danmakuRenderBatchWindowNanoseconds: UInt64 = 150_000_000
    static let defaultStartupWatchdogSeconds: TimeInterval = 7.0
    static let knownUnhealthyHostWatchdogSeconds: TimeInterval = 3.5
    static let slowStartupThresholdMilliseconds = 2_000
    static let slowStartupRouteSwitchDelayMilliseconds = 2_000
    static let stalledFMP4StartupRouteSwitchDelayMilliseconds = 2_400
    static let maxSlowStartupRouteSwitches = 2
    static let fastProbeMaxCandidates = 3
    static let fastProbeBudgetNanoseconds: UInt64 = 550_000_000
    static let fastProbeRequestTimeoutSeconds: TimeInterval = 1.2
    static let cachedWinnerVerificationBudgetNanoseconds: UInt64 = 300_000_000
    static let cachedWinnerVerificationTimeoutSeconds: TimeInterval = 0.6
    static let preloadCacheLifetimeSeconds: TimeInterval = 12.0
    static func danmakuRenderBatchWindowNanoseconds(isPowerConstrained: Bool) -> UInt64 {
        isPowerConstrained ? 320_000_000 : danmakuRenderBatchWindowNanoseconds
    }
    static func liveDanmakuClockIntervalNanoseconds(isPlaying: Bool, isPowerConstrained: Bool) -> UInt64 {
        if !isPlaying || isPowerConstrained { return 12_000_000_000 }
        return 6_000_000_000
    }
}

nonisolated struct LiveRotationSurfaceStabilityPolicy: Equatable {
    func hidesContentHost(duringTransitionToLandscape _: Bool) -> Bool { true }
    func allowsContentHostInteraction(duringTransitionToLandscape _: Bool) -> Bool { false }
    func retainsChromeTree() -> Bool { true }
}

nonisolated enum LiveHLSFastStartPolicy {
    static func activatesForDirectLiveHLS(isDirectLiveHLS: Bool, isLiveStream: Bool) -> Bool {
        isDirectLiveHLS && isLiveStream
    }
    static func usesImmediatePlayback(isDirectLiveHLS: Bool, isLiveStream: Bool,
        isStartupFastStartActive: Bool) -> Bool {
        isStartupFastStartActive
            && activatesForDirectLiveHLS(isDirectLiveHLS: isDirectLiveHLS, isLiveStream: isLiveStream)
    }
    static func waitsToMinimizeStallingDuringStartup(
        isDirectLiveHLS: Bool, isLiveStream: Bool, isStartupFastStartActive: Bool, fallback: Bool
    ) -> Bool {
        usesImmediatePlayback(
            isDirectLiveHLS: isDirectLiveHLS, isLiveStream: isLiveStream,
            isStartupFastStartActive: isStartupFastStartActive)
            ? false : fallback
    }
    static func defersInitialLiveEdgeSeek(streamFormat _: String?) -> Bool {
        true
    }
}

nonisolated enum LiveStartupAuxiliaryPolicy {
    static func defersUntilFirstFrame(streamFormat _: String?) -> Bool {
        true
    }
}

nonisolated enum LiveRoomFullscreenMode: Equatable {
    case unavailable, portrait, landscape
}

nonisolated enum LiveRoomVideoDetailLayoutPolicy {
    static let landscapeAspectRatioThreshold: CGFloat = 1.0
    static let portraitAspectRatioThreshold: CGFloat = 0.9
    static func fullscreenMode(videoAspectRatio: CGFloat?) -> LiveRoomFullscreenMode {
        guard let videoAspectRatio, videoAspectRatio.isFinite, videoAspectRatio > 0.1 else { return .unavailable }
        if videoAspectRatio > landscapeAspectRatioThreshold { return .landscape }
        return videoAspectRatio < portraitAspectRatioThreshold ? .portrait : .unavailable
    }
    static func supportsFullscreen(videoAspectRatio: CGFloat?) -> Bool {
        fullscreenMode(videoAspectRatio: videoAspectRatio) != .unavailable
    }
    static func supportsPortraitFullscreen(videoAspectRatio: CGFloat?) -> Bool {
        fullscreenMode(videoAspectRatio: videoAspectRatio) == .portrait
    }
    static func usesLandscapeFullscreen(isLandscape: Bool, videoAspectRatio: CGFloat?) -> Bool {
        isLandscape && fullscreenMode(videoAspectRatio: videoAspectRatio) == .landscape
    }
    static func supportsLandscapeFullscreen(videoAspectRatio: CGFloat?) -> Bool {
        fullscreenMode(videoAspectRatio: videoAspectRatio) == .landscape
    }
    static func adaptiveMode(
        containerSize: CGSize,
        horizontalSizeClass: UserInterfaceSizeClass?,
        isUserLandscapeFullscreen: Bool,
        isPortraitFullscreen: Bool,
        videoAspectRatio: CGFloat?
    ) -> VideoDetailAdaptiveMode {
        if isPortraitFullscreen { return .fullscreen }
        let baseMode = AdaptiveLayoutPolicy.videoDetailMode(
            containerSize: containerSize,
            horizontalSizeClass: horizontalSizeClass,
            isFullscreenActive: false,
            adaptiveEnabled: true
        )
        if baseMode == .twoColumnSplit {
            return isUserLandscapeFullscreen ? .fullscreen : .twoColumnSplit
        }
        let isLandscape = containerSize.width > containerSize.height
        if isUserLandscapeFullscreen || usesLandscapeFullscreen(isLandscape: isLandscape, videoAspectRatio: videoAspectRatio) {
            return .fullscreen
        }
        return .compactStacked
    }
    static func usesTwoColumnSplit(
        containerSize: CGSize,
        horizontalSizeClass: UserInterfaceSizeClass?,
        isUserLandscapeFullscreen: Bool,
        isPortraitFullscreen: Bool,
        videoAspectRatio: CGFloat?
    ) -> Bool {
        adaptiveMode(
            containerSize: containerSize,
            horizontalSizeClass: horizontalSizeClass,
            isUserLandscapeFullscreen: isUserLandscapeFullscreen,
            isPortraitFullscreen: isPortraitFullscreen,
            videoAspectRatio: videoAspectRatio
        ) == .twoColumnSplit
    }
    static func splitPlayerHeight(
        playerColumnWidth: CGFloat,
        containerHeight: CGFloat,
        safeAreaTop: CGFloat
    ) -> CGFloat {
        let effectiveTopSafeArea = max(safeAreaTop, 0)
        let availableStageHeight = max(containerHeight - effectiveTopSafeArea, 220)
        let standard169Height = (max(playerColumnWidth, 1) * 9.0 / 16.0).rounded()
        let maxStageHeight = max(
            min((availableStageHeight * 0.62).rounded(), availableStageHeight - 170),
            min(availableStageHeight, 220)
        )
        return min(availableStageHeight, max(min(standard169Height, maxStageHeight), 220))
    }
}

nonisolated enum LiveRoomPortraitCollapsePolicy {
    static func initialCollapseDelta(
        adaptiveMode: VideoDetailAdaptiveMode,
        videoAspectRatio: CGFloat?,
        maxCollapse: CGFloat,
        defaultStandardAspectEnabled: Bool
    ) -> CGFloat {
        guard adaptiveMode == .compactStacked,
              defaultStandardAspectEnabled,
              maxCollapse > 0.5,
              let videoAspectRatio,
              videoAspectRatio.isFinite,
              videoAspectRatio > 0.1,
              videoAspectRatio < LiveRoomVideoDetailLayoutPolicy.portraitAspectRatioThreshold
        else { return 0 }
        return maxCollapse
    }

    static func shouldCaptureVerticalPan(
        adaptiveMode: VideoDetailAdaptiveMode,
        maxCollapse: CGFloat,
        currentCollapseDelta: CGFloat,
        velocity: CGPoint,
        isTouchInsidePlayerArea: Bool,
        isTouchInsideScrollView: Bool,
        isScrollViewAtTop: Bool
    ) -> Bool {
        guard adaptiveMode == .compactStacked, maxCollapse > 1, !isTouchInsidePlayerArea else { return false }
        guard abs(velocity.y) > abs(velocity.x), abs(velocity.y) > 0.01 else { return false }
        if velocity.y < 0 {
            // Dragging upward outside the player area: consume to shrink player back toward 16:9 before scrolling older danmaku.
            return currentCollapseDelta < maxCollapse - 0.5
        }
        // Dragging downward outside the player area: expand player (when inside chat list, only once already at top).
        return currentCollapseDelta > 0.5 && (!isTouchInsideScrollView || isScrollViewAtTop)
    }
}

nonisolated struct LiveRoomInitialFullscreenPolicy {
    private var hasResolvedInitialMode = false
    mutating func shouldEnterPortraitFullscreen(videoAspectRatio: CGFloat?) -> Bool {
        guard !hasResolvedInitialMode, let videoAspectRatio, videoAspectRatio.isFinite, videoAspectRatio > 0.1 else {
            return false
        }
        hasResolvedInitialMode = true
        return false
    }
}

nonisolated enum LiveRoomSimpleLiveLayoutPolicy {
    static let playerMaximumAspectRatio: CGFloat = 4.0 / 3.0
    static let minimumDetailHeight: CGFloat = 286
    static func playerHeight(
        containerSize: CGSize, safeAreaTop: CGFloat, safeAreaBottom: CGFloat, videoAspectRatio: CGFloat?) -> CGFloat {
        guard containerSize.width > 0, containerSize.height > 0 else { return 0 }
        let aspectRatio = max(videoAspectRatio ?? 16.0 / 9.0, 0.1)
        let preferredHeight = min(containerSize.width / aspectRatio, containerSize.width * playerMaximumAspectRatio)
        let availableHeight = max(
            0, containerSize.height - max(safeAreaTop, 0) - max(safeAreaBottom, 0) - max(minimumDetailHeight, 0))
        return min(preferredHeight, availableHeight).rounded(.down)
    }
}

struct LiveRotationSurfaceAlignmentSnapshot: Equatable {
    var isBareSurfaceTransitionActive = false
    var overlayDeferredCount = 0
    var overlayFlushCount = 0
    var chatDeferredCount = 0
    var chatFlushCount = 0
    var rotationTransitionCount = 0
    var lastBareSurfaceDurationMilliseconds = 0
    var totalBareSurfaceDurationMilliseconds = 0
    var presentationWidth, presentationHeight: Int?
    var videoAspectRatio: CGFloat?
    var lastEvent = "运行中"
    var presentationSizeText: String {
        guard let presentationWidth, let presentationHeight else { return "-" }
        return "\(presentationWidth)x\(presentationHeight)"
    }
}

@MainActor final class LiveRotationSurfaceAlignmentState: ObservableObject {
    @Published private(set) var snapshot = LiveRotationSurfaceAlignmentSnapshot()
    private var bareSurfaceTransitionBeganAt: Date?
    func setBareSurfaceTransitionActive(_ active: Bool) {
        let now = Date()
        update { snapshot in
            guard snapshot.isBareSurfaceTransitionActive != active else { return }
            snapshot.isBareSurfaceTransitionActive = active
            if active {
                bareSurfaceTransitionBeganAt = now
                snapshot.rotationTransitionCount += 1
                snapshot.lastEvent = "旋转中：暂存直播叠层更新"
            } else {
                let elapsed =
                    bareSurfaceTransitionBeganAt.map { max(0, Int((now.timeIntervalSince($0) * 1_000).rounded())) } ?? 0
                bareSurfaceTransitionBeganAt = nil
                if elapsed > 0 {
                    snapshot.lastBareSurfaceDurationMilliseconds = elapsed
                    snapshot.totalBareSurfaceDurationMilliseconds += elapsed
                }
                snapshot.lastEvent = "旋转结束：恢复直播叠层更新"
            }
        }
    }
    func recordOverlayDeferred() { recordEvent("旋转中暂存屏幕弹幕") { $0.overlayDeferredCount += 1 } }
    func recordOverlayFlush() { recordEvent("旋转后合并刷新屏幕弹幕") { $0.overlayFlushCount += 1 } }
    func recordChatDeferred() { recordEvent("旋转中暂存聊天列表") { $0.chatDeferredCount += 1 } }
    func recordChatFlush() { recordEvent("旋转后合并刷新聊天列表") { $0.chatFlushCount += 1 } }
    func updatePresentationSize(_ size: CGSize) {
        let width = Int(size.width.rounded())
        let height = Int(size.height.rounded())
        let isUsable = width > 0 && height > 0
        let aspectRatio = isUsable ? CGFloat(width) / CGFloat(height) : nil
        update { snapshot in
            let nextWidth = isUsable ? width : nil
            let nextHeight = isUsable ? height : nil
            guard snapshot.presentationWidth != nextWidth || snapshot.presentationHeight != nextHeight
                    || snapshot.videoAspectRatio != aspectRatio else { return }
            snapshot.presentationWidth = nextWidth
            snapshot.presentationHeight = nextHeight
            snapshot.videoAspectRatio = aspectRatio
            snapshot.lastEvent = isUsable ? "已更新直播真实画幅" : "等待直播真实画幅"
        }
    }
    private func recordEvent(_ title: String, mutate: (inout LiveRotationSurfaceAlignmentSnapshot) -> Void) {
        update { snapshot in
            mutate(&snapshot)
            snapshot.lastEvent = title
        }
    }
    private func update(_ transform: (inout LiveRotationSurfaceAlignmentSnapshot) -> Void) {
        var next = snapshot
        transform(&next)
        if next != snapshot { snapshot = next }
    }
}

nonisolated struct LiveSlowStartupRouteSwitchPlan: Equatable {
    let primaryIndex, fallbackIndex: Int
    let requiresNoMediaProgress: Bool
    var delayMilliseconds: Int {
        requiresNoMediaProgress ? LivePlaybackPolicy.stalledFMP4StartupRouteSwitchDelayMilliseconds
            : LivePlaybackPolicy.slowStartupRouteSwitchDelayMilliseconds
    }
    func canSwitch(hasReadyItem: Bool, hasBufferedMedia: Bool, hasReceivedBytes _: Bool) -> Bool {
        // For fMP4 HLS, receiving a tiny .m3u8 manifest alone (bytes > 0) does not prove
        // media segments are flowing; only hold the route once real buffered media exists.
        !requiresNoMediaProgress || !hasBufferedMedia
    }
    static func make(
        candidates: [LiveStreamURLCandidate], primaryIndex: Int, excludedHosts: Set<String> = []
    ) -> LiveSlowStartupRouteSwitchPlan? {
        guard candidates.indices.contains(primaryIndex) else { return nil }
        let primary = candidates[primaryIndex]
        let isFMP4 = primary.isLikelyHLS && primary.formatName?.lowercased() == "fmp4"
        guard primary.isTransportStreamHLS || isFMP4, let primaryHost = primary.normalizedStartupHost else {
            return nil
        }
        let profile = LiveStreamStartupProfile(primary)
        let blockedHosts = excludedHosts.union([primaryHost])
        let searchIndices = Array((primaryIndex + 1)..<candidates.count) + Array(0..<primaryIndex)
        guard let fallbackIndex = searchIndices.first(where: { index in
                let candidate = candidates[index]
                guard let host = candidate.normalizedStartupHost, !blockedHosts.contains(host) else { return false }
                return candidate.isLikelyHLS && LiveStreamStartupProfile(candidate) == profile
            }) else { return nil }
        return LiveSlowStartupRouteSwitchPlan(
            primaryIndex: primaryIndex, fallbackIndex: fallbackIndex, requiresNoMediaProgress: isFMP4)
    }
}

nonisolated struct LiveStreamStartupHealthSnapshot: Equatable {
    let recentFirstFrameMilliseconds: Int?
    let slowStartCount, failureCount: Int
    var diagnosticsTitle: String {
        var values = [String]()
        if let recentFirstFrameMilliseconds { values.append("最近首帧 \(recentFirstFrameMilliseconds)ms") }
        if slowStartCount > 0 { values.append("慢启动 \(slowStartCount) 次") }
        if failureCount > 0 { values.append("失败 \(failureCount) 次") }
        return values.isEmpty ? "暂无记录" : values.joined(separator: " · ")
    }
}

nonisolated struct LiveStreamStartupProfile: Hashable {
    let source: String
    let protocolName, formatName, codecName: String?
    let quality: Int?
    init(_ candidate: LiveStreamURLCandidate) {
        source = candidate.source
        protocolName = candidate.protocolName
        formatName = candidate.formatName
        codecName = candidate.codecName
        quality = candidate.currentQN
    }
}

nonisolated struct LiveStreamNetworkEpoch: Hashable, Sendable {
    let generation: UInt64
    let networkClass: String
    let protocolFamily: String

    init(generation: UInt64, networkClass: String = "unknown", protocolFamily: String = "automatic") {
        self.generation = generation
        self.networkClass = networkClass
        self.protocolFamily = protocolFamily
    }

    static func current() -> LiveStreamNetworkEpoch {
        let scope = PlaybackCDNRouteHealthScope.current()
        return LiveStreamNetworkEpoch(
            generation: scope.networkGeneration,
            networkClass: scope.networkClass,
            protocolFamily: scope.protocolFamily)
    }
}

nonisolated final class LiveStreamStartupHealthMemory: @unchecked Sendable {
    static let shared = LiveStreamStartupHealthMemory()
    private struct RouteKey: Hashable {
        let host: String
        let profile: LiveStreamStartupProfile
    }
    private struct HostHealth {
        var networkEpoch: LiveStreamNetworkEpoch
        var consecutiveFailures, slowStartCount: Int
        var lastFailure: Date?
        var lastSlowStart: Date?
        var lastSuccess: Date?
        var lastFirstFrameMilliseconds: Int?
    }
    private let lock = NSLock()
    private let healthLifetime: TimeInterval
    private let networkEpochProvider: @Sendable () -> LiveStreamNetworkEpoch
    private let nowProvider: @Sendable () -> Date
    private var healthByRoute = [RouteKey: HostHealth]()

    init(
        healthLifetime: TimeInterval = 10 * 60,
        networkEpochProvider: @escaping @Sendable () -> LiveStreamNetworkEpoch = { .current() },
        nowProvider: @escaping @Sendable () -> Date = Date.init
    ) {
        self.healthLifetime = healthLifetime
        self.networkEpochProvider = networkEpochProvider
        self.nowProvider = nowProvider
    }

    var currentNetworkEpoch: LiveStreamNetworkEpoch { networkEpochProvider() }

    func orderedStartupCandidates(_ candidates: [LiveStreamURLCandidate]) -> [LiveStreamURLCandidate] {
        guard candidates.count > 1 else { return candidates }
        let now = nowProvider()
        let currentEpoch = networkEpochProvider()
        return lock.withLock {
            purgeExpiredHealthLocked(now: now, currentEpoch: currentEpoch)
            let indexed = candidates.enumerated().map { (offset: $0.offset, candidate: $0.element) }
            var ordered = candidates
            for group in Dictionary(grouping: indexed, by: { LiveStreamStartupProfile($0.candidate) }).values
            where group.count > 1 {
                let originalOrder = group.sorted { $0.offset < $1.offset }
                let ranked = originalOrder.sorted { lhs, rhs in
                    let lhsRank = healthRankLocked(for: lhs.candidate, now: now, currentEpoch: currentEpoch)
                    let rhsRank = healthRankLocked(for: rhs.candidate, now: now, currentEpoch: currentEpoch)
                    return lhsRank != rhsRank ? lhsRank < rhsRank : lhs.offset < rhs.offset
                }.map(\.candidate)
                for (entry, candidate) in zip(originalOrder, ranked) { ordered[entry.offset] = candidate }
            }
            return ordered
        }
    }
    func recordStartupFailure(for candidate: LiveStreamURLCandidate, expectedEpoch: LiveStreamNetworkEpoch? = nil) {
        guard let key = routeKey(for: candidate) else { return }
        let now = nowProvider()
        lock.withLock {
            let currentEpoch = networkEpochProvider()
            guard expectedEpoch == nil || expectedEpoch == currentEpoch else { return }
            purgeExpiredHealthLocked(now: now, currentEpoch: currentEpoch)
            let existing = healthByRoute[key]
            healthByRoute[key] = HostHealth(
                networkEpoch: currentEpoch,
                consecutiveFailures: min((existing?.consecutiveFailures ?? 0) + 1, 3),
                slowStartCount: existing?.slowStartCount ?? 0, lastFailure: now,
                lastSlowStart: existing?.lastSlowStart, lastSuccess: nil,
                lastFirstFrameMilliseconds: existing?.lastFirstFrameMilliseconds)
        }
    }
    func recordStartupSuccess(for candidate: LiveStreamURLCandidate) {
        guard let key = routeKey(for: candidate) else { return }
        let now = nowProvider()
        let currentEpoch = networkEpochProvider()
        lock.withLock {
            purgeExpiredHealthLocked(now: now, currentEpoch: currentEpoch)
            var health = healthByRoute[key]
                ?? HostHealth(
                    networkEpoch: currentEpoch,
                    consecutiveFailures: 0, slowStartCount: 0, lastFailure: nil, lastSlowStart: nil,
                    lastSuccess: now, lastFirstFrameMilliseconds: nil)
            health.networkEpoch = currentEpoch
            health.consecutiveFailures = 0
            health.lastFailure = nil
            if health.slowStartCount == 0 { health.lastSuccess = now }
            healthByRoute[key] = health
        }
    }
    func recordProbeSuccess(for candidate: LiveStreamURLCandidate, expectedEpoch: LiveStreamNetworkEpoch? = nil) {
        guard let key = routeKey(for: candidate) else { return }
        let now = nowProvider()
        lock.withLock {
            let currentEpoch = networkEpochProvider()
            guard expectedEpoch == nil || expectedEpoch == currentEpoch else { return }
            purgeExpiredHealthLocked(now: now, currentEpoch: currentEpoch)
            var health = healthByRoute[key]
                ?? HostHealth(
                    networkEpoch: currentEpoch,
                    consecutiveFailures: 0, slowStartCount: 0, lastFailure: nil, lastSlowStart: nil,
                    lastSuccess: now, lastFirstFrameMilliseconds: nil)
            guard health.consecutiveFailures == 0, health.slowStartCount == 0 else { return }
            health.networkEpoch = currentEpoch
            health.lastSuccess = now
            healthByRoute[key] = health
        }
    }
    func clearProbeSuccess(for candidate: LiveStreamURLCandidate, expectedEpoch: LiveStreamNetworkEpoch? = nil) {
        guard let key = routeKey(for: candidate) else { return }
        let now = nowProvider()
        lock.withLock {
            let currentEpoch = networkEpochProvider()
            guard expectedEpoch == nil || expectedEpoch == currentEpoch else { return }
            purgeExpiredHealthLocked(now: now, currentEpoch: currentEpoch)
            guard var health = healthByRoute[key], health.networkEpoch == currentEpoch else { return }
            health.lastSuccess = nil
            if health.consecutiveFailures == 0, health.slowStartCount == 0 {
                healthByRoute[key] = nil
            } else {
                healthByRoute[key] = health
            }
        }
    }
    func recordStartupResult(for candidate: LiveStreamURLCandidate, firstFrameMilliseconds: Int) {
        guard firstFrameMilliseconds >= 0, let key = routeKey(for: candidate) else { return }
        let now = nowProvider()
        let currentEpoch = networkEpochProvider()
        lock.withLock {
            purgeExpiredHealthLocked(now: now, currentEpoch: currentEpoch)
            var health = healthByRoute[key]
                ?? HostHealth(
                    networkEpoch: currentEpoch,
                    consecutiveFailures: 0, slowStartCount: 0, lastFailure: nil, lastSlowStart: nil,
                    lastSuccess: nil, lastFirstFrameMilliseconds: nil)
            health.networkEpoch = currentEpoch
            health.consecutiveFailures = 0
            health.lastFailure = nil
            health.lastFirstFrameMilliseconds = firstFrameMilliseconds
            if firstFrameMilliseconds >= LivePlaybackPolicy.slowStartupThresholdMilliseconds {
                if health.lastSlowStart.map({ now.timeIntervalSince($0) < 10 }) != true {
                    health.slowStartCount = min(health.slowStartCount + 1, 3)
                }
                health.lastSlowStart = now
                health.lastSuccess = nil
            } else if health.slowStartCount > 0 {
                health.slowStartCount -= 1
                if health.slowStartCount == 0 {
                    health.lastSlowStart = nil
                    health.lastSuccess = now
                }
            } else {
                health.lastSuccess = now
            }
            healthByRoute[key] = health
        }
    }
    func snapshot(for candidate: LiveStreamURLCandidate) -> LiveStreamStartupHealthSnapshot? {
        let now = nowProvider()
        let currentEpoch = networkEpochProvider()
        return lock.withLock {
            purgeExpiredHealthLocked(now: now, currentEpoch: currentEpoch)
            guard let key = routeKey(for: candidate), let health = healthByRoute[key],
                health.networkEpoch == currentEpoch
            else { return nil }
            guard health.consecutiveFailures > 0 || health.slowStartCount > 0 || health.lastFirstFrameMilliseconds != nil
            else { return nil }
            return LiveStreamStartupHealthSnapshot(
                recentFirstFrameMilliseconds: health.lastFirstFrameMilliseconds, slowStartCount: health.slowStartCount,
                failureCount: health.consecutiveFailures)
        }
    }
    func hasRecentFailure(for candidate: LiveStreamURLCandidate) -> Bool {
        let now = nowProvider()
        let currentEpoch = networkEpochProvider()
        return lock.withLock {
            purgeExpiredHealthLocked(now: now, currentEpoch: currentEpoch)
            guard let key = routeKey(for: candidate), let health = healthByRoute[key],
                health.networkEpoch == currentEpoch
            else { return false }
            return health.consecutiveFailures > 0
        }
    }
    func isRecentlyHealthy(for candidate: LiveStreamURLCandidate) -> Bool {
        let now = nowProvider()
        let currentEpoch = networkEpochProvider()
        return lock.withLock {
            purgeExpiredHealthLocked(now: now, currentEpoch: currentEpoch)
            guard let key = routeKey(for: candidate), let health = healthByRoute[key],
                health.networkEpoch == currentEpoch,
                health.consecutiveFailures == 0, health.slowStartCount == 0,
                let lastSuccess = health.lastSuccess
            else { return false }
            return now.timeIntervalSince(lastSuccess) < healthLifetime
        }
    }
    func reset() { lock.withLock { healthByRoute.removeAll() } }
    private func healthRankLocked(
        for candidate: LiveStreamURLCandidate, now: Date, currentEpoch: LiveStreamNetworkEpoch
    ) -> Int {
        guard let key = routeKey(for: candidate), let health = healthByRoute[key],
            health.networkEpoch == currentEpoch
        else { return 0 }
        let failureWeight = health.lastFailure.map { now.timeIntervalSince($0) < healthLifetime } == true
            ? health.consecutiveFailures * 10 : 0
        let slowWeight = health.lastSlowStart.map { now.timeIntervalSince($0) < healthLifetime } == true
            ? health.slowStartCount * 2 : 0
        return failureWeight + slowWeight
    }
    private func routeKey(for candidate: LiveStreamURLCandidate) -> RouteKey? {
        candidate.normalizedStartupHost.map { RouteKey(host: $0, profile: LiveStreamStartupProfile(candidate)) }
    }
    private func purgeExpiredHealthLocked(now: Date, currentEpoch: LiveStreamNetworkEpoch) {
        healthByRoute = healthByRoute.filter { _, health in
            guard health.networkEpoch == currentEpoch else { return false }
            let hasActiveFailure = health.lastFailure.map { now.timeIntervalSince($0) < healthLifetime } == true
            let hasActiveSlowStart = health.lastSlowStart.map { now.timeIntervalSince($0) < healthLifetime } == true
            let hasActiveSuccess = health.lastSuccess.map { now.timeIntervalSince($0) < healthLifetime } == true
            return hasActiveFailure || hasActiveSlowStart || hasActiveSuccess
        }
    }
}

nonisolated extension LiveStreamURLCandidate {
    var normalizedStartupHost: String? {
        url.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().nilIfEmpty
    }
    fileprivate var isTransportStreamHLS: Bool {
        isLikelyHLS && formatName?.localizedCaseInsensitiveContains("ts") == true
    }
}

nonisolated struct LiveStreamFastProbeOutcome: Equatable, Sendable {
    let candidates: [LiveStreamURLCandidate]
    let winnerHost: String?
    let probedCount: Int
    let elapsedMilliseconds: Int
    let failedCandidates: [LiveStreamURLCandidate]
    var winnerPlaylist: LiveHLSWarmPlaylist? = nil
}

nonisolated enum LiveStreamCandidateFastProber {
    static let prefixProbeByteLimit = 256
    private enum RaceEvent: Sendable {
        case probeSuccess(index: Int, host: String, finalURL: URL? = nil, playlistText: String? = nil)
        case probeFailure(index: Int)
        case probeCancelled(index: Int)
        case budgetExpired
    }
    private struct ProbeRaceResult: Sendable {
        let winnerIndex: Int?
        let failedIndices: Set<Int>
        let winnerFinalURL: URL?
        let winnerPlaylistText: String?
    }
    private final class ProbeRaceCoordinator: @unchecked Sendable {
        private let lock = NSLock()
        private var remainingProbes: Int
        private var failedIndices = Set<Int>()
        private var tasks: [Task<Void, Never>] = []
        private var finished = false
        private var continuation: CheckedContinuation<ProbeRaceResult, Never>?
        init(probeCount: Int) { self.remainingProbes = probeCount }
        func install(_ continuation: CheckedContinuation<ProbeRaceResult, Never>) {
            let immediate: ProbeRaceResult?
            lock.lock()
            if finished {
                immediate = ProbeRaceResult(
                    winnerIndex: nil, failedIndices: failedIndices, winnerFinalURL: nil, winnerPlaylistText: nil)
            } else {
                self.continuation = continuation
                immediate = nil
            }
            lock.unlock()
            if let immediate { continuation.resume(returning: immediate) }
        }
        func register(_ task: Task<Void, Never>) {
            lock.lock()
            if finished {
                lock.unlock()
                task.cancel()
                return
            }
            tasks.append(task)
            lock.unlock()
        }
        func record(_ event: RaceEvent) {
            let pendingContinuation: CheckedContinuation<ProbeRaceResult, Never>?
            let result: ProbeRaceResult?
            let tasksToCancel: [Task<Void, Never>]
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            switch event {
            case .probeSuccess(let index, _, let finalURL, let playlistText):
                finished = true
                result = ProbeRaceResult(
                    winnerIndex: index, failedIndices: failedIndices,
                    winnerFinalURL: finalURL, winnerPlaylistText: playlistText)
                pendingContinuation = continuation
                continuation = nil
                tasksToCancel = tasks
                tasks.removeAll()
            case .probeFailure(let index):
                failedIndices.insert(index)
                remainingProbes -= 1
                if remainingProbes <= 0 {
                    finished = true
                    result = ProbeRaceResult(
                        winnerIndex: nil, failedIndices: failedIndices, winnerFinalURL: nil, winnerPlaylistText: nil)
                    pendingContinuation = continuation
                    continuation = nil
                    tasksToCancel = tasks
                    tasks.removeAll()
                } else {
                    result = nil
                    pendingContinuation = nil
                    tasksToCancel = []
                }
            case .probeCancelled:
                remainingProbes -= 1
                if remainingProbes <= 0 {
                    finished = true
                    result = ProbeRaceResult(
                        winnerIndex: nil, failedIndices: failedIndices, winnerFinalURL: nil, winnerPlaylistText: nil)
                    pendingContinuation = continuation
                    continuation = nil
                    tasksToCancel = tasks
                    tasks.removeAll()
                } else {
                    result = nil
                    pendingContinuation = nil
                    tasksToCancel = []
                }
            case .budgetExpired:
                finished = true
                result = ProbeRaceResult(
                    winnerIndex: nil, failedIndices: failedIndices, winnerFinalURL: nil, winnerPlaylistText: nil)
                pendingContinuation = continuation
                continuation = nil
                tasksToCancel = tasks
                tasks.removeAll()
            }
            lock.unlock()
            if let result { pendingContinuation?.resume(returning: result) }
            for task in tasksToCancel { task.cancel() }
        }
        func cancelAll() {
            record(.budgetExpired)
        }
    }

    static func candidateIndicesToProbe(
        in candidates: [LiveStreamURLCandidate], maxCount: Int = LivePlaybackPolicy.fastProbeMaxCandidates
    ) -> [Int] {
        guard maxCount > 1,
              let primaryIndex = candidates.firstIndex(where: { $0.isLikelyHLS && $0.normalizedStartupHost != nil })
        else { return [] }
        let primaryProfile = LiveStreamStartupProfile(candidates[primaryIndex])
        var seenHosts = Set<String>()
        var result: [Int] = []
        for index in primaryIndex..<candidates.count {
            let candidate = candidates[index]
            guard candidate.isLikelyHLS,
                  LiveStreamStartupProfile(candidate) == primaryProfile,
                  let host = candidate.normalizedStartupHost,
                  seenHosts.insert(host).inserted
            else { continue }
            result.append(index)
            if result.count >= maxCount { break }
        }
        return result.count >= 2 ? result : []
    }

    static func makePrefixProbeRequest(
        url: URL, headers: [String: String], requestTimeout: TimeInterval
    ) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: requestTimeout)
        request.httpMethod = "GET"
        request.networkServiceType = .responsiveData
        request.setValue("bytes=0-\(prefixProbeByteLimit - 1)", forHTTPHeaderField: "Range")
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        return request
    }

    static func isValidHLSPlaylistData(_ data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        let prefix = data.prefix(prefixProbeByteLimit)
        guard let text = String(data: prefix, encoding: .utf8) ?? String(data: prefix, encoding: .ascii) else {
            return false
        }
        return text.contains("#EXTM3U")
    }

    enum CachedWinnerVerificationStatus: Equatable, Sendable {
        case healthy
        case failed
        case timedOut
    }

    struct CachedWinnerVerificationResult: Equatable, Sendable {
        let status: CachedWinnerVerificationStatus
        let finalURL: URL?
        let playlistText: String?
        init(status: CachedWinnerVerificationStatus, finalURL: URL? = nil, playlistText: String? = nil) {
            self.status = status
            self.finalURL = finalURL
            self.playlistText = playlistText
        }
    }

    struct CachedWinnerVerificationOutcome: Equatable, Sendable {
        let probeOutcome: LiveStreamFastProbeOutcome
        let usedCachedWinnerFastPath: Bool
        let cachedWinnerVerificationStatus: CachedWinnerVerificationStatus?
        let demotedCachedWinner: LiveStreamURLCandidate?
    }

    private static func probePrefixEvent(
        index: Int,
        candidate: LiveStreamURLCandidate,
        headers: [String: String],
        session: URLSession,
        requestTimeout: TimeInterval
    ) async -> RaceEvent {
        let host = candidate.normalizedStartupHost ?? "-"
        let request = makePrefixProbeRequest(
            url: candidate.url, headers: headers, requestTimeout: requestTimeout)
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                bytes.task.cancel()
                return .probeFailure(index: index)
            }
            var prefix = Data()
            prefix.reserveCapacity(prefixProbeByteLimit)
            for try await byte in bytes {
                if Task.isCancelled {
                    bytes.task.cancel()
                    return .probeCancelled(index: index)
                }
                prefix.append(byte)
                if prefix.count >= prefixProbeByteLimit
                    || (prefix.count >= 7 && isValidHLSPlaylistData(prefix))
                {
                    bytes.task.cancel()
                    break
                }
            }
            guard isValidHLSPlaylistData(prefix) else {
                return .probeFailure(index: index)
            }
            return .probeSuccess(index: index, host: host)
        } catch {
            if Task.isCancelled || error is CancellationError
                || (error as? URLError)?.code == .cancelled
            {
                return .probeCancelled(index: index)
            }
            return .probeFailure(index: index)
        }
    }

    private static func probeFullPlaylistEvent(
        index: Int,
        candidate: LiveStreamURLCandidate,
        headers: [String: String],
        session: URLSession,
        requestTimeout: TimeInterval
    ) async -> RaceEvent {
        let host = candidate.normalizedStartupHost ?? "-"
        var request = URLRequest(url: candidate.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: requestTimeout)
        request.httpMethod = "GET"
        request.networkServiceType = .responsiveData
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        let maxPlaylistBytes = 256 * 1024
        let disallowedMediaTypes = ["video/x-flv", "video/mp2t", "video/mp4", "application/octet-stream"]
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  http.expectedContentLength <= Int64(maxPlaylistBytes)
            else {
                bytes.task.cancel()
                return .probeFailure(index: index)
            }
            let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
            if disallowedMediaTypes.contains(where: { contentType.contains($0) }) {
                bytes.task.cancel()
                return .probeFailure(index: index)
            }
            var buffer = Data()
            if http.expectedContentLength > 0 {
                buffer.reserveCapacity(min(Int(http.expectedContentLength), maxPlaylistBytes))
            }
            var didVerifyPrefix = false
            for try await byte in bytes {
                if Task.isCancelled {
                    bytes.task.cancel()
                    return .probeCancelled(index: index)
                }
                buffer.append(byte)
                if buffer.count > maxPlaylistBytes {
                    bytes.task.cancel()
                    return .probeFailure(index: index)
                }
                if !didVerifyPrefix && buffer.count >= prefixProbeByteLimit {
                    guard isValidHLSPlaylistData(buffer) else {
                        bytes.task.cancel()
                        return .probeFailure(index: index)
                    }
                    didVerifyPrefix = true
                }
            }
            if Task.isCancelled { return .probeCancelled(index: index) }
            guard isValidHLSPlaylistData(buffer),
                  let playlistText = String(data: buffer, encoding: .utf8) ?? String(data: buffer, encoding: .ascii),
                  playlistText.contains("#EXTM3U")
            else { return .probeFailure(index: index) }
            return .probeSuccess(
                index: index, host: host, finalURL: http.url ?? candidate.url, playlistText: playlistText)
        } catch {
            if Task.isCancelled || error is CancellationError
                || (error as? URLError)?.code == .cancelled
            {
                return .probeCancelled(index: index)
            }
            return .probeFailure(index: index)
        }
    }

    static func verifyCandidatePrefix(
        _ candidate: LiveStreamURLCandidate,
        headers: [String: String],
        session: URLSession,
        budgetNanoseconds: UInt64 = LivePlaybackPolicy.cachedWinnerVerificationBudgetNanoseconds,
        requestTimeout: TimeInterval = LivePlaybackPolicy.cachedWinnerVerificationTimeoutSeconds
    ) async -> CachedWinnerVerificationStatus {
        let coordinator = ProbeRaceCoordinator(probeCount: 1)
        let race = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                coordinator.install(continuation)
                let task = Task.detached(priority: .userInitiated) {
                    let event = await probePrefixEvent(
                        index: 0, candidate: candidate, headers: headers,
                        session: session, requestTimeout: requestTimeout)
                    coordinator.record(event)
                }
                coordinator.register(task)
                let budgetTask = Task.detached(priority: .userInitiated) {
                    do {
                        try await Task.sleep(nanoseconds: budgetNanoseconds)
                        coordinator.record(.budgetExpired)
                    } catch {}
                }
                coordinator.register(budgetTask)
            }
        } onCancel: {
            coordinator.cancelAll()
        }
        if race.winnerIndex == 0 { return .healthy }
        if race.failedIndices.contains(0) { return .failed }
        return .timedOut
    }

    static func selectFastestCandidates(
        _ candidates: [LiveStreamURLCandidate],
        headers: [String: String],
        session: URLSession,
        budgetNanoseconds: UInt64 = LivePlaybackPolicy.fastProbeBudgetNanoseconds,
        requestTimeout: TimeInterval = LivePlaybackPolicy.fastProbeRequestTimeoutSeconds
    ) async -> LiveStreamFastProbeOutcome {
        let indices = candidateIndicesToProbe(in: candidates)
        guard indices.count >= 2 else {
            return LiveStreamFastProbeOutcome(
                candidates: candidates, winnerHost: nil, probedCount: 0, elapsedMilliseconds: 0, failedCandidates: [])
        }
        let startedAt = CACurrentMediaTime()
        let coordinator = ProbeRaceCoordinator(probeCount: indices.count)
        let race = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                coordinator.install(continuation)
                for index in indices {
                    let candidate = candidates[index]
                    let task = Task.detached(priority: .userInitiated) {
                        let event = await probeFullPlaylistEvent(
                            index: index, candidate: candidate, headers: headers,
                            session: session, requestTimeout: requestTimeout)
                        coordinator.record(event)
                    }
                    coordinator.register(task)
                }
                let budgetTask = Task.detached(priority: .userInitiated) {
                    do {
                        try await Task.sleep(nanoseconds: budgetNanoseconds)
                        coordinator.record(.budgetExpired)
                    } catch {}
                }
                coordinator.register(budgetTask)
            }
        } onCancel: {
            coordinator.cancelAll()
        }

        let warmPlaylist: LiveHLSWarmPlaylist?
        if let winnerIndex = race.winnerIndex,
           let finalURL = race.winnerFinalURL,
           let playlistText = race.winnerPlaylistText
        {
            warmPlaylist = LiveHLSWarmPlaylist(
                requestedURL: candidates[winnerIndex].url,
                finalURL: finalURL,
                playlistText: playlistText,
                fetchedAt: CACurrentMediaTime())
        } else {
            warmPlaylist = nil
        }

        let elapsedMs = max(0, Int(PlayerMetricsLog.elapsedMilliseconds(since: startedAt).rounded()))
        let reordered = reorder(candidates, probedIndices: indices, winnerIndex: race.winnerIndex, failedIndices: race.failedIndices)
        let winnerHost = race.winnerIndex.flatMap { candidates[$0].normalizedStartupHost }
        let failedCandidates = indices.filter { race.failedIndices.contains($0) }.map { candidates[$0] }
        return LiveStreamFastProbeOutcome(
            candidates: reordered, winnerHost: winnerHost, probedCount: indices.count,
            elapsedMilliseconds: elapsedMs, failedCandidates: failedCandidates,
            winnerPlaylist: warmPlaylist)
    }

    static func verifyCandidatePlaylist(
        _ candidate: LiveStreamURLCandidate,
        headers: [String: String],
        session: URLSession,
        budgetNanoseconds: UInt64 = LivePlaybackPolicy.cachedWinnerVerificationBudgetNanoseconds,
        requestTimeout: TimeInterval = LivePlaybackPolicy.cachedWinnerVerificationTimeoutSeconds
    ) async -> CachedWinnerVerificationResult {
        let coordinator = ProbeRaceCoordinator(probeCount: 1)
        let race = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                coordinator.install(continuation)
                let task = Task.detached(priority: .userInitiated) {
                    let event = await probeFullPlaylistEvent(
                        index: 0, candidate: candidate, headers: headers,
                        session: session, requestTimeout: requestTimeout)
                    coordinator.record(event)
                }
                coordinator.register(task)
                let budgetTask = Task.detached(priority: .userInitiated) {
                    do {
                        try await Task.sleep(nanoseconds: budgetNanoseconds)
                        coordinator.record(.budgetExpired)
                    } catch {}
                }
                coordinator.register(budgetTask)
            }
        } onCancel: {
            coordinator.cancelAll()
        }
        if race.winnerIndex == 0 {
            return CachedWinnerVerificationResult(
                status: .healthy, finalURL: race.winnerFinalURL, playlistText: race.winnerPlaylistText)
        }
        if race.failedIndices.contains(0) {
            return CachedWinnerVerificationResult(status: .failed)
        }
        return CachedWinnerVerificationResult(status: .timedOut)
    }

    static func resolveWithCachedWinnerVerification(
        _ candidates: [LiveStreamURLCandidate],
        healthMemory: LiveStreamStartupHealthMemory = .shared,
        verificationBudgetNanoseconds: UInt64 = LivePlaybackPolicy.cachedWinnerVerificationBudgetNanoseconds,
        verifyCandidate: @escaping @Sendable (LiveStreamURLCandidate, UInt64) async -> CachedWinnerVerificationStatus,
        raceCandidates: @escaping @Sendable ([LiveStreamURLCandidate]) async -> LiveStreamFastProbeOutcome
    ) async -> CachedWinnerVerificationOutcome {
        await resolveWithCachedWinnerVerification(
            candidates,
            healthMemory: healthMemory,
            verificationBudgetNanoseconds: verificationBudgetNanoseconds,
            verifyCandidateResult: { candidate, budget in
                CachedWinnerVerificationResult(status: await verifyCandidate(candidate, budget))
            },
            raceCandidates: raceCandidates)
    }

    static func resolveWithCachedWinnerVerification(
        _ candidates: [LiveStreamURLCandidate],
        healthMemory: LiveStreamStartupHealthMemory = .shared,
        verificationBudgetNanoseconds: UInt64 = LivePlaybackPolicy.cachedWinnerVerificationBudgetNanoseconds,
        verifyCandidateResult: @escaping @Sendable (LiveStreamURLCandidate, UInt64) async -> CachedWinnerVerificationResult,
        raceCandidates: @escaping @Sendable ([LiveStreamURLCandidate]) async -> LiveStreamFastProbeOutcome
    ) async -> CachedWinnerVerificationOutcome {
        let startedAt = CACurrentMediaTime()
        let expectedEpoch = healthMemory.currentNetworkEpoch
        func inconclusive(_ count: Int) -> CachedWinnerVerificationOutcome {
            let elapsed = max(0, Int(PlayerMetricsLog.elapsedMilliseconds(since: startedAt).rounded()))
            return CachedWinnerVerificationOutcome(probeOutcome: LiveStreamFastProbeOutcome(
                candidates: candidates, winnerHost: nil, probedCount: count, elapsedMilliseconds: elapsed,
                failedCandidates: []), usedCachedWinnerFastPath: false, cachedWinnerVerificationStatus: nil,
                demotedCachedWinner: nil)
        }
        guard let preferred = candidates.first,
              LiveRoomPreloadCenter.canBypassBlockingProbe(for: candidates, healthMemory: healthMemory)
        else {
            let outcome = await raceCandidates(candidates)
            guard !Task.isCancelled, healthMemory.currentNetworkEpoch == expectedEpoch else {
                return inconclusive(outcome.probedCount)
            }
            applyProbeOutcome(outcome, to: healthMemory, expectedEpoch: expectedEpoch)
            return CachedWinnerVerificationOutcome(
                probeOutcome: outcome,
                usedCachedWinnerFastPath: false,
                cachedWinnerVerificationStatus: nil,
                demotedCachedWinner: nil)
        }

        let verificationResult = await verifyCandidateResult(preferred, verificationBudgetNanoseconds)
        let verificationStatus = verificationResult.status
        guard !Task.isCancelled, healthMemory.currentNetworkEpoch == expectedEpoch else {
            return inconclusive(1)
        }

        if verificationStatus == .healthy {
            let elapsedMs = max(0, Int(PlayerMetricsLog.elapsedMilliseconds(since: startedAt).rounded()))
            healthMemory.recordProbeSuccess(for: preferred, expectedEpoch: expectedEpoch)
            let warmPlaylist: LiveHLSWarmPlaylist?
            if let finalURL = verificationResult.finalURL,
               let playlistText = verificationResult.playlistText
            {
                warmPlaylist = LiveHLSWarmPlaylist(
                    requestedURL: preferred.url,
                    finalURL: finalURL,
                    playlistText: playlistText,
                    fetchedAt: CACurrentMediaTime())
            } else {
                warmPlaylist = nil
            }
            let outcome = LiveStreamFastProbeOutcome(
                candidates: candidates,
                winnerHost: preferred.normalizedStartupHost,
                probedCount: 1,
                elapsedMilliseconds: elapsedMs,
                failedCandidates: [],
                winnerPlaylist: warmPlaylist)
            return CachedWinnerVerificationOutcome(
                probeOutcome: outcome,
                usedCachedWinnerFastPath: true,
                cachedWinnerVerificationStatus: .healthy,
                demotedCachedWinner: nil)
        }

        // Cached winner failed or exceeded the short verification budget: demote it immediately
        // and probe the remaining candidates without blindly returning the degraded route.
        if verificationStatus == .failed {
            healthMemory.recordStartupFailure(for: preferred, expectedEpoch: expectedEpoch)
        } else {
            healthMemory.clearProbeSuccess(for: preferred, expectedEpoch: expectedEpoch)
        }
        let remaining = Array(candidates.dropFirst())
        let fallbackOutcome = await raceCandidates(remaining)
        guard !Task.isCancelled, healthMemory.currentNetworkEpoch == expectedEpoch else {
            return inconclusive(1 + fallbackOutcome.probedCount)
        }
        applyProbeOutcome(fallbackOutcome, to: healthMemory, expectedEpoch: expectedEpoch)

        let profile = LiveStreamStartupProfile(preferred)
        var finalCandidates = fallbackOutcome.candidates
        if let lastSameProfileIndex = finalCandidates.lastIndex(where: {
            $0.isLikelyHLS && LiveStreamStartupProfile($0) == profile
        }) {
            finalCandidates.insert(preferred, at: lastSameProfileIndex + 1)
        } else {
            finalCandidates.append(preferred)
        }

        let totalElapsedMs = max(0, Int(PlayerMetricsLog.elapsedMilliseconds(since: startedAt).rounded()))
        let combinedOutcome = LiveStreamFastProbeOutcome(
            candidates: finalCandidates,
            winnerHost: fallbackOutcome.winnerHost,
            probedCount: 1 + fallbackOutcome.probedCount,
            elapsedMilliseconds: totalElapsedMs,
            failedCandidates: (verificationStatus == .failed ? [preferred] : []) + fallbackOutcome.failedCandidates,
            winnerPlaylist: fallbackOutcome.winnerPlaylist)
        return CachedWinnerVerificationOutcome(
            probeOutcome: combinedOutcome,
            usedCachedWinnerFastPath: false,
            cachedWinnerVerificationStatus: verificationStatus,
            demotedCachedWinner: preferred)
    }

    static func selectCandidatesWithCachedWinnerVerification(
        _ candidates: [LiveStreamURLCandidate],
        headers: [String: String],
        session: URLSession,
        healthMemory: LiveStreamStartupHealthMemory = .shared,
        verificationBudgetNanoseconds: UInt64 = LivePlaybackPolicy.cachedWinnerVerificationBudgetNanoseconds,
        verificationRequestTimeout: TimeInterval = LivePlaybackPolicy.cachedWinnerVerificationTimeoutSeconds,
        fallbackBudgetNanoseconds: UInt64 = LivePlaybackPolicy.fastProbeBudgetNanoseconds,
        fallbackRequestTimeout: TimeInterval = LivePlaybackPolicy.fastProbeRequestTimeoutSeconds
    ) async -> CachedWinnerVerificationOutcome {
        let preferredProfile = candidates.first.map(LiveStreamStartupProfile.init)
        return await resolveWithCachedWinnerVerification(
            candidates,
            healthMemory: healthMemory,
            verificationBudgetNanoseconds: verificationBudgetNanoseconds,
            verifyCandidateResult: { candidate, budget in
                await verifyCandidatePlaylist(
                    candidate, headers: headers, session: session,
                    budgetNanoseconds: budget, requestTimeout: verificationRequestTimeout)
            },
            raceCandidates: { pool in
                let indices = candidateIndicesToProbe(in: pool)
                if indices.count >= 2 {
                    return await selectFastestCandidates(
                        pool, headers: headers, session: session,
                        budgetNanoseconds: fallbackBudgetNanoseconds, requestTimeout: fallbackRequestTimeout)
                }
                if let preferredProfile,
                   let singleIndex = pool.firstIndex(where: {
                       $0.isLikelyHLS && LiveStreamStartupProfile($0) == preferredProfile
                           && $0.normalizedStartupHost != nil
                   })
                {
                    let singleStartedAt = CACurrentMediaTime()
                    let verification = await verifyCandidatePlaylist(
                        pool[singleIndex], headers: headers, session: session,
                        budgetNanoseconds: fallbackBudgetNanoseconds, requestTimeout: fallbackRequestTimeout)
                    let elapsedMs = max(0, Int(PlayerMetricsLog.elapsedMilliseconds(since: singleStartedAt).rounded()))
                    switch verification.status {
                    case .healthy:
                        let warmPlaylist: LiveHLSWarmPlaylist?
                        if let finalURL = verification.finalURL,
                           let playlistText = verification.playlistText
                        {
                            warmPlaylist = LiveHLSWarmPlaylist(
                                requestedURL: pool[singleIndex].url,
                                finalURL: finalURL,
                                playlistText: playlistText,
                                fetchedAt: CACurrentMediaTime())
                        } else {
                            warmPlaylist = nil
                        }
                        return LiveStreamFastProbeOutcome(
                            candidates: pool, winnerHost: pool[singleIndex].normalizedStartupHost,
                            probedCount: 1, elapsedMilliseconds: elapsedMs, failedCandidates: [],
                            winnerPlaylist: warmPlaylist)
                    case .failed:
                        return LiveStreamFastProbeOutcome(
                            candidates: pool, winnerHost: nil, probedCount: 1,
                            elapsedMilliseconds: elapsedMs, failedCandidates: [pool[singleIndex]])
                    case .timedOut:
                        return LiveStreamFastProbeOutcome(
                            candidates: pool, winnerHost: nil, probedCount: 1,
                            elapsedMilliseconds: elapsedMs, failedCandidates: [])
                    }
                }
                return LiveStreamFastProbeOutcome(
                    candidates: pool, winnerHost: nil, probedCount: 0, elapsedMilliseconds: 0, failedCandidates: [])
            })
    }

    static func applyProbeOutcome(
        _ probeOutcome: LiveStreamFastProbeOutcome,
        to healthMemory: LiveStreamStartupHealthMemory, expectedEpoch: LiveStreamNetworkEpoch? = nil
    ) {
        for failed in probeOutcome.failedCandidates {
            healthMemory.recordStartupFailure(for: failed, expectedEpoch: expectedEpoch)
        }
        if let winnerHost = probeOutcome.winnerHost,
           let winner = probeOutcome.candidates.first(where: { $0.normalizedStartupHost == winnerHost })
        {
            healthMemory.recordProbeSuccess(for: winner, expectedEpoch: expectedEpoch)
        }
    }

    static func reorder(
        _ candidates: [LiveStreamURLCandidate],
        probedIndices: [Int],
        winnerIndex: Int?,
        failedIndices: Set<Int>
    ) -> [LiveStreamURLCandidate] {
        guard !probedIndices.isEmpty else { return candidates }
        var ordered = candidates
        var prioritized: [LiveStreamURLCandidate] = []
        if let winnerIndex, probedIndices.contains(winnerIndex) {
            prioritized.append(candidates[winnerIndex])
        }
        for index in probedIndices where index != winnerIndex && !failedIndices.contains(index) {
            prioritized.append(candidates[index])
        }
        for index in probedIndices where index != winnerIndex && failedIndices.contains(index) {
            prioritized.append(candidates[index])
        }
        for (slot, candidate) in zip(probedIndices, prioritized) {
            ordered[slot] = candidate
        }
        return ordered
    }
}

struct PreloadedLiveStreamResult {
    let candidates: [LiveStreamURLCandidate]
    let playableQualities: [LiveStreamQuality]
    let headers: [String: String]
    let probedWinnerHost: String?
    let probedCount: Int
    let probeElapsedMilliseconds: Int
    var warmStartup: LiveHLSWarmStartupPayload? = nil
}

@MainActor final class LiveRoomPreloadCenter {
    static let shared = LiveRoomPreloadCenter()
    private struct Key: Hashable, Sendable {
        let roomID: Int
        let quality: Int?
        let apiID: ObjectIdentifier
        let scope: AccountScope
    }
    private struct AccountScope: Hashable, Sendable {
        let guestModeEnabled:Bool
        let currentUserMID:Int?
        let isLoggedIn:Bool
        let credentialVersion:Int
        let accountConfigurationVersion:Int
        // Changes on every guest (and incognito) toggle; protects ABA when the
        // final Boolean returns to its original value between async captures.
        let privacyGeneration:Int
        let isPurposeEnabled:Bool
    }
    private func key(roomID:Int,quality:Int?,api:BiliAPIClient)->Key {
        let snapshot=api.requestSnapshot()
        return Key(roomID:roomID,quality:quality,apiID:ObjectIdentifier(api),scope:.init(
            guestModeEnabled:snapshot.guestModeEnabled,currentUserMID:snapshot.currentUserMID,
            isLoggedIn:snapshot.isLoggedIn,credentialVersion:snapshot.playbackCredentialVersion,
            accountConfigurationVersion:api.sessionStore.accountConfigurationVersion,
            privacyGeneration:api.libraryStore.threadSafeRequestSettings().cloudHistoryPrivacyGeneration,
            isPurposeEnabled:snapshot.isAccountPurposeEnabled))
    }
    private func retireChangedAccountScope(_ key:Key) {
        for stale in entries.keys.filter({$0.apiID==key.apiID && $0.scope != key.scope}) {
            if let entry=entries.removeValue(forKey:stale) { discardEntry(entry) }
        }
        for stale in demands.keys.filter({$0.apiID==key.apiID && $0.scope != key.scope}) {
            if let flight=demands.removeValue(forKey:stale),!flight.hasDeliveredResult { discardEntry(flight.entry) }
        }
    }
    private struct Entry {
        let startedAt: Date
        let task: Task<PreloadedLiveStreamResult, Error>
    }
    @MainActor private final class DemandFlight {
        let entry: Entry
        var waiters=Set<UUID>()
        // The warm startup store is consumable; only one owner receives it.
        var hasDeliveredWarmStartup=false
        var hasDeliveredResult=false
        init(_ entry:Entry) { self.entry=entry }
    }
    private var entries: [Key: Entry] = [:]
    private var demands: [Key: DemandFlight] = [:]
    private let maxEntries = 6
    // A stale live card may survive the end of a broadcast. Reopening it must
    // not launch prefetch again before a new authoritative status check.
    private var recentlyOffline: [Int:Date] = [:]
    func remembersOffline(roomID: Int, now: Date = Date()) -> Bool {
        recentlyOffline[roomID].map { now.timeIntervalSince($0) < 30 } ?? false
    }
    func observeAvailability(_ availability: LiveRoomStartupAvailability, roomID: Int, now: Date = Date()) {
        guard roomID > 0, availability != .unknown else { return }
        if availability == .offline {
            recentlyOffline=recentlyOffline.filter { now.timeIntervalSince($0.value)<30 }
            recentlyOffline[roomID]=now
            while recentlyOffline.count>16 {
                guard let oldest=recentlyOffline.min(by:{$0.value<$1.value})?.key else { break }
                recentlyOffline[oldest]=nil
            }
            invalidate(roomID:roomID,includesActiveDemand:true)
        } else { recentlyOffline[roomID]=nil }
    }
    func beginPreload(roomID: Int, quality: Int?, api: BiliAPIClient) {
        guard roomID > 0,!remembersOffline(roomID:roomID) else { return }
        let now = Date()
        purgeExpired(now: now)
        let key = self.key(roomID:roomID,quality:quality,api:api)
        retireChangedAccountScope(key)
        guard demands[key]==nil else { return }
        if let existing = entries[key], now.timeIntervalSince(existing.startedAt) < LivePlaybackPolicy.preloadCacheLifetimeSeconds {
            return
        }
        let task = makeFetchAndProbeTask(roomID:roomID,quality:quality,api:api,expected:key)
        entries[key] = Entry(startedAt: now, task: task)
        trimOverflow()
    }

    func claimOrFetch(
        roomID: Int, quality: Int?, api: BiliAPIClient, ignoreCache: Bool = false
    ) async throws -> PreloadedLiveStreamResult {
        try Task.checkCancellation()
        guard !remembersOffline(roomID:roomID) else { throw BiliAPIError.emptyPlayURL }
        let now=Date()
        purgeExpired(now:now)
        let key=self.key(roomID:roomID,quality:quality,api:api)
        retireChangedAccountScope(key)
        let flight:DemandFlight
        if let existing=demands[key] { flight=existing }
        else {
            let pending=entries.removeValue(forKey:key)
            let task:Task<PreloadedLiveStreamResult,Error>
            if ignoreCache {
                if let pending { discardEntry(pending) }
                task=makeFetchAndProbeTask(roomID:roomID,quality:quality,api:api,expected:key)
            } else if let pending, now.timeIntervalSince(pending.startedAt)<LivePlaybackPolicy.preloadCacheLifetimeSeconds {
                // Preserve existing stale speculative-result fallback, but make it
                // one shared flight rather than restarting for every consumer.
                task=Task { @MainActor [self] in
                    do {
                        let result=try await withTaskCancellationHandler {
                            try await pending.task.value
                        } onCancel:{ pending.task.cancel() }
                        try Task.checkCancellation()
                        if !result.candidates.isEmpty { return result }
                    } catch {
                        if Task.isCancelled {
                            discardEntry(pending)
                            throw CancellationError()
                        }
                        if !(error is CancellationError), now.timeIntervalSince(pending.startedAt)<2.5 { throw error }
                    }
                    try Task.checkCancellation()
                    let fresh=makeFetchAndProbeTask(roomID:roomID,quality:quality,api:api,expected:key)
                    return try await withTaskCancellationHandler {
                        try await fresh.value
                    } onCancel:{ fresh.cancel() }
                }
            } else {
                if let pending { discardEntry(pending) }
                task=makeFetchAndProbeTask(roomID:roomID,quality:quality,api:api,expected:key)
            }
            flight=DemandFlight(Entry(startedAt:now,task:task))
            demands[key]=flight
        }
        let waiter=UUID()
        flight.waiters.insert(waiter)
        defer { releaseDemand(key:key,flight:flight,waiter:waiter) }
        let task=flight.entry.task
        var result=try await withTaskCancellationHandler {
            try await task.value
        } onCancel:{
            Task { @MainActor [weak self] in
                guard let self,let active=self.demands[key],active === flight else { return }
                self.releaseDemand(key:key,flight:active,waiter:waiter)
            }
        }
        try Task.checkCancellation()
        guard demands[key] === flight,flight.waiters.contains(waiter),
            !remembersOffline(roomID:roomID),
            key==self.key(roomID:roomID,quality:quality,api:api) else {
            throw CancellationError()
        }
        flight.hasDeliveredResult=true
        if flight.hasDeliveredWarmStartup { result.warmStartup=nil }
        else if result.warmStartup != nil { flight.hasDeliveredWarmStartup=true }
        return result
    }
    private func releaseDemand(key:Key,flight:DemandFlight,waiter:UUID) {
        guard demands[key] === flight,flight.waiters.remove(waiter) != nil,flight.waiters.isEmpty else { return }
        demands[key]=nil
        if !flight.hasDeliveredResult { discardEntry(flight.entry) }
    }

    // Manual restart discards speculative cache, not another same-scope live
    // demand. Authoritative offline status cancels both prefetch and all
    // in-flight demand owners and fences late results.
    func invalidate(roomID: Int, includesActiveDemand:Bool = false) {
        let matchingKeys = entries.keys.filter { $0.roomID == roomID }
        for key in matchingKeys {
            if let removed = entries.removeValue(forKey: key) { discardEntry(removed) }
        }
        if includesActiveDemand {
            for key in demands.keys.filter({$0.roomID==roomID}) {
                if let removed=demands.removeValue(forKey:key),!removed.hasDeliveredResult { discardEntry(removed.entry) }
            }
        }
    }

    func reset() {
        for entry in entries.values { discardEntry(entry) }
        entries.removeAll()
        for flight in demands.values where !flight.hasDeliveredResult { discardEntry(flight.entry) }
        demands.removeAll()
    }

    nonisolated static func canBypassBlockingProbe(
        for candidates: [LiveStreamURLCandidate],
        healthMemory: LiveStreamStartupHealthMemory = .shared
    ) -> Bool {
        guard let preferred = candidates.first, preferred.isLikelyHLS else { return false }
        return healthMemory.isRecentlyHealthy(for: preferred)
    }

    nonisolated private static func resolveStreamingSession(for api: BiliAPIClient) -> URLSession {
        let apiSession = api.transportSession()
        let apiProtocols = (apiSession.configuration.protocolClasses ?? []).map { ObjectIdentifier($0) }
        let defaultProtocols = (URLSessionConfiguration.default.protocolClasses ?? []).map { ObjectIdentifier($0) }
        let ephemeralProtocols = (URLSessionConfiguration.ephemeral.protocolClasses ?? []).map { ObjectIdentifier($0) }
        if apiProtocols != defaultProtocols && apiProtocols != ephemeralProtocols {
            return apiSession
        }
        return URLSessionLiveHLSFetcher.shared.underlyingSession
    }

    private func discardEntry(_ entry: Entry) {
        let task = entry.task
        task.cancel()
        Task.detached(priority: .utility) {
            if let result = try? await task.value {
                await result.warmStartup?.prefetchStore.invalidateAll()
            }
        }
    }

    private func makeFetchAndProbeTask(
        roomID: Int, quality: Int?, api: BiliAPIClient, expected:Key
    ) -> Task<PreloadedLiveStreamResult, Error> {
        let streamingSession = Self.resolveStreamingSession(for: api)
        return Task(priority: .userInitiated) { [self,api,streamingSession] in
            try Task.checkCancellation()
            guard expected==self.key(roomID:roomID,quality:quality,api:api) else { throw CancellationError() }
            async let streamResultTask = api.fetchLiveStreamInfo(roomID: roomID, quality: quality)
            async let streamHTTPHeadersTask = api.livePlaybackHTTPHeaders(roomID: roomID)
            let (streamResult, headers) = try await (streamResultTask, streamHTTPHeadersTask)
            try Task.checkCancellation()
            guard expected==self.key(roomID:roomID,quality:quality,api:api) else { throw CancellationError() }
            let healthOrdered = LiveStreamStartupHealthMemory.shared.orderedStartupCandidates(streamResult.candidates)
            guard !healthOrdered.isEmpty else {
                return PreloadedLiveStreamResult(
                    candidates: [], playableQualities: streamResult.playableQualities, headers: headers,
                    probedWinnerHost: nil, probedCount: 0, probeElapsedMilliseconds: 0)
            }
            let resolution = await LiveStreamCandidateFastProber.selectCandidatesWithCachedWinnerVerification(
                healthOrdered, headers: headers, session: streamingSession, healthMemory: .shared)
            try Task.checkCancellation()
            let probeOutcome = resolution.probeOutcome
            guard expected==self.key(roomID:roomID,quality:quality,api:api) else { throw CancellationError() }

            var warmStartup: LiveHLSWarmStartupPayload?
            if let winnerPlaylist = probeOutcome.winnerPlaylist,
                let firstCandidate = probeOutcome.candidates.first,
                firstCandidate.url == winnerPlaylist.requestedURL,
                LiveHLSLocalPrefetchPolicy.shouldUsePrefetchProxy(
                    url: firstCandidate.url, isLiveStream: true, isLiveHLS: firstCandidate.isLikelyHLS,
                    formatName: firstCandidate.formatName, environment: .current)
            {
                let prefetchStore = LiveHLSSegmentPrefetchStore()
                let rewritten = LiveHLSManifestRewriter.rewrite(
                    playlistText: winnerPlaylist.playlistText,
                    resolvedPlaylistURL: winnerPlaylist.finalURL,
                    maxPrefetchMediaSegments: LiveHLSLocalPrefetchPolicy.startupPrefetchMediaSegments,
                    registerPlaylist: { $0.absoluteString },
                    registerResource: { url, _ in url.absoluteString })
                if rewritten.isFMP4MediaPlaylist && !rewritten.prefetchTargets.isEmpty {
                    let fetcher = URLSessionLiveHLSFetcher(session: streamingSession, ownsSession: false)
                    for target in rewritten.prefetchTargets {
                        let targetURL = target.url
                        let isInit = target.isInit
                        await prefetchStore.schedulePrefetch(url: targetURL, isInit: isInit) {
                            let res = try await fetcher.fetch(url: targetURL, headers: headers, timeout: 5.0)
                            guard (200...299).contains(res.statusCode), !res.data.isEmpty else {
                                throw URLError(.badServerResponse)
                            }
                            return (
                                res.data,
                                LiveHLSLocalPrefetchProxy.resolvedSegmentContentType(
                                    url: targetURL, headerType: res.contentType)
                            )
                        }
                    }
                }
                warmStartup = LiveHLSWarmStartupPayload(playlist: winnerPlaylist, prefetchStore: prefetchStore)
            }
            guard !Task.isCancelled,expected==self.key(roomID:roomID,quality:quality,api:api) else {
                await warmStartup?.prefetchStore.invalidateAll()
                throw CancellationError()
            }
            return PreloadedLiveStreamResult(
                candidates: probeOutcome.candidates,
                playableQualities: streamResult.playableQualities,
                headers: headers,
                probedWinnerHost: probeOutcome.winnerHost,
                probedCount: probeOutcome.probedCount,
                probeElapsedMilliseconds: probeOutcome.elapsedMilliseconds,
                warmStartup: warmStartup)
        }
    }

    private func purgeExpired(now: Date) {
        let expiredKeys = entries.compactMap { key, entry in
            now.timeIntervalSince(entry.startedAt) >= LivePlaybackPolicy.preloadCacheLifetimeSeconds ? key : nil
        }
        for key in expiredKeys {
            if let removed = entries.removeValue(forKey: key) {
                discardEntry(removed)
            }
        }
    }

    private func trimOverflow() {
        guard entries.count > maxEntries else { return }
        let sortedKeys = entries.sorted { $0.value.startedAt < $1.value.startedAt }.map(\.key)
        for key in sortedKeys.prefix(entries.count - maxEntries) {
            if let removed = entries.removeValue(forKey: key) {
                discardEntry(removed)
            }
        }
    }
}
