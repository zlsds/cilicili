import SwiftUI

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
    private let densityTitles = ["宽松", "标准", "紧凑"]
    private var codecChoices: [VideoCodecPreference] {
        var values = [VideoCodecPreference.preferHEVC, .preferAV1, .fallbackWithoutAV1, .forceHEVC, .forceH264]
        values = values.filter(\.isAvailableOnCurrentDevice)
        let stored = VideoCodecPreference(codecOrder: codec.split(separator: ",").compactMap { VideoCodecFamily(storageToken: String($0)) })
        if !values.contains(stored) { values.append(stored) }
        return values
    }
    private func summary(_ entry: CiliSettingsDestination) -> String {
        switch entry {
        case .interfaceSettings: appearance.title
        case .homeAndSearchSettings: "列密度 · " + densityTitles[min(max(density, 0), 2)]
        case .detailAndCommentSettings: "\(sort.title) · 前 \(replies) 条回复"
        case .playbackSettings: (codecChoices.first { $0.rawValue == codec }?.title ?? VideoCodecPreference.defaultValue.title)
            + " · " + BiliVideoQuality.title(for: quality == 0 ? nil : quality) + (hardware ? " · 硬解优先" : "")
        case .contentFilterSettings: "动态 · " + [ads, goods, charging].filter { $0 }.count.description + " 项过滤"
        case .privacySettings: incognito ? "无痕 · 不记录本机历史" : "默认"
        case .cacheSettings: "缓存管理尚未迁移"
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
            }.listStyle(.sidebar).frame(minWidth: 190, idealWidth: 260, maxWidth: 330)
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
            Form { Section("外观与主题") {
                CiliAppearancePicker(appearance: $appearance)
            } }.formStyle(.grouped)
        case .shared(.homeAndSearchSettings):
            Form { Section("推荐与热门") {
                Picker("列密度", selection: $density) {
                    ForEach(densityTitles.indices, id: \.self) { Text(densityTitles[$0]).tag($0) }
                }
            } }.formStyle(.grouped)
        case .shared(.detailAndCommentSettings): MacCommentSettings()
        case .shared(.playbackSettings):
            Form {
                Section("画质与编码") {
                    Picker("视频默认画质", selection: $quality) {
                        Text(BiliVideoQuality.title(for: nil)).tag(0)
                        ForEach(BiliVideoQuality.supportedQualities, id: \.self) { Text(BiliVideoQuality.title(for: $0)).tag($0) }
                    }
                    Picker("编码优先级", selection: $codec) {
                        ForEach(codecChoices) { Text($0.title).tag($0.rawValue) }
                    }
                    Toggle("硬解优先", isOn: $hardware)
                    Toggle("优先备用音频地址", isOn: $backupAudio)
                }
                Text("应用于下次打开视频，当前播放不被打断。").foregroundStyle(.secondary)
            }.formStyle(.grouped)
        case .shared(.contentFilterSettings):
            Form { Section("动态") {
                Toggle("屏蔽广告动态", isOn: $ads)
                Toggle("屏蔽带货动态", isOn: $goods)
                Toggle("屏蔽充电视频", isOn: $charging)
            } }.formStyle(.grouped)
        case .shared(.privacySettings):
            Form { Section("播放记录") {
                Toggle("无痕播放", isOn: $incognito)
                Text("停止保存本机观看记录及播放进度。账号历史页面仍可主动查看。").foregroundStyle(.secondary)
            } }.formStyle(.grouped)
        case .shared(.cacheSettings): unavailable("缓存管理尚未迁移", "本机图片、媒体缓存生命周期还未接入移动端缓存清理服务。")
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
