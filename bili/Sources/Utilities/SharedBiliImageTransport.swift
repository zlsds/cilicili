import Foundation

/// Same public-image request contract on every platform. No login credentials on image requests.
nonisolated enum SharedBiliImageTransport {
    static let desktopMemoryCapacity = 32 * 1024 * 1024
    static let inlineGIFAutoplayMaxBytes = 8 * 1024 * 1024
    static let constrainedInlineGIFAutoplayMaxBytes = 4 * 1024 * 1024
    static let fullscreenGIFMaxBytes = 24 * 1024 * 1024
    static let responseCompressionHeader = "zstd, br, gzip, deflate"
    static var headers: [String: String] {
        ["Referer": "https://www.bilibili.com/", "User-Agent": SharedPlaybackTransport.mobileUserAgent,
            "Accept": "image/avif,image/webp,image/apng,image/*,*/*;q=0.8", "Accept-Language": "zh-CN,zh;q=0.9"]
    }
    /// Zero-allocation check for whether a URL path refers to a `.gif` resource
    /// before any Bilibili `@...` resize suffix, `?query`, or `#fragment`.
    static func isGIFURLPath(_ urlString: String) -> Bool {
        let utf8 = urlString.utf8
        var end = utf8.endIndex
        for idx in utf8.indices {
            let b = utf8[idx]
            if b == 0x3F || b == 0x23 { // '?' or '#'
                end = idx
                break
            }
        }
        var lastSlash = utf8.startIndex
        var idx = utf8.startIndex
        while idx < end {
            if utf8[idx] == 0x2F { lastSlash = utf8.index(after: idx) }
            idx = utf8.index(after: idx)
        }
        var pathEnd = end
        idx = lastSlash
        while idx < end {
            if utf8[idx] == 0x40 { // '@'
                pathEnd = idx
                break
            }
            idx = utf8.index(after: idx)
        }
        guard utf8.distance(from: lastSlash, to: pathEnd) >= 4 else { return false }
        let i3 = utf8.index(before: pathEnd)
        let i2 = utf8.index(before: i3)
        let i1 = utf8.index(before: i2)
        let i0 = utf8.index(before: i1)
        let b0 = utf8[i0], b1 = utf8[i1], b2 = utf8[i2], b3 = utf8[i3]
        return b0 == 0x2E
            && (b1 == 0x67 || b1 == 0x47)
            && (b2 == 0x69 || b2 == 0x49)
            && (b3 == 0x66 || b3 == 0x46)
    }
    /// Returns the original `.gif` URL to preserve animation, or `nil` for non-GIF URLs.
    /// Query-bearing URLs (potentially signed) are returned verbatim; query-free URLs strip
    /// stale `@...webp`/`.avif` resize suffixes and fragments.
    static func preservedGIFOrBaseURL(_ normalized: String) -> String? {
        guard isGIFURLPath(normalized) else { return nil }
        if normalized.utf8.contains(0x3F) { return normalized }
        let utf8 = normalized.utf8
        let fragBound = utf8.firstIndex(of: 0x23) ?? utf8.endIndex
        let slice = normalized[..<fragBound]
        let lastSlash = slice.lastIndex(of: "/") ?? slice.startIndex
        if let atStart = slice[lastSlash...].firstIndex(of: "@") {
            return String(slice[..<atStart])
        }
        return fragBound == utf8.endIndex ? normalized : String(slice)
    }
    /// Explicit static `.webp` fallback URL used only after an oversized GIF download aborts.
    static func staticThumbnailFallbackURL(for urlString: String, maxSide: Int = 480) -> String? {
        guard urlString.contains("hdslb.com"), !urlString.utf8.contains(0x3F) else { return nil }
        let utf8 = urlString.utf8
        let fragBound = utf8.firstIndex(of: 0x23) ?? utf8.endIndex
        let slice = urlString[..<fragBound]
        let lastSlash = slice.lastIndex(of: "/") ?? slice.startIndex
        let base: String
        if let atStart = slice[lastSlash...].firstIndex(of: "@") {
            base = String(slice[..<atStart])
        } else {
            base = String(slice)
        }
        guard !base.isEmpty, !base.hasSuffix("/") else { return nil }
        return "\(base)@\(max(48, maxSide))w.webp"
    }
    /// The server-declared avatar URL only, restricted to the established public
    /// image CDN origins. No host rewriting or arbitrary caller-supplied media.
    static func validatedAvatarURL(_ raw:String?)->URL?{
        guard let raw=raw?.trimmingCharacters(in:.whitespacesAndNewlines),!raw.isEmpty,
              let url=URL(string:raw.normalizedBiliURL()),isEligibleAvatarURL(url) else{return nil}
        return url
    }
    static func isEligibleAvatarURL(_ url:URL)->Bool{
        guard let c=URLComponents(url:url,resolvingAgainstBaseURL:false),c.scheme?.lowercased()=="https",
              let host=c.host?.lowercased(),["i0.hdslb.com","i1.hdslb.com","i2.hdslb.com"].contains(host),
              c.user==nil,c.password==nil,c.fragment==nil,c.port==nil || c.port==443 else{return false}
        return c.path.hasPrefix("/bfs/face/") || c.path.hasPrefix("/bfs/face-static/") || c.path.hasPrefix("/bfs/archive/")
    }
    // Canonical mobile thumbnail recipe now shared with the desktop avatar adapter.
    static func avatarThumbnailURLString(normalized:String,pixelSize:Int,quality:Int?)->String{
        guard normalized.contains("hdslb.com") else{return normalized}
        if let originalGIF=preservedGIFOrBaseURL(normalized){return originalGIF}
        let base=normalized.biliImageBaseURL()
        let size=max(48,pixelSize)
        let qualitySuffix=quality.map{"_\($0)q"} ?? ""
        return "\(base)@\(size)w_\(size)h\(qualitySuffix).avif"
    }
    static func validatedAvatarThumbnail(source:URL,pixelSize:Int)->URL?{
        // Don't rewrite a query-bearing (potentially signed) avatar address.
        guard isEligibleAvatarURL(source),source.query==nil else{return nil}
        let raw=avatarThumbnailURLString(normalized:source.absoluteString,pixelSize:pixelSize,quality:nil)
        guard let thumb=URL(string:raw),isEligibleAvatarURL(thumb),thumb != source else{return nil}
        return thumb
    }
    static func configuration(cache: URLCache) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.default
        config.requestCachePolicy = .returnCacheDataElseLoad
        config.urlCache = cache
        config.httpMaximumConnectionsPerHost = 12
        config.waitsForConnectivity = true
        config.networkServiceType = .responsiveData
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 24
        config.httpAdditionalHeaders = headers
        #if os(macOS)
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        #endif
        return config
    }
}
