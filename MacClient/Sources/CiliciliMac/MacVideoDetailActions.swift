import AppKit
import SwiftUI

struct MacDetailInteractionIdentity: Hashable {
    let bvid: String?
    let aid: Int?
    let accountEpoch: Int
}

struct MacDetailInteractionContext {
    let aid: Int
    let bvid: String
    let auth: BiliAccountCredentialSnapshot

    var mutationIssue: String? { Self.mutationIssue(for: auth) }

    static func mutationIssue(for auth: BiliAccountCredentialSnapshot) -> String? {
        guard auth.isLoggedIn else { return "登录后可互动" }
        guard auth.csrfToken?.trimmedNil != nil else { return "登录状态缺少互动授权，请重新登录" }
        return nil
    }

    static func message(for error: Error) -> String {
        switch error {
        case BiliAPIError.missingSESSDATA: "请先登录"
        case BiliAPIError.missingCSRF: "登录状态缺少互动授权，请重新登录"
        case BiliAPIError.api(_, let message): message?.trimmedNil ?? error.localizedDescription
        default: error.localizedDescription
        }
    }
}

enum MacVideoAction: CaseIterable {
    case like, coin, favorite

    struct Appearance: Equatable {
        let title: String
        let symbol: String
        let isSelected: Bool
    }

    func appearance(for state: VideoInteractionState?) -> Appearance {
        switch self {
        case .like:
            let liked = state?.isLiked == true
            return Appearance(title: liked ? "取消点赞" : "点赞",
                symbol: liked ? "hand.thumbsup.fill" : "hand.thumbsup", isSelected: liked)
        case .coin:
            let coined = state?.isCoined == true
            return Appearance(title: coined ? "已投币" : "投币",
                symbol: coined ? BiliCoinSymbol.filled : BiliCoinSymbol.outline, isSelected: coined)
        case .favorite:
            let favorite = state?.isFavorited == true
            return Appearance(title: favorite ? "已收藏" : "收藏",
                symbol: favorite ? "star.fill" : "star", isSelected: favorite)
        }
    }

    static func availableCoinCounts(for state: VideoInteractionState) -> [Int] {
        let remaining = 2 - min(2, max(0, state.coinCount))
        return remaining == 0 ? [] : Array(1...remaining)
    }
}

@MainActor
private final class MacDetailStyleCache {
    static let shared = MacDetailStyleCache()

    private var cachedPointSizes: AppTypography.MacPointSizes?
    private var cachedAccentLight: Color?
    private var cachedAccentDark: Color?
    private var observer: NSObjectProtocol?

    private init() {
        observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.invalidate()
            }
        }
    }

    func invalidate() {
        cachedPointSizes = nil
        cachedAccentLight = nil
        cachedAccentDark = nil
    }

    var pointSizes: AppTypography.MacPointSizes {
        if let cachedPointSizes { return cachedPointSizes }
        let computed = AppTypography.MacPointSizes(preference: .stored())
        cachedPointSizes = computed
        return computed
    }

    func accent(for scheme: ColorScheme) -> Color {
        if scheme == .light, let cachedAccentLight { return cachedAccentLight }
        if scheme != .light, let cachedAccentDark { return cachedAccentDark }
        let resolved: Color
        if let raw = UserDefaults.standard.string(forKey: Color.macThemeTintHexStorageKey),
           let rgb = Self.parseMacHexRGB(raw)
        {
            if scheme == .light {
                resolved = Color(
                    red: max(0, rgb.r * 0.78),
                    green: max(0, rgb.g * 0.72),
                    blue: max(0, rgb.b * 0.78))
            } else {
                resolved = Color(red: rgb.r, green: rgb.g, blue: rgb.b)
            }
        } else {
            resolved = .accentColor
        }
        if scheme == .light {
            cachedAccentLight = resolved
        } else {
            cachedAccentDark = resolved
        }
        return resolved
    }

    private static func parseMacHexRGB(_ raw: String) -> (r: Double, g: Double, b: Double)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "#", with: "")
        guard trimmed.count == 6, let value = UInt64(trimmed, radix: 16) else { return nil }
        return (
            r: Double((value >> 16) & 0xFF) / 255.0,
            g: Double((value >> 8) & 0xFF) / 255.0,
            b: Double(value & 0xFF) / 255.0
        )
    }
}

@MainActor
enum MacDetailType {
    private static var pointSizes: AppTypography.MacPointSizes { MacDetailStyleCache.shared.pointSizes }

    static func font(_ role: AppTypography.Role, weight: Font.Weight = .regular) -> Font {
        .system(size: pointSizes.pointSize(for: role), weight: weight)
    }

    static var bodyLineSpacing: CGFloat { pointSizes.body * 0.26 }
}

struct MacReadingTypography: DynamicProperty {
    @AppStorage(AppTypography.Preference.followsSystemFontSizeKey) private var follows = AppTypography.Preference.followsSystemByDefault
    @AppStorage(AppTypography.Preference.manualFontSizeKey) private var size = AppManualFontSize.defaultValue
    var pointSizes: AppTypography.MacPointSizes {
        .init(preference: .init(followsSystemFontSize: follows, manualSize: size))
    }
    func font(_ role: AppTypography.Role, weight: Font.Weight = .regular) -> Font {
        .system(size: pointSizes.pointSize(for: role), weight: weight)
    }
}

extension Color {
    static let macThemeTintHexStorageKey = "cc.bili.appearance.tintColorHex.v1"

    @MainActor
    static func macDetailAccent(for scheme: ColorScheme) -> Color {
        MacDetailStyleCache.shared.accent(for: scheme)
    }
}

struct MacDetailAvatar: View {
    let rawURL:String?
    let size:CGFloat
    var pixelLimit=240
    var strictPublicAvatar=false

    private var url: URL? {
        if strictPublicAvatar{return SharedBiliImageTransport.validatedAvatarURL(rawURL)}
        guard let rawURL, let candidate = URL(string: rawURL.normalizedBiliURL()),
              candidate.scheme == "https", candidate.host != nil else { return nil }
        return candidate
    }

    var body: some View {
        let source=url
        let thumbnail=strictPublicAvatar ? source.flatMap{
            SharedBiliImageTransport.validatedAvatarThumbnail(source:$0,pixelSize:pixelLimit)
        }:nil
        return MacPublicMediaImage(url:thumbnail ?? source,fallback:thumbnail != nil ? source:nil,
            pixelLimit:pixelLimit,strictPublicAvatar:strictPublicAvatar) { phase in
            if let image = phase.image {
                image.resizable().scaledToFit()
            } else {
                Image(systemName: "person.crop.circle.fill")
                    .resizable().scaledToFit().foregroundStyle(.tertiary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }
}

struct MacVideoDetailHeading: View {
    @ObservedObject var state: WindowState

    var body: some View {
        let movie = state.current
        let detail = state.currentDetail
        let fileTitle = state.fileTitle
        HStack(spacing: 7) {
            if movie != nil {
                MacDetailAvatar(rawURL: detail?.owner?.face ?? movie?.owner?.face, size: 26)
            }
            VStack(alignment: .leading, spacing: 1) {
            Text(detail?.title?.trimmedNil ?? movie?.title ?? fileTitle ?? "")
                .font(.headline).lineLimit(1).truncationMode(.tail)
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: 6) {
            if let name = detail?.owner?.name.trimmedNil.flatMap({ $0 == "Unknown" ? nil : $0 }) ?? movie?.owner?.name?.trimmedNil {
                if let mid = detail?.owner?.mid ?? movie?.owner?.mid, mid > 0,
                   let url = URL(string: "https://space.bilibili.com/\(mid)") {
                    Link(name, destination: url).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                } else {
                    Text(name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            if let count = detail?.stat?.view ?? movie?.viewCount {
                Text("\(DesktopFeedCard.count(count)) 播放").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            }.lineLimit(1)
            }
        }
        .accessibilityIdentifier("ui.mac.player.detail.heading")
    }


}

struct MacVideoActions: View {
    let url: URL
    let movie: Movie
    let catalog: DesktopCatalog
    let context: MacDetailInteractionContext?
    let stat: VideoStat?
    var onOpenDiagnostics: (() -> Void)? = nil

    private enum Dialog: String, Identifiable {
        case coin, favorite
        var id: Self { self }
    }

    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(CiliDetailPreferenceStorage.showsActionCounts) private var showsCounts = CiliDetailPreferenceStorage.defaultShowsActionCounts
    @State private var relation: VideoInteractionState?
    @State private var baseline: VideoInteractionState?
    @State private var issue: String?
    @State private var readAttempt = 0
    @State private var pending: Task<Void, Never>?
    @State private var dialog: Dialog?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                buttons(iconOnly: false).fixedSize(horizontal: true, vertical: false)
                buttons(iconOnly: true)
            }
            if let issue, dialog == nil {
                HStack(spacing: 8) {
                    Text(issue).font(MacDetailType.font(.metadata)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if relation == nil, context?.auth.isLoggedIn == true {
                        Button("重试") { readAttempt += 1 }.disabled(pending != nil)
                    }
                }
            }
        }
        .accessibilityIdentifier("ui.mac.player.detail.actions")
        .task(id: readAttempt) { await readState() }
        .onDisappear { pending?.cancel(); pending = nil }
        .sheet(item: $dialog) { item in
            if let context, let relation {
                switch item {
                case .coin:
                    MacCoinSheet(counts: MacVideoAction.availableCoinCounts(for: relation), isLiked: relation.isLiked,
                        isSubmitting: pending != nil, issue: issue) { count, selectLike in
                        addCoin(count, selectLike: selectLike, from: relation, context: context)
                    }
                case .favorite:
                    MacFavoriteSheet(catalog: catalog, context: context, isSubmitting: pending != nil, issue: issue) {
                        before, after in
                        saveFavorites(before: before, after: after, from: relation, context: context)
                    }
                }
            }
        }
    }

    private func buttons(iconOnly: Bool) -> some View {
        HStack(spacing: 6) {
            action(.like, iconOnly: iconOnly) {
                guard let context, var next = relation else { return }
                next.isLiked.toggle()
                let updated = next
                submit(context) {
                    try await catalog.setVideoLike(aid: context.aid, liked: updated.isLiked, expectedAuth: context.auth)
                    return updated
                }
            }
            action(.coin, iconOnly: iconOnly) { issue = nil; dialog = .coin }
            action(.favorite, iconOnly: iconOnly) { issue = nil; dialog = .favorite }

            ShareLink(item: url, subject: Text(movie.title)) {
                actionLabel("分享", symbol: "square.and.arrow.up", count: nil, iconOnly: iconOnly)
            }
            .buttonStyle(.bordered).buttonBorderShape(.capsule)
            .help("分享")
            .accessibilityIdentifier("ui.mac.player.detail.share")

            Menu {
                Button("复制链接", systemImage: "link") { copy(url.absoluteString) }
                Button("复制 BV 号", systemImage: "number") { copy(movie.bvid) }
                Link(destination: url) { Label("在哔哩哔哩打开", systemImage: "arrow.up.right") }
                if let onOpenDiagnostics {
                    Divider()
                    Button("播放器网络诊断", systemImage: "waveform.path.ecg") { onOpenDiagnostics() }
                }
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuIndicator(.hidden)
            .menuStyle(.borderlessButton)
            .help("更多视频操作")
            .accessibilityLabel("更多视频操作")
        }
        .controlSize(.regular)
    }

    private func action(_ kind: MacVideoAction, iconOnly: Bool, perform: @escaping () -> Void) -> some View {
        let appearance = kind.appearance(for: relation)
        let count = count(for: kind)
        let maxed = kind == .coin && (relation?.coinCount ?? 0) >= 2
        let help = context?.mutationIssue ?? (maxed ? "已投满 2 枚" : appearance.title)
        return Button(action: perform) {
            actionLabel(appearance.title, symbol: appearance.symbol, count: showsCounts ? count : nil, iconOnly: iconOnly)
                .foregroundStyle(appearance.isSelected ? Color.macDetailAccent(for: colorScheme) : .primary)
        }
        .buttonStyle(.bordered).buttonBorderShape(.capsule)
        .disabled(context == nil || context?.mutationIssue != nil || relation == nil || pending != nil || maxed)
        .help(help)
        .accessibilityLabel(appearance.title)
        .accessibilityValue(kind == .coin && maxed ? "已投满 2 枚" : count.map(String.init) ?? "")
        .accessibilityAddTraits(appearance.isSelected ? .isSelected : [])
    }

    private func actionLabel(_ title: String, symbol: String, count: Int?, iconOnly: Bool) -> some View {
        HStack(spacing: 4) {
            if BiliCoinSymbol.isCoinSymbol(symbol) {
                BiliCoinIconView(isFilled: symbol == BiliCoinSymbol.filled, size: 15)
            } else {
                Image(systemName: symbol)
            }
            if !iconOnly {
                if let count { Text(DesktopFeedCard.count(count)).monospacedDigit() }
                else { Text(title) }
            }
        }.accessibilityLabel(title)
    }

    private func count(for kind: MacVideoAction) -> Int? {
        let original: Int?
        let delta: Int
        switch kind {
        case .like:
            original = stat?.like
            delta = (relation?.isLiked == true ? 1 : 0) - (baseline?.isLiked == true ? 1 : 0)
        case .coin:
            original = stat?.coin
            delta = (relation?.coinCount ?? 0) - (baseline?.coinCount ?? 0)
        case .favorite:
            original = stat?.favorite
            delta = (relation?.isFavorited == true ? 1 : 0) - (baseline?.isFavorited == true ? 1 : 0)
        }
        return original.map { max(0, $0 + delta) }
    }

    private func readState() async {
        guard let context, context.auth.isLoggedIn else { return }
        issue = nil
        do {
            let state = try await catalog.videoInteractionState(aid: context.aid, bvid: context.bvid, expectedAuth: context.auth)
            try Task.checkCancellation()
            guard catalog.snapshot(.interaction) == context.auth else { return }
            if baseline == nil { baseline = state }
            relation = state
            issue = context.mutationIssue
        } catch {
            guard !Task.isCancelled, catalog.snapshot(.interaction) == context.auth else { return }
            issue = MacDetailInteractionContext.message(for: error)
        }
    }

    private func submit(_ context: MacDetailInteractionContext, operation: @escaping @MainActor () async throws -> VideoInteractionState) {
        guard pending == nil, context.mutationIssue == nil, catalog.snapshot(.interaction) == context.auth else { return }
        issue = nil
        pending = Task { @MainActor in
            defer { if !Task.isCancelled { pending = nil } }
            do {
                let confirmed = try await operation()
                try Task.checkCancellation()
                guard catalog.snapshot(.interaction) == context.auth else { return }
                relation = confirmed
                dialog = nil
            } catch {
                guard !Task.isCancelled, catalog.snapshot(.interaction) == context.auth else { return }
                let confirmed = try? await catalog.videoInteractionState(aid: context.aid, bvid: context.bvid,
                    expectedAuth: context.auth)
                guard !Task.isCancelled, catalog.snapshot(.interaction) == context.auth else { return }
                if let confirmed { relation = confirmed }
                else { dialog = nil; relation = nil }
                issue = MacDetailInteractionContext.message(for: error)
            }
        }
    }

    private func addCoin(_ count: Int, selectLike: Bool, from state: VideoInteractionState,
                         context: MacDetailInteractionContext) {
        guard MacVideoAction.availableCoinCounts(for: state).contains(count) else { return }
        submit(context) {
            let liked = try await catalog.addVideoCoin(aid: context.aid, count: count, selectLike: selectLike,
                expectedAuth: context.auth)
            var updated = state
            updated.coinCount += count
            if liked == true { updated.isLiked = true }
            if selectLike, liked == nil, !state.isLiked {
                if let refreshed = try? await catalog.videoInteractionState(aid: context.aid, bvid: context.bvid,
                    expectedAuth: context.auth) {
                    updated.isLiked = refreshed.isLiked
                }
            }
            return updated
        }
    }

    private func saveFavorites(before: Set<Int>, after: Set<Int>, from state: VideoInteractionState,
                               context: MacDetailInteractionContext) {
        submit(context) {
            try await catalog.setVideoFavorite(aid: context.aid, added: after.subtracting(before),
                removed: before.subtracting(after), expectedAuth: context.auth)
            var updated = state
            updated.isFavorited = !after.isEmpty
            return updated
        }
    }

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }
}

private struct MacCoinSheet: View {
    let counts: [Int]
    let isLiked, isSubmitting: Bool
    let issue: String?
    let submit: (Int, Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var count = 1
    @State private var selectLike = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("投币").font(MacDetailType.font(.sectionTitle, weight: .semibold))
            if counts.count > 1 {
                Picker("数量", selection: $count) {
                    ForEach(counts, id: \.self) { count in Text("\(count) 枚").tag(count) }
                }.pickerStyle(.segmented).disabled(isSubmitting)
            } else if counts.count == 1 {
                Text("1 枚")
            } else {
                Text("已投满 2 枚")
            }
            if !isLiked, !counts.isEmpty { Toggle("同时点赞", isOn: $selectLike).disabled(isSubmitting) }
            if let issue { Text(issue).foregroundStyle(.secondary) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction).disabled(isSubmitting)
                Button("确认投币") { submit(count, selectLike) }.keyboardShortcut(.defaultAction)
                    .disabled(isSubmitting || !counts.contains(count))
            }
        }
        .padding(20).frame(width: 310)
        .onChange(of: counts) { _, available in if let first = available.first { count = first } }
        .interactiveDismissDisabled(isSubmitting)
    }
}

private struct MacFavoriteSheet: View {
    let catalog: DesktopCatalog
    let context: MacDetailInteractionContext
    let isSubmitting: Bool
    let issue: String?
    let submit: (Set<Int>, Set<Int>) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var folders: [FavoriteFolder]?
    @State private var original = Set<Int>()
    @State private var selected = Set<Int>()
    @State private var readIssue: String?
    @State private var readAttempt = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("收藏夹").font(MacDetailType.font(.sectionTitle, weight: .semibold))
            if let folders {
                if folders.isEmpty { Text("暂无收藏夹").foregroundStyle(.secondary) }
                else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(folders) { folder in
                                Toggle(folder.displayTitle, isOn: Binding(
                                    get: { selected.contains(folder.id) },
                                    set: { value in
                                        if value { selected.insert(folder.id) }
                                        else { selected.remove(folder.id) }
                                    }))
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 260)
                    .disabled(isSubmitting)
                }
            } else if let readIssue {
                Text(readIssue).foregroundStyle(.secondary)
                Button("重试") { readAttempt += 1 }
            } else {
                ProgressView("正在加载收藏夹").controlSize(.small)
            }
            if let issue { Text(issue).foregroundStyle(.secondary) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction).disabled(isSubmitting)
                Button("保存") { submit(original, selected) }.keyboardShortcut(.defaultAction)
                    .disabled(isSubmitting || original == selected)
            }
        }
        .padding(20).frame(width: 340)
        .interactiveDismissDisabled(isSubmitting)
        .task(id: readAttempt) {
            readIssue = nil
            do {
                let items = try await catalog.favoriteFolders(aid: context.aid, expectedAuth: context.auth)
                try Task.checkCancellation()
                let saved = Set(items.filter(\.isFavorited).map(\.id))
                folders = items; original = saved; selected = saved
            } catch {
                if !Task.isCancelled { readIssue = MacDetailInteractionContext.message(for: error) }
            }
        }
    }
}
