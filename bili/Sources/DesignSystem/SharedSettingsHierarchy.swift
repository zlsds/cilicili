import SwiftUI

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
enum CiliDynamicFilterStorage {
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
