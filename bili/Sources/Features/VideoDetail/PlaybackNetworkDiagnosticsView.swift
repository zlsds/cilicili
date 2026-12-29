import Combine
import Foundation
import SwiftUI
import UIKit

struct VideoDetailNetworkDiagnosticsButton: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Label("网络诊断", systemImage: "waveform.path.ecg.rectangle").font(.caption.weight(.semibold)).frame(
                maxWidth: .infinity)
        }.buttonStyle(.bordered).controlSize(.regular).accessibilityLabel("打开网络诊断")
    }
}

struct VideoDetailNetworkDiagnosticsRenderSnapshot: Equatable {
    var videoTitle = ""
    var metricsID = ""
    var selectedCID: Int?
    var startupDiagnosticsOwnerID: UUID?
    var startupTapID: UUID?
    var legacySessionBoundCID: Int?
    var legacySessionMatchesCurrentLaunch = false
    var routeOpenedAt: Date?
    var selectedPlayVariant: PlayVariant?
    var playerViewModel: PlayerStateViewModel?
    var detailLoadElapsedMilliseconds, playURLElapsedMilliseconds, relatedElapsedMilliseconds: Int?
    var lastPlayURLSource: String?
    var resumeDiagnostics = PlaybackResumeDiagnostics.none
    var playbackFallbackMessage: String?
    init() {}
    init(viewModel: VideoDetailViewModel) {
        videoTitle = viewModel.detail.title
        metricsID = viewModel.detail.bvid
        selectedCID = viewModel.selectedCID
        startupDiagnosticsOwnerID = viewModel.startupDiagnosticsOwnerID
        startupTapID = viewModel.activeDiagnosticsTapID
        legacySessionBoundCID = viewModel.legacySessionBoundCID
        legacySessionMatchesCurrentLaunch = !viewModel.hasSwitchedCIDFromInitialLaunch
            && viewModel.activeDiagnosticsTapID != nil
            && (viewModel.selectedCID ?? 0) > 0
            && viewModel.legacySessionBoundCID == viewModel.selectedCID
        routeOpenedAt = viewModel.routeOpenedAt
        selectedPlayVariant = viewModel.selectedPlayVariant
        playerViewModel = viewModel.stablePlayerViewModel
        detailLoadElapsedMilliseconds = viewModel.detailLoadElapsedMilliseconds
        playURLElapsedMilliseconds = viewModel.playURLElapsedMilliseconds
        relatedElapsedMilliseconds = viewModel.relatedElapsedMilliseconds
        lastPlayURLSource = viewModel.lastPlayURLSource
        resumeDiagnostics = viewModel.resumeDiagnostics
        playbackFallbackMessage = viewModel.playbackFallbackMessage
    }
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.videoTitle == rhs.videoTitle && lhs.metricsID == rhs.metricsID
            && lhs.selectedCID == rhs.selectedCID
            && lhs.startupDiagnosticsOwnerID == rhs.startupDiagnosticsOwnerID
            && lhs.startupTapID == rhs.startupTapID
            && lhs.legacySessionBoundCID == rhs.legacySessionBoundCID
            && lhs.legacySessionMatchesCurrentLaunch == rhs.legacySessionMatchesCurrentLaunch
            && lhs.routeOpenedAt == rhs.routeOpenedAt
            && lhs.selectedPlayVariant == rhs.selectedPlayVariant && lhs.playerViewModel === rhs.playerViewModel
            && lhs.detailLoadElapsedMilliseconds == rhs.detailLoadElapsedMilliseconds
            && lhs.playURLElapsedMilliseconds == rhs.playURLElapsedMilliseconds
            && lhs.relatedElapsedMilliseconds == rhs.relatedElapsedMilliseconds
            && lhs.lastPlayURLSource == rhs.lastPlayURLSource && lhs.resumeDiagnostics == rhs.resumeDiagnostics
            && lhs.playbackFallbackMessage == rhs.playbackFallbackMessage
    }
}

@MainActor final class VideoDetailNetworkDiagnosticsRenderStore: ObservableObject {
    @Published private var snapshot = VideoDetailNetworkDiagnosticsRenderSnapshot()
    var videoTitle: String { snapshot.videoTitle }
    var metricsID: String { snapshot.metricsID }
    var selectedCID: Int? { snapshot.selectedCID }
    var startupDiagnosticsOwnerID: UUID? { snapshot.startupDiagnosticsOwnerID }
    var startupTapID: UUID? { snapshot.startupTapID }
    var legacySessionBoundCID: Int? { snapshot.legacySessionBoundCID }
    var legacySessionMatchesCurrentLaunch: Bool { snapshot.legacySessionMatchesCurrentLaunch }
    var routeOpenedAt: Date? { snapshot.routeOpenedAt }
    var selectedPlayVariant: PlayVariant? { snapshot.selectedPlayVariant }
    var playerViewModel: PlayerStateViewModel? { snapshot.playerViewModel }
    var detailLoadElapsedMilliseconds: Int? { snapshot.detailLoadElapsedMilliseconds }
    var playURLElapsedMilliseconds: Int? { snapshot.playURLElapsedMilliseconds }
    var relatedElapsedMilliseconds: Int? { snapshot.relatedElapsedMilliseconds }
    var lastPlayURLSource: String? { snapshot.lastPlayURLSource }
    var resumeDiagnostics: PlaybackResumeDiagnostics { snapshot.resumeDiagnostics }
    var playbackFallbackMessage: String? { snapshot.playbackFallbackMessage }
    func update(_ next: VideoDetailNetworkDiagnosticsRenderSnapshot) { if next != snapshot { snapshot = next } }
}

enum PlaybackNetworkDiagnosticFormat {
    private static let sourceTitles: [String: String] = [
        "playableCache": "可播放缓存", "playableCachePreferredMiss": "可播放缓存，画质待刷新",
        "playableCacheTargetMiss": "可播放缓存，目标画质待刷新", "playableCacheStaleWhileRefresh": "可播放缓存，后台刷新", "cache": "缓存",
        "cachePreferredMiss": "缓存，画质待刷新", "cacheTargetMiss": "缓存，目标画质待刷新", "pendingCache": "预加载结果",
        "pendingCachePreferredMiss": "预加载结果，画质待刷新", "pendingCacheTargetMiss": "预加载结果，目标画质待刷新",
        "pendingCacheStaleWhileRefresh": "预加载结果，后台刷新", "detailWarmCache": "详情预热缓存", "network": "网络请求",
        "playableCacheFallbackAfterNetworkFailure": "可播放缓存降级", "cacheFallbackAfterNetworkFailure": "缓存降级",
        "pendingCacheFallbackAfterNetworkFailure": "预加载缓存降级", "stalePlayableCacheAfterNetworkFailure": "过期可播放缓存降级",
        "memoryPlayableCacheAfterNetworkFailure": "内存可播放缓存降级", "startupRecovery": "启动取流恢复", "networkRecovery": "完整取流恢复",
        "networkOrCache": "网络/缓存",
    ]
    private static let stateTitles: [String: String] = [
        "hit": "命中", "pending": "等待中", "miss": "未命中", "uncached": "未缓存", "skippedPending": "已有任务", "ready": "已就绪",
        "skip": "跳过", "skipped": "跳过",
    ]
    static func formattedMilliseconds(_ value: Int?) -> String {
        guard let value else { return "未记录" }
        return value >= 1000 ? String(format: "%.2f s", Double(value) / 1000) : "\(value) ms"
    }
    static func formattedBytes(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
    static func probeRecommendationLabel(for result: PlaybackCDNProbeResult) -> String {
        result.isActionableForPlaybackRecommendation ? "可推荐" : (result.isWeakReference ? "弱参考" : "不可推荐")
    }
    static func hlsVariantText(_ diagnostics: PlayerEngineDiagnostics) -> String {
        let count = diagnostics.hlsVideoVariantCount
        let qualities = diagnostics.hlsVideoVariantQualities.map { "q\($0)" }.joined(separator: "/")
        return qualities.isEmpty ? "\(count) 档" : "\(count) 档 · \(qualities)"
    }
    static func streamModeTitle(for variant: PlayVariant?) -> String {
        guard let variant else { return "未获取" }
        if variant.videoStream != nil || variant.audioStream != nil {
            return variant.audioURL == nil ? "DASH 视频流" : "DASH 音视频分离"
        }
        return "Progressive 单流"
    }
    static func frameRateTitle(for variant: PlayVariant?) -> String {
        guard let frameRate = nilIfEmpty(variant?.frameRate) else { return "未知" }
        return frameRate.localizedCaseInsensitiveContains("fps") ? frameRate : "\(frameRate) fps"
    }
    static func bandwidthTitle(for variant: PlayVariant?) -> String {
        guard let bandwidth = variant?.bandwidth, bandwidth > 0 else { return "未知" }
        return String(format: "%.2f Mbps", Double(bandwidth) / 1_000_000)
    }
    static func formattedResumeTime(_ time: TimeInterval?) -> String {
        guard let time, time.isFinite, time > 0 else { return "无" }
        return "\(BiliFormatters.duration(Int(time.rounded()))) · \(String(format: "%.1f s", time))"
    }
    static func nilIfEmpty(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
    static func playURLSourceTitle(_ source: String?) -> String {
        guard let source else { return "未获取" }
        return sourceTitles[source] ?? source
    }
    nonisolated static let shortPrefixProbeSectionTitle = "短前缀探测排行（512KB/128KB 探测，非长流真实播放）"
    nonisolated static let shortPrefixProbeHostRowTitle = "当前 Host 短前缀探测历史"
    nonisolated static let shortPrefixProbeNoticeText =
        "来自 PlaybackURLPreferenceScores 的 512KB/256KB（视频）及 128KB（音频）短前缀 Range 探测与历史记录，并非 MPV 长流真实播放；仅作候选排序参考。"
    nonisolated static let liveRouteHealthRowTitle = "当前 Host 实时播放健康"
    nonisolated static let historicalHLSBridgeSectionTitle = "历史 HLSBridge 线路"
    nonisolated static let historicalHLSBridgeNoticeText = "来自 HLSSourceScores-v2 历史记录，不代表当前 MPV 实时长流状态。"
    nonisolated static let historicalEntryStalenessThreshold: TimeInterval = 30 * 60
    private nonisolated struct PersistedHLSScoreTimestamp: Decodable { let date: Date }
    nonisolated static func formattedAge(_ date: Date, now: Date = Date()) -> String {
        let age = now.timeIntervalSince(date)
        guard age.isFinite, age >= 0 else { return "刚刚" }
        let seconds = Int(age.rounded())
        if seconds < 60 { return "\(seconds) 秒前" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes) 分钟前" }
        let hours = minutes / 60
        if hours < 48 { return "\(hours) 小时前" }
        return "\(hours / 24) 天前"
    }
    nonisolated static func isHistoricalEntryStale(_ date: Date?, now: Date = Date()) -> Bool {
        guard let date else { return true }
        return now.timeIntervalSince(date) >= historicalEntryStalenessThreshold
    }
    nonisolated static func loadHLSBridgeSourceScoreDates(
        networkKey: String, directory: URL? = nil
    ) -> [String: Date] {
        let baseDirectory = directory ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let fileURL = baseDirectory.appendingPathComponent("HLSSourceScores-v2.json")
        guard let data = try? Data(contentsOf: fileURL),
            let scores = try? JSONDecoder.bili.decode([String: PersistedHLSScoreTimestamp].self, from: data)
        else { return [:] }
        let prefix = "\(networkKey)|"
        var datesByHost: [String: Date] = [:]
        for (key, entry) in scores where key.hasPrefix(prefix) {
            let host = String(key.dropFirst(prefix.count)).lowercased()
            if !host.isEmpty { datesByHost[host] = entry.date }
        }
        return datesByHost
    }
    nonisolated static func playbackURLPreferenceSummary(
        _ snapshot: PlaybackURLPreferenceSnapshot, now: Date = Date()
    ) -> String {
        let ageText = formattedAge(snapshot.lastUpdatedAt, now: now)
        let freshness = isHistoricalEntryStale(snapshot.lastUpdatedAt, now: now) ? "历史记录 · \(ageText)" : "最近 \(ageText)"
        return "\(snapshot.networkTitle) · \(playbackURLThroughputText(snapshot.averageKilobytesPerSecond)) · 失败 \(snapshot.failureRatePercent)% · \(snapshot.attemptCount) 样本 · 短前缀探测 · \(freshness) · \(snapshot.lastUpdatedAt.formatted(date: .abbreviated, time: .shortened))"
    }
    nonisolated static func hlsBridgeSourceSummary(
        _ snapshot: HLSBridgeSourceDiagnosticsSnapshot, lastUpdatedAt: Date? = nil, now: Date = Date()
    ) -> String {
        let attemptCount = snapshot.successCount + snapshot.failureCount
        let failureRatePercent =
            attemptCount > 0 ? Int((Double(snapshot.failureCount) / Double(attemptCount) * 100).rounded()) : 0
        var parts = [
            playbackURLThroughputText(snapshot.averageKilobytesPerSecond), "失败 \(failureRatePercent)%",
            "\(attemptCount) 样本",
        ]
        if let lastUpdatedAt {
            let ageText = formattedAge(lastUpdatedAt, now: now)
            parts.append(isHistoricalEntryStale(lastUpdatedAt, now: now) ? "历史记录 · \(ageText)" : "最近 \(ageText)")
            parts.append(lastUpdatedAt.formatted(date: .abbreviated, time: .shortened))
        } else {
            parts.append("历史记录（无时间戳）")
        }
        if snapshot.isSessionAvoided {
            parts.append(
                "避让 \(snapshot.avoidanceReason ?? "-") 至 \(snapshot.avoidanceExpiresAt.map { $0.formatted(date: .omitted, time: .shortened) } ?? "-")"
            )
        }
        return parts.joined(separator: " · ")
    }
    nonisolated static func routeHealthSummary(_ summary: PlaybackCDNRouteHealthSummary) -> String {
        guard summary.trustedSamples > 0 else {
            return "暂无实时播放健康样本（需长流真实播放累积）"
        }
        var parts = [
            "样本 \(summary.trustedSamples)",
            "近期失败 \(summary.recentFailures)",
            "良好启动 \(summary.goodStartups)",
            "慢启动 \(summary.slowStartups)",
            "卡顿 \(summary.bufferingEvents)（近期 \(summary.recentBufferingEvents)）",
        ]
        if let averageMS = summary.averageStartupMilliseconds {
            parts.append("启动均值 \(averageMS) ms")
        }
        if summary.isDegraded {
            parts.append("已降级")
        } else if summary.isTrustedCandidate {
            parts.append("可信候选")
        } else {
            parts.append("观察中")
        }
        return parts.joined(separator: " · ")
    }
    nonisolated static func probeFreshnessSummary(
        _ snapshot: PlaybackCDNProbeSnapshot, freshnessInterval: TimeInterval, now: Date = Date()
    ) -> String {
        let ageText = formattedAge(snapshot.probedAt, now: now)
        let isExpired = snapshot.isExpired(now: now, freshnessInterval: freshnessInterval)
        return isExpired ? "已过期（仅展示参考）· \(ageText)" : "有效（测速提示）· \(ageText)"
    }
    nonisolated static func playbackURLThroughputText(_ kilobytesPerSecond: Int) -> String {
        guard kilobytesPerSecond > 0 else { return "吞吐 -" }
        return kilobytesPerSecond >= 1024
            ? String(format: "%.1f MB/s", Double(kilobytesPerSecond) / 1024) : "\(kilobytesPerSecond) KB/s"
    }
    static func startupPlayURLTitle(for session: PlayerPerformanceSession) -> String {
        var parts = [playURLSourceTitle(session.startupPlayURLSource ?? session.startupSource)]
        if let count = session.startupPlayURLVariantCount { parts.append("\(count) 档") }
        return parts.joined(separator: " · ")
    }
    static func startupQualityTitle(_ quality: Int?) -> String {
        quality.map { "\(LibraryStore.videoQualityTitle($0)) · q\($0)" } ?? "未记录"
    }
    static func startupRoutePlanTitle(for session: PlayerPerformanceSession) -> String {
        formattedStartupState(session.startupRoutePlanState, milliseconds: session.startupRoutePlanMilliseconds)
    }
    static func startupRoutePrebuildTitle(for session: PlayerPerformanceSession) -> String {
        formattedStartupState(session.startupRoutePrebuildState, milliseconds: session.startupRoutePrebuildMilliseconds)
    }
    static func startupPackageTitle(for session: PlayerPerformanceSession) -> String {
        let parts = [
            session.startupPackageRoutePlanState.map { "Route \(startupStateTitle($0))" },
            session.startupPackageRangeState.map { "Range \(startupStateTitle($0))" },
        ].compactMap { $0 }
        return parts.isEmpty ? "未记录" : parts.joined(separator: " · ")
    }
    static func startupRangeWarmTitle(for session: PlayerPerformanceSession) -> String {
        if let state = session.startupRangeWarmState {
            return formattedStartupState(state, milliseconds: session.startupRangeWarmMilliseconds)
        }
        return formattedStartupState(session.startupPackageRangeState, milliseconds: nil)
    }
    static func formattedStartupState(_ state: String?, milliseconds: Int?) -> String {
        guard let state else { return "未记录" }
        let title = startupStateTitle(state)
        return milliseconds.map { "\(title) · \(formattedMilliseconds($0))" } ?? title
    }
    static func startupStateTitle(_ state: String) -> String { stateTitles[state] ?? state }
}

enum PlaybackNetworkPlayerDiagnosticSnapshot {
    @MainActor static func playerStateTitle(_ playerViewModel: PlayerStateViewModel) -> String {
        if let msg = playerViewModel.errorMessage, !msg.isEmpty { return "播放错误" }
        if playerViewModel.isPreparing { return "准备中" }
        if playerViewModel.isBuffering { return "缓冲中" }
        return playerViewModel.isPlaying ? "播放中" : "暂停/待播"
    }
    nonisolated static func hardwareCompatibilityTitle(_ value: Bool?) -> String {
        value.map { $0 ? "是" : "否" } ?? "未知"
    }
    @MainActor static func rows(playerViewModel: PlayerStateViewModel) -> [(String, String)] {
        let d = playerViewModel.engineDiagnostics
        let progress = Int((min(max(playerViewModel.loadingProgress, 0), 1) * 100).rounded())
        var result: [(String, String)] = [
            ("状态", playerStateTitle(playerViewModel)), ("阶段", playerViewModel.playbackPhase.diagnosticTitle),
            ("引擎", d.engineName), ("解码", d.decodePath.title), ("实际编码", d.codec ?? "未知"),
            ("请求硬解", d.hardwareDecodeRequested ? "是" : "否"),
            ("硬解兼容", hardwareCompatibilityTitle(d.isHardwareDecodeCompatible)),
            ("异步硬解", d.asynchronousDecompressionEnabled ? "开启" : "关闭"),
        ]
        if d.hlsVideoVariantCount > 0 { result.append(("HLS 档位", PlaybackNetworkDiagnosticFormat.hlsVariantText(d))) }
        result += [
            ("首帧", playerViewModel.hasPresentedPlayback ? "已显示" : "等待中"),
            ("缓冲", playerViewModel.isBuffering ? "缓冲中" : "未缓冲"), ("可拖动", playerViewModel.canSeek ? "可用" : "等待就绪"),
            ("恢复次数", "\(playerViewModel.recoveryAttemptCount)"),
            ("准备耗时", PlaybackNetworkDiagnosticFormat.formattedMilliseconds(playerViewModel.prepareElapsedMilliseconds)),
            (
                "首帧耗时",
                PlaybackNetworkDiagnosticFormat.formattedMilliseconds(playerViewModel.firstFrameElapsedMilliseconds)
            ), ("缓冲次数", "\(playerViewModel.bufferingCount)"),
            (
                "最近缓冲",
                PlaybackNetworkDiagnosticFormat.formattedMilliseconds(playerViewModel.lastBufferingElapsedMilliseconds)
            ), ("加载进度", "\(progress)%"),
        ]
        if let fb = d.preferredForwardBufferDuration { result.append(("前向缓冲", String(format: "%.2f s", fb))) }
        return result
    }
}

extension PlaybackEnvironment.NetworkClass {
    var diagnosticTitle: String {
        switch self {
        case .wifi: "Wi-Fi"
        case .cellular: "蜂窝网络"
        case .constrained: "受限网络"
        case .unknown: "未知"
        }
    }
}

private func diagnosticRow(_ title: String, _ value: String) -> some View {
    LabeledContent {
        Text(value).monospacedDigit().multilineTextAlignment(.trailing).textSelection(.enabled)
    } label: {
        Text(title)
    }
}

private func diagnosticMultilineRow(_ title: String, _ value: String) -> some View {
    VStack(alignment: .leading, spacing: 12) {
        Text(title).font(.subheadline)
        Text(PlayerPerformanceCopyTextFormatter.redactedDiagnosticText(value))
            .font(.caption).monospacedDigit().foregroundStyle(.secondary).textSelection(.enabled)
    }.frame(maxWidth: .infinity, alignment: .leading)
}

@ViewBuilder private func optionalMultilineRow(_ title: String, _ value: String?) -> some View {
    if let value { diagnosticMultilineRow(title, value) }
}

private struct ObservedNetworkPlayerSection: View {
    var playerViewModel: PlayerStateViewModel
    let fallbackMessage: String?
    var body: some View {
        Section("播放器") {
            if let error = playerViewModel.errorMessage, !error.isEmpty { diagnosticMultilineRow("错误", error) }
            if let fb = fallbackMessage, !fb.isEmpty { diagnosticMultilineRow("降级信息", fb) }
            diagnosticRow("状态", PlaybackNetworkPlayerDiagnosticSnapshot.playerStateTitle(playerViewModel))
            diagnosticRow("缓冲次数", "\(playerViewModel.bufferingCount)")
            if let last = playerViewModel.lastBufferingElapsedMilliseconds {
                diagnosticRow("最近缓冲", PlaybackNetworkDiagnosticFormat.formattedMilliseconds(last))
            }
            DisclosureGroup("播放器详细状态") {
                let duplicate = Set(["状态", "缓冲次数", "最近缓冲", "准备耗时", "首帧耗时"])
                ForEach(PlaybackNetworkPlayerDiagnosticSnapshot.rows(playerViewModel: playerViewModel)
                    .filter { !duplicate.contains($0.0) }, id: \.0) {
                    diagnosticRow($0.0, $0.1)
                }
            }
        }
    }
}

nonisolated enum PlaybackNetworkDiagnosticsPresentationPolicy {
    static let showsStickyTrailingCopyButton = true

    static func copyButtonTitle(isCopied: Bool) -> String {
        isCopied ? "已复制" : "复制"
    }

    static func copyRowTitle(isCopied: Bool) -> String {
        isCopied ? "已复制诊断信息" : "复制诊断信息"
    }
}

nonisolated struct PlaybackDiagnosticsRefreshKey: Equatable, Hashable {
    let metricsID: String
    let variantID: String?
    let videoHost: String?
    let audioHost: String?
    let networkClass: String
    let networkGeneration: UInt64
    let protocolFamily: String

    static func acceptsCompletion(captured: Self, current: Self, token: UUID, currentToken: UUID?) -> Bool {
        captured == current && token == currentToken
    }
}

/// Do not infer the current serving host from a recommendation, a selected URL or a probe.
/// Relay messages describe the last recorded relay transition, not a live redirect observation.
nonisolated struct PlaybackDiagnosticsRouteSummary {
    let requestedMode: String
    let videoHost: String?
    let audioHost: String?
    let hasVideo: Bool
    let hasAudio: Bool
    let hasEngineSource: Bool
    var usesMPVObservedHosts = false
    let lastRelayMessage: String?

    private func endpointTitle(_ host: String?) -> String {
        host.map { MPVDeclaredAutoRoutePlan.hostOnlyLabel($0) } ?? "未记录"
    }
    var rows: [(String, String)] {
        var rows: [(String, String)] = [("CDN 设置", requestedMode)]
        let label = usesMPVObservedHosts ? "播放器已观测" : (hasEngineSource ? "播放器已选" : "待加载")
        if hasVideo { rows.append(("\(label)视频", endpointTitle(videoHost))) }
        if hasAudio { rows.append(("\(label)音频", endpointTitle(audioHost))) }
        rows.append(("Relay 最近状态", relayTitle))
        return rows
    }
    var relayTitle: String {
        guard let lastRelayMessage else { return "未记录" }
        let fields = lastRelayMessage.split(separator: " ")
        guard fields.first == "relayStart" || fields.first == "relayStop" else { return "未记录" }
        func field(_ key: String) -> Substring? {
            fields.first { $0.hasPrefix(key + "=") }?.dropFirst(key.count + 1)
        }
        if fields.first == "relayStop" { return "已停止（最近记录）" }
        switch field("state") {
        case "on":
            switch field("mode") {
            case "relayMulti": return "接管 · 有备用线路"
            case "relaySingleNoBackup": return "接管 · 单线路"
            default: return "接管（备用情况未记录）"
            }
        case "directDeclared": return "直连声明地址"
        case "directFallback": return "已回退直连"
        case "noDeclaredCandidates": return "无可用声明地址"
        default: return "未记录"
        }
    }
}

struct PlaybackNetworkDiagnosticsSheet: View {
    @ObservedObject var diagnosticsStore: VideoDetailNetworkDiagnosticsRenderStore
    @ObservedObject var relatedStore: VideoDetailRelatedRenderStore
    @ObservedObject var libraryStore: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.videoDetailSplitSheetDismiss) private var splitSheetDismiss
    @Environment(\.appThemeTintColor) private var appTintColor
    @StateObject private var performanceObserver: PlayerPerformanceSessionObserver
    @State private var isProbingPlaybackCDN = false
    @State private var playbackCDNProbeTask: Task<Void, Never>?
    @State private var copiedMessageTask: Task<Void, Never>?
    @State private var playbackCDNProbeToken: UUID?
    @State private var copiedMessageToken: UUID?
    @State private var probeMessage: String?
    @State private var copiedMessage: String?
    @State private var cacheSummary: ResourceCacheSummary?
    @State private var playbackURLPreferenceSnapshots: [PlaybackURLPreferenceSnapshot] = []
    @State private var hlsBridgeSourceSnapshots: [HLSBridgeSourceDiagnosticsSnapshot] = []
    @State private var hlsBridgeSourceUpdatedDates: [String: Date] = [:]
    @State private var cachedRouteHealthSummary: PlaybackCDNRouteHealthSummary?
    @State private var loadedRefreshKey: PlaybackDiagnosticsRefreshKey?
    @State private var historyRefreshToken: UUID?
    @State private var networkRefreshGeneration: UInt64 = NetworkPathSnapshot.shared.networkGeneration
    @State private var startupSnapshotRevision = 0
    init(
        diagnosticsStore: VideoDetailNetworkDiagnosticsRenderStore, relatedStore: VideoDetailRelatedRenderStore,
        libraryStore: LibraryStore
    ) {
        self.diagnosticsStore = diagnosticsStore
        self.relatedStore = relatedStore
        self.libraryStore = libraryStore
        _performanceObserver = StateObject(
            wrappedValue: PlayerPerformanceSessionObserver(metricsID: diagnosticsStore.metricsID))
    }
    private var variant: PlayVariant? { diagnosticsStore.selectedPlayVariant }
    @MainActor
    static func matchedLegacySession(
        _ session: PlayerPerformanceSession?,
        metricsID: String,
        selectedCID: Int?,
        legacySessionBoundCID: Int?,
        legacySessionMatchesCurrentLaunch: Bool,
        routeOpenedAt: Date? = nil,
        matchedSnapshot: StartupLaunchDiagnosticsSnapshot?
    ) -> PlayerPerformanceSession? {
        guard let session,
              !metricsID.isEmpty,
              session.metricsID == metricsID,
              legacySessionMatchesCurrentLaunch,
              let selectedCID, selectedCID > 0,
              legacySessionBoundCID == selectedCID,
              let matchedSnapshot,
              matchedSnapshot.bvid == metricsID,
              matchedSnapshot.cid == selectedCID
        else { return nil }
        if let routeOpenedAt, let sessionOpenedAt = session.openedAt,
           sessionOpenedAt < routeOpenedAt.addingTimeInterval(-5.0)
        {
            return nil
        }
        return session
    }
    private var matchedStartupSnapshot: StartupLaunchDiagnosticsSnapshot? {
        _ = startupSnapshotRevision
        guard let ownerID = diagnosticsStore.startupDiagnosticsOwnerID,
              let tapID = diagnosticsStore.startupTapID
        else { return nil }
        return StartupTapMeasurementLedger.shared.snapshot(
            ownerID: ownerID,
            tapID: tapID,
            bvid: diagnosticsStore.metricsID,
            cid: diagnosticsStore.selectedCID)
    }
    private var currentSession: PlayerPerformanceSession? {
        Self.matchedLegacySession(
            performanceObserver.session,
            metricsID: diagnosticsStore.metricsID,
            selectedCID: diagnosticsStore.selectedCID,
            legacySessionBoundCID: diagnosticsStore.legacySessionBoundCID,
            legacySessionMatchesCurrentLaunch: diagnosticsStore.legacySessionMatchesCurrentLaunch,
            routeOpenedAt: diagnosticsStore.routeOpenedAt,
            matchedSnapshot: matchedStartupSnapshot)
    }
    @MainActor
    static func makeStartupPresentation(
        ownerID: UUID?,
        tapID: UUID?,
        metricsID: String,
        selectedCID: Int?,
        playerViewModel: PlayerStateViewModel?,
        resumeTargetTime: TimeInterval?,
        currentSession: PlayerPerformanceSession?,
        legacySessionBoundCID: Int? = nil,
        legacySessionMatchesCurrentLaunch: Bool = false,
        routeOpenedAt: Date? = nil,
        ledger: StartupTapMeasurementLedger = .shared
    ) -> StartupDiagnosticsPresentation {
        let fallbackEngine: StartupLaunchEngineMarker = {
            guard let diag = playerViewModel?.engineDiagnostics else { return .unknown }
            switch diag.playbackPipeline {
            case .mpvDirect:
                return .mpv
            case .dashLocalHLS, .liveHLSProxy, .directAVURLAsset:
                return .avplayer
            case .unknown:
                return StartupLaunchEngineMarker.from(rawValue: diag.engineName)
            }
        }()
        guard let ownerID, let tapID else {
            return StartupDiagnosticsPresentation.make(
                snapshot: nil,
                legacyFirstFrameTotalMs: nil,
                fallbackEngine: fallbackEngine,
                isPending: false,
                didFail: false,
                isResume: false,
                playURLSourceFormatter: PlaybackNetworkDiagnosticFormat.playURLSourceTitle)
        }
        let matchedSnapshot = ledger.snapshot(
            ownerID: ownerID,
            tapID: tapID,
            bvid: metricsID,
            cid: selectedCID)
        guard let matchedSnapshot else {
            return StartupDiagnosticsPresentation.make(
                snapshot: nil,
                legacyFirstFrameTotalMs: nil,
                fallbackEngine: fallbackEngine,
                isPending: false,
                didFail: false,
                isResume: false,
                playURLSourceFormatter: PlaybackNetworkDiagnosticFormat.playURLSourceTitle)
        }
        let isResume = (resumeTargetTime ?? 0) > 0.25
        let didFail = playerViewModel?.errorMessage != nil
        let verifiedLegacySession = Self.matchedLegacySession(
            currentSession,
            metricsID: metricsID,
            selectedCID: selectedCID,
            legacySessionBoundCID: legacySessionBoundCID,
            legacySessionMatchesCurrentLaunch: legacySessionMatchesCurrentLaunch,
            routeOpenedAt: routeOpenedAt,
            matchedSnapshot: matchedSnapshot)
        let legacyFirstFrameTotalMs: Int? = !matchedSnapshot.isResumeExcluded
            ? verifiedLegacySession?.firstFrameTotalMilliseconds
            : nil
        let isPending = (playerViewModel?.hasPresentedPlayback == false) && !didFail
        return StartupDiagnosticsPresentation.make(
            snapshot: matchedSnapshot,
            legacyFirstFrameTotalMs: legacyFirstFrameTotalMs,
            fallbackEngine: fallbackEngine,
            isPending: isPending,
            didFail: didFail,
            isResume: isResume,
            playURLSourceFormatter: PlaybackNetworkDiagnosticFormat.playURLSourceTitle)
    }
    private var startupPresentation: StartupDiagnosticsPresentation {
        _ = startupSnapshotRevision
        return Self.makeStartupPresentation(
            ownerID: diagnosticsStore.startupDiagnosticsOwnerID,
            tapID: diagnosticsStore.startupTapID,
            metricsID: diagnosticsStore.metricsID,
            selectedCID: diagnosticsStore.selectedCID,
            playerViewModel: diagnosticsStore.playerViewModel,
            resumeTargetTime: diagnosticsStore.resumeDiagnostics.targetTime,
            currentSession: performanceObserver.session,
            legacySessionBoundCID: diagnosticsStore.legacySessionBoundCID,
            legacySessionMatchesCurrentLaunch: diagnosticsStore.legacySessionMatchesCurrentLaunch,
            routeOpenedAt: diagnosticsStore.routeOpenedAt,
            ledger: .shared)
    }
    private var routeSummary: PlaybackDiagnosticsRouteSummary {
        let diag = diagnosticsStore.playerViewModel?.engineDiagnostics
        let hasEngineSource = diag?.sourceVideoHost != nil || diag?.sourceAudioHost != nil
        let usesMPVObservedHosts = hasEngineSource && diag?.playbackPipeline == .mpvDirect
        let relay = currentSession?.lastRelayMessage
            ?? currentSession?.timeline.reversed().compactMap(\.message).first {
                $0.hasPrefix("relayStart ") || $0.hasPrefix("relayStop ")
            }
        return PlaybackDiagnosticsRouteSummary(
            requestedMode: libraryStore.playbackCDNPreference.title,
            videoHost: usesMPVObservedHosts ? diag?.observedVideoURLHost : (hasEngineSource ? diag?.sourceVideoHost : variant?.videoURL?.host),
            audioHost: usesMPVObservedHosts ? diag?.observedAudioURLHost : (hasEngineSource ? diag?.sourceAudioHost : variant?.audioURL?.host),
            hasVideo: hasEngineSource ? diag?.sourceVideoHost != nil : variant?.videoURL != nil,
            hasAudio: hasEngineSource ? diag?.sourceAudioHost != nil : variant?.audioURL != nil,
            hasEngineSource: hasEngineSource, usesMPVObservedHosts: usesMPVObservedHosts, lastRelayMessage: relay)
    }
    private var refreshKey: PlaybackDiagnosticsRefreshKey {
        let scope = PlaybackCDNRouteHealthScope.current()
        return PlaybackDiagnosticsRefreshKey(
            metricsID: diagnosticsStore.metricsID, variantID: variant?.id,
            videoHost: routeSummary.videoHost, audioHost: routeSummary.audioHost,
            networkClass: scope.networkClass, networkGeneration: max(scope.networkGeneration, networkRefreshGeneration),
            protocolFamily: scope.protocolFamily)
    }
    private var currentHostSnapshot: PlaybackURLPreferenceSnapshot? {
        guard loadedRefreshKey == refreshKey, let host = routeSummary.videoHost?.lowercased() else { return nil }
        return playbackURLPreferenceSnapshots.first { $0.host == host }
    }
    private var currentHostRouteHealth: PlaybackCDNRouteHealthSummary? {
        guard loadedRefreshKey == refreshKey, let host = routeSummary.videoHost?.lowercased(), !host.isEmpty else { return nil }
        return cachedRouteHealthSummary?.host == host ? cachedRouteHealthSummary : nil
    }
    var body: some View {
        let env = PlaybackEnvironment.current
        let refreshTaskID = refreshKey
        NavigationStack {
            Form {
                startupOverviewSection
                cdnSection
                streamSection
                Section {
                    Button(action: probePlaybackCDN) {
                        HStack(spacing: 8) {
                            Label(isProbingPlaybackCDN ? "CDN 测速中" : "重新测速 CDN", systemImage: "speedometer")
                            Spacer(minLength: 8)
                            if isProbingPlaybackCDN {
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .tint(appTintColor)
                    .disabled(isProbingPlaybackCDN)
                    if let probeMessage { Text(probeMessage).font(.caption).foregroundStyle(.secondary) }
                }
                loadingMetricsSection
                playerStatusSection
                probeSection
                baselineSection
                resumeSection
                shortPrefixHistorySection
                hlsBridgeSection
                Section("设备网络") {
                    diagnosticRow("省电模式", env.isLowPowerModeEnabled ? "开启" : "关闭")
                    diagnosticRow("温控限制", env.isThermallyConstrained ? "已触发" : "未触发")
                    diagnosticRow("保守播放策略", env.shouldPreferConservativePlayback ? "启用" : "未启用")
                }
            }.appNativeSheetRootChrome(title: "网络诊断") {
                if let splitSheetDismiss { splitSheetDismiss() } else { dismiss() }
            } trailing: {
                if PlaybackNetworkDiagnosticsPresentationPolicy.showsStickyTrailingCopyButton {
                    let isCopied = copiedMessage != nil
                    Button(action: copyDiagnostics) {
                        Label(
                            PlaybackNetworkDiagnosticsPresentationPolicy.copyButtonTitle(isCopied: isCopied),
                            systemImage: isCopied ? "checkmark" : "doc.on.doc")
                    }
                    .tint(isCopied ? .green : appTintColor)
                    .accessibilityLabel(
                        PlaybackNetworkDiagnosticsPresentationPolicy.copyRowTitle(isCopied: isCopied))
                }
            }.task(id: refreshTaskID) { await refreshHLSBridgeSources() }.onChange(of: diagnosticsStore.metricsID) {
                _, id in performanceObserver.updateContext(metricsID: id)
            }
            .onReceive(NotificationCenter.default.publisher(for: .biliPlaybackNetworkClassDidChange)) { _ in
                networkRefreshGeneration = NetworkPathSnapshot.shared.networkGeneration
            }
            .onReceive(NotificationCenter.default.publisher(for: StartupTapMeasurementLedger.snapshotDidChangeNotification)) { notification in
                guard let ownerID = diagnosticsStore.startupDiagnosticsOwnerID else { return }
                let matchesSingle = (notification.userInfo?[StartupTapMeasurementLedger.snapshotOwnerIDUserInfoKey] as? UUID) == ownerID
                let matchesBatch = (notification.userInfo?[StartupTapMeasurementLedger.snapshotOwnerIDsUserInfoKey] as? Set<UUID>)?.contains(ownerID) == true
                guard matchesSingle || matchesBatch else { return }
                startupSnapshotRevision &+= 1
            }
        }.onDisappear {
            historyRefreshToken = nil
            cancelPlaybackCDNProbe()
            copiedMessageTask?.cancel()
            copiedMessageTask = nil
            copiedMessageToken = nil
        }.onChange(of: diagnosticsStore.metricsID) { _, _ in cancelPlaybackCDNProbe() }
    }
    private var startupOverviewSection: some View {
        let startup = startupPresentation
        return Section {
            VStack(alignment: .leading, spacing: 6) {
                Text("总首帧").font(.subheadline).foregroundStyle(.secondary)
                Text(startup.totalText).font(.title.weight(.semibold)).monospacedDigit()
                Text(StartupDiagnosticsPresentation.phaseNote)
                    .font(.caption2).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading)
            ForEach(startup.stageRows, id: \.title) { diagnosticRow($0.title, $0.value) }
            ForEach(startup.contextRows, id: \.title) { diagnosticRow($0.title, $0.value) }
        } header: { Text("启动速度") }
    }
    private var cdnSection: some View {
        Section("播放线路") {
            ForEach(routeSummary.rows, id: \.0) { diagnosticRow($0.0, $0.1) }
            diagnosticRow("网络协议", libraryStore.playbackNetworkAddressFamilyPreference.title)
            diagnosticRow("网络类型", PlaybackEnvironment.current.networkClass.diagnosticTitle)
            if libraryStore.playbackCDNPreference == .automatic {
                let hint = libraryStore.automaticPlaybackCDNHostHint()
                diagnosticRow("测速提示（非实际线路）", hint.preference?.title ?? "暂无有效提示")
            }
            Text("已选线路为播放器请求的地址；实际 CDN 重定向尚未观测，测速结果不能代表实际线路。")
                .font(.caption2).foregroundStyle(.secondary)
            if let routeHealth = currentHostRouteHealth {
                diagnosticMultilineRow(
                    "当前线路健康（含传输验证）",
                    PlaybackNetworkDiagnosticFormat.routeHealthSummary(routeHealth))
            }
        }
    }
    private var shortPrefixHistorySection: some View {
        Section {
          DisclosureGroup {
            if let currentHostSnapshot {
                diagnosticMultilineRow(
                    PlaybackNetworkDiagnosticFormat.shortPrefixProbeHostRowTitle,
                    PlaybackNetworkDiagnosticFormat.playbackURLPreferenceSummary(currentHostSnapshot))
            }
            if loadedRefreshKey == refreshKey, !playbackURLPreferenceSnapshots.isEmpty {
                    Text(PlaybackNetworkDiagnosticFormat.shortPrefixProbeNoticeText)
                        .font(.caption2).foregroundStyle(.secondary).padding(.vertical, 2)
                    ForEach(playbackURLPreferenceSnapshots.prefix(6)) { snap in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 8) {
                                Text(MPVDeclaredAutoRoutePlan.hostOnlyLabel(snap.host)).font(.caption.monospaced()).lineLimit(1)
                                Spacer(minLength: 8)
                                Text("\(snap.averageMilliseconds) ms").font(.caption.monospacedDigit()).foregroundStyle(
                                    .secondary)
                            }
                            Text(PlaybackNetworkDiagnosticFormat.playbackURLPreferenceSummary(snap))
                                .font(.caption2).monospacedDigit()
                                .foregroundStyle(snap.failureCount > 0 ? .orange : .secondary).lineLimit(2)
                        }.padding(.vertical, 3)
                    }
            }
          } label: {
              Label(PlaybackNetworkDiagnosticFormat.shortPrefixProbeSectionTitle, systemImage: "list.bullet.rectangle")
          }
        }
    }
    @ViewBuilder private var hlsBridgeSection: some View {
        if variant?.audioURL != nil {
            Section {
              DisclosureGroup {
                Text(PlaybackNetworkDiagnosticFormat.historicalHLSBridgeNoticeText)
                    .font(.caption2).foregroundStyle(.secondary)
                if loadedRefreshKey != refreshKey || hlsBridgeSourceSnapshots.isEmpty {
                    Text("暂无历史 HLSBridge 线路样本").font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(hlsBridgeSourceSnapshots.prefix(8)) { snap in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 8) {
                                Text("#\(snap.order)").font(.caption2.monospacedDigit()).foregroundStyle(.tertiary)
                                Text(MPVDeclaredAutoRoutePlan.hostOnlyLabel(snap.host)).font(.caption.monospaced()).lineLimit(1)
                                Spacer(minLength: 8)
                                if snap.isSessionAvoided { Text("避让").font(.caption2).foregroundStyle(.orange) }
                                Text(snap.averageMilliseconds.map { "\($0) ms" } ?? "-").font(
                                    .caption.monospacedDigit()
                                ).foregroundStyle(.secondary)
                            }
                            Text(
                                PlaybackNetworkDiagnosticFormat.hlsBridgeSourceSummary(
                                    snap, lastUpdatedAt: hlsBridgeSourceUpdatedDates[snap.host.lowercased()])
                            ).font(.caption2).monospacedDigit()
                                .foregroundStyle(snap.isSessionAvoided || snap.failureCount > 0 ? .orange : .secondary)
                                .lineLimit(2)
                        }.padding(.vertical, 3)
                    }
                }
              } label: {
                  Text(PlaybackNetworkDiagnosticFormat.historicalHLSBridgeSectionTitle)
              }
            }
        }
    }
    private var loadingMetricsSection: some View {
        Section("其他加载") {
            diagnosticRow(
                "相关推荐",
                PlaybackNetworkDiagnosticFormat.formattedMilliseconds(diagnosticsStore.relatedElapsedMilliseconds))
            if relatedStore.lastLoadTimedOut {
                Label("相关推荐最近一次加载超时，已停止等待并保留主播放优先。", systemImage: "clock.badge.exclamationmark").font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }
    private var resumeSection: some View {
        let diag = diagnosticsStore.resumeDiagnostics
        return Section("续播") {
            diagnosticRow("来源", diag.sourceTitle)
            diagnosticRow("目标", PlaybackNetworkDiagnosticFormat.formattedResumeTime(diag.targetTime))
            diagnosticRow("CID", diag.cid.map(String.init) ?? "未确定")
            diagnosticRow("状态", diag.statusTitle)
            if let currentTime = diag.currentTime {
                diagnosticRow("当前位置", PlaybackNetworkDiagnosticFormat.formattedResumeTime(currentTime))
            }
            diagnosticMultilineRow("决策原因", diag.reason)
        }
    }
    private var streamSection: some View {
        Section("当前流") {
            diagnosticRow("清晰度", variant?.title ?? "未选择")
            diagnosticRow("封装模式", PlaybackNetworkDiagnosticFormat.streamModeTitle(for: variant))
            diagnosticRow("编码", PlaybackNetworkDiagnosticFormat.nilIfEmpty(variant?.codec) ?? "未知")
            diagnosticRow("分辨率", PlaybackNetworkDiagnosticFormat.nilIfEmpty(variant?.resolution) ?? "未知")
            diagnosticRow("帧率", PlaybackNetworkDiagnosticFormat.frameRateTitle(for: variant))
            diagnosticRow("带宽", PlaybackNetworkDiagnosticFormat.bandwidthTitle(for: variant))
            if let subtitle = PlaybackNetworkDiagnosticFormat.nilIfEmpty(variant?.subtitle) {
                diagnosticMultilineRow("档位信息", subtitle)
            }
        }
    }
    @ViewBuilder private var playerStatusSection: some View {
        if let playerViewModel = diagnosticsStore.playerViewModel {
            ObservedNetworkPlayerSection(
                playerViewModel: playerViewModel, fallbackMessage: diagnosticsStore.playbackFallbackMessage)
        } else {
            Section("播放器") {
                diagnosticRow("状态", "等待播放器")
                diagnosticRow("阶段", "等待播放器")
                if let msg = diagnosticsStore.playbackFallbackMessage, !msg.isEmpty {
                    diagnosticMultilineRow("降级信息", msg)
                }
            }
        }
    }
    private var baselineSection: some View {
        Section {
          DisclosureGroup("详细启动与恢复记录") {
            if let session = currentSession {
                diagnosticRow("取流来源", PlaybackNetworkDiagnosticFormat.startupPlayURLTitle(for: session))
                diagnosticRow("启动档位", PlaybackNetworkDiagnosticFormat.startupQualityTitle(session.startupQuality))
                diagnosticRow("目标档位", PlaybackNetworkDiagnosticFormat.startupQualityTitle(session.startupTargetQuality))
                if session.startupRoutePlanState != nil {
                    diagnosticRow("HLS Route", PlaybackNetworkDiagnosticFormat.startupRoutePlanTitle(for: session))
                }
                if session.startupRoutePrebuildState != nil {
                    diagnosticRow("Route 预构建", PlaybackNetworkDiagnosticFormat.startupRoutePrebuildTitle(for: session))
                }
                if session.startupPackageRoutePlanState != nil || session.startupPackageRangeState != nil {
                    diagnosticRow("启动包", PlaybackNetworkDiagnosticFormat.startupPackageTitle(for: session))
                }
                if session.startupRangeWarmState != nil || session.startupPackageRangeState != nil {
                    diagnosticRow("首片预热", PlaybackNetworkDiagnosticFormat.startupRangeWarmTitle(for: session))
                }
                optionalMultilineRow("播放反馈", session.networkMessage)
                optionalMultilineRow("首帧分段", session.startupBreakdownMessage)
                optionalMultilineRow("HLS 启动请求", session.hlsStartupMessage)
                optionalMultilineRow("启动决策", session.startupDecisionMessage)
                optionalMultilineRow("AccessLog", session.accessLogMessage)
                optionalMultilineRow("播放恢复", session.playbackRecoveryMessage)
                if let ms = session.resumeApplyMilliseconds {
                    diagnosticRow("续播 Seek", PlaybackNetworkDiagnosticFormat.formattedMilliseconds(ms))
                }
                if session.resumeRecoveryCount > 0 {
                    diagnosticRow("续播验证", "\(session.resumeRecoveryCount) 次，慢 \(session.resumeRecoverySlowCount) 次")
                }
                if let ms = session.lastResumeRecoveryMilliseconds {
                    diagnosticRow("续播落点", PlaybackNetworkDiagnosticFormat.formattedMilliseconds(ms))
                }
                diagnosticRow("缓冲次数", "\(session.bufferCount)")
                diagnosticRow("Seek 次数", "\(session.seekCount)")
                if session.seekRecoveryCount > 0 { diagnosticRow("Seek 恢复", "\(session.seekRecoveryCount) 次") }
                if session.speedBoostCount > 0 {
                    diagnosticRow("长按倍速", "\(session.speedBoostCount) 次，中断 \(session.speedBoostInterruptionCount) 次")
                }
                optionalMultilineRow("最近 Seek", session.seekMessage)
                optionalMultilineRow("最近续播验证", session.resumeRecoveryMessage)
                optionalMultilineRow("最近恢复", session.seekRecoveryMessage)
                optionalMultilineRow("首帧调度", session.startupSchedulerMessage)
                optionalMultilineRow("最近倍速", session.speedBoostMessage)
                optionalMultilineRow("质量补充", session.qualitySupplementMessage)
                if !session.timeline.isEmpty {
                    diagnosticMultilineRow(
                        "播放时间线", session.timeline.suffix(8).map(\.compactDescription).joined(separator: "\n"))
                }
            } else {
                Text("等待播放性能事件").font(.caption).foregroundStyle(.secondary)
            }
            if let cacheSummary {
                diagnosticRow(
                    "API SWR 缓存",
                    "\(cacheSummary.apiMemory.count) 条 · \(PlaybackNetworkDiagnosticFormat.formattedBytes(cacheSummary.apiMemory.estimatedBytes))"
                )
                diagnosticRow(
                    "API 命中",
                    "fresh \(cacheSummary.apiMemory.hits) · stale \(cacheSummary.apiMemory.staleHits) · miss \(cacheSummary.apiMemory.misses)"
                )
                diagnosticRow(
                    "媒体缓存",
                    "\(cacheSummary.progressiveMedia.entryCount) 段 · \(PlaybackNetworkDiagnosticFormat.formattedBytes(cacheSummary.progressiveMedia.estimatedBytes))"
                )
                diagnosticRow(
                    "图片缓存",
                    "\(cacheSummary.image.memoryEntryCount) 张 · \(PlaybackNetworkDiagnosticFormat.formattedBytes(cacheSummary.image.diskUsage))"
                )
            } else {
                Text("正在读取缓存基线...").font(.caption).foregroundStyle(.secondary)
            }
          }
        }
    }
    private var probeSection: some View {
        let minutes = libraryStore.playbackCDNProbeRefreshIntervalMinutes
        let intervalTitle = (minutes >= 60 && minutes.isMultiple(of: 60)) ? "\(minutes / 60) 小时" : "\(minutes) 分钟"
        return Section {
          DisclosureGroup("最近测速（非播放实测）") {
            if let snapshot = libraryStore.playbackCDNProbeSnapshotForCurrentContext {
                let isExpired = snapshot.isExpired(freshnessInterval: libraryStore.playbackCDNProbeRefreshInterval)
                diagnosticRow("测速时间", snapshot.probedAt.formatted(date: .abbreviated, time: .shortened))
                diagnosticRow(
                    "有效状态",
                    PlaybackNetworkDiagnosticFormat.probeFreshnessSummary(
                        snapshot, freshnessInterval: libraryStore.playbackCDNProbeRefreshInterval))
                diagnosticRow("测速参考", snapshot.recommendedPreference?.title ?? "暂无参考")
                diagnosticRow("测速模式", snapshot.isWeakReferenceOnly ? "Host 裸探测弱参考" : "真实播放 URL 优先")
                if let rec = snapshot.recommendedPreference, let res = snapshot.result(for: rec) {
                    diagnosticRow("测速指标", res.formattedMetricsSummary)
                }
                if snapshot.isWeakReferenceOnly {
                    Label(
                        "本次没有真实播放地址，只能判断 Host 是否有响应；403/959 是 CDN 拒绝裸探测，不代表真实播放失败。",
                        systemImage: "exclamationmark.triangle"
                    ).font(.caption).foregroundStyle(.orange)
                }
                if !snapshot.results.isEmpty {
                    DisclosureGroup {
                        ForEach(snapshot.results.prefix(8)) { result in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 8) {
                                    Image(systemName: result.didSucceed ? "checkmark.circle.fill" : "xmark.circle")
                                        .foregroundStyle(result.didSucceed ? .green : .secondary)
                                    Text(result.preference.title).lineLimit(1)
                                    Spacer(minLength: 8)
                                    if let af = result.addressFamily {
                                        Text(af.title).font(.caption2.monospaced()).foregroundStyle(.tertiary)
                                    }
                                    Text(result.formattedMetricsSummary).font(.caption.monospacedDigit())
                                        .foregroundStyle(
                                            result.isThrottledThroughput
                                                ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary)
                                        ).lineLimit(1)
                                }
                                HStack(spacing: 6) {
                                    Text(result.userFacingStatus)
                                    if let http = result.httpStatusTitle { Text(http) }
                                    if result.hostWasRewritten { Text("已重写 Host") }
                                    if result.isWeakReference { Text("弱参考") }
                                }.font(.caption2).monospacedDigit().foregroundStyle(.secondary).lineLimit(2)
                                if let probedHost = result.probedHost {
                                    Text(
                                        [probedHost, result.probePathDescription].compactMap { $0 }.joined(
                                            separator: " · ")
                                    ).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                                }
                            }
                        }
                    } label: {
                        Label("测速排行", systemImage: "list.number")
                    }
                }
                if isExpired {
                    Label("测速结果超过 \(intervalTitle)，自动 CDN 可能需要重新测速。", systemImage: "clock.badge.exclamationmark").font(
                        .caption
                    ).foregroundStyle(.orange)
                }
            } else {
                ContentUnavailableView(
                    "暂无 CDN 测速结果", systemImage: "network.slash", description: Text("进入我的页面执行一次 CDN 测速后，这里会显示推荐节点和延迟。"))
            }
          }
        }
    }
    private var diagnosticsText: String {
        let player = diagnosticsStore.playerViewModel
        let env = PlaybackEnvironment.current
        let compat = CellularBiliTrafficCompatibility.currentState
        let srcDiag = player?.engineDiagnostics
        let resume = diagnosticsStore.resumeDiagnostics
        let startup = startupPresentation
        var lines = [
            "播放器网络诊断", "视频：\(diagnosticsStore.videoTitle)", "BVID：\(diagnosticsStore.metricsID)",
        ]
        lines += startup.exportLines
        lines += routeSummary.rows.map { "\($0.0)：\($0.1)" }
        lines += [
            "实际 CDN：未观测重定向",
            "网络协议：\(libraryStore.playbackNetworkAddressFamilyPreference.title)",
            "蜂窝网络线路策略：\(compat.userFacingStatus)；不代表运营商套餐免流承诺",
            "媒体域名归类：\(CellularBiliTrafficCompatibility.sourceHostSummary(videoHost: srcDiag?.sourceVideoHost, audioHost: srcDiag?.sourceAudioHost))",
        ]
        func addOpt(_ title: String, _ val: String?) { if let val, !val.isEmpty { lines.append("\(title)：\(val)") } }
        if compat.isActive,
            CellularBiliTrafficCompatibility.hasExternalMediaHost(
                videoHost: srcDiag?.sourceVideoHost, audioHost: srcDiag?.sourceAudioHost)
        {
            lines.append("外部媒体线路：当前使用，可能是没有 B站候选或播放兜底；请以运营商账单为准。")
        }
        if let routeHealth = currentHostRouteHealth {
            lines.append(
                "当前线路健康（含传输验证）：\(PlaybackNetworkDiagnosticFormat.routeHealthSummary(routeHealth))"
            )
        }
        if let currentHostSnapshot {
            lines.append(
                "\(PlaybackNetworkDiagnosticFormat.shortPrefixProbeHostRowTitle)：\(PlaybackNetworkDiagnosticFormat.playbackURLPreferenceSummary(currentHostSnapshot))"
            )
        }
        if loadedRefreshKey == refreshKey, !playbackURLPreferenceSnapshots.isEmpty {
            lines.append("\(PlaybackNetworkDiagnosticFormat.shortPrefixProbeSectionTitle)：")
            lines += playbackURLPreferenceSnapshots.prefix(6).map {
                "  \(MPVDeclaredAutoRoutePlan.hostOnlyLabel($0.host)) · \(PlaybackNetworkDiagnosticFormat.playbackURLPreferenceSummary($0))"
            }
        }
        if loadedRefreshKey == refreshKey, !hlsBridgeSourceSnapshots.isEmpty {
            lines.append("\(PlaybackNetworkDiagnosticFormat.historicalHLSBridgeSectionTitle)（HLSSourceScores-v2，非当前 MPV 实时长流）：")
            lines += hlsBridgeSourceSnapshots.prefix(8).map {
                "  #\($0.order) \(MPVDeclaredAutoRoutePlan.hostOnlyLabel($0.host)) · \(PlaybackNetworkDiagnosticFormat.hlsBridgeSourceSummary($0, lastUpdatedAt: hlsBridgeSourceUpdatedDates[$0.host.lowercased()]))"
            }
        }
        lines += [
            "清晰度：\(variant?.title ?? "未选择")", "封装模式：\(PlaybackNetworkDiagnosticFormat.streamModeTitle(for: variant))",
            "编码：\(PlaybackNetworkDiagnosticFormat.nilIfEmpty(variant?.codec) ?? "未知")",
            "分辨率：\(PlaybackNetworkDiagnosticFormat.nilIfEmpty(variant?.resolution) ?? "未知")",
            "帧率：\(PlaybackNetworkDiagnosticFormat.frameRateTitle(for: variant))",
            "带宽：\(PlaybackNetworkDiagnosticFormat.bandwidthTitle(for: variant))",
            "相关推荐耗时：\(PlaybackNetworkDiagnosticFormat.formattedMilliseconds(diagnosticsStore.relatedElapsedMilliseconds))",
            "当前流取流来源：\(PlaybackNetworkDiagnosticFormat.playURLSourceTitle(diagnosticsStore.lastPlayURLSource))",
            "续播来源：\(resume.sourceTitle)",
            "续播目标：\(PlaybackNetworkDiagnosticFormat.formattedResumeTime(resume.targetTime))",
            "续播 CID：\(resume.cid.map(String.init) ?? "未确定")", "续播状态：\(resume.statusTitle)", "续播原因：\(resume.reason)",
        ]
        if let s = currentSession {
            lines += [
                "启动取流来源：\(PlaybackNetworkDiagnosticFormat.startupPlayURLTitle(for: s))",
                "启动档位：\(PlaybackNetworkDiagnosticFormat.startupQualityTitle(s.startupQuality))",
                "目标档位：\(PlaybackNetworkDiagnosticFormat.startupQualityTitle(s.startupTargetQuality))",
            ]
            if s.startupRoutePlanState != nil {
                lines.append("HLS Route：\(PlaybackNetworkDiagnosticFormat.startupRoutePlanTitle(for: s))")
            }
            if s.startupRoutePrebuildState != nil {
                lines.append("Route 预构建：\(PlaybackNetworkDiagnosticFormat.startupRoutePrebuildTitle(for: s))")
            }
            if s.startupPackageRoutePlanState != nil || s.startupPackageRangeState != nil {
                lines.append("启动包：\(PlaybackNetworkDiagnosticFormat.startupPackageTitle(for: s))")
            }
            if s.startupRangeWarmState != nil || s.startupPackageRangeState != nil {
                lines.append("首片预热：\(PlaybackNetworkDiagnosticFormat.startupRangeWarmTitle(for: s))")
            }
            for (k, v) in [
                ("首帧调度", s.startupSchedulerMessage), ("播放反馈", s.networkMessage), ("首帧分段", s.startupBreakdownMessage),
                ("启动阶段空档", s.startupGapMessage), ("HLS 启动请求", s.hlsStartupMessage), ("启动决策", s.startupDecisionMessage),
            ] { addOpt(k, v) }
            if let ms = s.resumeApplyMilliseconds {
                lines.append("续播 Seek：\(PlaybackNetworkDiagnosticFormat.formattedMilliseconds(ms))")
            }
            if s.resumeRecoveryCount > 0 {
                lines.append("续播验证：\(s.resumeRecoveryCount) 次，慢 \(s.resumeRecoverySlowCount) 次")
            }
            if let ms = s.lastResumeRecoveryMilliseconds {
                lines.append("续播落点：\(PlaybackNetworkDiagnosticFormat.formattedMilliseconds(ms))")
            }
            lines.append("Seek 次数：\(s.seekCount)")
            if s.seekRecoveryCount > 0 { lines.append("Seek 恢复：\(s.seekRecoveryCount) 次") }
            if s.playbackRecoveryCount > 0 {
                lines.append("播放恢复：\(s.playbackRecoveryCount) 次，失败 \(s.playbackRecoveryFailureCount) 次")
            }
            addOpt("AccessLog", s.accessLogMessage)
            if s.speedBoostCount > 0 {
                lines.append("长按倍速：\(s.speedBoostCount) 次，中断 \(s.speedBoostInterruptionCount) 次")
            }
            if !s.timeline.isEmpty {
                lines.append("播放时间线：")
                lines += s.timeline.suffix(8).map { "  \($0.compactDescription)" }
            }
            for (k, v) in [
                ("最近 Seek", s.seekMessage), ("最近续播验证", s.resumeRecoveryMessage),
                ("最近手动续播", s.manualResumeRecoveryMessage), ("最近恢复", s.seekRecoveryMessage),
                ("最近播放恢复", s.playbackRecoveryMessage), ("最近倍速", s.speedBoostMessage),
            ] { addOpt(k, v) }
        }
        if loadedRefreshKey == refreshKey, let c = cacheSummary {
            lines += [
                "API SWR 缓存：\(c.apiMemory.count) 条，\(PlaybackNetworkDiagnosticFormat.formattedBytes(c.apiMemory.estimatedBytes))",
                "API SWR 命中：fresh \(c.apiMemory.hits)，stale \(c.apiMemory.staleHits)，miss \(c.apiMemory.misses)",
                "媒体缓存：\(c.progressiveMedia.entryCount) 段，\(PlaybackNetworkDiagnosticFormat.formattedBytes(c.progressiveMedia.estimatedBytes))",
                "图片缓存：\(c.image.memoryEntryCount) 张，\(PlaybackNetworkDiagnosticFormat.formattedBytes(c.image.diskUsage))",
            ]
        }
        let stateTitle = player.map(PlaybackNetworkPlayerDiagnosticSnapshot.playerStateTitle) ?? "等待播放器"
        lines += [
            "播放器状态：\(stateTitle)", "播放器引擎：\(srcDiag?.engineName ?? "未知")", "解码路径：\(srcDiag?.decodePath.title ?? "未知")",
        ]
        if let d = srcDiag {
            lines += [
                "实际编码：\(d.codec ?? "未知")", "请求硬解：\(d.hardwareDecodeRequested ? "是" : "否")",
                "硬解兼容：\(PlaybackNetworkPlayerDiagnosticSnapshot.hardwareCompatibilityTitle(d.isHardwareDecodeCompatible))",
                "异步硬解：\(d.asynchronousDecompressionEnabled ? "开启" : "关闭")",
            ]
            if d.hlsVideoVariantCount > 0 {
                lines.append("HLS 档位：\(PlaybackNetworkDiagnosticFormat.hlsVariantText(d))")
            }
        } else {
            lines += ["实际编码：未知", "请求硬解：未知", "硬解兼容：未知", "异步硬解：未知"]
        }
        lines += [
            "缓冲次数：\(player.map { String($0.bufferingCount) } ?? "未记录")",
            "最近缓冲：\(PlaybackNetworkDiagnosticFormat.formattedMilliseconds(player?.lastBufferingElapsedMilliseconds))",
            "网络类型：\(env.networkClass.diagnosticTitle)", "省电模式：\(env.isLowPowerModeEnabled ? "开启" : "关闭")",
            "温控限制：\(env.isThermallyConstrained ? "已触发" : "未触发")",
        ]
        if let snap = libraryStore.playbackCDNProbeSnapshotForCurrentContext {
            lines += [
                "测速时间：\(snap.probedAt.formatted(date: .abbreviated, time: .shortened))",
                "测速提示时效：\(PlaybackNetworkDiagnosticFormat.probeFreshnessSummary(snap, freshnessInterval: libraryStore.playbackCDNProbeRefreshInterval))",
                "测速参考：\(snap.recommendedPreference?.title ?? "暂无参考")",
                "测速模式：\(snap.isWeakReferenceOnly ? "Host 裸探测弱参考" : "真实播放 URL 优先")",
            ]
            if snap.isWeakReferenceOnly { lines.append("测速说明：403/959 表示 CDN 拒绝裸探测，不代表真实播放失败；弱参考不会更新自动推荐。") }
            lines.append("测速结果：")
            lines += snap.results.prefix(8).map { r in
                "  \(r.preference.title) · \(r.probeMode.title) · \(r.httpStatusTitle ?? "无 HTTP") · \(r.elapsedMilliseconds.map { "\($0) ms" } ?? "无耗时") · \(r.hostWasRewritten ? "已重写 Host" : "未重写 Host") · \(PlaybackNetworkDiagnosticFormat.probeRecommendationLabel(for: r)) · \(r.userFacingStatus)"
            }
        }
        addOpt("播放器错误", player?.errorMessage)
        addOpt("降级信息", diagnosticsStore.playbackFallbackMessage)
        return PlayerPerformanceCopyTextFormatter.redactedDiagnosticText(lines.joined(separator: "\n"))
    }
    private func copyDiagnostics() {
        UIPasteboard.general.string = diagnosticsText
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        AccessibilityNotification.Announcement("已复制诊断信息").post()
        let token = UUID()
        copiedMessageTask?.cancel()
        copiedMessageToken = token
        copiedMessage = "已复制诊断信息"
        copiedMessageTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, copiedMessageToken == token else { return }
            copiedMessage = nil
            copiedMessageTask = nil
            copiedMessageToken = nil
        }
    }
    private func probePlaybackCDN() {
        guard !isProbingPlaybackCDN else { return }
        let token = UUID()
        let metricsID = diagnosticsStore.metricsID
        let family = libraryStore.playbackNetworkAddressFamilyPreference
        let probeURLs = PlaybackCDNProbeCoordinator.shared.currentManualPlaybackURLs(libraryStore: libraryStore, metricsID: metricsID)
        guard !probeURLs.isEmpty else {
            probeMessage = "当前视频没有可用的已授权播放地址，请在取流成功后测速。"; return
        }
        guard let probeToken = PlaybackCDNProbeCoordinator.shared.beginManualProbe(libraryStore: libraryStore) else {
            probeMessage = "正在启动或已有测速任务，请稍后重试。"; return
        }
        playbackCDNProbeTask?.cancel()
        playbackCDNProbeToken = token
        isProbingPlaybackCDN = true
        probeMessage = "正在测试 CDN 线路..."
        playbackCDNProbeTask = Task { @MainActor in
            defer { PlaybackCDNProbeCoordinator.shared.endManualProbe(probeToken) }
            let authorized: @MainActor @Sendable () -> Bool = {
                PlaybackCDNProbeCoordinator.shared.manualProbeAuthorized(probeToken, libraryStore: libraryStore)
                    && diagnosticsStore.metricsID == metricsID && PlaybackCDNProbeCoordinator.shared.currentManualPlaybackURLs(libraryStore: libraryStore, metricsID: metricsID) == probeURLs
            }
            let snapshot = await PlaybackCDNProbeService.$isAuthorized.withValue(authorized) {
                await PlaybackCDNProbeService.recommendedSnapshot(addressFamilyPreference: family, playbackURLs: probeURLs)
            }
            let message: String =
                if snapshot.isWeakReferenceOnly {
                    "没有当前播放地址，本次只做 Host 弱参考；403/959 不代表真实播放失败。"
                } else if let pref = snapshot.recommendedPreference, let res = snapshot.result(for: pref) {
                    "测速参考 \(pref.title)，\(res.formattedMetricsSummary)"
                } else { "本次未找到可推荐的 CDN，已保留当前设置" }
            defer {
                if playbackCDNProbeToken == token {
                    isProbingPlaybackCDN = false
                    playbackCDNProbeTask = nil
                    playbackCDNProbeToken = nil
                }
            }
            guard !Task.isCancelled, playbackCDNProbeToken == token, diagnosticsStore.metricsID == metricsID
            else { return }
            guard authorized() else {
                probeMessage = "网络或协议设置已改变，请重新测速。"
                return
            }
            guard libraryStore.commitPlaybackCDNProbeSnapshot(snapshot, displaySnapshot: snapshot, token: probeToken) else {
                probeMessage = "网络或协议设置已改变，请重新测速。"
                return
            }
            // A measurement is evidence, never an instruction to pin the CDN.
            probeMessage = message
            AccessibilityNotification.Announcement(message).post()
            let capturedRefreshKey = refreshKey
            let loadedRanked = await Task.detached(priority: .utility) {
                PlaybackURLPreferenceStore.shared.rankedSnapshots(limit: 8)
            }.value
            guard !Task.isCancelled,
                  playbackCDNProbeToken == token,
                  diagnosticsStore.metricsID == metricsID,
                  loadedRefreshKey == capturedRefreshKey,
                  refreshKey == capturedRefreshKey
            else { return }
            playbackURLPreferenceSnapshots = loadedRanked
        }
    }
    private func cancelPlaybackCDNProbe() {
        playbackCDNProbeTask?.cancel()
        playbackCDNProbeTask = nil
        playbackCDNProbeToken = nil
        isProbingPlaybackCDN = false
    }
    private func refreshHLSBridgeSources() async {
        let key = refreshKey
        let token = UUID()
        historyRefreshToken = token
        loadedRefreshKey = nil
        let networkKey = PlaybackEnvironment.current.networkClass.performanceSampleKey
        let host = key.videoHost?.lowercased()
        let scope = PlaybackCDNRouteHealthScope.current()
        let capturedVariant = variant
        let urls = ([capturedVariant?.videoURL] + (capturedVariant?.videoStream?.backupPlayURLs ?? [])
            + [capturedVariant?.audioURL] + (capturedVariant?.audioStream?.backupPlayURLs ?? []))
            .compactMap { $0 }.removingDuplicates()
        async let scoreDates = Task.detached(priority: .utility) {
            PlaybackNetworkDiagnosticFormat.loadHLSBridgeSourceScoreDates(networkKey: networkKey)
        }.value
        async let routeHealth = Task.detached(priority: .utility) { () -> PlaybackCDNRouteHealthSummary? in
            guard let host, !host.isEmpty else { return nil }
            return PlaybackCDNRouteHealthStore.shared.summary(host: host, scope: scope)
        }.value
        async let ranked = Task.detached(priority: .utility) {
            PlaybackURLPreferenceStore.shared.rankedSnapshots(limit: 8)
        }.value
        async let cache = ResourceCacheCenter.summary()
        let hls = urls.isEmpty ? [] : await LocalHLSBridge.sourceDiagnostics(for: urls)
        let (loadedDates, loadedHealth, loadedRanked, loadedCache) = await (scoreDates, routeHealth, ranked, cache)
        guard !Task.isCancelled,
              PlaybackDiagnosticsRefreshKey.acceptsCompletion(
                captured: key, current: refreshKey, token: token, currentToken: historyRefreshToken)
        else { return }
        hlsBridgeSourceUpdatedDates = loadedDates
        cachedRouteHealthSummary = loadedHealth
        hlsBridgeSourceSnapshots = hls
        playbackURLPreferenceSnapshots = loadedRanked
        cacheSummary = loadedCache
        loadedRefreshKey = key
    }
}
