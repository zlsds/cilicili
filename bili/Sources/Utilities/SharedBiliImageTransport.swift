import Foundation

/// Same public-image request contract on every platform. No login credentials on image requests.
nonisolated enum SharedBiliImageTransport {
    static let desktopMemoryCapacity = 32 * 1024 * 1024
    static let responseCompressionHeader = "zstd, br, gzip, deflate"
    static var headers: [String: String] {
        ["Referer": "https://www.bilibili.com/", "User-Agent": SharedPlaybackTransport.mobileUserAgent,
            "Accept": "image/avif,image/webp,image/apng,image/*,*/*;q=0.8", "Accept-Language": "zh-CN,zh;q=0.9"]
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
