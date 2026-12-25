import Foundation

/// One PlayURL response, one external audio track at a time. Never manufacture a CDN URL.
nonisolated enum DASHAudioRecovery {
    static let exhausted = "可用音频线路均未能打开，请重试。"
    struct Track: Sendable {
        let stream: DASHStream
        let urls: [URL]
    }
    static func accepts(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              let host = url.host?.lowercased() else { return false }
        return ["bilivideo.com", "bilivideo.cn"].contains { host == $0 || host.hasSuffix("." + $0) }
    }
    static func tracks(
        selected: DASHStream?,
        selectedURL: URL?,
        advertised: [DASHStream]
    ) -> [Track] {
        guard let selected, let selectedURL, accepts(selectedURL) else { return [] }
        let listedSelected = [URL(string: selected.baseURL)].compactMap { $0 } + selected.backupPlayURLs
        guard listedSelected.contains(selectedURL) else {
            return []
        }
        // Only borrow representations from the exact response the selected stream belongs to.
        let lower = advertised.contains(selected) ? advertised.filter {
            $0.id != selected.id && $0.codecs?.lowercased().hasPrefix("mp4a.") == true &&
            ($0.bandwidth ?? 0) > 0 && ($0.bandwidth ?? 0) < (selected.bandwidth ?? 0)
        }.sorted { ($0.bandwidth ?? 0) > ($1.bandwidth ?? 0) } : []
        var seen = Set<URL>()
        var result: [Track] = []
        for stream in [selected] + lower {
            let listed = [URL(string: stream.baseURL)].compactMap { $0 } + stream.backupPlayURLs
            if stream == selected {
                guard seen.insert(selectedURL).inserted else { continue }
                let remainder = listed.filter { accepts($0) && seen.insert($0).inserted }
                result.append(Track(stream: stream, urls: [selectedURL] + remainder))
            } else {
                let urls = listed.filter { accepts($0) && seen.insert($0).inserted }
                if !urls.isEmpty { result.append(Track(stream: stream, urls: urls)) }
            }
        }
        return result
    }
    static func mediaHeaders(_ original: [String: String]) -> [String: String] {
        var result = original.filter { ["user-agent", "accept", "accept-language"].contains($0.key.lowercased()) }
        result["Referer"] = "https://www.bilibili.com/"
        result["Origin"] = "https://www.bilibili.com"
        return result
    }
}
