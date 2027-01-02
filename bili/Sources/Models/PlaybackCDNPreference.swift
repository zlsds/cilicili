import Foundation

enum PlaybackCDNProbeRefreshPolicy: String, CaseIterable, Identifiable, Codable, Sendable {
    case interval, appLaunch
    nonisolated var id: String { rawValue }
    nonisolated var title: String { self == .interval ? "按间隔自动测速" : "每次打开 App 自动测速" }
    nonisolated var detail: String {
        self == .interval ? "测速结果过期后自动刷新，可自定义间隔。" : "App 启动或回到前台时自动刷新 CDN 参考；没有真实播放地址时不会更新推荐。"
    }
}

enum PlaybackStreamSourcePreference: String, CaseIterable, Identifiable, Codable, Sendable {
    case web, app
    nonisolated static let storageKey = "cc.bili.playback.streamSourcePreference.v1"
    nonisolated static let defaultValue: Self = .app
    nonisolated static func stored(in defaults: UserDefaults = .standard) -> Self {
        defaults.string(forKey:storageKey).flatMap(Self.init(rawValue:)) ?? defaultValue
    }
    nonisolated var id: String { rawValue }
    nonisolated var title: String { self == .web ? "网页端" : "App 端" }
    nonisolated var detail: String { self == .web ? "使用网页播放接口参数，兼容性最好。" : "使用移动端播放参数和移动端 User-Agent 请求播放源。" }
    nonisolated var playURLPlatform: String { self == .web ? "pc" : "iphone" }
    nonisolated var cachePlatform: String { self == .web ? "web-pc" : "app-iphone" }
}

enum HomeRecommendFeedSourcePreference: String, CaseIterable, Identifiable, Codable, Sendable {
    case web, app
    nonisolated static let storageKey="cc.bili.home.recommendFeedSourcePreference.v1"
    nonisolated static let defaultValue:Self = .app
    nonisolated static func stored(defaults:UserDefaults = .standard)->Self {
        defaults.string(forKey:storageKey).flatMap(Self.init(rawValue:)) ?? defaultValue
    }
    nonisolated var id: String { rawValue }
    nonisolated var title: String { self == .web ? "网页端" : "App 端" }
    nonisolated var detail: String { self == .web ? "使用网页推荐接口，稳定且兼容性最好。" : "使用移动端推荐接口，更接近官方 App 推荐流。" }
}

enum PlaybackNetworkAddressFamily: String, Codable, CaseIterable, Identifiable, Sendable, Hashable {
    case ipv4, ipv6
    nonisolated var id: String { rawValue }
    nonisolated var title: String { self == .ipv4 ? "IPv4" : "IPv6" }
}

enum PlaybackNetworkAddressFamilyPreference: String, CaseIterable, Identifiable, Codable, Sendable {
    case automatic, ipv4Only, ipv6Only
    nonisolated var id: String { rawValue }
    nonisolated var title: String {
        switch self {
        case .automatic: "自动"
        case .ipv4Only: "仅 IPv4"
        case .ipv6Only: "仅 IPv6"
        }
    }
    nonisolated var detail: String {
        switch self {
        case .automatic: "由系统网络栈自动选择可用协议族。"
        case .ipv4Only: "CDN 测速只选择支持 IPv4 的线路，适合 IPv4-only 设备。"
        case .ipv6Only: "CDN 测速只选择支持 IPv6 的线路，适合 IPv6 网络环境。"
        }
    }
    nonisolated var requiredFamily: PlaybackNetworkAddressFamily? {
        switch self {
        case .automatic: nil
        case .ipv4Only: .ipv4
        case .ipv6Only: .ipv6
        }
    }
}

struct PlaybackURLPreferenceSnapshot: Identifiable, Equatable, Sendable {
    let id, host, networkKey, networkTitle: String
    let averageMilliseconds, averageKilobytesPerSecond, successCount, failureCount: Int
    let lastUpdatedAt: Date
    let rankScore: Double
    nonisolated var attemptCount: Int { successCount + failureCount }
    nonisolated var failureRatePercent: Int {
        attemptCount > 0 ? Int((Double(failureCount) / Double(attemptCount) * 100).rounded()) : 0
    }
}

enum PlaybackCDNGroup: String, CaseIterable, Identifiable, Sendable {
    case smart, domestic, overseas, custom
    nonisolated var id: String { rawValue }
    nonisolated var title: String {
        switch self {
        case .smart: "智能与默认"
        case .domestic: "国内主流线路"
        case .overseas: "海外与跨境线路"
        case .custom: "自定义线路"
        }
    }
    nonisolated var footer: String {
        switch self {
        case .smart: "自动选择与备用 URL 均会自动避开 PCDN / MCDN 节点；基础 URL 保留接口原始顺序。"
        case .domestic: "建议优先在国内常用镜像中测速选线；末尾的 b / 08ct 线路适合主线路拥堵时作为备选。"
        case .overseas: "适合海外或跨境网络。Akamai 线路会原样保留接口下发的签名链接，不会跨 Host 改写。"
        case .custom: "仅替换可安全改写的媒体播放域名，不会修改接口域名。"
        }
    }
}

enum PlaybackCDNPreference: String, CaseIterable, Identifiable, Codable, Sendable {
    case automatic, baseURL, backupURL, custom
    case ali, alib, alio1, cos, cosb, coso1, hw, hwb, hwo1, hw08c, hw08h, hw08ct, tfHW, tfTX, bd
    case akamai, aliov, cosov, hwov, hkBCache
    nonisolated static let customHostStorageKey = "cc.bili.playback.customCDNHost.v1"
    nonisolated private static let defaultAkamaiHost = "upos-hz-mirrorakam.akamaized.net"
    nonisolated static let akamaiSignedHosts: Set<String> = [
        defaultAkamaiHost,
        "upos-bstar1-mirrorakam.akamaized.net",
    ]
    nonisolated private static let hostSpecs: [Self: (title: String, host: String, group: PlaybackCDNGroup)] = [
        .ali: ("阿里云 ali", "upos-sz-mirrorali.bilivideo.com", .domestic),
        .alib: ("阿里云 alib", "upos-sz-mirroralib.bilivideo.com", .domestic),
        .alio1: ("阿里云 alio1", "upos-sz-mirroralio1.bilivideo.com", .domestic),
        .cos: ("腾讯云 cos", "upos-sz-mirrorcos.bilivideo.com", .domestic),
        .cosb: ("腾讯云 cosb", "upos-sz-mirrorcosb.bilivideo.com", .domestic),
        .coso1: ("腾讯云 coso1", "upos-sz-mirrorcoso1.bilivideo.com", .domestic),
        .hw: ("华为云 hw", "upos-sz-mirrorhw.bilivideo.com", .domestic),
        .hwb: ("华为云 hwb", "upos-sz-mirrorhwb.bilivideo.com", .domestic),
        .hwo1: ("华为云 hwo1", "upos-sz-mirrorhwo1.bilivideo.com", .domestic),
        .hw08c: ("华为云 08c", "upos-sz-mirror08c.bilivideo.com", .domestic),
        .hw08h: ("华为云 08h", "upos-sz-mirror08h.bilivideo.com", .domestic),
        .hw08ct: ("华为云 08ct", "upos-sz-mirror08ct.bilivideo.com", .domestic),
        .tfHW: ("华为云 tf_hw", "upos-tf-all-hw.bilivideo.com", .domestic),
        .tfTX: ("腾讯云 tf_tx", "upos-tf-all-tx.bilivideo.com", .domestic),
        .bd: ("百度云 bd", "upos-sz-mirrorbd.bilivideo.com", .domestic),
        .akamai: ("Akamai 海外", defaultAkamaiHost, .overseas),
        .aliov: ("阿里云海外 aliov", "upos-sz-mirroraliov.bilivideo.com", .overseas),
        .cosov: ("腾讯云海外 cosov", "upos-sz-mirrorcosov.bilivideo.com", .overseas),
        .hwov: ("华为云海外 hwov", "upos-sz-mirrorhwov.bilivideo.com", .overseas),
        .hkBCache: ("Bilibili 香港", "cn-hk-eq-bcache-01.bilivideo.com", .overseas)]
    nonisolated var id: String { rawValue }
    nonisolated var title: String {
        switch self {
        case .automatic: "自动选择"
        case .baseURL: "基础 URL"
        case .backupURL: "备用 URL"
        case .custom: Self.customHost.map { "自定义 \($0)" } ?? "自定义 CDN"
        default: Self.hostSpecs[self]?.title ?? rawValue
        }
    }
    nonisolated var detail: String {
        switch self {
        case .automatic: "自动避开 PCDN / MCDN，并结合测速与历史表现优选"
        case .baseURL: "保留接口原始地址顺序（不推荐，可能命中 PCDN）"
        case .backupURL: "跳过 PCDN / MCDN，优先使用接口下发的纯净官方镜像"
        case .custom: "将可安全改写的媒体播放地址切换到自定义 CDN Host，接口地址不会被替换"
        case .ali, .alib, .alio1: "阿里云 CDN"
        case .cos, .cosb, .coso1, .tfTX: "腾讯云 CDN"
        case .hw, .hwb, .hwo1, .hw08c, .hw08h, .hw08ct, .tfHW: "华为云 CDN"
        case .bd: "百度云 CDN"
        case .akamai: "Akamai 海外（原样使用接口签名链接，不跨 Host 改写）"
        case .aliov, .cosov, .hwov, .hkBCache: "海外或跨境 CDN"
        }
    }
    nonisolated var host: String? {
        switch self {
        case .automatic, .baseURL, .backupURL: nil
        case .custom: Self.customHost
        default: Self.hostSpecs[self]?.host
        }
    }
    nonisolated var isManualHost: Bool { host != nil }
    nonisolated var group: PlaybackCDNGroup {
        switch self {
        case .automatic, .baseURL, .backupURL: .smart
        case .custom: .custom
        default: Self.hostSpecs[self]?.group ?? .domestic
        }
    }
    nonisolated var requiresIntactSignedHost: Bool {
        self == .akamai || (self == .custom && host?.isSignedAkamaiHost == true)
    }
    nonisolated func matchesHost(_ candidate: String?) -> Bool {
        guard let candidate else { return false }
        return self == .akamai ? candidate.isSignedAkamaiHost : candidate.lowercased() == host
    }
    /// Use the actual supplied host for both probe DNS resolution and the original signed request.
    nonisolated func matchingPlaybackURL(in candidates: [URL]) -> URL? {
        candidates.first { matchesHost($0.host) }
    }
    nonisolated static func preferences(in group: PlaybackCDNGroup) -> [PlaybackCDNPreference] {
        switch group {
        case .smart: [.automatic, .backupURL, .baseURL]
        case .domestic: [.ali, .alio1, .cos, .coso1, .hw, .hwo1, .hw08c, .hw08h, .bd, .tfHW, .tfTX, .alib, .cosb, .hwb,
            .hw08ct]
        case .overseas: [.hkBCache, .aliov, .cosov, .hwov, .akamai]
        case .custom: [.custom]
        }
    }
    nonisolated var cacheKey: String { self == .custom ? "\(rawValue):\(host ?? "-")" : rawValue }
    nonisolated static var customHost: String? {
        normalizedCustomHost(UserDefaults.standard.string(forKey: customHostStorageKey))
    }
    nonisolated static var manualProbeCandidates: [PlaybackCDNPreference] {
        ([.domestic, .overseas, .custom] as [PlaybackCDNGroup]).flatMap { preferences(in: $0) }.filter(\.isManualHost)
    }
    nonisolated static var domesticProbeCandidates: [PlaybackCDNPreference] {
        preferences(in: .domestic).filter(\.isManualHost) + (custom.isManualHost ? [.custom] : [])
    }
    nonisolated static func normalizedCustomHost(_ rawHost: String?) -> String? {
        guard var host = rawHost?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty else { return nil }
        if let parsedHost = URL(string: host)?.host ?? URL(string: "https://\(host)")?.host { host = parsedHost }
        host = host.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        guard !host.isEmpty, host.count <= 253, host.contains(".") else { return nil }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-.")
        guard host.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2,
            labels.allSatisfy({ !$0.isEmpty && $0.count <= 63 && $0.first != "-" && $0.last != "-" })
        else { return nil }
        return host
    }
    nonisolated func preferredURLs(primary: URL?, backups: [URL],
        excludeBiliMCDN: Bool = SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN()) -> (primary: URL?, backups: [URL]) {
        preferredURLs(primary: primary, backups: backups,
            isCellularNetwork: CellularBiliTrafficCompatibility.currentState.isCellularNetwork,
            excludeBiliMCDN: excludeBiliMCDN)
    }
    nonisolated func preferredURLs(primary: URL?, backups: [URL], isCellularNetwork: Bool,
        excludeBiliMCDN: Bool = SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN()) -> (
        primary: URL?, backups: [URL]) {
        let allows: (URL) -> Bool = { SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL($0, excludeBiliMCDN: excludeBiliMCDN) }
        let primary = primary.flatMap { allows($0) ? $0 : nil }
        let backups = backups.filter(allows)
        let candidates = ([primary].compactMap { $0 } + backups).removingDuplicates()
        guard !candidates.isEmpty else { return (nil, []) }
        let ordered: [URL]
        switch self {
        case .automatic: ordered = Self.automaticCleanOrderedURLs(candidates: candidates)
        case .baseURL: ordered = candidates
        case .backupURL: ordered = Self.cleanBackupURLs(primary: primary, backups: backups)
        default:
            if requiresIntactSignedHost {
                ordered = intactSignedHostURLs(candidates: candidates)
            } else {
                ordered = host.map { Self.manualHostURLs(host: $0, candidates: candidates) } ?? candidates
            }
        }
        let compatibleOrder: [URL]
        if let explicitHost = host?.lowercased(),
            CellularBiliTrafficCompatibility.classify(host: explicitHost) == .external {
            let matchesExplicit: (URL) -> Bool = { matchesHost($0.host) }
            let explicitMatches = ordered.filter(matchesExplicit)
            let tail = ordered.filter { !matchesExplicit($0) }
            let prioritizedTail = CellularBiliTrafficCompatibility.prioritizedURLs(tail,
                isCellularNetwork: isCellularNetwork)
            compatibleOrder = (explicitMatches + prioritizedTail).removingDuplicates()
        } else {
            compatibleOrder = CellularBiliTrafficCompatibility.prioritizedURLs(ordered,
                isCellularNetwork: isCellularNetwork)
        }
        let allowedOrder = compatibleOrder.filter(allows)
        return (allowedOrder.first, Array(allowedOrder.dropFirst()))
    }
    nonisolated private static func automaticCleanOrderedURLs(candidates: [URL]) -> [URL] {
        let store = PlaybackURLPreferenceStore.shared
        let healthStore = PlaybackCDNRouteHealthStore.shared
        let scope = PlaybackCDNRouteHealthScope.current()
        let clean = candidates.filter { !$0.isPCDNOrMCDNURL }
        if !clean.isEmpty {
            let fallback = store.orderedURLs(clean)
            let baseline = healthStore.hasTrustedEvidence(clean, scope: scope) ? clean : fallback
            let healthOrdered = healthStore.orderedURLs(
                clean, fallbackOrder: baseline, scope: scope)
            return (healthOrdered + store.orderedURLs(candidates.filter(
                \.isPCDNOrMCDNURL))).removingDuplicates()
        }
        let fallback = store.orderedURLs(candidates)
        let baseline = healthStore.hasTrustedEvidence(candidates, scope: scope) ? candidates : fallback
        let orderedPCDN = healthStore.orderedURLs(
            candidates, fallbackOrder: baseline, scope: scope)
        if let fallbackHost = Self.ali.host, let rescued = pcdnRescueURL(from: orderedPCDN,
            fallbackHost: fallbackHost) {
            return ([rescued] + orderedPCDN).removingDuplicates()
        }
        return orderedPCDN
    }
    nonisolated fileprivate static func cleanBackupURLs(primary: URL?, backups: [URL], allowHostRewrite: Bool = true) -> [URL] {
        let uniqueBackups = backups.removingDuplicates()
        let primaryList = [primary].compactMap { $0 }
        let backupFirst = (uniqueBackups + primaryList).removingDuplicates()
        let nonPCDN = (
            uniqueBackups.filter(\.isCleanBiliMirrorURL) + primaryList.filter(\.isCleanBiliMirrorURL)
            + uniqueBackups.filter { !$0.isCleanBiliMirrorURL && !$0.isPCDNOrMCDNURL }
            + primaryList.filter { !$0.isCleanBiliMirrorURL && !$0.isPCDNOrMCDNURL }
        ).removingDuplicates()
        if !nonPCDN.isEmpty { return (nonPCDN + backupFirst).removingDuplicates() }
        if allowHostRewrite, let fallbackHost = Self.ali.host, let rescued = pcdnRescueURL(from: backupFirst,
            fallbackHost: fallbackHost) {
            return ([rescued] + backupFirst).removingDuplicates()
        }
        return backupFirst
    }
    nonisolated private func intactSignedHostURLs(candidates: [URL]) -> [URL] {
        let matched = candidates.filter { matchesHost($0.host) }
        return matched.isEmpty ? candidates : (matched + candidates).removingDuplicates()
    }
    nonisolated private static func manualHostURLs(host: String, candidates: [URL]) -> [URL] {
        var mcdnResource, upgcxcodeFallback: URL?
        for url in candidates where !url.isAkamaiHost {
            if url.isBiliMirrorURL {
                if url.hasMCDNQuery {
                    upgcxcodeFallback = upgcxcodeFallback ?? url
                } else if let rewritten = url.rewritingHost(host) {
                    return ([rewritten] + candidates).removingDuplicates()
                }
                continue
            }
            if url.isMCDNResourceURL {
                mcdnResource = mcdnResource ?? url
            } else if url.isUPGCXCodeURL {
                upgcxcodeFallback = upgcxcodeFallback ?? url
            } else if url.isSZBDYDURL, let rewritten = url.rewritingSZBDYDURL(fallbackHost: host) {
                return ([rewritten] + candidates).removingDuplicates()
            }
        }
        if let rewritten = upgcxcodeFallback?.rewritingHost(host) ?? mcdnResource?.proxiedTFURL {
            return ([rewritten] + candidates).removingDuplicates()
        }
        return candidates
    }
    nonisolated private static func pcdnRescueURL(from candidates: [URL], fallbackHost: String) -> URL? {
        var upgcxcodeFallback, mcdnResource: URL?
        for url in candidates where !url.isAkamaiHost {
            if url.isSZBDYDURL, let rewritten = url.rewritingSZBDYDURL(fallbackHost: fallbackHost) { return rewritten }
            if url.isMCDNResourceURL {
                mcdnResource = mcdnResource ?? url
            } else if url.isUPGCXCodeURL { upgcxcodeFallback = upgcxcodeFallback ?? url }
        }
        return upgcxcodeFallback?.rewritingHost(fallbackHost) ?? mcdnResource?.proxiedTFURL
    }
}

/// Soft preference for region/carrier labels in the actual signed PlayURL.
/// A label is not evidence of the server's physical POP.
/// No location lookup, host generation, DNS query or media probe is added.
nonisolated struct PlaybackCDNRegionalPreference: Hashable, Sendable {
    enum NetworkLane: String, CaseIterable, Identifiable, Sendable {
        case local, cellular
        var id: Self {self}
        var title: String {self == .local ? "Wi-Fi / 有线网络":"蜂窝网络"}
        var storageKey: String {"cc.bili.playback.regionalCDN.\(rawValue).v1"}
        static func current(isCellularNetwork:Bool)->Self {isCellularNetwork ? .cellular:.local}
    }
    struct DeclaredRegion: Equatable, Sendable {
        let region,carrier:String
        static func parse(_ url:URL)->Self? {
            guard BiliDeclaredMediaPolicy.acceptsRelay(url),!url.isPCDNOrMCDNURL,
                  !SharedDeclaredPlaybackNetworkSelection.isBiliMCDNURL(url) else{return nil}
            return label(url)
        }
        // Public regional naming only, not route admission. Counting labels before
        // policy filtering distinguishes present-but-excluded from not declared.
        fileprivate static func label(_ url:URL)->Self? {
            guard let host=url.host?.lowercased(),host.hasSuffix(".bilivideo.com") else{return nil}
            let label=String(host.dropLast(".bilivideo.com".count))
            // Match one exact host label, never a nested attacker-controlled
            // label or a general upos-sz mirror/provider-name heuristic.
            guard !label.contains(".") else{return nil}
            let parts=label.split(separator:"-",omittingEmptySubsequences:false).map(String.init)
            guard parts.count>=4,["cn","ec"].contains(parts[0]),let region=PlaybackCDNRegionalPreference.normalizedRegion(parts[1]),
                  let carrier=PlaybackCDNRegionalPreference.normalizedCode(parts[2]),parts.dropFirst(3).allSatisfy({!$0.isEmpty && $0.utf8.allSatisfy(PlaybackCDNRegionalPreference.isASCIICodeByte)})
            else{return nil}
            return .init(region:region,carrier:carrier)
        }
    }
    /// Ephemeral affinity to exact observed labels, not geographic location.
    /// No hardcoded province, adjacency table, guessed carrier or host.
    struct LearnedRouteAffinity: Hashable, Sendable {
        let region:String
        let carrier:String?
    }
    /// First-party API egress hint, never physical-device location or POP.
    /// Actual clean declared URLs and existing health tiers remain authority.
    struct ZoneRouteAffinity:Hashable,Sendable {
        let provinceCode:String?
        let operatorHint:BiliFirstPartyZoneProfile.Operator?
        func rank(_ route:DeclaredRegion)->Int {
            let proximity=RegionalProvinceData.geographicRank(origin:provinceCode,regionalLabel:route.region)
            if let operatorHint {
                // Carrier match is stronger than weak geographic proximity
                // but only inside the caller's existing clean health tier.
                if operatorHint.matchesDeclaredCarrier(route.carrier){return proximity ?? 50}
                if let proximity{return 64+proximity}
                return Int.max
            }
            return proximity ?? Int.max
        }
    }
    let regionCodes:[String]
    let carrierCode:String?
    var learnedRouteAffinity:LearnedRouteAffinity? = nil
    var zoneRouteAffinity:ZoneRouteAffinity? = nil
    static let automatic=Self(regionCodes:[],carrierCode:nil)
    static func automaticFromZone(_ profile:BiliFirstPartyZoneProfile)->Self? {
        let code=RegionalProvinceData.provinceCode(providerLabel:profile.province)
        guard code != nil || profile.operatorHint != nil else{return nil}
        return .init(regionCodes:[],carrierCode:nil,zoneRouteAffinity:.init(provinceCode:code,operatorHint:profile.operatorHint))
    }
    var isAutomatic:Bool {regionCodes.isEmpty && learnedRouteAffinity==nil && zoneRouteAffinity==nil}
    var storageValue:String {regionCodes.joined(separator:",")+"|"+(carrierCode ?? "")}
    var displayTitle:String {regionCodes.isEmpty ? "自动":regionCodes.joined(separator:", ") + (carrierCode.map{" / "+$0} ?? "")}

    private static func isASCIICodeByte(_ byte:UInt8)->Bool {
        (97...122).contains(byte) || (48...57).contains(byte)
    }
    private static func normalizedCode(_ code:String)->String? {
        let normalized=code.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
        guard (2...12).contains(normalized.utf8.count),normalized.utf8.allSatisfy(isASCIICodeByte) else{return nil}
        return normalized
    }
    private static func normalizedRegion(_ code:String)->String? {
        guard let code=normalizedCode(code),!["hk","mo","tw","hkg","macau","taiwan","hongkong","ov","overseas","global"].contains(code) else{return nil}
        return code
    }
    static func configuration(regions:String,carrier:String)->Self? {
        let raw=regions.trimmingCharacters(in:.whitespacesAndNewlines)
        let carrier=carrier.trimmingCharacters(in:.whitespacesAndNewlines)
        if raw.isEmpty{return carrier.isEmpty ? .automatic:nil}
        let tokens=raw.split(separator:",",omittingEmptySubsequences:false).map(String.init)
        guard tokens.count<=8,tokens.allSatisfy({normalizedRegion($0) != nil}),
              carrier.isEmpty || normalizedCode(carrier) != nil else{return nil}
        var seen=Set<String>()
        return .init(regionCodes:tokens.compactMap(normalizedRegion).filter{seen.insert($0).inserted},
            carrierCode:carrier.isEmpty ? nil:normalizedCode(carrier))
    }
    static func stored(for lane:NetworkLane,defaults:UserDefaults = .standard)->Self {
        guard let raw=defaults.string(forKey:lane.storageKey) else{return .automatic}
        let pieces=raw.split(separator:"|",omittingEmptySubsequences:false)
        guard pieces.count==2 else{return .automatic}
        return configuration(regions:String(pieces[0]),carrier:String(pieces[1])) ?? .automatic
    }
    static func current(isCellularNetwork:Bool=CellularBiliTrafficCompatibility.currentState.isCellularNetwork,
        defaults:UserDefaults = .standard)->Self {
        stored(for:.current(isCellularNetwork:isCellularNetwork),defaults:defaults)
    }
    func save(for lane:NetworkLane,defaults:UserDefaults = .standard){
        defaults.set(storageValue,forKey:lane.storageKey)
    }
    /// Only compare candidates already in the same existing eligibility /
    /// health tier. Nonmatching/unknown regions stay usable in original order.
    func rank(_ url:URL)->Int { rank(DeclaredRegion.parse(url)) }
    private func rank(_ route:DeclaredRegion?)->Int {
        guard let route else{return Int.max}
        if let affinity=zoneRouteAffinity,regionCodes.isEmpty{return affinity.rank(route)}
        if let affinity=learnedRouteAffinity,regionCodes.isEmpty {
            guard affinity.region==route.region else{return Int.max}
            return affinity.carrier==nil || affinity.carrier==route.carrier ? 0:1
        }
        guard let index=regionCodes.firstIndex(of:route.region) else{return Int.max}
        return index*2+(carrierCode==nil || carrierCode==route.carrier ? 0:1)
    }
    func preferredCleanOrder(_ urls:[URL],isEligible:(URL)->Bool)->[URL] {
        guard !isAutomatic,urls.count>1 else{return urls}
        let eligibleIndices=urls.indices.filter{isEligible(urls[$0])}
        let sorted=eligibleIndices.sorted{
            let a=rank(urls[$0]),b=rank(urls[$1])
            return a==b ? $0<$1:a<b
        }
        var result=urls
        for (target,source) in zip(eligibleIndices,sorted){result[target]=urls[source]}
        return result
    }
    func status(for urls:[URL],selected:URL?,eligible:[URL]?=nil)->String {
        guard !isAutomatic else{return "automatic"}
        let labels=urls.compactMap(DeclaredRegion.label)
        guard !labels.isEmpty else{return "noDeclaredRegional"}
        guard labels.contains(where:{rank($0) != Int.max}) else{return "otherRegionOnly"}
        let allowed=eligible ?? urls
        guard allowed.contains(where:{rank($0) != Int.max}) else{return "matchedPolicyExcluded"}
        return selected.map{allowed.contains($0) && rank($0) != Int.max}==true ? "selectedDeclared":"availableNotSelected"
    }
    // Region may rank a clean route with zero/new successful observations or a
    // clean trusted route tied on actual health. Unproved failure count is not
    // evidence that a previously sampled route is clean.
    static func canPreferCleanHealth(_ health:PlaybackCDNRouteHealthSummary)->Bool {
        !health.isDegraded && health.recentFailures==0 && health.slowStartups==0 &&
            health.bufferingEvents==0 && health.recentBufferingEvents==0 &&
            (health.totalFailures==0 || (health.totalFailures==nil && health.trustedSamples==0))
    }
    static func canPreferSparseHealth(_ health:PlaybackCDNRouteHealthSummary)->Bool {
        !health.isTrustedCandidate && (0...2).contains(health.trustedSamples) && canPreferCleanHealth(health)
    }
    // At the 1.0x startup latency weight, 30 points corresponds to a 30 ms
    // advantage band for clean <180ms regional cn-* routes when other health terms match.
    static let cleanTrustedScoreBand=30.0

    /// Counts distinct parsed URLs in the already-decoded response and exact
    /// planned representation. Labels, counts, and fixed enums only; no URL,
    /// host, signature, credential, or new request. A planned route is not
    /// evidence of successful playback or actual final redirect destination.
    func diagnosticFields(data:PlayURLData,videoStream:DASHStream?,audioStream:DASHStream?,
                          progressiveVideo:Bool,plannedVideoURL:URL?,plannedAudioURL:URL?,
                          excludeBiliMCDN:Bool,videoPolicyApplies:Bool,audioPolicyApplies:Bool)->[String:String] {
        func streamURLs(_ stream:DASHStream)->[URL] {
            [URL(string:stream.baseURL)].compactMap{$0}+stream.backupPlayURLs
        }
        func durlURLs(_ item:PlayDURL)->[URL] {
            [URL(string:item.url)].compactMap{$0}+(item.backupURL ?? []).compactMap(URL.init(string:))
        }
        let allVideo=(data.dash?.video ?? []).flatMap(streamURLs)+(data.durl ?? []).flatMap(durlURLs)
        let allAudio=(data.dash?.audio ?? []).flatMap(streamURLs)
        let selectedVideo=videoStream.map(streamURLs) ??
            (progressiveVideo && data.durl?.count==1 ? data.durl?.first.map(durlURLs) ?? []:[])
        let selectedAudio=audioStream.map(streamURLs) ?? []
        var fields=[String:String]()
        func append(_ prefix:String,all:[URL],selected:[URL],planned:URL?,policyApplies:Bool) {
            let raw=Array(Set(all)),exact=Array(Set(selected))
            let labels=raw.compactMap(DeclaredRegion.label),exactLabels=exact.compactMap(DeclaredRegion.label)
            let eligible=exact.filter{DeclaredRegion.parse($0) != nil &&
                SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL($0,excludeBiliMCDN:excludeBiliMCDN)}
            fields[prefix+"RegionRankingSource"]=zoneRouteAffinity != nil ? "automaticFirstPartyZone":
                (learnedRouteAffinity != nil ? "automaticLearnedRoute":(isAutomatic ? "automaticNeutral":"manual"))
            fields[prefix+"RawRegionalCount"]=String(labels.count)
            fields[prefix+"RawMatchedRegionalCount"]=String(labels.filter{rank($0) != Int.max}.count)
            fields[prefix+"SpecRegionalCount"]=String(exactLabels.count)
            fields[prefix+"SpecMatchedRegionalCount"]=String(exactLabels.filter{rank($0) != Int.max}.count)
            fields[prefix+"EligibleRegionalCount"]=String(eligible.count)
            fields[prefix+"EligibleMatchedRegionalCount"]=String(eligible.filter{rank($0) != Int.max}.count)
            if let zone=zoneRouteAffinity {
                let cleanLabels=eligible.compactMap(DeclaredRegion.parse)
                fields[prefix+"ZoneProvinceKnown"]=zone.provinceCode==nil ? "0":"1"
                fields[prefix+"ZoneCarrierKnown"]=zone.operatorHint==nil ? "0":"1"
                fields[prefix+"EligibleZoneGeographicMatchCount"]=String(cleanLabels.filter{
                    RegionalProvinceData.geographicRank(origin:zone.provinceCode,regionalLabel:$0.region) != nil
                }.count)
                fields[prefix+"EligibleZoneCarrierMatchCount"]=String(cleanLabels.filter{
                    zone.operatorHint?.matchesDeclaredCarrier($0.carrier)==true
                }.count)
            }
            let status=policyApplies ? self.status(for:exact,selected:planned,eligible:eligible):"policyInactive"
            fields[prefix+"RegionPreferenceStatus"]=status=="selectedDeclared" ? "plannedSelectedDeclared":
                (status=="availableNotSelected" ? "availableNotPlanned":status)
        }
        append("video",all:allVideo,selected:selectedVideo,planned:plannedVideoURL,
            policyApplies:videoPolicyApplies && (videoStream != nil || progressiveVideo))
        append("audio",all:allAudio,selected:selectedAudio,planned:plannedAudioURL,
            policyApplies:audioPolicyApplies && audioStream != nil)
        return fields
    }
}

/// Opt-in (default-OFF) same-origin `og=` mirror acceleration for slow commercial `estg*`
/// (e.g., `upos-sz-estgoss*`, `upos-sz-estgcos*`) object-storage declarations.
/// When disabled (`false`), returns zero URLs and preserves 100% strict `declared-only` behavior.
nonisolated enum SameOriginEstgMirrorAcceleration {
    /// Domestic same-origin UPOS mirror hosts keyed strictly by lowercased `og=` query parameter.
    /// Never performs cross-origin rewriting, never targets overseas `*ov` hosts or dead `cn-*` hosts.
    static func mirrorHosts(forOriginQuery og: String) -> [String] {
        switch og.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "ali":
            return ["upos-sz-mirroralib.bilivideo.com", "upos-sz-mirrorali.bilivideo.com"]
        case "cos":
            return ["upos-sz-mirrorcos.bilivideo.com", "upos-sz-mirrorcosb.bilivideo.com"]
        case "hw":
            return ["upos-sz-mirrorhwb.bilivideo.com", "upos-sz-mirrorhw.bilivideo.com"]
        default:
            return []
        }
    }

    static func isSlowEstgHost(_ rawHost: String?) -> Bool {
        guard let raw = rawHost?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty
        else { return false }
        let host = raw.hasSuffix(".") ? String(raw.dropLast()) : raw
        guard host.hasSuffix(".bilivideo.com") || host.hasSuffix(".bilivideo.cn") else { return false }
        let firstLabel = host.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        return firstLabel.contains("estg")
    }

    static func originQueryValue(in url: URL) -> String? {
        guard let rawQuery = url.query, !rawQuery.isEmpty else { return nil }
        var cursor = rawQuery.startIndex
        while cursor < rawQuery.endIndex {
            let nextAmp = rawQuery[cursor...].firstIndex(of: "&") ?? rawQuery.endIndex
            let pair = rawQuery[cursor..<nextAmp]
            if let eq = pair.firstIndex(of: "=") {
                let name = pair[..<eq]
                if name.count == 2, name.lowercased() == "og" {
                    let value = String(pair[pair.index(after: eq)...])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .lowercased()
                    return value.isEmpty ? nil : value
                }
            }
            cursor = nextAmp < rawQuery.endIndex ? rawQuery.index(after: nextAmp) : rawQuery.endIndex
        }
        return nil
    }

    /// Generates opt-in same-origin mirror URLs ONLY when:
    /// 1. `enabled == true`
    /// 2. At least one admissible non-PCDN/non-MCDN declared URL exists
    /// 3. ALL admissible non-PCDN/non-MCDN declared URLs are slow commercial `estg*` hosts
    ///    (NEVER triggers if any clean `cos`/`hw`/`ali`/`regional`/`bd` declared host is present)
    /// 4. Source URL uses `https` (port 443), path prefix `/upgcxcode/` (never `/v1/resource`),
    ///    and carries a known domestic `og=` (`ali`, `cos`, or `hw`).
    static func derivedMirrorURLs(
        from declaredURLs: [URL],
        excludeBiliMCDN: Bool,
        enabled: Bool
    ) -> [URL] {
        guard enabled else { return [] }
        let cleanDeclared = declaredURLs.filter {
            !$0.isPCDNOrMCDNURL
                && BiliDeclaredMediaPolicy.acceptsRelay($0)
                && SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL($0, excludeBiliMCDN: excludeBiliMCDN)
        }
        guard !cleanDeclared.isEmpty, cleanDeclared.allSatisfy({ isSlowEstgHost($0.host) }) else {
            return []
        }
        let declaredSet = Set(declaredURLs)
        var mirrors: [URL] = []
        var seenHosts = Set<String>()
        for source in cleanDeclared {
            guard source.scheme?.lowercased() == "https",
                  (source.port ?? 443) == 443,
                  source.user == nil, source.password == nil,
                  source.path.hasPrefix("/upgcxcode/"),
                  let og = originQueryValue(in: source)
            else { continue }
            let targetHosts = mirrorHosts(forOriginQuery: og)
            guard !targetHosts.isEmpty else { continue }
            for host in targetHosts {
                guard seenHosts.insert(host).inserted,
                      let rewritten = source.rewritingHost(host),
                      rewritten.scheme?.lowercased() == "https",
                      (rewritten.port ?? 443) == 443,
                      rewritten.path.hasPrefix("/upgcxcode/"),
                      BiliDeclaredMediaPolicy.acceptsRelay(rewritten),
                      !rewritten.isPCDNOrMCDNURL,
                      !declaredSet.contains(rewritten)
                else { continue }
                mirrors.append(rewritten)
            }
            if !mirrors.isEmpty { break }
        }
        return mirrors
    }

    static func admits(
        _ candidate: URL,
        forDeclared declaredURLs: [URL],
        excludeBiliMCDN: Bool,
        enabled: Bool
    ) -> Bool {
        if declaredURLs.contains(candidate) { return true }
        guard enabled else { return false }
        return derivedMirrorURLs(
            from: declaredURLs,
            excludeBiliMCDN: excludeBiliMCDN,
            enabled: true
        ).contains(candidate)
    }

    static func admits(
        _ candidate: URL,
        for stream: DASHStream,
        excludeBiliMCDN: Bool,
        enabled: Bool
    ) -> Bool {
        let declared = BiliDeclaredMediaPolicy.candidates(
            primary: URL(string: stream.baseURL),
            backups: stream.backupPlayURLs)
        return admits(candidate, forDeclared: declared, excludeBiliMCDN: excludeBiliMCDN, enabled: enabled)
    }

    static func admittedURLSet(
        for stream: DASHStream,
        excludeBiliMCDN: Bool,
        enabled: Bool
    ) -> Set<URL> {
        let declared = BiliDeclaredMediaPolicy.candidates(
            primary: URL(string: stream.baseURL),
            backups: stream.backupPlayURLs)
        var result = Set(declared)
        if enabled {
            result.formUnion(derivedMirrorURLs(
                from: declared,
                excludeBiliMCDN: excludeBiliMCDN,
                enabled: true))
        }
        return result
    }
}

/// One immutable network selection for startup/cache/recovery ownership.
/// Manual MPV selection never manufactures a signed route or promotes a foreign host.
nonisolated struct SharedDeclaredPlaybackNetworkSelection: Hashable, Sendable {
    static let storageKey = "cc.bili.playback.cdnPreference.v1"
    static let protocolStorageKey = "cc.bili.playback.networkAddressFamilyPreference.v1"
    static let excludeBiliMCDNStorageKey = "excludeBiliMCDN"
    static let sameOriginEstgMirrorStorageKey = "cc.bili.playback.sameOriginEstgMirror.v1"
    static let automatic = Self(mode: PlaybackCDNPreference.automatic.rawValue,
        customHost: nil, protocolFamily: PlaybackNetworkAddressFamilyPreference.automatic.rawValue)

    let mode: String
    let customHost: String?
    let protocolFamily: String
    let excludeBiliMCDN: Bool
    let regionalPreference: PlaybackCDNRegionalPreference
    let allowSameOriginEstgMirrorAcceleration: Bool

    init(mode: String, customHost: String?, protocolFamily: String, excludeBiliMCDN: Bool = true,
        regionalPreference:PlaybackCDNRegionalPreference = .automatic,
        allowSameOriginEstgMirrorAcceleration: Bool = false) {
        self.mode = mode
        self.customHost = customHost
        self.protocolFamily = protocolFamily
        self.excludeBiliMCDN = excludeBiliMCDN
        self.regionalPreference=mode==PlaybackCDNPreference.automatic.rawValue ? regionalPreference:.automatic
        self.allowSameOriginEstgMirrorAcceleration = allowSameOriginEstgMirrorAcceleration
    }

    static func excludesBiliMCDN(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: excludeBiliMCDNStorageKey) as? Bool ?? true
    }

    static func allowsSameOriginEstgMirrorAcceleration(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: sameOriginEstgMirrorStorageKey) as? Bool ?? false
    }

    /// The explicit Bili MCDN DNS namespace only. Do not equate ordinary signed mirrors,
    /// query flags, IP literals or unrelated PCDN providers with the user-excluded route.
    static func isBiliMCDNURL(_ url: URL) -> Bool {
        guard let raw = url.host?.lowercased(), !raw.isEmpty else { return false }
        let host = raw.hasSuffix(".") ? String(raw.dropLast()) : raw
        return ["mcdn.bilivideo.cn", "mcdn.bilivideo.com"].contains {
            host == $0 || host.hasSuffix("." + $0)
        }
    }

    /// A policy filter only, not a declaration, TLS or redirect authorization check.
    static func allowsDeclaredMediaURL(_ url: URL,
        excludeBiliMCDN: Bool = SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN()) -> Bool {
        !excludeBiliMCDN || !isBiliMCDNURL(url)
    }

    func permitsDeclaredMediaURL(_ url: URL) -> Bool {
        Self.allowsDeclaredMediaURL(url, excludeBiliMCDN: excludeBiliMCDN)
    }

    func admitsMediaURL(_ url: URL, forDeclared declaredURLs: [URL]) -> Bool {
        SameOriginEstgMirrorAcceleration.admits(
            url,
            forDeclared: declaredURLs,
            excludeBiliMCDN: excludeBiliMCDN,
            enabled: isAutomatic && allowSameOriginEstgMirrorAcceleration)
    }

    func admitsMediaURL(_ url: URL, for stream: DASHStream) -> Bool {
        SameOriginEstgMirrorAcceleration.admits(
            url,
            for: stream,
            excludeBiliMCDN: excludeBiliMCDN,
            enabled: isAutomatic && allowSameOriginEstgMirrorAcceleration)
    }

    static func current(defaults: UserDefaults = .standard,
        isCellularNetwork:Bool=CellularBiliTrafficCompatibility.currentState.isCellularNetwork) -> Self {
        let preference = defaults.string(forKey: storageKey)
            .flatMap(PlaybackCDNPreference.init(rawValue:)) ?? .automatic
        let family = defaults.string(forKey: protocolStorageKey)
            .flatMap(PlaybackNetworkAddressFamilyPreference.init(rawValue:)) ?? .automatic
        return Self(mode: preference.rawValue,
            customHost: preference == .custom
                ? PlaybackCDNPreference.normalizedCustomHost(defaults.string(forKey: PlaybackCDNPreference.customHostStorageKey)) : nil,
            protocolFamily: family.rawValue, excludeBiliMCDN: excludesBiliMCDN(defaults: defaults),
            regionalPreference:.current(isCellularNetwork:isCellularNetwork,defaults:defaults),
            allowSameOriginEstgMirrorAcceleration: allowsSameOriginEstgMirrorAcceleration(defaults: defaults))
    }

    static func supportsMacSelection(_ preference: PlaybackCDNPreference) -> Bool {
        switch preference {
        case .automatic, .baseURL, .backupURL: return true
        case .custom: return false // No custom-host editor/backend parity in this milestone.
        default:
            guard let host = preference.host, let url = URL(string: "https://" + host) else { return false }
            return BiliDeclaredMediaPolicy.acceptsRelay(url)
        }
    }

    var preference: PlaybackCDNPreference { PlaybackCDNPreference(rawValue: mode) ?? .automatic }
    var isAutomatic: Bool { preference == .automatic }
    func permits(_ actual: Self) -> Bool { isAutomatic && self == actual }

    /// Intentionally the current shared relay allowlist, not the legacy manual URL
    /// host-rewrite path. The address-family setting only scopes probe evidence;
    /// it does not alter URLSession/mpv's negotiated transport.
    func declaredManualURL(primary: URL?, backups: [URL], prefersBackup: Bool = false,
                           isCellularNetwork: Bool) -> URL? {
        guard !isAutomatic else { return nil }
        let raw = BiliDeclaredMediaPolicy.candidates(primary: primary, backups: backups)
            .filter { BiliDeclaredMediaPolicy.acceptsRelay($0) && permitsDeclaredMediaURL($0) }
        let uniqueBackups = backups.removingDuplicates().filter {
            BiliDeclaredMediaPolicy.acceptsRelay($0) && permitsDeclaredMediaURL($0)
        }
        let ordered: [URL]
        // The mobile backup-audio setting explicitly decouples audio from a
        // manually selected video CDN. It still chooses only a declared URL.
        let effectivePreference: PlaybackCDNPreference = prefersBackup ? .backupURL : preference
        switch effectivePreference {
        case .automatic: return nil
        case .baseURL, .backupURL:
            if effectivePreference == .backupURL {
                // Reuse the existing clean-backup tiers, excluding host rewriting.
                ordered = PlaybackCDNPreference.cleanBackupURLs(primary: primary.flatMap {
                    BiliDeclaredMediaPolicy.acceptsRelay($0) && permitsDeclaredMediaURL($0) ? $0 : nil
                }, backups: uniqueBackups, allowHostRewrite: false)
            } else { ordered = raw }
        default:
            let host = effectivePreference == .custom ? customHost : effectivePreference.host
            guard let host else { return nil }
            ordered = raw.filter { $0.host?.lowercased() == host }
        }
        return CellularBiliTrafficCompatibility.prioritizedURLs(ordered,
            isCellularNetwork: isCellularNetwork).first
    }
}

nonisolated struct MPVDeclaredAutoHostHint: Equatable, Sendable {
    let preference: PlaybackCDNPreference?
    let isFresh: Bool
    let ageSeconds: TimeInterval?
    let isVerifiedRealURL: Bool

    init(
        preference: PlaybackCDNPreference?,
        isFresh: Bool,
        ageSeconds: TimeInterval?,
        isVerifiedRealURL: Bool = true
    ) {
        self.preference = preference
        self.isFresh = isFresh
        self.ageSeconds = ageSeconds
        self.isVerifiedRealURL = isVerifiedRealURL
    }

    static let none = MPVDeclaredAutoHostHint(
        preference: nil, isFresh: false, ageSeconds: nil, isVerifiedRealURL: false)
}

nonisolated enum MPVDeclaredAutoRouteMode: String, Equatable, Sendable {
    case relayMulti
    case relaySingleNoBackup
    case directDeclared
    case noDeclaredCandidates
}

/// Pure, immutable, declared-only route plan for MPV `.automatic` mode.
/// Health and probe hints rank intact declarations; they never authorize
/// transferring a signed path/query to another host.
nonisolated struct MPVDeclaredAutoRoutePlan: Equatable, Sendable {
    let orderedURLs: [URL]
    let relayEligibleURLs: [URL]
    let preferredHostMissing: Bool
    let declaredCount: Int
    let eligibleCount: Int
    let mode: MPVDeclaredAutoRouteMode
    let hintHost: String?
    let hintAgeSeconds: TimeInterval?
    let scopeSummary: String
    let regionalPreference:PlaybackCDNRegionalPreference

    init(
        orderedURLs: [URL],
        relayEligibleURLs: [URL],
        preferredHostMissing: Bool,
        declaredCount: Int,
        eligibleCount: Int,
        mode: MPVDeclaredAutoRouteMode,
        hintHost: String?,
        hintAgeSeconds: TimeInterval?,
        scopeSummary: String,
        regionalPreference:PlaybackCDNRegionalPreference = .automatic
    ) {
        self.orderedURLs = orderedURLs
        self.relayEligibleURLs = relayEligibleURLs
        self.preferredHostMissing = preferredHostMissing
        self.declaredCount = declaredCount
        self.eligibleCount = eligibleCount
        self.mode = mode
        self.hintHost = hintHost
        self.hintAgeSeconds = hintAgeSeconds
        self.scopeSummary = scopeSummary
        self.regionalPreference=regionalPreference
    }

    var regionalStatus:String {regionalPreference.status(for:orderedURLs,selected:primaryURL)}
    var primaryURL: URL? { orderedURLs.first }
    var backupURLs: [URL] { Array(orderedURLs.dropFirst()) }
    var originHostLabel: String {
        Self.hostOnlyLabel(primaryURL?.host)
    }
    var routeLogFields: String {
        let hintAgeLabel = hintAgeSeconds.map { "\(Int($0.rounded()))s" } ?? "-"
        return [
            "preferredHostMissing=\(preferredHostMissing ? 1 : 0)",
            "declaredCount=\(declaredCount)",
            "declaredEligible=\(eligibleCount)",
            "scope=\(scopeSummary)",
            "hintAge=\(hintAgeLabel)",
            "candidateCount=\(orderedURLs.count)",
            "mode=\(mode.rawValue)",
            "origin=\(originHostLabel)",
        ].joined(separator: " ")+(regionalPreference.isAutomatic ? "":" regionPreferenceStatus=\(regionalStatus)")
    }

    func anchored(at selectedURL: URL, isRelayEligible: (URL) -> Bool = { DASHAudioRecovery.accepts($0) })
        -> MPVDeclaredAutoRoutePlan
    {
        guard orderedURLs.contains(selectedURL) else { return self }
        if orderedURLs.first == selectedURL { return self }
        let reordered = [selectedURL] + orderedURLs.filter { $0 != selectedURL }
        let relayEligible = reordered.filter(isRelayEligible)
        let updatedMode = Self.resolveMode(
            orderedURLs: reordered, relayEligibleURLs: relayEligible, isRelayEligible: isRelayEligible)
        return MPVDeclaredAutoRoutePlan(
            orderedURLs: reordered,
            relayEligibleURLs: relayEligible,
            preferredHostMissing: preferredHostMissing,
            declaredCount: declaredCount,
            eligibleCount: eligibleCount,
            mode: updatedMode,
            hintHost: hintHost,
            hintAgeSeconds: hintAgeSeconds,
            scopeSummary: scopeSummary,
            regionalPreference: regionalPreference)
    }

    /// Removes exact previously failed video URLs for the current playback chain before
    /// selecting an anchor. Returns `self` unchanged when `excludedURLs` is empty, and
    /// returns `.noDeclaredCandidates` when no unfailed approved URL remains so callers
    /// take the typed no-candidates/fresh-recovery path instead of resurrecting a dead URL.
    func excludingFailedURLs(
        _ excludedURLs: Set<URL>,
        isRelayEligible: (URL) -> Bool = { DASHAudioRecovery.accepts($0) }
    ) -> MPVDeclaredAutoRoutePlan {
        guard !excludedURLs.isEmpty else { return self }
        let remaining = orderedURLs.filter { !excludedURLs.contains($0) }
        guard !remaining.isEmpty else {
            return MPVDeclaredAutoRoutePlan(
                orderedURLs: [],
                relayEligibleURLs: [],
                preferredHostMissing: preferredHostMissing,
                declaredCount: declaredCount,
                eligibleCount: eligibleCount,
                mode: .noDeclaredCandidates,
                hintHost: hintHost,
                hintAgeSeconds: hintAgeSeconds,
                scopeSummary: scopeSummary,
                regionalPreference: regionalPreference)
        }
        let relayEligible = remaining.filter(isRelayEligible)
        let updatedMode = Self.resolveMode(
            orderedURLs: remaining,
            relayEligibleURLs: relayEligible,
            isRelayEligible: isRelayEligible)
        return MPVDeclaredAutoRoutePlan(
            orderedURLs: remaining,
            relayEligibleURLs: relayEligible,
            preferredHostMissing: preferredHostMissing,
            declaredCount: declaredCount,
            eligibleCount: eligibleCount,
            mode: updatedMode,
            hintHost: hintHost,
            hintAgeSeconds: hintAgeSeconds,
            scopeSummary: scopeSummary,
            regionalPreference: regionalPreference)
    }

    /// Strict eligibility check for Bilibili UPOS mirror hosts.
    /// Never admits Akamai, MCDN, SZBDYD, 302 redirectors, IP literals, or external hosts.
    static func isEligibleUPOSMirrorHost(_ rawHost: String?) -> Bool {
        guard let raw = rawHost?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty
        else { return false }
        let host = raw.hasSuffix(".") ? String(raw.dropLast()) : raw
        guard host.hasPrefix("upos-"),
              host.hasSuffix(".bilivideo.com"),
              !host.contains(".mcdn."),
              !host.contains(".szbdyd."),
              !host.contains("akamaized.net"),
              !host.isSignedAkamaiHost,
              !host.isDisallowed302OrBadMirrorHost,
              URL.isCleanHostToken(host)
        else { return false }
        return true
    }

    fileprivate static func orderTrustedByScoreAndRegion(
        _ items: [(index: Int, url: URL, score: Double, health: PlaybackCDNRouteHealthSummary)],
        regionalPreference: PlaybackCDNRegionalPreference,
        allowsRegionalPreference: Bool
    ) -> [URL] {
        // Pairwise epsilon equality is not transitive. Anchor each tie
        // group to its lowest exact score, then apply secondary keys.
        let byScore = items.sorted { lhs, rhs in
            lhs.score == rhs.score ? lhs.index < rhs.index : lhs.score < rhs.score
        }
        let prefersRegion = allowsRegionalPreference && !regionalPreference.isAutomatic &&
            items.contains {
                regionalPreference.rank($0.url) != Int.max &&
                    PlaybackCDNRegionalPreference.canPreferCleanHealth($0.health)
            }
        var ordered: [URL] = []
        ordered.reserveCapacity(byScore.count)
        var first = 0
        while first < byScore.count {
            let anchor = byScore[first].score
            let anchorClean = prefersRegion &&
                PlaybackCDNRegionalPreference.canPreferCleanHealth(byScore[first].health)
            var end = first + 1
            while end < byScore.count {
                let next = byScore[end], score = next.score
                let band = anchorClean && PlaybackCDNRegionalPreference.canPreferCleanHealth(next.health)
                    ? PlaybackCDNRegionalPreference.cleanTrustedScoreBand : 0.01
                guard score == anchor || (score.isFinite && anchor.isFinite && score - anchor <= band) else { break }
                end += 1
            }
            let group = byScore[first..<end]
            // Preserve exact health ordering across a wider regional band;
            // only eligible clean routes can trade <=6 score points for geography.
            let narrowGroup = group.last.map { $0.score == anchor || $0.score - anchor <= 0.01 } ?? true
            let base = group.sorted { lhs, rhs in
                narrowGroup || lhs.score == rhs.score ? lhs.index < rhs.index : lhs.score < rhs.score
            }.map(\.url)
            if prefersRegion {
                let clean = Set(group.filter { PlaybackCDNRegionalPreference.canPreferCleanHealth($0.health) }.map(\.url))
                ordered += regionalPreference.preferredCleanOrder(base) { clean.contains($0) }
            } else {
                ordered += base
            }
            first = end
        }
        return ordered
    }

    static func hostOnlyLabel(_ rawHost: String?) -> String {
        guard let raw = rawHost?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return "unknown"
        }
        let parsed = (URL(string: raw)?.host ?? URL(string: "https://\(raw)")?.host ?? raw)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            .lowercased()
        guard !parsed.isEmpty else { return "unknown" }
        let allowedSuffixes = [
            ".bilivideo.com", ".bilivideo.cn", ".bilivideo.net",
            ".biliapi.net", ".hdslb.com", ".acgvideo.com",
        ]
        if allowedSuffixes.contains(where: { parsed.hasSuffix($0) })
            || PlaybackCDNPreference.akamaiSignedHosts.contains(parsed)
        {
            return parsed
        }
        return "other"
    }

    static func scopeSummary(for scope: PlaybackCDNRouteHealthScope) -> String {
        "\(scope.networkClass)|\(scope.protocolFamily)|g\(scope.networkGeneration)"
    }

    private static func resolveMode(
        orderedURLs: [URL],
        relayEligibleURLs: [URL],
        isRelayEligible: (URL) -> Bool
    ) -> MPVDeclaredAutoRouteMode {
        guard let primary = orderedURLs.first else { return .noDeclaredCandidates }
        guard isRelayEligible(primary) else { return .directDeclared }
        return relayEligibleURLs.count >= 2 ? .relayMulti : .relaySingleNoBackup
    }

    static func resolve(
        primary: URL?,
        backups: [URL],
        requestedPreference: PlaybackCDNPreference = .automatic,
        hint: MPVDeclaredAutoHostHint = .none,
        scope: PlaybackCDNRouteHealthScope = .current(),
        liveFailedHosts: Set<String> = [],
        liveHealthyUPOSRescueHosts: [String] = [],
        healthSummary: ((String, PlaybackCDNRouteHealthScope) -> PlaybackCDNRouteHealthSummary)? = nil,
        isCellularNetwork: Bool = CellularBiliTrafficCompatibility.currentState.isCellularNetwork,
        isRelayEligible: (URL) -> Bool = { DASHAudioRecovery.accepts($0) },
        excludeBiliMCDN: Bool = SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN(),
        regionalPreference:PlaybackCDNRegionalPreference = .automatic,
        allowSameOriginEstgMirrorAcceleration: Bool = SharedDeclaredPlaybackNetworkSelection.allowsSameOriginEstgMirrorAcceleration(),
        now: Date = Date()
    ) -> MPVDeclaredAutoRoutePlan {
        let allDeclared = BiliDeclaredMediaPolicy.candidates(primary: primary, backups: backups)
        let declared = allDeclared.filter {
            SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL($0, excludeBiliMCDN: excludeBiliMCDN)
        }
        let scopeText = scopeSummary(for: scope)
        let effectiveRegionalPreference=requestedPreference == .automatic ? regionalPreference:.automatic
        let hintPreference = (hint.isFresh && hint.isVerifiedRealURL)
            ? hint.preference.flatMap { $0.isManualHost ? $0 : nil }
            : nil
        let hintHostLabel = hintPreference.map { Self.hostOnlyLabel($0.host) }

        guard !declared.isEmpty else {
            return MPVDeclaredAutoRoutePlan(
                orderedURLs: [],
                relayEligibleURLs: [],
                preferredHostMissing: hintPreference != nil,
                declaredCount: allDeclared.count,
                eligibleCount: 0,
                mode: .noDeclaredCandidates,
                hintHost: hintHostLabel,
                hintAgeSeconds: hint.ageSeconds,
                scopeSummary: scopeText,regionalPreference:effectiveRegionalPreference)
        }

        let normalizedFailedHosts = Set(
            liveFailedHosts.compactMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().emptyToNil })
        let redirectDemotedHosts = MPVVideoRedirectHostAvoidance.shared.avoidedHosts(scope: scope, now: now)
        let slowStartupDemotedHosts = healthSummary == nil
            ? MPVSlowStartupHostAvoidance.shared.avoidedHosts(scope: scope, now: now)
            : []
        let lookupHealth: (URL) -> PlaybackCDNRouteHealthSummary = { url in
            let host = url.host ?? ""
            if let healthSummary {
                return healthSummary(host, scope)
            }
            return PlaybackCDNRouteHealthStore.shared.summary(host: host, scope: scope, now: now)
        }

        let fastTierThresholdMs = 180
        let slowTierThresholdMs = MPVStableVideoRangeRelayPolicy.slowStartupPreflightMilliseconds

        func rankSlice(_ slice: [URL]) -> [URL] {
            guard slice.count > 1 else { return slice }
            let entries = slice.enumerated().map { idx, url -> (index: Int, url: URL, tier: Int, score: Double, health: PlaybackCDNRouteHealthSummary, isHistoricalSlow: Bool) in
                let host = (url.host ?? "").lowercased()
                let summary = lookupHealth(url)
                let effectiveStartupMs = summary.effectiveStartupMilliseconds
                let isObservedSlow = effectiveStartupMs.map { $0 >= slowTierThresholdMs } ?? false
                let isHistoricalPersistentlySlow = summary.trustedSamples == 0
                    && summary.historicalPriorSamples >= 3
                    && (summary.historicalPriorStartupMilliseconds ?? 0) >= slowTierThresholdMs
                let isFastCleanCurrent = summary.trustedSamples >= 1
                    && PlaybackCDNRegionalPreference.canPreferCleanHealth(summary)
                    && !slowStartupDemotedHosts.contains(host)
                    && (effectiveStartupMs.map { $0 < fastTierThresholdMs } ?? (summary.goodStartups > 0 && summary.slowStartups == 0))
                let tier: Int
                if normalizedFailedHosts.contains(host)
                    || redirectDemotedHosts.contains(host)
                    || slowStartupDemotedHosts.contains(host)
                    || summary.isDegraded
                    || isObservedSlow
                {
                    tier = 3
                } else if isFastCleanCurrent {
                    tier = 0
                } else if summary.trustedSamples == 0 && !isHistoricalPersistentlySlow {
                    tier = 1
                } else {
                    tier = 2
                }
                let effectiveScore: Double
                if summary.score.isFinite {
                    effectiveScore = summary.score
                } else if let priorMs = summary.historicalPriorStartupMilliseconds {
                    effectiveScore = Double(priorMs) + 10_000.0
                } else {
                    effectiveScore = .infinity
                }
                return (idx, url, tier, effectiveScore, summary, isHistoricalPersistentlySlow)
            }
            func sortGroup(_ items: [(index: Int, url: URL, tier: Int, score: Double, health: PlaybackCDNRouteHealthSummary, isHistoricalSlow: Bool)]) -> [URL] {
                guard let tier = items.first?.tier else { return [] }
                let sorted: [URL]
                if tier == 1 {
                    // Unobserved in current generation: sort by 24h same-network weak prior
                    // (historical fast <180ms > unknown > historical medium 180-249ms).
                    sorted = items.sorted { lhs, rhs in
                        func priorBucket(_ summary: PlaybackCDNRouteHealthSummary) -> (Int, Int) {
                            guard let ms = summary.historicalPriorStartupMilliseconds else { return (1, Int.max) }
                            if ms < fastTierThresholdMs { return (0, ms) }
                            return (2, ms)
                        }
                        let lb = priorBucket(lhs.health), rb = priorBucket(rhs.health)
                        if lb != rb { return lb < rb }
                        return lhs.index < rhs.index
                    }.map(\.url)
                } else if tier == 2 {
                    // Medium-slow current-gen (180-249ms) first, followed by persistently slow 24h priors at Tier 2 tail.
                    let currentMedium = items.filter { !$0.isHistoricalSlow }
                    let historicalSlow = items.filter(\.isHistoricalSlow).sorted { lhs, rhs in
                        let lms = lhs.health.historicalPriorStartupMilliseconds ?? Int.max
                        let rms = rhs.health.historicalPriorStartupMilliseconds ?? Int.max
                        return lms == rms ? lhs.index < rhs.index : lms < rms
                    }
                    let orderedCurrent = Self.orderTrustedByScoreAndRegion(
                        currentMedium.map { ($0.index, $0.url, $0.score, $0.health) },
                        regionalPreference: effectiveRegionalPreference,
                        allowsRegionalPreference: false)
                    sorted = orderedCurrent + historicalSlow.map(\.url)
                } else {
                    sorted = Self.orderTrustedByScoreAndRegion(
                        items.map { ($0.index, $0.url, $0.score, $0.health) },
                        regionalPreference: effectiveRegionalPreference,
                        allowsRegionalPreference: tier == 0)
                }
                let preferred: [URL]
                if tier == 1 {
                    let sparse = Set(items.filter { PlaybackCDNRegionalPreference.canPreferSparseHealth($0.health) }.map(\.url))
                    preferred = effectiveRegionalPreference.preferredCleanOrder(sorted) { sparse.contains($0) }
                } else {
                    preferred = sorted
                }
                return isCellularNetwork
                    ? CellularBiliTrafficCompatibility.prioritizedURLs(preferred, isCellularNetwork: true)
                    : preferred
            }
            return sortGroup(entries.filter { $0.tier == 0 })
                + sortGroup(entries.filter { $0.tier == 1 })
                + sortGroup(entries.filter { $0.tier == 2 })
                + sortGroup(entries.filter { $0.tier == 3 })
        }

        let ordered: [URL]
        let preferredHostMissing: Bool
        if requestedPreference == .automatic {
            let clean = declared.filter { !$0.isPCDNOrMCDNURL }
            let pcdn = declared.filter(\.isPCDNOrMCDNURL)
            if let hintPreference {
                let matchedClean = clean.filter { hintPreference.matchesHost($0.host) }
                let matchedPCDN = pcdn.filter { hintPreference.matchesHost($0.host) }
                let matchedAll = matchedClean + matchedPCDN
                preferredHostMissing = matchedAll.isEmpty
                let isHealthy: (URL) -> Bool = { url in
                    let host = (url.host ?? "").lowercased()
                    let summary = lookupHealth(url)
                    let isObservedSlow = summary.effectiveStartupMilliseconds.map {
                        $0 >= slowTierThresholdMs
                    } ?? false
                    return !normalizedFailedHosts.contains(host)
                        && !redirectDemotedHosts.contains(host)
                        && !slowStartupDemotedHosts.contains(host)
                        && !summary.isDegraded
                        && !isObservedSlow
                }
                let healthyMatchedClean = matchedClean.filter(isHealthy)
                let matchedCleanHasTrusted = healthyMatchedClean.contains { lookupHealth($0).isTrustedCandidate }
                let trustedRemainingClean = clean.filter { url in
                    !healthyMatchedClean.contains(url)
                        && lookupHealth(url).isTrustedCandidate
                        && isHealthy(url)
                }
                if !healthyMatchedClean.isEmpty {
                    let remainingClean = clean.filter { !healthyMatchedClean.contains($0) }
                    if !matchedCleanHasTrusted, !trustedRemainingClean.isEmpty {
                        let orderedTrusted = rankSlice(trustedRemainingClean)
                        let untrustedRemaining = remainingClean.filter { !trustedRemainingClean.contains($0) }
                        ordered = (orderedTrusted + healthyMatchedClean + rankSlice(untrustedRemaining)
                            + rankSlice(pcdn)).removingDuplicates()
                    } else {
                        ordered = (healthyMatchedClean + rankSlice(remainingClean) + rankSlice(pcdn))
                            .removingDuplicates()
                    }
                } else if clean.isEmpty, !matchedPCDN.filter(isHealthy).isEmpty {
                    let healthyMatchedPCDN = matchedPCDN.filter(isHealthy)
                    let remainingPCDN = pcdn.filter { !healthyMatchedPCDN.contains($0) }
                    ordered = (healthyMatchedPCDN + rankSlice(remainingPCDN)).removingDuplicates()
                } else {
                    ordered = (rankSlice(clean) + rankSlice(pcdn)).removingDuplicates()
                }
            } else {
                preferredHostMissing = false
                ordered = (rankSlice(clean) + rankSlice(pcdn)).removingDuplicates()
            }
        } else {
            preferredHostMissing = false
            ordered = declared
        }

        // Route health is a ranking hint for actually declared signed URLs,
        // never authorization to send their signed path/query to another host.
        // Opt-in same-origin estg* mirror acceleration runs ONLY when explicitly enabled
        // and ALL admissible clean declared hosts are slow estg* storage nodes; original
        // declared estg* URL(s) always remain right behind the same-origin mirrors.
        let finalOrdered: [URL]
        if requestedPreference == .automatic, allowSameOriginEstgMirrorAcceleration {
            let derivedMirrors = SameOriginEstgMirrorAcceleration.derivedMirrorURLs(
                from: allDeclared,
                excludeBiliMCDN: excludeBiliMCDN,
                enabled: true)
            let healthyMirrors = derivedMirrors.filter { url in
                let host = (url.host ?? "").lowercased()
                let summary = lookupHealth(url)
                let isObservedSlow = summary.effectiveStartupMilliseconds.map {
                    $0 >= slowTierThresholdMs
                } ?? false
                return !normalizedFailedHosts.contains(host)
                    && !redirectDemotedHosts.contains(host)
                    && !slowStartupDemotedHosts.contains(host)
                    && !summary.isDegraded
                    && !isObservedSlow
            }
            if !healthyMirrors.isEmpty {
                finalOrdered = (rankSlice(healthyMirrors) + ordered).removingDuplicates()
            } else {
                finalOrdered = ordered
            }
        } else {
            finalOrdered = ordered
        }

        let relayEligible = finalOrdered.filter(isRelayEligible)
        let mode = resolveMode(orderedURLs: finalOrdered, relayEligibleURLs: relayEligible, isRelayEligible: isRelayEligible)
        return MPVDeclaredAutoRoutePlan(
            orderedURLs: finalOrdered,
            relayEligibleURLs: relayEligible,
            preferredHostMissing: preferredHostMissing,
            declaredCount: allDeclared.count,
            eligibleCount: relayEligible.count,
            mode: mode,
            hintHost: hintHostLabel,
            hintAgeSeconds: hint.ageSeconds,
            scopeSummary: scopeText,regionalPreference:effectiveRegionalPreference)
    }
}

/// Builds PlayURL variants and listen-audio variants for MPV `.automatic` mode using strictly
/// server-declared URLs, preserving quality/codec selection and independent video/audio routing.
nonisolated enum MPVDeclaredAutoVariantBuilder {
    static func playVariants(
        from data: PlayURLData,
        hint: MPVDeclaredAutoHostHint,
        scope: PlaybackCDNRouteHealthScope = .current(),
        codecPreference: VideoCodecPreference,
        requiresHardwareDecode: Bool,
        prefersBackupAudioURL: Bool,
        avoidedAudioHosts: Set<String> = [],
        liveHealthyUPOSRescueHosts: [String] = [],
        healthSummary: ((String, PlaybackCDNRouteHealthScope) -> PlaybackCDNRouteHealthSummary)? = nil,
        isCellularNetwork: Bool = CellularBiliTrafficCompatibility.currentState.isCellularNetwork,
        excludeBiliMCDN: Bool = SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN(),
        regionalPreference:PlaybackCDNRegionalPreference = .automatic,
        allowSameOriginEstgMirrorAcceleration: Bool = SharedDeclaredPlaybackNetworkSelection.allowsSameOriginEstgMirrorAcceleration(),
        now: Date = Date()
    ) -> [PlayVariant] {
        let baseRankedAudio = data.dash?.rankedAudioStreams ?? []
        let rankedAudio = Self.rankEqualBitrateAudioStreamsByDeclaredCDN(
            baseRankedAudio,
            scope: scope,
            avoidedHosts: avoidedAudioHosts,
            healthSummary: healthSummary,
            excludeBiliMCDN: excludeBiliMCDN,
            now: now)
        let videosByQuality = Dictionary(grouping: data.dash?.video ?? [], by: { $0.id ?? 0 })
        let descriptions = zip(data.acceptQuality ?? [], data.acceptDescription ?? []).reduce(into: [Int: String]()) { result, pair in
            if result[pair.0] == nil { result[pair.0] = pair.1 }
        }
        let supportByQuality = (data.supportFormats ?? []).reduce(into: [Int: PlaySupportFormat]()) { result, format in
            if let q = format.quality, result[q] == nil { result[q] = format }
        }
        var orderedQualities = [Int]()
        func appendQuality(_ q: Int?) { if let q, !orderedQualities.contains(q) { orderedQualities.append(q) } }
        data.supportFormats?.forEach { appendQuality($0.quality) }
        data.acceptQuality?.forEach(appendQuality)
        data.dash?.video?.forEach { appendQuality($0.id) }
        if orderedQualities.isEmpty { appendQuality(data.quality) }

        var variants = [PlayVariant]()
        for q in orderedQualities {
            let support = supportByQuality[q]
            // Preserve the requested quality: a blocked preferred codec must not
            // hide another compatible representation of the same quality.
            let candidates = (videosByQuality[q] ?? []).filter { stream in
                stream.isHardwareDecodingCompatibleVideo && (!excludeBiliMCDN ||
                    BiliDeclaredMediaPolicy.candidates(primary: URL(string: stream.baseURL), backups: stream.backupPlayURLs)
                    .contains { SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL($0, excludeBiliMCDN: excludeBiliMCDN) })
            }
            guard let preferredStream = DashStreamDispatcher.selectBestStream(from: candidates, preference: codecPreference),
                  let stream = Self.selectHealthySameResolutionVideoStream(
                    preferred: preferredStream,
                    candidates: candidates,
                    codecPreference: codecPreference,
                    scope: scope,
                    avoidedHosts: avoidedAudioHosts,
                    healthSummary: healthSummary,
                    excludeBiliMCDN: excludeBiliMCDN,
                    now: now),
                  let videoURL = MPVDeclaredAutoRoutePlan.resolve(
                    primary: URL(string: stream.baseURL),
                    backups: stream.backupPlayURLs,
                    requestedPreference: .automatic,
                    hint: hint,
                    scope: scope,
                    liveFailedHosts: avoidedAudioHosts,
                    liveHealthyUPOSRescueHosts: liveHealthyUPOSRescueHosts,
                    healthSummary: healthSummary,
                    isCellularNetwork: isCellularNetwork,
                    excludeBiliMCDN: excludeBiliMCDN,
                    regionalPreference:regionalPreference,
                    allowSameOriginEstgMirrorAcceleration: allowSameOriginEstgMirrorAcceleration,
                    now: now).primaryURL,
                  let bestAudio = DASHInfo.firstRoutableAudio(in: rankedAudio, resolveURL: { audio in
                    resolveAudioURL(
                        for: audio,
                        hint: hint,
                        scope: scope,
                        prefersBackupAudioURL: prefersBackupAudioURL,
                        avoidedHosts: avoidedAudioHosts,
                        liveHealthyUPOSRescueHosts: liveHealthyUPOSRescueHosts,
                        preferredHealthyVideoHost: videoURL.host,
                        healthSummary: healthSummary,
                        isCellularNetwork: isCellularNetwork,
                        excludeBiliMCDN: excludeBiliMCDN,
                        regionalPreference:regionalPreference,
                        allowSameOriginEstgMirrorAcceleration: allowSameOriginEstgMirrorAcceleration,
                        now: now)
                  })
            else { continue }
            let rawTitle = support?.title ?? descriptions[q]
            variants.append(
                PlayVariant(
                    quality: q, title: rawTitle ?? BiliVideoQuality.title(for: q),
                    videoURL: videoURL, audioURL: bestAudio.url,
                    videoStream: stream, audioStream: bestAudio.stream,
                    codec: stream.codecLabel ?? support?.codecLabel,
                    resolution: stream.resolutionLabel, frameRate: stream.frameRate, bandwidth: stream.bandwidth,
                    isHDR: isHDR(quality: q, title: rawTitle), badge: support?.badge))
        }
        if (!requiresHardwareDecode || !variants.contains(where: \.isPlayable)), let durl = data.durl, !durl.isEmpty {
            let q = data.quality ?? orderedQualities.first ?? 0
            let support = supportByQuality[q]
            let rawTitle = support?.title ?? descriptions[q]
            let title = rawTitle ?? BiliVideoQuality.title(for: q)
            for item in durl {
                let backups = item.backupURL?.compactMap(URL.init(string:)) ?? []
                guard let streamURL = MPVDeclaredAutoRoutePlan.resolve(
                    primary: URL(string: item.url),
                    backups: backups,
                    requestedPreference: .automatic,
                    hint: hint,
                    scope: scope,
                    healthSummary: healthSummary,
                    isCellularNetwork: isCellularNetwork,
                    excludeBiliMCDN: excludeBiliMCDN,
                    regionalPreference:regionalPreference,
                    allowSameOriginEstgMirrorAcceleration: false,
                    now: now).primaryURL,
                    !variants.contains(where: { $0.videoURL == streamURL })
                else { continue }
                variants.append(
                    PlayVariant(
                        quality: q, title: title, videoURL: streamURL, audioURL: nil,
                        videoStream: nil, audioStream: nil,
                        codec: support?.codecLabel, resolution: nil, frameRate: nil, bandwidth: nil,
                        isHDR: isHDR(quality: q, title: rawTitle), badge: support?.badge))
            }
        }
        for q in orderedQualities where q > 0 && !variants.contains(where: { $0.quality == q }) {
            let support = supportByQuality[q]
            let advertised = videosByQuality[q] ?? []
            let rep = DashStreamDispatcher.selectBestStream(
                from: advertised.filter { !requiresHardwareDecode || $0.isHardwareDecodingCompatibleVideo },
                preference: codecPreference)
            let rawTitle = support?.title ?? descriptions[q]
            variants.append(
                PlayVariant(
                    quality: q, title: rawTitle ?? BiliVideoQuality.title(for: q),
                    videoURL: nil, audioURL: nil, videoStream: rep, audioStream: nil,
                    codec: rep?.codecLabel ?? support?.codecLabel,
                    resolution: rep?.resolutionLabel, frameRate: rep?.frameRate, bandwidth: rep?.bandwidth,
                    isHDR: isHDR(quality: q, title: rawTitle), badge: support?.badge,
                    isAvailabilityPending: advertised.isEmpty))
        }
        return variants
    }

    /// Strictly declared-only tie-break for effectively equal-bitrate AAC streams (within 2%):
    /// prefers tracks whose declared hosts have healthier route status and faster vendor families
    /// (`regional`/`cos`/`hw`/`ali` ahead of `bd` ahead of `estgoss`, and clean ahead of avoided/MCDN).
    static func rankEqualBitrateAudioStreamsByDeclaredCDN(
        _ ranked: [DASHStream],
        scope: PlaybackCDNRouteHealthScope,
        avoidedHosts: Set<String> = [],
        healthSummary: ((String, PlaybackCDNRouteHealthScope) -> PlaybackCDNRouteHealthSummary)? = nil,
        excludeBiliMCDN: Bool = SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN(),
        now: Date = Date()
    ) -> [DASHStream] {
        guard ranked.count > 1 else { return ranked }
        let normalizedAvoided = Set(
            avoidedHosts.compactMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().emptyToNil })
        let sessionAvoided = healthSummary == nil
            ? MPVExternalAudioHostAvoidance.shared.avoidedHosts(scope: scope, now: now)
            : []
        let slowAvoided = healthSummary == nil
            ? MPVSlowStartupHostAvoidance.shared.avoidedHosts(scope: scope, now: now)
            : []
        let slowThresholdMs = MPVStableVideoRangeRelayPolicy.slowStartupPreflightMilliseconds
        let fastThresholdMs = 180

        func lookupHealth(_ host: String) -> PlaybackCDNRouteHealthSummary {
            if let healthSummary { return healthSummary(host, scope) }
            return PlaybackCDNRouteHealthStore.shared.summary(host: host, scope: scope, now: now)
        }

        func familyRank(for host: String) -> Int {
            switch MPVStableVideoRangeRelay.CDNVendorFamily.classify(host: host) {
            case .regional, .cos, .hw, .ali: return 0
            case .other: return 1
            case .bd: return 2
            case .estgoss: return 3
            }
        }

        // Lower tuple is strictly better:
        // (healthTier, familyTier, provenFastBucket, startupMs)
        typealias AudioCDNRank = (Int, Int, Int, Int)

        func bestDeclaredRank(for stream: DASHStream) -> AudioCDNRank {
            let declared = BiliDeclaredMediaPolicy.candidates(
                primary: URL(string: stream.baseURL),
                backups: stream.backupPlayURLs
            ).filter {
                $0.scheme?.lowercased() == "https"
                    && SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL($0, excludeBiliMCDN: excludeBiliMCDN)
            }
            guard !declared.isEmpty else { return (Int.max, Int.max, Int.max, Int.max) }
            var best: AudioCDNRank = (Int.max, Int.max, Int.max, Int.max)
            for url in declared {
                let host = (url.host ?? "").lowercased()
                let summary = lookupHealth(host)
                let effectiveMs = summary.effectiveStartupMilliseconds
                let isObservedSlow = effectiveMs.map { $0 >= slowThresholdMs } ?? false
                let isHistoricalPersistentlySlow = summary.trustedSamples == 0
                    && summary.historicalPriorSamples >= 3
                    && (summary.historicalPriorStartupMilliseconds ?? 0) >= slowThresholdMs
                let isAvoidedOrDegraded = normalizedAvoided.contains(host)
                    || sessionAvoided.contains(host)
                    || slowAvoided.contains(host)
                    || summary.isDegraded
                    || isObservedSlow
                let isPCDN = url.isPCDNOrMCDNURL
                let healthTier: Int
                if isPCDN {
                    healthTier = isAvoidedOrDegraded ? 4 : 3
                } else if isAvoidedOrDegraded {
                    healthTier = 2
                } else if (effectiveMs.map { $0 >= fastThresholdMs } ?? false) || isHistoricalPersistentlySlow {
                    healthTier = 1
                } else {
                    healthTier = 0
                }
                let isProvenFast = summary.trustedSamples >= 1
                    && !isAvoidedOrDegraded
                    && (effectiveMs.map { $0 < fastThresholdMs } ?? (summary.goodStartups > 0 && summary.slowStartups == 0))
                let rank: AudioCDNRank = (
                    healthTier,
                    familyRank(for: host),
                    isProvenFast ? 0 : 1,
                    effectiveMs ?? Int.max
                )
                if rank < best { best = rank }
            }
            return best
        }

        return DASHInfo.rankAudioStreamsWithEqualBitrateTieBreak(ranked) { lhs, rhs in
            bestDeclaredRank(for: lhs) < bestDeclaredRank(for: rhs)
        }
    }

    /// Strictly declared-only same-resolution codec fallback: if ALL eligible relay URLs of
    /// `preferred` are already known weak-ETag (`MPVRelayWeakETagHintCache`) or in severe failure
    /// backoff, prefers another hardware-decoded codec at the EXACT same resolution (`id`) that
    /// offers at least one healthy non-weak-ETag, non-PCDN declared host. Never downgrades resolution.
    static func selectHealthySameResolutionVideoStream(
        preferred: DASHStream,
        candidates: [DASHStream],
        codecPreference: VideoCodecPreference,
        scope: PlaybackCDNRouteHealthScope,
        avoidedHosts: Set<String> = [],
        healthSummary: ((String, PlaybackCDNRouteHealthScope) -> PlaybackCDNRouteHealthSummary)? = nil,
        excludeBiliMCDN: Bool = SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN(),
        now: Date = Date()
    ) -> DASHStream? {
        guard candidates.count > 1 else { return preferred }
        let normalizedAvoided = Set(
            avoidedHosts.compactMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().emptyToNil })
        let redirectAvoided = MPVVideoRedirectHostAvoidance.shared.avoidedHosts(scope: scope, now: now)
        let slowAvoided = healthSummary == nil
            ? MPVSlowStartupHostAvoidance.shared.avoidedHosts(scope: scope, now: now)
            : []

        func lookupHealth(_ host: String) -> PlaybackCDNRouteHealthSummary {
            if let healthSummary { return healthSummary(host, scope) }
            return PlaybackCDNRouteHealthStore.shared.summary(host: host, scope: scope, now: now)
        }

        func eligibleRelayURLs(for stream: DASHStream) -> [URL] {
            BiliDeclaredMediaPolicy.candidates(
                primary: URL(string: stream.baseURL),
                backups: stream.backupPlayURLs
            ).filter {
                SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL($0, excludeBiliMCDN: excludeBiliMCDN)
                    && DASHAudioRecovery.accepts($0)
            }
        }

        func isCompromised(_ url: URL) -> Bool {
            let host = (url.host ?? "").lowercased()
            if MPVRelayWeakETagHintCache.shared.hasFreshNoStrongETag(
                url: url, networkGeneration: scope.networkGeneration, now: now)
            {
                return true
            }
            if normalizedAvoided.contains(host) || redirectAvoided.contains(host) {
                return true
            }
            return lookupHealth(host).isDegraded
        }

        let preferredEligible = eligibleRelayURLs(for: preferred)
        guard !preferredEligible.isEmpty, preferredEligible.allSatisfy(isCompromised) else {
            return preferred
        }

        let preferredIsHFR = [116, 74].contains(preferred.id ?? 0)
            && (DASHStream.numericFrameRate(from: preferred.frameRate).map { $0.isFinite && $0 >= 50 } == true)

        let healthyAlternates = candidates.filter { candidate in
            guard candidate.isHardwareDecodingCompatibleVideo,
                  candidate.id == preferred.id,
                  candidate.videoCodecFamily != preferred.videoCodecFamily
            else { return false }
            if let pw = preferred.width, let ph = preferred.height,
               let cw = candidate.width, let ch = candidate.height,
               pw > 0, ph > 0, cw > 0, ch > 0,
               (cw != pw || ch != ph)
            {
                return false
            }
            if preferredIsHFR {
                guard let fps = DASHStream.numericFrameRate(from: candidate.frameRate),
                      fps.isFinite, fps >= 50 else { return false }
            }
            let urls = eligibleRelayURLs(for: candidate)
            return urls.contains { url in
                let host = (url.host ?? "").lowercased()
                return !url.isPCDNOrMCDNURL && !isCompromised(url) && !slowAvoided.contains(host)
            }
        }
        guard !healthyAlternates.isEmpty else { return preferred }
        return DashStreamDispatcher.selectBestStream(from: healthyAlternates, preference: codecPreference) ?? preferred
    }

    static func videoListenAudioVariants(
        from data: PlayURLData,
        hint: MPVDeclaredAutoHostHint,
        scope: PlaybackCDNRouteHealthScope = .current(),
        prefersBackupAudioURL: Bool,
        avoidedAudioHosts: Set<String> = [],
        liveHealthyUPOSRescueHosts: [String] = [],
        healthSummary: ((String, PlaybackCDNRouteHealthScope) -> PlaybackCDNRouteHealthSummary)? = nil,
        isCellularNetwork: Bool = CellularBiliTrafficCompatibility.currentState.isCellularNetwork,
        excludeBiliMCDN: Bool = SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN(),
        regionalPreference:PlaybackCDNRegionalPreference = .automatic,
        allowSameOriginEstgMirrorAcceleration: Bool = SharedDeclaredPlaybackNetworkSelection.allowsSameOriginEstgMirrorAcceleration(),
        now: Date = Date()
    ) -> [VideoListenAudioVariant] {
        var seen = Set<String>()
        return (data.dash?.audio ?? []).filter(\.isHardwareDecodingCompatibleAudio).compactMap { stream in
            guard let url = resolveAudioURL(
                for: stream,
                hint: hint,
                scope: scope,
                prefersBackupAudioURL: prefersBackupAudioURL,
                avoidedHosts: avoidedAudioHosts,
                liveHealthyUPOSRescueHosts: liveHealthyUPOSRescueHosts,
                preferredHealthyVideoHost: nil,
                healthSummary: healthSummary,
                isCellularNetwork: isCellularNetwork,
                excludeBiliMCDN: excludeBiliMCDN,
                regionalPreference:regionalPreference,
                allowSameOriginEstgMirrorAcceleration: allowSameOriginEstgMirrorAcceleration,
                now: now)
            else { return nil }
            let variant = VideoListenAudioVariant(stream: stream, url: url)
            return seen.insert(variant.id).inserted ? variant : nil
        }.sorted {
            $0.kind.sortRank != $1.kind.sortRank
                ? $0.kind.sortRank < $1.kind.sortRank : ($0.stream.bandwidth ?? 0) > ($1.stream.bandwidth ?? 0)
        }
    }

    static func resolveAudioURL(
        for stream: DASHStream,
        hint: MPVDeclaredAutoHostHint,
        scope: PlaybackCDNRouteHealthScope = .current(),
        prefersBackupAudioURL: Bool,
        avoidedHosts: Set<String> = [],
        liveHealthyUPOSRescueHosts: [String] = [],
        preferredHealthyVideoHost: String? = nil,
        healthSummary: ((String, PlaybackCDNRouteHealthScope) -> PlaybackCDNRouteHealthSummary)? = nil,
        isCellularNetwork: Bool = CellularBiliTrafficCompatibility.currentState.isCellularNetwork,
        excludeBiliMCDN: Bool = SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN(),
        regionalPreference:PlaybackCDNRegionalPreference = .automatic,
        allowSameOriginEstgMirrorAcceleration: Bool = SharedDeclaredPlaybackNetworkSelection.allowsSameOriginEstgMirrorAcceleration(),
        now: Date = Date()
    ) -> URL? {
        orderedAudioURLs(
            for: stream,
            hint: hint,
            scope: scope,
            prefersBackupAudioURL: prefersBackupAudioURL,
            avoidedHosts: avoidedHosts,
            liveHealthyUPOSRescueHosts: liveHealthyUPOSRescueHosts,
            preferredHealthyVideoHost: preferredHealthyVideoHost,
            healthSummary: healthSummary,
            isCellularNetwork: isCellularNetwork,
            excludeBiliMCDN: excludeBiliMCDN,
            regionalPreference:regionalPreference,
            allowSameOriginEstgMirrorAcceleration: allowSameOriginEstgMirrorAcceleration,
            now: now
        ).first
    }

    /// Returns strictly server-declared audio URLs for `stream`, demoting avoided/degraded/probe-failed
    /// hosts to the back (never producing 0 candidates when all hosts are avoided) and prioritizing
    /// healthy trusted or video-matching hosts ahead of unproven hosts.
    static func orderedAudioURLs(
        for stream: DASHStream,
        hint: MPVDeclaredAutoHostHint,
        scope: PlaybackCDNRouteHealthScope = .current(),
        prefersBackupAudioURL: Bool,
        avoidedHosts: Set<String> = [],
        liveHealthyUPOSRescueHosts _: [String] = [],
        preferredHealthyVideoHost: String? = nil,
        healthSummary: ((String, PlaybackCDNRouteHealthScope) -> PlaybackCDNRouteHealthSummary)? = nil,
        isCellularNetwork: Bool = CellularBiliTrafficCompatibility.currentState.isCellularNetwork,
        excludeBiliMCDN: Bool = SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN(),
        regionalPreference:PlaybackCDNRegionalPreference = .automatic,
        allowSameOriginEstgMirrorAcceleration: Bool = SharedDeclaredPlaybackNetworkSelection.allowsSameOriginEstgMirrorAcceleration(),
        now: Date = Date()
    ) -> [URL] {
        let primary = URL(string: stream.baseURL)
        let backups = stream.backupPlayURLs
        if prefersBackupAudioURL {
            return declaredBackupFirstURLs(
                primary: primary,
                backups: backups,
                scope: scope,
                avoidedHosts: avoidedHosts,
                preferredHealthyVideoHost: preferredHealthyVideoHost,
                healthSummary: healthSummary,
                isCellularNetwork: isCellularNetwork,
                excludeBiliMCDN: excludeBiliMCDN,
                allowSameOriginEstgMirrorAcceleration: allowSameOriginEstgMirrorAcceleration,
                now: now)
        }
        let basePlan = MPVDeclaredAutoRoutePlan.resolve(
            primary: primary,
            backups: backups,
            requestedPreference: .automatic,
            hint: hint,
            scope: scope,
            liveFailedHosts: avoidedHosts,
            healthSummary: healthSummary,
            isCellularNetwork: isCellularNetwork,
            excludeBiliMCDN: excludeBiliMCDN,
            regionalPreference: regionalPreference,
            allowSameOriginEstgMirrorAcceleration: allowSameOriginEstgMirrorAcceleration,
            now: now)
        let ranked = rankDeclaredAudioURLs(
            basePlan.orderedURLs,
            scope: scope,
            avoidedHosts: avoidedHosts,
            preferredHealthyVideoHost: preferredHealthyVideoHost,
            healthSummary: healthSummary,
            now: now)
        guard allowSameOriginEstgMirrorAcceleration else { return ranked }
        let canonicalDeclared = BiliDeclaredMediaPolicy.candidates(primary: primary, backups: backups)
        let derivedSet = Set(SameOriginEstgMirrorAcceleration.derivedMirrorURLs(
            from: canonicalDeclared,
            excludeBiliMCDN: excludeBiliMCDN,
            enabled: true))
        guard !derivedSet.isEmpty else { return ranked }
        let leadingMirrors = basePlan.orderedURLs.filter { derivedSet.contains($0) }
        guard !leadingMirrors.isEmpty else { return ranked }
        return (leadingMirrors + ranked.filter { !derivedSet.contains($0) }).removingDuplicates()
    }

    private static func declaredBackupFirstURLs(
        primary: URL?,
        backups: [URL],
        scope: PlaybackCDNRouteHealthScope,
        avoidedHosts: Set<String>,
        preferredHealthyVideoHost: String?,
        healthSummary: ((String, PlaybackCDNRouteHealthScope) -> PlaybackCDNRouteHealthSummary)?,
        isCellularNetwork: Bool,
        excludeBiliMCDN: Bool,
        allowSameOriginEstgMirrorAcceleration: Bool = false,
        now: Date
    ) -> [URL] {
        func isAdmissible(_ url: URL) -> Bool {
            guard SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL(url, excludeBiliMCDN: excludeBiliMCDN),
                  let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
                  url.user == nil, url.password == nil, let host = url.host, !host.isEmpty
            else { return false }
            return true
        }
        let uniqueBackups = backups.removingDuplicates().filter(isAdmissible)
        let primaryList = [primary].compactMap { $0 }.filter(isAdmissible)
        let ordered = (
            uniqueBackups.filter { !$0.isPCDNOrMCDNURL }
                + primaryList.filter { !$0.isPCDNOrMCDNURL }
                + uniqueBackups.filter(\.isPCDNOrMCDNURL)
                + primaryList.filter(\.isPCDNOrMCDNURL)
        ).removingDuplicates()
        let cellularOrdered = isCellularNetwork
            ? CellularBiliTrafficCompatibility.prioritizedURLs(ordered, isCellularNetwork: true)
            : ordered
        let ranked = rankDeclaredAudioURLs(
            cellularOrdered,
            scope: scope,
            avoidedHosts: avoidedHosts,
            preferredHealthyVideoHost: preferredHealthyVideoHost,
            prefersBackupAudioURL: true,
            healthSummary: healthSummary,
            now: now)
        guard allowSameOriginEstgMirrorAcceleration else { return ranked }
        let canonicalDeclared = BiliDeclaredMediaPolicy.candidates(primary: primary, backups: backups)
        let derivedMirrors = SameOriginEstgMirrorAcceleration.derivedMirrorURLs(
            from: canonicalDeclared,
            excludeBiliMCDN: excludeBiliMCDN,
            enabled: true)
        guard !derivedMirrors.isEmpty else { return ranked }
        let sessionAvoided = MPVExternalAudioHostAvoidance.shared.avoidedHosts(scope: scope, now: now)
        let normalizedAvoided = sessionAvoided.union(
            avoidedHosts.compactMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().emptyToNil })
        let healthyMirrors = derivedMirrors.filter { url in
            let host = (url.host ?? "").lowercased()
            let summary = healthSummary?(host, scope)
                ?? PlaybackCDNRouteHealthStore.shared.summary(host: host, scope: scope, now: now)
            let isObservedSlow = summary.effectiveStartupMilliseconds.map {
                $0 >= MPVStableVideoRangeRelayPolicy.slowStartupPreflightMilliseconds
            } ?? false
            return !normalizedAvoided.contains(host) && !summary.isDegraded && !isObservedSlow
        }
        guard !healthyMirrors.isEmpty else { return ranked }
        return (healthyMirrors + ranked).removingDuplicates()
    }

    private static func rankDeclaredAudioURLs(
        _ baseOrdered: [URL],
        scope: PlaybackCDNRouteHealthScope,
        avoidedHosts: Set<String>,
        preferredHealthyVideoHost: String?,
        prefersBackupAudioURL: Bool = false,
        healthSummary: ((String, PlaybackCDNRouteHealthScope) -> PlaybackCDNRouteHealthSummary)?,
        now: Date
    ) -> [URL] {
        guard baseOrdered.count > 1 else { return baseOrdered }
        let normalizedVideoHost = preferredHealthyVideoHost?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .emptyToNil
        let sessionAvoided = MPVExternalAudioHostAvoidance.shared.avoidedHosts(scope: scope, now: now)
        let avoided = sessionAvoided.union(
            avoidedHosts.compactMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().emptyToNil })
        let lookupHealth: (URL) -> PlaybackCDNRouteHealthSummary = { url in
            let host = url.host ?? ""
            if let healthSummary {
                return healthSummary(host, scope)
            }
            return PlaybackCDNRouteHealthStore.shared.summary(host: host, scope: scope, now: now)
        }
        func isDemoted(_ url: URL) -> Bool {
            let host = (url.host ?? "").lowercased()
            let summary = lookupHealth(url)
            let isObservedSlow = summary.averageStartupMilliseconds.map {
                $0 >= MPVStableVideoRangeRelayPolicy.slowStartupPreflightMilliseconds
            } ?? false
            return avoided.contains(host) || summary.isDegraded || isObservedSlow
        }
        func isCommonHealthyVideoHost(_ url: URL) -> Bool {
            guard let normalizedVideoHost else { return false }
            return (url.host ?? "").lowercased() == normalizedVideoHost
        }
        func rankHealthySlice(_ slice: [URL]) -> [URL] {
            if prefersBackupAudioURL {
                let trusted = slice.filter { lookupHealth($0).isTrustedCandidate }
                let neutral = slice.filter { !lookupHealth($0).isTrustedCandidate }
                return trusted + neutral
            }
            let common = slice.filter(isCommonHealthyVideoHost)
            let trusted = slice.filter { !isCommonHealthyVideoHost($0) && lookupHealth($0).isTrustedCandidate }
            let neutral = slice.filter { !isCommonHealthyVideoHost($0) && !lookupHealth($0).isTrustedCandidate }
            return common + trusted + neutral
        }
        let healthyClean = baseOrdered.filter { !isDemoted($0) && !$0.isPCDNOrMCDNURL }
        let healthyPCDN = baseOrdered.filter { !isDemoted($0) && $0.isPCDNOrMCDNURL }
        let demotedClean = baseOrdered.filter { isDemoted($0) && !$0.isPCDNOrMCDNURL }
        let demotedPCDN = baseOrdered.filter { isDemoted($0) && $0.isPCDNOrMCDNURL }
        return (rankHealthySlice(healthyClean) + rankHealthySlice(healthyPCDN) + demotedClean + demotedPCDN)
            .removingDuplicates()
    }

    private static func isHDR(quality: Int, title: String?) -> Bool {
        quality == 129 || quality == 125 || quality == 126
            || title?.localizedCaseInsensitiveContains("HDR") == true
            || title?.localizedCaseInsensitiveContains("Vivid") == true
            || title?.contains("杜比视界") == true
    }
}

/// Single-owner declared audio candidate planner across compatible representations.
/// Strictly server-declared URLs only: never rewrites hosts or signed URLs, and never
/// infers object availability from global host health.
nonisolated enum MPVDeclaredAudioCandidatePlanner {
    struct Plan: Sendable, Equatable {
        let runnableURLs: [URL]
        let knownFailedURLs: [URL]
        let sameSpecRunnableCount: Int
        let compatibilityFallbackStreamIDs: [URL: Int]

        init(
            runnableURLs: [URL],
            knownFailedURLs: [URL],
            sameSpecRunnableCount: Int? = nil,
            compatibilityFallbackStreamIDs: [URL: Int] = [:]
        ) {
            self.runnableURLs = runnableURLs
            self.knownFailedURLs = knownFailedURLs
            self.sameSpecRunnableCount = sameSpecRunnableCount ?? runnableURLs.count
            self.compatibilityFallbackStreamIDs = compatibilityFallbackStreamIDs
        }

        // An empty candidate set is absence of evidence, not a confirmed audio failure.
        // Keep the exact same admission decision in both native MPV adapters.
        var hasDeclaredCandidates: Bool { !runnableURLs.isEmpty || !knownFailedURLs.isEmpty }
        var sameSpecRunnableURLs: [URL] { Array(runnableURLs.prefix(sameSpecRunnableCount)) }
        var compatibilityFallbackRunnableURLs: [URL] { Array(runnableURLs.dropFirst(sameSpecRunnableCount)) }

        /// A fresh signed address from the *same* representation may recheck
        /// one old host-level transport exclusion in the existing probe budget.
        /// Never retry an old exact address or change the shared host evidence.
        func recheckingOneFreshExactURL(previous: DASHStream, current: DASHStream,
            excludeBiliMCDN: Bool = SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN()) -> Self {
            let allows: (URL) -> Bool = { SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL($0, excludeBiliMCDN: excludeBiliMCDN) }
            let sameSpec = sameSpecRunnableURLs.filter(allows)
            let compatible = compatibilityFallbackRunnableURLs.filter(allows)
            let failures = knownFailedURLs.filter(allows)
            let allowedPlan = Self(runnableURLs: sameSpec + compatible, knownFailedURLs: failures,
                sameSpecRunnableCount: sameSpec.count, compatibilityFallbackStreamIDs: compatibilityFallbackStreamIDs.filter { allows($0.key) })
            guard MPVAudioCompatibilityPolicy.sameSpec(previous,current) else{return allowedPlan}
            let oldURLs=Set([URL(string:previous.baseURL)].compactMap{$0}+previous.backupPlayURLs)
            let newURLs=Set([URL(string:current.baseURL)].compactMap{$0}+current.backupPlayURLs)
            let eligible=failures.filter{newURLs.contains($0) && !oldURLs.contains($0)}
            guard let retry=eligible.first(where:{!$0.isPCDNOrMCDNURL}) ?? eligible.first else{return allowedPlan}
            return .init(runnableURLs:sameSpec+[retry]+compatible,knownFailedURLs:failures.filter{$0 != retry},
                sameSpecRunnableCount:sameSpec.count+1,compatibilityFallbackStreamIDs:allowedPlan.compatibilityFallbackStreamIDs)
        }
    }

    static func plan(
        selectedStream: DASHStream?,
        selectedURL: URL?,
        advertised: [DASHStream],
        isAutomaticSelection: Bool,
        scope: PlaybackCDNRouteHealthScope,
        knownFailedHosts: Set<String>,
        softDemotedHosts: Set<String> = [],
        preferredHealthyVideoHost: String?,
        prefersBackupAudioURL: Bool = false,
        hint: MPVDeclaredAutoHostHint = .none,
        slowStartupDemotedHosts: Set<String>? = nil,
        healthSummary: ((String, PlaybackCDNRouteHealthScope) -> PlaybackCDNRouteHealthSummary)? = nil,
        isCellularNetwork: Bool = CellularBiliTrafficCompatibility.currentState.isCellularNetwork,
        excludeBiliMCDN: Bool = SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN(),
        regionalPreference:PlaybackCDNRegionalPreference = .automatic,
        allowSameOriginEstgMirrorAcceleration: Bool = SharedDeclaredPlaybackNetworkSelection.allowsSameOriginEstgMirrorAcceleration(),
        now: Date = Date()
    ) -> Plan {
        let allows: (URL) -> Bool = { SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL($0, excludeBiliMCDN: excludeBiliMCDN) }
        guard let selectedStream else {
            if let selectedURL, allows(selectedURL), selectedURL.isFileURL || DASHAudioRecovery.accepts(selectedURL) {
                return Plan(runnableURLs: [selectedURL], knownFailedURLs: [], sameSpecRunnableCount: 1)
            }
            return Plan(runnableURLs: [], knownFailedURLs: [], sameSpecRunnableCount: 0)
        }
        // Manual CDN selection pins the exact chosen stream and URL; never auto-skip to other hosts.
        if !isAutomaticSelection {
            if let selectedURL, !allows(selectedURL) {
                return Plan(runnableURLs: [], knownFailedURLs: [], sameSpecRunnableCount: 0)
            }
            let pinned: [URL] = selectedURL.flatMap {
                ($0.isFileURL || DASHAudioRecovery.accepts($0)) ? [$0] : nil
            } ?? [URL(string: selectedStream.baseURL)].compactMap { $0 }.filter {
                allows($0) && ($0.isFileURL || DASHAudioRecovery.accepts($0))
            }
            return Plan(runnableURLs: pinned, knownFailedURLs: [], sameSpecRunnableCount: pinned.count)
        }
        // Only definitive transport-level host failures belong in `knownFailedHosts`.
        // Generic `degraded` route health or unconfirmed `noTrack`/`noSampleRate`/`timeout` errors
        // are demoted to the tail of `runnableURLs`, NEVER hard-skipped or treated as dead.
        let normalizedConfirmedFailed = Set(
            knownFailedHosts.compactMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().emptyToNil })
        let normalizedSoftDemoted = Set(
            softDemotedHosts.compactMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().emptyToNil })
        let effectiveSlowStartupDemoted = Set(
            (slowStartupDemotedHosts ?? (healthSummary == nil
                ? MPVSlowStartupHostAvoidance.shared.avoidedHosts(scope: scope, now: now)
                : []))
                .compactMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().emptyToNil })
        let normalizedVideoHost = preferredHealthyVideoHost?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .emptyToNil
        let hintPreference = (!prefersBackupAudioURL && hint.isFresh && hint.isVerifiedRealURL)
            ? hint.preference.flatMap { $0.isManualHost ? $0 : nil }
            : nil
        let lookupHealth: (String) -> PlaybackCDNRouteHealthSummary = { host in
            if let healthSummary { return healthSummary(host, scope) }
            return PlaybackCDNRouteHealthStore.shared.summary(host: host, scope: scope, now: now)
        }

        let fastTierThresholdMs = 180
        let slowTierThresholdMs = MPVStableVideoRangeRelayPolicy.slowStartupPreflightMilliseconds

        // A route fallback is never an implicit representation fallback.
        // Only primary and backup URLs from this selected stream may enter the
        // parallel probe/native retry queue. Ordering alone cannot enforce this.
        var seen = Set<URL>()
        var tier0Common: [URL] = []
        var tier1TrustedClean: [(index: Int, url: URL, score: Double, health: PlaybackCDNRouteHealthSummary)] = []
        var tier2UnprovenClean: [(index: Int, url: URL, health: PlaybackCDNRouteHealthSummary, isHistoricalSlow: Bool)] = []
        var tier3DemotedClean: [URL] = []
        var tier4UnprovenMCDN: [URL] = []
        var tier5DemotedMCDN: [URL] = []
        var knownFailed: [URL] = []

        let primary = URL(string: selectedStream.baseURL)
        let backups = selectedStream.backupPlayURLs
        let rawList = prefersBackupAudioURL
            ? backups + (primary.map { [$0] } ?? [])
            : (primary.map { [$0] } ?? []) + backups
        let cellularOrdered = isCellularNetwork
            ? CellularBiliTrafficCompatibility.prioritizedURLs(rawList, isCellularNetwork: true)
            : rawList
        for (index, url) in cellularOrdered.enumerated()
            where allows(url) && DASHAudioRecovery.accepts(url) && seen.insert(url).inserted
        {
            let host = (url.host ?? "").lowercased()
            let summary = lookupHealth(host)
            let isObservedSlow = summary.effectiveStartupMilliseconds.map {
                $0 >= slowTierThresholdMs
            } ?? false
            let isHistoricalPersistentlySlow = summary.trustedSamples == 0
                && summary.historicalPriorSamples >= 3
                && (summary.historicalPriorStartupMilliseconds ?? 0) >= slowTierThresholdMs
            if normalizedConfirmedFailed.contains(host) {
                knownFailed.append(url)
            } else if normalizedSoftDemoted.contains(host)
                || effectiveSlowStartupDemoted.contains(host)
                || summary.isDegraded
                || isObservedSlow
            {
                if url.isPCDNOrMCDNURL {
                    tier5DemotedMCDN.append(url)
                } else {
                    tier3DemotedClean.append(url)
                }
            } else if url.isPCDNOrMCDNURL {
                tier4UnprovenMCDN.append(url)
            } else if !prefersBackupAudioURL, let normalizedVideoHost, host == normalizedVideoHost {
                tier0Common.append(url)
            } else if summary.isTrustedCandidate {
                tier1TrustedClean.append((index, url, summary.score.isFinite ? summary.score : .infinity, summary))
            } else {
                tier2UnprovenClean.append((index, url, summary, isHistoricalPersistentlySlow))
            }
        }
        let orderedTrustedClean: [URL]
        // An explicit backup-audio preference owns ordering inside the
        // trusted tier. Only automatic ordering may re-rank that tier.
        if !prefersBackupAudioURL, tier1TrustedClean.count > 1 {
            orderedTrustedClean = MPVDeclaredAutoRoutePlan.orderTrustedByScoreAndRegion(
                tier1TrustedClean, regionalPreference: regionalPreference, allowsRegionalPreference: true)
        } else {
            orderedTrustedClean = tier1TrustedClean.map(\.url)
        }
        let regionalNeutral: [URL]
        if prefersBackupAudioURL {
            regionalNeutral = tier2UnprovenClean.map(\.url)
        } else {
            let currentNeutral = tier2UnprovenClean.filter { !$0.isHistoricalSlow }.sorted { lhs, rhs in
                func priorBucket(_ summary: PlaybackCDNRouteHealthSummary) -> (Int, Int) {
                    guard let ms = summary.historicalPriorStartupMilliseconds else { return (1, Int.max) }
                    if ms < fastTierThresholdMs { return (0, ms) }
                    return (2, ms)
                }
                let lb = priorBucket(lhs.health), rb = priorBucket(rhs.health)
                if lb != rb { return lb < rb }
                return lhs.index < rhs.index
            }.map(\.url)
            let historicalSlow = tier2UnprovenClean.filter(\.isHistoricalSlow).sorted { lhs, rhs in
                let lms = lhs.health.historicalPriorStartupMilliseconds ?? Int.max
                let rms = rhs.health.historicalPriorStartupMilliseconds ?? Int.max
                return lms == rms ? lhs.index < rhs.index : lms < rms
            }.map(\.url)
            let preferredNeutral = regionalPreference.preferredCleanOrder(currentNeutral) {
                PlaybackCDNRegionalPreference.canPreferSparseHealth(lookupHealth(($0.host ?? "").lowercased()))
            }
            regionalNeutral = preferredNeutral + historicalSlow
        }
        let cleanPool: [URL]
        if let hintPreference {
            let allHealthyClean = tier0Common + orderedTrustedClean + regionalNeutral
            let matchedClean = allHealthyClean.filter { hintPreference.matchesHost($0.host) }
            if !matchedClean.isEmpty {
                let matchedSet = Set(matchedClean)
                let matchedHasTrusted = matchedClean.contains {
                    lookupHealth(($0.host ?? "").lowercased()).isTrustedCandidate
                }
                let trustedNonMatched = (tier0Common + orderedTrustedClean).filter { !matchedSet.contains($0) }
                let unprovenNonMatched = regionalNeutral.filter { !matchedSet.contains($0) }
                if !matchedHasTrusted, !trustedNonMatched.isEmpty {
                    cleanPool = trustedNonMatched + matchedClean + unprovenNonMatched
                } else {
                    cleanPool = tier0Common
                        + matchedClean.filter { !tier0Common.contains($0) }
                        + orderedTrustedClean.filter { !matchedSet.contains($0) }
                        + unprovenNonMatched
                }
            } else {
                cleanPool = allHealthyClean
            }
        } else {
            cleanPool = tier0Common + orderedTrustedClean + regionalNeutral
        }
        // Diversify distinct hosts across the clean non-demoted prefix so duplicate-host
        // declarations (e.g. [hostA_1, hostA_2, hostB, hostC]) do not waste concurrent
        // audio precheck slots on the exact same slow/failing host.
        let cleanLeading = Self.prioritizeDistinctHosts(cleanPool)
        // Opt-in same-origin estg* mirror acceleration: prepends healthy same-origin mirrors
        // ONLY when explicitly enabled and ALL clean declared URLs for this audio stream are
        // slow estg* hosts. Original declared estg* URL(s) always remain right behind them.
        let healthyEstgMirrors: [URL]
        if allowSameOriginEstgMirrorAcceleration {
            let canonicalDeclared = BiliDeclaredMediaPolicy.candidates(primary: primary, backups: backups)
            let derivedMirrors = SameOriginEstgMirrorAcceleration.derivedMirrorURLs(
                from: canonicalDeclared,
                excludeBiliMCDN: excludeBiliMCDN,
                enabled: true)
            let eligibleMirrors = derivedMirrors.filter { url in
                guard allows(url), DASHAudioRecovery.accepts(url) else { return false }
                let host = (url.host ?? "").lowercased()
                let summary = lookupHealth(host)
                let isObservedSlow = summary.effectiveStartupMilliseconds.map {
                    $0 >= slowTierThresholdMs
                } ?? false
                return !normalizedConfirmedFailed.contains(host)
                    && !normalizedSoftDemoted.contains(host)
                    && !effectiveSlowStartupDemoted.contains(host)
                    && !summary.isDegraded
                    && !isObservedSlow
            }
            if eligibleMirrors.count > 1 {
                let trustedMirrors = eligibleMirrors.enumerated().compactMap { idx, url -> (index: Int, url: URL, score: Double, health: PlaybackCDNRouteHealthSummary)? in
                    let summary = lookupHealth((url.host ?? "").lowercased())
                    guard summary.isTrustedCandidate else { return nil }
                    return (idx, url, summary.score.isFinite ? summary.score : .infinity, summary)
                }
                let orderedTrustedMirrors = MPVDeclaredAutoRoutePlan.orderTrustedByScoreAndRegion(
                    trustedMirrors, regionalPreference: .automatic, allowsRegionalPreference: false)
                let trustedSet = Set(orderedTrustedMirrors)
                healthyEstgMirrors = (orderedTrustedMirrors + eligibleMirrors.filter { !trustedSet.contains($0) }).removingDuplicates()
            } else {
                healthyEstgMirrors = eligibleMirrors
            }
        } else {
            healthyEstgMirrors = []
        }
        // Keep all clean declared routes ahead of PCDN/MCDN routes so
        // MPVAudioStartupPrecheck's clean-wave guard never serializes a
        // clean route behind an intervening PCDN/302/os=mcdn candidate.
        return Plan(
            runnableURLs: (healthyEstgMirrors + cleanLeading
                + tier3DemotedClean + tier4UnprovenMCDN + tier5DemotedMCDN).removingDuplicates(),
            knownFailedURLs: knownFailed)
    }

    private static func prioritizeDistinctHosts(_ urls: [URL]) -> [URL] {
        guard urls.count > 1 else { return urls }
        var seenHosts = Set<String>()
        var firstPerHost: [URL] = []
        var duplicates: [URL] = []
        firstPerHost.reserveCapacity(urls.count)
        for url in urls {
            let host = (url.host ?? "").lowercased()
            if !host.isEmpty, seenHosts.insert(host).inserted {
                firstPerHost.append(url)
            } else {
                duplicates.append(url)
            }
        }
        return firstPerHost + duplicates
    }
}

/// Only the observed last-resort audio trap may overlap a single existing
/// fresh-request budget with a native attempt. A missing/slow probe is not a
/// terminal failure and does not authorize compatibility or host exclusion.
nonisolated extension SharedAudioAttemptReceipt {
    func qualifiesEarlySameSpecRefresh(stream: DASHStream?) -> Bool {
        guard isValid, decodedURL == nil, nativeTerminalFailures.isEmpty,
              matchesDeclaredStream(stream) else { return false }
        let clean = Set(admittedURLs.filter { !$0.isPCDNOrMCDNURL })
        let remaining = admittedURLs.subtracting(clean)
        return clean.count >= 2 && !remaining.isEmpty
            && clean.isSubset(of: confirmedRedirectFailures)
            && remaining.isSubset(of: unconfirmedProbeURLs)
            && remaining.isDisjoint(with: exactFailedURLs)
    }
}

/// Selection only after the caller's confirmed same-spec exhaustion and fresh
/// recovery budget. A candidate is one declared representation, never a URL race
/// across differing specifications or a synthesized host.
nonisolated enum MPVAudioCompatibilityPolicy {
    struct SpecKey:Hashable,Sendable {
        let id:Int
        let codecs:String?
        let bandwidth:Int?
        let codecid:Int?
        init?(_ stream:DASHStream) {
            guard let id=stream.id,(stream.bandwidth ?? 0)>0 else{return nil}
            self.id=id;codecs=stream.codecs?.lowercased();bandwidth=stream.bandwidth;codecid=stream.codecid
        }
    }

    static func sameSpec(_ lhs:DASHStream,_ rhs:DASHStream)->Bool {
        guard let id=lhs.id else{return false}
        return rhs.id==id && lhs.codecs?.lowercased()==rhs.codecs?.lowercased()
            && lhs.bandwidth==rhs.bandwidth && lhs.codecid==rhs.codecid
    }
    /// Policy and declaration checks are distinct: an excluded route is not a
    /// failed transport. Fresh same-spec recovery may skip an advertised spec
    /// only when none of its declared URLs is permitted for native DASH audio.
    static func permittedDeclaredURLs(for stream:DASHStream,excludeBiliMCDN:Bool) -> [URL] {
        BiliDeclaredMediaPolicy.candidates(primary:URL(string:stream.baseURL),backups:stream.backupPlayURLs)
            .filter { DASHAudioRecovery.accepts($0) &&
                SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL($0,excludeBiliMCDN:excludeBiliMCDN) }
    }

    static func firstPermittedSameSpecAudio(in streams:[DASHStream],matching selected:DASHStream,
        excludeBiliMCDN:Bool) -> DASHStream? {
        streams.first { sameSpec($0,selected) && !permittedDeclaredURLs(for:$0,excludeBiliMCDN:excludeBiliMCDN).isEmpty }
    }

    static func candidate(in data:PlayURLData,excluding failed:DASHStream,
        scope:PlaybackCDNRouteHealthScope,knownFailedHosts:Set<String>,
        softDemotedHosts:Set<String>=[],preferredVideoHost:String?,
        prefersBackupAudioURL:Bool=false,isCellularNetwork:Bool=false,
        excludeBiliMCDN:Bool=SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN(),
        excludedExactURLs:Set<URL>=[],excludedSpecs:Set<SpecKey>=[],
        requireDisjointFailedAddresses:Bool=false,reportEligibility:((String)->Void)?=nil)->(stream:DASHStream,url:URL)? {
        let previous=Set([URL(string:failed.baseURL)].compactMap{$0}+failed.backupPlayURLs)
        var selected:(stream:DASHStream,url:URL)?
        let ranked=data.dash?.rankedAudioStreams ?? []
        for stream in ranked {
            let declared=Set([URL(string:stream.baseURL)].compactMap{$0}+stream.backupPlayURLs)
            let allowed=Set(permittedDeclaredURLs(for:stream,excludeBiliMCDN:excludeBiliMCDN))
            let key=SpecKey(stream)
            func report(_ reason:String,_ runnable:[URL]=[],_ hostFailed:Int=0) {
                guard let reportEligibility else{return}
                let sameHost=runnable.filter{$0.host?.lowercased()==preferredVideoHost?.lowercased() && preferredVideoHost != nil}.count
                reportEligibility("id=\(stream.id ?? -1) bitrate=\(stream.bandwidth ?? -1) declared=\(declared.count) permitted=\(allowed.count) exactExcluded=\(allowed.intersection(excludedExactURLs).count) hostFailed=\(hostFailed) eligible=\(runnable.count) videoHostMatches=\(sameHost) reason=\(reason)")
            }
            guard let key,!sameSpec(failed,stream),!excludedSpecs.contains(key) else{report("attemptedOrInvalid");continue}
            guard previous.isDisjoint(with:declared),
                  !requireDisjointFailedAddresses || excludedExactURLs.isDisjoint(with:declared)
            else{report("ambiguousPriorURL");continue}
            let plan=MPVDeclaredAudioCandidatePlanner.plan(selectedStream:stream,selectedURL:nil,
                advertised:[stream],isAutomaticSelection:true,scope:scope,knownFailedHosts:knownFailedHosts,
                softDemotedHosts:softDemotedHosts,preferredHealthyVideoHost:preferredVideoHost,
                prefersBackupAudioURL:prefersBackupAudioURL,isCellularNetwork:isCellularNetwork,
                excludeBiliMCDN:excludeBiliMCDN)
            let eligible=plan.runnableURLs.filter{declared.contains($0) && !excludedExactURLs.contains($0)}
            if selected==nil,let url=eligible.first {
                selected=(stream,url)
                if reportEligibility==nil{return selected}
                report("selected",eligible,plan.knownFailedURLs.count)
            }else{report(eligible.isEmpty ? "noEligibleRoute":"lowerRank",eligible,plan.knownFailedURLs.count)}
        }
        if let reportEligibility {
            for stream in data.dash?.audio ?? [] where !ranked.contains(stream) {
                let declared=Set([URL(string:stream.baseURL)].compactMap{$0}+stream.backupPlayURLs)
                reportEligibility("id=\(stream.id ?? -1) bitrate=\(stream.bandwidth ?? -1) declared=\(declared.count) eligible=0 reason=unsupportedCodec")
            }
        }
        return selected
    }

}

/// The existing authenticated PlayURL endpoints, but exactly one distinct
/// request after the observed all-spec, pre-native redirect exhaustion.
nonisolated enum MPVExhaustedAudioLaneRecovery {
    enum Lane:String,Sendable {
        case webWBI, configuredLegacy
        init(configured:PlaybackStreamSourcePreference){self=configured == .app ? .webWBI:.configuredLegacy}
        var source:PlaybackStreamSourcePreference{.web}
        var path:String{self == .webWBI ? "/x/player/wbi/playurl":BiliContentEndpoint.playURLPath}
        var requiresWBI:Bool{self == .webWBI}
    }
    /// Actual authenticated response profile, not a setting nor an assumed
    /// winner. PiliPlus WBI has no platform query; standard web WBI explicitly
    /// requests platform=pc. Unknown/anonymous/merged payloads have no origin.
    enum ResponseProfile:Equatable,Sendable {
        case standardWBI(PlaybackStreamSourcePreference),piliPlusWBI,legacy(PlaybackStreamSourcePreference)
    }
    struct OriginScope:Equatable,Sendable {
        let bvid:String
        let cid:Int
        let accountMID:Int
        let credentialVersion:Int
        let networkGeneration:UInt64
        let configured:PlaybackStreamSourcePreference
        init?(bvid:String,cid:Int,accountMID:Int?,credentialVersion:Int,networkGeneration:UInt64,
            configured:PlaybackStreamSourcePreference,authenticated:Bool) {
            guard authenticated,let accountMID,accountMID>0,!bvid.isEmpty,cid>0 else{return nil}
            self.bvid=bvid;self.cid=cid;self.accountMID=accountMID;self.credentialVersion=credentialVersion
            self.networkGeneration=networkGeneration;self.configured=configured
        }
    }
    struct ForegroundTransportOwnerProof: Sendable, Equatable {
        let ownerID: UUID
        /// Lower read flight's actual owner operation start, not socket TTFB.
        let startedAt: UInt64
    }
    struct ResponseOrigin:Sendable,Equatable {
        let scope:OriginScope
        let profile:ResponseProfile
        let requestStartedAt:UInt64
        // A coalesced read can join an older actual transport, so the caller's
        // timestamp alone never proves a fresh independently issued response.
        var transportUncoalesced:Bool=false
        // Minted by a successful HTTP owner operation only; a joining caller,
        // stale/cache response or an unrelated foreground owner cannot restamp it.
        var foregroundTransportOwner: ForegroundTransportOwnerProof? = nil
    }
    /// The original lane may have been PiliPlus (distinct query profile), but
    /// the actual fresh response must prove configured standard WBI. The
    /// requested alternate cannot equal a prior successful profile.
    static func provenDistinctLane(scope:OriginScope,initial:ResponseOrigin?,fresh:ResponseOrigin?,
        freshNotBefore:UInt64)->Lane? {
        guard let initial,let fresh,initial.scope==scope,fresh.scope==scope,
              fresh.transportUncoalesced,fresh.requestStartedAt>=freshNotBefore,
              fresh.profile == .standardWBI(scope.configured) else{return nil}
        let alternate=Lane(configured:scope.configured)
        let profile:ResponseProfile=alternate.requiresWBI ? .standardWBI(alternate.source):.legacy(alternate.source)
        guard initial.profile != profile,fresh.profile != profile else{return nil}
        return alternate
    }
    struct Reservation:Sendable {
        let originScope:OriginScope
        let lane:Lane
        let configuredSource:PlaybackStreamSourcePreference
        let preferredAudio:MPVAudioCompatibilityPolicy.SpecKey
        let failedURLs:Set<URL>
    }
    struct Selection:Sendable {
        let data:PlayURLData
        let audio:DASHStream
        let firstAudioURL:URL
    }
    static func sameVideoSpec(_ a:DASHStream,_ b:DASHStream)->Bool {
        a.id != nil && a.id==b.id && a.videoCodecFamily != .unknown && a.videoCodecFamily==b.videoCodecFamily
            && (a.width ?? 0)>0 && (a.height ?? 0)>0 && (a.bandwidth ?? 0)>0
            && DASHStream.numericFrameRate(from:a.frameRate).map{$0>0}==true
            && a.codecs?.lowercased()==b.codecs?.lowercased() && a.codecid==b.codecid
            && a.width==b.width && a.height==b.height && a.frameRate==b.frameRate
            && a.bandwidth==b.bandwidth && a.mimeType?.lowercased()==b.mimeType?.lowercased()
    }
    /// Only the returned independent manifest is eligible. Narrow its actual
    /// declared addresses locally; the native planner cannot re-admit old URLs
    /// through other audio specs, stale cache, or an advertised backup.
    static func selection(data:PlayURLData,previous:PlayVariant,reservation:Reservation,
        scope:PlaybackCDNRouteHealthScope,knownFailedHosts:Set<String>,softDemotedHosts:Set<String>,
        preferredVideoHost:String?,prefersBackupAudioURL:Bool,isCellularNetwork:Bool,
        network:SharedDeclaredPlaybackNetworkSelection)->Selection? {
        guard network.isAutomatic,let old=previous.videoStream,let dash=data.dash else{return nil}
        let video=(dash.video ?? []).compactMap { stream->DASHStream? in
            guard sameVideoSpec(stream,old),stream.isHardwareDecodingCompatibleVideo else{return nil}
            let urls=BiliDeclaredMediaPolicy.candidates(primary:URL(string:stream.baseURL),backups:stream.backupPlayURLs)
                .filter{BiliDeclaredMediaPolicy.acceptsRelay($0) && network.permitsDeclaredMediaURL($0)
                    && !SharedDeclaredPlaybackNetworkSelection.isBiliMCDNURL($0)}
            return stream.restrictingDeclaredURLs(to:urls)
        }
        guard !video.isEmpty else{return nil}
        let ranked=dash.rankedAudioStreams
        let requested=ranked.filter{MPVAudioCompatibilityPolicy.SpecKey($0)==reservation.preferredAudio}
        let alternatives=ranked.filter{MPVAudioCompatibilityPolicy.SpecKey($0) != reservation.preferredAudio}
        for stream in requested+alternatives {
            guard MPVAudioCompatibilityPolicy.SpecKey(stream) != nil else{continue}
            let plan=MPVDeclaredAudioCandidatePlanner.plan(selectedStream:stream,selectedURL:nil,advertised:[stream],
                isAutomaticSelection:true,scope:scope,knownFailedHosts:knownFailedHosts,softDemotedHosts:softDemotedHosts,
                preferredHealthyVideoHost:preferredVideoHost,prefersBackupAudioURL:prefersBackupAudioURL,
                isCellularNetwork:isCellularNetwork,excludeBiliMCDN:network.excludeBiliMCDN)
            let urls=plan.runnableURLs.filter{!reservation.failedURLs.contains($0) && !SharedDeclaredPlaybackNetworkSelection.isBiliMCDNURL($0)
                && BiliDeclaredMediaPolicy.acceptsRelay($0) && network.permitsDeclaredMediaURL($0)}
            guard let first=urls.first,let audio=stream.restrictingDeclaredURLs(to:urls) else{continue}
            let narrowed=PlayURLData(code:data.code,message:data.message,durl:nil,
                dash:.init(duration:dash.duration,video:video,audio:[audio]),quality:data.quality,
                acceptQuality:data.acceptQuality,acceptDescription:data.acceptDescription,supportFormats:data.supportFormats,
                lastPlayTime:data.lastPlayTime,lastPlayCID:data.lastPlayCID)
            return .init(data:narrowed,audio:audio,firstAudioURL:first)
        }
        return nil
    }
    static func preservesVideo(_ next:PlayVariant,previous:PlayVariant)->Bool {
        guard let new=next.videoStream,let old=previous.videoStream else{return false}
        return next.isPlayable && next.quality==previous.quality && next.dynamicRange==previous.dynamicRange
            && sameVideoSpec(new,old)
    }
}

/// Per-existing-owner monotonic sequence, not another refresh or retry manager.
/// The first compatibility policy is unchanged; a second requires only the
/// exact observed pre-native redirect trap and never revisits a spec/address.
nonisolated struct MPVAudioCompatibilityHistory:Sendable {
    private(set) var attempts=0
    private(set) var visitedSpecs=Set<MPVAudioCompatibilityPolicy.SpecKey>()
    private(set) var failedURLs=Set<URL>()
    private var currentSpec:MPVAudioCompatibilityPolicy.SpecKey?
    private var initialRedirectSpec:MPVAudioCompatibilityPolicy.SpecKey?
    private var initialRedirectFailures=Set<URL>()
    private var initialLaneOrigin:MPVExhaustedAudioLaneRecovery.ResponseOrigin?
    private var freshRequestNotBefore:UInt64?
    private var priorCompatibilityWasRedirectOnly=true
    private(set) var alternateLaneSpent=false

    mutating func noteInitialRefreshExhaustion(failed:DASHStream,receipt:SharedAudioAttemptReceipt,
        origin:MPVExhaustedAudioLaneRecovery.ResponseOrigin?=nil,
        freshNotBefore:UInt64=DispatchTime.now().uptimeNanoseconds) {
        guard attempts==0,initialRedirectSpec==nil,receipt.authorizesSecondCompatibleAudio(for:failed),
              let spec=MPVAudioCompatibilityPolicy.SpecKey(failed) else{return}
        initialRedirectSpec=spec;initialRedirectFailures=receipt.exactFailedURLs
        initialLaneOrigin=origin;freshRequestNotBefore=freshNotBefore
    }

    mutating func reserveAlternateLane(failed:DASHStream,receipt:SharedAudioAttemptReceipt,
        originScope:MPVExhaustedAudioLaneRecovery.OriginScope,
        freshOrigin:MPVExhaustedAudioLaneRecovery.ResponseOrigin?,advertised:[DASHStream],excludeBiliMCDN:Bool)
        ->MPVExhaustedAudioLaneRecovery.Reservation? {
        // This extra lane is confined to the observed complete three-spec
        // trap. A fourth untried eligible spec is not proof of all-exhaustion.
        let permitted=advertised.filter{$0.isHardwareDecodingCompatibleAudio &&
            !MPVAudioCompatibilityPolicy.permittedDeclaredURLs(for:$0,excludeBiliMCDN:excludeBiliMCDN).isEmpty}
        let specs=Set(permitted.compactMap{MPVAudioCompatibilityPolicy.SpecKey($0)})
        guard !specs.isEmpty,permitted.allSatisfy({MPVAudioCompatibilityPolicy.SpecKey($0) != nil}),
              specs.isSubset(of:visitedSpecs),let currentSpec,specs.contains(currentSpec),
              !alternateLaneSpent,attempts==2,priorCompatibilityWasRedirectOnly,
              let original=initialRedirectSpec,visitedSpecs.contains(original),visitedSpecs.count==3,
              currentSpec==MPVAudioCompatibilityPolicy.SpecKey(failed),receipt.authorizesSecondCompatibleAudio(for:failed),
              let freshRequestNotBefore,
              let lane=MPVExhaustedAudioLaneRecovery.provenDistinctLane(scope:originScope,initial:initialLaneOrigin,
                fresh:freshOrigin,freshNotBefore:freshRequestNotBefore)
        else{return nil}
        alternateLaneSpent=true
        return .init(originScope:originScope,lane:lane,configuredSource:originScope.configured,preferredAudio:original,
            failedURLs:initialRedirectFailures.union(failedURLs).union(receipt.exactFailedURLs))
    }

    func mayConsider(failed:DASHStream,receipt:SharedAudioAttemptReceipt)->Bool {
        guard let key=MPVAudioCompatibilityPolicy.SpecKey(failed),attempts<2,receipt.authorizesCompatibleAudio(for:failed) else{return false}
        return attempts==0 || (currentSpec==key && receipt.authorizesSecondCompatibleAudio(for:failed))
    }
    func mayCommit(failed:DASHStream,replacement:DASHStream,receipt:SharedAudioAttemptReceipt)->Bool {
        guard mayConsider(failed:failed,receipt:receipt),
              let old=MPVAudioCompatibilityPolicy.SpecKey(failed),
              let new=MPVAudioCompatibilityPolicy.SpecKey(replacement),old != new,!visitedSpecs.contains(new) else{return false}
        if attempts>0 {
            let declared=Set([URL(string:replacement.baseURL)].compactMap{$0}+replacement.backupPlayURLs)
            guard failedURLs.union(receipt.exactFailedURLs).isDisjoint(with:declared) else{return false}
        }
        return true
    }
    mutating func commit(failed:DASHStream,replacement:DASHStream,receipt:SharedAudioAttemptReceipt)->Bool {
        guard mayCommit(failed:failed,replacement:replacement,receipt:receipt),
              let old=MPVAudioCompatibilityPolicy.SpecKey(failed),let new=MPVAudioCompatibilityPolicy.SpecKey(replacement) else{return false}
        priorCompatibilityWasRedirectOnly=priorCompatibilityWasRedirectOnly && receipt.authorizesSecondCompatibleAudio(for:failed)
        visitedSpecs.formUnion([old,new]);failedURLs.formUnion(receipt.exactFailedURLs);currentSpec=new;attempts+=1
        return true
    }
}

extension String {
    fileprivate nonisolated var isDisallowed302OrBadMirrorHost: Bool {
        if self == "upos-sz-mirror14b.bilivideo.com" { return true }
        if contains("302ppio") || contains("302kodo") { return true }
        let firstLabel = split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        return firstLabel.contains("302")
    }
}

extension URL {
    fileprivate nonisolated var isUPGCXCodeURL: Bool { path.contains("/upgcxcode/") }
    fileprivate nonisolated var isAkamaiHost: Bool {
        host?.isSignedAkamaiHost == true
    }
    fileprivate nonisolated var isCleanBiliMirrorURL: Bool { isBiliMirrorURL && !hasMCDNQuery }
    fileprivate nonisolated var isIPorMCDNHost: Bool {
        guard let host = host?.lowercased() else { return false }
        return host.contains(".mcdn.bilivideo.") || Self.isIPv4LiteralHost(host)
    }
    fileprivate nonisolated var isBadMirrorOr302Host: Bool {
        guard let rawHost = host?.lowercased(), !rawHost.isEmpty else { return false }
        let normalizedHost = rawHost.hasSuffix(".") ? String(rawHost.dropLast()) : rawHost
        guard normalizedHost.hasSuffix(".bilivideo.com") || normalizedHost.hasSuffix(".bilivideo.cn") else {
            return false
        }
        return normalizedHost.isDisallowed302OrBadMirrorHost
    }
    fileprivate nonisolated var isMCDNHost: Bool {
        guard let host = host?.lowercased() else { return false }
        return isIPorMCDNHost
            || host.hasSuffix(".edge.mountaintoys.cn")
            || host.hasSuffix(".nexusedgeio.com")
            || host.hasSuffix(".ahdohpiechei.com")
            || isBadMirrorOr302Host
    }
    nonisolated var isPCDNOrMCDNURL: Bool { isMCDNResourceURL || isMCDNHost || hasMCDNQuery || isSZBDYDURL }
    fileprivate nonisolated var isBiliMirrorURL: Bool {
        guard isUPGCXCodeURL, let host = host?.lowercased(), host.isKnownBiliMediaCDNHost, !isBadMirrorOr302Host else {
            return false
        }
        return host.hasPrefix("upos-") || host.hasPrefix("upos-tf-") || host.hasPrefix("proxy-tf-")
    }
    fileprivate nonisolated var isMCDNResourceURL: Bool {
        isIPorMCDNHost && Self.isMCDNResourcePath(path)
    }
    fileprivate nonisolated var isSZBDYDURL: Bool { host?.localizedCaseInsensitiveContains("szbdyd.com") == true }
    fileprivate nonisolated var hasMCDNQuery: Bool {
        guard let rawQuery = query, !rawQuery.isEmpty else { return false }
        var cursor = rawQuery.startIndex
        while cursor < rawQuery.endIndex {
            let nextAmp = rawQuery[cursor...].firstIndex(of: "&") ?? rawQuery.endIndex
            let pair = rawQuery[cursor..<nextAmp]
            if let eq = pair.firstIndex(of: "=") {
                let name = pair[..<eq]
                let value = pair[pair.index(after: eq)...]
                if Self.asciiCaseInsensitiveEquals(name, "os") && Self.asciiCaseInsensitiveEquals(value, "mcdn") {
                    return true
                }
            }
            cursor = nextAmp < rawQuery.endIndex ? rawQuery.index(after: nextAmp) : rawQuery.endIndex
        }
        return false
    }
    @inline(__always) private nonisolated static func asciiCaseInsensitiveEquals(
        _ substring: Substring, _ lowercaseASCII: StaticString
    ) -> Bool {
        let targetCount = lowercaseASCII.utf8CodeUnitCount
        guard substring.utf8.count == targetCount else { return false }
        return lowercaseASCII.withUTF8Buffer { target in
            var index = 0
            for byte in substring.utf8 {
                let lowered = (byte >= 0x41 && byte <= 0x5A) ? (byte | 0x20) : byte
                if lowered != target[index] { return false }
                index += 1
            }
            return true
        }
    }
    private nonisolated static func queryValueCaseInsensitive(_ name: StaticString, in query: String) -> Substring? {
        var cursor = query.startIndex
        while cursor < query.endIndex {
            let nextAmp = query[cursor...].firstIndex(of: "&") ?? query.endIndex
            let pair = query[cursor..<nextAmp]
            if let eq = pair.firstIndex(of: "=") {
                if asciiCaseInsensitiveEquals(pair[..<eq], name) {
                    return pair[pair.index(after: eq)...]
                }
            }
            cursor = nextAmp < query.endIndex ? query.index(after: nextAmp) : query.endIndex
        }
        return nil
    }
    nonisolated static func isIPv4LiteralHost(_ host: String) -> Bool {
        let utf8 = host.utf8
        let count = utf8.count
        guard count >= 7, count <= 15 else { return false }
        var parts = 0
        var digitsInPart = 0
        for byte in utf8 {
            if byte == 0x2E { // '.'
                guard digitsInPart >= 1, digitsInPart <= 3 else { return false }
                parts += 1
                digitsInPart = 0
            } else if byte >= 0x30 && byte <= 0x39 {
                digitsInPart += 1
                if digitsInPart > 3 { return false }
            } else {
                return false
            }
        }
        return parts == 3 && digitsInPart >= 1 && digitsInPart <= 3
    }
    nonisolated static func isMCDNResourcePath(_ path: String) -> Bool {
        let utf8 = path.utf8
        guard utf8.count >= 12 else { return false }
        var index = utf8.startIndex
        guard utf8[index] == 0x2F else { return false } // '/'
        utf8.formIndex(after: &index)
        guard utf8[index] == 0x76 else { return false } // 'v'
        utf8.formIndex(after: &index)
        var digitCount = 0
        while index < utf8.endIndex, utf8[index] >= 0x30, utf8[index] <= 0x39 {
            digitCount += 1
            utf8.formIndex(after: &index)
        }
        guard digitCount > 0 else { return false }
        let suffix: StaticString = "/resource"
        return suffix.withUTF8Buffer { expected in
            for expectedByte in expected {
                guard index < utf8.endIndex, utf8[index] == expectedByte else { return false }
                utf8.formIndex(after: &index)
            }
            return true
        }
    }
    fileprivate nonisolated var proxiedTFURL: URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "proxy-tf-all-ws.bilivideo.com"
        components.queryItems = [URLQueryItem(name: "url", value: absoluteString)]
        return components.url
    }
    fileprivate nonisolated static func isCleanHostToken(_ host: String) -> Bool {
        guard !host.isEmpty else { return false }
        for byte in host.utf8 {
            let ok = (byte >= 0x30 && byte <= 0x39)
                || (byte >= 0x41 && byte <= 0x5A)
                || (byte >= 0x61 && byte <= 0x7A)
                || byte == 0x2D || byte == 0x2E // '-' '.'
            if !ok { return false }
        }
        return true
    }
    fileprivate nonisolated func rewritingHost(_ host: String) -> URL? {
        guard !isAkamaiHost, !host.isSignedAkamaiHost else { return nil }
        if Self.isCleanHostToken(host) {
            let raw = absoluteString
            if let schemeSep = raw.range(of: "://") {
                let rawScheme = raw[..<schemeSep.lowerBound]
                let isHTTP = Self.asciiCaseInsensitiveEquals(rawScheme, "http")
                    || Self.asciiCaseInsensitiveEquals(rawScheme, "https")
                let authorityStart = schemeSep.upperBound
                let authorityEnd = raw[authorityStart...].firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" })
                    ?? raw.endIndex
                let existingAuthority = raw[authorityStart..<authorityEnd]
                if isHTTP, !existingAuthority.isEmpty, !existingAuthority.utf8.contains(0x40) {
                    var rebuilt = String()
                    rebuilt.reserveCapacity(8 + host.utf8.count + raw[authorityEnd...].utf8.count)
                    rebuilt.append("https://")
                    rebuilt.append(host)
                    rebuilt.append(contentsOf: raw[authorityEnd...])
                    if let url = URL(string: rebuilt) { return url }
                }
            }
        }
        guard var components = URLComponents(url: self, resolvingAgainstBaseURL: false) else { return nil }
        if let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            components.scheme = "https"
            components.port = nil
            components.user = nil
            components.password = nil
        }
        components.host = host
        return components.url
    }
    fileprivate nonisolated func rewritingSZBDYDURL(fallbackHost: String) -> URL? {
        let raw = absoluteString
        let rawQuery = query
        let fastSourceHost = rawQuery.flatMap { Self.queryValueCaseInsensitive("xy_usource", in: $0) }
        let canUseFastSourceHost =
            fastSourceHost.map { !$0.utf8.contains(where: { $0 == 0x25 || $0 == 0x2B }) } ?? true
        if canUseFastSourceHost, let schemeSep = raw.range(of: "://") {
            let authorityStart = schemeSep.upperBound
            let authorityEnd = raw[authorityStart...].firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" })
                ?? raw.endIndex
            let existingAuthority = raw[authorityStart..<authorityEnd]
            let resolvedHost =
                (fastSourceHost.map(String.init).flatMap { $0.isEmpty ? nil : $0 }) ?? fallbackHost
            guard !resolvedHost.isSignedAkamaiHost else { return nil }
            if !existingAuthority.utf8.contains(0x40), Self.isCleanHostToken(resolvedHost) {
                var rebuilt = String()
                rebuilt.reserveCapacity(12 + resolvedHost.utf8.count + raw[authorityEnd...].utf8.count)
                rebuilt.append("https://")
                rebuilt.append(resolvedHost)
                rebuilt.append(":443")
                rebuilt.append(contentsOf: raw[authorityEnd...])
                if let url = URL(string: rebuilt) { return url }
            }
        }
        guard var components = URLComponents(url: self, resolvingAgainstBaseURL: false) else { return nil }
        let sourceHost = components.queryItems?.first {
            $0.name.localizedCaseInsensitiveCompare("xy_usource") == .orderedSame
        }?.value
        components.scheme = "https"
        components.host = sourceHost?.isEmpty == false ? sourceHost : fallbackHost
        guard components.host?.isSignedAkamaiHost != true else { return nil }
        components.port = 443
        return components.url
    }
}

extension String {
    fileprivate nonisolated var isSignedAkamaiHost: Bool {
        PlaybackCDNPreference.akamaiSignedHosts.contains(lowercased())
    }
    fileprivate nonisolated var isKnownBiliMediaCDNHost: Bool {
        contains(".bilivideo.") || contains(".acgvideo.") || isSignedAkamaiHost
            || hasSuffix(".edge.mountaintoys.cn")
    }
}

nonisolated final class PlaybackURLPreferenceStore: @unchecked Sendable {
    static let shared = PlaybackURLPreferenceStore()
    private let lock = NSLock()
    private let ttl: TimeInterval = 24 * 60 * 60
    private let maxScoreCount = 256
    private let storeURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("PlaybackURLPreferenceScores.json")
    private var scores: [String: HostScore] = [:]
    private var hasLoadedStore = false
    private var persistTask: Task<Void, Never>?
    private var persistDirty = false
    private init() {}
    func orderedURLs(_ urls: [URL]) -> [URL] {
        let urls = urls.removingDuplicates()
        guard urls.count > 1 else { return urls }
        loadStoreIfNeeded()
        let (scoredURLs, shouldDemotePrimary) = lock.withLock {
            let scored = urls.enumerated().map { index, url -> (index: Int, url: URL, score: Double?) in
                guard let host = url.host, let score = scores[scoreKey(for: host)], score.isUsefulForAutomaticOrdering
                else { return (index, url, nil) }
                return (index, url, score.rankScore)
            }
            let demote = urls.first?.host.flatMap { scores[scoreKey(for: $0)] }?.shouldDemoteInAutomaticOrdering == true
            return (scored, demote)
        }
        guard scoredURLs.filter({ $0.score != nil }).count >= 2 || shouldDemotePrimary else { return urls }
        return scoredURLs.sorted { lhs, rhs in
            switch (lhs.score, rhs.score) {
            case (let left?, let right?): return abs(left - right) > 60 ? left < right : lhs.index < rhs.index
            case (.some, .none): return !(lhs.index == 0 && shouldDemotePrimary) && lhs.index < rhs.index
            case (.none, .some): return (rhs.index == 0 && shouldDemotePrimary) || lhs.index < rhs.index
            case (.none, .none): return lhs.index < rhs.index
            }
        }.map(\.url)
    }
    func record(url: URL, elapsedMilliseconds: Double, bytes: Int64, succeeded: Bool,
        networkClass: PlaybackEnvironment.NetworkClass = PlaybackEnvironment.current.networkClass) {
        guard let host = url.host else { return }
        mutateScore(host: host, networkClass: networkClass) { score in
            score.record(elapsedMilliseconds: elapsedMilliseconds, bytes: bytes, succeeded: succeeded, date: Date())
        }
    }
    func rankedSnapshots(limit: Int = 8, currentNetworkOnly: Bool = true) -> [PlaybackURLPreferenceSnapshot] {
        loadStoreIfNeeded()
        let currentNetworkKey = PlaybackEnvironment.current.networkClass.rawValue
        let snapshots = lock.withLock { () -> [PlaybackURLPreferenceSnapshot] in
            trimExpiredLocked()
            return scores.compactMap { key, score in
                guard let snapshot = snapshot(for: key, score: score),
                    !currentNetworkOnly || snapshot.networkKey == currentNetworkKey
                else { return nil }
                return snapshot
            }
        }
        return Array(
            snapshots.sorted { lhs, rhs in
                if abs(lhs.rankScore - rhs.rankScore) > 0.01 { return lhs.rankScore < rhs.rankScore }
                if lhs.failureRatePercent != rhs.failureRatePercent {
                    return lhs.failureRatePercent < rhs.failureRatePercent
                }
                return lhs.lastUpdatedAt > rhs.lastUpdatedAt
            }.prefix(max(limit, 0)))
    }
    func snapshot(forHost host: String) -> PlaybackURLPreferenceSnapshot? {
        loadStoreIfNeeded()
        let key = scoreKey(for: host)
        return lock.withLock { scores[key].flatMap { snapshot(for: key, score: $0) } }
    }
    private func mutateScore(host: String, networkClass: PlaybackEnvironment.NetworkClass,
        update: (inout HostScore) -> Void) {
        loadStoreIfNeeded()
        lock.withLock {
            let key = "\(networkClass.rawValue)|\(host.lowercased())"
            var score = scores[key] ?? HostScore()
            update(&score)
            scores[key] = score
            trimExpiredLocked()
            trimIfNeededLocked()
            persistDirty = true
        }
        schedulePersist()
    }
    private func scoreKey(for host: String) -> String {
        "\(PlaybackEnvironment.current.networkClass.rawValue)|\(host.lowercased())"
    }
    private func snapshot(for key: String, score: HostScore) -> PlaybackURLPreferenceSnapshot? {
        let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        let titles = ["wifi": "Wi-Fi", "cellular": "蜂窝网络", "constrained": "受限网络", "unknown": "未知网络"]
        return PlaybackURLPreferenceSnapshot(
            id: key, host: parts[1], networkKey: parts[0], networkTitle: titles[parts[0]] ?? parts[0],
            averageMilliseconds: Int(score.averageMilliseconds.rounded()),
            averageKilobytesPerSecond: Int(score.averageKilobytesPerSecond.rounded()), successCount: score.successCount,
            failureCount: score.failureCount, lastUpdatedAt: score.date, rankScore: score.rankScore)
    }
    private func loadStoreIfNeeded() {
        let shouldLoad = lock.withLock {
            guard !hasLoadedStore else { return false }
            hasLoadedStore = true
            return true
        }
        guard shouldLoad else { return }
        let persisted = (try? Data(contentsOf: storeURL))
            .flatMap { try? JSONDecoder.bili.decode([String: HostScore].self, from: $0) } ?? [:]
        lock.withLock {
            for (key, value) in persisted where scores[key] == nil {
                scores[key] = value
            }
            trimExpiredLocked()
            trimIfNeededLocked()
        }
    }
    private func schedulePersist() {
        guard lock.withLock({ persistTask == nil }) else { return }
        let store = self
        let storeURL = storeURL
        let task = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 700_000_000)
            let snapshot = store.lock.withLock { () -> [String: HostScore] in
                store.persistDirty = false
                return store.scores
            }
            try? FileManager.default.createDirectory(
                at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder.bili.encode(snapshot).write(to: storeURL, options: .atomic)
            let reschedule = store.lock.withLock { () -> Bool in
                store.persistTask = nil
                return store.persistDirty
            }
            if reschedule { store.schedulePersist() }
        }
        lock.withLock { persistTask = task }
    }
    private func trimExpiredLocked() {
        let expiry = Date().addingTimeInterval(-ttl)
        scores = scores.filter { $0.value.date >= expiry }
    }
    private func trimIfNeededLocked() {
        guard scores.count > maxScoreCount else { return }
        let keptKeys = Set(scores.sorted { $0.value.date > $1.value.date }.prefix(maxScoreCount).map(\.key))
        scores = scores.filter { keptKeys.contains($0.key) }
    }
    private struct HostScore: Codable, Sendable {
        var averageMilliseconds: Double = 900
        var averageKilobytesPerSecond: Double = 0
        var successCount: Int = 0
        var failureCount: Int = 0
        var date: Date = .distantPast
        var attemptCount: Int { successCount + failureCount }
        var failureRate: Double { attemptCount > 0 ? Double(failureCount) / Double(attemptCount) : 0 }
        var isUsefulForAutomaticOrdering: Bool { attemptCount >= 2 || failureCount > 0 }
        var shouldDemoteInAutomaticOrdering: Bool {
            attemptCount >= 2 && (failureRate >= 0.45 || (failureCount >= 2 && successCount == 0))
        }
        var rankScore: Double {
            let failureRate = Double(failureCount) / Double(max(attemptCount, 1))
            let throughputBonus = min(averageKilobytesPerSecond / 256.0, 300)
            return averageMilliseconds + failureRate * 1_200 + Double(min(failureCount, 8)) * 85 - throughputBonus
        }
        mutating func record(elapsedMilliseconds: Double, bytes: Int64, succeeded: Bool, date: Date) {
            let boundedElapsed = min(max(elapsedMilliseconds, 10), 8_000)
            let alpha = attemptCount == 0 ? 1.0 : 0.28
            averageMilliseconds = averageMilliseconds * (1 - alpha) + boundedElapsed * alpha
            if succeeded {
                successCount += 1
                if bytes > 0, boundedElapsed > 0 {
                    let kbps = (Double(bytes) / 1024.0) / max(boundedElapsed / 1000.0, 0.001)
                    let throughputAlpha = averageKilobytesPerSecond <= 0 ? 1.0 : 0.24
                    averageKilobytesPerSecond =
                        averageKilobytesPerSecond * (1 - throughputAlpha) + kbps * throughputAlpha
                }
            } else { failureCount += 1 }
            if attemptCount > 80 {
                successCount = max(successCount / 2, succeeded ? 1 : 0)
                failureCount /= 2
            }
            self.date = date
        }
    }
}
