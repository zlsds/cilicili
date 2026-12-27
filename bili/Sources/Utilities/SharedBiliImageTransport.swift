import Foundation

/// Same public-image request contract on every platform. No login credentials on image requests.
nonisolated enum SharedBiliImageTransport {
    static let desktopMemoryCapacity = 32 * 1024 * 1024
    static let responseCompressionHeader = "zstd, br, gzip, deflate"
    static var headers: [String: String] {
        ["Referer": "https://www.bilibili.com/", "User-Agent": SharedPlaybackTransport.mobileUserAgent,
            "Accept": "image/avif,image/webp,image/apng,image/*,*/*;q=0.8", "Accept-Language": "zh-CN,zh;q=0.9"]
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
        let base=normalized.biliImageBaseURL()
        let size=max(48,pixelSize)
        let qualitySuffix=quality.map{"_\($0)q"} ?? ""
        let format=base.lowercased().hasSuffix(".gif") ? "webp":"avif"
        return "\(base)@\(size)w_\(size)h\(qualitySuffix).\(format)"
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
