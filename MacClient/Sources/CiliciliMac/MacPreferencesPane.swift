import SwiftUI
import Combine
import AppKit

private enum MacPreferencesPage: Hashable {
    case shared(CiliSettingsDestination), library(CiliAccountDestination), account, shortcuts
}

struct MacPreferencesPane: View {
    let accountLibrary: Bool
    let state: WindowState?
    @ObservedObject private var account = DesktopCatalog.shared.account
    @State private var page: MacPreferencesPage? = .shared(.interfaceSettings)
    @AppStorage(AppAppearanceMode.storageKey) private var appearance = AppAppearanceMode.system
    @AppStorage("mac.feed.density.v1") private var density = 1
    @AppStorage(CommentSort.storageKey) private var sort = CommentSort.hot
    @AppStorage(CommentSort.replyStorageKey) private var replySort = CommentSort.hot
    @AppStorage(CommentBodyDisplayPreference.storageKey) private var commentBodyLimit = CommentBodyDisplayPreference.defaultLineLimit
    @AppStorage(CommentInlineReplyExpandPolicy.storageKey) private var replies = CommentInlineReplyExpandPolicy.defaultThreshold
    @AppStorage(CiliDynamicFilterStorage.ads) private var ads = true
    @AppStorage(CiliDynamicFilterStorage.goods) private var goods = true
    @AppStorage(CiliDynamicFilterStorage.charging) private var charging = false
    @AppStorage(CommentFilterStorage.goods) private var commentGoods = true
    @AppStorage(CommentFilterStorage.atOnly) private var commentAtOnly = false
    @AppStorage(CommentFilterStorage.atLimit) private var commentAtLimit = 0
    @AppStorage(CiliPrivacyStorage.incognito) private var incognito = false
    @AppStorage(BiliSharedHistoryPolicy.thresholdKey) private var historyThreshold = BiliSharedHistoryPolicy.defaultPlaybackHistorySyncThresholdSeconds
    @AppStorage(VideoCodecPreference.storageKey) private var codec = VideoCodecPreference.defaultValue.rawValue
    @AppStorage(SharedPlaybackQualityPreference.preferredKey) private var quality = SharedPlaybackQualityPreference.defaultPreferred
    @AppStorage(PlaybackHardwareDecodePolicy.storageKey) private var hardware = PlaybackHardwareDecodePolicy.defaultValue
    @AppStorage(PlaybackAudioURLPolicy.storageKey) private var backupAudio = PlaybackAudioURLPolicy.defaultValue
    @AppStorage(SharedPlaybackQualityPreference.cellularKey) private var cellularQuality = SharedPlaybackQualityPreference.defaultCellular
    @AppStorage(CiliPlaybackPreferenceStorage.defaultRate) private var defaultRate = 1.0
    @AppStorage(CiliPlaybackPreferenceStorage.pinchFullscreen) private var pinchFullscreen = true
    @AppStorage(AppTypography.Preference.followsSystemFontSizeKey) private var followsFont = AppTypography.Preference.followsSystemByDefault
    @AppStorage(AppTypography.Preference.manualFontSizeKey) private var manualFont = AppManualFontSize.defaultValue
    @AppStorage(CiliDisplayPreferenceStorage.darkCoverDimming) private var dimsCover = false
    @AppStorage(VideoCoverAspectRatio.storageKey) private var coverRatio = VideoCoverAspectRatio.defaultValue
    @AppStorage(VideoCoverDurationBadgeSettings.storageKey) private var coverDuration = VideoCoverDurationBadgeSettings.defaultIsEnabled
    @AppStorage(VideoCoverStatsSettings.storageKey) private var coverStats = false
    @AppStorage(CiliDetailPreferenceStorage.expandDescription) private var expandDescription = false
    @AppStorage(CiliDetailPreferenceStorage.contentTab) private var contentTab = VideoDetailContentTab.detail
    @AppStorage(CiliDetailPreferenceStorage.showsActionCounts) private var actionCounts = CiliDetailPreferenceStorage.defaultShowsActionCounts
    @AppStorage(VideoRecommendationFilterStorage.minimumDuration) private var minimumDuration = 0
    @AppStorage(VideoRecommendationFilterStorage.minimumViews) private var minimumViews = 0
    @AppStorage(VideoRecommendationFilterStorage.minimumLikeRatio) private var minimumLikeRatio = 0
    @AppStorage(VideoRecommendationFilterStorage.appliesToRelated) private var appliesToRelated = false
    @AppStorage(SharedDeclaredPlaybackNetworkSelection.storageKey) private var cdnRaw = PlaybackCDNPreference.automatic.rawValue
    @AppStorage(SharedDeclaredPlaybackNetworkSelection.excludeBiliMCDNStorageKey) private var excludeBiliMCDN = true
    @AppStorage(SharedDeclaredPlaybackNetworkSelection.sameOriginEstgMirrorStorageKey) private var allowSameOriginEstgMirrorAcceleration = false
    @AppStorage(SharedDeclaredPlaybackNetworkSelection.protocolStorageKey) private var protocolRaw = PlaybackNetworkAddressFamilyPreference.automatic.rawValue
    @AppStorage(VideoPlaybackPreferenceStorage.autoplayEnabledKey) private var autoplay = VideoPlaybackPreferenceStorage.autoplayEnabled()
    @AppStorage(VideoPlaybackPreferenceStorage.playbackOrderKey) private var order = VideoPlaybackPreferenceStorage.playbackOrder()
    @AppStorage(PlayerBottomProgressBarMode.storageKey) private var bottomProgressMode = PlayerBottomProgressBarMode.readStored()
    @AppStorage(VideoSubtitlePreference.storageKey) private var subtitlePreference = VideoSubtitlePreference.readStored()
    @AppStorage(HomeRecommendFeedSourcePreference.storageKey) private var recommendSource: HomeRecommendFeedSourcePreference = .defaultValue
    private let densityTitles = ["宽松", "标准", "紧凑"]
    private var cdnPreference: PlaybackCDNPreference {
        // Observe AppStorage, resolve using the same authoritative backend reader.
        _ = cdnRaw
        return SharedDeclaredPlaybackNetworkSelection.current().preference
    }
    private var networkProbePreference: PlaybackNetworkAddressFamilyPreference {
        _ = protocolRaw
        return PlaybackNetworkAddressFamilyPreference(rawValue: SharedDeclaredPlaybackNetworkSelection.current().protocolFamily) ?? .automatic
    }
    private var supportedCDNPreferences: [PlaybackCDNPreference] {
        PlaybackCDNPreference.allCases.filter(SharedDeclaredPlaybackNetworkSelection.supportsMacSelection)
    }
    private var cdnLabel: String {
        SharedDeclaredPlaybackNetworkSelection.supportsMacSelection(cdnPreference) ? cdnPreference.title : "当前线路未支持"
    }
    private var codecPreference: VideoCodecPreference {
        VideoCodecPreference.resolvingStored(rawValue: codec)
    }
    private func summary(_ entry: CiliSettingsDestination) -> String {
        switch entry {
        case .interfaceSettings: appearance.title + " · " + (followsFont ? "系统字号" : manualFont.title)
        case .homeAndSearchSettings: recommendSource.title + " · " + densityTitles[min(max(density, 0), 2)] + " · " + coverRatio.title
        case .detailAndCommentSettings: "\(contentTab.pickerTitle) · \(sort.title) · 前 \(replies) 条回复"
        case .playbackSettings: codecPreference.title
            + " · " + BiliVideoQuality.title(for: quality == 0 ? nil : quality) + (hardware ? " · 硬解优先" : "")
            + " · " + cdnLabel
        case .contentFilterSettings: "动态与推荐 · " + [ads, goods, charging, minimumDuration > 0, minimumViews > 0,
            minimumLikeRatio > 0, appliesToRelated].filter { $0 }.count.description + " 项过滤"
        case .privacySettings: incognito ? "无痕 · 不记录历史" : "默认"
        case .cacheSettings: "资源占用、缓存上限和分类清理"
        case .settingsBackup: ""
        case .developerDiagnostics: "AV1 硬解 · 播放器内网络诊断"
        }
    }
    var body: some View {
        HSplitView {
            List(selection: $page) {
                Section("账号") {
                    Label(account.user?.uname ?? "账号管理", systemImage: "person.crop.circle")
                        .tag(MacPreferencesPage.account)
                }
                if accountLibrary {
                    CiliAccountSections(showsMessages: false) { entry in
                        if entry == .history || entry == .favorites || entry == .watchLater {
                            CiliAccountEntryLabel(entry: entry).tag(MacPreferencesPage.library(entry))
                        }
                    }
                }
                CiliSettingsSections(includes: { $0 != .settingsBackup }) { entry in
                    CiliSettingsEntryLabel(entry: entry, subtitle: summary(entry))
                        .tag(MacPreferencesPage.shared(entry))
                }
                Section("本机") { Label("快捷键", systemImage: "keyboard").tag(MacPreferencesPage.shortcuts) }
            }.listStyle(.sidebar).frame(minWidth: 200, idealWidth: 240, maxWidth: 300)
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(.title2.weight(.semibold)).padding(16).accessibilityAddTraits(.isHeader)
                Divider()
                destination.frame(maxWidth: .infinity, maxHeight: .infinity)
            }.frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
        }
    }
    private var title: String {
        switch page {
        case .shared(let entry): entry.title
        case .library(let entry): entry.title
        case .account: "账号管理"
        case .shortcuts: "快捷键"
        case nil: "设置"
        }
    }
    @ViewBuilder private var destination: some View {
        switch page {
        case .shared(.interfaceSettings):
            Form {
                Section("外观与主题") {
                    CiliAppearancePicker(appearance: $appearance)
                    Toggle("深色模式调暗封面", isOn: $dimsCover)
                    LabeledContent("App 图标", value: "由 macOS 管理")
                }
                Section("文字与画质") {
                    Toggle("使用系统字号", isOn: $followsFont)
                    if !followsFont {
                        Picker("固定 App 字号", selection: $manualFont) {
                            ForEach(AppManualFontSize.allCases) { Text($0.title).tag($0) }
                        }
                        let sample = AppTypography.MacPointSizes(preference: .manual(manualFont))
                        VStack(alignment: .leading, spacing: 5) {
                            Text("示例视频标题").font(.system(size: sample.card, weight: .semibold))
                            Text("UP主 · 48.2 万观看 · 14:28").font(.system(size: sample.meta)).foregroundStyle(.secondary)
                            Text("阅读文字与评论正文预览").font(.system(size: sample.body))
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Text("字号仅影响阅读内容；工具栏、导航和侧栏使用 Mac 系统尺寸。评论在下次打开或更新时生效。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.formStyle(.grouped)
        case .shared(.homeAndSearchSettings):
            Form {
                Section("首页") {
                    Picker("首页推荐内容来源", selection: $recommendSource) {
                        ForEach(HomeRecommendFeedSourcePreference.allCases) { source in
                            Text(source.title).tag(source)
                        }
                    }.accessibilityIdentifier("settings.home.recommendSource")
                    Text(recommendSource.detail + " App 推荐不可用时可回退网页来源，并按实际来源区分缓存。")
                        .font(.caption).foregroundStyle(.secondary)
                    Picker("列密度", selection: $density) {
                        ForEach(densityTitles.indices, id: \.self) { Text(densityTitles[$0]).tag($0) }
                    }
                    Picker("视频封面比例", selection: $coverRatio) {
                        ForEach(VideoCoverAspectRatio.allCases) { Text($0.title).tag($0) }
                    }
                    Toggle("显示视频封面时长", isOn: $coverDuration)
                    Toggle("封面显示播放量", isOn: $coverStats)
                    Text("适用于使用原生视频卡片的推荐、热门、搜索及相关视频。").font(.caption).foregroundStyle(.secondary)
                }
            }.formStyle(.grouped)
        case .shared(.detailAndCommentSettings):
            Form {
                Section("视频详情页") {
                    Toggle("显示互动数量", isOn: $actionCounts)
                    Toggle("默认展开视频页简介", isOn: $expandDescription)
                    Picker("进入视频页默认打开", selection: $contentTab) {
                        ForEach(VideoDetailContentTab.allCases) { Text($0.pickerTitle).tag($0) }
                    }
                }
                Section("评论区") {
                    Picker("评论默认排序", selection: $sort) {
                        ForEach(CommentSort.allCases) { Text($0.title).tag($0) }
                    }
                    Picker("评论默认展示回复数", selection: $replies) {
                        ForEach(CommentInlineReplyExpandPolicy.supportedThresholds, id: \.self) { Text("前 \($0) 条").tag($0) }
                    }
                    Picker("楼中楼默认取流排序", selection: $replySort) {
                        ForEach(CommentSort.allCases) { Text($0.title).tag($0) }
                    }
                    Text("影响展开回复与预览的服务器请求；树状对话仍按时间顺序排列，重新打开后生效。")
                        .font(.caption).foregroundStyle(.secondary)
                    Picker("评论正文折叠行数", selection: Binding(get: {
                        CommentBodyDisplayPreference.normalized(commentBodyLimit)
                    }, set: { commentBodyLimit = CommentBodyDisplayPreference.normalized($0) })) {
                        ForEach(CommentBodyDisplayPreference.supportedLineLimits, id: \.self) {
                            Text($0 == 0 ? "不折叠" : "\($0) 行").tag($0)
                        }
                    }
                }
            }.formStyle(.grouped)
        case .shared(.playbackSettings):
            Form {
                Section("播放行为") {
                    Toggle("进入详情自动播放", isOn: $autoplay)
                    Picker("播放顺序", selection: $order) {
                        if order == .autoPlayRelated {
                            Text("自动连播（暂不支持）").tag(VideoPlaybackOrder.autoPlayRelated).disabled(true)
                        }
                        ForEach(VideoPlaybackOrder.allCases.filter { $0 != .autoPlayRelated }) { value in
                            Text(value.title).tag(value)
                        }
                    }.accessibilityIdentifier("mine.settings.playback.videoPlaybackOrder")
                    if order == .autoPlayRelated {
                        Text("当前版本暂不支持自动连播相关推荐，请选择其他播放顺序。")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text(order.subtitle).font(.caption).foregroundStyle(.secondary)
                    }
                    Picker("观看记录同步门槛", selection: Binding(
                        get: { BiliSharedHistoryPolicy.normalizedThreshold(historyThreshold) },
                        set: { historyThreshold = BiliSharedHistoryPolicy.normalizedThreshold($0) })) {
                        ForEach(BiliSharedHistoryPolicy.supportedThresholdSeconds, id: \.self) { Text("\($0) 秒").tag($0) }
                    }
                    Text("达到门槛后同步实际播放进度至设置中的历史记录账号；本机历史继续单独保存。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("画质与解码") {
                    Picker("视频默认画质（Wi-Fi / 有线）", selection: $quality) {
                        Text(BiliVideoQuality.title(for: nil)).tag(0)
                        ForEach(BiliVideoQuality.supportedQualities, id: \.self) { Text(BiliVideoQuality.title(for: $0)).tag($0) }
                    }
                    Picker("视频默认画质（受限网络）", selection: $cellularQuality) {
                        Text(BiliVideoQuality.title(for: nil)).tag(0)
                        ForEach(BiliVideoQuality.supportedQualities, id: \.self) { Text(BiliVideoQuality.title(for: $0)).tag($0) }
                    }
                    Toggle("硬解优先", isOn: $hardware)
                    LabeledContent("播放引擎", value: "MPV（主引擎）")
                }
                MacCodecPreferenceSections(rawValue: $codec)
                Section("播放线路与 CDN") {
                    Picker("播放线路", selection: Binding(get: { cdnPreference }, set: {
                        DesktopCatalog.shared.setPlaybackCDNPreference($0)
                    })) {
                        if !supportedCDNPreferences.contains(cdnPreference) {
                            Text("当前线路未支持").tag(cdnPreference).disabled(true)
                        }
                        ForEach([PlaybackCDNGroup.smart, .domestic, .overseas]) { group in
                            Section(group.title) {
                                ForEach(supportedCDNPreferences.filter { $0.group == group }) { preference in
                                    Text(preference.title).tag(preference)
                                }
                            }
                        }
                    }.accessibilityIdentifier("mine.settings.playback.cdnPreference")
                    Toggle("排除 MCDN 线路", isOn: Binding(get: { excludeBiliMCDN }, set: {
                        DesktopCatalog.shared.setExcludeBiliMCDN($0)
                    })).accessibilityIdentifier("mine.settings.playback.excludeBiliMCDN")
                    Text("开启时视频和音频均不使用 MCDN 地址；关闭后允许接口下发的 MCDN 备用地址。")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("慢速 estgoss 同源镜像加速", isOn: Binding(get: { allowSameOriginEstgMirrorAcceleration }, set: {
                        DesktopCatalog.shared.setAllowSameOriginEstgMirrorAcceleration($0)
                    })).accessibilityIdentifier("mine.settings.playback.sameOriginEstgMirror")
                    Text("仅当线路仅有慢速 estgoss 对象存储节点时，尝试同云厂商高速镜像；不跨云改写，异常自动回退原地址（默认关闭）。")
                        .font(.caption).foregroundStyle(.secondary)
                    PlaybackRegionalCDNPreferenceEditor(read:{.stored(for:$0)},
                        save:{DesktopCatalog.shared.setRegionalCDNPreference($0,for:$1)})
                    Toggle("音频不跟随手动 CDN", isOn: $backupAudio)
                    Text("仅从接口实际下发的签名媒体地址选线。不改写 Host；所选线路未下发地址时明确提示不可用。手动视频线路不运行自动线路恢复；可独立选择接口已下发的纯净备用音频。")
                        .font(.caption).foregroundStyle(.secondary)
                    Picker("CDN 测速网络协议", selection: Binding(get: { networkProbePreference }, set: {
                        DesktopCatalog.shared.setPlaybackNetworkAddressFamilyPreference($0)
                    })) {
                        ForEach(PlaybackNetworkAddressFamilyPreference.allCases) { preference in
                            Text(preference.title).tag(preference)
                        }
                    }.accessibilityIdentifier("mine.settings.playback.networkAddressFamily")
                    Text("仅筛选首帧展示后后台 CDN 测速的 DNS 兼容性。不会强制现有媒体连接使用 IPv4 或 IPv6。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("手势与播放参数") {
                    Toggle("双指缩放全屏", isOn: $pinchFullscreen)
                    Picker("默认倍速", selection: $defaultRate) {
                        ForEach(CiliPlaybackPreferenceStorage.supportedDefaultRates, id: \.self) { rate in
                            Text("\(rate.formatted(.number.precision(.fractionLength(0...2))))×").tag(rate)
                        }
                    }
                    Picker("字幕", selection: $subtitlePreference) {
                        ForEach(VideoSubtitlePreference.allCases) { preference in
                            Text(preference.title).tag(preference)
                        }
                    }.accessibilityIdentifier("mine.settings.playback.subtitlePreference")
                    Text(subtitlePreference.subtitle).font(.caption).foregroundStyle(.secondary)
                    Text("画质、编码、线路与默认倍速应用于下次打开视频；双指缩放开关立即生效。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("播放工具") {
                    Picker("底部细进度条", selection: $bottomProgressMode) {
                        ForEach(PlayerBottomProgressBarMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }.accessibilityIdentifier("mine.settings.playback.bottomProgressBarMode")
                }
            }.formStyle(.grouped)
        case .shared(.contentFilterSettings):
            Form {
                Section("动态与视频") {
                    Toggle("屏蔽广告动态", isOn: $ads)
                    Toggle("屏蔽带货动态", isOn: $goods)
                    Toggle("屏蔽充电视频", isOn: $charging)
                }
                MacKeywordSections(title: "自定义动态关键词", storageKey: CiliDynamicFilterStorage.keywords,
                    detail: "关键词匹配正文、标题、视频标题和转发内容。")
                Section("评论区") {
                    Toggle("屏蔽带货评论", isOn: $commentGoods)
                    Toggle("屏蔽纯 @ 评论", isOn: $commentAtOnly)
                    Picker("屏蔽过多 @ 评论", selection: normalizedFilter($commentAtLimit, values: CommentFilterStorage.supportedAtLimits)) {
                        ForEach(CommentFilterStorage.supportedAtLimits, id: \.self) { Text($0 == 0 ? "不过滤" : "\($0) 次").tag($0) }
                    }
                    Text("设置在刷新评论或重新打开后生效。").font(.caption).foregroundStyle(.secondary)
                }
                MacKeywordSections(title: "自定义评论关键词 / 正则", storageKey: CommentFilterStorage.keywords,
                    detail: "与移动端相同；/表达式/ 支持正则匹配，刷新评论后生效。")
                Section("推荐过滤") {
                    MacLocalBlockedUPSection()
                    Picker("最短时长", selection: normalizedFilter($minimumDuration, values: VideoRecommendationFilterStorage.durations)) {
                        ForEach(VideoRecommendationFilterStorage.durations, id: \.self) { Text($0 == 0 ? "不过滤" : "\($0) 秒").tag($0) }
                    }
                    Picker("最低播放量", selection: normalizedFilter($minimumViews, values: VideoRecommendationFilterStorage.views)) {
                        ForEach(VideoRecommendationFilterStorage.views, id: \.self) { Text($0 == 0 ? "不过滤" : "\($0)").tag($0) }
                    }
                    Picker("最低点赞率", selection: normalizedFilter($minimumLikeRatio, values: VideoRecommendationFilterStorage.likeRatios)) {
                        ForEach(VideoRecommendationFilterStorage.likeRatios, id: \.self) { Text($0 == 0 ? "不过滤" : "\($0)%").tag($0) }
                    }
                    Toggle("应用到相关推荐", isOn: Binding(
                        get: { appliesToRelated },
                        set: {
                            appliesToRelated = $0
                            NotificationCenter.default.post(name: .macContentFiltersDidChange, object: nil)
                        }
                    ))
                    Text("按共用推荐过滤规则从原始内容重筛；屏蔽充电视频独立应用于首页、动态、搜索及相关推荐。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                MacKeywordSections(title: "标题关键词", storageKey: VideoRecommendationFilterStorage.keywords,
                    detail: "仅匹配推荐视频标题。")
            }.formStyle(.grouped)
        case .shared(.privacySettings):
            Form {
                Section("浏览与推荐开关") {
                    Toggle("无痕模式", isOn: Binding(get: { incognito }, set: { DesktopCatalog.shared.setHistoryIncognito($0) }))
                    Text("停止保存本机记录及上传播放进度；账号历史仍可主动查看。关闭无痕后重新打开视频才恢复记录。").font(.caption).foregroundStyle(.secondary)
                }
            }.formStyle(.grouped)
        case .shared(.cacheSettings): MacResourceCacheSettings()
        case .shared(.settingsBackup): ContentUnavailableView("请选择项目", systemImage: "gearshape")
        case .shared(.developerDiagnostics): MacPlaybackHardwareDiagnostics()
        case .account: ScrollView { AccountSettings() }
        case .shortcuts: KeysSettings()
        case .library(let entry):
            if let state {
                MacAccountLibraryPane(destination: entry, state: state).id("\(entry.rawValue)|\(account.accountConfigurationVersion)")
            }
        case nil: ContentUnavailableView("请选择项目", systemImage: "gearshape")
        }
    }
    private func normalizedFilter(_ value: Binding<Int>, values: [Int]) -> Binding<Int> {
        Binding(get: { VideoRecommendationFilterStorage.normalized(value.wrappedValue, supported: values) },
            set: {
                value.wrappedValue = VideoRecommendationFilterStorage.normalized($0, supported: values)
                NotificationCenter.default.post(name: .macContentFiltersDidChange, object: nil)
            })
    }
}

private struct MacPlaybackHardwareDiagnostics: View {
    @AppStorage(MacPlaybackDiagLogger.backgroundDiagnosticsLogEnabledKey)
    private var backgroundDiagnosticsLogEnabled = true
    @State private var av1Result: AV1HardwareDecodeProbeResult?
    @State private var resourceSummary: MacResourceCacheSummary?
    @State private var isLoadingResources = false

    var body: some View {
        Form {
            Section("播放与网络诊断") {
                Toggle("后台播放诊断日志", isOn: $backgroundDiagnosticsLogEnabled)
                    .accessibilityIdentifier("mine.settings.playback.backgroundDiagnosticsLog")
                Text("不显示画面浮层，仅在后台循环记录关键播放与异常日志（上限 2 MB，不含隐私），方便定位偶发问题。")
                    .font(.caption).foregroundStyle(.secondary)
                Button {
                    av1Result = PlaybackCodecPolicy.av1HardwareDecodeProbe
                } label: {
                    Label("检测 AV1 硬解", systemImage: "cpu")
                }.accessibilityIdentifier("mine.settings.playback.av1Probe")
                if let result = av1Result {
                    LabeledContent("检测结果", value: result.settingsStatusTitle)
                    Label(result.detail, systemImage: result.isSupported ? "checkmark.circle.fill" : "info.circle.fill")
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("mine.settings.playback.av1InlineDetail")
                }
                Text("当前视频的网络诊断仍在播放器内。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("资源加载诊断") {
                Button("刷新统计", systemImage: "arrow.clockwise") {
                    guard !isLoadingResources else { return }
                    isLoadingResources = true
                    Task { @MainActor in
                        resourceSummary = await MacResourceCacheCenter.summary()
                        isLoadingResources = false
                    }
                }.disabled(isLoadingResources)
                if isLoadingResources { ProgressView().controlSize(.small) }
                if let resourceSummary {
                    MacResourceUsageRows(summary: resourceSummary)
                    MacResourcePreloadRows(summary: resourceSummary)
                }
                Text("缓存容量与分类清理位于缓存管理。当前统计不包含用户文件或账号信息。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.formStyle(.grouped)
    }
}

private struct MacCodecPreferenceSections: View {
    @Binding var rawValue: String
    private var preference: VideoCodecPreference {
        VideoCodecPreference.resolvingStored(rawValue: rawValue)
    }
    private var available: [VideoCodecFamily] { VideoCodecFamily.configurableCases.filter(\.isAvailableOnCurrentDevice) }
    var body: some View {
        Section("自动选择顺序") {
            ForEach(Array(preference.codecOrder.enumerated()), id: \.element) { index, family in
                HStack {
                    Text("\(index + 1). \(family.title)")
                    Spacer()
                    Button("上移", systemImage: "chevron.up") { move(index, by: -1) }
                        .labelStyle(.iconOnly).disabled(index == 0).help("提高优先级")
                    Button("下移", systemImage: "chevron.down") { move(index, by: 1) }
                        .labelStyle(.iconOnly).disabled(index + 1 == preference.codecOrder.count).help("降低优先级")
                }
            }
            Text(preference.detail).font(.caption).foregroundStyle(.secondary)
        }
        Section("启用编码") {
            ForEach(available) { family in
                Toggle(family.title, isOn: Binding(get: { preference.codecOrder.contains(family) }, set: { enabled in
                    var order = preference.codecOrder
                    if enabled { if !order.contains(family) { order.append(family) } }
                    else if order.count > 1 { order.removeAll { $0 == family } }
                    rawValue = VideoCodecPreference(codecOrder: order).resolvedForCurrentDevice.rawValue
                })).disabled(preference.codecOrder == [family])
            }
        }
    }
    private func move(_ index: Int, by offset: Int) {
        var order = preference.codecOrder
        guard order.indices.contains(index), order.indices.contains(index + offset) else { return }
        order.swapAt(index, index + offset)
        rawValue = VideoCodecPreference(codecOrder: order).rawValue
    }
}

private struct MacKeywordSections: View {
    let title: String
    let storageKey: String
    let detail: String
    @State private var keywords: [String]
    @State private var draft = ""
    @State private var confirmClear = false

    init(title: String, storageKey: String, detail: String) {
        self.title = title
        self.storageKey = storageKey
        self.detail = detail
        _keywords = State(initialValue: CiliKeywordPreferencePolicy.normalized(
            UserDefaults.standard.stringArray(forKey: storageKey) ?? []))
    }
    private func storedKeywords() -> [String] {
        CiliKeywordPreferencePolicy.normalized(UserDefaults.standard.stringArray(forKey: storageKey) ?? [])
    }
    private var canAdd: Bool {
        let folded = CiliKeywordPreferencePolicy.foldedKey(draft)
        return !folded.isEmpty && !keywords.contains { CiliKeywordPreferencePolicy.foldedKey($0) == folded }
    }
    var body: some View {
        Section(title) {
            HStack {
                TextField("输入关键词", text: $draft).onSubmit(add)
                Button("添加", action: add).disabled(!canAdd)
            }
            Text(detail).font(.caption).foregroundStyle(.secondary)
            if keywords.isEmpty { Text("还没有添加关键词").foregroundStyle(.secondary) }
            ForEach(keywords, id: \.self) { keyword in
                HStack {
                    Text(keyword).textSelection(.enabled)
                    Spacer()
                    Button(role: .destructive) {
                        update { $0.removeAll { CiliKeywordPreferencePolicy.foldedKey($0) == CiliKeywordPreferencePolicy.foldedKey(keyword) } }
                    } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless).accessibilityLabel("删除 \(keyword)")
                }
            }
            if !keywords.isEmpty {
                Button("清空全部", role: .destructive) { confirmClear = true }
            }
        }
        .confirmationDialog("清空全部屏蔽关键词？", isPresented: $confirmClear) {
            Button("清空全部", role: .destructive) { update { $0.removeAll() } }
            Button("取消", role: .cancel) {}
        }
        .onReceive(NotificationCenter.default.publisher(for: .macContentFiltersDidChange)) { _ in
            let next = storedKeywords()
            if keywords != next { keywords = next }
        }
    }
    private func add() {
        guard canAdd else { return }
        update { $0.append(draft) }
        draft = ""
    }
    private func update(_ transform: (inout [String]) -> Void) {
        var values = storedKeywords()
        transform(&values)
        let normalized = CiliKeywordPreferencePolicy.normalized(values)
        UserDefaults.standard.set(normalized, forKey: storageKey)
        keywords = normalized
        NotificationCenter.default.post(name: .macContentFiltersDidChange, object: nil)
    }
}

extension Notification.Name {
    static let macContentFiltersDidChange = Notification.Name("cc.bili.mac.contentFiltersDidChange")
}

private struct MacLocalBlockedUPSection: View {
    @State private var mids = VideoRecommendationFilterStorage.blockedMIDs()
    @State private var names = VideoRecommendationFilterStorage.blockedNames()
    var body: some View {
        DisclosureGroup("本地已屏蔽的 UP 主（\(mids.count) 位）") {
            if mids.isEmpty { Text("暂无本地屏蔽的 UP 主").foregroundStyle(.secondary) }
            ForEach(mids.sorted(), id: \.self) { mid in
                HStack {
                    Text(names[String(mid)] ?? "名称暂不可用")
                    Spacer()
                    Button("解除屏蔽") {
                        VideoRecommendationFilterStorage.removeBlockedMID(mid)
                        reload()
                        NotificationCenter.default.post(name: .macContentFiltersDidChange, object: nil)
                    }.buttonStyle(.borderless)
                }
            }
            Text("仅修改本机首页推荐屏蔽，不解除 Bilibili 服务器拉黑。")
                .font(.caption).foregroundStyle(.secondary)
        }.onReceive(NotificationCenter.default.publisher(for: .macContentFiltersDidChange)) { _ in reload() }
    }
    private func reload() {
        let updatedMIDs = VideoRecommendationFilterStorage.blockedMIDs()
        let updatedNames = VideoRecommendationFilterStorage.blockedNames()
        if mids != updatedMIDs { mids = updatedMIDs }
        if names != updatedNames { names = updatedNames }
    }
}

private struct MacResourceUsageRows: View {
    let summary: MacResourceCacheSummary
    var body: some View {
        LabeledContent("托管缓存占用", value: ResourceCacheByteFormatter.bytes(summary.managedBytes))
            .monospacedDigit()
        LabeledContent("图片缓存", value: ResourceCacheByteFormatter.bytes(summary.breakdown.imageBytes))
        LabeledContent("图片内存缓存", value: ResourceCacheByteFormatter.bytes(summary.imageMemoryBytes))
        LabeledContent("图片磁盘缓存", value: ResourceCacheByteFormatter.bytes(summary.imageDiskBytes))
        LabeledContent("首页推荐快照", value: ResourceCacheByteFormatter.bytes(summary.recommendationSnapshotBytes))
        LabeledContent("推荐快照数", value: "\(summary.recommendationSnapshotCount)")
        LabeledContent("已就绪 / 进行中播放源", value: "\(summary.readyStartupCount) / \(summary.pendingStartupCount)")
        LabeledContent("已缓存相关推荐", value: "\(summary.relatedReadyCount)")
        Text("播放源与相关推荐仅按条目计数。当前无持久媒体/API缓存；不将活动 MPV 缓冲或用户下载计入容量。")
            .font(.caption).foregroundStyle(.secondary)
    }
}

private struct MacResourcePreloadRows: View {
    let summary: MacResourceCacheSummary
    var body: some View {
        let preloads = summary.preloadTelemetry
        LabeledContent("播放源预取 已就绪 / 合并 / 未命中",
            value: "\(preloads.readyCount) / \(preloads.joinedCount) / \(preloads.missCount)")
        LabeledContent("预取取消数", value: "\(preloads.cancelledCount)")
        LabeledContent("首帧证据合格的打开", value: "\(summary.qualifiedTapCache.total)")
        LabeledContent("已知来源预热比例",
            value: summary.qualifiedTapCache.knownWarmFraction.map { $0.formatted(.percent.precision(.fractionLength(1))) } ?? "未观测")
        Text("首帧证据合格的打开与一般播放源预取为不同样本。")
            .font(.caption).foregroundStyle(.secondary)
        Button("复制首帧缓存诊断") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(summary.qualifiedTapCache.reportText, forType: .string)
        }
    }
}

private struct MacResourceCacheSettings: View {
    @AppStorage(ResourceCacheLimitSettings.isEnabledKey) private var limitEnabled = ResourceCacheLimitSettings.defaultIsEnabled
    @AppStorage(ResourceCacheLimitSettings.megabytesKey) private var limitMB = ResourceCacheLimitSettings.defaultLimitMegabytes
    @State private var summary: MacResourceCacheSummary?
    @State private var isWorking = false
    @State private var pendingLimitEnforcement = false
    @State private var requestedClear: MacResourceCacheCategory?
    @State private var status: String?

    private enum Operation {
        case refresh, enforce, clear(MacResourceCacheCategory)
    }

    var body: some View {
        Form {
            Section("空间占用") {
                if let summary {
                    MacResourceUsageRows(summary: summary)
                } else {
                    Text("正在统计缓存占用…").foregroundStyle(.secondary)
                }
                Button("刷新统计", systemImage: "arrow.clockwise") { run(.refresh) }.disabled(isWorking)
                if isWorking { ProgressView().controlSize(.small) }
            }
            Section("缓存上限") {
                Toggle("启用缓存上限", isOn: $limitEnabled).disabled(isWorking)
                Picker("缓存上限", selection: Binding(get: {
                    ResourceCacheLimitSettings.normalizedLimitMegabytes(limitMB)
                }, set: { limitMB = ResourceCacheLimitSettings.normalizedLimitMegabytes($0) })) {
                    ForEach(ResourceCacheLimitSettings.limitMegabytePresets, id: \.self) {
                        Text(ResourceCacheByteFormatter.megabytes($0)).tag($0)
                    }
                }.disabled(!limitEnabled || isWorking)
                Button("立即应用上限") { run(.enforce) }.disabled(!limitEnabled || isWorking)
                Text("对真实托管资源执行容量限制。Mac 缓存容量可与其他设备不同。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("清理") {
                clearButton("清理图片缓存", category: .images)
                clearButton("清理播放源及相关推荐缓存", category: .playbackMetadata)
                clearButton("清理首页推荐快照", category: .recommendationSnapshots)
                clearButton("清理全部资源缓存", category: .all)
                Text("仅清理可重新获取的托管资源。不清除账号、收藏、观看记录、下载或正在播放的媒体。")
                    .font(.caption).foregroundStyle(.secondary)
                if let status { Text(status).font(.caption).foregroundStyle(.secondary) }
            }
            if let summary {
                Section("资源加载诊断") { MacResourcePreloadRows(summary: summary) }
            }
        }.formStyle(.grouped)
            .task { if summary == nil { run(.refresh) } }
            .onChange(of: limitEnabled) { _, _ in run(.enforce) }
            .onChange(of: limitMB) { _, _ in run(.enforce) }
            .confirmationDialog("清理所选资源缓存？", isPresented: Binding(
                get: { requestedClear != nil }, set: { if !$0 { requestedClear = nil } }),
                titleVisibility: .visible, presenting: requestedClear) { category in
                    Button("清理", role: .destructive) {
                        requestedClear = nil
                        run(.clear(category))
                    }
                    Button("取消", role: .cancel) { requestedClear = nil }
                } message: { category in
                    Text("将清理\(categoryTitle(category))，这些内容可重新获取。")
                }
    }

    private func clearButton(_ title: String, category: MacResourceCacheCategory) -> some View {
        Button(title, role: .destructive) { requestedClear = category }.disabled(isWorking)
    }
    private func categoryTitle(_ category: MacResourceCacheCategory) -> String {
        switch category {
        case .images: "图片缓存"
        case .playbackMetadata: "播放源及相关推荐缓存"
        case .recommendationSnapshots: "首页推荐快照"
        case .all: "全部托管资源缓存"
        }
    }
    private func run(_ operation: Operation) {
        guard !isWorking else {
            if case .enforce = operation { pendingLimitEnforcement = true }
            return
        }
        isWorking = true
        status = nil
        Task { @MainActor in
            switch operation {
            case .refresh:
                summary = await MacResourceCacheCenter.summary()
            case .enforce:
                summary = await MacResourceCacheCenter.enforceConfiguredLimit()
                status = "已更新缓存上限与占用统计。"
            case .clear(let category):
                let before = summary?.managedBytes
                let updated = await MacResourceCacheCenter.clear(category)
                summary = updated
                if let before {
                    let freed = max(0, before - updated.managedBytes)
                    status = "清理请求已处理。托管资源占用净减少 \(ResourceCacheByteFormatter.bytes(freed))。"
                } else {
                    status = "清理请求已处理，已刷新占用统计。"
                }
            }
            // An external settings update while a clear/read is in flight
            // must not drop the new capacity policy.
            while pendingLimitEnforcement {
                pendingLimitEnforcement = false
                summary = await MacResourceCacheCenter.enforceConfiguredLimit()
            }
            isWorking = false
        }
    }
}

/// Read-only account routes backed by iOS' exact payload decoder and query policy.
/// Requests start only for the selected route, and their results never cross account epochs.
struct MacAccountLibraryPane: View {
    let destination: CiliAccountDestination
    @ObservedObject var state: WindowState
    var refreshTrigger: Int = 0
    @ObservedObject private var account = DesktopCatalog.shared.account
    @AppStorage("mac.feed.density.v1") private var density = 1
    @State private var entries: [AccountVideoEntry] = []
    @State private var folders: [FavoriteFolder] = []
    @State private var selectedFolder: FavoriteFolder?
    @State private var cursor: AccountHistoryCursor?
    @State private var nextPage = 1
    @State private var hasMore = false
    @State private var busy = false
    @State private var issue: String?
    @State private var request = UUID()
    @State private var publishedAuth: BiliAccountCredentialSnapshot?
    private var purpose: BiliAccountPurpose { destination == .favorites ? .interaction : .historyRead }
    private struct LoadIdentity: Hashable {
        let version: Int
        let folder: Int?
        let refreshTrigger: Int
    }
    private var identity: LoadIdentity {
        LoadIdentity(version: account.accountConfigurationVersion, folder: selectedFolder?.id, refreshTrigger: refreshTrigger)
    }
    private var gridColumns: [GridItem] {
        let minimum: [CGFloat] = [290, 230, 180]
        return [GridItem(.adaptive(minimum: minimum[max(0, min(density, 2))]), spacing: 18, alignment: .top)]
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if destination == .favorites {
                    if let selectedFolder {
                        HStack(spacing: 10) {
                            Button { self.selectedFolder = nil } label: {
                                Label("所有收藏夹", systemImage: "chevron.backward")
                            }
                            .buttonStyle(.bordered)
                            Text(selectedFolder.title ?? "未命名收藏夹")
                                .font(.title3.weight(.semibold))
                            Spacer()
                        }
                    } else if !folders.isEmpty {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 14)], alignment: .leading, spacing: 14) {
                            ForEach(folders) { folder in
                                Button { selectedFolder = folder } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: "folder.fill")
                                            .font(.title2)
                                            .foregroundStyle(Color.accentColor)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(folder.title ?? "未命名收藏夹")
                                                .font(.body.weight(.semibold))
                                                .lineLimit(1)
                                            Text("\(folder.mediaCount ?? 0) 个内容")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .monospacedDigit()
                                        }
                                        Spacer(minLength: 0)
                                        Image(systemName: "chevron.right")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.tertiary)
                                    }
                                    .padding(14)
                                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                if !entries.isEmpty {
                    LazyVGrid(columns: gridColumns, alignment: .leading, spacing: 24) {
                        ForEach(entries) { entry in
                            let movie = Movie(entry.videoItem)
                            let playable = DesktopCatalog.watchPage(movie) != nil
                            Button {
                                guard playable, publishedAuth == state.catalog.snapshot(purpose) else { return }
                                let resumeTime = destination == .history ? entry.resumeTime : nil
                                state.open(movie, preferredCID: entry.cid, userTap: true, accountResume: resumeTime)
                            } label: {
                                DesktopFeedCard(movie: movie, playbackProgress: entry.playbackProgress)
                                    .opacity(playable ? 1 : 0.6)
                            }
                            .buttonStyle(.plain)
                            .disabled(!playable)
                            .macVideoCardContextMenu(movie: movie, state: state, allowsBlockUP: false)
                            .accessibilityLabel(entry.title + "，" + (entry.owner?.name ?? ""))
                        }
                    }
                }
                if busy { ProgressView().frame(maxWidth: .infinity).padding(24) }
                if let issue {
                    ContentUnavailableView {
                        Label(destination.title, systemImage: destination.symbol)
                    } description: {
                        Text(issue)
                    } actions: {
                        Button("重试") { Task { await load(reset: true) } }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 32)
                } else if !busy {
                    if hasMore {
                        Button("加载更多") { Task { await load(reset: false) } }
                            .modifier(DesktopGlassControls())
                            .frame(maxWidth: .infinity)
                    } else if entries.isEmpty && (destination != .favorites || folders.isEmpty || selectedFolder != nil) {
                        ContentUnavailableView("暂无内容", systemImage: destination.symbol)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 40)
                    }
                }
            }
            .frame(maxWidth: SharedFeedHeaderLayout.maxWidth, alignment: .leading)
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .task(id: identity) {
            state.reloadHistory()
            await load(reset: true)
        }
    }
    @MainActor private func load(reset: Bool) async {
        if busy && !reset { return }
        let token = UUID()
        request = token; busy = true; issue = nil
        if reset { publishedAuth = nil; entries = []; cursor = nil; nextPage = 1; hasMore = false; if destination == .favorites && selectedFolder == nil { folders = [] } }
        let auth = state.catalog.snapshot(purpose)
        let folder = selectedFolder?.id
        func current() -> Bool {
            !Task.isCancelled && request == token && auth == state.catalog.snapshot(purpose) && folder == selectedFolder?.id
        }
        defer { if request == token { busy = false } }
        guard auth.isLoggedIn, auth.isPurposeEnabled else { issue = "登录账号后查看同步内容"; return }
        do {
            let result: AccountVideoEntryPage
            switch destination {
            case .history: result = try await state.catalog.accountHistory(cursor: cursor, auth: auth)
            case .watchLater: result = .init(entries: try await state.catalog.accountWatchLater(auth: auth), hasMore: false, nextHistoryCursor: nil)
            case .favorites:
                guard let folder else {
                    let loaded = try await state.catalog.accountFavoriteFolders(auth: auth)
                    guard current() else { return }
                    folders = loaded; return
                }
                result = try await state.catalog.accountFavoritePage(folder: folder, page: nextPage, auth: auth)
            default: return
            }
            guard current() else { return }
            var seen = Set(entries.map(\.id))
            let added = result.entries.filter { seen.insert($0.id).inserted }
            entries += added; publishedAuth = auth
            cursor = result.nextHistoryCursor; nextPage += 1; hasMore = result.hasMore && !added.isEmpty
        } catch {
            if current() { issue = error.localizedDescription }
        }
    }
}
