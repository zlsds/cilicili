import Foundation

nonisolated enum AccountHistoryDeleteKey {
    private static func canonicalID(_ raw: String) -> Int? {
        guard let id = Int(raw), id > 0, String(id) == raw else { return nil }
        return id
    }

    static func resolve(
        historyBusiness: String? = nil, historyOID: Int? = nil, historyRawKID: String? = nil,
        pgcSeasonID: Int? = nil
    ) -> String? {
        // Cursor responses supply numeric kid: AVID for archive and season ID for PGC.
        // PGC history.oid is the media AVID, not the deletion key's season ID.
        let business = historyBusiness?.trimmedNil?.lowercased()
        let oid = historyOID.flatMap { $0 > 0 ? $0 : nil }
        if let raw = historyRawKID {
            guard let raw = raw.trimmedNil else { return nil }
            let parts = raw.split(separator: "_", omittingEmptySubsequences: false)
            let kind: String, id: Int
            if parts.count == 1, let numericID = canonicalID(raw), let business {
                kind = business
                id = numericID
            } else if parts.count == 2, let keyID = canonicalID(String(parts[1])) {
                kind = String(parts[0])
                id = keyID
            } else { return nil }
            guard ["archive", "pgc"].contains(kind), business == nil || business == kind else { return nil }
            if kind == "archive", let oid, oid != id { return nil }
            if kind == "pgc", let pgcSeasonID, pgcSeasonID > 0, pgcSeasonID != id { return nil }
            return "\(kind)_\(id)"
        }
        guard let business else { return nil }
        if business == "archive", let oid { return "archive_\(oid)" }
        if business == "pgc", let pgcSeasonID, pgcSeasonID > 0 { return "pgc_\(pgcSeasonID)" }
        return nil
    }
}

nonisolated struct AccountVideoEntry: Identifiable, Hashable {
    var id: String { bvid }
    let bvid: String
    let aid: Int?
    let title: String
    let pic: String?
    let duration: Int?
    let owner: VideoOwner?
    let stat: VideoStat?
    let cid: Int?
    let savedAt: Date
    let playbackTime, playbackDuration: TimeInterval?
    let pgcSeasonID, pgcEpisodeID: Int?
    let prefersPGCPlaceholder: Bool
    let historyBusiness: String?
    let historyOID: Int?
    let historyBadge: String?
    let historyRawKID: String?
    init(
        bvid: String, aid: Int?, title: String, pic: String?, duration: Int?, owner: VideoOwner?, stat: VideoStat?,
        cid: Int?, savedAt: Date, playbackTime: TimeInterval?, playbackDuration: TimeInterval?,
        pgcSeasonID: Int?, pgcEpisodeID: Int?, prefersPGCPlaceholder: Bool = false,
        historyBusiness: String? = nil, historyOID: Int? = nil, historyBadge: String? = nil,
        historyRawKID: String? = nil
    ) {
        self.bvid = bvid
        self.aid = aid
        self.title = title
        self.pic = pic
        self.duration = duration
        self.owner = owner
        self.stat = stat
        self.cid = cid
        self.savedAt = savedAt
        self.playbackTime = playbackTime
        self.playbackDuration = playbackDuration
        self.pgcSeasonID = pgcSeasonID
        self.pgcEpisodeID = pgcEpisodeID
        self.prefersPGCPlaceholder = prefersPGCPlaceholder
        self.historyBusiness = historyBusiness
        self.historyOID = historyOID
        self.historyBadge = historyBadge
        self.historyRawKID = historyRawKID
    }
    var isPGCHistoryEntry: Bool {
        (pgcEpisodeID ?? 0) > 0 || (pgcSeasonID ?? 0) > 0 || prefersPGCPlaceholder
            || (historyBusiness?.lowercased().contains("pgc") == true)
    }
    var historyDeleteKID: String? {
        AccountHistoryDeleteKey.resolve(
            historyBusiness: historyBusiness, historyOID: historyOID, historyRawKID: historyRawKID,
            pgcSeasonID: pgcSeasonID)
    }
    var videoItem: VideoItem {
        VideoItem(bvid: bvid, aid: aid, title: title, pic: pic, desc: nil, duration: duration, pubdate: nil,
            owner: owner, stat: stat, cid: cid, pages: nil, dimension: nil, historyResumeTime: resumeTime,
            historyCID: cid, pgcSeasonID: pgcSeasonID, pgcEpisodeID: pgcEpisodeID,
            prefersPGCPlaceholder: prefersPGCPlaceholder)
    }
    var resumeTime: TimeInterval? {
        guard let playbackTime, playbackTime >= TimeInterval(BiliSharedHistoryPolicy.defaultPlaybackHistorySyncThresholdSeconds)
        else { return nil }
        if let d = playbackDuration, d > 0, d - playbackTime <= 15 || playbackTime / d >= 0.96 { return nil }
        return playbackTime
    }
    var playbackProgress: Double? {
        guard let playbackTime, playbackTime > 0, let playbackDuration, playbackDuration > 0 else { return nil }
        return min(max(playbackTime / playbackDuration, 0), 1)
    }
}

nonisolated struct AccountHistoryCursor: Equatable {
    let max, viewAt: Int
}

nonisolated struct AccountVideoEntryPage {
    let entries: [AccountVideoEntry]
    let hasMore: Bool
    let nextHistoryCursor: AccountHistoryCursor?
}
nonisolated enum SharedAccountLibraryRequests {
    static let historyPath = "/x/web-interface/history/cursor"
    static let watchLaterPath = "/x/v2/history/toview"
    static let foldersPath = "/x/v3/fav/folder/created/list-all"
    static let folderPath = "/x/v3/fav/resource/list"
    static func historyQuery(cursor: AccountHistoryCursor?, pageSize: Int) -> [String: String] {
        ["type": "archive", "ps": String(pageSize), "max": String(cursor?.max ?? 0),
         "view_at": String(cursor?.viewAt ?? 0)]
    }
    static func folderQuery(folderID: Int, page: Int, pageSize: Int) -> [String: String] {
        ["media_id": String(folderID), "pn": String(page), "ps": String(pageSize), "keyword": "", "order": "mtime",
            "type": "0", "tid": "0", "platform": "web"]
    }
    static func historyPage(payload: DynamicJSONValue?, cursor: AccountHistoryCursor?) -> AccountVideoEntryPage {
        let entries = payload?.accountVideoEntries ?? []
        let serverCursor = payload?.objectValueForDynamicParsing?["cursor"]?.objectValueForDynamicParsing.flatMap {
            c -> AccountHistoryCursor? in
            guard let max = c["max"]?.intValueForDynamicParsing,
                  let viewAt = (c["view_at"] ?? c["viewAt"])?.intValueForDynamicParsing else { return nil }
            return AccountHistoryCursor(max: max, viewAt: viewAt)
        }
        let lastCursor = entries.last.flatMap { last -> AccountHistoryCursor? in
            guard let aid = last.aid, aid > 0 else { return nil }
            let viewAt = Int(last.savedAt.timeIntervalSince1970)
            return viewAt > 0 ? AccountHistoryCursor(max: aid, viewAt: viewAt) : nil
        }
        let next = lastCursor ?? serverCursor
        return .init(entries: entries, hasMore: !entries.isEmpty && next.map { $0 != cursor && $0.viewAt > 0 } == true,
                     nextHistoryCursor: next)
    }
}
