import Foundation
import CoreGraphics

nonisolated enum RecommendationFeedbackKind: String, Codable, Sendable {
    case dislike, feedback
    var requestKey: String { self == .dislike ? "reason_id" : "feedback_id" }
}

nonisolated struct RecommendationFeedbackReason: Codable, Hashable, Sendable, Identifiable {
    let id: Int?
    let name, toast: String?
    var isValid: Bool { id != nil && name?.trimmedNil != nil }
    enum CodingKeys: String, CodingKey { case id, name, toast }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.lossyInt(.id)
        name = try c.opt(.name)
        toast = try c.opt(.toast)
    }
}

nonisolated struct RecommendationThreePoint: Codable, Hashable, Sendable {
    let type: String?
    let reasons: [RecommendationFeedbackReason]?
}

nonisolated struct HomeRecommendationFeedbackMetadata: Codable, Hashable, Sendable {
    let goto: String
    let targetID: Int
    let threePointV2: [RecommendationThreePoint]
    func reasons(for kind: RecommendationFeedbackKind) -> [RecommendationFeedbackReason] {
        var seen = Set<Int>()
        return threePointV2.filter { $0.type == kind.rawValue }.flatMap { $0.reasons ?? [] }
            .filter { $0.isValid && seen.insert($0.id!).inserted }
    }
    var hasReasons: Bool { !reasons(for: .dislike).isEmpty || !reasons(for: .feedback).isEmpty }
}

nonisolated struct VideoItem: Identifiable, Decodable, Hashable, Sendable {
    nonisolated var id: String { bvid }
    let bvid: String
    let aid: Int?
    let title: String
    let pic, desc: String?
    let duration, pubdate: Int?
    let owner: VideoOwner?
    let stat: VideoStat?
    let cid: Int?
    let pages: [VideoPage]?
    let dimension: VideoDimension?
    let historyResumeTime: TimeInterval?
    let historyCID: Int?
    let recommendReason: String?
    let recommendationFeedback: HomeRecommendationFeedbackMetadata?
    let pgcSeasonID, pgcEpisodeID: Int?
    let ugcSeason: UgcSeason?
    let isChargingExclusive: Bool
    /// The platform's notice under the title, such as 含AI生成内容 (`argue_info.argue_msg` of the view API).
    let contentNotice: String?
    let prefersPGCPlaceholder: Bool
    let staff: [VideoStaffMember]?
    enum CodingKeys: String, CodingKey {
        case bvid, aid, title, pic, desc, duration, pubdate, owner, stat, cid, pages, dimension, historyResumeTime
        case argueInfo = "argue_info", staff
        case historyCID, recommendReason, recommendationFeedback, pgcSeasonID, pgcEpisodeID, ugcSeason = "ugc_season"
        case redirectURL = "redirect_url", snakeSeasonID = "season_id", snakeEpisodeID = "ep_id", epid
        case isChargingExclusive, isUpowerExclusive = "is_upower_exclusive", isUpowerPlay = "is_upower_play"
        case isUpowerPreview = "is_upower_preview", isChargeVideo = "is_charge_video"
        case isChargingArc = "is_charging_arc", chargingPay = "charging_pay", elecArcType = "elec_arc_type"
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        bvid = try c.req(.bvid)
        aid = CatalogMetadata.positive(c.lossyInt(.aid))
        title = try c.req(.title)
        pic = try c.opt(.pic)
        desc = try c.opt(.desc)
        duration = CatalogMetadata.duration(c.lossyStr(.duration))
        pubdate = CatalogMetadata.publication(c.lossyInt(.pubdate))
        owner = try c.opt(.owner)
        stat = try c.opt(.stat)
        cid = CatalogMetadata.positive(c.lossyInt(.cid))
        pages = try c.opt(.pages)
        dimension = try c.opt(.dimension)
        historyResumeTime = try c.opt(.historyResumeTime)
        historyCID = try c.opt(.historyCID)
        recommendReason = try c.opt(.recommendReason)
        recommendationFeedback = try c.opt(.recommendationFeedback)
        ugcSeason = try c.opt(.ugcSeason)
        let storedEpisodeID: Int? = try c.opt(.pgcEpisodeID)
        let storedSeasonID: Int? = try c.opt(.pgcSeasonID)
        let redirectURL: String? = try c.opt(.redirectURL)
        // A collection or season landing page is not evidence for a particular episode.
        let redirect = redirectURL.flatMap { URL(string: $0) }
        let isHTTPScheme = ["http", "https"].contains(redirect?.scheme?.lowercased() ?? "")
        let routeEpisodeID = ugcSeason == nil && isHTTPScheme
            ? BiliSharedPGCRoute.routeID(in: redirect, prefix: "ep") : nil
        let apiEpisodeID = ugcSeason == nil ? c.lossyInt(.snakeEpisodeID, .epid) : nil
        let rawEpisodeID = storedEpisodeID ?? apiEpisodeID ?? routeEpisodeID
        let resolvedEpisodeID = (rawEpisodeID ?? 0) > 0 ? rawEpisodeID : nil
        pgcEpisodeID = resolvedEpisodeID
        let seasonID = c.lossyInt(.snakeSeasonID)
        let episodeCameFromPayloadOrRedirect =
            storedEpisodeID == nil
            && resolvedEpisodeID != nil
            && (resolvedEpisodeID == apiEpisodeID || resolvedEpisodeID == routeEpisodeID)
        let borrowedSeasonID =
            episodeCameFromPayloadOrRedirect && (seasonID ?? 0) > 0 ? seasonID : nil
        let rawSeasonID = storedSeasonID ?? borrowedSeasonID
        pgcSeasonID = (rawSeasonID ?? 0) > 0 ? rawSeasonID : nil
        isChargingExclusive = c.anyTruthy(.isChargingExclusive, .isUpowerExclusive, .isUpowerPlay, .isUpowerPreview,
            .isChargeVideo, .isChargingArc, .chargingPay) || (c.lossyInt(.elecArcType) ?? 0) > 0
            || Self.isChargingBadgeText(recommendReason)
        contentNotice = (try? c.decodeIfPresent(VideoArgueInfo.self, forKey: .argueInfo))?.message?.trimmedNil
        prefersPGCPlaceholder = false
        var validStaff: [VideoStaffMember] = []
        if var staffContainer = try? c.nestedUnkeyedContainer(forKey: .staff) {
            while !staffContainer.isAtEnd {
                let beforeIndex = staffContainer.currentIndex
                if let memberDecoder = try? staffContainer.superDecoder() {
                    if let member = try? VideoStaffMember(from: memberDecoder), member.isValid {
                        validStaff.append(member)
                    }
                }
                if staffContainer.currentIndex == beforeIndex {
                    break
                }
            }
        }
        staff = validStaff.isEmpty ? nil : validStaff
    }
    init(bvid: String, aid: Int?, title: String, pic: String?, desc: String?, duration: Int?, pubdate: Int?,
        owner: VideoOwner?, stat: VideoStat?, cid: Int?, pages: [VideoPage]?, dimension: VideoDimension?,
        historyResumeTime: TimeInterval? = nil, historyCID: Int? = nil, recommendReason: String? = nil,
        recommendationFeedback: HomeRecommendationFeedbackMetadata? = nil, pgcSeasonID: Int? = nil,
        pgcEpisodeID: Int? = nil, ugcSeason: UgcSeason? = nil, isChargingExclusive: Bool = false,
        contentNotice: String? = nil, prefersPGCPlaceholder: Bool = false, staff: [VideoStaffMember]? = nil) {
        self.contentNotice = contentNotice
        self.prefersPGCPlaceholder = prefersPGCPlaceholder
        self.staff = (staff?.isEmpty == false) ? staff : nil
        self.bvid = bvid
        self.aid = CatalogMetadata.positive(aid)
        self.title = title
        self.pic = pic
        self.desc = desc
        self.duration = CatalogMetadata.positive(duration)
        self.pubdate = CatalogMetadata.publication(pubdate)
        self.owner = owner
        self.stat = stat
        self.cid = CatalogMetadata.positive(cid)
        self.pages = pages
        self.dimension = dimension
        self.historyResumeTime = historyResumeTime
        self.historyCID = historyCID
        self.recommendReason = recommendReason
        self.recommendationFeedback = recommendationFeedback
        self.pgcSeasonID = pgcSeasonID
        self.pgcEpisodeID = pgcEpisodeID
        self.ugcSeason = ugcSeason
        self.isChargingExclusive = isChargingExclusive
    }
    nonisolated var effectiveStaffMembers: [VideoStaffMember] {
        guard let staff, staff.count > 1 else { return [] }
        return staff
    }
    nonisolated var isJointSubmission: Bool { effectiveStaffMembers.count > 1 }
    nonisolated static func pgcRouteID(from redirectURL: String?, prefix: String) -> Int? {
        guard let raw = redirectURL?.trimmedNil else { return nil }
        let lowered = raw.lowercased()
        guard lowered.contains("/bangumi/play/") || lowered.contains("bilibili://pgc/") else { return nil }
        let needle = "/\(prefix.lowercased())"
        var searchStart = lowered.startIndex
        while let range = lowered.range(of: needle, range: searchStart..<lowered.endIndex) {
            var cursor = range.upperBound
            if cursor < lowered.endIndex, lowered[cursor] == "/" {
                cursor = lowered.index(after: cursor)
            }
            let digitStart = cursor
            while cursor < lowered.endIndex, lowered[cursor].isASCII, lowered[cursor].isNumber {
                cursor = lowered.index(after: cursor)
            }
            if cursor > digitStart, let parsed = Int(lowered[digitStart..<cursor]), parsed > 0 {
                return parsed
            }
            searchStart = range.upperBound
        }
        return nil
    }
    nonisolated static func isChargingBadgeText(_ value: String?) -> Bool {
        guard let lower = value?.trimmedNil?.lowercased() else { return false }
        return lower.contains("充电") || lower.contains("upower") || lower.contains("onlyfans") || lower.contains("动态专属")
    }
    nonisolated func mergingFilledValues(from fullDetail: VideoItem) -> VideoItem {
        let mergedOwner = fullDetail.owner.map { owner?.mergingFilledValues(from: $0) ?? $0 } ?? owner
        let mergedDescription = fullDetail.desc?.trimmedNil != nil ? fullDetail.desc
            : (desc?.trimmedNil != nil ? desc : (fullDetail.desc ?? desc))
        let mergedStaff = (fullDetail.staff?.isEmpty == false) ? fullDetail.staff : staff
        return VideoItem(bvid: fullDetail.bvid.isEmpty ? bvid : fullDetail.bvid, aid: fullDetail.aid ?? aid,
            title: fullDetail.title.isEmpty ? title : fullDetail.title, pic: fullDetail.pic ?? pic,
            desc: mergedDescription, duration: CatalogMetadata.positive(fullDetail.duration) ?? duration,
            pubdate: CatalogMetadata.publication(fullDetail.pubdate) ?? pubdate,
            owner: mergedOwner, stat: fullDetail.stat ?? stat, cid: cid ?? fullDetail.cid,
            pages: fullDetail.pages ?? pages, dimension: fullDetail.dimension ?? dimension,
            historyResumeTime: historyResumeTime ?? fullDetail.historyResumeTime,
            historyCID: historyCID ?? fullDetail.historyCID,
            recommendReason: recommendReason ?? fullDetail.recommendReason,
            recommendationFeedback: recommendationFeedback ?? fullDetail.recommendationFeedback,
            pgcSeasonID: pgcSeasonID ?? fullDetail.pgcSeasonID, pgcEpisodeID: pgcEpisodeID ?? fullDetail.pgcEpisodeID,
            ugcSeason: fullDetail.ugcSeason ?? ugcSeason,
            isChargingExclusive: isChargingExclusive || fullDetail.isChargingExclusive,
            contentNotice: fullDetail.contentNotice ?? contentNotice,
            prefersPGCPlaceholder: fullDetail.prefersPGCPlaceholder,
            staff: mergedStaff)
    }
    nonisolated var needsRecommendMetadata: Bool {
        aid != nil && (duration == nil || pubdate == nil)
    }
    /// BVID aliases may canonicalize, but a conflicting positive AID must not be
    /// allowed to fill another card or change its startup identity.
    nonisolated func matchesCatalogIdentity(_ other: VideoItem) -> Bool {
        if let aid, let otherAID = other.aid, aid != otherAID { return false }
        let lhs = BiliVideoID.canonicalPlayableID(bvid)
        let rhs = BiliVideoID.canonicalPlayableID(other.bvid)
        if !lhs.isEmpty, !rhs.isEmpty { return lhs == rhs }
        return aid != nil && aid == other.aid
    }
    /// Preserve fresh recommendation order, feedback and changing statistics;
    /// reuse only missing stable metadata from a proven matching catalog item.
    nonisolated func fillingMissingCatalogMetadata(from other: VideoItem) -> VideoItem {
        guard matchesCatalogIdentity(other) else { return self }
        let stableOwner: VideoOwner? = {
            guard let owner else { return other.owner }
            guard let candidate = other.owner,
                owner.mid <= 0 || candidate.mid <= 0 || owner.mid == candidate.mid else { return owner }
            return VideoOwner(mid: owner.mid > 0 ? owner.mid : candidate.mid,
                name: owner.name.trimmedNil.flatMap { $0 != "Unknown" ? $0 : nil } ?? candidate.name,
                face: owner.face?.trimmedNil ?? candidate.face)
        }()
        let samePart = cid == nil || other.cid == nil || cid == other.cid
        let stableDimension = dimension.flatMap { ($0.width ?? 0) > 0 && ($0.height ?? 0) > 0 ? $0 : nil }
        let otherDimension = other.dimension.flatMap { ($0.width ?? 0) > 0 && ($0.height ?? 0) > 0 ? $0 : nil }
        return VideoItem(bvid: bvid, aid: aid ?? other.aid, title: title,
            pic: pic?.trimmedNil ?? other.pic, desc: desc?.trimmedNil ?? other.desc,
            duration: duration ?? other.duration, pubdate: pubdate ?? other.pubdate,
            owner: stableOwner, stat: stat, cid: cid ?? other.cid, pages: pages ?? (samePart ? other.pages : nil),
            dimension: stableDimension ?? (samePart ? otherDimension : nil), historyResumeTime: historyResumeTime, historyCID: historyCID,
            recommendReason: recommendReason, recommendationFeedback: recommendationFeedback,
            pgcSeasonID: pgcSeasonID ?? other.pgcSeasonID, pgcEpisodeID: pgcEpisodeID ?? other.pgcEpisodeID,
            ugcSeason: ugcSeason ?? other.ugcSeason, isChargingExclusive: isChargingExclusive || other.isChargingExclusive,
            contentNotice: contentNotice ?? other.contentNotice, prefersPGCPlaceholder: prefersPGCPlaceholder,
            staff: staff ?? other.staff)
    }
    nonisolated var isPGCEpisode: Bool {
        if (pgcEpisodeID ?? 0) > 0 || (pgcSeasonID ?? 0) > 0 { return true }
        return bvid.hasPrefix("ep") && Int(bvid.dropFirst(2)) != nil
    }
    nonisolated var usesPGCPlaceholderPresentation: Bool {
        isPGCEpisode || prefersPGCPlaceholder
    }
    nonisolated static func matchesPGCHistoryHint(badge: String?, ownerName: String?) -> Bool {
        if let badge = badge?.trimmedNil,
            ["番剧", "国创", "纪录片", "电影", "电视剧", "综艺"].contains(badge)
        {
            return true
        }
        if let ownerName = ownerName?.trimmedNil,
            ["哔哩哔哩番剧", "哔哩哔哩国创", "哔哩哔哩电影", "哔哩哔哩纪录片", "哔哩哔哩电视剧", "哔哩哔哩综艺", "哔哩哔哩番剧出差"]
                .contains(ownerName)
        {
            return true
        }
        return false
    }
    nonisolated func updatingInteractionCounts(likeDelta: Int = 0, coinDelta: Int = 0, favoriteDelta: Int = 0) -> VideoItem {
        guard likeDelta != 0 || coinDelta != 0 || favoriteDelta != 0, let stat else { return self }
        let updatedStat = stat.updatingInteractionCounts(
            likeDelta: likeDelta, coinDelta: coinDelta, favoriteDelta: favoriteDelta)
        guard updatedStat != stat else { return self }
        return updatingStat(updatedStat)
    }
    nonisolated func updatingStat(_ updatedStat: VideoStat?) -> VideoItem {
        VideoItem(
            bvid: bvid, aid: aid, title: title, pic: pic, desc: desc, duration: duration, pubdate: pubdate,
            owner: owner, stat: updatedStat, cid: cid, pages: pages, dimension: dimension,
            historyResumeTime: historyResumeTime, historyCID: historyCID, recommendReason: recommendReason,
            recommendationFeedback: recommendationFeedback, pgcSeasonID: pgcSeasonID, pgcEpisodeID: pgcEpisodeID,
            ugcSeason: ugcSeason, isChargingExclusive: isChargingExclusive, contentNotice: contentNotice,
            prefersPGCPlaceholder: prefersPGCPlaceholder, staff: staff)
    }
}

/// Co-creator entry in `/x/web-interface/view`'s `staff` array for joint submissions (联合投稿).
nonisolated struct VideoStaffMember: Identifiable, Hashable, Sendable {
    let mid: Int
    let title: String
    let name: String
    let face: String?
    let follower: Int?
    let labelStyle: Int?
    nonisolated var id: String { mid > 0 ? "mid-\(mid)" : "\(title)|\(name)" }
    nonisolated var isValid: Bool { mid > 0 || !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    nonisolated var displayRole: String { title.trimmedNil ?? "联合创作" }
    nonisolated var normalizedFaceURL: String? { face?.trimmedNil?.normalizedBiliURL() }
    nonisolated var owner: VideoOwner {
        VideoOwner(mid: mid, name: name.trimmedNil ?? "UP主", face: normalizedFaceURL)
    }
    nonisolated init(
        mid: Int, title: String, name: String, face: String? = nil, follower: Int? = nil, labelStyle: Int? = nil
    ) {
        self.mid = mid
        self.title = title
        self.name = name
        self.face = face
        self.follower = follower
        self.labelStyle = labelStyle
    }
}

nonisolated extension VideoStaffMember: Decodable {
    enum CodingKeys: String, CodingKey {
        case mid, title, name, face, follower, labelStyle = "label_style"
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mid = c.lossyInt(.mid) ?? 0
        title = c.lossyStr(.title)?.trimmedNil ?? ""
        name = c.lossyStr(.name)?.trimmedNil ?? ""
        face = c.lossyStr(.face)?.trimmedNil
        follower = c.lossyInt(.follower)
        labelStyle = c.lossyInt(.labelStyle)
    }
}

/// `argue_info` of the view API: the notice shown under the title (含AI生成内容, 作者声明, risk warnings).
nonisolated struct VideoArgueInfo: Decodable, Sendable {
    let message: String?
    enum CodingKeys: String, CodingKey { case message = "argue_msg" }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        message = try? c.decodeIfPresent(String.self, forKey: .message)
    }
}

nonisolated struct VideoOwner: Hashable, Sendable {
    let mid: Int
    let name: String
    let face: String?
    nonisolated func mergingFilledValues(from richerOwner: VideoOwner) -> VideoOwner {
        let richerName = richerOwner.name.trimmedNil
        let mergedName = (richerName != nil && richerName != "Unknown") ? richerName! : (name.trimmedNil ?? "Unknown")
        return VideoOwner(mid: richerOwner.mid > 0 ? richerOwner.mid : mid, name: mergedName,
            face: richerOwner.face?.trimmedNil ?? face?.trimmedNil)
    }
}

nonisolated extension VideoOwner: Decodable {
    enum CodingKeys: String, CodingKey { case mid, name, face, avatar, faceURL = "face_url" }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mid = c.lossyInt(.mid) ?? 0
        name = try c.opt(.name) ?? "Unknown"
        face = try c.firstOpt(.face, .avatar, .faceURL)
    }
}

nonisolated struct VideoStat: Decodable, Hashable, Sendable {
    let view, danmaku, reply, like, coin, favorite: Int?
    init(view: Int?, danmaku: Int? = nil, reply: Int?, like: Int?, coin: Int?, favorite: Int?) {
        self.view = view
        self.danmaku = danmaku
        self.reply = reply
        self.like = like
        self.coin = coin
        self.favorite = favorite
    }
    private enum CodingKeys: String, CodingKey { case view, danmaku, reply, like, coin, favorite }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        view = Self.parseCoverCount(c.lossyStr(.view))
        danmaku = Self.parseCoverCount(c.lossyStr(.danmaku))
        reply = Self.parseCoverCount(c.lossyStr(.reply))
        like = Self.parseCoverCount(c.lossyStr(.like))
        coin = Self.parseCoverCount(c.lossyStr(.coin))
        favorite = Self.parseCoverCount(c.lossyStr(.favorite))
    }
    static func parseCoverCount(_ text: String?) -> Int? {
        guard let text else { return nil }
        let count = text.replacingOccurrences(of: ",", with: "")
            .replacingOccurrences(of: "播放", with: "")
            .replacingOccurrences(of: "弹幕", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if count.hasSuffix("万"), let value = Double(count.dropLast()) { return Int(exactly: (value * 10_000).rounded()) }
        if count.hasSuffix("亿"), let value = Double(count.dropLast()) { return Int(exactly: (value * 100_000_000).rounded()) }
        return Int(count)
    }
    func updatingInteractionCounts(likeDelta: Int = 0, coinDelta: Int = 0, favoriteDelta: Int = 0) -> VideoStat {
        VideoStat(
            view: view,
            danmaku: danmaku,
            reply: reply,
            like: like.map { max(0, $0 + likeDelta) },
            coin: coin.map { max(0, $0 + coinDelta) },
            favorite: favorite.map { max(0, $0 + favoriteDelta) })
    }
}

nonisolated struct UgcSeason: Hashable, Sendable {
    let id: Int?
    let title, cover: String?
    let sections: [UgcSeasonSection]?
    var displayTitle: String? { title?.removingHTMLTags().trimmedNil }
    var normalizedCover: String? { cover?.trimmedNil?.normalizedBiliURL() }
    var episodes: [UgcSeasonEpisode] { (sections ?? []).flatMap { $0.episodes ?? [] } }
}

nonisolated extension UgcSeason: Decodable {
    enum CodingKeys: String, CodingKey { case id, title, cover, sections }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.lossyInt(.id)
        title = c.lossyStr(.title)
        cover = c.lossyStr(.cover)
        sections = c.soft(.sections)
    }
}

nonisolated struct UgcSeasonSection: Decodable, Hashable, Sendable {
    let id: Int?
    let title: String?
    let episodes: [UgcSeasonEpisode]?
    enum CodingKeys: String, CodingKey { case id, title, episodes }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.lossyInt(.id)
        title = c.lossyStr(.title)
        episodes = c.soft(.episodes)
    }
}

nonisolated struct UgcSeasonEpisode: Decodable, Hashable, Sendable {
    let id, aid: Int?
    let bvid: String?
    let cid: Int?
    let title, cover: String?
    let duration, pubdate: Int?
    let dimension: VideoDimension?
    let arc: Arc?
    enum CodingKeys: String, CodingKey { case id, aid, bvid, cid, title, cover, duration, pubdate, dimension, arc }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.lossyInt(.id)
        aid = c.lossyInt(.aid)
        bvid = c.lossyStr(.bvid)?.emptyToNil
        cid = c.lossyInt(.cid)
        title = c.lossyStr(.title)
        cover = c.lossyStr(.cover)
        duration = c.lossyInt(.duration)
        pubdate = c.lossyInt(.pubdate)
        dimension = c.soft(.dimension)
        arc = c.soft(.arc)
    }
    nonisolated struct Arc: Decodable, Hashable, Sendable {
        let aid: Int?
        let bvid: String?
        let cid: Int?
        let title, pic: String?
        let duration, pubdate: Int?
        enum CodingKeys: String, CodingKey { case aid, bvid, cid, title, pic, duration, pubdate }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            aid = c.lossyInt(.aid)
            bvid = c.lossyStr(.bvid)?.emptyToNil
            cid = c.lossyInt(.cid)
            title = c.lossyStr(.title)
            pic = c.lossyStr(.pic)
            duration = c.lossyInt(.duration)
            pubdate = c.lossyInt(.pubdate)
        }
    }
    var displayTitle: String {
        title?.removingHTMLTags().trimmedNil ?? arc?.title?.removingHTMLTags().trimmedNil ?? ""
    }
    var durationSeconds: Int? {
        guard let seconds = duration ?? arc?.duration, seconds > 0 else { return nil }
        return seconds > 10_000 ? seconds / 1000 : seconds
    }
    var resolvedCover: String? { (cover?.trimmedNil ?? arc?.pic?.trimmedNil)?.normalizedBiliURL() }
    private var resolvedBVID: String? { bvid?.trimmedNil ?? arc?.bvid }
    private var resolvedCID: Int? {
        if let cid, cid > 0 { return cid }
        if let arcCid = arc?.cid, arcCid > 0 { return arcCid }
        return nil
    }
    var isPlayable: Bool { resolvedBVID?.isEmpty == false && (resolvedCID ?? 0) > 0 }
    func videoItem(in season: UgcSeason) -> VideoItem? {
        guard isPlayable, let bvid = resolvedBVID, let cid = resolvedCID else { return nil }
        return VideoItem(
            bvid: bvid, aid: aid ?? arc?.aid, title: displayTitle, pic: resolvedCover ?? season.normalizedCover,
            desc: nil, duration: durationSeconds, pubdate: pubdate ?? arc?.pubdate, owner: nil, stat: nil, cid: cid,
            pages: [VideoPage(cid: cid, page: 1, part: displayTitle, duration: durationSeconds, dimension: dimension)],
            dimension: dimension, ugcSeason: season)
    }
}

nonisolated enum CatalogMetadata {
    static func positive(_ value: Int?) -> Int? { value.flatMap { $0 > 0 ? $0 : nil } }
    static func duration(_ value: String?) -> Int? {
        guard let value = value?.trimmedNil else { return nil }
        return positive(Int(value)) ?? parseColonDurationSeconds(value)
    }
    /// The ordinary video publication fields are Unix seconds; accept explicit
    /// 13-digit millisecond timestamps too, never interpreting invalid future
    /// values as "just now". The upload timestamp cannot precede the Unix epoch.
    static func publication(_ value: Int?, now: Date = Date()) -> Int? {
        guard let value = positive(value) else { return nil }
        let seconds = value >= 100_000_000_000 ? value / 1_000 : value
        guard seconds > 0, Double(seconds) <= now.timeIntervalSince1970 + 60 else { return nil }
        return seconds
    }
}

nonisolated func parseColonDurationSeconds(_ value: String?) -> Int? {
    guard let value = value?.trimmedNil else { return nil }
    let components = value.split(separator: ":", omittingEmptySubsequences: false)
    guard components.count == 2 || components.count == 3 else { return nil }
    var total = 0
    for (index, component) in components.enumerated() {
        guard !component.isEmpty, component.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
              let number = Int(component), index == 0 || number < 60 else { return nil }
        let (scaled, overflow) = total.multipliedReportingOverflow(by: 60)
        let (next, additionOverflow) = scaled.addingReportingOverflow(number)
        guard !overflow, !additionOverflow else { return nil }
        total = next
    }
    return CatalogMetadata.positive(total)
}

nonisolated struct RecommendFeedData: Decodable, Sendable {
    let item, items: [RecommendFeedItem]?
    let config: RecommendFeedConfig?
    nonisolated var feedItems: [RecommendFeedItem] {
        if let item, !item.isEmpty { return item }
        return items ?? []
    }
    nonisolated func appNextIndexResult(after requestedIndex: Int) -> AppRecommendNextIndexResult {
        if let configIndex = config?.preferredNextIndex { return configIndex }
        if let lastIndex = feedItems.compactMap(\.idx).filter({ $0 > 0 }).last {
            return AppRecommendNextIndexResult(value: lastIndex, source: "item.idx")
        }
        guard !feedItems.isEmpty else { return AppRecommendNextIndexResult(value: nil, source: nil) }
        return AppRecommendNextIndexResult(value: requestedIndex + 1, source: "synthetic")
    }
}

nonisolated struct RecommendFeedConfig: Decodable, Hashable, Sendable {
    let idx, nextIdx, nextIndex, freshIdx, feedIdx, offset: Int?
    nonisolated var preferredNextIndex: AppRecommendNextIndexResult? {
        [
            (idx, "config.idx"), (nextIdx, "config.next_idx"), (nextIndex, "config.next_index"),
            (freshIdx, "config.fresh_idx"), (feedIdx, "config.feed_idx"), (offset, "config.offset"),
        ].compactMap { value, source in
            (value ?? 0) > 0 ? AppRecommendNextIndexResult(value: value, source: source) : nil
        }.first
    }
    enum CodingKeys: String, CodingKey {
        case idx, offset, nextIdx = "next_idx", nextIndex = "next_index", freshIdx = "fresh_idx"
        case freshIndex = "fresh_index", feedIdx = "feed_idx", feedIndex = "feed_index"
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        idx = c.lossyInt(.idx)
        nextIdx = c.lossyInt(.nextIdx)
        nextIndex = c.lossyInt(.nextIndex)
        freshIdx = c.lossyInt(.freshIdx, .freshIndex)
        feedIdx = c.lossyInt(.feedIdx, .feedIndex)
        offset = c.lossyInt(.offset)
    }
}

nonisolated struct RecommendFeedReason: Decodable, Hashable, Sendable {
    let content: String?
    enum CodingKeys: String, CodingKey { case content, text, reason }
    init(from decoder: Decoder) throws {
        if let value = try? decoder.singleValueContainer().decode(String.self) {
            content = value
            return
        }
        content = (try? decoder.container(keyedBy: CodingKeys.self))?.lossyStr(.content, .text, .reason)
    }
}

nonisolated struct RecommendFeedItem: Identifiable, Decodable, Hashable, Sendable {
    nonisolated var id: String { bvid ?? String(aid ?? 0) }
    let idValue, aid: Int?
    let bvid: String?
    let cid: Int?
    let title, pic, cover, uri, param, goto, cardGoto: String?
    let duration, pubdate, idx: Int?
    let owner, ownerInfo: VideoOwner?
    let args: RecommendFeedItemArgs?
    let descButton: RecommendFeedDescButton?
    let desc: String?
    let recommendReason, bottomRecommendReason, topRecommendReason, recommendReasonStyle: RecommendFeedReason?
    let bottomRecommendReasonStyle, topRecommendReasonStyle: RecommendFeedReason?
    let stat: VideoStat?
    let dimension: VideoDimension?
    let threePointV2: [RecommendationThreePoint]?
    let isChargingExclusive: Bool
    nonisolated var resolvedCardKind: String { goto ?? cardGoto ?? "-" }
    nonisolated var isVideoCard: Bool {
        let target = goto ?? cardGoto
        return target == nil || target == "av" || target == "video"
    }
    enum CodingKeys: String, CodingKey {
        case aid, bvid, cid, title, pic, cover, uri, param, goto, idx, duration, pubdate, ctime, owner, args, desc
        case stat, dimension, badge, threePointV2 = "three_point_v2", idValue = "id", cardGoto = "card_goto"
        case ownerInfo = "owner_info", descButton = "desc_button", recommendReason = "rcmd_reason"
        case bottomRecommendReason = "bottom_rcmd_reason", topRecommendReason = "top_rcmd_reason"
        case recommendReasonStyle = "rcmd_reason_style", bottomRecommendReasonStyle = "bottom_rcmd_reason_style"
        case topRecommendReasonStyle = "top_rcmd_reason_style", badgeStyle = "badge_style", coverBadge = "cover_badge"
        case coverLeftBadge = "cover_left_badge", coverRightBadge = "cover_right_badge"
        case isUpowerExclusive = "is_upower_exclusive", isUpowerPlay = "is_upower_play"
        case isUpowerPreview = "is_upower_preview", isChargeVideo = "is_charge_video"
        case isChargingArc = "is_charging_arc", chargingPay = "charging_pay", elecArcType = "elec_arc_type"
        case pubDate = "pub_date", publishTime = "publish_time", coverLeftText1 = "cover_left_text_1"
        case coverLeftText2 = "cover_left_text_2", coverRightText = "cover_right_text", playerArgs = "player_args"
    }
    enum PlayerArgsCodingKeys: String, CodingKey {
        case aid, cid, duration, isUpowerExclusive = "is_upower_exclusive"
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let pa = try? c.nestedContainer(keyedBy: PlayerArgsCodingKeys.self, forKey: .playerArgs)
        idValue = CatalogMetadata.positive(c.lossyInt(.idValue))
        aid = CatalogMetadata.positive(c.lossyInt(.aid)) ?? CatalogMetadata.positive(pa?.lossyInt(.aid))
            ?? idValue ?? CatalogMetadata.positive(c.lossyInt(.param))
        bvid = c.lossyStr(.bvid)?.trimmedNil
        cid = CatalogMetadata.positive(c.lossyInt(.cid)) ?? CatalogMetadata.positive(pa?.lossyInt(.cid))
        title = c.lossyStr(.title)
        pic = c.lossyStr(.pic)
        cover = c.lossyStr(.cover)
        uri = c.lossyStr(.uri)
        param = c.lossyStr(.param)
        goto = c.lossyStr(.goto)
        cardGoto = c.lossyStr(.cardGoto)
        idx = c.lossyInt(.idx)
        duration = CatalogMetadata.duration(c.lossyStr(.duration)) ?? CatalogMetadata.duration(pa?.lossyStr(.duration))
            ?? CatalogMetadata.duration(c.lossyStr(.coverRightText))
        pubdate = CatalogMetadata.publication(c.lossyInt(.pubdate)) ?? CatalogMetadata.publication(c.lossyInt(.pubDate))
            ?? CatalogMetadata.publication(c.lossyInt(.publishTime)) ?? CatalogMetadata.publication(c.lossyInt(.ctime))
        owner = try c.opt(.owner)
        ownerInfo = try c.opt(.ownerInfo)
        args = try c.opt(.args)
        descButton = try c.opt(.descButton)
        desc = c.lossyStr(.desc)
        recommendReason = try c.opt(.recommendReason)
        bottomRecommendReason = try c.opt(.bottomRecommendReason)
        topRecommendReason = try c.opt(.topRecommendReason)
        recommendReasonStyle = try c.opt(.recommendReasonStyle)
        bottomRecommendReasonStyle = try c.opt(.bottomRecommendReasonStyle)
        topRecommendReasonStyle = try c.opt(.topRecommendReasonStyle)
        let stats: VideoStat? = c.soft(.stat)
        let view = stats?.view ?? VideoStat.parseCoverCount(c.lossyStr(.coverLeftText1))
        let danmaku = stats?.danmaku ?? VideoStat.parseCoverCount(c.lossyStr(.coverLeftText2))
        stat = (stats != nil || view != nil || danmaku != nil)
            ? VideoStat(view: view, danmaku: danmaku, reply: stats?.reply, like: stats?.like, coin: stats?.coin,
                favorite: stats?.favorite) : nil
        dimension = try c.opt(.dimension)
        threePointV2 = try c.opt(.threePointV2)
        let badgeStyle: RecommendFeedReason? = c.soft(.badgeStyle)
        let badgeTexts: [String?] = [c.lossyStr(.badge), badgeStyle?.content, c.lossyStr(.coverBadge),
            c.lossyStr(.coverLeftBadge), c.lossyStr(.coverRightBadge), recommendReason?.content,
            bottomRecommendReason?.content, topRecommendReason?.content, recommendReasonStyle?.content,
            bottomRecommendReasonStyle?.content, topRecommendReasonStyle?.content]
        isChargingExclusive = c.anyTruthy(
            .isUpowerExclusive, .isUpowerPlay, .isUpowerPreview, .isChargeVideo, .isChargingArc, .chargingPay)
            || (c.lossyInt(.elecArcType) ?? 0) > 0 || (pa?.anyTruthy(.isUpowerExclusive) ?? false)
            || badgeTexts.contains(where: VideoItem.isChargingBadgeText)
    }
    nonisolated func asVideoItem() -> VideoItem? {
        guard isVideoCard, let title else { return nil }
        let resolvedBVID: String? =
            if let bvid, !bvid.isEmpty { BiliVideoID.canonicalPlayableID(bvid) }
            else if let extracted = BiliVideoID.extractBVID(from: uri) { extracted }
            else if let aid { BiliVideoID.avToBV(aid) ?? "av\(aid)" }
            else { nil }
        guard let resolvedBVID else { return nil }
        let owners = [owner, ownerInfo, args?.owner, descButton?.owner].compactMap { $0 }
        let mergedOwner = owners.isEmpty ? nil : VideoOwner(
            mid: owners.first { $0.mid > 0 }?.mid ?? 0,
            name: owners.compactMap { $0.name.trimmedNil }.first { $0 != "Unknown" } ?? "Unknown",
            face: owners.compactMap { $0.face?.trimmedNil }.first)
        let feedback: HomeRecommendationFeedbackMetadata? = {
            guard let points = threePointV2, !points.isEmpty, let target = cardGoto ?? goto,
                let id = CatalogMetadata.positive(param.flatMap(Int.init)) ?? idValue ?? aid
            else { return nil }
            return HomeRecommendationFeedbackMetadata(goto: target, targetID: id, threePointV2: points)
        }()
        let reason = [
            recommendReason?.content, bottomRecommendReason?.content, topRecommendReason?.content,
            recommendReasonStyle?.content, bottomRecommendReasonStyle?.content, topRecommendReasonStyle?.content,
        ].compactMap { $0?.trimmedNil }.first { $0 != "已关注" && $0 != "新关注" }
        return VideoItem(bvid: resolvedBVID, aid: aid, title: title,
            pic: (pic ?? cover)?.normalizedBiliURL(), desc: desc, duration: duration, pubdate: pubdate,
            owner: mergedOwner, stat: stat, cid: cid, pages: nil, dimension: dimension, recommendReason: reason,
            recommendationFeedback: feedback, isChargingExclusive: isChargingExclusive)
    }
}

nonisolated struct RecommendFeedItemArgs: Decodable, Hashable, Sendable {
    let upID: Int?
    let upName, upFace: String?
    enum CodingKeys: String, CodingKey {
        case mid, uid, uname, name, author, face, avatar, upID = "up_id", upMID = "up_mid", upName = "up_name"
        case upFace = "up_face"
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        upID = c.lossyInt(.upID, .upMID, .mid, .uid)
        upName = c.lossyStr(.upName, .uname, .name, .author)
        upFace = c.lossyStr(.upFace, .face, .avatar)
    }
    nonisolated var owner: VideoOwner? {
        guard upID != nil || upName != nil || upFace != nil else { return nil }
        return VideoOwner(mid: upID ?? 0, name: upName?.trimmedNil ?? "Unknown", face: upFace?.normalizedBiliURL())
    }
}

nonisolated struct RecommendFeedDescButton: Decodable, Hashable, Sendable {
    let text, uri: String?
    enum CodingKeys: String, CodingKey { case text, uri }
    nonisolated var owner: VideoOwner? {
        let trimmedName = text?.trimmedNil
        let mid = Self.mid(from: uri)
        guard mid != nil || trimmedName != nil else { return nil }
        return VideoOwner(mid: mid ?? 0, name: trimmedName ?? "Unknown", face: nil)
    }
    private nonisolated static func mid(from uri: String?) -> Int? {
        guard let uri, !uri.isEmpty else { return nil }
        for prefix in ["space/", "vmid="] {
            if let value = firstUnsignedInteger(after: prefix, in: uri) { return value }
        }
        return nil
    }
    private nonisolated static func firstUnsignedInteger(after prefix: String, in text: String) -> Int? {
        var searchStart = text.startIndex
        while let prefixRange = text.range(of: prefix, range: searchStart..<text.endIndex) {
            var digitEnd = prefixRange.upperBound
            while digitEnd < text.endIndex, text[digitEnd].isASCII, text[digitEnd].isNumber {
                digitEnd = text.index(after: digitEnd)
            }
            if digitEnd > prefixRange.upperBound, let parsed = Int(text[prefixRange.upperBound..<digitEnd]) {
                return parsed
            }
            searchStart = prefixRange.upperBound
        }
        return nil
    }
}

nonisolated struct SearchTypeData<Result: Decodable>: Decodable { let result: [Result]? }

extension SearchTypeData: Sendable where Result: Sendable {}

nonisolated struct SearchVideoItem: Identifiable, Decodable, Hashable, Sendable {
    var id: String { bvid }
    let bvid: String
    let aid: Int?
    let title: String
    let pic, author: String?
    let mid, play, danmaku: Int?
    let duration, description: String?
    let pubdate: Int?
    let isChargingExclusive: Bool
    enum CodingKeys: String, CodingKey {
        case bvid, aid, title, pic, author, mid, play, danmaku, duration, description, pubdate, badge
        case videoReview = "video_review", isChargeVideo = "is_charge_video"
        case isUpowerExclusive = "is_upower_exclusive", isUpowerPlay = "is_upower_play", chargingPay = "charging_pay"
        case elecArcType = "elec_arc_type"
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        bvid = try c.opt(.bvid) ?? ""
        aid = c.lossyInt(.aid)
        title = try c.opt(.title) ?? "Untitled"
        pic = try c.opt(.pic)
        author = try c.opt(.author)
        mid = c.lossyInt(.mid)
        play = c.lossyInt(.play)
        danmaku = c.lossyInt(.danmaku, .videoReview)
        duration = c.lossyStr(.duration)
        description = try c.opt(.description)
        pubdate = c.lossyInt(.pubdate)
        isChargingExclusive = c.anyTruthy(.isChargeVideo, .isUpowerExclusive, .isUpowerPlay, .chargingPay)
            || (c.lossyInt(.elecArcType) ?? 0) > 0 || VideoItem.isChargingBadgeText(c.lossyStr(.badge))
    }
    func asVideoItem() -> VideoItem {
        VideoItem(
            bvid: bvid, aid: aid, title: title.removingHTMLTags(), pic: pic?.normalizedBiliURL(), desc: description,
            duration: CatalogMetadata.duration(duration), pubdate: CatalogMetadata.publication(pubdate),
            owner: VideoOwner(mid: mid ?? 0, name: author ?? "", face: nil),
            stat: VideoStat(view: play, danmaku: danmaku, reply: nil, like: nil, coin: nil, favorite: nil), cid: nil,
            pages: nil, dimension: nil, isChargingExclusive: isChargingExclusive)
    }
}

nonisolated extension String {
    func removingHTMLTags() -> String {
        guard contains("<") else { return self }
        var output = ""
        output.reserveCapacity(utf8.count)
        var cursor = startIndex
        var didStrip = false
        while cursor < endIndex {
            guard let open = self[cursor...].firstIndex(of: "<") else {
                if !didStrip { return self }
                output.append(contentsOf: self[cursor...])
                return output
            }
            let afterOpen = index(after: open)
            if afterOpen < endIndex, let close = self[afterOpen...].firstIndex(of: ">") {
                if close > afterOpen {
                    output.append(contentsOf: self[cursor..<open])
                    cursor = index(after: close)
                    didStrip = true
                    continue
                }
                output.append(contentsOf: self[cursor...close])
                cursor = index(after: close)
            } else {
                if !didStrip { return self }
                output.append(contentsOf: self[cursor...])
                return output
            }
        }
        return didStrip ? output : self
    }
}
nonisolated enum BiliSharedPGCRoute {
    static func routeID(in url: URL?, prefix: String) -> Int? {
        guard let url, let host = url.host?.lowercased(), host == "bilibili.com" || host.hasSuffix(".bilibili.com")
        else { return nil }
        let parts = url.path.split(separator: "/")
        guard parts.count == 3, parts[0] == "bangumi", parts[1] == "play", parts[2].hasPrefix(prefix) else { return nil }
        let digits = parts[2].dropFirst(prefix.count)
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }), let id = Int(digits), id > 0 else {
            return nil
        }
        return id
    }
}

nonisolated struct AppRecommendNextIndexResult: Hashable, Sendable {
    let value: Int?
    let source: String?
}

// Platform-neutral PGC route and response models (moved from the mobile domain).
nonisolated struct PgcSeasonRoute: Hashable, Identifiable, Sendable {
    let seasonID, episodeID: Int?
    let title: String
    let cover: String?
    var id: String { "season:\(seasonID ?? 0):episode:\(episodeID ?? 0)" }
    var episodeSeedVideo: VideoItem? {
        guard let episodeID, episodeID > 0 else { return nil }
        return VideoItem(
            bvid: "ep\(episodeID)", aid: nil, title: title, pic: cover, desc: nil, duration: nil, pubdate: nil,
            owner: nil, stat: nil, cid: nil, pages: nil, dimension: nil, pgcSeasonID: seasonID, pgcEpisodeID: episodeID)
    }
    init(seasonID: Int, title: String, cover: String?) {
        self.seasonID = seasonID
        self.episodeID = nil
        self.title = title
        self.cover = cover?.normalizedBiliURL()
    }
    init(episodeID: Int, seasonID: Int?, title: String, cover: String?) {
        self.episodeID = episodeID
        self.seasonID = seasonID
        self.title = title
        self.cover = cover?.normalizedBiliURL()
    }
    static func routeID(in url: URL?, prefix: String) -> Int? { BiliSharedPGCRoute.routeID(in: url, prefix: prefix) }
    func playbackEpisode(in season: PgcSeasonInfo) -> PgcEpisode? {
        guard let episodeID else { return season.preferredPlaybackEpisode }
        return ([season.episodes] + season.sections.map(\.episodes)).joined().first {
            ($0.epID ?? $0.idValue) == episodeID && $0.videoItem(in: season) != nil
        }
    }
}

nonisolated enum PgcEpisodePlaybackError: LocalizedError {
    case unavailable
    var errorDescription: String? { "该分集不可播放或已失效" }
}

nonisolated struct PgcSeasonInfo: Hashable, Sendable {
    let seasonID, mediaID: Int?
    let title, seasonTitle, subtitle, cover, evaluate: String?
    let episodes: [PgcEpisode]
    let sections: [PgcEpisodeSection]
    let rating: PgcRating?
    let stat: PgcSeasonStat?
    let upInfo: PgcUpInfo?
    let userStatus: PgcUserStatus?
    var displayTitle: String {
        seasonTitle?.removingHTMLTags().trimmedNil ?? title?.removingHTMLTags().trimmedNil ?? "番剧"
    }
    var normalizedCover: String? { cover?.normalizedBiliURL() }
    var owner: VideoOwner? {
        upInfo.map { VideoOwner(mid: $0.mid ?? 0, name: $0.name ?? "番剧", face: $0.avatar?.normalizedBiliURL()) }
    }
    var continueWatchingEpisode: PgcEpisode? {
        guard let lastEpID = userStatus?.progress?.lastEpID else { return nil }
        return allPlayableEpisodes.first { $0.epID == lastEpID || $0.idValue == lastEpID }
    }
    var preferredPlaybackEpisode: PgcEpisode? { continueWatchingEpisode ?? allPlayableEpisodes.first }
    var allPlayableEpisodes: [PgcEpisode] {
        var seen = Set<Int>()
        return (episodes + sections.flatMap(\.episodes)).filter {
            $0.videoItem(in: self) != nil && seen.insert($0.id).inserted
        }
    }
    var selectableEpisodes: [PgcEpisode] { episodes.isEmpty ? allPlayableEpisodes : episodes }
    func withFallbackSeasonID(_ fallbackSeasonID: Int) -> PgcSeasonInfo {
        guard seasonID == nil else { return self }
        return PgcSeasonInfo(seasonID: fallbackSeasonID, mediaID: mediaID, title: title, seasonTitle: seasonTitle,
            subtitle: subtitle, cover: cover, evaluate: evaluate, episodes: episodes, sections: sections,
            rating: rating, stat: stat, upInfo: upInfo, userStatus: userStatus)
    }
}

nonisolated extension PgcSeasonInfo: Decodable {
    enum CodingKeys: String, CodingKey {
        case title, subtitle, cover, evaluate, episodes, rating, stat, sections = "section", seasonID = "season_id"
        case mediaID = "media_id", seasonTitle = "season_title", upInfo = "up_info", userStatus = "user_status"
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        seasonID = c.lossyInt(.seasonID)
        mediaID = c.lossyInt(.mediaID)
        title = c.lossyStr(.title)
        seasonTitle = c.lossyStr(.seasonTitle)
        subtitle = c.lossyStr(.subtitle)
        cover = c.lossyStr(.cover)
        evaluate = c.lossyStr(.evaluate)
        episodes = try c.opt(.episodes) ?? []
        sections = try c.opt(.sections) ?? []
        rating = try c.opt(.rating)
        stat = try c.opt(.stat)
        upInfo = try c.opt(.upInfo)
        userStatus = try c.opt(.userStatus)
    }
}

nonisolated struct PgcEpisodeSection: Decodable, Hashable, Sendable {
    let episodes: [PgcEpisode]
    enum CodingKeys: String, CodingKey { case episodes }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        episodes = try c.opt(.episodes) ?? []
    }
}

nonisolated struct PgcEpisode: Decodable, Hashable, Identifiable, Sendable {
    let idValue, epID, aid: Int?
    let bvid: String?
    let cid: Int?
    let title, longTitle, showTitle, cover, badge: String?
    let duration, pubTime: Int?
    let dimension: VideoDimension?
    enum CodingKeys: String, CodingKey {
        case aid, bvid, cid, title, cover, badge, duration, dimension, idValue = "id", epID = "ep_id"
        case longTitle = "long_title", showTitle = "show_title", pubTime = "pub_time", releaseDate = "release_date"
    }
    var id: Int { epID ?? idValue ?? cid ?? aid ?? 0 }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        idValue = c.lossyInt(.idValue)
        epID = c.lossyInt(.epID)
        aid = c.lossyInt(.aid)
        bvid = c.lossyStr(.bvid)
        cid = c.lossyInt(.cid)
        title = c.lossyStr(.title)
        longTitle = c.lossyStr(.longTitle)
        showTitle = c.lossyStr(.showTitle)
        cover = c.lossyStr(.cover)
        badge = c.lossyStr(.badge)
        duration = c.lossyInt(.duration)
        pubTime = c.lossyInt(.pubTime, .releaseDate)
        dimension = try c.opt(.dimension)
    }
    var displayTitle: String {
        let titleText = title?.removingHTMLTags().trimmedNil
        let longTitleText = longTitle?.removingHTMLTags().trimmedNil
        if let titleText, let longTitleText { return "\(titleText) \(longTitleText)" }
        return longTitleText ?? showTitle?.removingHTMLTags().trimmedNil ?? titleText ?? "分集"
    }
    var durationSeconds: Int? {
        guard let duration, duration > 0 else { return nil }
        return duration > 10_000 ? duration / 1000 : duration
    }
    func videoItem(in season: PgcSeasonInfo, recommendReason: String? = nil) -> VideoItem? {
        guard let cid, cid > 0 else { return nil }
        let episodeID = epID ?? idValue
        let seasonID = season.seasonID
        let routeID = bvid?.trimmedNil ?? episodeID.map { "ep\($0)" } ?? "pgc-\(seasonID ?? 0)-\(cid)"
        return VideoItem(bvid: routeID, aid: aid, title: displayTitle,
            pic: cover?.normalizedBiliURL() ?? season.normalizedCover, desc: season.evaluate?.removingHTMLTags(),
            duration: durationSeconds, pubdate: pubTime, owner: season.owner, stat: season.stat?.videoStat, cid: cid,
            pages: [VideoPage(cid: cid, page: 1, part: displayTitle, duration: durationSeconds, dimension: dimension)],
            dimension: dimension, recommendReason: recommendReason, pgcSeasonID: seasonID, pgcEpisodeID: episodeID)
    }
}

nonisolated struct PgcRating: Decodable, Hashable, Sendable {
    let score: Double?
    var displayScore: String? { score.map { BiliFormatters.fixedDecimal($0, fractionDigits: 1) } }
}

nonisolated struct PgcSeasonStat: Decodable, Hashable, Sendable {
    let views, reply, likes, coins, favorite: Int?
    var videoStat: VideoStat { VideoStat(view: views, reply: reply, like: likes, coin: coins, favorite: favorite) }
}

nonisolated struct PgcUpInfo: Decodable, Hashable, Sendable {
    let mid: Int?
    let name, avatar: String?
    enum CodingKeys: String, CodingKey { case mid, avatar, name = "uname" }
}

nonisolated struct PgcUserStatus: Decodable, Hashable, Sendable {
    let progress: PgcUserProgress?
}

nonisolated struct PgcUserProgress: Decodable, Hashable, Sendable {
    let lastEpID: Int?
    enum CodingKeys: String, CodingKey { case lastEpID = "last_ep_id" }
}

nonisolated struct PgcPlayURLResult: Decodable, Sendable {
    let videoInfo: PlayURLData?
    enum CodingKeys: String, CodingKey { case videoInfo = "video_info" }
}

// Shared standard video completion policy. UI and runtime ownership remain host adapters.
nonisolated enum VideoPlaybackPreferenceStorage {
    static let autoplayEnabledKey = "cc.bili.videoDetail.autoplayEnabled.v1"
    static let playbackOrderKey = "cc.bili.playback.videoPlaybackOrder.v1"
    static func autoplayEnabled(in defaults: UserDefaults = .standard) -> Bool {
        if let value = defaults.object(forKey: autoplayEnabledKey) as? Bool { return value }
        switch (defaults.object(forKey: autoplayEnabledKey) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "1", "true", "yes", "y": return true
        case "0", "false", "no", "n": return false
        default: return true
        }
    }
    static func playbackOrder(in defaults: UserDefaults = .standard) -> VideoPlaybackOrder {
        defaults.string(forKey: playbackOrderKey).flatMap(VideoPlaybackOrder.init(rawValue:)) ?? .pause
    }
}

nonisolated enum VideoPlaybackIdentity {
    static func contentKey(for video: VideoItem) -> String {
        if let episodeID = video.pgcEpisodeID, episodeID > 0 { return "episode:\(episodeID)" }
        let bvid = video.bvid.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !bvid.isEmpty { return "bvid:\(bvid)" }
        if let aid = video.aid, aid > 0 { return "aid:\(aid)" }
        return ""
    }
    static func representsSameVideo(_ lhs: VideoItem, _ rhs: VideoItem) -> Bool {
        if let l = lhs.pgcEpisodeID, l > 0, let r = rhs.pgcEpisodeID, r > 0 { return l == r }
        if let l = lhs.aid, l > 0, let r = rhs.aid, r > 0 { return l == r }
        let lb = lhs.bvid.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let rb = rhs.bvid.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !lb.isEmpty && lb == rb
    }
}

nonisolated enum VideoPlaybackOrder: String, CaseIterable, Identifiable, Sendable {
    case pause, listOrder, singleCycle, listCycle, autoPlayRelated
    var id: String { rawValue }
    var title: String {
        switch self {
        case .pause: "播完暂停"
        case .listOrder: "顺序播放"
        case .singleCycle: "单个循环"
        case .listCycle: "列表循环"
        case .autoPlayRelated: "自动连播"
        }
    }
    var subtitle: String {
        switch self {
        case .pause: "当前视频播完后停在结尾"
        case .listOrder: "依次播放分 P、合集或番剧下一集，到末尾停止"
        case .singleCycle: "当前分 P 或视频播完后从头重复播放"
        case .listCycle: "播完当前列表后从第一集循环，单视频则循环当前"
        case .autoPlayRelated: "依次播完分 P 与合集后，自动连播相关推荐视频"
        }
    }
    var systemImage: String {
        switch self {
        case .pause: "pause.circle"
        case .listOrder: "list.number"
        case .singleCycle: "repeat.1"
        case .listCycle: "repeat"
        case .autoPlayRelated: "play.square.stack"
        }
    }
}

nonisolated enum VideoPlaybackCompletionAction: Equatable {
    case pause, replayCurrent
    case selectPage(VideoPage)
    case selectUgcSeasonEpisode(VideoItem)
    case selectPgcEpisode(VideoItem)
    case selectRelatedVideo(VideoItem)
}

nonisolated enum VideoPlaybackCompletionResolver {
    static func resolve(
        order: VideoPlaybackOrder, detail: VideoItem, selectedCID: Int?, pgcSeasonInfo: PgcSeasonInfo?,
        relatedVideos: [VideoItem], visitedRelatedKeys: Set<String> = []
    ) -> VideoPlaybackCompletionAction {
        switch order {
        case .pause: return .pause
        case .singleCycle: return .replayCurrent
        case .listOrder, .listCycle, .autoPlayRelated: break
        }
        if detail.isPGCEpisode {
            return resolvePgcEpisode(
                order: order, detail: detail, selectedCID: selectedCID, pgcSeasonInfo: pgcSeasonInfo)
        }
        return resolveUgcVideo(
            order: order, detail: detail, selectedCID: selectedCID, relatedVideos: relatedVideos,
            visitedRelatedKeys: visitedRelatedKeys)
    }
    private static func resolvePgcEpisode(
        order: VideoPlaybackOrder, detail: VideoItem, selectedCID: Int?, pgcSeasonInfo: PgcSeasonInfo?
    ) -> VideoPlaybackCompletionAction {
        let fallback: VideoPlaybackCompletionAction = order == .listCycle ? .replayCurrent : .pause
        guard let season = pgcSeasonInfo else { return fallback }
        let playable = season.allPlayableEpisodes
        guard !playable.isEmpty else { return fallback }
        let effectiveCID = selectedCID ?? detail.cid
        let currentEpisodeID = detail.pgcEpisodeID
        guard
            let currentIndex = playable.firstIndex(where: { episode in
                if let currentEpisodeID, episode.epID == currentEpisodeID || episode.idValue == currentEpisodeID {
                    return true
                }
                if let effectiveCID, episode.cid == effectiveCID { return true }
                if let bvid = episode.bvid?.trimmingCharacters(in: .whitespacesAndNewlines), !bvid.isEmpty,
                    bvid.caseInsensitiveCompare(detail.bvid) == .orderedSame
                {
                    return true
                }
                return false
            })
        else { return fallback }
        let nextIndex = currentIndex + 1
        if playable.indices.contains(nextIndex), let nextVideo = playable[nextIndex].videoItem(in: season) {
            return .selectPgcEpisode(nextVideo)
        }
        guard order == .listCycle else { return .pause }
        if playable.count == 1 { return .replayCurrent }
        if let firstVideo = playable.first?.videoItem(in: season) {
            return VideoPlaybackIdentity.representsSameVideo(firstVideo, detail)
                ? .replayCurrent : .selectPgcEpisode(firstVideo)
        }
        return .replayCurrent
    }
    private static func resolveUgcVideo(
        order: VideoPlaybackOrder, detail: VideoItem, selectedCID: Int?, relatedVideos: [VideoItem],
        visitedRelatedKeys: Set<String>
    ) -> VideoPlaybackCompletionAction {
        let pages = detail.pages ?? []
        let effectiveCID = selectedCID ?? detail.cid ?? pages.first?.cid
        if pages.count > 1, let effectiveCID, let currentPageIndex = pages.firstIndex(where: { $0.cid == effectiveCID })
        {
            let nextPageIndex = currentPageIndex + 1
            if pages.indices.contains(nextPageIndex) { return .selectPage(pages[nextPageIndex]) }
        }
        if let season = detail.ugcSeason {
            let seasonVideos = (season.sections ?? []).flatMap { $0.episodes ?? [] }.compactMap {
                $0.videoItem(in: season)
            }
            if !seasonVideos.isEmpty,
                let currentEpisodeIndex = seasonVideos.firstIndex(where: {
                    VideoPlaybackIdentity.representsSameVideo($0, detail)
                })
            {
                let nextEpisodeIndex = currentEpisodeIndex + 1
                if seasonVideos.indices.contains(nextEpisodeIndex) {
                    return .selectUgcSeasonEpisode(seasonVideos[nextEpisodeIndex])
                }
                if order == .listCycle {
                    if seasonVideos.count == 1 {
                        if pages.count > 1, let firstPage = pages.first, firstPage.cid != effectiveCID {
                            return .selectPage(firstPage)
                        }
                        return .replayCurrent
                    }
                    return .selectUgcSeasonEpisode(seasonVideos[0])
                }
                return order == .autoPlayRelated
                    ? nextRelatedAction(
                        detail: detail, relatedVideos: relatedVideos, visitedRelatedKeys: visitedRelatedKeys) : .pause
            }
        }
        switch order {
        case .listCycle:
            if pages.count > 1, let firstPage = pages.first, firstPage.cid != effectiveCID {
                return .selectPage(firstPage)
            }
            return .replayCurrent
        case .autoPlayRelated:
            return nextRelatedAction(
                detail: detail, relatedVideos: relatedVideos, visitedRelatedKeys: visitedRelatedKeys)
        case .listOrder, .pause, .singleCycle: return .pause
        }
    }
    private static func nextRelatedAction(
        detail: VideoItem, relatedVideos: [VideoItem], visitedRelatedKeys: Set<String>
    ) -> VideoPlaybackCompletionAction {
        relatedVideos.first { video in
            let key = VideoPlaybackIdentity.contentKey(for: video)
            return !key.isEmpty && !VideoPlaybackIdentity.representsSameVideo(video, detail)
                && !visitedRelatedKeys.contains(key)
        }.map(VideoPlaybackCompletionAction.selectRelatedVideo) ?? .pause
    }
}


nonisolated enum VideoRecommendationFilterStorage {
    static let minimumDuration="cc.bili.content.recommendMinimumDurationSeconds.v1"
    static let minimumViews="cc.bili.content.recommendMinimumViewCount.v1"
    static let minimumLikeRatio="cc.bili.content.recommendMinimumLikeRatioPercent.v1"
    static let keywords="cc.bili.content.blockedRecommendKeywords.v1"
    static let appliesToRelated="cc.bili.content.appliesRecommendFiltersToRelatedVideos.v1"
    static let blockedUPMIDs="cc.bili.home.blockedUPMIDs.v1"
    static let blockedUPNames="cc.bili.home.blockedUPNames.v1"
    static let durations=[0,30,60,90,120]
    static let views=[0,50,100,500,1000]
    static let likeRatios=[0,1,2,3,4]
    static func normalized(_ value:Int?,supported:[Int])->Int {
        guard let value,supported.contains(value) else{return supported.first ?? 0}
        return value
    }
    static func blockedMIDs(in defaults:UserDefaults = .standard)->Set<Int64> {
        Set((defaults.stringArray(forKey:blockedUPMIDs) ?? []).compactMap(Int64.init).filter{$0>0})
    }
    static func blockedNames(in defaults:UserDefaults = .standard)->[String:String] {
        defaults.dictionary(forKey:blockedUPNames) as? [String:String] ?? [:]
    }
    @discardableResult static func addBlockedMID(_ mid:Int64,name:String?,in defaults:UserDefaults = .standard)->Bool {
        guard mid > 0 else{return false}
        var mids=blockedMIDs(in:defaults)
        let inserted=mids.insert(mid).inserted
        if let trimmed=name?.trimmingCharacters(in:.whitespacesAndNewlines),!trimmed.isEmpty {
            var names=blockedNames(in:defaults)
            names[String(mid)]=trimmed
            defaults.set(names,forKey:blockedUPNames)
        }
        if inserted { defaults.set(mids.sorted().map(String.init),forKey:blockedUPMIDs) }
        return inserted
    }
    @discardableResult static func removeBlockedMID(_ mid:Int64,in defaults:UserDefaults = .standard)->Bool {
        var mids=blockedMIDs(in:defaults)
        guard mids.remove(mid) != nil else{return false}
        var names=blockedNames(in:defaults)
        names.removeValue(forKey:String(mid))
        defaults.set(names,forKey:blockedUPNames)
        defaults.set(mids.sorted().map(String.init),forKey:blockedUPMIDs)
        return true
    }

}

nonisolated enum HomeRecommendationFeedbackPolicy {
    static func isAvailable(mode: HomeFeedMode) -> Bool { mode == .recommend }
    static func filtered(_ videos: [VideoItem], blockedMIDs: Set<Int64>) -> [VideoItem] {
        guard !blockedMIDs.isEmpty else { return videos }
        return videos.filter { video in
            guard let mid = video.owner?.mid else { return true }
            return !blockedMIDs.contains(Int64(mid))
        }
    }
}

nonisolated enum VideoRecommendationFilterContext: Sendable { case feed, related }

nonisolated struct VideoRecommendationFilterConfiguration: Equatable, Sendable {
    let minimumDurationSeconds, minimumViewCount, minimumLikeRatioPercent: Int
    let blockedKeywords: [String]
    let normalizedBlockedKeywords: [String]
    let appliesToRelatedVideos, blocksChargingVideos: Bool
    init(
        minimumDurationSeconds: Int, minimumViewCount: Int, minimumLikeRatioPercent: Int, blockedKeywords: [String],
        appliesToRelatedVideos: Bool, blocksChargingVideos: Bool = false
    ) {
        self.minimumDurationSeconds = minimumDurationSeconds
        self.minimumViewCount = minimumViewCount
        self.minimumLikeRatioPercent = minimumLikeRatioPercent
        self.blockedKeywords = blockedKeywords
        self.normalizedBlockedKeywords = blockedKeywords.map(VideoRecommendationFilter.normalizedKeywordText)
        self.appliesToRelatedVideos = appliesToRelatedVideos
        self.blocksChargingVideos = blocksChargingVideos
    }
    static func stored(defaults:UserDefaults = .standard)->Self {
        let keys=VideoRecommendationFilterStorage.self
        return .init(minimumDurationSeconds:keys.normalized(defaults.object(forKey:keys.minimumDuration) as? Int,supported:keys.durations),
            minimumViewCount:keys.normalized(defaults.object(forKey:keys.minimumViews) as? Int,supported:keys.views),
            minimumLikeRatioPercent:keys.normalized(defaults.object(forKey:keys.minimumLikeRatio) as? Int,supported:keys.likeRatios),
            blockedKeywords:CiliKeywordPreferencePolicy.normalized(defaults.stringArray(forKey:keys.keywords) ?? []),
            appliesToRelatedVideos:defaults.object(forKey:keys.appliesToRelated) as? Bool ?? false,
            blocksChargingVideos:defaults.object(forKey:CiliDynamicFilterStorage.charging) as? Bool ?? false)
    }
    var isRecommendRuleActive: Bool {
        minimumDurationSeconds > 0 || minimumViewCount > 0 || minimumLikeRatioPercent > 0 || !blockedKeywords.isEmpty
    }
    var isActive: Bool { isRecommendRuleActive || blocksChargingVideos }
}

nonisolated enum VideoRecommendationFilter {
    static func filtered(
        _ videos: [VideoItem], configuration: VideoRecommendationFilterConfiguration,
        context: VideoRecommendationFilterContext
    ) -> [VideoItem] {
        guard configuration.isActive else { return videos }
        let appliesRecommendRules =
            configuration.isRecommendRuleActive && (context == .feed || configuration.appliesToRelatedVideos)
        guard appliesRecommendRules || configuration.blocksChargingVideos else { return videos }
        return videos.filter { video in
            if configuration.blocksChargingVideos, video.isChargingExclusive { return false }
            return appliesRecommendRules ? includes(video, configuration: configuration) : true
        }
    }
    static func includes(_ video: VideoItem, configuration: VideoRecommendationFilterConfiguration) -> Bool {
        if configuration.blocksChargingVideos, video.isChargingExclusive { return false }
        if configuration.minimumDurationSeconds > 0, let d = video.duration, d > 0,
            d < configuration.minimumDurationSeconds
        {
            return false
        }
        if configuration.minimumViewCount > 0, let v = video.stat?.view, v >= 0, v < configuration.minimumViewCount {
            return false
        }
        if configuration.minimumLikeRatioPercent > 0, let like = video.stat?.like, let view = video.stat?.view,
            like >= 0, view > 0, like * 100 < configuration.minimumLikeRatioPercent * view
        {
            return false
        }
        if !configuration.normalizedBlockedKeywords.isEmpty {
            let title = normalizedKeywordText(video.title)
            if configuration.normalizedBlockedKeywords.contains(where: { title.contains($0) }) {
                return false
            }
        }
        return true
    }
    static func filteredSearch(_ videos:[VideoItem],blocksChargingVideos:Bool)->[VideoItem] {
        blocksChargingVideos ? videos.filter{!$0.isChargingExclusive}:videos
    }
    static func normalizedKeywordText(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
    }
}
