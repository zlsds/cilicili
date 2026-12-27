import SwiftUI

// Reuse iPhone's account-fenced pagination, stable MID ordering and duplicate/terminal-page policy.
struct MacFollowingPage: Decodable {
    let list: [DynamicFollowingRawItem]
    let total: Int
    enum CodingKeys: String, CodingKey { case list, total }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        list = try c.decodeIfPresent([DynamicFollowingRawItem].self, forKey: .list) ?? []
        total = c.lossyInt(.total) ?? 0
    }
    init(list: [DynamicFollowingRawItem], total: Int) { self.list = list; self.total = total }
}

extension DynamicFollowingRawItem: Decodable {
    enum CodingKeys: String, CodingKey { case mid, uname, name, face }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(mid: c.lossyInt(.mid) ?? 0, name: c.lossyStr(.uname, .name) ?? "", face: c.lossyStr(.face))
    }
}

struct MacBrowseFilterKey: Hashable {
    let section: WindowState.Section
    let hostMID: Int?
    let accountEpoch: Int
}

@MainActor final class MacFollowingDirectory: ObservableObject {
    @Published private(set) var rows: [DynamicFollowingEntry] = []
    @Published private(set) var hasMore = false
    @Published private(set) var loading = false
    @Published private(set) var issue: String?
    private var engine = DynamicFollowingPaginationEngine()
    private var ticket = UUID()

    func reset() {
        ticket = UUID()
        engine.resetForAccount(accountIdentityKey: "", isLoggedIn: false)
        rows = []; hasMore = false; loading = false; issue = nil
    }

    func load(using catalog: DesktopCatalog, next: Bool = false, retry: Bool = false) async {
        let purpose = BiliRequestAccountUse.dynamic.purpose
        let auth = catalog.snapshot(purpose)
        var scope = catalog.account.accountCacheIdentityKey(for: purpose, multiAccountEnabled: true)
        var loggedIn = auth.isLoggedIn
        #if DEBUG
        if MacDynamicRailFixture.enabled { scope = "offline-fixture"; loggedIn = true }
        #endif
        guard loggedIn else { reset(); return }
        if engine.accountIdentityKey != scope {
            reset()
            engine.resetForAccount(accountIdentityKey: scope, isLoggedIn: true)
        }
        guard !loading, issue == nil || retry, next || !engine.hasLoadedInitialPage else { return }
        let token = next ? engine.makeNextPageToken() : engine.beginRefresh()?.pageToken
        guard let token else { return }
        let owned = UUID()
        ticket = owned; loading = true; issue = nil
        defer { if ticket == owned { loading = false } }
        do {
            let page = try await catalog.followingPage(number: token.page, auth: auth)
            try Task.checkCancellation()
            guard ticket == owned, catalog.snapshot(purpose) == auth else { return }
            _ = engine.applyPage(token: token, rawItems: page.list, total: page.total, currentAccountIdentityKey: scope)
            rows = engine.entries; hasMore = engine.hasMore
        } catch {
            guard ticket == owned, !Task.isCancelled, catalog.snapshot(purpose) == auth else { return }
            issue = error.localizedDescription
        }
    }
}

struct MacDynamicScrollAnchor: ViewModifier {
    let enabled: Bool
    @Binding var anchor: String?
    @ViewBuilder func body(content: Content) -> some View {
        if enabled { content.scrollPosition(id: $anchor, anchor: .top) }
        else { content }
    }
}

// Keep names intact; distinguish known duplicate display names without another API request.
enum MacDynamicCreatorDisambiguation {
    static func hints(for rows: [DynamicFollowingEntry]) -> [Int: String] {
        var result: [Int: String] = [:]
        for (name, entries) in Dictionary(grouping: rows, by: \.displayName) {
            guard entries.count > 1 || name == "全部动态" else { continue }
            let sorted = entries.sorted { $0.mid < $1.mid }
            let ids = sorted.map { String($0.mid) }
            // Use a short suffix when it uniquely identifies a creator with this name.
            // In an unusual collision across seven trailing digits, use the sorted ordinal;
            // the complete UID always remains available to VoiceOver and help.
            if let count = (4...7).first(where: { n in
                Set(ids.map { String($0.suffix(n)) }).count == ids.count
            }) {
                for (entry, id) in zip(sorted, ids) {
                    result[entry.mid] = "UID " + (id.count > count ? "…" : "") + String(id.suffix(count))
                }
            } else {
                for (index, entry) in sorted.enumerated() { result[entry.mid] = "#\(index + 1)" }
            }
        }
        return result
    }

    static func fullLabel(for entry: DynamicFollowingEntry?, hint: String?) -> String {
        guard let entry else { return "全部动态" }
        guard let hint else { return entry.displayName }
        // Include the visible ordinal too if a seven-digit suffix would collide.
        return entry.displayName + (hint.hasPrefix("#") ? "，\(hint)" : "") + "，UID \(entry.mid)"
    }
}

// Scroll geometry is collapsed to two booleans; no per-pixel state invalidations.
struct MacDynamicRailEdges: Equatable {
    var left = false
    var right = false

    init(contentWidth: CGFloat = 0, visibleMinX: CGFloat = 0, visibleWidth: CGFloat = 0) {
        guard visibleWidth > 0, contentWidth > visibleWidth + 1 else { return }
        left = visibleMinX > 1
        right = visibleMinX + visibleWidth < contentWidth - 1
    }
}

struct MacDynamicCreatorRail: View {
    @ObservedObject var directory: MacFollowingDirectory
    let selected: Int?
    let accountEpoch: Int
    let catalog: DesktopCatalog
    let choose: (Int?) -> Void
    @State private var edges = MacDynamicRailEdges()

    var body: some View {
        let hints = MacDynamicCreatorDisambiguation.hints(for: directory.rows)
        ScrollView(.horizontal) {
            LazyHStack(alignment: .top, spacing: 6) {
                creator(nil, hint: nil, showHintRow: !hints.isEmpty)
                ForEach(directory.rows) { entry in
                    creator(entry, hint: hints[entry.mid], showHintRow: !hints.isEmpty).onAppear {
                        if entry.id == directory.rows.last?.id, directory.hasMore, directory.issue == nil {
                            Task { await directory.load(using: catalog, next: true) }
                        }
                    }
                }
                if let issue = directory.issue {
                    Button("重试关注列表") { Task { await directory.load(using: catalog, next: !directory.rows.isEmpty, retry: true) } }
                        .help(issue)
                } else if directory.loading {
                    ProgressView().controlSize(.small).accessibilityLabel("正在载入关注列表")
                } else if directory.hasMore {
                    Button("更多关注") { Task { await directory.load(using: catalog, next: true) } }
                }
            }.padding(.horizontal, 20).padding(.vertical, 6)
        }
        .onScrollGeometryChange(for: MacDynamicRailEdges.self) { geometry in
            MacDynamicRailEdges(contentWidth: geometry.contentSize.width,
                                visibleMinX: geometry.visibleRect.minX,
                                visibleWidth: geometry.visibleRect.width)
        } action: { _, newEdges in edges = newEdges }
        // A narrow alpha feather, not an overlay on labels/buttons. Only fade the
        // edge that has offscreen content; the native scroll view still handles input.
        .mask {
            HStack(spacing: 0) {
                LinearGradient(colors: [edges.left ? .clear : .black, .black],
                               startPoint: UnitPoint(x: 0, y: 0.5), endPoint: UnitPoint(x: 1, y: 0.5))
                    .frame(width: 10)
                Rectangle().fill(.black)
                LinearGradient(colors: [.black, edges.right ? .clear : .black],
                               startPoint: UnitPoint(x: 0, y: 0.5), endPoint: UnitPoint(x: 1, y: 0.5))
                    .frame(width: 10)
            }
            .environment(\.layoutDirection, .leftToRight)
            .accessibilityHidden(true)
            .allowsHitTesting(false)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .focusSection()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("按 UP 主筛选动态")
        .task(id: accountEpoch) { await directory.load(using: catalog) }
    }

    private func creator(_ entry: DynamicFollowingEntry?, hint: String?, showHintRow: Bool) -> some View {
        let name = entry?.displayName ?? "全部动态"
        let fullLabel = MacDynamicCreatorDisambiguation.fullLabel(for: entry, hint: hint)
        let active = selected == entry?.mid
        return Button { choose(entry?.mid) } label: {
            VStack(spacing: 4) {
                ZStack {
                    Circle().fill(.quaternary)
                    if let entry {
                        // The outer button alone owns creator selection. Shared avatar always
                        // has a mounted placeholder and no nested profile link.
                        CommentAvatar(urlString:entry.face,size:34,
                            strictPublicAvatar:true,avatarPixelLimit:96)
                    } else {
                        Image(systemName: "square.grid.2x2.fill").foregroundStyle(.secondary)
                    }
                }
                .frame(width: 34, height: 34).clipShape(Circle())
                .overlay { if active { Circle().strokeBorder(Color.accentColor, lineWidth: 2) } }
                Text(name).font(.caption).fontWeight(active ? .semibold : .regular)
                    .lineLimit(1).truncationMode(.tail)
                if showHintRow {
                    Text(hint ?? " ").font(.caption2).foregroundStyle(.secondary)
                        .lineLimit(1).accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 4).padding(.vertical, 3).frame(width: 72)
            .background { if active { RoundedRectangle(cornerRadius: 7).fill(Color.accentColor.opacity(0.12)) } }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(fullLabel)
        .accessibilityLabel(fullLabel)
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier(entry.map { "mac.dynamic.creator.\($0.mid)" } ?? "mac.dynamic.creator.all")
    }
}

#if DEBUG
enum MacDynamicRailFixture {
    static let enabled = ProcessInfo.processInfo.arguments.contains("--fixture-mac-dynamic-rail")
    static func page(_ number: Int) -> MacFollowingPage {
        let creators = (1...58).map { mid in
            DynamicFollowingRawItem(mid: mid, name: mid <= 2 ? "同名创作者" : mid == 3 ? "名字很长的创作者用来检查截断与辅助功能" : "创作者 \(mid)", face: nil)
        }
        return MacFollowingPage(list: Array(creators.dropFirst(max(0, number - 1) * 50).prefix(50)), total: creators.count)
    }
    static func movies(_ mid: Int?) -> [Movie] {
        (1...24).map { n in
            Movie(bvid: "fixture-dynamic-\(mid ?? 0)-\(n)",
                title: (mid.map { "UP \($0)" } ?? "全部动态") + " · 稿件 \(n)", pic: nil, owner: nil)
        }
    }
    static func feedData(_ mid: Int?) -> DynamicFeedData {
        let label = mid.map { "UP \($0)" } ?? "全部动态"
        let items: [[String: Any]] = (1...18).map { n in
            let author: [String: Any] = ["mid": mid ?? (100 + n), "name": label, "pub_time": "\(n)分钟前"]
            if n % 3 == 0 {
                return [
                    "id_str": "fixture-text-\(mid ?? 0)-\(n)",
                    "type": "DYNAMIC_TYPE_WORD",
                    "modules": [
                        "module_author": author,
                        "module_dynamic": ["desc": ["text": "\(label) · 图文动态 \(n)"]]
                    ]
                ]
            }
            if n % 3 == 1 {
                return [
                    "id_str": "fixture-video-\(mid ?? 0)-\(n)",
                    "type": "DYNAMIC_TYPE_AV",
                    "modules": [
                        "module_author": author,
                        "module_dynamic": [
                            "major": [
                                "type": "MAJOR_TYPE_ARCHIVE",
                                "archive": [
                                    "bvid": "BV17x411w7KC",
                                    "title": "\(label) · 稿件 \(n)",
                                    "duration_text": "1:02"
                                ]
                            ]
                        ]
                    ]
                ]
            }
            return [
                "id_str": "fixture-forward-\(mid ?? 0)-\(n)",
                "type": "DYNAMIC_TYPE_FORWARD",
                "modules": [
                    "module_author": author,
                    "module_dynamic": ["desc": ["text": "转发动态 \(n)"]]
                ],
                "orig": [
                    "id_str": "fixture-orig-\(mid ?? 0)-\(n)",
                    "type": "DYNAMIC_TYPE_WORD",
                    "modules": [
                        "module_author": ["mid": 999, "name": "原作者"],
                        "module_dynamic": ["desc": ["text": "原动态内容 \(n)"]]
                    ]
                ]
            ]
        }
        let json: [String: Any] = ["items": items, "has_more": false, "offset": ""]
        let data = (try? JSONSerialization.data(withJSONObject: json)) ?? Data("{}".utf8)
        return (try? JSONDecoder.bili.decode(DynamicFeedData.self, from: data))
            ?? (try! JSONDecoder.bili.decode(DynamicFeedData.self, from: Data("{}".utf8)))
    }
}
#endif


/// Values stay in memory; one all-feed plus the shared three recent uploader policy.
nonisolated struct MacDynamicRetainedFeedCache<Context:Equatable,Payload> {
    private struct Entry { let context:Context;let payload:Payload }
    private var all:Entry?
    private var creators=[Int:Entry]()
    private var order=[Int]()
    mutating func store(_ payload:Payload,hostMID:Int?,context:Context){
        let entry=Entry(context:context,payload:payload)
        if let hostMID,hostMID>0 {
            creators[hostMID]=entry
            for evicted in DynamicRecentCreatorRetention.touch(hostMID,order:&order){creators[evicted]=nil}
        }else{all=entry}
    }
    mutating func restore(hostMID:Int?,context:Context)->Payload?{
        if let hostMID,hostMID>0{
            guard let entry=creators[hostMID],entry.context==context else{return nil}
            _ = DynamicRecentCreatorRetention.touch(hostMID,order:&order)
            return entry.payload
        }
        guard let all,all.context==context else{return nil}
        return all.payload
    }
    mutating func invalidate(hostMID:Int?){
        if let hostMID,hostMID>0{creators[hostMID]=nil;order.removeAll{$0==hostMID}}
        else{all=nil}
    }
    mutating func reset(){all=nil;creators.removeAll();order.removeAll()}
}
