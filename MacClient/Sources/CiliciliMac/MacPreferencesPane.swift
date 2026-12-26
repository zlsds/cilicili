import SwiftUI
import Combine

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
    @AppStorage(CommentInlineReplyExpandPolicy.storageKey) private var replies = CommentInlineReplyExpandPolicy.defaultThreshold
    @AppStorage(CiliDynamicFilterStorage.ads) private var ads = true
    @AppStorage(CiliDynamicFilterStorage.goods) private var goods = true
    @AppStorage(CiliDynamicFilterStorage.charging) private var charging = false
    @AppStorage(CiliPrivacyStorage.incognito) private var incognito = false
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
    @AppStorage(VideoCoverDurationBadgeSettings.storageKey) private var coverDuration = true
    @AppStorage(VideoCoverStatsSettings.storageKey) private var coverStats = false
    @AppStorage(CiliDetailPreferenceStorage.expandDescription) private var expandDescription = false
    @AppStorage(CiliDetailPreferenceStorage.contentTab) private var contentTab = VideoDetailContentTab.detail
    @AppStorage(CiliDetailPreferenceStorage.showsActionCounts) private var actionCounts = true
    private let densityTitles = ["宽松", "标准", "紧凑"]
    private var codecPreference: VideoCodecPreference {
        VideoCodecPreference.resolvingStored(rawValue: codec)
    }
    private func summary(_ entry: CiliSettingsDestination) -> String {
        switch entry {
        case .interfaceSettings: appearance.title + " · " + (followsFont ? "系统字号" : manualFont.title)
        case .homeAndSearchSettings: "列密度 · " + densityTitles[min(max(density, 0), 2)] + " · " + coverRatio.title
        case .detailAndCommentSettings: "\(contentTab.pickerTitle) · \(sort.title) · 前 \(replies) 条回复"
        case .playbackSettings: codecPreference.title
            + " · " + BiliVideoQuality.title(for: quality == 0 ? nil : quality) + (hardware ? " · 硬解优先" : "")
        case .contentFilterSettings: "动态 · " + [ads, goods, charging].filter { $0 }.count.description + " 项过滤"
        case .privacySettings: incognito ? "无痕 · 不记录本机历史" : "默认"
        case .cacheSettings: "可重新获取的首页推荐快照"
        case .settingsBackup: "设置导入导出尚未迁移"
        case .developerDiagnostics: "播放器内网络诊断"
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
                    CiliAccountSections(showsMessages: account.isLoggedIn) { entry in
                        CiliAccountEntryLabel(entry: entry).tag(MacPreferencesPage.library(entry))
                    }
                }
                CiliSettingsSections { entry in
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
                Section("视频详情") {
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
                }
            }.formStyle(.grouped)
        case .shared(.playbackSettings):
            Form {
                Section("手势与播放参数") {
                    Picker("默认倍速", selection: $defaultRate) {
                        ForEach(CiliPlaybackPreferenceStorage.supportedDefaultRates, id: \.self) { rate in
                            Text("\(rate.formatted(.number.precision(.fractionLength(0...2))))×").tag(rate)
                        }
                    }
                    Toggle("双指缩放全屏", isOn: $pinchFullscreen)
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
                    Toggle("优先备用音频地址", isOn: $backupAudio)
                }
                MacCodecPreferenceSections(rawValue: $codec)
                Text("画质、编码与默认倍速应用于下次打开视频；双指缩放开关立即生效。").font(.caption).foregroundStyle(.secondary)
            }.formStyle(.grouped)
        case .shared(.contentFilterSettings):
            Form {
                Section("动态与视频") {
                    Toggle("屏蔽广告动态", isOn: $ads)
                    Toggle("屏蔽带货动态", isOn: $goods)
                    Toggle("屏蔽充电视频", isOn: $charging)
                }
                MacDynamicKeywordSections()
            }.formStyle(.grouped)
        case .shared(.privacySettings):
            Form { Section("播放记录") {
                Toggle("无痕播放", isOn: $incognito)
                Text("停止保存本机观看记录及播放进度。账号历史页面仍可主动查看。").foregroundStyle(.secondary)
            } }.formStyle(.grouped)
        case .shared(.cacheSettings): MacRecommendationCacheSettings()
        case .shared(.settingsBackup): unavailable("设置备份与恢复尚未迁移", "移动端备份服务依赖 LibraryStore，不能直接对 Mac 偏好与登录凭据执行导入。")
        case .shared(.developerDiagnostics): unavailable("网络诊断位于播放器", "开发者统一设置页尚未迁移。")
        case .account: ScrollView { AccountSettings() }
        case .shortcuts: KeysSettings()
        case .library(.accountMessages): unavailable("账号消息尚未迁移", "原通知和私信服务尚未接入 Mac。")
        case .library(.offlineCaches): unavailable("离线缓存尚未迁移", "下载和离线文件管理服务尚未接入 Mac。")
        case .library(let entry):
            if let state {
                MacAccountLibraryPane(destination: entry, state: state).id("\(entry.rawValue)|\(account.accountConfigurationVersion)")
            }
        case nil: ContentUnavailableView("请选择项目", systemImage: "gearshape")
        }
    }
    private func unavailable(_ title: String, _ detail: String) -> some View {
        ContentUnavailableView(title, systemImage: "info.circle", description: Text(detail))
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

private struct MacDynamicKeywordSections: View {
    @State private var keywords = CiliKeywordPreferencePolicy.dynamicKeywords()
    @State private var draft = ""
    @State private var confirmClear = false
    private var canAdd: Bool {
        let folded = CiliKeywordPreferencePolicy.foldedKey(draft)
        return !folded.isEmpty && !keywords.contains { CiliKeywordPreferencePolicy.foldedKey($0) == folded }
    }
    var body: some View {
        Section("自定义动态关键词") {
            HStack {
                TextField("输入关键词", text: $draft).onSubmit(add)
                Button("添加", action: add).disabled(!canAdd)
            }
            Text("关键词匹配正文、标题、视频标题和转发内容。").font(.caption).foregroundStyle(.secondary)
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
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            let next = CiliKeywordPreferencePolicy.dynamicKeywords()
            if keywords != next { keywords = next }
        }
    }
    private func add() {
        guard canAdd else { return }
        update { $0.append(draft) }
        draft = ""
    }
    private func update(_ transform: (inout [String]) -> Void) {
        var values = CiliKeywordPreferencePolicy.dynamicKeywords()
        transform(&values)
        let normalized = CiliKeywordPreferencePolicy.normalized(values)
        UserDefaults.standard.set(normalized, forKey: CiliDynamicFilterStorage.keywords)
        keywords = normalized
    }
}

private struct MacRecommendationCacheSettings: View {
    @State private var confirm = false
    @State private var clearing = false
    @State private var completed = false
    var body: some View {
        Form {
            Section("可重新获取的内容") {
                Button("清理首页推荐快照…", role: .destructive) { confirm = true }.disabled(clearing)
                if clearing { ProgressView().controlSize(.small) }
                if completed { Text("推荐快照清理请求已处理").foregroundStyle(.secondary) }
                Text("不影响账号、收藏、观看记录或正在播放的视频；推荐页面仍保留，并在下次加载时重新缓存。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("其他缓存") {
                Text("图片、离线媒体和播放缓存的统一管理尚未迁移。").foregroundStyle(.secondary)
            }
        }.formStyle(.grouped)
            .confirmationDialog("清理首页推荐快照？", isPresented: $confirm) {
                Button("清理", role: .destructive) {
                    clearing = true; completed = false
                    Task { @MainActor in
                        HomeFeedSnapshotStorage.shared.clear()
                        await HomeFeedSnapshotStorage.shared.waitForPendingOperations()
                        clearing = false; completed = true
                    }
                }
                Button("取消", role: .cancel) {}
            }
    }
}

/// Read-only account routes backed by iOS' exact payload decoder and query policy.
/// Requests start only for the selected route, and their results never cross account epochs.
private struct MacAccountLibraryPane: View {
    let destination: CiliAccountDestination
    @ObservedObject var state: WindowState
    @ObservedObject private var account = DesktopCatalog.shared.account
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
    }
    private var identity: LoadIdentity {
        LoadIdentity(version: account.accountConfigurationVersion, folder: selectedFolder?.id)
    }
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if destination == .history {
                    Section("本机记录") {
                        ForEach(state.history) { entry in
                            Button(entry.movie.title) { state.open(entry.movie, preferredCID: entry.cid, resume: true) }
                                .buttonStyle(.plain)
                        }
                        if state.history.isEmpty { Text("暂无本机记录").foregroundStyle(.secondary) }
                    }
                    Divider()
                    Text("账号记录").font(.headline)
                }
                if destination == .favorites {
                    if let selectedFolder {
                        Button { self.selectedFolder = nil } label: { Label("所有收藏夹 · " + (selectedFolder.title ?? ""), systemImage: "chevron.backward") }
                            .buttonStyle(.borderless)
                    } else {
                        ForEach(folders) { folder in
                            Button { selectedFolder = folder } label: {
                                HStack { Image(systemName: "folder"); Text(folder.title ?? "未命名收藏夹"); Spacer(); Text((folder.mediaCount ?? 0).description).foregroundStyle(.secondary) }
                                    .contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                    }
                }
                ForEach(entries) { entry in
                    let movie = Movie(entry.videoItem)
                    HStack(alignment: .top, spacing: 12) {
                        if let cover = entry.pic?.normalizedBiliURL(), let url = URL(string: cover) {
                            MacPublicMediaImage(url: url, pixelLimit: 320) { phase in
                                if let image = phase.image { image.resizable().scaledToFit() }
                                else { Image(systemName: "photo").foregroundStyle(.secondary) }
                            }.frame(width: 116, height: 65).clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(entry.title).font(.body.weight(.medium))
                            Text(entry.owner?.name ?? "").font(.caption).foregroundStyle(.secondary)
                            if let progress = entry.playbackProgress { ProgressView(value: progress).frame(maxWidth: 140) }
                            if DesktopCatalog.watchPage(movie) == nil {
                                Text("该媒体类型尚未支持 Mac 播放").font(.caption).foregroundStyle(.secondary)
                            } else {
                                Button("播放") {
                                    guard publishedAuth == state.catalog.snapshot(purpose) else { return }
                                    state.open(movie, preferredCID: entry.cid, accountResume: destination == .history ? entry.resumeTime : nil)
                                }.buttonStyle(.borderless)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                }
                if busy { ProgressView().frame(maxWidth: .infinity) }
                if let issue {
                    Text(issue).foregroundStyle(.secondary)
                    Button("重试") { Task { await load(reset: true) } }
                } else if !busy {
                    if hasMore { Button("加载更多") { Task { await load(reset: false) } } }
                    else if entries.isEmpty && (destination != .favorites || folders.isEmpty || selectedFolder != nil) {
                        Text("暂无记录").foregroundStyle(.secondary)
                    }
                }
            }.padding(16)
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
