import Foundation

/// One PlayURL response, one external audio track at a time. Never manufacture a CDN URL.
nonisolated enum DASHAudioRecovery {
    static let exhausted = "可用音频线路均未能打开，请重试。"
    struct Track: Sendable {
        let stream: DASHStream
        let urls: [URL]
    }
    static func accepts(_ url: URL) -> Bool { BiliDeclaredMediaPolicy.acceptsRelay(url) }
    static func tracks(
        selected: DASHStream?,
        selectedURL: URL?,
        advertised: [DASHStream],
        excludeBiliMCDN: Bool = SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN()
    ) -> [Track] {
        func allowed(_ url:URL)->Bool { accepts(url) && SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL(url,excludeBiliMCDN:excludeBiliMCDN) }
        guard let selected, let selectedURL else { return [] }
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
                var urls: [URL] = []
                if allowed(selectedURL), seen.insert(selectedURL).inserted {
                    urls.append(selectedURL)
                }
                let remainder = listed.filter { allowed($0) && seen.insert($0).inserted }
                urls.append(contentsOf: remainder)
                if !urls.isEmpty { result.append(Track(stream: stream, urls: urls)) }
            } else {
                let urls = listed.filter { allowed($0) && seen.insert($0).inserted }
                if !urls.isEmpty { result.append(Track(stream: stream, urls: urls)) }
            }
        }
        return result
    }
    static func mediaHeaders(_ original: [String: String]) -> [String: String] {
        BiliDeclaredMediaPolicy.mediaHeaders(original)
    }
}
