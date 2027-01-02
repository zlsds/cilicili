import Combine
import Foundation
import SwiftUI

nonisolated enum PlaybackDiagnosticsPresentationPolicy {
    static let usesInlineAV1HardwareProbeDetail = true
}

nonisolated enum MinePlaybackQualityNetworkKind: String, Equatable, Sendable {
    case wifi
    case cellular

    var symbolName: String {
        switch self {
        case .wifi: "wifi"
        case .cellular: "cellularbars"
        }
    }

    var accessibilityNetworkTitle: String {
        switch self {
        case .wifi: "Wi-Fi"
        case .cellular: "蜂窝网络"
        }
    }

    func accessibilityLabel(for title: String) -> String {
        "\(title)（\(accessibilityNetworkTitle)）"
    }
}

struct MinePlaybackSettingsView: View {
    enum Mode: Equatable { case user, developer }
    @Environment(\.restrictsHomeFeedLayoutToAdaptiveGrid) private var showsLargeScreenRotationSettings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var libraryStore: LibraryStore
    let api: BiliAPIClient
    let mode: Mode
    @AppStorage("cc.bili.playback.showsAdvancedSettings.v1") private var showsAdvancedPlaybackSettings = false
    @State private var isProbingPlaybackCDN = false
    @State private var playbackCDNSettingsSnapshot: PlaybackCDNProbeSnapshot?
    @State private var playbackCDNSettingsIdentity: SharedPlaybackCDNLiveProbeOwner.DisplayIdentity?
    @State private var playbackCDNProbeMessage: String?
    @State private var playbackCDNProbeTask: Task<Void, Never>?
    @State private var isShowingPlaybackCDNProbeDetails = false
    @State private var playbackURLPreferenceSnapshots: [PlaybackURLPreferenceSnapshot] = []
    @State private var isShowingPlaybackURLPreferenceDetails = false
    @State private var playbackCustomCDNHostDraft = ""
    @State private var av1HardwareDecodeProbe = PlaybackCodecPolicy.av1HardwareDecodeProbe
    @State private var isShowingAV1HardwareDecodeResult = false
    init(libraryStore: LibraryStore, api: BiliAPIClient, mode: Mode = .user) {
        self.libraryStore = libraryStore
        self.api = api
        self.mode = mode
    }
    var body: some View {
        Form {
            if mode == .user {
                userPreferenceSections
                userToolsSection
            } else {
                developerAdvancedSection
                developerDiagnosticsSection
            }
        }.mineSettingsFormChrome(title: mode == .developer ? "播放高级选项" : "播放设置", tint: libraryStore.appTintColor).task {
            guard mode == .developer else { return }
            playbackCustomCDNHostDraft = libraryStore.playbackCustomCDNHost ?? ""
            refreshPlaybackURLPreferenceSnapshots()
            // Explicit user action owns settings speed tests; opening this page is not a request.
        }.onChange(of: libraryStore.playbackCustomCDNHost) { _, host in playbackCustomCDNHostDraft = host ?? "" }
            .onChange(of: libraryStore.currentPlaybackCDNProbeDisplayIdentity) { _, _ in
                resetPlaybackCDNProbeDisplayIfNeeded(libraryStore.currentPlaybackCDNProbeDisplayIdentity)
            }.onDisappear {
                playbackCDNProbeTask?.cancel()
                playbackCDNProbeTask = nil
                isProbingPlaybackCDN = false
            }
    }
    @ViewBuilder private var userPreferenceSections: some View {
        Section("播放行为") {
            VStack(alignment: .leading, spacing: 8) {
                MineSettingsLabel("当前配置").font(.subheadline.weight(.semibold))
                PlaybackSettingsWrappingFlowLayout(spacing: 8, rowSpacing: 8) {
                    MinePlaybackPreferenceChip(
                        title: LibraryStore.videoQualityTitle(libraryStore.preferredVideoQuality))
                    MinePlaybackPreferenceChip(title: libraryStore.videoCodecPreference.title)
                    if libraryStore.playbackEnginePreference == .mpv {
                        MinePlaybackPreferenceChip(title: libraryStore.playbackEnginePreference.title)
                    }
                    if libraryStore.forceHardwareDecodeEnabled { MinePlaybackPreferenceChip(title: "硬解优先") }
                    MinePlaybackPreferenceChip(
                        title: BiliPlaybackRate(rawValue: libraryStore.defaultPlaybackRate)?.title
                            ?? "\(libraryStore.defaultPlaybackRate)x")
                }
            }.padding(.vertical, 4)
            MineSettingsToggle(
                "进入详情自动播放", info: "关闭后，进入视频详情页会先停在首帧，需手动点播放。", get: { libraryStore.videoDetailAutoplayEnabled },
                set: { libraryStore.setVideoDetailAutoplayEnabled($0) })
            MineSettingsMenuPicker(
                "播放顺序", get: { libraryStore.videoPlaybackOrder }, set: { libraryStore.setVideoPlaybackOrder($0) }
            ) { ForEach(VideoPlaybackOrder.allCases) { order in Text(order.title).tag(order) } }
            .accessibilityIdentifier("mine.settings.playback.videoPlaybackOrder")
            if showsLargeScreenRotationSettings {
                MineSettingsToggle(
                    "竖屏转横屏自动全屏", info: "开启后，在视频播放页由竖屏旋转至横屏会直接进入全屏，点退出全屏可切回横屏分栏布局。",
                    get: { libraryStore.videoDetailLandscapeRotationAutoFullscreenEnabled },
                    set: { libraryStore.setVideoDetailLandscapeRotationAutoFullscreenEnabled($0) }
                ).accessibilityIdentifier("settings.playback.landscapeRotationAutoFullscreen")
            }
            MineSettingsToggle(
                "画中画播放", get: { libraryStore.pictureInPictureEnabled },
                set: { libraryStore.setPictureInPictureEnabled($0) })
            MineSettingsMenuPicker(
                "观看记录同步门槛", info: "播放满 \(libraryStore.playbackHistorySyncThresholdSeconds) 秒后同步观看记录并用于下次续播；未满不会上报。",
                get: { libraryStore.playbackHistorySyncThresholdSeconds },
                set: { libraryStore.setPlaybackHistorySyncThresholdSeconds($0) }
            ) {
                ForEach(LibraryStore.supportedPlaybackHistorySyncThresholdSeconds, id: \.self) { seconds in
                    Text("\(seconds) 秒").tag(seconds)
                }
            }
        }
        Section("画质与解码") {
            videoQualityPicker(
                "视频默认画质", network: .wifi, get: { libraryStore.preferredVideoQuality },
                set: { libraryStore.setPreferredVideoQuality($0) }
            )
            .accessibilityIdentifier("mine.settings.playback.videoWifiQuality")
            videoQualityPicker(
                "视频默认画质", network: .cellular, get: { libraryStore.cellularPreferredVideoQuality },
                set: { libraryStore.setCellularPreferredVideoQuality($0) }
            )
            .accessibilityIdentifier("mine.settings.playback.videoCellularQuality")
            liveQualityPicker(
                "直播默认画质", network: .wifi, get: { libraryStore.preferredLiveQuality },
                set: { libraryStore.setPreferredLiveQuality($0) }
            )
            .accessibilityIdentifier("mine.settings.playback.liveWifiQuality")
            liveQualityPicker(
                "直播默认画质", network: .cellular, get: { libraryStore.cellularPreferredLiveQuality },
                set: { libraryStore.setCellularPreferredLiveQuality($0) }
            )
            .accessibilityIdentifier("mine.settings.playback.liveCellularQuality")
            NavigationLink {
                VideoCodecSelectionSettingsView(libraryStore: libraryStore).bottomBarBackButton()
            } label: {
                LabeledContent {
                    Text(libraryStore.videoCodecPreference.title).foregroundStyle(.secondary).multilineTextAlignment(
                        .trailing)
                } label: {
                    MineSettingsLabel("视频编码")
                }
            }
            playbackCDNLink
            MineSettingsToggle(
                "硬解优先", get: { libraryStore.forceHardwareDecodeEnabled },
                set: { libraryStore.setForceHardwareDecodeEnabled($0) })
            MineSettingsMenuPicker(
                "播放引擎",
                info: "下次打开视频或切清晰度时生效；mpv 采用 scaletempo2 丝滑变速（当前暂不支持画中画与隔空播放，直播与听视频仍使用系统引擎）。",
                get: { libraryStore.playbackEnginePreference },
                set: { libraryStore.setPlaybackEnginePreference($0) }
            ) {
                ForEach(PlaybackEnginePreference.allCases) { engine in
                    Text(engine.title).tag(engine)
                }
            }
            .accessibilityIdentifier("mine.settings.playback.enginePreference")
        }
        Section("手势与播放参数") {
            MineSettingsToggle(
                "视频三分手势",
                info: "开启后，在播放画面左侧上下滑动调亮度，中间上下滑动切换全屏，右侧上下滑动调音量。",
                get: { libraryStore.playerThreeZoneVerticalGestureEnabled },
                set: { libraryStore.setPlayerThreeZoneVerticalGestureEnabled($0) }
            ).accessibilityIdentifier("mine.settings.playback.threeZoneVerticalGesture")
            MineSettingsToggle(
                "双指缩放全屏", info: "开启后，在视频窗口任意位置双指放大可进入全屏，双指缩小可退出全屏。",
                get: { libraryStore.playerPinchFullscreenGestureEnabled },
                set: { libraryStore.setPlayerPinchFullscreenGestureEnabled($0) }
            ).accessibilityIdentifier("mine.settings.playback.pinchFullscreenGesture")
            MineSettingsMenuPicker(
                "默认倍速", get: { libraryStore.defaultPlaybackRate }, set: { libraryStore.setDefaultPlaybackRate($0) }
            ) { ForEach(BiliPlaybackRate.allCases) { rate in Text(rate.title).tag(rate.rawValue) } }
            MineSettingsMenuPicker(
                "字幕", get: { libraryStore.videoSubtitlePreference },
                set: { libraryStore.setVideoSubtitlePreference($0) }
            ) { ForEach(VideoSubtitlePreference.allCases) { preference in Text(preference.title).tag(preference) } }
            .accessibilityIdentifier("mine.settings.playback.subtitlePreference")
        }
    }
    private func videoQualityPicker(
        _ title: String, network: MinePlaybackQualityNetworkKind, get: @escaping () -> Int?,
        set: @escaping (Int?) -> Void
    ) -> some View {
        Picker(selection: Binding(get: { get() ?? 0 }, set: { set($0 == 0 ? nil : $0) })) {
            Text(LibraryStore.videoQualityTitle(nil)).tag(0)
            ForEach(LibraryStore.supportedVideoQualities, id: \.self) { quality in
                Text(LibraryStore.videoQualityTitle(quality)).tag(quality)
            }
        } label: {
            qualityPickerLabel(title, network: network)
        }
        .pickerStyle(.menu)
    }
    private func liveQualityPicker(
        _ title: String, network: MinePlaybackQualityNetworkKind, get: @escaping () -> Int?,
        set: @escaping (Int?) -> Void
    ) -> some View {
        Picker(selection: Binding(get: { get() ?? 0 }, set: { set($0 == 0 ? nil : $0) })) {
            Text(LibraryStore.liveQualityTitle(nil)).tag(0)
            ForEach(LibraryStore.supportedLiveQualities, id: \.self) { quality in
                Text(LibraryStore.liveQualityTitle(quality)).tag(quality)
            }
        } label: {
            qualityPickerLabel(title, network: network)
        }
        .pickerStyle(.menu)
    }
    private func qualityPickerLabel(_ title: String, network: MinePlaybackQualityNetworkKind) -> some View {
        HStack(spacing: 6) {
            Text(network.accessibilityLabel(for: title))
            Image(systemName: network.symbolName)
                .font(.footnote.weight(.medium))
                .symbolRenderingMode(.monochrome)
                .foregroundStyle(.secondary)
                .frame(minWidth: 16, alignment: .center)
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(network.accessibilityLabel(for: title))
    }
    private var playbackCDNLink: some View {
        NavigationLink {
            PlaybackCDNSelectionSettingsView(libraryStore: libraryStore, api: api).bottomBarBackButton()
        } label: {
            LabeledContent {
                Text(playbackCDNLinkValue).foregroundStyle(.secondary).multilineTextAlignment(.trailing).lineLimit(1)
            } label: {
                MineSettingsLabel("CDN 线路")
            }
        }.accessibilityIdentifier("mine.settings.playback.cdnSelection")
    }
    private var playbackCDNLinkValue: String {
        guard libraryStore.playbackCDNPreference == .automatic else { return libraryStore.playbackCDNPreference.title }
        guard let recommended = libraryStore.automaticPlaybackCDNRecommendation else { return "自动选择" }
        if let metrics = libraryStore.playbackCDNProbeSnapshotForCurrentContext?.result(for: recommended)?
            .formattedMetricsSummary
        {
            return "自动 · \(recommended.title) · \(metrics)"
        }
        return "自动 · \(recommended.title)"
    }
    private var userToolsSection: some View {
        Section("播放工具") {
            NavigationLink {
                SponsorBlockSettingsView(libraryStore: libraryStore).bottomBarBackButton()
            } label: {
                PlainSettingsNavigationRow(
                    title: "空降助手",
                    subtitle: libraryStore.sponsorBlockEnabled ? libraryStore.sponsorBlockDataSourceMode.title : "已关闭")
            }.accessibilityIdentifier("mine.playback.sponsorBlock")
            MineSettingsMenuPicker(
                "底部细进度条", get: { libraryStore.bottomProgressBarMode },
                set: { libraryStore.setBottomProgressBarMode($0) }
            ) {
                ForEach(PlayerBottomProgressBarMode.allCases) { mode in
                    MineSettingsLabel(mode.title).tag(mode)
                }
            }
            MineSettingsMenuPicker(
                "听视频列表排序", get: { libraryStore.videoListenPlaylistSortOrder },
                set: { libraryStore.setVideoListenPlaylistSortOrder($0) }
            ) { ForEach(VideoListenPlaylistSortOrder.allCases) { order in MineSettingsLabel(order.title).tag(order) } }
        }
    }
    private var developerAdvancedSection: some View {
        Section {
            MineSettingsToggle("显示高级选项", isOn: $showsAdvancedPlaybackSettings).animation(
                reduceMotion ? nil : .easeInOut(duration: 0.2), value: showsAdvancedPlaybackSettings)
            if showsAdvancedPlaybackSettings {
                MineSettingsMenuPicker(
                    "播放取流来源", get: { libraryStore.playbackStreamSourcePreference },
                    set: { libraryStore.setPlaybackStreamSourcePreference($0) }
                ) { ForEach(PlaybackStreamSourcePreference.allCases) { source in Text(source.title).tag(source) } }
                playbackCDNLink
                MineSettingsToggle(
                    "音频不跟随手动 CDN", info: "优先采用纯净备用镜像，可减少部分视频无声。", get: { libraryStore.prefersBackupAudioURL },
                    set: { libraryStore.setPrefersBackupAudioURL($0) })
                if libraryStore.playbackCDNPreference == .custom {
                    let trimmedHost = playbackCustomCDNHostDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    let normalizedHost = PlaybackCDNPreference.normalizedCustomHost(playbackCustomCDNHostDraft)
                    TextField("upos-sz-mirrorali.bilivideo.com", text: $playbackCustomCDNHostDraft)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL).onSubmit(
                            commitPlaybackCustomCDNHost)
                    if let normalizedHost {
                        LabeledContent("自定义 Host", value: normalizedHost).font(.caption).foregroundStyle(.secondary)
                    } else if !trimmedHost.isEmpty {
                        MineSettingsLabel("Host 格式无效").font(.caption).foregroundStyle(.orange)
                    }
                    Button(action: commitPlaybackCustomCDNHost) { MineSettingsLabel("应用自定义 CDN") }.disabled(
                        !trimmedHost.isEmpty && normalizedHost == nil)
                }
                MineSettingsMenuPicker(
                    "CDN 自动测速",
                    info: libraryStore.playbackCDNProbeRefreshPolicy == .interval
                        ? nil : "App 启动或回到前台时会刷新 CDN 参考；没有真实播放地址时只做 Host 弱参考，不更新自动推荐。",
                    get: { libraryStore.playbackCDNProbeRefreshPolicy },
                    set: { libraryStore.setPlaybackCDNProbeRefreshPolicy($0) }
                ) { ForEach(PlaybackCDNProbeRefreshPolicy.allCases) { policy in Text(policy.title).tag(policy) } }
                if libraryStore.playbackCDNProbeRefreshPolicy == .interval {
                    Stepper(
                        value: Binding(
                            get: { libraryStore.playbackCDNProbeRefreshIntervalMinutes },
                            set: { libraryStore.setPlaybackCDNProbeRefreshIntervalMinutes($0) }),
                        in: LibraryStore.playbackCDNProbeRefreshIntervalRange, step: 15
                    ) { MineSettingsLabel("测速间隔 \(playbackCDNProbeRefreshIntervalTitle)") }
                }
                MineSettingsMenuPicker(
                    "网络协议", get: { libraryStore.playbackNetworkAddressFamilyPreference },
                    set: { libraryStore.setPlaybackNetworkAddressFamilyPreference($0) }
                ) { ForEach(PlaybackNetworkAddressFamilyPreference.allCases) { pref in Text(pref.title).tag(pref) } }
                if libraryStore.playbackNetworkAddressFamilyPreference != .automatic,
                    libraryStore.playbackCDNProbeSnapshotForCurrentContext == nil
                {
                    MineSettingsLabel("网络协议已切换，请重新测速 CDN 以生成匹配的新参考。").font(.caption).foregroundStyle(.orange)
                }
                Button {
                    startPlaybackCDNProbe(isAutomatic: false)
                } label: {
                    MineSettingsLabel(isProbingPlaybackCDN ? "测速中" : "测试 CDN 连通性")
                }.disabled(isProbingPlaybackCDN).accessibilityHint("获取最近观看视频的播放地址进行测试，不会开始播放")
                if let playbackCDNProbeMessage {
                    Text(playbackCDNProbeMessage).font(.caption).foregroundStyle(.secondary)
                }
                playbackCDNProbeSummary
                playbackURLPreferenceSummary
            } else {
                let cdnTitle =
                    libraryStore.playbackCDNPreference == .automatic ? "智能选择" : libraryStore.playbackCDNPreference.title
                let networkTitle =
                    libraryStore.playbackNetworkAddressFamilyPreference == .automatic
                    ? "自动网络" : libraryStore.playbackNetworkAddressFamilyPreference.title
                HStack(spacing: 8) {
                    MineSettingsLabel("当前线路")
                    Spacer(minLength: 8)
                    Text("\(cdnTitle) · \(networkTitle) · 蜂窝 B 站域名优先").font(.caption).foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing).lineLimit(2)
                }
            }
        } header: {
            MineSettingsSectionHeader(
                "高级播放设置",
                info: showsAdvancedPlaybackSettings ? "高级选项会影响播放线路、播放来源和诊断信息；不确定时保持自动即可。" : "遇到地区网络异常或需要诊断时再打开。")
        }
    }
    private var developerDiagnosticsSection: some View {
        Section("播放与网络诊断") {
            MineSettingsToggle(
                "播放性能诊断", get: { libraryStore.playerPerformanceOverlayEnabled },
                set: { libraryStore.setPlayerPerformanceOverlayEnabled($0) })
            MineSettingsToggle(
                "后台播放诊断日志",
                info: "不显示画面浮层，仅在后台循环记录关键播放与异常日志（上限 1.5 MB，不含隐私），方便定位偶发问题",
                get: { libraryStore.backgroundDiagnosticsLogEnabled },
                set: { libraryStore.setBackgroundDiagnosticsLogEnabled($0) })
                .accessibilityIdentifier("mine.settings.playback.backgroundDiagnosticsLog")
            MineSettingsToggle(
                "显示首帧耗时角标",
                info: "在播放器右上角显示轻量首帧耗时胶囊，点按可查看完整启动链路诊断。",
                get: { libraryStore.showsFirstFrameTimingHUD },
                set: { libraryStore.setShowsFirstFrameTimingHUD($0) })
                .accessibilityIdentifier("mine.settings.playback.showsFirstFrameTimingHUD")
            Button {
                Haptics.light()
                av1HardwareDecodeProbe = PlaybackCodecPolicy.av1HardwareDecodeProbe
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    isShowingAV1HardwareDecodeResult.toggle()
                }
                if isShowingAV1HardwareDecodeResult {
                    AccessibilityNotification.Announcement(
                        "AV1 硬解检测：\(av1HardwareDecodeProbe.settingsStatusTitle)。\(av1HardwareDecodeProbe.detail)"
                    ).post()
                }
            } label: {
                HStack(spacing: 8) {
                    MineSettingsLabel("检测 AV1 硬解")
                    Spacer(minLength: 8)
                    Text(av1HardwareDecodeProbe.settingsStatusTitle).foregroundStyle(.secondary)
                    Image(systemName: isShowingAV1HardwareDecodeResult ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }
            if PlaybackDiagnosticsPresentationPolicy.usesInlineAV1HardwareProbeDetail && isShowingAV1HardwareDecodeResult {
                HStack(alignment: .top, spacing: 8) {
                    Image(
                        systemName: av1HardwareDecodeProbe.isSupported
                            ? "checkmark.circle.fill" : "info.circle.fill"
                    )
                    .foregroundStyle(av1HardwareDecodeProbe.isSupported ? Color.green : Color.orange)
                    .accessibilityHidden(true)
                    Text(av1HardwareDecodeProbe.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 2)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("mine.settings.playback.av1InlineDetail")
            }
            NavigationLink {
                PlayerPerformanceLogView().bottomBarBackButton()
            } label: {
                PlainSettingsNavigationRow(title: "启动链路性能日志", subtitle: "首帧、准备和缓冲")
            }
            NavigationLink {
                PlaybackRecoveryTestSavedReportView().bottomBarBackButton()
            } label: {
                PlainSettingsNavigationRow(title: "自动恢复测试报告", subtitle: "查看并复制最近一轮自动测试结果")
            }
            NavigationLink {
                DanmakuStabilityDiagnosticsPage().navigationTitle("弹幕稳定性巡检报告")
                    .navigationBarTitleDisplayMode(.inline).bottomBarBackButton()
            } label: {
                PlainSettingsNavigationRow(title: "弹幕稳定性巡检报告", subtitle: "查看并复制最近一轮弹幕帧率、预热命中率与压测结果")
            }
            ForEach(Array(PlaybackPerformanceTestVideo.fixedSamples.enumerated()), id: \.element.id) { index, video in
                NavigationLink {
                    PlaybackPerformanceTestVideoView(testVideo: video).bottomBarBackButton()
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        MineSettingsLabel("测试视频 \(index + 1)")
                        Text(video.title).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
            }
            MineSettingsToggle(
                "旋转帧报告", get: { libraryStore.videoRotationFrameReportOverlayEnabled },
                set: { libraryStore.setVideoRotationFrameReportOverlayEnabled($0) })
            MineSettingsToggle(
                "视频详情导航时延诊断", get: { libraryStore.videoDetailNavigationLatencyDiagnosticsEnabled },
                set: { isEnabled in
                    if isEnabled { PlaybackDetailPerformanceMonitor.shared.clear() }
                    libraryStore.setVideoDetailNavigationLatencyDiagnosticsEnabled(isEnabled)
                })
            MineSettingsToggle(
                "播放控件边缘遮罩", get: { libraryStore.playerControlEdgeScrimEnabled },
                set: { libraryStore.setPlayerControlEdgeScrimEnabled($0) })
            MineSettingsToggle(
                "视频详情网络诊断", get: { libraryStore.showsVideoDetailNetworkDiagnosticsButton },
                set: { libraryStore.setShowsVideoDetailNetworkDiagnosticsButton($0) })
        }
    }
    private var activePlaybackCDNProbeSnapshot: PlaybackCDNProbeSnapshot? {
        if let playbackCDNSettingsSnapshot,
            playbackCDNSettingsIdentity == libraryStore.currentPlaybackCDNProbeDisplayIdentity
        {
            return playbackCDNSettingsSnapshot
        }
        return libraryStore.playbackCDNProbeSnapshotForCurrentContext
    }
    private var playbackCDNProbeRefreshIntervalTitle: String {
        let minutes = libraryStore.playbackCDNProbeRefreshIntervalMinutes
        return minutes >= 60 && minutes.isMultiple(of: 60) ? "\(minutes / 60) 小时" : "\(minutes) 分钟"
    }
    @ViewBuilder private var playbackCDNProbeSummary: some View {
        if let snapshot = activePlaybackCDNProbeSnapshot {
            let expired = snapshot.isExpired(freshnessInterval: libraryStore.playbackCDNProbeRefreshInterval)
            VStack(alignment: .leading, spacing: 8) {
                if let recommendation = snapshot.recommendedPreference,
                    let result = snapshot.result(for: recommendation)
                {
                    HStack {
                        Label(recommendation.title, systemImage: "checkmark.seal")
                        Spacer()
                        Text(result.formattedMetricsSummary).monospacedDigit()
                    }.font(.caption).foregroundStyle(.secondary)
                }
                Text("上次测速 \(snapshot.probedAt.formatted(date: .abbreviated, time: .shortened))").font(.caption2)
                    .foregroundStyle(expired ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                if snapshot.isWeakReferenceOnly {
                    Label("本次没有真实播放地址，只是 Host 连通性弱参考；403/959 不代表真实播放失败。", systemImage: "exclamationmark.triangle").font(
                        .caption2
                    ).foregroundStyle(.orange)
                }
                if libraryStore.playbackCDNPreference == .automatic,
                    let activeRecommendation = libraryStore.automaticPlaybackCDNRecommendation
                {
                    Label("测速参考 \(activeRecommendation.title)", systemImage: "bolt.horizontal").font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if libraryStore.playbackNetworkAddressFamilyPreference != .automatic {
                    Label(
                        "协议偏好 \(libraryStore.playbackNetworkAddressFamilyPreference.title)",
                        systemImage: "point.3.connected.trianglepath.dotted"
                    ).font(.caption2).foregroundStyle(.secondary)
                }
                if expired {
                    Label(
                        "CDN 测速结果已超过 \(playbackCDNProbeRefreshIntervalTitle)，建议重新测速",
                        systemImage: "clock.badge.exclamationmark"
                    ).font(.caption2).foregroundStyle(.orange)
                }
                DisclosureGroup(isExpanded: $isShowingPlaybackCDNProbeDetails) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(snapshot.results) { result in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text(result.preference.title).lineLimit(1)
                                    Spacer()
                                    Text(result.formattedMetricsSummary).monospacedDigit()
                                }.font(.caption)
                                HStack(spacing: 6) {
                                    Text(result.userFacingStatus)
                                    if let httpStatusTitle = result.httpStatusTitle { Text(httpStatusTitle) }
                                    if result.hostWasRewritten { Text("已重写 Host") }
                                    if result.isWeakReference { Text("弱参考") }
                                }.font(.caption2).lineLimit(2)
                                if let probedHost = result.probedHost {
                                    Text(
                                        [probedHost, result.probePathDescription].compactMap { $0 }.joined(
                                            separator: " · ")
                                    ).font(.caption2).lineLimit(2).foregroundStyle(.secondary)
                                }
                            }.foregroundStyle(.secondary)
                        }
                    }.padding(.top, 4)
                } label: {
                    Label("CDN 测速排行", systemImage: "list.number").font(.caption)
                }
            }.padding(.vertical, 2)
        }
    }
    @ViewBuilder private var playbackURLPreferenceSummary: some View {
        if let bestSnapshot = playbackURLPreferenceSnapshots.first {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    MineSettingsLabel("短前缀探测参考（非长流）").font(.caption.weight(.semibold))
                    Spacer(minLength: 8)
                    Text(bestSnapshot.host).font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                }
                Text(PlaybackNetworkDiagnosticFormat.shortPrefixProbeNoticeText).font(.caption2).foregroundStyle(
                    .secondary)
                DisclosureGroup(isExpanded: $isShowingPlaybackURLPreferenceDetails) {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(playbackURLPreferenceSnapshots) { snapshot in
                            let kbps = snapshot.averageKilobytesPerSecond
                            let speed =
                                kbps <= 0
                                ? "吞吐 -"
                                : (kbps >= 1024 ? String(format: "%.1f MB/s", Double(kbps) / 1024) : "\(kbps) KB/s")
                            let ageText = PlaybackNetworkDiagnosticFormat.formattedAge(snapshot.lastUpdatedAt)
                            let freshness =
                                PlaybackNetworkDiagnosticFormat.isHistoricalEntryStale(snapshot.lastUpdatedAt)
                                ? "历史记录 · \(ageText)" : "最近 \(ageText)"
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 8) {
                                    Text(snapshot.host).font(.caption.monospaced()).lineLimit(1)
                                    Spacer(minLength: 8)
                                    Text("\(snapshot.averageMilliseconds) ms").font(.caption.monospacedDigit())
                                }
                                HStack(spacing: 8) {
                                    Text(snapshot.networkTitle)
                                    Text(speed)
                                    Text("失败 \(snapshot.failureRatePercent)%")
                                    Text("\(snapshot.attemptCount) 样本")
                                }.font(.caption2).foregroundStyle(snapshot.failureCount > 0 ? .orange : .secondary)
                                    .lineLimit(1)
                                Text("\(freshness) · \(snapshot.lastUpdatedAt.formatted(date: .abbreviated, time: .shortened))")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }.padding(.vertical, 3)
                        }
                    }.padding(.top, 4)
                } label: {
                    MineSettingsLabel(PlaybackNetworkDiagnosticFormat.shortPrefixProbeSectionTitle).font(.caption)
                }
            }.padding(.vertical, 2)
        }
    }
    private func resetPlaybackCDNProbeDisplayIfNeeded(_ identity: SharedPlaybackCDNLiveProbeOwner.DisplayIdentity) {
        guard let previous = playbackCDNSettingsIdentity, previous != identity else { return }
        let wasProbing = isProbingPlaybackCDN
        playbackCDNProbeTask?.cancel(); playbackCDNProbeTask = nil
        isProbingPlaybackCDN = false; playbackCDNSettingsSnapshot = nil; playbackCDNSettingsIdentity = nil
        playbackCDNProbeMessage = wasProbing ? "测速环境已改变，请重新测试 CDN。" : nil
    }
    private func startPlaybackCDNProbe(isAutomatic: Bool) {
        guard !isProbingPlaybackCDN else { return }
        let resolved = libraryStore.resolvedPlaybackCDNProbeVideo
        guard let probeToken = PlaybackCDNProbeCoordinator.shared.beginManualProbe(libraryStore: libraryStore) else {
            playbackCDNProbeMessage = "正在启动或已有测速任务，请稍后重试。"; return
        }
        let displayIdentity = libraryStore.currentPlaybackCDNProbeDisplayIdentity
        let addressFamilyPreference = libraryStore.playbackNetworkAddressFamilyPreference
        let depth: PlaybackCDNProbeDepth = isAutomatic ? .adaptiveThroughput : .fullThroughput
        isProbingPlaybackCDN = true
        playbackCDNProbeMessage = resolved.isFallbackSample ? "正在使用公开样本视频测试 CDN 吞吐与延迟…" : "正在使用最近观看视频的播放地址测试 CDN…"
        if !isAutomatic || playbackCDNSettingsIdentity != displayIdentity {
            playbackCDNSettingsSnapshot = nil
        }
        playbackCDNSettingsIdentity = displayIdentity
        playbackCDNProbeTask?.cancel()
        playbackCDNProbeTask = Task { @MainActor in
            defer {
                PlaybackCDNProbeCoordinator.shared.endManualProbe(probeToken)
                if !Task.isCancelled {
                    isProbingPlaybackCDN = false
                    playbackCDNProbeTask = nil
                }
            }
            do {
                let authorized: @MainActor @Sendable () -> Bool = {
                    PlaybackCDNProbeCoordinator.shared.manualProbeAuthorized(probeToken, libraryStore: libraryStore)
                }
                let snapshot = try await PlaybackCDNProbeService.$isAuthorized.withValue(authorized) {
                    try await PlaybackCDNSettingsProbe.run(
                        video: resolved.video, addressFamilyPreference: addressFamilyPreference, depth: depth,
                        fetchPlayURL: { [api] video in try await api.fetchPlayURLUncached(bvid: video.bvid, cid: video.cid) })
                }
                try Task.checkCancellation()
                guard playbackCDNSettingsIdentity == displayIdentity,
                      libraryStore.currentPlaybackCDNProbeDisplayIdentity == displayIdentity else { return }
                guard authorized() else {
                    playbackCDNProbeMessage = "网络或协议设置已改变，请重新测试 CDN。"
                    return
                }
                guard libraryStore.commitPlaybackCDNProbeSnapshot(snapshot, token: probeToken) else {
                    playbackCDNProbeMessage = "网络或协议设置已改变，请重新测试 CDN。"
                    return
                }
                playbackCDNSettingsSnapshot = snapshot
                playbackCDNSettingsIdentity = displayIdentity
                if let preference = snapshot.recommendedPreference, let result = snapshot.result(for: preference) {
                    let sourceText = resolved.isFallbackSample ? "公开样本视频" : "最近观看视频"
                    playbackCDNProbeMessage =
                        "已使用\(sourceText)测速：推荐 \(preference.title)，\(result.formattedMetricsSummary)"
                } else {
                    playbackCDNProbeMessage = "未找到可用 CDN，已保留当前设置"
                }
                refreshPlaybackURLPreferenceSnapshots()
            } catch { if !Task.isCancelled, playbackCDNSettingsIdentity == displayIdentity,
                         libraryStore.currentPlaybackCDNProbeDisplayIdentity == displayIdentity {
                playbackCDNProbeMessage = "CDN 测试未完成：\(error.localizedDescription)"
            } }
        }
    }
    private func refreshPlaybackURLPreferenceSnapshots() {
        playbackURLPreferenceSnapshots = PlaybackURLPreferenceStore.shared.rankedSnapshots(limit: 8)
    }
    private func commitPlaybackCustomCDNHost() {
        let trimmedHost = playbackCustomCDNHostDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else {
            playbackCustomCDNHostDraft = ""
            libraryStore.setPlaybackCustomCDNHost(nil)
            return
        }
        guard let normalizedHost = PlaybackCDNPreference.normalizedCustomHost(trimmedHost) else { return }
        playbackCustomCDNHostDraft = normalizedHost
        libraryStore.setPlaybackCustomCDNHost(normalizedHost)
        libraryStore.setPlaybackCDNPreference(.custom)
    }
}

@MainActor final class PlaybackCDNSelectionViewModel: ObservableObject {
    @Published var probeScope: PlaybackCDNProbeScope = .domestic
    @Published var isProbing = false
    @Published var completedCount = 0
    @Published var totalCount = 0
    @Published private(set) var liveResultsByPreference: [PlaybackCDNPreference: PlaybackCDNProbeResult] = [:]
    private var liveRunIdentity: SharedPlaybackCDNLiveProbeOwner.DisplayIdentity?
    @Published var probeMessage: String?
    @Published var customHostDraft = ""
    private var probeTask: Task<Void, Never>?
    deinit { probeTask?.cancel() }
    func syncInitialState(from libraryStore: LibraryStore) {
        customHostDraft = libraryStore.playbackCustomCDNHost ?? ""
        resetForChangedContext(libraryStore.currentPlaybackCDNProbeDisplayIdentity)
    }
    func bindLiveResults(to identity: SharedPlaybackCDNLiveProbeOwner.DisplayIdentity) {
        liveRunIdentity = identity
        liveResultsByPreference.removeAll(keepingCapacity: true)
    }
    @discardableResult func receiveLiveResult(_ result: PlaybackCDNProbeResult,
        identity: SharedPlaybackCDNLiveProbeOwner.DisplayIdentity,
        current: SharedPlaybackCDNLiveProbeOwner.DisplayIdentity, authorized: Bool) -> Bool {
        guard authorized, liveRunIdentity == identity, identity == current else { return false }
        liveResultsByPreference[result.preference] = result
        return true
    }
    func resetForChangedContext(_ identity: SharedPlaybackCDNLiveProbeOwner.DisplayIdentity) {
        guard let previous=liveRunIdentity, previous != identity else { return }
        let wasProbing = isProbing
        stopProbe(); liveRunIdentity = nil; liveResultsByPreference.removeAll(keepingCapacity: true)
        completedCount = 0; totalCount = 0
        probeMessage = wasProbing ? "测速环境已改变，请重新测速。" : nil
    }
    func currentLiveResults(libraryStore: LibraryStore) -> [PlaybackCDNPreference: PlaybackCDNProbeResult] {
        liveRunIdentity == libraryStore.currentPlaybackCDNProbeDisplayIdentity ? liveResultsByPreference : [:]
    }
    func isCurrentProbe(libraryStore: LibraryStore) -> Bool {
        isProbing && liveRunIdentity == libraryStore.currentPlaybackCDNProbeDisplayIdentity
    }
    func startProbe(libraryStore: LibraryStore, api: BiliAPIClient) {
        guard !isProbing else { return }
        let resolved = libraryStore.resolvedPlaybackCDNProbeVideo
        guard let probeToken = PlaybackCDNProbeCoordinator.shared.beginManualProbe(libraryStore: libraryStore) else {
            probeMessage = "正在启动或已有测速任务，请稍后重试。"; return
        }
        let displayIdentity = libraryStore.currentPlaybackCDNProbeDisplayIdentity
        let addressFamilyPreference = libraryStore.playbackNetworkAddressFamilyPreference
        let scope = probeScope
        let candidates = scope.candidates
        isProbing = true
        completedCount = 0
        totalCount = candidates.count
        bindLiveResults(to: displayIdentity)
        probeMessage =
            resolved.isFallbackSample
            ? "正在使用公开样本视频测速 \(scope.title)（\(candidates.count) 条）…"
            : "正在使用最近观看视频测速 \(scope.title)（\(candidates.count) 条）…"
        probeTask?.cancel()
        probeTask = Task { [weak self, weak libraryStore, api] in
            defer {
                PlaybackCDNProbeCoordinator.shared.endManualProbe(probeToken)
                if let self, !Task.isCancelled {
                    self.isProbing = false
                    self.probeTask = nil
                }
            }
            do {
                let authorized: @MainActor @Sendable () -> Bool = { [weak libraryStore] in
                    guard let libraryStore else { return false }
                    return PlaybackCDNProbeCoordinator.shared.manualProbeAuthorized(probeToken, libraryStore: libraryStore)
                }
                let snapshot = try await PlaybackCDNProbeService.$isAuthorized.withValue(authorized) {
                    try await PlaybackCDNSettingsProbe.run(
                    video: resolved.video, addressFamilyPreference: addressFamilyPreference, scope: scope,
                    depth: .fullThroughput,
                    onProgress: { [weak self, weak libraryStore] result in
                        await MainActor.run {
                            guard let self, let libraryStore, !Task.isCancelled,
                                self.receiveLiveResult(result, identity: displayIdentity,
                                    current: libraryStore.currentPlaybackCDNProbeDisplayIdentity,
                                    authorized: authorized()) else { return }
                            self.completedCount = min(self.completedCount + 1, self.totalCount)
                        }
                    }, fetchPlayURL: { video in try await api.fetchPlayURLUncached(bvid: video.bvid, cid: video.cid) })
                }
                try Task.checkCancellation()
                guard let self, let libraryStore else { return }
                guard self.liveRunIdentity == displayIdentity,
                      libraryStore.currentPlaybackCDNProbeDisplayIdentity == displayIdentity else { return }
                guard authorized() else {
                    self.probeMessage = "网络或协议设置已变更，请重新测速。"
                    return
                }
                let merged = self.mergedSnapshot(
                    from: snapshot, existing: libraryStore.playbackCDNProbeSnapshotForCurrentContext)
                guard libraryStore.commitPlaybackCDNProbeSnapshot(
                    snapshot, displaySnapshot: merged, token: probeToken)
                else {
                    self.probeMessage = "网络或协议设置已变更，请重新测速。"
                    return
                }
                for result in snapshot.results {
                    // The synchronous commit above consumed the authorized token.
                    self.receiveLiveResult(result, identity: displayIdentity,
                        current: libraryStore.currentPlaybackCDNProbeDisplayIdentity, authorized: true)
                }
                if let recommended = merged.recommendedPreference, let best = merged.result(for: recommended) {
                    let sourceText = resolved.isFallbackSample ? "公开样本" : "最近观看视频"
                    self.probeMessage = "已完成（\(sourceText)）：最快 \(recommended.title)（\(best.formattedMetricsSummary)）"
                } else {
                    self.probeMessage = "测速完成，未发现可用线路，已保留当前设置。"
                }
            } catch { if let self, let libraryStore, !Task.isCancelled, self.liveRunIdentity == displayIdentity,
                         libraryStore.currentPlaybackCDNProbeDisplayIdentity == displayIdentity {
                self.probeMessage = "测速未完成：\(error.localizedDescription)"
            } }
        }
    }
    func stopProbe() {
        probeTask?.cancel()
        probeTask = nil
        if isProbing {
            isProbing = false
            probeMessage = "已停止测速（已完成 \(completedCount)/\(totalCount)）"
        }
    }
    func commitCustomHost(libraryStore: LibraryStore) {
        let trimmed = customHostDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            customHostDraft = ""
            libraryStore.setPlaybackCustomCDNHost(nil)
            return
        }
        guard let normalized = PlaybackCDNPreference.normalizedCustomHost(trimmed) else { return }
        customHostDraft = normalized
        libraryStore.setPlaybackCustomCDNHost(normalized)
        libraryStore.setPlaybackCDNPreference(.custom)
    }
    func result(for preference: PlaybackCDNPreference, libraryStore: LibraryStore) -> PlaybackCDNProbeResult? {
        currentLiveResults(libraryStore: libraryStore)[preference]
            ?? libraryStore.playbackCDNProbeSnapshotForCurrentContext?.result(for: preference)
    }
    func fastestActionableResult(libraryStore: LibraryStore) -> PlaybackCDNProbeResult? {
        var combined = [PlaybackCDNPreference: PlaybackCDNProbeResult]()
        if let snapshot = libraryStore.playbackCDNProbeSnapshotForCurrentContext {
            for item in snapshot.results { combined[item.preference] = item }
        }
        for (key, value) in currentLiveResults(libraryStore: libraryStore) { combined[key] = value }
        return PlaybackCDNProbeService.sortedResults(Array(combined.values)).first(
            where: \.isActionableForPlaybackRecommendation)
    }
    private func mergedSnapshot(from fresh: PlaybackCDNProbeSnapshot, existing: PlaybackCDNProbeSnapshot?)
        -> PlaybackCDNProbeSnapshot
    {
        guard let existing else { return fresh }
        var byPreference = Dictionary(uniqueKeysWithValues: existing.results.map { result in
            var carried = result
            carried.verifiedAt = carried.verifiedAt ?? existing.probedAt
            return (carried.preference, carried)
        })
        for result in fresh.results { byPreference[result.preference] = result }
        let sorted = PlaybackCDNProbeService.sortedResults(Array(byPreference.values))
        let candidate = PlaybackCDNProbeSnapshot(
            probedAt: fresh.probedAt,
            recommendedPreference: nil,
            results: sorted)
        return PlaybackCDNProbeSnapshot(
            probedAt: fresh.probedAt,
            recommendedPreference: candidate.freshActionableResults(at: fresh.probedAt).first?.preference,
            results: sorted)
    }
}

nonisolated enum PlaybackCDNStatusVisualPolicy {
    struct StatusIndicator: Equatable {
        let systemImage: String
        let accessibilityState: String
    }
    static func indicator(
        didSucceed: Bool, isThrottledThroughput: Bool, isWeakReference: Bool, isCandidateCompatible: Bool
    ) -> StatusIndicator {
        if didSucceed {
            if isThrottledThroughput {
                return StatusIndicator(systemImage: "tortoise.fill", accessibilityState: "带宽偏低")
            }
            if isWeakReference {
                return StatusIndicator(systemImage: "info.circle", accessibilityState: "弱参考")
            }
            return StatusIndicator(systemImage: "checkmark.circle.fill", accessibilityState: "线路畅通")
        }
        return isCandidateCompatible
            ? StatusIndicator(systemImage: "minus.circle", accessibilityState: "暂未测速")
            : StatusIndicator(systemImage: "exclamationmark.triangle.fill", accessibilityState: "线路异常")
    }
}

struct PlaybackCDNSelectionSettingsView: View {
    @ObservedObject var libraryStore: LibraryStore
    let api: BiliAPIClient
    @StateObject private var viewModel = PlaybackCDNSelectionViewModel()
    var body: some View {
        List {
            liveSessionRoutingSection
            probeControlSection
            ForEach([PlaybackCDNGroup.smart, .domestic, .overseas], id: \.title) { group in
                Section {
                    ForEach(PlaybackCDNPreference.preferences(in: group)) { cdnRow(for: $0) }
                } header: {
                    MineSettingsSectionHeader(group.title, info: group.footer)
                }
            }
            customSection
            Section("线路策略") {
                MineSettingsToggle("排除 MCDN 线路", info: "开启时视频和音频均不使用 MCDN 地址；关闭后允许接口下发的 MCDN 备用地址。",
                    get: { libraryStore.excludeBiliMCDN }, set: { libraryStore.setExcludeBiliMCDN($0) })
                    .accessibilityIdentifier("mine.settings.playback.excludeBiliMCDN")
                MineSettingsToggle(
                    "慢速 estgoss 同源镜像加速",
                    info: "仅当线路仅有慢速 estgoss 对象存储节点时，尝试同云厂商高速镜像；不跨云改写，异常自动回退原地址（默认关闭）。",
                    get: { libraryStore.allowSameOriginEstgMirrorAcceleration },
                    set: { libraryStore.setAllowSameOriginEstgMirrorAcceleration($0) })
                    .accessibilityIdentifier("mine.settings.playback.sameOriginEstgMirror")
            }
            Section("国内地区偏好") {
                MineRegionalProvinceCDNEditor(
                    read: { libraryStore.regionalCDNPreference(for: $0) },
                    save: { libraryStore.setRegionalCDNPreference($0, for: $1) },
                    tint: libraryStore.appTintColor)
            }
            Section("音频线路") {
                MineSettingsToggle(
                    "音频不跟随手动 CDN", info: "音频改用接口下发的纯净备用镜像，可减少部分视频无声或 403。", get: { libraryStore.prefersBackupAudioURL },
                    set: { libraryStore.setPrefersBackupAudioURL($0) })
            }
        }.tint(libraryStore.appTintColor).listStyle(.insetGrouped).standardPageHorizontalContentMargins()
            .nativeTopScrollEdgeEffect().visibleInlineNavigationTitle("播放线路与 CDN").task {
                viewModel.syncInitialState(from: libraryStore)
            }.onChange(of: libraryStore.playbackCustomCDNHost) { _, host in viewModel.customHostDraft = host ?? "" }
            .onChange(of: libraryStore.currentPlaybackCDNProbeDisplayIdentity) { _, _ in
                viewModel.resetForChangedContext(libraryStore.currentPlaybackCDNProbeDisplayIdentity)
            }.onDisappear { viewModel.stopProbe() }
    }
    private var liveSessionRoutingSection: some View {
        let scope = PlaybackCDNRouteHealthScope.current()
        let topOrigins = PlaybackCDNRouteHealthStore.shared.topHealthyPreconnectOrigins(scope: scope, limit: 3)
        let topEntries: [(host: String, ms: Int?, samples: Int)] = topOrigins.compactMap { url in
            guard let host = url.host else { return nil }
            let summary = PlaybackCDNRouteHealthStore.shared.summary(host: host, scope: scope)
            return (host, summary.averageStartupMilliseconds, summary.trustedSamples)
        }
        let learnedRegion = PlaybackCDNRouteHealthStore.shared.learnedRegionalPreference(scope: scope)
        let zoneProfile = BiliFirstPartyZoneLookup.shared.cachedProfile(scope: scope)
        let zoneSummaryText: String = {
            var parts: [String] = []
            if let province = zoneProfile?.province, !province.isEmpty {
                parts.append(province)
            }
            if let carrier = zoneProfile?.operatorHint {
                let carrierName: String = switch carrier {
                case .telecom: "电信"
                case .unicom: "联通"
                case .mobile: "移动"
                }
                parts.append(carrierName)
            }
            return parts.isEmpty ? "待播放后自动识别" : parts.joined(separator: " · ")
        }()
        let regionalHitSummary: String = learnedRegion.regionCodes.isEmpty
            ? "未下发省内 cn-* 节点，已按实测延迟优选高速镜像"
            : "已命中 \(learnedRegion.displayTitle)"
        return Section {
            if topEntries.isEmpty {
                Text("本会话暂无实测节点，播放视频后会自动记录最快已签发线路。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(topEntries.enumerated()), id: \.element.host) { index, item in
                    HStack(spacing: 8) {
                        Text("#\(index + 1)")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(index == 0 ? libraryStore.appTintColor : .secondary)
                            .frame(width: 22, alignment: .leading)
                        Text(Self.shortHostLabel(item.host))
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        if let ms = item.ms {
                            Text("\(ms) ms")
                                .font(.caption.monospacedDigit().weight(.medium))
                                .foregroundStyle(ms < 180 ? .green : (ms < 250 ? .orange : .secondary))
                        } else {
                            Text("健康")
                                .font(.caption)
                                .foregroundStyle(.green)
                        }
                    }
                }
            }
            HStack(spacing: 8) {
                MineSettingsLabel("地区节点命中")
                Spacer(minLength: 8)
                Text(regionalHitSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
            }
            HStack(spacing: 8) {
                MineSettingsLabel("网络出口摘要")
                Spacer(minLength: 8)
                Text(zoneSummaryText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
            }
        } header: {
            MineSettingsSectionHeader(
                "本会话实时路由",
                info: "仅统计当前网络下 B 站实际签发并播放验证过的节点（不展示 IP）；慢镜像会被自动沉底。")
        }
    }
    private static func shortHostLabel(_ host: String) -> String {
        if let range = host.range(of: ".bilivideo.", options: .caseInsensitive) {
            return String(host[..<range.lowerBound])
        }
        return host
    }
    private var probeControlSection: some View {
        Section {
            HStack(spacing: 8) {
                MineSettingsLabel("当前生效")
                Spacer(minLength: 8)
                Text(activeSelectionSummary).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(
                    .trailing
                ).lineLimit(2)
            }
            Picker("测速范围", selection: $viewModel.probeScope) {
                ForEach(PlaybackCDNProbeScope.allCases) { scope in Text(scope.title).tag(scope) }
            }.pickerStyle(.segmented).disabled(viewModel.isProbing)
            Button {
                if viewModel.isProbing {
                    viewModel.stopProbe()
                } else {
                    viewModel.startProbe(libraryStore: libraryStore, api: api)
                }
            } label: {
                HStack(spacing: 8) {
                    MineSettingsLabel(
                        viewModel.isProbing
                            ? "停止测速（\(viewModel.completedCount)/\(viewModel.totalCount)）"
                            : "一键测速（\(viewModel.probeScope.title)）")
                    Spacer()
                    if viewModel.isProbing { ProgressView().controlSize(.small) }
                }
            }
            if let fastest = viewModel.fastestActionableResult(libraryStore: libraryStore),
                fastest.preference != libraryStore.playbackCDNPreference
            {
                Button {
                    libraryStore.setPlaybackCDNPreference(fastest.preference)
                } label: {
                    HStack(spacing: 8) {
                        MineSettingsLabel("切到最快：\(fastest.preference.title)")
                        Spacer(minLength: 8)
                        Text(fastest.formattedMetricsSummary).font(.caption.monospacedDigit()).foregroundStyle(.green)
                    }
                }
            }
            if let message = viewModel.probeMessage { Text(message).font(.caption).foregroundStyle(.secondary) }
        } header: {
            MineSettingsSectionHeader(
                "CDN 测速", info: "测速通过拉取轻量真实视频分段（Wi-Fi 512 KB / 蜂窝 256 KB）同时评估延迟与真实吞吐，点击下方任意线路即可直接切换。")
        }
    }
    private var customSection: some View {
        let trimmed = viewModel.customHostDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = PlaybackCDNPreference.normalizedCustomHost(viewModel.customHostDraft)
        return Section {
            if PlaybackCDNPreference.custom.isManualHost { cdnRow(for: .custom) }
            TextField("upos-sz-mirrorali.bilivideo.com", text: $viewModel.customHostDraft).textInputAutocapitalization(
                .never
            ).autocorrectionDisabled().keyboardType(.URL).onSubmit {
                viewModel.commitCustomHost(libraryStore: libraryStore)
            }
            if let normalized {
                LabeledContent("规范 Host", value: normalized).font(.caption).foregroundStyle(.secondary)
            } else if !trimmed.isEmpty {
                MineSettingsLabel("Host 格式无效").font(.caption).foregroundStyle(.orange)
            }
            Button {
                viewModel.commitCustomHost(libraryStore: libraryStore)
            } label: {
                MineSettingsLabel(trimmed.isEmpty ? "清除自定义 CDN" : "保存并启用自定义 CDN")
            }.disabled(!trimmed.isEmpty && normalized == nil)
        } header: {
            MineSettingsSectionHeader(PlaybackCDNGroup.custom.title, info: PlaybackCDNGroup.custom.footer)
        }
    }
    private func cdnRow(for preference: PlaybackCDNPreference) -> some View {
        let isSelected = libraryStore.playbackCDNPreference == preference
        let result = viewModel.result(for: preference, libraryStore: libraryStore)
        let isPending =
            viewModel.isCurrentProbe(libraryStore: libraryStore) && viewModel.probeScope.candidates.contains(preference)
            && viewModel.currentLiveResults(libraryStore: libraryStore)[preference] == nil
        let indicator = result.map {
            PlaybackCDNStatusVisualPolicy.indicator(
                didSucceed: $0.didSucceed, isThrottledThroughput: $0.isThrottledThroughput,
                isWeakReference: $0.isWeakReference, isCandidateCompatible: $0.isCandidateCompatible)
        }
        return Button {
            libraryStore.setPlaybackCDNPreference(preference)
        } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(preference.title).foregroundStyle(.primary).lineLimit(1)
                        if libraryStore.playbackCDNPreference == .automatic,
                            libraryStore.automaticPlaybackCDNRecommendation == preference
                        {
                            Text("当前优选").font(.caption2.weight(.medium)).padding(.horizontal, 6).padding(.vertical, 2)
                                .background(libraryStore.appTintColor.opacity(0.14), in: Capsule()).foregroundStyle(
                                    libraryStore.appTintColor)
                        } else if libraryStore.playbackCDNPreference == .automatic,
                            libraryStore.expiredPlaybackCDNRecommendation == preference
                        {
                            Text("历史参考（已过期）").font(.caption2.weight(.medium)).padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Color(.secondarySystemFill), in: Capsule()).foregroundStyle(.secondary)
                        }
                    }
                    if let subtitle = rowSubtitle(for: preference, result: result) {
                        Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                Spacer(minLength: 8)
                if isPending {
                    ProgressView().controlSize(.small)
                } else if preference == .automatic, let recommended = libraryStore.automaticPlaybackCDNRecommendation,
                    let recommendedResult = viewModel.result(for: recommended, libraryStore: libraryStore)
                {
                    Text(recommendedResult.formattedMetricsSummary).font(.caption.monospacedDigit()).foregroundStyle(
                        .secondary
                    ).lineLimit(1)
                } else if let result, preference.isManualHost {
                    HStack(spacing: 4) {
                        if let indicator {
                            Image(systemName: indicator.systemImage).font(.caption2.weight(.semibold))
                                .accessibilityHidden(true)
                        }
                        Text(result.formattedMetricsSummary).font(.caption.monospacedDigit()).lineLimit(1)
                    }.foregroundStyle(metricColor(for: result))
                }
                if isSelected {
                    Image(systemName: "checkmark").font(.footnote.weight(.semibold)).foregroundStyle(
                        libraryStore.appTintColor
                    ).accessibilityHidden(true)
                }
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityElement(children: .ignore).accessibilityLabel(preference.title)
            .accessibilityValue(cdnAccessibilityValue(preference: preference, result: result, indicator: indicator, isSelected: isSelected))
            .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
    private func cdnAccessibilityValue(
        preference: PlaybackCDNPreference, result: PlaybackCDNProbeResult?,
        indicator: PlaybackCDNStatusVisualPolicy.StatusIndicator?, isSelected: Bool
    ) -> String {
        var parts = [String]()
        if isSelected { parts.append("已选中") }
        if let indicator { parts.append(indicator.accessibilityState) }
        if let result, preference.isManualHost { parts.append(result.formattedMetricsSummary) }
        return parts.joined(separator: "，")
    }
    private func rowSubtitle(for preference: PlaybackCDNPreference, result: PlaybackCDNProbeResult?) -> String? {
        guard let host = preference.host else { return preference.detail }
        if let result, !result.didSucceed, !result.isCandidateCompatible {
            return "\(host) · \(result.userFacingStatus)"
        }
        if let result, result.isThrottledThroughput { return "\(host) · 带宽偏低" }
        return host
    }
    private func metricColor(for result: PlaybackCDNProbeResult) -> Color {
        if result.didSucceed {
            return result.isThrottledThroughput ? .orange : (result.isWeakReference ? .secondary : .green)
        }
        return result.isCandidateCompatible ? .secondary : .orange
    }
    private var activeSelectionSummary: String {
        if libraryStore.playbackCDNPreference == .automatic {
            if let recommended = libraryStore.automaticPlaybackCDNRecommendation {
                if let result = viewModel.result(for: recommended, libraryStore: libraryStore) {
                    return "自动 · \(recommended.title)（\(result.formattedMetricsSummary)）"
                }
                return "自动 · \(recommended.title)"
            }
            if libraryStore.isPlaybackCDNProbeSnapshotExpired {
                return "自动选择（历史测速已过期，按实时延迟优选）"
            }
            return "自动选择（自动避开 PCDN）"
        }
        let preference = libraryStore.playbackCDNPreference
        if let result = viewModel.result(for: preference, libraryStore: libraryStore), result.didSucceed {
            return "\(preference.title)（\(result.formattedMetricsSummary)）"
        }
        return preference.title
    }
}

private struct MineRegionalProvinceCDNEditor: View {
    private struct ProvinceOption: Identifiable {
        let code: String
        let name: String
        var id: String { code }
    }
    private enum CarrierOption: String, CaseIterable, Identifiable {
        case auto = ""
        case telecom = "ct"
        case unicom = "cu"
        case mobile = "cm"
        var id: String { rawValue }
        var title: String {
            switch self {
            case .auto: "自动"
            case .telecom: "电信"
            case .unicom: "联通"
            case .mobile: "移动"
            }
        }
    }
    private static let allProvinces: [ProvinceOption] = RegionalProvinceData.provinces
        .map { code, info in
            ProvinceOption(code: code, name: info.labels.first ?? code.uppercased())
        }
        .sorted { $0.code < $1.code }

    let read: (PlaybackCDNRegionalPreference.NetworkLane) -> PlaybackCDNRegionalPreference
    let save: (PlaybackCDNRegionalPreference, PlaybackCDNRegionalPreference.NetworkLane) -> Void
    let tint: Color

    @State private var lane = PlaybackCDNRegionalPreference.NetworkLane.local
    @State private var selectedRegions: [String] = []
    @State private var customRegionsText = ""
    @State private var carrierText = ""
    @State private var saved = PlaybackCDNRegionalPreference.automatic
    @State private var showsProvinceSheet = false
    @State private var showsAdvancedManualInput = false

    private var draft: PlaybackCDNRegionalPreference? {
        .configuration(regions: customRegionsText, carrier: carrierText)
    }

    private var selectedCarrierOption: CarrierOption {
        CarrierOption(rawValue: carrierText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) ?? .auto
    }

    private func loadDraft() {
        let value = read(lane)
        saved = value
        selectedRegions = value.regionCodes
        customRegionsText = value.regionCodes.joined(separator: ", ")
        carrierText = value.carrierCode ?? ""
    }

    private func toggleProvince(_ code: String) {
        if let idx = selectedRegions.firstIndex(of: code) {
            selectedRegions.remove(at: idx)
        } else {
            selectedRegions.append(code)
        }
        customRegionsText = selectedRegions.joined(separator: ", ")
    }

    private func displayName(for code: String) -> String {
        RegionalProvinceData.provinces[code]?.labels.first ?? code.uppercased()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("地区偏好网络", selection: $lane) {
                ForEach(PlaybackCDNRegionalPreference.NetworkLane.allCases) { item in
                    Text(item.title).tag(item)
                }
            }
            .pickerStyle(.segmented)

            Button {
                showsProvinceSheet = true
            } label: {
                HStack(spacing: 8) {
                    Text("选择省份")
                        .foregroundStyle(.primary)
                    Spacer(minLength: 8)
                    Text(selectedRegions.isEmpty ? "自动" : selectedRegions.map(displayName(for:)).joined(separator: "、"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("playback.cdn.regional.provincePicker")

            Picker("运营商偏好", selection: Binding(
                get: { selectedCarrierOption },
                set: { carrierText = $0.rawValue }
            )) {
                ForEach(CarrierOption.allCases) { option in
                    Text(option.title).tag(option)
                }
            }
            .pickerStyle(.segmented)

            DisclosureGroup("高级：手动输入代码（兼容旧格式）", isExpanded: $showsAdvancedManualInput) {
                VStack(alignment: .leading, spacing: 8) {
                    TextField("地区代码（如 bj,tj）", text: $customRegionsText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("playback.cdn.regional.regions")
                        .onChange(of: customRegionsText) { _, next in
                            if let parsed = PlaybackCDNRegionalPreference.configuration(regions: next, carrier: carrierText) {
                                selectedRegions = parsed.regionCodes
                            }
                        }
                    TextField("运营商代码（可留空，如 ct/cu/cm）", text: $carrierText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("playback.cdn.regional.carrier")
                }
                .padding(.top, 4)
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            HStack {
                Text("当前：" + saved.displayTitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if !selectedRegions.isEmpty || !carrierText.isEmpty {
                    Button("恢复自动") {
                        selectedRegions = []
                        customRegionsText = ""
                        carrierText = ""
                        save(.automatic, lane)
                        loadDraft()
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Button("保存") {
                    if let draft {
                        save(draft, lane)
                        loadDraft()
                    }
                }
                .disabled(draft == nil || draft == saved)
                .accessibilityIdentifier("playback.cdn.regional.save")
            }

            if draft == nil {
                Text("请输入逗号分隔的国内地区代码；留空地区和运营商可恢复自动。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text("当 B 站下发 cn-* 省内节点时优先匹配所选省份与运营商；若当前仅下发商业镜像（upos-sz-*），则自动按实时首包延迟把慢镜像沉底，优选最快节点。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .onAppear {
            lane = .current(isCellularNetwork: CellularBiliTrafficCompatibility.currentState.isCellularNetwork)
            loadDraft()
        }
        .onChange(of: lane) { _, _ in loadDraft() }
        .sheet(isPresented: $showsProvinceSheet) {
            NavigationStack {
                List {
                    Section {
                        Button {
                            selectedRegions = []
                            customRegionsText = ""
                        } label: {
                            HStack {
                                Text("自动（不限省份）").foregroundStyle(.primary)
                                Spacer()
                                if selectedRegions.isEmpty {
                                    Image(systemName: "checkmark").foregroundStyle(tint)
                                }
                            }
                        }
                    }
                    Section("国内省份（可多选，按选择顺序优先）") {
                        ForEach(Self.allProvinces) { province in
                            let selectedIndex = selectedRegions.firstIndex(of: province.code)
                            Button {
                                toggleProvince(province.code)
                            } label: {
                                HStack {
                                    Text(province.name).foregroundStyle(.primary)
                                    Text(province.code)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    if let selectedIndex {
                                        Text("#\(selectedIndex + 1)")
                                            .font(.caption2.weight(.semibold).monospacedDigit())
                                            .foregroundStyle(tint)
                                        Image(systemName: "checkmark")
                                            .foregroundStyle(tint)
                                    }
                                }
                            }
                        }
                    }
                }
                .navigationTitle("选择国内省份")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { showsProvinceSheet = false }
                    }
                }
            }
        }
    }
}

struct VideoCodecSelectionSettingsView: View {
    @ObservedObject var libraryStore: LibraryStore
    @State private var codecOrder: [VideoCodecFamily]
    init(libraryStore: LibraryStore) {
        self.libraryStore = libraryStore
        _codecOrder = State(initialValue: libraryStore.videoCodecPreference.codecOrder)
    }
    var body: some View {
        List {
            Section {
                ForEach(codecOrder) { codec in MineSettingsLabel(codec.title) }.onMove { offsets, destination in
                    codecOrder.move(fromOffsets: offsets, toOffset: destination)
                    commit()
                }
            } header: {
                MineSettingsSectionHeader("自动选择顺序", info: "从上到下尝试；视频没有前一种编码时，自动使用下一种。长按右侧拖动排序。")
            }
            Section {
                ForEach(VideoCodecFamily.configurableCases) { codec in
                    MineSettingsToggle(
                        codec.title, info: codec.detail, get: { codecOrder.contains(codec) },
                        set: { isEnabled in
                            if isEnabled {
                                guard !codecOrder.contains(codec) else { return }
                                codecOrder.append(codec)
                            } else {
                                guard codecOrder.count > 1 else { return }
                                codecOrder.removeAll { $0 == codec }
                            }
                            commit()
                        }
                    ).disabled(
                        !codec.isAvailableOnCurrentDevice || (codecOrder.count == 1 && codecOrder.contains(codec)))
                }
            } header: {
                MineSettingsSectionHeader("启用编码", info: "关闭后不会请求或选择该编码。为保证视频可以播放，至少需要保留一种。")
            }
        }.environment(\.editMode, .constant(.active)).tint(libraryStore.appTintColor).listStyle(.insetGrouped)
            .standardPageHorizontalContentMargins().nativeTopScrollEdgeEffect().visibleInlineNavigationTitle("视频编码偏好")
            .onChange(
                of: libraryStore.videoCodecPreference
            ) {
                _, preference in if preference.codecOrder != codecOrder { codecOrder = preference.codecOrder }
            }
    }
    private func commit() { libraryStore.setVideoCodecPreference(VideoCodecPreference(codecOrder: codecOrder)) }
}

struct PlaybackPerformanceTestVideo: Identifiable {
    let bvid, title: String
    var id: String { bvid }
    var seedVideo: VideoItem {
        VideoItem(
            bvid: bvid, aid: nil, title: title, pic: nil, desc: nil, duration: nil, pubdate: nil, owner: nil, stat: nil,
            cid: nil, pages: nil, dimension: nil)
    }
    static let fixedSamples = [
        PlaybackPerformanceTestVideo(bvid: "BV1RL3F6HErM", title: "为什么骁龙是安卓首选？骁龙发展史"),
        PlaybackPerformanceTestVideo(bvid: "BV1vd316QEP4", title: "李奇：我45°角仰望天空，你TM骗走我十块钱！"),
        PlaybackPerformanceTestVideo(bvid: "BV1Aw3o6bE48", title: "最癫的外壳，最狠的内核！《年会不能停！2》"),
        PlaybackPerformanceTestVideo(bvid: "BV1WwuZ68Ey6", title: "中国企业都干到全球第一了，为什么工薪族还在给网贷打工？"),
        PlaybackPerformanceTestVideo(bvid: "BV1dsut6wEBn", title: "搞笑解说《顶级魅魔罗子君》"),
    ]
}

struct PlaybackPerformanceTestVideoView: View {
    @EnvironmentObject private var dependencies: AppDependencies
    let testVideo: PlaybackPerformanceTestVideo
    @State private var isReady = false
    var body: some View {
        Group {
            if isReady {
                VideoDetailView(seedVideo: testVideo.seedVideo, playbackOptions: .performanceTest)
            } else {
                ZStack {
                    Color.black.ignoresSafeArea()
                    ProgressView("正在清理测试缓存").tint(.white).foregroundStyle(.white)
                }
            }
        }.toolbar(.hidden, for: .navigationBar).task {
            guard !isReady else { return }
            await ResourceCacheCenter.clearPlaybackPerformanceTestCache(
                bvid: testVideo.bvid, mediaURLs: [], api: dependencies.api)
            guard !Task.isCancelled else { return }
            PlayerMetricsLog.record(
                .routeOpen, metricsID: testVideo.bvid, title: testVideo.title, message: "performanceTest coldStart")
            isReady = true
        }
    }
}

struct SponsorBlockSettingsView: View {
    @ObservedObject var libraryStore: LibraryStore
    @State private var customServerDraft = ""
    @State private var serverInputMessage: String?
    @State private var isTestingServer = false
    @State private var isRefreshingNodes = false
    @State private var isProbingAllNodes = false
    @State private var serverStatus: SponsorBlockServerStatus?
    @State private var cacheClearedMessage: String?
    @State private var registryNodes: [SponsorBlockServerNode] = SponsorBlockServerListSnapshot.bundledFallback.servers
    @State private var nodeHealthByURL: [URL: SponsorBlockNodeHealth] = [:]
    @State private var lastUpdatedAt: Date?
    @State private var connectivityTask: Task<Void, Never>?

    private var isAutoRouting: Bool {
        libraryStore.sponsorBlockConfig.usesAutoServerRouting
    }

    private var currentPinnedNode: SponsorBlockServerNode? {
        guard !isAutoRouting,
            let url = SponsorBlockServerPolicy.normalizeServerURL(libraryStore.sponsorBlockServerURL)
        else { return nil }
        return registryNodes.first { $0.apiBaseURL == url }
    }

    private var currentRoutingSummary: String {
        if isAutoRouting { return "自动优选（动态社区节点池）" }
        if let pinned = currentPinnedNode { return pinned.host }
        return libraryStore.sponsorBlockConfig.resolvedServerURL.host
            ?? libraryStore.sponsorBlockConfig.resolvedServerURL.absoluteString
    }

    var body: some View {
        Form {
            Section {
                MineSettingsToggle(
                    "开启空降助手", info: "自动跳过视频中的恰饭、推广、片头、片尾或三连提醒片段。",
                    get: { libraryStore.sponsorBlockEnabled }, set: { libraryStore.setSponsorBlockEnabled($0) }
                ).accessibilityIdentifier("mine.sponsorBlock.enabled")
                if libraryStore.sponsorBlockEnabled {
                    MineSettingsMenuPicker(
                        "数据源模式", get: { libraryStore.sponsorBlockDataSourceMode },
                        set: { libraryStore.setSponsorBlockDataSourceMode($0) }
                    ) {
                        ForEach(SponsorBlockDataSourceMode.allCases) { mode in
                            MineSettingsLabel(mode.title).tag(mode)
                        }
                    }
                }
            } footer: {
                if libraryStore.sponsorBlockEnabled {
                    Text(libraryStore.sponsorBlockDataSourceMode.subtitle)
                }
            }

            if libraryStore.sponsorBlockEnabled && libraryStore.sponsorBlockDataSourceMode != .localOnly {
                Section {
                    NavigationLink {
                        SponsorBlockServerPickerView(libraryStore: libraryStore)
                    } label: {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("社区节点路由")
                                Text(currentRoutingSummary)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if isAutoRouting {
                                SponsorBlockPillBadge(text: "自动", tint: libraryStore.appTintColor)
                            } else if let pinned = currentPinnedNode {
                                SponsorBlockPillBadge(
                                    text: pinned.role == .primary ? "主节点" : "镜像",
                                    tint: pinned.role == .primary ? libraryStore.appTintColor : .secondary)
                            } else {
                                SponsorBlockPillBadge(text: "自定义", tint: .secondary)
                            }
                        }
                    }

                    HStack(spacing: 10) {
                        Button {
                            Task { await refreshNodeList() }
                        } label: {
                            HStack(spacing: 6) {
                                if isRefreshingNodes { ProgressView().controlSize(.small) }
                                else { Image(systemName: "arrow.clockwise") }
                                Text("刷新节点列表")
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(isRefreshingNodes)

                        Button {
                            Task { await probeAllNodes() }
                        } label: {
                            HStack(spacing: 6) {
                                if isProbingAllNodes { ProgressView().controlSize(.small) }
                                else { Image(systemName: "speedometer") }
                                Text("全部测速")
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(isProbingAllNodes)
                    }
                    .padding(.vertical, 2)

                    TextField("自定义服务器地址（留空使用自动优选）", text: $customServerDraft)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .submitLabel(.done)
                        .onSubmit { saveCustomServerURL() }
                    Button("保存服务器地址") { saveCustomServerURL() }
                    if !isAutoRouting {
                        Button("恢复自动优选", role: .destructive) {
                            customServerDraft = ""
                            libraryStore.setSponsorBlockServerURL("")
                            serverInputMessage = "已恢复自动优选（动态社区节点池）"
                            serverStatus = nil
                        }
                    }
                    if let serverInputMessage {
                        Text(serverInputMessage).font(.footnote).foregroundStyle(.secondary)
                    }
                    Button {
                        testServerConnectivity()
                    } label: {
                        HStack {
                            MineSettingsLabel(isTestingServer ? "正在测试连通性..." : "测试当前服务器连通性")
                            Spacer()
                            if isTestingServer { ProgressView() }
                        }
                    }.disabled(isTestingServer)
                    if let serverStatus {
                        Text(serverStatus.message)
                            .font(.footnote)
                            .foregroundStyle(serverStatus.reachable ? .green : .red)
                    }
                    Button("清除片段缓存") {
                        SponsorBlockService.shared.clearCache()
                        cacheClearedMessage = "已清除本地空降片段缓存"
                    }
                    if let cacheClearedMessage {
                        Text(cacheClearedMessage).font(.footnote).foregroundStyle(.secondary)
                    }
                } header: {
                    MineSettingsSectionHeader("远程社区服务器")
                } footer: {
                    Text(registryFooterText)
                }
            }

            if libraryStore.sponsorBlockEnabled && libraryStore.sponsorBlockDataSourceMode != .remoteOnly {
                Section {
                    MineSettingsToggle(
                        "视频章节 / 看点", get: { libraryStore.sponsorBlockLocalChaptersEnabled },
                        set: { libraryStore.setSponsorBlockLocalChaptersEnabled($0) })
                    MineSettingsToggle(
                        "评论区空降指路", get: { libraryStore.sponsorBlockLocalCommentsEnabled },
                        set: { libraryStore.setSponsorBlockLocalCommentsEnabled($0) })
                    MineSettingsToggle(
                        "弹幕空降信号", get: { libraryStore.sponsorBlockLocalDanmakuEnabled },
                        set: { libraryStore.setSponsorBlockLocalDanmakuEnabled($0) })
                    MineSettingsToggle(
                        "字幕内容识别", get: { libraryStore.sponsorBlockLocalSubtitlesEnabled },
                        set: { libraryStore.setSponsorBlockLocalSubtitlesEnabled($0) })
                } header: {
                    MineSettingsSectionHeader("本地智能识别")
                } footer: {
                    Text("当远程社区暂无数据或仅本地模式时，结合视频章节、高赞/置顶空降评论、弹幕与字幕自动识别并补全片段。")
                }
            }

            if libraryStore.sponsorBlockEnabled {
                Section {
                    ForEach(SponsorBlockCategory.allCases) { category in
                        MineSettingsToggle(
                            category.title, info: category.subtitle,
                            get: { libraryStore.sponsorBlockEnabledCategories.contains(category) },
                            set: { libraryStore.setSponsorBlockCategory(category, isEnabled: $0) })
                    }
                } header: {
                    MineSettingsSectionHeader("自动跳过的片段类别")
                }
            }
        }
        .navigationTitle("空降助手")
        .mineSettingsFormChrome(tint: libraryStore.appTintColor)
        .onAppear {
            customServerDraft = libraryStore.sponsorBlockServerURL
            let allowsRemote = libraryStore.sponsorBlockEnabled && libraryStore.sponsorBlockDataSourceMode != .localOnly
            Task { await syncRegistryState(forceRefresh: false, allowsNetworkRefresh: allowsRemote) }
        }
        .onDisappear {
            connectivityTask?.cancel()
            connectivityTask = nil
            isTestingServer = false
        }
        .onChange(of: libraryStore.sponsorBlockServerURL) { _, next in
            connectivityTask?.cancel()
            connectivityTask = nil
            isTestingServer = false
            customServerDraft = next
            serverStatus = nil
        }
    }

    private var registryFooterText: String {
        let count = registryNodes.count
        if let lastUpdatedAt {
            let formatted = lastUpdatedAt.formatted(date: .abbreviated, time: .shortened)
            return "当前节点池共 \(count) 个节点 · 上次同步：\(formatted)。自动优选优先使用主节点，异常时自动故障转移至低延迟镜像。"
        }
        return "当前节点池共 \(count) 个节点（含内置 12 节点快照）。自动优选优先使用主节点，异常时自动故障转移至低延迟镜像。"
    }

    private func syncRegistryState(forceRefresh: Bool, allowsNetworkRefresh: Bool = true) async {
        if allowsNetworkRefresh {
            await SponsorBlockServerRegistry.shared.refreshNodes(force: forceRefresh)
        }
        registryNodes = await SponsorBlockServerRegistry.shared.nodes()
        nodeHealthByURL = await SponsorBlockServerRegistry.shared.healthSnapshot()
        lastUpdatedAt = await SponsorBlockServerRegistry.shared.lastUpdatedAt()
    }

    private func refreshNodeList() async {
        isRefreshingNodes = true
        defer { isRefreshingNodes = false }
        await syncRegistryState(forceRefresh: true)
        serverInputMessage = "节点列表已更新（共 \(registryNodes.count) 个节点）"
    }

    private func probeAllNodes() async {
        isProbingAllNodes = true
        defer { isProbingAllNodes = false }
        let results = await SponsorBlockServerRegistry.shared.probeAllNodes()
        nodeHealthByURL = await SponsorBlockServerRegistry.shared.healthSnapshot()
        let reachableCount = results.filter(\.reachable).count
        serverInputMessage = "测速完成：\(reachableCount)/\(results.count) 个节点可用"
    }

    private func saveCustomServerURL() {
        let trimmed = customServerDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            libraryStore.setSponsorBlockServerURL("")
            serverInputMessage = "已恢复自动优选（动态社区节点池）"
            serverStatus = nil
            return
        }
        if SponsorBlockServerPolicy.isRetiredServerURL(trimmed) {
            customServerDraft = ""
            libraryStore.setSponsorBlockServerURL("")
            serverInputMessage = "该旧节点已停用，已恢复自动优选"
            serverStatus = nil
            return
        }
        guard let normalized = SponsorBlockServerPolicy.normalizeServerURL(trimmed) else {
            serverInputMessage = "请输入有效的 http:// 或 https:// 服务器地址"
            return
        }
        customServerDraft = normalized.absoluteString
        libraryStore.setSponsorBlockServerURL(normalized.absoluteString)
        serverInputMessage = "已固定节点：\(normalized.host ?? normalized.absoluteString)"
        serverStatus = nil
    }

    private func testServerConnectivity() {
        connectivityTask?.cancel()
        isTestingServer = true
        serverStatus = nil
        let usesAuto = isAutoRouting
        let pinnedURL = libraryStore.sponsorBlockConfig.resolvedServerURL
        connectivityTask = Task {
            let targetURL: URL
            if usesAuto {
                targetURL = await SponsorBlockServerRegistry.shared.orderedAutoServerURLs(forWrite: false).first
                    ?? SponsorBlockServerPolicy.defaultBaseURL
            } else {
                targetURL = pinnedURL
            }
            guard !Task.isCancelled else { return }
            let status = await SponsorBlockService.shared.checkServerStatus(baseURL: targetURL)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                serverStatus = status
                isTestingServer = false
                connectivityTask = nil
            }
        }
    }
}

struct SponsorBlockServerPickerView: View {
    @ObservedObject var libraryStore: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @State private var nodes: [SponsorBlockServerNode] = SponsorBlockServerListSnapshot.bundledFallback.servers
    @State private var healthByURL: [URL: SponsorBlockNodeHealth] = [:]
    @State private var isRefreshing = false
    @State private var isProbing = false

    private var isAutoSelected: Bool {
        libraryStore.sponsorBlockConfig.usesAutoServerRouting
    }

    private var primaryNodes: [SponsorBlockServerNode] {
        nodes.filter { $0.role == .primary }
    }

    private var mirrorNodes: [SponsorBlockServerNode] {
        nodes.filter { $0.role != .primary }
    }

    var body: some View {
        Form {
            Section {
                Button {
                    libraryStore.setSponsorBlockServerURL("")
                    dismiss()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "sparkles")
                            .foregroundStyle(libraryStore.appTintColor)
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("自动优选（推荐）")
                                .font(.body.weight(.medium))
                                .foregroundStyle(.primary)
                            Text("主节点优先，异常自动故障转移至低延迟镜像")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if isAutoSelected {
                            Image(systemName: "checkmark")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(libraryStore.appTintColor)
                        }
                    }
                }
            } header: {
                MineSettingsSectionHeader("路由模式")
            }

            if !primaryNodes.isEmpty {
                Section {
                    ForEach(primaryNodes) { node in nodeRow(node) }
                } header: {
                    MineSettingsSectionHeader("主节点")
                }
            }

            if !mirrorNodes.isEmpty {
                Section {
                    ForEach(mirrorNodes) { node in nodeRow(node) }
                } header: {
                    MineSettingsSectionHeader("社区镜像节点")
                }
            }
        }
        .navigationTitle("选择社区节点")
        .mineSettingsFormChrome(tint: libraryStore.appTintColor)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    Task {
                        isRefreshing = true
                        defer { isRefreshing = false }
                        await SponsorBlockServerRegistry.shared.refreshNodes(force: true)
                        nodes = await SponsorBlockServerRegistry.shared.nodes()
                    }
                } label: {
                    if isRefreshing { ProgressView().controlSize(.small) }
                    else { Image(systemName: "arrow.clockwise") }
                }
                .accessibilityLabel("刷新节点列表")
                .disabled(isRefreshing)

                Button {
                    Task {
                        isProbing = true
                        defer { isProbing = false }
                        _ = await SponsorBlockServerRegistry.shared.probeAllNodes()
                        healthByURL = await SponsorBlockServerRegistry.shared.healthSnapshot()
                    }
                } label: {
                    if isProbing { ProgressView().controlSize(.small) }
                    else { Image(systemName: "speedometer") }
                }
                .accessibilityLabel("全部测速")
                .disabled(isProbing)
            }
        }
        .task {
            nodes = await SponsorBlockServerRegistry.shared.nodes()
            healthByURL = await SponsorBlockServerRegistry.shared.healthSnapshot()
        }
    }

    private func nodeRow(_ node: SponsorBlockServerNode) -> some View {
        let apiURL = node.apiBaseURL
        let isSelected = !isAutoSelected && apiURL?.absoluteString.caseInsensitiveCompare(
            libraryStore.sponsorBlockServerURL) == .orderedSame
        let health = apiURL.flatMap { healthByURL[$0] }

        return Button {
            guard let apiURL else { return }
            libraryStore.setSponsorBlockServerURL(apiURL.absoluteString)
            dismiss()
        } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(node.host)
                        .font(.body.monospaced().weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        if let region = node.region, !region.isEmpty {
                            SponsorBlockPillBadge(text: region, tint: .secondary)
                        }
                        SponsorBlockPillBadge(text: modeLabel(node.mode), tint: modeTint(node.mode))
                        if let provider = node.provider?.name, !provider.isEmpty, provider != node.region {
                            Text(provider)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer(minLength: 8)
                latencyBadge(health)
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(libraryStore.appTintColor)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func modeLabel(_ mode: SponsorBlockServerMode) -> String {
        switch mode {
        case .readWrite: "读写"
        case .upstreamFirst: "上游优先"
        case .readOnly: "只读"
        case .unknown: "未知"
        }
    }

    private func modeTint(_ mode: SponsorBlockServerMode) -> Color {
        switch mode {
        case .readWrite: .green
        case .upstreamFirst: .blue
        case .readOnly: .orange
        case .unknown: .secondary
        }
    }

    @ViewBuilder
    private func latencyBadge(_ health: SponsorBlockNodeHealth?) -> some View {
        if let health {
            if health.reachable, let ms = health.latencyMilliseconds {
                Text("\(ms) ms")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(ms < 150 ? .green : (ms < 400 ? .orange : .red))
            } else if health.reachable {
                Text("可用").font(.caption.weight(.semibold)).foregroundStyle(.green)
            } else {
                Text("不可用").font(.caption.weight(.semibold)).foregroundStyle(.red)
            }
        } else {
            Text("未测速").font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct SponsorBlockPillBadge: View {
    let text: String
    let tint: Color

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(0.14), in: Capsule())
    }
}
