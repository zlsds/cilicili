import SwiftUI

nonisolated enum BiliCoinSymbol {
    static let outline = "BiliCoin"
    static let filled = "BiliCoinFill"

    static func isCoinSymbol(_ name: String) -> Bool {
        name == outline || name == filled
    }
}

/// Cross-platform Bilibili coin template icon (uses Asset Catalog template SVG on iOS/iPadOS
/// and matching vector geometry on macOS SwiftPM builds without requiring an xcassets bundle).
struct BiliCoinIconView: View {
    let isFilled: Bool
    var size: CGFloat = 17

    var body: some View {
        #if os(iOS)
        Image(isFilled ? BiliCoinSymbol.filled : BiliCoinSymbol.outline)
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
        #else
        Canvas { context, canvasSize in
            let side = min(canvasSize.width, canvasSize.height)
            let scale = side / 24.0
            let ox = (canvasSize.width - side) * 0.5
            let oy = (canvasSize.height - side) * 0.5
            context.translateBy(x: ox, y: oy)
            context.scaleBy(x: scale, y: scale)

            let innerMark: Path = {
                var p = Path()
                p.addRoundedRect(in: CGRect(x: 7.2, y: 7.3, width: 9.6, height: 1.8), cornerSize: CGSize(width: 0.9, height: 0.9))
                p.addRoundedRect(in: CGRect(x: 11.1, y: 8.2, width: 1.8, height: 9.4), cornerSize: CGSize(width: 0.9, height: 0.9))
                p.addRoundedRect(in: CGRect(x: 7.3, y: 10.6, width: 9.4, height: 1.8), cornerSize: CGSize(width: 0.9, height: 0.9))
                p.addRoundedRect(in: CGRect(x: 7.3, y: 10.6, width: 1.8, height: 5.75), cornerSize: CGSize(width: 0.9, height: 0.9))
                p.addRoundedRect(in: CGRect(x: 14.9, y: 10.6, width: 1.8, height: 5.75), cornerSize: CGSize(width: 0.9, height: 0.9))
                return p
            }()

            if isFilled {
                var outer = Path()
                outer.addEllipse(in: CGRect(x: 2.0, y: 2.0, width: 20.0, height: 20.0))
                context.fill(outer, with: .foreground)
                context.blendMode = .destinationOut
                context.fill(innerMark, with: .color(.black))
            } else {
                var ring = Path()
                ring.addEllipse(in: CGRect(x: 3.15, y: 3.15, width: 17.7, height: 17.7))
                context.stroke(ring, with: .foreground, style: StrokeStyle(lineWidth: 1.8))
                context.fill(innerMark, with: .foreground)
            }
        }
        .compositingGroup()
        .frame(width: size, height: size)
        #endif
    }
}

// Canonical Mine settings hierarchy. Each host supplies only destinations it can execute.
enum CiliSettingsGroup: String, CaseIterable, Identifiable {
    case experience = "体验与浏览"
    case content = "内容与隐私"
    case advanced = "存储与高级"
    var id: Self { self }
}
enum CiliSettingsDestination: String, CaseIterable, Identifiable {
    case interfaceSettings
    case homeAndSearchSettings
    case detailAndCommentSettings
    case playbackSettings
    case contentFilterSettings
    case privacySettings
    case cacheSettings
    case settingsBackup
    case developerDiagnostics
    var id: Self { self }
    var title: String { switch self {
        case .interfaceSettings: "外观与显示"
        case .homeAndSearchSettings: "首页、动态与搜索"
        case .detailAndCommentSettings: "详情与评论"
        case .playbackSettings: "播放设置"
        case .contentFilterSettings: "内容过滤"
        case .privacySettings: "隐私设置"
        case .cacheSettings: "缓存管理"
        case .settingsBackup: "设置备份与恢复"
        case .developerDiagnostics: "开发者诊断"
    } }
    var symbol: String { switch self {
        case .interfaceSettings: "paintpalette.fill"
        case .homeAndSearchSettings: "newspaper.fill"
        case .detailAndCommentSettings: "bubble.left.and.bubble.right.fill"
        case .playbackSettings: "play.rectangle.fill"
        case .contentFilterSettings: "line.3.horizontal.decrease.circle.fill"
        case .privacySettings: "hand.raised.fill"
        case .cacheSettings: "internaldrive.fill"
        case .settingsBackup: "arrow.up.arrow.down.circle.fill"
        case .developerDiagnostics: "wrench.and.screwdriver.fill"
    } }
    var color: Color { switch self {
        case .interfaceSettings: .blue
        case .homeAndSearchSettings: .pink
        case .detailAndCommentSettings: .purple
        case .playbackSettings: .green
        case .contentFilterSettings: .orange
        case .privacySettings: .blue
        case .cacheSettings: .secondary
        case .settingsBackup: .teal
        case .developerDiagnostics: .secondary
    } }
    var group: CiliSettingsGroup { switch self {
        case .interfaceSettings: .experience
        case .homeAndSearchSettings: .experience
        case .detailAndCommentSettings: .experience
        case .playbackSettings: .experience
        case .contentFilterSettings: .content
        case .privacySettings: .content
        case .cacheSettings: .advanced
        case .settingsBackup: .advanced
        case .developerDiagnostics: .advanced
    } }
    var identifier: String { switch self {
        case .interfaceSettings: "mine.settings.interface"
        case .homeAndSearchSettings: "mine.settings.homeAndSearch"
        case .detailAndCommentSettings: "mine.settings.detailAndComment"
        case .playbackSettings: "mine.settings.playback"
        case .contentFilterSettings: "mine.settings.contentFilter"
        case .privacySettings: "mine.settings.privacy"
        case .cacheSettings: "mine.settings.cache"
        case .settingsBackup: "mine.settings.backup"
        case .developerDiagnostics: "mine.settings.diagnostics"
    } }
}

struct CiliSettingsSections<Row: View>: View {
    var includes: (CiliSettingsDestination) -> Bool = { _ in true }
    @ViewBuilder let row: (CiliSettingsDestination) -> Row
    var body: some View {
        ForEach(CiliSettingsGroup.allCases) { group in
            let items = CiliSettingsDestination.allCases.filter { $0.group == group && includes($0) }
            if !items.isEmpty {
                Section(group.rawValue) { ForEach(items) { entry in row(entry).accessibilityIdentifier(entry.identifier) } }
            }
        }
    }
}
nonisolated enum CiliDynamicFilterStorage {
    static let ads = "cc.bili.content.blocksAdDynamics.v1"
    static let goods = "cc.bili.content.blocksGoodsDynamics.v1"
    static let charging = "cc.bili.content.blocksChargingVideos.v1"
    static let keywords = "cc.bili.content.blockedDynamicKeywords.v1"
}

/// One title/icon/description layout for a wide settings list. The system selection
/// material comes from List, not from an additional glass capsule around the label.
struct CiliSettingsEntryLabel: View {
    let entry: CiliSettingsDestination
    var subtitle: String?
    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            SettingsRowIconBadge(systemImage: entry.symbol, color: entry.color)
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.title).font(.body.weight(.medium))
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }.padding(.vertical, 4).accessibilityElement(children: .combine)
    }
}

enum AppAppearanceMode: String, CaseIterable, Identifiable {
    nonisolated static let storageKey = "cc.bili.appearance.mode.v1"
    case system, light, dark
    var id: String { rawValue }
    var title: String {
        switch self {
        case .system: "跟随系统"
        case .light: "浅色"
        case .dark: "深色"
        }
    }
    var preferredColorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

enum CiliPrivacyStorage {
    static let incognito = "cc.bili.privacy.incognitoModeEnabled.v1"
}

enum CiliAccountDestination: String, CaseIterable, Identifiable {
    case accountMessages, history, favorites, watchLater, offlineCaches
    var id: Self { self }
    var title: String { switch self {
        case .accountMessages: "账号消息"
        case .history: "观看记录"
        case .favorites: "账号收藏"
        case .watchLater: "稍后再看"
        case .offlineCaches: "离线缓存"
    } }
    var symbol: String { switch self {
        case .accountMessages: "bell.badge"
        case .history: "clock.arrow.circlepath"
        case .favorites: "star.fill"
        case .watchLater: "clock.badge.checkmark"
        case .offlineCaches: "arrow.down.circle.fill"
    } }
    var color: Color { switch self {
        case .accountMessages: .red
        case .history: .teal
        case .favorites: .orange
        case .watchLater: .indigo
        case .offlineCaches: .purple
    } }
}
struct CiliAccountSections<Row: View>: View {
    var showsMessages: Bool
    @ViewBuilder let row: (CiliAccountDestination) -> Row
    var body: some View {
        Section("账号内容") {
            ForEach(CiliAccountDestination.allCases.filter { showsMessages || $0 != .accountMessages }) { entry in row(entry) }
        }
    }
}

struct SettingsRowIconBadge: View {
    nonisolated static let sideLength: CGFloat = 28
    nonisolated static let cornerRadius: CGFloat = 7
    nonisolated static let symbolPointSize: CGFloat = 14
    nonisolated static let backgroundOpacity: Double = 0.13
    nonisolated static let titleSpacing: CGFloat = 13

    let systemImage: String
    let color: Color

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: Self.symbolPointSize, weight: .semibold))
            .foregroundStyle(color)
            .frame(width: Self.sideLength, height: Self.sideLength)
            .background(
                color.opacity(Self.backgroundOpacity),
                in: RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
            )
            .accessibilityHidden(true)
    }
}


struct CiliAccountEntryLabel: View {
    let entry: CiliAccountDestination
    var body: some View {
        HStack(spacing: SettingsRowIconBadge.titleSpacing) {
            SettingsRowIconBadge(systemImage: entry.symbol, color: entry.color)
            Text(entry.title)
        }.padding(.vertical, 4)
    }
}

struct CiliAppearancePicker: View {
    @Binding var appearance: AppAppearanceMode
    var body: some View {
        Picker("外观", selection: $appearance) {
            ForEach(AppAppearanceMode.allCases) { Text($0.title).tag($0) }
        }.pickerStyle(.menu)
    }
}

enum VideoCoverDurationBadgeSettings {
    static let storageKey = "cc.bili.display.videoCoverDurationBadgesEnabled.v1"
    static let defaultIsEnabled = false
}

nonisolated enum VideoCoverAspectRatio: String, CaseIterable, Hashable, Identifiable, Codable, Sendable {
    case sixteenByNine = "16:9"
    case sixteenByTen = "16:10"
    case fourByThree = "4:3"

    static let storageKey = "cc.bili.display.videoCoverAspectRatio.v1"
    static let defaultValue: Self = .sixteenByNine

    var id: String { rawValue }
    var title: String { rawValue }

    /// Width-to-height ratio (e.g. `16/9`, `16/10`, `4/3`).
    var ratio: CGFloat {
        switch self {
        case .sixteenByNine: 16.0 / 9.0
        case .sixteenByTen: 16.0 / 10.0
        case .fourByThree: 4.0 / 3.0
        }
    }

    var heightToWidthRatio: CGFloat { 1.0 / ratio }

    func height(forWidth width: CGFloat) -> CGFloat {
        (max(width, 0) * heightToWidthRatio).rounded()
    }

    func size(forWidth width: CGFloat) -> CGSize {
        let clampedWidth = max(width, 0)
        return CGSize(width: clampedWidth, height: height(forWidth: clampedWidth))
    }

    var compactRowCoverSize: CGSize { size(forWidth: 140) }
    var libraryRowCoverSize: CGSize { size(forWidth: 92) }
    var dynamicCompactCoverSize: CGSize { size(forWidth: 118) }

    static func normalized(_ rawValue: String?) -> Self {
        guard let rawValue, let value = Self(rawValue: rawValue) else { return defaultValue }
        return value
    }
}

enum VideoCoverStatsSettings { static let storageKey = "cc.bili.display.videoCoverStatsEnabled.v1" }

enum VideoDetailContentTab: String, CaseIterable, Identifiable {
    case detail, comments
    var id: Self { self }
    var title: String { self == .detail ? "详情" : "评论" }
    var pickerTitle: String { self == .detail ? "简介" : "评论" }
    var systemImage: String { self == .detail ? "text.alignleft" : "bubble.left.and.bubble.right" }
}
// Canonical shared keys and behavior for settings actually supported on both hosts.
nonisolated enum CiliPlaybackPreferenceStorage {
    static let defaultRate = "cc.bili.playback.defaultPlaybackRate.v1"
    static let pinchFullscreen = "cc.bili.player.pinchFullscreenGesture.v1"
    static let supportedDefaultRates: [Double] = [0.75, 1.0, 1.25, 1.5, 2.0]
    static func normalizedDefaultRate(_ rate: Double) -> Double { supportedDefaultRates.contains(rate) ? rate : 1 }
    static func readDefaultRate(in defaults: UserDefaults = .standard) -> Double {
        normalizedDefaultRate(defaults.object(forKey: defaultRate) as? Double ?? 1)
    }
    static func pinchEnabled(in defaults: UserDefaults = .standard, defaultValue: Bool) -> Bool {
        defaults.object(forKey: pinchFullscreen) as? Bool ?? defaultValue
    }
}
nonisolated enum CiliDetailPreferenceStorage {
    static let expandDescription = "cc.bili.videoDetail.defaultExpandDescriptionEnabled.v1"
    static let contentTab = "cc.bili.videoDetail.defaultContentTab.v1"
    static let showsActionCounts = "cc.bili.videoDetail.showsActionCounts.v1"
    static let defaultShowsActionCounts = false
}
nonisolated enum CiliDisplayPreferenceStorage {
    static let darkCoverDimming = "cc.bili.display.darkModeCoverDimmingEnabled.v1"
}
nonisolated enum CiliKeywordPreferencePolicy {
    static func foldedKey(_ keyword: String) -> String {
        keyword.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
    }
    static func normalized(_ keywords: [String]) -> [String] {
        var seen = Set<String>()
        return keywords.compactMap { keyword in
            let value = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, seen.insert(foldedKey(value)).inserted else { return nil }
            return value
        }
    }
    static func dynamicKeywords(in defaults: UserDefaults = .standard) -> [String] {
        normalized(defaults.stringArray(forKey: CiliDynamicFilterStorage.keywords) ?? [])
    }
}


/// Native controls shared across iOS and macOS. These are user-entered
/// declared region labels and optional carrier, not hostnames or GPS data.
struct PlaybackRegionalCDNPreferenceEditor:View {
    let read:(PlaybackCDNRegionalPreference.NetworkLane)->PlaybackCDNRegionalPreference
    let save:(PlaybackCDNRegionalPreference,PlaybackCDNRegionalPreference.NetworkLane)->Void
    @State private var lane=PlaybackCDNRegionalPreference.NetworkLane.local
    @State private var regions=""
    @State private var carrier=""
    @State private var saved=PlaybackCDNRegionalPreference.automatic
    private var draft:PlaybackCDNRegionalPreference? {
        .configuration(regions:regions,carrier:carrier)
    }
    private func loadDraft(){
        let value=read(lane)
        saved=value
        regions=value.regionCodes.joined(separator:", ")
        carrier=value.carrierCode ?? ""
    }
    var body:some View {
        VStack(alignment:.leading,spacing:10){
            Picker("地区偏好网络",selection:$lane){
                ForEach(PlaybackCDNRegionalPreference.NetworkLane.allCases){item in
                    Text(item.title).tag(item)
                }
            }
            .pickerStyle(.segmented)
            TextField("地区代码（如 bj,tj）",text:$regions)
                .accessibilityIdentifier("playback.cdn.regional.regions")
            TextField("运营商代码（可留空）",text:$carrier)
                .accessibilityIdentifier("playback.cdn.regional.carrier")
            HStack {
                Text("当前："+saved.displayTitle).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("保存"){
                    if let draft {save(draft,lane);loadDraft()}
                }
                .disabled(draft==nil || draft==saved)
                .accessibilityIdentifier("playback.cdn.regional.save")
            }
            if draft==nil{
                Text("请输入逗号分隔的国内地区代码；留空地区和运营商可恢复自动。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text("仅在自动选择线路时生效。优先使用已下发的地区线路；实际播放稳定性、测速和健康记录优先。当前视频若未下发对应签名地址，则继续正常自动选择，不生成线路。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .onAppear {
            lane = .current(isCellularNetwork:CellularBiliTrafficCompatibility.currentState.isCellularNetwork)
            loadDraft()
        }
        .onChange(of:lane){_,_ in loadDraft()}
    }
}
