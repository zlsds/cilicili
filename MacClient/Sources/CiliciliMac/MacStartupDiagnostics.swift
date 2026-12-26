import Foundation

/// Attempt-local diagnostics. URL itself is never included in the serialized row.
/// Counts cover all unique candidate URLs; emitted detail is capped.
nonisolated enum MacAudioCandidateDiagnostics {
    enum ProbeState: String, Sendable {
        case pendingAtSnapshot, playable, transportFailure, httpFailure, unconfirmed
    }
    static func state(_ result: MPVAudioStartupPrecheck.ProbeDisposition) -> ProbeState {
        switch result {
        case .playable: .playable
        case .transportFailure: .transportFailure
        case .httpFailure: .httpFailure
        case .unconfirmed: .unconfirmed
        }
    }
    struct Candidate: Sendable {
        let index: Int, host: String, kind: String, role: String, probe: String
        var payload: [String: Any] { ["index":index,"host":host,"kind":kind,"role":role,"probe":probe] }
    }
    struct Summary: Sendable {
        let rows: [Candidate]
        let cleanCount: Int, mcdnCount: Int, knownFailedCount: Int, cleanNotInNativeOutcome: Int, unresolvedCleanNotInNativeOutcome: Int, cappedCount: Int
        var payload: [String: Any] {
            ["candidates":rows.map(\.payload),"cleanCount":cleanCount,"mcdnCount":mcdnCount,
             "knownFailedCount":knownFailedCount,"cleanNotInNativeOutcome":cleanNotInNativeOutcome,"unresolvedCleanNotInNativeOutcome":unresolvedCleanNotInNativeOutcome,"cappedCount":cappedCount]
        }
    }
    static func summarize(runnable: [URL], knownFailed: [URL], observations: [URL: ProbeState],
                          selected: String?, fallback: [String]) -> Summary {
        let urls = (runnable + knownFailed).removingDuplicates()
        let known = Set(knownFailed)
        let fallbackSet = Set(fallback)
        var clean = 0, mcdn = 0, omittedClean = 0, unresolvedOmittedClean = 0
        let rows = urls.enumerated().map { index, url -> Candidate in
            let isMCDN = url.isPCDNOrMCDNURL
            if isMCDN { mcdn += 1 } else { clean += 1 }
            let selectedMatch = selected == url.absoluteString
            let fallbackMatch = fallbackSet.contains(url.absoluteString)
            let role = selectedMatch ? "primary" : fallbackMatch ? "nativeFallback" : known.contains(url) ? "knownFailed" : "notInNativeOutcome"
            if !isMCDN && !selectedMatch && !fallbackMatch {
                omittedClean += 1
                if !known.contains(url), observations[url] != .transportFailure, observations[url] != .httpFailure {
                    unresolvedOmittedClean += 1
                }
            }
            return Candidate(index:index,host:MPVStableVideoRangeRelay.strictCDNHostLabel(for:url.host),
                kind:isMCDN ? "mcdnOrPCDN":"clean",role:role,probe:known.contains(url) ? "knownFailedHost" : observations[url]?.rawValue ?? "notStartedAtSnapshot")
        }
        return Summary(rows:Array(rows.prefix(32)),cleanCount:clean,mcdnCount:mcdn,knownFailedCount:known.count,
            cleanNotInNativeOutcome:omittedClean,unresolvedCleanNotInNativeOutcome:unresolvedOmittedClean,cappedCount:max(0,rows.count-32))
    }
}
