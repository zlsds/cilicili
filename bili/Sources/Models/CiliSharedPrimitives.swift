import Foundation
import CryptoKit
import Security

enum BiliVideoQuality {
    nonisolated static let supportedQualities = [129, 127, 126, 125, 120, 116, 112, 80, 74, 64, 32, 16, 6]
    nonisolated private static let labels: [Int: (full: String, compact: String)] = [
        129: ("HDR Vivid", "HDR Vivid"), 127: ("8K", "8K"), 126: ("杜比视界", "杜比视界"), 125: ("真彩 HDR", "HDR"),
        120: ("4K", "4K"), 116: ("1080P 高帧率", "1080P60"), 112: ("1080P 高码率", "1080P+"), 80: ("1080P", "1080P"),
        74: ("720P 高帧率", "720P60"), 64: ("720P", "720P"), 32: ("480P", "480P"), 16: ("360P", "360P"),
        6: ("240P", "240P")]
    nonisolated static func title(for quality: Int?) -> String {
        guard let quality else { return "自动（快速开播）" }
        return labels[quality]?.full ?? "清晰度 \(quality)"
    }
    nonisolated static func compactTitle(for quality: Int, fallback: String) -> String {
        labels[quality]?.compact ?? (fallback.isEmpty ? "清晰度 \(quality)" : fallback)
    }
}

enum BiliVideoDynamicRange: String, Hashable, Sendable {
    case sdr, hdr10, hlg, dolbyVision
    nonisolated var isHDR: Bool { self != .sdr }
    nonisolated var hlsVideoRangeAttribute: String? {
        switch self {
        case .sdr, .hdr10: nil
        case .dolbyVision: "PQ"
        case .hlg: "HLG"
        }
    }
}

nonisolated struct BiliResponse<T: Decodable>: Decodable {
    let code: Int
    let message, msg: String?
    let data, result: T?
    nonisolated var payload: T? { data ?? result }
    nonisolated var displayMessage: String? { message ?? msg }
}

extension BiliResponse: Sendable where T: Sendable {}

nonisolated struct BiliPage<T: Decodable>: Decodable {
    let list, item, result: [T]?
}

extension BiliPage: Sendable where T: Sendable {}

nonisolated enum BiliAPIError: LocalizedError, Sendable {
    case invalidURL, emptyData, missingPayload, missingSESSDATA, missingCSRF, emptyPlayURL
    case api(code: Int, message: String?)
    case unsupportedHardwarePlayback(String)
    var errorDescription: String? {
        switch self {
        case .invalidURL: return "Invalid URL"
        case .emptyData: return "Empty response"
        case .api(let code, let message): return "API \(code): \(message ?? "Unknown error")"
        case .missingPayload: return "Missing response data"
        case .missingSESSDATA: return "Login cookie not found"
        case .missingCSRF: return "登录 Cookie 中缺少 bili_jct，无法提交互动操作"
        case .emptyPlayURL: return "播放接口没有返回清晰度或播放地址"
        case .unsupportedHardwarePlayback(let detail): return detail.isEmpty ? "播放接口没有返回可硬解的 HEVC/AAC 播放地址" : detail
        }
    }
}

nonisolated protocol BiliCacheableAPIResponse {
    var code: Int { get }
    var shouldCacheResponseData: Bool { get }
}
nonisolated protocol BiliUnwrappableAPIResponse { var hasUnwrappablePayload: Bool { get } }

nonisolated extension BiliResponse: BiliCacheableAPIResponse, BiliUnwrappableAPIResponse {
    var shouldCacheResponseData: Bool { code == 0 }
    var hasUnwrappablePayload: Bool { code == 0 && payload != nil }
    func checkCode() throws {
        guard code == 0 else { throw BiliAPIError.api(code: code, message: displayMessage) }
    }
    func unwrap() throws -> T {
        try checkCode()
        guard let payload else { throw BiliAPIError.missingPayload }
        return payload
    }
}

extension JSONDecoder {
    nonisolated static var bili: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .useDefaultKeys
        return decoder
    }
}

extension JSONEncoder {
    nonisolated static var bili: JSONEncoder { JSONEncoder() }
}

nonisolated struct WBIKeys: Codable, Sendable {
    let imgKey, subKey: String
}

nonisolated enum WBISigner {
    private static let shanghaiTimeZone = TimeZone(identifier: "Asia/Shanghai") ?? TimeZone(secondsFromGMT: 8 * 3600)!
    static let maxCacheAgeSeconds: TimeInterval = 12 * 60 * 60
    static func isKeyFresh(storedAt: Date, now: Date = Date()) -> Bool {
        let elapsed = now.timeIntervalSince(storedAt)
        guard elapsed >= -60, elapsed < maxCacheAgeSeconds else { return false }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = shanghaiTimeZone
        return calendar.isDate(storedAt, inSameDayAs: now)
    }
    private static let mixinKeyEncTab: [Int] = [46, 47, 18, 2, 53, 8, 23, 32, 15, 50, 10, 31, 58, 3, 45, 35, 27, 43, 5,
        49, 33, 9, 42, 19, 29, 28, 14, 39, 12, 38, 41, 13, 37, 48, 7, 16, 24, 55, 40, 61, 26, 17, 0, 1, 60, 51, 30, 4,
        22, 25, 54, 21, 56, 59, 6, 63, 57, 62, 11, 36, 20, 34, 44, 52]
    private static let allowed = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~")
    static func sign(_ params: [String: String], keys: WBIKeys, timestamp: Int = Int(Date().timeIntervalSince1970))
        -> [String: String] {
        let mixinKey = makeMixinKey(imgKey: keys.imgKey, subKey: keys.subKey)
        var all = params
        all["wts"] = String(timestamp)
        let query = all.keys.sorted().map { key in
            let rawValue = all[key] ?? ""
            let sanitized = sanitizeWBIValue(rawValue)
            let encoded = sanitized.addingPercentEncoding(withAllowedCharacters: allowed) ?? sanitized
            return "\(key)=\(encoded)"
        }.joined(separator: "&")
        all["w_rid"] = BiliSharedCrypto.md5Hex(query + mixinKey)
        return all
    }
    static func sanitizeWBIValue(_ value: String) -> String {
        let utf8 = value.utf8
        guard utf8.contains(where: { $0 == 0x21 || $0 == 0x27 || $0 == 0x28 || $0 == 0x29 || $0 == 0x2A }) else {
            return value
        }
        var filtered = String.UnicodeScalarView()
        filtered.reserveCapacity(value.unicodeScalars.count)
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x21, 0x27, 0x28, 0x29, 0x2A: continue
            default: filtered.append(scalar)
            }
        }
        return String(filtered)
    }
    private static func makeMixinKey(imgKey: String, subKey: String) -> String {
        let combined = Array((imgKey + subKey).utf8)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(32)
        for index in mixinKeyEncTab.prefix(32) where combined.indices.contains(index) {
            bytes.append(combined[index])
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

nonisolated enum BiliFastHexEncoder {
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)
    static func sha256LowercaseHex(_ string: String, prefixBytes: Int = 32) -> String {
        let digest: SHA256Digest
        if let contiguous = string.utf8.withContiguousStorageIfAvailable({ buf -> SHA256Digest in
            SHA256.hash(data: UnsafeRawBufferPointer(buf))
        }) {
            digest = contiguous
        } else {
            var copy = string
            copy.makeContiguousUTF8()
            digest = copy.utf8.withContiguousStorageIfAvailable { buf in
                SHA256.hash(data: UnsafeRawBufferPointer(buf))
            } ?? SHA256.hash(data: Data(string.utf8))
        }
        return lowercaseHex(digest, prefixBytes: prefixBytes)
    }
    static func lowercaseHex(_ digest: SHA256Digest, prefixBytes: Int = 32) -> String {
        digest.withUnsafeBytes { raw in
            let clamped = max(0, min(prefixBytes, raw.count))
            let ptr = raw.bindMemory(to: UInt8.self).baseAddress
            return encodeBuffer(UnsafeBufferPointer(start: ptr, count: clamped))
        }
    }
    static func lowercaseHex<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        if let result = bytes.withContiguousStorageIfAvailable({ encodeBuffer($0) }) {
            return result
        }
        if let contiguous = bytes as? any ContiguousBytes {
            return contiguous.withUnsafeBytes { raw in
                encodeBuffer(raw.bindMemory(to: UInt8.self))
            }
        }
        let array = Array(bytes)
        return array.withUnsafeBufferPointer { encodeBuffer($0) }
    }
    private static func encodeBuffer(_ buffer: UnsafeBufferPointer<UInt8>) -> String {
        guard !buffer.isEmpty else { return "" }
        return String(unsafeUninitializedCapacity: buffer.count * 2) { out in
            var index = 0
            for byte in buffer {
                out[index] = hexDigits[Int(byte >> 4)]
                out[index + 1] = hexDigits[Int(byte & 0x0F)]
                index += 2
            }
            return index
        }
    }
}

nonisolated enum BiliVideoID {
    private static let xorCode: UInt64 = 23_442_827_791_579
    private static let maxAID: UInt64 = 1 << 51
    private static let base: UInt64 = 58
    private static let alphabet = Array("FcwAPNKTMug3GV5Lj7EJnHpWsx4tb8haYeviqBz6rkCy12mUSDQX9RdoZf")
    @inline(__always) private static func isASCIIAlphanumeric(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
    }
    @inline(__always) private static func isBase58Byte(_ b: UInt8) -> Bool {
        (b >= 0x31 && b <= 0x39)  // 1-9
            || (b >= 0x41 && b <= 0x48)  // A-H
            || (b >= 0x4A && b <= 0x4E)  // J-N
            || (b >= 0x50 && b <= 0x5A)  // P-Z
            || (b >= 0x61 && b <= 0x6B)  // a-k
            || (b >= 0x6D && b <= 0x7A)  // m-z
    }
    static func extractBVID(from text: String?) -> String? {
        guard let text, text.utf8.count >= 12 else { return nil }
        let bytes = Array(text.utf8)
        let count = bytes.count
        var i = 0
        while i + 12 <= count {
            if bytes[i] == 0x42 && bytes[i + 1] == 0x56 && bytes[i + 2] == 0x31 {  // "BV1"
                let boundaryBefore = (i == 0) || !isASCIIAlphanumeric(bytes[i - 1])
                let boundaryAfter = (i + 12 == count) || !isASCIIAlphanumeric(bytes[i + 12])
                if boundaryBefore && boundaryAfter {
                    var valid = true
                    for offset in 3..<12 {
                        if !isBase58Byte(bytes[i + offset]) {
                            valid = false
                            break
                        }
                    }
                    if valid {
                        return String(decoding: bytes[i..<(i + 12)], as: UTF8.self)
                    }
                }
            }
            i += 1
        }
        return nil
    }
    static func avToBV(_ aid: Int) -> String? {
        guard aid > 0 else { return nil }
        let unsignedAID = UInt64(aid)
        guard unsignedAID < maxAID else { return nil }
        var chars = Array("BV1000000000")
        var index = 11
        var value = (maxAID | unsignedAID) ^ xorCode
        while value != 0, index >= 3 {
            chars[index] = alphabet[Int(value % base)]
            value /= base
            index -= 1
        }
        chars.swapAt(3, 9)
        chars.swapAt(4, 7)
        return String(chars)
    }
    static func bvToAV(_ identifier: String) -> Int? {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 12, trimmed.hasPrefix("BV1") else { return nil }
        var chars = Array(trimmed)
        chars.swapAt(3, 9)
        chars.swapAt(4, 7)
        var value: UInt64 = 0
        for index in 3..<12 {
            guard let digit = alphabet.firstIndex(of: chars[index]) else { return nil }
            value = value * base + UInt64(digit)
        }
        let decoded = (value & (maxAID - 1)) ^ xorCode
        guard decoded > 0, decoded < maxAID else { return nil }
        return Int(decoded)
    }
    static func parseSyntheticAVID(_ identifier: String) -> Int? {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 2, trimmed.prefix(2).caseInsensitiveCompare("av") == .orderedSame else { return nil }
        let digits = trimmed.dropFirst(2)
        guard !digits.isEmpty, digits.allSatisfy(\.isNumber), let aid = Int(digits), aid > 0 else { return nil }
        return aid
    }
    static func canonicalPlayableID(_ identifier: String) -> String {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        if let aid = parseSyntheticAVID(trimmed), let bvid = avToBV(aid) { return bvid }
        return trimmed
    }
    static func playURLIdentifierQueryItem(for identifier: String) -> (key: String, value: String) {
        identifierQueryItem(for: identifier, aidKey: "avid")
    }
    static func webViewIdentifierQueryItem(for identifier: String) -> (key: String, value: String) {
        identifierQueryItem(for: identifier, aidKey: "aid")
    }
    private static func identifierQueryItem(for identifier: String, aidKey: String) -> (key: String, value: String) {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        if let aid = parseSyntheticAVID(trimmed) {
            return avToBV(aid).map { ("bvid", $0) } ?? (aidKey, String(aid))
        }
        return ("bvid", trimmed)
    }
}

nonisolated enum BiliSharedCrypto {
    static func md5Hex(_ value: String) -> String {
        BiliFastHexEncoder.lowercaseHex(Insecure.MD5.hash(data: Data(value.utf8)))
    }
}

nonisolated enum BiliAppSigner {
    enum Profile: Sendable, Equatable {
        case androidPhone, androidHD, androidLogin, androidTV
        private var spec:
            (key: String, secret: String, build: String, ver: String, mobi: String, model: String, dev: String,
                appId: Int, name: String) {
            switch self {
            case .androidPhone:
                return ("1d8b6e7d45233436", "560c52ccd288fed045859ed18bffd973", "7610300", "7.61.0", "android",
                    "phone", "phone", 1, "android-phone")
            case .androidHD:
                return ("dfca71928277209b", "b5475a8825547a4fc26c7d518eaaa02e", "2001100", "2.0.1", "android_hd",
                    "android_hd", "pad", 5, "android-hd")
            case .androidLogin:
                return ("783bbb7264451d82", "2653583c8873dea268ab9386918b1d65", "8430300", "8.43.0", "android",
                    "android", "phone", 1, "android-login")
            case .androidTV:
                return ("4409e2ce8ffd12b8", "59b43e04ad6965f34319062b478f83dd", "144000", "1.44.0", "android_tv_yst",
                    "android_tv_yst", "tv", 9, "android-tv")
            }
        }
        var appKey: String { spec.key }
        var appSecret: String { spec.secret }
        var build: String { spec.build }
        var appVersion: String { spec.ver }
        var mobiApp: String { spec.mobi }
        var platform: String { "android" }
        var channel: String { "master" }
        var statistics: String { #"{"appId":\#(spec.appId),"platform":3,"version":"\#(spec.ver)","abtest":""}"# }
        var device: String { spec.dev }
        var appKeyHeader: String { spec.mobi }
        var displayName: String { spec.name }
        var userAgent: String {
            let s = spec
            return
                "Mozilla/5.0 BiliDroid/\(s.ver) (bbcallen@gmail.com) os/android model/\(s.model) mobi_app/\(s.mobi) build/\(s.build) channel/master innerVer/\(s.build) osVer/15 network/2"
        }
    }
    private static let allowed = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")
    static func sign(_ params: [String: String], profile: Profile = .androidHD,
        timestamp: Int = Int(Date().timeIntervalSince1970)) -> [String: String] {
        var all = params
        all["appkey"] = profile.appKey
        all["ts"] = String(timestamp)
        let query = all.keys.sorted().map { key in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = (all[key] ?? "").addingPercentEncoding(withAllowedCharacters: allowed) ?? (all[key] ?? "")
            return "\(k)=\(v)"
        }.joined(separator: "&")
        all["sign"] = BiliSharedCrypto.md5Hex(query + profile.appSecret)
        return all
    }
}

/// Exact existing mobile app recommendation request shape, reused by both targets.
/// No account creation, fake login, new profiles or redirect policy.
nonisolated enum BiliAppRecommendRequestPolicy {
    struct HeaderContext {
        let headers: [String: String]
        let fingerprintSource, sessionSource, appKeyHeader: String
    }
    static func headers(cookieHeader: String, profile: BiliAppSigner.Profile)
        -> HeaderContext {
        let buvid = BiliSharedCookie.cookieValue(named: "buvid3", in: cookieHeader) ?? BiliSharedCookie.cookieValue(named: "buvid4", in: cookieHeader)
            ?? "11111111111111111111111111111111"
        let cookieFingerprint =
            BiliSharedCookie.cookieValue(named: "buvid_fp", in: cookieHeader) ?? BiliSharedCookie.cookieValue(named: "buvid_fp_plain", in: cookieHeader)
        let fingerprint = cookieFingerprint ?? stableHexToken(seed: buvid, length: 64)
        let cookieSession = BiliSharedCookie.cookieValue(named: "b_lsid", in: cookieHeader).map { stableHexToken(seed: $0, length: 8) }
        let sessionID = cookieSession ?? stableHexToken(seed: buvid, length: 8)
        let headers = ["buvid": buvid, "fp_local": fingerprint, "fp_remote": fingerprint, "session_id": sessionID,
            "env": "prod", "app-key": profile.appKeyHeader, "x-bili-trace-id": piliPlusTraceID(),
            "x-bili-aurora-eid": "", "x-bili-aurora-zone": "", "bili-http-engine": "cronet"]
        return HeaderContext(
            headers: headers, fingerprintSource: cookieFingerprint == nil ? "generated" : "cookie",
            sessionSource: cookieSession == nil ? "generated" : "cookie", appKeyHeader: profile.appKeyHeader)
    }
    static func piliPlusTraceID() -> String {
        "\(stableHexToken(seed: UUID().uuidString, length: 32)):\(stableHexToken(seed: UUID().uuidString, length: 16)):0:0"
    }
    static func stableHexToken(seed: String, length: Int) -> String {
        guard length > 0 else { return "" }
        let hex: String
        if seed.isEmpty {
            hex = "0123456789abcdef"
        } else {
            var lowBytes: [UInt8] = []
            lowBytes.reserveCapacity(min(seed.unicodeScalars.count, (length + 1) / 2))
            let maxBytes = (length + 1) / 2
            for scalar in seed.unicodeScalars {
                lowBytes.append(UInt8(truncatingIfNeeded: scalar.value))
                if lowBytes.count >= maxBytes { break }
            }
            hex = BiliFormatters.lowercaseHex(lowBytes)
        }
        if hex.count >= length { return String(hex.prefix(length)) }
        var value = hex
        value.reserveCapacity(length)
        while value.count < length { value += hex }
        return String(value.prefix(length))
    }
    static func query(
        freshIndex: Int, accessKey: String?, limit: Int?, profile: BiliAppSigner.Profile) -> [String: String] {
        var query: [String: String] = profile == .androidHD
            ? ["build": profile.build, "c_locale": "zh_CN", "channel": profile.channel, "column": "4",
                "device": profile.device, "device_name": "android", "device_type": "0", "disable_rcmd": "0",
                "flush": "5", "fnval": "976", "fnver": "0", "force_host": "2", "fourk": "1", "guidance": "0",
                "https_url_req": "0", "idx": String(freshIndex), "login_event": accessKey == nil ? "0" : "1",
                "mobi_app": profile.mobiApp, "network": "wifi", "platform": profile.platform, "player_net": "1",
                "pull": freshIndex == 0 ? "true" : "false", "qn": "32", "recsys_mode": "0", "s_locale": "zh_CN",
                "splash_id": "", "statistics": profile.statistics, "voice_balance": "0"]
            : ["idx": String(freshIndex), "flush": "5", "pull": freshIndex == 0 ? "true" : "false",
                "device": profile.device, "login_event": accessKey == nil ? "0" : "1", "network": "wifi",
                "mobi_app": profile.mobiApp, "platform": profile.platform, "build": profile.build]
        if let limit {
            let pageSize = String(max(1,min(limit,50)))
            query["ps"] = pageSize
            query["page_size"] = pageSize
        }
        if let accessKey { query["access_key"] = accessKey }
        return query
    }

    static let path="/x/v2/feed/index"
    static let profiles:[BiliAppSigner.Profile]=[.androidHD,.androidPhone]
    static func credentials(cookie:String,anonymousCookie:String,accessKey:String?,guestMode:Bool)->(cookie:String,accessKey:String?) {
        guestMode ? (anonymousCookie,nil):(cookie,accessKey)
    }
    static func credentials(_ account:BiliAccountCredentialSnapshot,guestMode:Bool)->(cookie:String,accessKey:String?) {
        credentials(cookie:account.cookieHeader,anonymousCookie:account.anonymousCookieHeader,
            accessKey:account.accessKey,guestMode:guestMode)
    }
    // A different profile/source may recover an unavailable endpoint, not a
    // rate-limit, authentication, CAPTCHA, transport security, or cancellation.
    static func mayFallback(after error:Error)->Bool {
        guard !Task.isCancelled,!(error is CancellationError) else{return false}
        if let api=error as? BiliAPIError {
            switch api {
            case .emptyData,.missingPayload:return true
            case let .api(code,_):return [-404,-500,-502,-503,-504,404,405,500,502,503,504].contains(code)
            default:return false
            }
        }
        if let urlError=error as? URLError {
            return [.timedOut,.cannotConnectToHost,.networkConnectionLost].contains(urlError.code)
        }
        return false
    }
}

nonisolated struct BiliAppRecommendCursor:Sendable,Equatable {
    private var appIndex:Int?
    private var fallbackIndex=0
    func index(defaulting logical:Int)->Int{appIndex ?? logical}
    mutating func setIndex(_ index:Int?){appIndex=(index ?? 0)>0 ? index:nil}
    mutating func nextFallbackWebIndex(for logical:Int)->Int{
        let current=max(fallbackIndex,logical)
        fallbackIndex=current+1
        return current
    }
}

nonisolated enum BiliContentEndpoint {
    static let recommendPath = "/x/web-interface/wbi/index/top/feed/rcmd"
    static let searchPath = "/x/web-interface/wbi/search/type"
    static let relatedPath = "/x/web-interface/archive/related"
    static let dynamicPath = "/x/polymer/web-dynamic/v1/feed/all"
    static let dynamicFollowingsPath = "/x/relation/followings"
    static let commentsPath = "/x/v2/reply/main"
    static let dynamicWebFeatures = "itemOpusStyle,listOnlyfans,opusBigCover,onlyfansVote,decorationCard,onlyfansAssetsV2,forwardListHidden,ugcDelete"
    static func recommendQuery(freshIndex: Int, pageSize: Int) -> [String:String] {
        ["version":"1", "homepage_ver":"1", "feed_version":"V8", "ps":String(pageSize),
         "fresh_idx":String(freshIndex), "brush":String(freshIndex), "fresh_idx_1h":String(freshIndex), "fresh_type":"4"]
    }
    static func searchQuery(keyword: String, searchType: String, page: Int, order: String?) -> [String:String] {
        var params = ["keyword":keyword,"search_type":searchType,"page":String(page),"page_size":"20"]
        if let order, !order.isEmpty { params["order"] = order }; return params
    }
    static func dynamicQuery(type: String, hostMID: Int?, offset: String?) -> [String:String] {
        var params = ["platform":"web","features":dynamicWebFeatures,"web_location":"333.1365","type":type]
        if let hostMID, hostMID > 0 { params["host_mid"] = String(hostMID) }
        if let offset, !offset.isEmpty { params["offset"] = offset }; return params
    }
    static func dynamicFollowingsQuery(isLoggedIn: Bool, accountMID: Int?, page: Int) -> [String: String]? {
        guard isLoggedIn, let accountMID, accountMID > 0 else { return nil }
        return ["vmid": String(accountMID), "pn": String(max(1, page)), "ps": "50", "order": "desc",
                "order_type": "attention"]
    }
    static let popularPath = "/x/web-interface/popular"
    static let detailPath = "/x/web-interface/view"
    static let playURLPath = "/x/player/playurl"
    static func popularQuery(page: Int) -> [String:String] { ["pn": String(page), "ps":"20"] }
    static func resolvedURL(base: URL, path: String, query: [String:String]) throws -> URL {
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            throw BiliAPIError.invalidURL
        }
        components.path = path
        if !query.isEmpty {
            components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        guard let resolved = components.url else { throw BiliAPIError.invalidURL }
        return resolved
    }
}

nonisolated enum BiliDeclaredMediaPolicy {
    static func candidates(primary: URL?, backups: [URL]) -> [URL] {
        var seen = Set<String>()
        return ([primary].compactMap { $0 } + backups).filter { seen.insert($0.absoluteString).inserted && isUsableDeclaredURL($0) }
    }
    static func isUsableDeclaredURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              url.user == nil, url.password == nil,
              let host = url.host, !host.isEmpty
        else { return false }
        return true
    }

    static func acceptsRelay(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              let host = url.host?.lowercased() else { return false }
        return ["bilivideo.com", "bilivideo.cn"].contains { host == $0 || host.hasSuffix("." + $0) }
    }
    /// Official Bilibili UPOS hosts routinely issue signed HTTPS 302 redirects to
    /// Bilibili's third-party edge delivery partners. Permit only default-port
    /// HTTPS, no-userinfo redirects originating from an approved Bilibili media
    /// host; never broaden direct declared-origin admission (`acceptsRelay`).
    static func acceptsSignedRedirectTarget(_ target: URL, from original: URL) -> Bool {
        guard acceptsRelay(original),
              (original.port ?? 443) == 443,
              target.scheme?.lowercased() == "https",
              target.user == nil, target.password == nil,
              (target.port ?? 443) == 443,
              let host = target.host?.lowercased(), !host.isEmpty
        else { return false }
        if acceptsRelay(target) { return true }
        let normalized = host.hasSuffix(".") ? String(host.dropLast()) : host
        return ["yirujs.com", "nexitech.cn", "smtcdns.com", "smtcdns.net"].contains {
            normalized == $0 || normalized.hasSuffix("." + $0)
        }
    }
    static func mediaHeaders(_ original: [String: String]) -> [String: String] {
        var result = original.filter { ["user-agent", "accept", "accept-language"].contains($0.key.lowercased()) }
        result["Referer"] = "https://www.bilibili.com/"
        result["Origin"] = "https://www.bilibili.com"
        return result
    }
}

nonisolated enum BiliSharedCookie {
    static func cookieValue(named name: String, in header: String) -> String? {
        guard !header.isEmpty, !name.isEmpty else { return nil }
        var cursor = header.startIndex
        while cursor < header.endIndex {
            let nextSemi = header[cursor...].firstIndex(of: ";") ?? header.endIndex
            let pair = header[cursor..<nextSemi]
            if let eq = pair.firstIndex(of: "=") {
                let key = trimmedASCIISubstring(pair[..<eq])
                if key == name {
                    let value = trimmedASCIISubstring(pair[pair.index(after: eq)...])
                    if !value.isEmpty { return String(value) }
                }
            }
            cursor = nextSemi < header.endIndex ? header.index(after: nextSemi) : header.endIndex
        }
        return nil
    }
    @inline(__always) private static func trimmedASCIISubstring(_ slice: Substring) -> Substring {
        var s = slice.startIndex
        var e = slice.endIndex
        while s < e && (slice[s] == " " || slice[s] == "\t" || slice[s] == "\r" || slice[s] == "\n") {
            s = slice.index(after: s)
        }
        while e > s {
            let prev = slice.index(before: e)
            let ch = slice[prev]
            if ch == " " || ch == "\t" || ch == "\r" || ch == "\n" { e = prev } else { break }
        }
        return slice[s..<e]
    }
}
nonisolated enum RetryAfterHTTPDateParser {
    private static let lock = NSLock()
    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss 'GMT'"
        return formatter
    }()
    static func parse(_ header: String) -> Date? { lock.withLock { formatter.date(from: header) } }
}


nonisolated struct QRCodeLoginInfo: Decodable, Hashable {
    let url, qrcodeKey: String
    enum CodingKeys: String, CodingKey { case url, qrcodeKey = "qrcode_key" }
}

nonisolated struct QRCodeLoginPollData: Decodable, Hashable {
    let url, refreshToken: String?
    let timestamp: Int?
    let code: Int
    let message: String?
    enum CodingKeys: String, CodingKey { case url, timestamp, code, message, refreshToken = "refresh_token" }
    var status: QRCodeLoginPollStatus {
        switch code {
        case 0: .confirmed
        case 86038: .expired
        case 86090: .waitingForConfirm
        case 86101: .waitingForScan
        default: .unknown(code)
        }
    }
}

struct QRCodeLoginPollResult {
    let data: QRCodeLoginPollData
    let cookies: [HTTPCookie]
}

enum QRCodeLoginPollStatus: Equatable {
    case waitingForScan, waitingForConfirm, confirmed, expired, unknown(Int)
}


/// One request query implementation. No transport, cookies, risk bypass or host rewrite.
nonisolated enum BiliSharedPlayURLQuery {
    static let mobileUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
    static let webUserAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
    static func userAgent(for source:PlaybackStreamSourcePreference)->String {
        source == .web ? webUserAgent : mobileUserAgent
    }
    static func randomAlphaNumeric(length: Int) -> String {
        let characters = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        var bytes = [UInt8](repeating: 0, count: length)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            return String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(length))
        }
        return String(bytes.map { characters[Int($0) % characters.count] })
    }
    static func standard(bvid: String, cid: Int, qn: Int, streamSource: PlaybackStreamSourcePreference,
        codecPreference: PlayURLCodecPreference = .hevc, tryLook: Bool = true) -> [String: String] {
        var query = BiliSharedPlayURLQuery.base(bvid:bvid,cid:cid,qn:qn,tryLook:tryLook)
        query.merge(["platform": streamSource.playURLPlatform, "high_quality": "1", "otype": "json",
            "gaia_source": "pre-load", "isGaiaAvoided": "true", "web_location": "1315873", "dm_img_list": "[]",
            "dm_img_str": randomAlphaNumeric(length: 16), "dm_cover_img_str": randomAlphaNumeric(length: 32),
            "dm_img_inter": #"{"ds":[],"wh":[0,0,0],"of":[0,0,0]}"#] ) { _, new in new }
        if tryLook { query["try_look"] = "1" }
        if let videoCodecid = codecPreference.videoCodecid(requestedQuality: qn) {
            query["video_codecid"] = videoCodecid
        }
        return query
    }
    static func piliPlusStyle(bvid: String, cid: Int, qn: Int, tryLook: Bool) -> [String:
        String] {
        func dmParam(_ range: ClosedRange<Int>) -> String {
            let bytes = (0..<Int.random(in: range)).map { _ in UInt8.random(in: 0x26...0x7e) }
            return String(Data(bytes).base64EncodedString().dropLast(2))
        }
        let idParam = BiliVideoID.playURLIdentifierQueryItem(for: bvid)
        var query = [idParam.key: idParam.value, "cid": String(cid), "qn": String(qn), "fnval": "4048", "fourk": "1",
            "fnver": "0", "voice_balance": "0", "gaia_source": "pre-load", "isGaiaAvoided": "true",
            "web_location": "1315873", "dm_img_list": "[]", "dm_img_str": dmParam(16...64),
            "dm_cover_img_str": dmParam(32...128), "dm_img_inter": #"{"ds":[],"wh":[0,0,0],"of":[0,0,0]}"#]
        if tryLook { query["try_look"] = "1" }
        return query
    }

    static func base(bvid:String,cid:Int,qn:Int,tryLook:Bool)->[String:String] {
        let identifier=BiliVideoID.playURLIdentifierQueryItem(for:bvid)
        var query=[identifier.key:identifier.value,"cid":String(cid),"qn":String(qn),"fnval":"4048","fnver":"0","fourk":"1"]
        if tryLook { query["try_look"]="1" }
        return query
    }
}
