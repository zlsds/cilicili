import CoreGraphics
import Foundation
import os

nonisolated struct UploaderProfile: Hashable {
    let card: UploaderCard?
    let follower: Int?
    let following: Bool?
    let likeNum, archiveCount: Int?
    nonisolated var visibleFollowerCount: Int? { follower ?? card?.fans }
    nonisolated var visibleFollowingCount: Int? { card?.attention }
    nonisolated var visibleLikeCount: Int? { likeNum ?? card?.likes?.likeNum }
    nonisolated var visibleArchiveCount: Int? { archiveCount }
    nonisolated var hasVisibleStats: Bool {
        visibleFollowerCount != nil || visibleFollowingCount != nil || visibleLikeCount != nil
            || visibleArchiveCount != nil
    }
    nonisolated var hasProfileContent: Bool { hasVisibleStats || card?.hasProfileContent == true || following != nil }
    func merged(with other: UploaderProfile?) -> UploaderProfile {
        guard let other else { return self }
        return UploaderProfile(card: card?.merged(with: other.card) ?? other.card,
            follower: other.follower ?? follower, following: other.following ?? following,
            likeNum: other.likeNum ?? likeNum, archiveCount: other.archiveCount ?? archiveCount)
    }
}

nonisolated extension UploaderProfile: Decodable {
    enum CodingKeys: String, CodingKey {
        case card, follower, following, fans, relation, likes, archive, isFollowed = "is_followed"
        case likeNum = "like_num", archiveCount = "archive_count"
    }
    init(from card: UploaderCard, archiveCount: Int? = nil) {
        self.init(card: card, follower: card.fans, following: card.relation?.isFollowing, likeNum: card.likes?.likeNum,
            archiveCount: archiveCount)
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        card = try c.opt(.card) ?? UploaderCard(from: decoder)
        follower = c.lossyInt(.follower, .fans) ?? card?.fans
        following = card?.relation?.isFollowing ?? (c.soft(.relation) as UploaderRelationState?)?.isFollowing
            ?? c.lossyBool(.isFollowed, .following)
        let likes: UploaderLikes? = try c.opt(.likes)
        likeNum = c.lossyInt(.likeNum) ?? likes?.likeNum ?? card?.likes?.likeNum
        let archive: UploaderArchiveStats? = try c.opt(.archive)
        archiveCount = c.lossyInt(.archiveCount) ?? archive?.count
    }
}

nonisolated struct UploaderViewerRelation: Decodable, Hashable {
    let following: Bool?
    enum CodingKeys: String, CodingKey { case attribute, special }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let attribute = c.lossyInt(.attribute) {
            following = attribute > 0 && attribute != 128
        } else if let special = c.lossyInt(.special) {
            following = special > 0
        } else { following = nil }
    }
    nonisolated var profilePatch: UploaderProfile {
        UploaderProfile(card: nil, follower: nil, following: following, likeNum: nil, archiveCount: nil)
    }
}

nonisolated struct UploaderCard: Decodable, Hashable {
    let mid: Int?
    let name, face, sign: String?
    let fans, attention: Int?
    let relation: UploaderRelationState?
    let likes: UploaderLikes?
    enum CodingKeys: String, CodingKey { case mid, name, face, sign, fans, attention, friend, relation, likes }
    init(mid: Int?, name: String?, face: String?, sign: String?, fans: Int?, attention: Int?,
        relation: UploaderRelationState? = nil, likes: UploaderLikes? = nil) {
        self.mid = mid
        self.name = name
        self.face = face
        self.sign = sign
        self.fans = fans
        self.attention = attention
        self.relation = relation
        self.likes = likes
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mid = c.lossyInt(.mid)
        name = try c.opt(.name)
        face = try c.opt(.face)
        sign = try c.opt(.sign)
        fans = c.lossyInt(.fans)
        attention = c.lossyInt(.attention, .friend)
        relation = try c.opt(.relation)
        likes = try c.opt(.likes)
    }
    func merged(with other: UploaderCard?) -> UploaderCard {
        guard let other else { return self }
        return UploaderCard(mid: mid ?? other.mid, name: name ?? other.name, face: face ?? other.face,
            sign: sign ?? other.sign, fans: other.fans ?? fans, attention: other.attention ?? attention,
            relation: other.relation ?? relation, likes: other.likes ?? likes)
    }
    nonisolated var hasProfileContent: Bool {
        mid != nil || name?.isEmpty == false || face?.isEmpty == false || sign?.isEmpty == false || fans != nil
            || attention != nil || relation != nil || likes?.likeNum != nil
    }
}

nonisolated struct UploaderRelationState: Decodable, Hashable {
    let isFollowing, isFollowedByUploader: Bool?
    let status, attribute: Int?
    enum CodingKeys: String, CodingKey { case isFollow = "is_follow", isFollowed = "is_followed", status, attribute }
    init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer() {
            if let value = try? single.decode(Int.self) {
                isFollowing = value > 0 && value != 128
                isFollowedByUploader = nil
                status = value
                attribute = nil
                return
            }
            if let value = try? single.decode(Bool.self) {
                isFollowing = value
                isFollowedByUploader = nil
                status = nil
                attribute = nil
                return
            }
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        status = c.lossyInt(.status)
        attribute = c.lossyInt(.attribute)
        isFollowedByUploader = c.lossyBool(.isFollowed)
        if let isFollow = c.lossyBool(.isFollow) {
            isFollowing = isFollow
        } else if let v = status ?? attribute {
            isFollowing = v > 0 && v != 128
        } else { isFollowing = isFollowedByUploader }
    }
}

nonisolated struct UploaderLikes: Hashable {
    let likeNum: Int?
}

nonisolated extension UploaderLikes: Decodable {
    enum CodingKeys: String, CodingKey { case likeNum = "like_num", count, likes }
    init(from decoder: Decoder) throws {
        if let value = try? decoder.singleValueContainer().decode(Int.self) {
            likeNum = value
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        likeNum = c.lossyInt(.likeNum, .count, .likes)
    }
}

nonisolated struct UploaderArchiveStats: Decodable, Hashable {
    let count: Int?
    enum CodingKeys: String, CodingKey { case count, item, items, archiveCount = "archive_count" }
    init(from decoder: Decoder) throws {
        if let value = try? decoder.singleValueContainer().decode(Int.self) {
            count = value
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let list: [DynamicJSONValue]? = c.soft(.item, .items)
        count = c.lossyInt(.count, .archiveCount) ?? list?.count
    }
}

nonisolated struct UploaderRelationStat: Decodable, Hashable {
    let following, follower: Int?
    enum CodingKeys: String, CodingKey { case following, follower }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        following = c.lossyInt(.following)
        follower = c.lossyInt(.follower)
    }
    nonisolated var profilePatch: UploaderProfile {
        UploaderProfile(
            card: UploaderCard(mid: nil, name: nil, face: nil, sign: nil, fans: follower, attention: following),
            follower: follower, following: nil, likeNum: nil, archiveCount: nil)
    }
}

nonisolated struct UploaderUpStat: Decodable, Hashable {
    let likes, archiveCount: Int?
    enum CodingKeys: String, CodingKey {
        case likes, like, archive, likeNum = "like_num", archiveCount = "archive_count"
    }
    enum ArchiveCodingKeys: String, CodingKey { case count }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        likes = c.lossyInt(.likes, .like, .likeNum)
        let nested = try? c.nestedContainer(keyedBy: ArchiveCodingKeys.self, forKey: .archive)
        archiveCount = c.lossyInt(.archiveCount) ?? nested?.lossyInt(.count) ?? c.soft(.archive)
    }
    nonisolated var profilePatch: UploaderProfile {
        UploaderProfile(card: nil, follower: nil, following: nil, likeNum: likes, archiveCount: archiveCount)
    }
}

nonisolated struct UploaderVideoData: Decodable {
    let list: UploaderVideoList?
    let page: UploaderVideoPageInfo?
}

nonisolated struct UploaderVideoList: Decodable { let vlist: [UploaderVideoItem]? }

nonisolated struct UploaderVideoPageInfo: Decodable, Hashable {
    let count: Int?
    enum CodingKeys: String, CodingKey { case count }
    init(from decoder: Decoder) throws { count = try decoder.container(keyedBy: CodingKeys.self).lossyInt(.count) }
}

nonisolated struct UploaderVideoPageResult: Hashable, Sendable {
    let videos: [VideoItem]
    let totalCount: Int?
    let hasMore: Bool
    let nextCursor: UploaderVideoPageCursor?
}

nonisolated struct UploaderVideoPageCursor: Hashable, Sendable {
    let aid: String?
    let next: Int?
    var isEmpty: Bool { (aid?.isEmpty ?? true) && next == nil }
}

nonisolated struct UploaderAppArchiveData: Decodable {
    let count: Int?
    let item: [UploaderAppArchiveItem]?
    let hasNext: Bool?
    let next: Int?
    enum CodingKeys: String, CodingKey { case count, item, next, hasNext = "has_next" }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        count = c.lossyInt(.count)
        item = try c.opt(.item)
        hasNext = c.lossyBool(.hasNext)
        next = c.lossyInt(.next)
    }
    nonisolated func pageCursor() -> UploaderVideoPageCursor? {
        let cursor = UploaderVideoPageCursor(aid: item?.last?.param, next: next)
        return cursor.isEmpty ? nil : cursor
    }
}

nonisolated struct UploaderAppArchiveItem: Decodable, Hashable {
    let title: String
    let cover, param, uri, bvid: String?
    let cid, duration: Int?
    let length, author: String?
    let play, danmaku, pubdate: Int?
    let isChargingExclusive: Bool
    enum CodingKeys: String, CodingKey {
        case title, cover, param, uri, bvid, duration, length, author, play, danmaku, ctime, pubdate, badge
        case cid = "first_cid", publishTime = "publish_time", isUpowerExclusive = "is_upower_exclusive"
        case isUpowerPlay = "is_upower_play", isChargeVideo = "is_charge_video", isChargingArc = "is_charging_arc"
        case chargingPay = "charging_pay", elecArcType = "elec_arc_type"
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = c.lossyStr(.title) ?? "Untitled"
        cover = c.lossyStr(.cover)
        param = c.lossyStr(.param)
        uri = c.lossyStr(.uri)
        bvid = c.lossyStr(.bvid)
        cid = c.lossyInt(.cid)
        length = c.lossyStr(.length)
        duration = c.lossyInt(.duration) ?? parseColonDurationSeconds(length)
        author = c.lossyStr(.author)
        play = c.lossyInt(.play)
        danmaku = c.lossyInt(.danmaku)
        pubdate = c.lossyInt(.pubdate, .publishTime, .ctime)
        isChargingExclusive = c.anyTruthy(
            .isUpowerExclusive, .isUpowerPlay, .isChargeVideo, .isChargingArc, .chargingPay)
            || (c.lossyInt(.elecArcType) ?? 0) > 0 || VideoItem.isChargingBadgeText(c.lossyStr(.badge))
    }
    func asVideoItem(defaultMID: Int) -> VideoItem? {
        let aid = param.flatMap(Int.init)
        let resolvedBVID = (bvid?.emptyToNil).map(BiliVideoID.canonicalPlayableID)
            ?? BiliVideoID.extractBVID(from: uri) ?? ((aid ?? 0) > 0 ? (BiliVideoID.avToBV(aid!) ?? "av\(aid!)") : "")
        guard !resolvedBVID.isEmpty else { return nil }
        return VideoItem(bvid: resolvedBVID, aid: aid, title: title, pic: cover?.normalizedBiliURL(), desc: nil,
            duration: duration, pubdate: pubdate, owner: VideoOwner(mid: defaultMID, name: author ?? "", face: nil),
            stat: VideoStat(view: play, danmaku: danmaku, reply: nil, like: nil, coin: nil, favorite: nil), cid: cid,
            pages: nil, dimension: nil, isChargingExclusive: isChargingExclusive)
    }
}

nonisolated struct UploaderVideoItem: Decodable, Hashable {
    let bvid: String
    let aid: Int?
    let author: String?
    let mid: Int?
    let title: String
    let pic, description, length: String?
    let pubdate, play, comment, danmaku: Int?
    let isChargingExclusive: Bool
    enum CodingKeys: String, CodingKey {
        case bvid, aid, author, mid, title, pic, description, length, pubdate, created, ctime, play, comment, badge
        case videoReview = "video_review", isChargingArc = "is_charging_arc"
        case isUpowerExclusive = "is_upower_exclusive", isChargeVideo = "is_charge_video"
        case chargingPay = "charging_pay", elecArcType = "elec_arc_type"
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        bvid = try c.opt(.bvid) ?? ""
        aid = c.lossyInt(.aid)
        author = try c.opt(.author)
        mid = c.lossyInt(.mid)
        title = try c.opt(.title) ?? "Untitled"
        pic = try c.opt(.pic)
        description = try c.opt(.description)
        length = try c.opt(.length)
        pubdate = c.lossyInt(.pubdate, .created, .ctime)
        play = c.lossyInt(.play)
        comment = c.lossyInt(.comment)
        danmaku = c.lossyInt(.videoReview)
        isChargingExclusive = c.anyTruthy(.isChargingArc, .isUpowerExclusive, .isChargeVideo, .chargingPay)
            || (c.lossyInt(.elecArcType) ?? 0) > 0 || VideoItem.isChargingBadgeText(c.lossyStr(.badge))
    }
    func asVideoItem(defaultMID: Int) -> VideoItem {
        VideoItem(
            bvid: bvid, aid: aid, title: title, pic: pic?.normalizedBiliURL(), desc: description,
            duration: length.map { parseColonDurationSeconds($0) ?? 0 }, pubdate: pubdate,
            owner: VideoOwner(mid: mid ?? defaultMID, name: author ?? "", face: nil),
            stat: VideoStat(view: play, danmaku: danmaku, reply: comment, like: nil, coin: nil, favorite: nil),
            cid: nil, pages: nil, dimension: nil, isChargingExclusive: isChargingExclusive)
    }
}


nonisolated struct StoryFeedData: Decodable, Sendable {
    let items: [StoryFeedItem]?
}

nonisolated struct StoryFeedPlayerArgs: Decodable, Hashable, Sendable {
    let aid, cid: Int?
    let type: String?
    enum CodingKeys: String, CodingKey { case aid, cid, type }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        aid = c.lossyInt(.aid)
        cid = c.lossyInt(.cid)
        type = c.lossyStr(.type)
    }
}

nonisolated struct StoryFeedItem: Decodable, Hashable, Sendable {
    let bvid, param, goto, cardGoto, title, cover, desc: String?
    let duration, pubdate, idx, displayID: Int?
    let owner: VideoOwner?
    let stat: VideoStat?
    let dimension: VideoDimension?
    let playerArgs: StoryFeedPlayerArgs?
    let hasAdInfo: Bool
    let isChargingExclusive: Bool

    enum CodingKeys: String, CodingKey {
        case bvid, param, goto, title, cover, desc, duration, pubdate, ctime, idx, owner, stat, dimension
        case pubDate = "pub_date", publishTime = "publish_time"
        case cardGoto = "card_goto", displayID = "display_id", playerArgs = "player_args", adInfo = "ad_info"
        case isUpowerExclusive = "is_upower_exclusive", isUpowerPlay = "is_upower_play"
        case isUpowerPreview = "is_upower_preview", isChargeVideo = "is_charge_video"
        case isChargingArc = "is_charging_arc", chargingPay = "charging_pay", elecArcType = "elec_arc_type"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        bvid = c.lossyStr(.bvid)
        param = c.lossyStr(.param)
        goto = c.lossyStr(.goto)
        cardGoto = c.lossyStr(.cardGoto)
        title = c.lossyStr(.title)
        cover = c.lossyStr(.cover)
        desc = c.lossyStr(.desc)
        duration = c.lossyInt(.duration)
        pubdate = c.lossyInt(.pubdate, .pubDate, .publishTime, .ctime).flatMap { $0 > 0 ? $0 : nil }
        idx = c.lossyInt(.idx)
        displayID = c.lossyInt(.displayID)
        owner = try c.opt(.owner)
        stat = try c.opt(.stat)
        dimension = try c.opt(.dimension)
        playerArgs = try c.opt(.playerArgs)
        if c.contains(.adInfo) {
            hasAdInfo = (try? c.decodeNil(forKey: .adInfo)) == false
        } else {
            hasAdInfo = false
        }
        isChargingExclusive = c.anyTruthy(
            .isUpowerExclusive, .isUpowerPlay, .isUpowerPreview, .isChargeVideo, .isChargingArc, .chargingPay)
            || (c.lossyInt(.elecArcType) ?? 0) > 0
    }

    nonisolated var resolvedCardKind: String {
        (cardGoto ?? goto ?? "").lowercased()
    }

    nonisolated var isOrganicVideoCard: Bool {
        guard !hasAdInfo else { return false }
        let blockedTokens = ["ad", "live", "ogv", "pgc", "bangumi", "web", "game", "cm"]
        for rawKind in [goto?.lowercased(), cardGoto?.lowercased()].compactMap({ $0 }) {
            if blockedTokens.contains(where: { rawKind == $0 || rawKind.contains("_\($0)") || rawKind.contains("\($0)_") }) {
                return false
            }
        }
        let kind = resolvedCardKind
        guard kind == "vertical_av" || kind == "av" || kind == "video" else { return false }
        if let playerType = playerArgs?.type?.lowercased(), !playerType.isEmpty, playerType != "av" {
            return false
        }
        return true
    }

    nonisolated func asVideoItem() -> VideoItem? {
        guard isOrganicVideoCard,
            let rawBVID = bvid?.trimmedNil, !rawBVID.isEmpty,
            let bvid = BiliVideoID.canonicalPlayableID(rawBVID) ?? (!rawBVID.isEmpty ? rawBVID : nil),
            let title = title?.trimmedNil, !title.isEmpty
        else { return nil }
        let resolvedAID = playerArgs?.aid ?? param.flatMap { Int($0) }
        return VideoItem(
            bvid: bvid, aid: resolvedAID, title: title, pic: cover?.trimmedNil?.normalizedBiliURL(),
            desc: desc?.trimmedNil, duration: duration, pubdate: pubdate, owner: owner, stat: stat,
            cid: playerArgs?.cid, pages: nil, dimension: dimension, isChargingExclusive: isChargingExclusive)
    }
}

nonisolated struct SearchUserItem: Identifiable, Decodable, Hashable, Sendable {
    var id: Int { mid }
    let mid: Int
    let name: String
    let face, sign: String?
    let fans, videos: Int?
    let officialDescription: String?
    let isFollowing: Bool?
    enum CodingKeys: String, CodingKey {
        case mid, fans, videos, name = "uname", face = "upic", sign = "usign", officialVerify = "official_verify"
        case isFollowing = "is_atten"
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mid = c.lossyInt(.mid) ?? 0
        name = ((c.soft(.name) as String?) ?? "Unknown").removingHTMLTags()
        face = c.soft(.face)
        sign = c.soft(.sign)
        fans = c.lossyInt(.fans)
        videos = c.lossyInt(.videos)
        officialDescription = (c.soft(.officialVerify) as SearchUserOfficialVerify?)?.desc
        isFollowing = c.lossyBool(.isFollowing)
    }
    var owner: VideoOwner { VideoOwner(mid: mid, name: name, face: face?.normalizedBiliURL()) }
}

nonisolated struct SearchUserOfficialVerify: Decodable, Hashable, Sendable { let desc: String? }

nonisolated struct SearchMediaItem: Identifiable, Decodable, Hashable, Sendable {
    var id: String { mediaID.map { "media-\($0)" } ?? seasonID.map { "season-\($0)" } ?? title }
    let mediaID, seasonID: Int?
    let title: String
    let cover, description, typeName, indexShow, rating, stylesText, url, gotoURL: String?
    enum CodingKeys: String, CodingKey {
        case title, cover, url, rating, styles, mediaID = "media_id", seasonID = "season_id", description = "desc"
        case typeName = "season_type_name", indexShow = "index_show", gotoURL = "goto_url"
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mediaID = c.lossyInt(.mediaID)
        seasonID = c.lossyInt(.seasonID)
        title = ((c.soft(.title) as String?) ?? "Untitled").removingHTMLTags()
        cover = c.soft(.cover)
        description = c.soft(.description)
        typeName = c.soft(.typeName)
        indexShow = c.soft(.indexShow)
        rating = (c.soft(.rating) as SearchMediaRating?)?.displayScore ?? c.lossyStr(.rating)
        stylesText = (c.soft(.styles) as [String]?)?.joined(separator: " / ") ?? c.lossyStr(.styles)
        url = c.soft(.url)
        gotoURL = c.soft(.gotoURL)
    }
    var destinationURL: URL? {
        if let destination = [url,
            gotoURL].compactMap({ $0?.emptyToNil?.normalizedBiliURL() }).compactMap(URL.init(string:)).first {
            return destination
        }
        if let seasonID { return URL(string: "https://www.bilibili.com/bangumi/play/ss\(seasonID)") }
        return mediaID.flatMap { URL(string: "https://www.bilibili.com/bangumi/media/md\($0)") }
    }
}

nonisolated struct SearchMediaRating: Decodable, Hashable, Sendable {
    let score: Double?
    enum CodingKeys: String, CodingKey { case score }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        score = c.soft(.score) ?? c.lossyStr(.score).flatMap(Double.init)
    }
    var displayScore: String? { score.map { BiliFormatters.fixedDecimal($0, fractionDigits: 1) } }
}

nonisolated struct SearchArticleItem: Identifiable, Decodable, Hashable, Sendable {
    var id: Int { articleID }
    let articleID: Int
    let title: String
    let description, author: String?
    let imageURLs: [String]
    let view, reply, like, pubTime: Int?
    let url: String?
    enum CodingKeys: String, CodingKey {
        case title, author, view, reply, like, url, articleID = "id", description = "desc", imageURLs = "image_urls"
        case pubTime = "pub_time", pubTimeAlt = "pubdate"
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        articleID = c.lossyInt(.articleID) ?? 0
        title = ((c.soft(.title) as String?) ?? "Untitled").removingHTMLTags()
        description = c.soft(.description)
        author = c.soft(.author)
        imageURLs = ((c.soft(.imageURLs) as [String]?) ?? []).map { $0.normalizedBiliURL() }
        view = c.lossyInt(.view)
        reply = c.lossyInt(.reply)
        like = c.lossyInt(.like)
        pubTime = c.lossyInt(.pubTime, .pubTimeAlt)
        url = c.soft(.url)
    }
    var destinationURL: URL? {
        if let raw = url?.emptyToNil, let destination = URL(string: raw.normalizedBiliURL()) { return destination }
        return articleID > 0 ? URL(string: "https://www.bilibili.com/read/cv\(articleID)") : nil
    }
    var articleRoute: ArticleRoute? {
        let source: ArticleRoute.Source
        if articleID > 0 {
            source = .cv(id: articleID)
        } else if let destinationURL {
            source = ArticleRoute.parseSource(from: destinationURL)
        } else { return nil }
        return ArticleRoute(source: source, title: title, coverURL: imageURLs.first.flatMap(URL.init(string:)),
            authorName: author, commentOID: articleID > 0 ? String(articleID) : nil,
            commentType: articleID > 0 ? 12 : nil, webURL: destinationURL)
    }
}

nonisolated struct SearchSuggestResponse: Decodable, Sendable { let tag: [SearchSuggestItem]? }

nonisolated struct SearchSuggestItem: Identifiable, Decodable, Hashable, Sendable {
    var id: String { value }
    let value: String
    let ref: Int?
    let name: String?
    init(value: String, ref: Int? = nil, name: String? = nil) {
        self.value = value
        self.ref = ref
        self.name = name
    }
}

nonisolated struct HotSearchData: Decodable, Sendable { let trending: HotSearchTrending? }
nonisolated struct HotSearchTrending: Decodable, Sendable { let list: [HotSearchItem]? }

nonisolated struct HotSearchItem: Identifiable, Decodable, Hashable, Sendable {
    var id: String { keyword }
    let keyword: String
    let showName, icon: String?
    enum CodingKeys: String, CodingKey { case keyword, icon, showName = "show_name" }
}

nonisolated private enum BiliImageCacheIdentityMemo {
    private static let limit = 4_096
    private static let cacheLock = OSAllocatedUnfairLock(
        initialState: BoundedLRUDictionary<String, String>(maxCount: limit)
    )
    static func value(for key: String, compute: () -> String) -> String {
        if let cached = cacheLock.withLock({ $0.value(forKey: key) }) { return cached }
        let computed = compute()
        cacheLock.withLock { storage in
            storage.setValue(computed, forKey: key)
        }
        return computed
    }
}


nonisolated extension String {
    func biliCoverThumbnailURL(width: Int = 672, height: Int = 378) -> String {
        let normalized = normalizedBiliURL()
        guard normalized.contains("hdslb.com") else { return normalized }
        let size = RemoteImageQualityPreference.effectiveThumbnailSize(width: width, height: height)
        return normalized.biliResizeSuffixURL(dimensions: "\(size.width)w_\(size.height)h")
    }
    func biliCoverThumbnailURL(fitting size: CGSize, scale: CGFloat, maximumPixelLength: Int = 1280) -> String {
        let resolved = Self.biliProportionalThumbnailPixelSize(
            fitting: size, scale: scale, maximum: maximumPixelLength)
        return biliCoverThumbnailURL(width: resolved.width, height: resolved.height)
    }
    func biliAvatarThumbnailURL(size: Int = 96) -> String {
        let normalized = normalizedBiliURL()
        guard normalized.contains("hdslb.com") else { return normalized }
        let pixelSize = max(48, size)
        return normalized.biliResizeSuffixURL(dimensions: "\(pixelSize)w_\(pixelSize)h")
    }
    func biliImageThumbnailURL(maxSide: Int = 1080) -> String {
        let normalized = normalizedBiliURL()
        guard normalized.contains("hdslb.com") else { return normalized }
        let pixelSize = min(RemoteImageQualityPreference.effectiveMaximumPixelLength(maxSide), 4096)
        return normalized.biliResizeSuffixURL(dimensions: "\(pixelSize)w")
    }
    func biliImageThumbnailURL(fitting size: CGSize, scale: CGFloat, maximumPixelLength: Int = 1280) -> String {
        biliImageThumbnailURL(
            maxSide: Self.biliThumbnailMaxPixelSide(fitting: size, scale: scale,
                maximumPixelLength: maximumPixelLength))
    }
    func biliImageCacheIdentityURLString() -> String {
        BiliImageCacheIdentityMemo.value(for: self) {
            let normalized = normalizedBiliURL()
            guard normalized.contains("hdslb.com") else { return normalized }
            let base = normalized.biliImageCanonicalIdentityBaseURL()
            let hasImageView2 = normalized.contains("imageView2")
            if let atIndex = normalized.firstIndex(of: "@") {
                let parsed = Self.parseAtResizeSuffix(in: normalized, atIndex: atIndex)
                if parsed.isFit0eWebp {
                    return "\(base)#fit\(normalized[atIndex...])"
                }
                if !hasImageView2 {
                    guard parsed.hasAtWidthSuffix else { return base }
                    let bucketSuffix = parsed.pixelBucket.map { "#src-\($0)" } ?? ""
                    if let ratio = parsed.aspectRatio {
                        return "\(base)#crop-\(Int((ratio * 100).rounded()))\(bucketSuffix)"
                    }
                    return "\(base)#fit\(bucketSuffix)"
                }
            }
            guard hasImageView2 else { return base }
            let sourcePixelBucket = normalized.biliImageURLPixelBucket.map { "#src-\($0)" } ?? ""
            if let ratio = normalized.biliImageURLAspectRatio {
                return "\(base)#crop-\(Int((ratio * 100).rounded()))\(sourcePixelBucket)"
            }
            return "\(base)#fit\(sourcePixelBucket)"
        }
    }
    func biliResizeWebPFallbackURLString() -> String? {
        guard contains("hdslb.com"), contains("@"), hasSuffix(".avif") else { return nil }
        return String(dropLast(5)) + ".webp"
    }
    static func biliThumbnailMaxPixelSide(fitting size: CGSize, scale: CGFloat, maximumPixelLength: Int = 1280) -> Int {
        Swift.max(biliThumbnailPixelLength(size.width, scale: scale, maximum: maximumPixelLength),
            biliThumbnailPixelLength(size.height, scale: scale, maximum: maximumPixelLength))
    }
    var biliImageSourceMaxPixelSide: Int? {
        let normalized = normalizedBiliURL()
        var maxSide = 0
        if let atIndex = normalized.firstIndex(of: "@") {
            let parsed = Self.parseAtResizeSuffix(in: normalized, atIndex: atIndex)
            if let w = parsed.width, w > maxSide { maxSide = w }
            if let h = parsed.height, h > maxSide { maxSide = h }
        }
        if normalized.range(of: "/w/", options: .caseInsensitive) != nil
            || normalized.range(of: "/h/", options: .caseInsensitive) != nil
        {
            let pieces = normalized.split(separator: "/")
            for index in pieces.indices {
                let piece = pieces[index]
                let isDimensionKey =
                    piece.utf8.count == 1
                    && (piece.utf8.first == 0x77 || piece.utf8.first == 0x57 || piece.utf8.first == 0x68
                        || piece.utf8.first == 0x48)
                let nextIndex = pieces.index(after: index)
                if isDimensionKey, nextIndex < pieces.endIndex,
                    let value = Int(pieces[nextIndex]), value > maxSide
                {
                    maxSide = value
                }
            }
        }
        return maxSide > 0 ? maxSide : nil
    }
    var biliImageURLPixelBucket: Int? {
        guard let maxSide = biliImageSourceMaxPixelSide else { return nil }
        return ((maxSide + 159) / 160) * 160
    }
    private func biliResizeSuffixURL(dimensions: String) -> String {
        let base = biliImageBaseURL()
        let qualitySuffix = RemoteImageClarityPreset.stored().quality.map { "_\($0)q" } ?? ""
        let formatExtension = Self.asciiHasGIFSuffix(base) ? "webp" : "avif"
        return "\(base)@\(dimensions)\(qualitySuffix).\(formatExtension)"
    }
    @inline(__always) private static func asciiHasGIFSuffix(_ text: String) -> Bool {
        let utf8 = text.utf8
        guard utf8.count >= 4 else { return false }
        let i3 = utf8.index(before: utf8.endIndex)
        let i2 = utf8.index(before: i3)
        let i1 = utf8.index(before: i2)
        let i0 = utf8.index(before: i1)
        let b0 = utf8[i0], b1 = utf8[i1], b2 = utf8[i2], b3 = utf8[i3]
        return b0 == 0x2E
            && (b1 == 0x67 || b1 == 0x47)
            && (b2 == 0x69 || b2 == 0x49)
            && (b3 == 0x66 || b3 == 0x46)
    }
    private static func biliThumbnailPixelLength(_ points: CGFloat, scale: CGFloat, minimum: Int = 96, maximum: Int)
        -> Int {
        let safePoints = (points.isFinite && points > 0) ? Swift.max(points, 1) : 1
        let safeScale = (scale.isFinite && scale > 0) ? Swift.max(scale, 1) : 1
        let maxBound = Swift.max(maximum, minimum)
        // Bucket in points before scaling so small layout jitters share remote thumbnails.
        let pointQuantum: CGFloat = 16
        let bucketedPoints = (safePoints / pointQuantum).rounded(.up) * pointQuantum
        let product = bucketedPoints * safeScale
        guard product.isFinite else {
            return Swift.min(Swift.max(maxBound, minimum), maximum)
        }
        let rounded = Swift.min(product.rounded(.up), CGFloat(maxBound))
        let scaled = Int(rounded)
        return Swift.min(Swift.max(((scaled + 15) / 16) * 16, minimum), maximum)
    }
    static func biliProportionalThumbnailPixelSize(
        fitting size: CGSize, scale: CGFloat, minimum: Int = 96, maximum: Int
    ) -> (width: Int, height: Int) {
        let safeScale = (scale.isFinite && scale > 0) ? Swift.max(scale, 1) : 1
        let safeWidth = (size.width.isFinite && size.width > 0) ? Swift.max(size.width, 1) : 1
        let safeHeight = (size.height.isFinite && size.height > 0) ? Swift.max(size.height, 1) : 1
        let rawWidth = safeWidth * safeScale
        let rawHeight = safeHeight * safeScale
        let maxBound = CGFloat(Swift.max(maximum, minimum))
        if !rawWidth.isFinite || !rawHeight.isFinite {
            let maxDim = Swift.max(safeWidth, safeHeight)
            let factor = maxBound / maxDim
            let targetWidth = Swift.min(
                Swift.max(Int((safeWidth * factor).rounded()), minimum), maximum)
            let targetHeight = Swift.min(
                Swift.max(Int((safeHeight * factor).rounded()), minimum), maximum)
            return (targetWidth, targetHeight)
        }
        let maxRaw = Swift.max(rawWidth, rawHeight)
        if maxRaw >= maxBound {
            let factor = maxBound / maxRaw
            let scaledW = rawWidth * factor
            let scaledH = rawHeight * factor
            let targetWidth = scaledW.isFinite
                ? Swift.min(Swift.max(Int(scaledW.rounded()), minimum), maximum)
                : maximum
            let targetHeight = scaledH.isFinite
                ? Swift.min(Swift.max(Int(scaledH.rounded()), minimum), maximum)
                : maximum
            return (targetWidth, targetHeight)
        }
        return (
            biliThumbnailPixelLength(safeWidth, scale: safeScale, minimum: minimum, maximum: maximum),
            biliThumbnailPixelLength(safeHeight, scale: safeScale, minimum: minimum, maximum: maximum)
        )
    }
    private func biliImageCanonicalIdentityBaseURL() -> String {
        let base = biliImageBaseURL()
        if base.hasPrefix("https://i1.hdslb.com/") {
            return "https://i0.hdslb.com/" + base.dropFirst("https://i1.hdslb.com/".count)
        }
        if base.hasPrefix("https://i2.hdslb.com/") {
            return "https://i0.hdslb.com/" + base.dropFirst("https://i2.hdslb.com/".count)
        }
        return base
    }

}


nonisolated struct SearchLiveRoomItem: Identifiable, Decodable, Hashable, Sendable {
    let roomID, uid: Int
    let uname: String
    let uface: String?
    let title: String
    let cover, userCover: String?
    let online: Int?
    let cateName: String?
    let liveStatus: Int?
    var id: Int { roomID }
    enum CodingKeys: String, CodingKey {
        case uid, uname, uface, title, cover, online, roomID = "roomid", userCover = "user_cover"
        case cateName = "cate_name", liveStatus = "live_status"
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        roomID = c.soft(.roomID) ?? 0
        uid = c.soft(.uid) ?? 0
        uname = (c.soft(.uname) as String?)?.removingHTMLTags() ?? ""
        uface = c.soft(.uface)
        title = (c.soft(.title) as String?)?.removingHTMLTags() ?? ""
        cover = c.soft(.cover)
        userCover = c.soft(.userCover)
        online = c.soft(.online)
        cateName = (c.soft(.cateName) as String?)?.removingHTMLTags()
        liveStatus = c.soft(.liveStatus)
    }
    var resolvedCoverURL: URL? {
        [userCover, cover, uface].compactMap { $0?.emptyToNil }.first.flatMap { URL(string: $0.normalizedBiliURL()) }
    }
    func asLiveRoom() -> LiveRoom {
        LiveRoom(roomID: roomID, title: title, uname: uname, uid: uid, face: uface, cover: userCover ?? cover ?? "",
            keyframe: nil, online: online, areaName: cateName, parentAreaName: nil, liveStatus: liveStatus ?? 1)
    }
}
