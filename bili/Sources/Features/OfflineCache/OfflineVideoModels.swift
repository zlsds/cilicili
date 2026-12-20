import CryptoKit
import Foundation

nonisolated enum OfflineCacheStatus: String, Codable, Equatable, Sendable {
    case queued
    case downloading
    case paused
    case completed
    case failed

    var displayTitle: String {
        switch self {
        case .queued: "排队中"
        case .downloading: "下载中"
        case .paused: "已暂停"
        case .completed: "已缓存"
        case .failed: "缓存失败"
        }
    }

    var isActive: Bool {
        self == .queued || self == .downloading
    }
}

nonisolated struct OfflineTrackMetadata: Codable, Equatable, Sendable {
    var relativeFileName: String
    var expectedBytes: Int64?
    var downloadedBytes: Int64
    var codec: String?
    var codecid: Int?
    var bandwidth: Int?
    var width: Int?
    var height: Int?
    var frameRate: String?
    var mimeType: String?
    var initializationRange: String?
    var indexRange: String?
    var etag: String?
    var identityHash: String

    init(
        relativeFileName: String,
        expectedBytes: Int64? = nil,
        downloadedBytes: Int64 = 0,
        codec: String? = nil,
        codecid: Int? = nil,
        bandwidth: Int? = nil,
        width: Int? = nil,
        height: Int? = nil,
        frameRate: String? = nil,
        mimeType: String? = nil,
        initializationRange: String? = nil,
        indexRange: String? = nil,
        etag: String? = nil,
        identityHash: String
    ) {
        self.relativeFileName = relativeFileName
        self.expectedBytes = expectedBytes
        self.downloadedBytes = downloadedBytes
        self.codec = codec
        self.codecid = codecid
        self.bandwidth = bandwidth
        self.width = width
        self.height = height
        self.frameRate = frameRate
        self.mimeType = mimeType
        self.initializationRange = initializationRange
        self.indexRange = indexRange
        self.etag = etag
        self.identityHash = identityHash
    }
}

nonisolated struct OfflineVideoEntry: Codable, Identifiable, Equatable, Sendable {
    static func entryID(bvid: String, cid: Int) -> String {
        "\(bvid)-\(cid)"
    }

    let id: String
    let bvid: String
    let aid: Int?
    let cid: Int
    var title: String
    var partTitle: String?
    var pageIndex: Int
    var pageCount: Int
    var uploaderName: String?
    var uploaderMID: Int?
    var durationSeconds: Int?
    var quality: Int
    var qualityLabel: String
    var audioQuality: Int?
    var dynamicRangeRawValue: String?
    var coverRelativePath: String?
    var hasDanmaku: Bool
    var danmakuSegmentCount: Int
    var status: OfflineCacheStatus
    var errorMessage: String?
    var createdAt: Date
    var updatedAt: Date
    var videoTrack: OfflineTrackMetadata?
    var audioTrack: OfflineTrackMetadata?
    var totalBytes: Int64
    var lastPlaybackPosition: TimeInterval

    init(
        bvid: String,
        aid: Int? = nil,
        cid: Int,
        title: String,
        partTitle: String? = nil,
        pageIndex: Int = 1,
        pageCount: Int = 1,
        uploaderName: String? = nil,
        uploaderMID: Int? = nil,
        durationSeconds: Int? = nil,
        quality: Int,
        qualityLabel: String,
        audioQuality: Int? = nil,
        dynamicRangeRawValue: String? = nil,
        coverRelativePath: String? = nil,
        hasDanmaku: Bool = false,
        danmakuSegmentCount: Int = 0,
        status: OfflineCacheStatus = .queued,
        errorMessage: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        videoTrack: OfflineTrackMetadata? = nil,
        audioTrack: OfflineTrackMetadata? = nil,
        totalBytes: Int64 = 0,
        lastPlaybackPosition: TimeInterval = 0
    ) {
        self.id = Self.entryID(bvid: bvid, cid: cid)
        self.bvid = bvid
        self.aid = aid
        self.cid = cid
        self.title = title
        self.partTitle = partTitle
        self.pageIndex = pageIndex
        self.pageCount = max(1, pageCount)
        self.uploaderName = uploaderName
        self.uploaderMID = uploaderMID
        self.durationSeconds = durationSeconds
        self.quality = quality
        self.qualityLabel = qualityLabel
        self.audioQuality = audioQuality
        self.dynamicRangeRawValue = dynamicRangeRawValue
        self.coverRelativePath = coverRelativePath
        self.hasDanmaku = hasDanmaku
        self.danmakuSegmentCount = danmakuSegmentCount
        self.status = status
        self.errorMessage = errorMessage
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.videoTrack = videoTrack
        self.audioTrack = audioTrack
        self.totalBytes = totalBytes
        self.lastPlaybackPosition = lastPlaybackPosition
    }

    var isCompleted: Bool { status == .completed }

    var dynamicRange: BiliVideoDynamicRange {
        guard let raw = dynamicRangeRawValue, let parsed = BiliVideoDynamicRange(rawValue: raw) else {
            return .sdr
        }
        return parsed
    }

    var downloadedBytes: Int64 {
        let videoDone = videoTrack?.downloadedBytes ?? 0
        let audioDone = audioTrack?.downloadedBytes ?? 0
        return videoDone + audioDone
    }

    var expectedTotalBytes: Int64? {
        let v = videoTrack?.expectedBytes
        let a = audioTrack?.expectedBytes
        if let v, let a { return v + a }
        if audioTrack == nil, let v { return v }
        return nil
    }

    var progressFraction: Double {
        if status == .completed { return 1.0 }
        let downloaded = downloadedBytes
        if let expected = expectedTotalBytes, expected > 0 {
            return min(max(Double(downloaded) / Double(expected), 0), 1)
        }
        if totalBytes > 0 {
            return min(max(Double(downloaded) / Double(totalBytes), 0), 1)
        }
        return 0
    }

    var isMultiPart: Bool {
        pageCount > 1 || (partTitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
    }

    var displaySubtitle: String {
        if let partTitle = partTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !partTitle.isEmpty {
            return "P\(pageIndex) · \(partTitle)"
        }
        return uploaderName ?? bvid
    }

    func toVideoItem(coverFileURL: URL? = nil, siblingPages: [VideoPage]? = nil) -> VideoItem {
        let resolvedPages: [VideoPage]? = {
            if let siblingPages, !siblingPages.isEmpty { return siblingPages }
            return [
                VideoPage(
                    cid: cid,
                    page: pageIndex,
                    part: partTitle,
                    duration: durationSeconds,
                    dimension: nil)
            ]
        }()
        let owner: VideoOwner? = {
            let trimmedName = uploaderName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !trimmedName.isEmpty || (uploaderMID ?? 0) > 0 else { return nil }
            return VideoOwner(
                mid: uploaderMID ?? 0,
                name: trimmedName.isEmpty ? "UP 主" : trimmedName,
                face: nil)
        }()
        return VideoItem(
            bvid: bvid,
            aid: aid,
            title: title,
            pic: coverFileURL?.absoluteString,
            desc: nil,
            duration: durationSeconds,
            pubdate: nil,
            owner: owner,
            stat: nil,
            cid: cid,
            pages: resolvedPages,
            dimension: nil,
            historyResumeTime: lastPlaybackPosition > 0.25 ? lastPlaybackPosition : nil,
            historyCID: cid)
    }
}

nonisolated struct OfflineVideoGroup: Identifiable, Equatable, Sendable {
    var id: String { bvid }
    let bvid: String
    let title: String
    let uploaderName: String?
    let coverRelativePath: String?
    let entries: [OfflineVideoEntry]
    let totalBytes: Int64
    let updatedAt: Date

    var isMultiPart: Bool { entries.count > 1 }
    var primaryEntry: OfflineVideoEntry? { entries.first }
    var hasDanmaku: Bool { entries.contains(where: \.hasDanmaku) }

    var qualitySummary: String {
        guard let first = entries.first else { return "" }
        let labels = Set(entries.map(\.qualityLabel))
        return labels.count == 1 ? first.qualityLabel : "多画质"
    }

    static func grouped(from entries: [OfflineVideoEntry]) -> [OfflineVideoGroup] {
        let groupedDict = Dictionary(grouping: entries, by: \.bvid)
        return groupedDict.compactMap { bvid, groupEntries -> OfflineVideoGroup? in
            let sorted = groupEntries.sorted {
                if $0.pageIndex != $1.pageIndex { return $0.pageIndex < $1.pageIndex }
                return $0.cid < $1.cid
            }
            guard let lead = sorted.first else { return nil }
            let coverPath = sorted.compactMap(\.coverRelativePath).first
            let total = sorted.reduce(Int64(0)) { $0 + $1.totalBytes }
            let latestUpdate = sorted.map(\.updatedAt).max() ?? lead.updatedAt
            return OfflineVideoGroup(
                bvid: bvid,
                title: lead.title,
                uploaderName: lead.uploaderName,
                coverRelativePath: coverPath,
                entries: sorted,
                totalBytes: total,
                updatedAt: latestUpdate)
        }
        .sorted { $0.updatedAt > $1.updatedAt }
    }
}

nonisolated struct OfflineResumeState: Codable, Equatable, Sendable {
    var identityHash: String
    var committedBytes: Int64
    var expectedBytes: Int64?
    var etag: String?
    var updatedAt: Date

    init(
        identityHash: String,
        committedBytes: Int64,
        expectedBytes: Int64? = nil,
        etag: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.identityHash = identityHash
        self.committedBytes = committedBytes
        self.expectedBytes = expectedBytes
        self.etag = etag
        self.updatedAt = updatedAt
    }
}

nonisolated struct OfflineInlineEmoteRecord: Codable, Equatable, Sendable {
    let token: String
    let url: String
    let width: Double?
    let height: Double?
    let size: Int?
    let jumpURL: String?
    let jumpTitle: String?

    init(_ emote: BiliInlineEmote) {
        self.token = emote.token
        self.url = emote.url
        self.width = emote.width
        self.height = emote.height
        self.size = emote.size
        self.jumpURL = emote.jumpURL
        self.jumpTitle = emote.jumpTitle
    }

    func toInlineEmote() -> BiliInlineEmote {
        BiliInlineEmote(
            token: token,
            url: url,
            width: width,
            height: height,
            size: size,
            jumpURL: jumpURL,
            jumpTitle: jumpTitle)
    }
}

nonisolated struct OfflineDanmakuRecord: Codable, Equatable, Sendable {
    let id: String
    let time: TimeInterval
    let mode: Int
    let fontSize: Double
    let color: UInt32
    let colorful: Int
    let text: String
    let senderName: String?
    let inlineEmotes: [String: OfflineInlineEmoteRecord]?
    let isSelfSent: Bool
    let mergedCount: Int

    init(_ item: DanmakuItem) {
        self.id = item.id
        self.time = item.time
        self.mode = item.mode
        self.fontSize = item.fontSize
        self.color = item.color
        self.colorful = item.colorful
        self.text = item.text
        self.senderName = item.senderName
        self.inlineEmotes = item.inlineEmotes.isEmpty ? nil : item.inlineEmotes.mapValues(OfflineInlineEmoteRecord.init)
        self.isSelfSent = item.isSelfSent
        self.mergedCount = item.mergedCount
    }

    func toDanmakuItem() -> DanmakuItem {
        DanmakuItem(
            id: id,
            time: time,
            mode: mode,
            fontSize: fontSize,
            color: color,
            colorful: colorful,
            text: text,
            senderName: senderName,
            inlineEmotes: inlineEmotes?.mapValues { $0.toInlineEmote() } ?? [:],
            isSelfSent: isSelfSent,
            mergedCount: mergedCount)
    }
}

nonisolated enum OfflineDownloadValidationPolicy {
    /// Checks for an ISO BMFF `ftyp` box within the first 64 bytes or an `FLV` header at byte 0.
    static func hasValidMediaMagicHeader(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        let prefix = Array(data.prefix(64))
        // FLV header: 0x46 0x4C 0x56 ("FLV")
        if prefix.count >= 3, prefix[0] == 0x46, prefix[1] == 0x4C, prefix[2] == 0x56 {
            return true
        }
        // MP4/fMP4/M4A: "ftyp" at offset 4 normally, allow anywhere in first 64 bytes
        let ftyp: [UInt8] = [0x66, 0x74, 0x79, 0x70]
        guard prefix.count >= 4 else { return false }
        for idx in 0...(prefix.count - 4) {
            if prefix[idx] == ftyp[0],
               prefix[idx + 1] == ftyp[1],
               prefix[idx + 2] == ftyp[2],
               prefix[idx + 3] == ftyp[3]
            {
                return true
            }
        }
        return false
    }

    /// Parses an HTTP `Content-Range` header (e.g. `"bytes 0-4194303/12345678"` or `"bytes 0-99/*"`)
    /// and verifies that the returned start offset matches `expectedOffset`.
    static func matchesContentRange(_ header: String?, expectedOffset: Int64) -> (start: Int64, total: Int64?)? {
        guard let raw = header?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let lower = raw.lowercased()
        guard lower.hasPrefix("bytes ") else { return nil }
        let body = lower.dropFirst("bytes ".count).trimmingCharacters(in: .whitespaces)
        let slashParts = body.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard slashParts.count == 2 else { return nil }

        let rangePart = slashParts[0].trimmingCharacters(in: .whitespaces)
        let totalPart = slashParts[1].trimmingCharacters(in: .whitespaces)

        let total: Int64?
        if totalPart == "*" {
            total = nil
        } else if let parsedTotal = Int64(totalPart), parsedTotal >= 0 {
            total = parsedTotal
        } else {
            return nil
        }

        let bounds = rangePart.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard bounds.count == 2,
              let start = Int64(bounds[0].trimmingCharacters(in: .whitespaces)),
              let end = Int64(bounds[1].trimmingCharacters(in: .whitespaces)),
              start >= 0,
              end >= start
        else { return nil }

        guard start == expectedOffset else { return nil }
        if let total, end >= total { return nil }
        return (start: start, total: total)
    }

    /// Computes a stable SHA-256 identity hash for a DASH or progressive track while stripping
    /// query strings and fragments (so ephemeral signed CDN URL tokens never invalidate resume state).
    static func computeTrackIdentityHash(
        urlPath: String,
        id: Int?,
        codecs: String?,
        bandwidth: Int?,
        initRange: String?,
        indexRange: String?
    ) -> String {
        let strippedPath: String = {
            if let components = URLComponents(string: urlPath), !components.path.isEmpty {
                return components.path
            }
            let withoutFragment = urlPath.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)[0]
            let withoutQuery = withoutFragment.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)[0]
            if let range = withoutQuery.range(of: "://") {
                let afterScheme = withoutQuery[range.upperBound...]
                if let slashIndex = afterScheme.firstIndex(of: "/") {
                    return String(afterScheme[slashIndex...])
                }
            }
            return String(withoutQuery)
        }()
        let canonical = [
            strippedPath,
            id.map(String.init) ?? "",
            codecs ?? "",
            bandwidth.map(String.init) ?? "",
            initRange ?? "",
            indexRange ?? "",
        ].joined(separator: "|")
        let digest = SHA256.hash(data: Data(canonical.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Reconstructs a `DASHStream` pointing at a local `file://` URL with preserved `SegmentBase`
    /// without mutating `BiliModels.swift`.
    static func reconstructDASHStream(from track: OfflineTrackMetadata, localURL: URL) -> DASHStream? {
        var json: [String: Any] = [
            "baseUrl": localURL.absoluteString,
        ]
        if let bw = track.bandwidth { json["bandwidth"] = bw }
        if let codecs = track.codec { json["codecs"] = codecs }
        if let codecid = track.codecid { json["codecid"] = codecid }
        if let width = track.width { json["width"] = width }
        if let height = track.height { json["height"] = height }
        if let frameRate = track.frameRate { json["frameRate"] = frameRate }
        if let mimeType = track.mimeType { json["mimeType"] = mimeType }
        if let initRange = track.initializationRange, let indexRange = track.indexRange {
            json["SegmentBase"] = [
                "Initialization": initRange,
                "indexRange": indexRange,
            ]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: json) else { return nil }
        return try? JSONDecoder().decode(DASHStream.self, from: data)
    }

    static func reconstructDASHStream(
        from track: OfflineTrackMetadata,
        localURL: URL,
        qualityID: Int?
    ) -> DASHStream? {
        var json: [String: Any] = [
            "baseUrl": localURL.absoluteString,
        ]
        if let qualityID { json["id"] = qualityID }
        if let bw = track.bandwidth { json["bandwidth"] = bw }
        if let codecs = track.codec { json["codecs"] = codecs }
        if let codecid = track.codecid { json["codecid"] = codecid }
        if let width = track.width { json["width"] = width }
        if let height = track.height { json["height"] = height }
        if let frameRate = track.frameRate { json["frameRate"] = frameRate }
        if let mimeType = track.mimeType { json["mimeType"] = mimeType }
        if let initRange = track.initializationRange, let indexRange = track.indexRange {
            json["SegmentBase"] = [
                "Initialization": initRange,
                "indexRange": indexRange,
            ]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: json) else { return nil }
        return try? JSONDecoder().decode(DASHStream.self, from: data)
    }
}
