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
        advertised: [DASHStream],
        approvedRescueURLs: [URL] = [],
        orderedPrimaryURLs: [URL] = [],
        avoidedHosts: Set<String> = []
    ) -> [Track] {
        guard let selected, let selectedURL, accepts(selectedURL) else { return [] }
        let listedSelected = [URL(string: selected.baseURL)].compactMap { $0 } + selected.backupPlayURLs
        let validApprovedRescue = approvedRescueURLs.filter {
            accepts($0) && MPVDeclaredAutoRoutePlan.isRescuableUPOSURL($0)
        }
        let allowedPrimarySet = Set(listedSelected).union(validApprovedRescue)
        guard allowedPrimarySet.contains(selectedURL) else {
            return []
        }
        // Strictly reject any foreign BVID/CID/representation URL injected via orderedPrimaryURLs.
        let allowedOrderedPrimary = orderedPrimaryURLs.filter { allowedPrimarySet.contains($0) }
        let normalizedAvoided = Set(avoidedHosts.compactMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().emptyToNil })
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
                // Pin selectedURL at index 0 to match actual audio-files[0] & manual selection.
                // Demote avoided hosts only among same-representation remainder before prefix(2).
                guard seen.insert(selectedURL).inserted else { continue }
                let remainderRaw = (allowedOrderedPrimary + validApprovedRescue + listed)
                    .filter { accepts($0) && seen.insert($0).inserted }
                let remainder: [URL]
                if normalizedAvoided.isEmpty || remainderRaw.count <= 1 {
                    remainder = remainderRaw
                } else {
                    let healthy = remainderRaw.filter { !normalizedAvoided.contains($0.host?.lowercased() ?? "") }
                    let avoided = remainderRaw.filter { normalizedAvoided.contains($0.host?.lowercased() ?? "") }
                    remainder = healthy.isEmpty ? remainderRaw : (healthy + avoided)
                }
                result.append(Track(stream: stream, urls: [selectedURL] + Array(remainder.prefix(2))))
            } else {
                let uniqueAccepted = listed.filter { accepts($0) && seen.insert($0).inserted }
                let prioritized: [URL]
                if normalizedAvoided.isEmpty || uniqueAccepted.count <= 1 {
                    prioritized = uniqueAccepted
                } else {
                    let healthy = uniqueAccepted.filter { !normalizedAvoided.contains($0.host?.lowercased() ?? "") }
                    let avoided = uniqueAccepted.filter { normalizedAvoided.contains($0.host?.lowercased() ?? "") }
                    prioritized = healthy.isEmpty ? uniqueAccepted : (healthy + avoided)
                }
                let urls = Array(prioritized.prefix(3))
                if !urls.isEmpty { result.append(Track(stream: stream, urls: urls)) }
            }
            if result.count == 3 { break }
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
