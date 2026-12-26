import CoreGraphics
import Foundation
import os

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

nonisolated struct CommentSubjectControl: Equatable, Hashable, Sendable {
    let upMid: Int?
    let inputDisable: Bool
    let rootText, title: String?
    let count: Int?
    init(upMid: Int? = nil, inputDisable: Bool = false, rootText: String? = nil, title: String? = nil,
        count: Int? = nil) {
        self.upMid = upMid
        self.inputDisable = inputDisable
        self.rootText = rootText
        self.title = title
        self.count = count
    }
}

private nonisolated struct CommentWebControlPayload: Decodable, Sendable {
    let inputDisable: Bool?
    let rootInputText: String?
    enum CodingKeys: String, CodingKey { case inputDisable = "input_disable", rootInputText = "root_input_text" }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        inputDisable = c.lossyBool(.inputDisable)
        rootInputText = c.lossyStr(.rootInputText)
    }
}

private nonisolated struct CommentWebUpperPayload: Decodable, Sendable {
    let mid: Int?
    enum CodingKeys: String, CodingKey { case mid }
    init(from decoder: Decoder) throws { mid = try decoder.container(keyedBy: CodingKeys.self).lossyInt(.mid) }
}

nonisolated struct CommentFoldCard: Equatable, Hashable, Sendable {
    let bottomText: String
    let pageSize: Int?
    let offset: String
}

nonisolated struct CommentPage: Decodable, Sendable {
    let replies, topReplies: [Comment]?
    let root: Comment?
    let cursor: CommentCursor?
    let page: CommentReplyPagination?
    let subjectControl: CommentSubjectControl?
    let foldCard: CommentFoldCard?
    enum CodingKeys: String, CodingKey {
        case replies, root, cursor, page, control, upper, topReplies = "top_replies"
    }
    init(replies: [Comment]?, topReplies: [Comment]?, root: Comment? = nil, cursor: CommentCursor?,
        page: CommentReplyPagination? = nil, subjectControl: CommentSubjectControl? = nil,
        foldCard: CommentFoldCard? = nil) {
        self.replies = replies
        self.topReplies = topReplies
        self.root = root
        self.cursor = cursor
        self.page = page
        self.subjectControl = subjectControl
        self.foldCard = foldCard
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        replies = try c.opt(.replies)
        topReplies = (try c.opt(.topReplies) as [Comment]?)?.map { $0.markingPinned() }
        root = try c.opt(.root)
        cursor = try c.opt(.cursor)
        page = try c.opt(.page)
        foldCard = nil
        let webControl: CommentWebControlPayload? = c.soft(.control)
        let webUpper: CommentWebUpperPayload? = c.soft(.upper)
        subjectControl = (webControl != nil || webUpper != nil)
            ? CommentSubjectControl(upMid: webUpper?.mid, inputDisable: webControl?.inputDisable ?? false,
                rootText: webControl?.rootInputText?.trimmedNil, title: nil, count: page?.count) : nil
    }
    nonisolated func hasMoreReplyPages(requestedPage: Int) -> Bool {
        let receivedCount = replies?.count ?? 0
        guard receivedCount > 0 else { return false }
        if let p = page, let size = p.size, let num = p.num, let count = p.count, size > 0, num > 0, count >= 0 {
            return max(requestedPage, num) < (count + size - 1) / size
        }
        return receivedCount >= 20
    }
}

nonisolated struct CommentReplyPagination: Decodable, Sendable {
    let num, size, count: Int?
}

nonisolated enum CommentThreadPaginationPolicy {
    static func hasMoreReplies(page: CommentPage, requestedPage: Int, requestOffset: String?, reset: Bool,
        existingCount: Int, mergedCount: Int) -> Bool {
        guard (page.replies?.count ?? 0) > 0, reset || mergedCount > existingCount else { return false }
        if let serverTotal = page.root?.replyCount, serverTotal >= 0, mergedCount >= serverTotal { return false }
        if let cursor = page.cursor {
            guard cursor.isEnd != true, let nextOffset = cursor.effectiveNext, !nextOffset.isEmpty else { return false }
            return reset || requestOffset?.emptyToNil != nextOffset
        }
        return page.hasMoreReplyPages(requestedPage: requestedPage)
    }
    static func hasMoreDialogReplies(page: CommentPage, requestOffset: String?, reset: Bool, existingCount: Int,
        mergedCount: Int) -> Bool {
        guard (page.replies?.count ?? 0) > 0, reset || mergedCount > existingCount,
            let cursor = page.cursor, cursor.isEnd == false, let nextOffset = cursor.effectiveNext, !nextOffset.isEmpty
        else { return false }
        return reset || requestOffset?.emptyToNil != nextOffset
    }
}

nonisolated struct CommentCursor: Decodable, Sendable {
    let next, nextOffset: String?
    let isEnd: Bool?
    var effectiveNext: String? { nextOffset?.trimmedNil ?? next?.trimmedNil }
    var grpcNextOffset: String? { nextOffset?.trimmedNil }
    enum CodingKeys: String, CodingKey {
        case next, nextOffset = "next_offset", isEnd = "is_end", paginationReply = "pagination_reply"
    }
    init(next: String?, nextOffset: String?, isEnd: Bool?) {
        self.next = next?.trimmedNil
        self.nextOffset = nextOffset?.trimmedNil
        self.isEnd = isEnd
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        next = c.lossyStr(.next)
        let nested: CommentCursorPaginationReply? = c.soft(.paginationReply)
        nextOffset = c.lossyStr(.nextOffset) ?? nested?.nextOffset
        isEnd = c.lossyBool(.isEnd) ?? nested?.isEnd
    }
}

nonisolated private struct CommentCursorPaginationReply: Decodable, Sendable {
    let nextOffset: String?
    let isEnd: Bool?
    enum CodingKeys: String, CodingKey { case nextOffset = "next_offset", isEnd = "is_end" }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        nextOffset = c.lossyStr(.nextOffset)
        isEnd = c.lossyBool(.isEnd)
    }
}

nonisolated struct CommentTopic: Decodable, Equatable, Hashable, Sendable {
    let title: String
    let link: String?
    let id: Int?
    enum CodingKeys: String, CodingKey { case link, id }
    init(title: String = "", link: String?, id: Int? = nil) {
        self.title = title
        self.link = link
        self.id = id
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = ""
        link = c.lossyStr(.link)
        id = c.lossyInt(.id)
    }
}

nonisolated struct CommentVoteRef: Decodable, Equatable, Hashable, Sendable {
    let id: Int
    let title: String
    let count: Int?
    enum CodingKeys: String, CodingKey { case id, title, count }
    init(id: Int, title: String, count: Int? = nil) {
        self.id = id
        self.title = title
        self.count = count
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.lossyInt(.id) ?? 0
        title = c.lossyStr(.title) ?? ""
        count = c.lossyInt(.count)
    }
}

nonisolated struct CommentRichNote: Decodable, Equatable, Hashable, Sendable {
    let summary, clickURL: String?
    let opusID: Int?
    enum CodingKeys: String, CodingKey { case summary, clickURL = "click_url", opusID = "opus_id" }
    init(summary: String? = nil, clickURL: String? = nil, opusID: Int? = nil) {
        self.summary = summary
        self.clickURL = clickURL
        self.opusID = opusID
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        summary = c.lossyStr(.summary)
        clickURL = c.lossyStr(.clickURL)
        opusID = c.lossyInt(.opusID)
    }
    var resolvedURL: URL? {
        if let raw = clickURL?.trimmedNil, let url = URL(string: raw.normalizedBiliURL()) ?? URL(string: raw) {
            return url
        }
        return (opusID ?? 0) > 0 ? URL(string: "https://www.bilibili.com/opus/\(opusID!)") : nil
    }
}

nonisolated struct CommentCardLabel: Decodable, Equatable, Hashable, Sendable {
    let textContent: String
    let jumpURL: String?
    enum CodingKeys: String, CodingKey { case textContent = "text_content", jumpURL = "jump_url" }
    init(textContent: String, jumpURL: String? = nil) {
        self.textContent = textContent
        self.jumpURL = jumpURL
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        textContent = c.lossyStr(.textContent) ?? ""
        jumpURL = c.lossyStr(.jumpURL)
    }
}

nonisolated struct CommentVoteOption: Decodable, Equatable, Hashable, Sendable {
    enum LabelKind: Int, Equatable, Hashable, Sendable {
        case unspecified = 0, red = 1, blue = 2, plain = 3
    }
    let labelKind: LabelKind
    let desc: String
    let idx, voteID: Int?
    enum CodingKeys: String, CodingKey { case desc, idx, labelKind = "label_kind", voteID = "vote_id" }
    init(labelKind: LabelKind, desc: String, idx: Int? = nil, voteID: Int? = nil) {
        self.labelKind = labelKind
        self.desc = desc
        self.idx = idx
        self.voteID = voteID
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        labelKind = LabelKind(rawValue: c.lossyInt(.labelKind) ?? 0) ?? .unspecified
        desc = c.lossyStr(.desc) ?? ""
        idx = c.lossyInt(.idx)
        voteID = c.lossyInt(.voteID)
    }
}

nonisolated enum CommentTranslationSwitch: Int, Equatable, Hashable, Sendable {
    case unspecified = 0, unsupported = 1, showTranslation = 2, showOrigin = 3
}

nonisolated struct Comment: Identifiable, Decodable, Hashable, Sendable {
    let rpid: Int
    let rootID, parentID, dialogID: Int?
    let member: CommentMember?
    let content: CommentContent?
    let like, ctime: Int?
    let replies: [Comment]?
    let replyCount, likeState: Int?
    let isPinned, isUpLiked, isUpReplied: Bool
    let translationSwitch: CommentTranslationSwitch
    let cardLabels: [CommentCardLabel]
    let voteOption: CommentVoteOption?
    let isNote: Bool
    var id: Int { rpid }
    var canTranslate: Bool { translationSwitch == .showTranslation }
    var hasUpLikedCardLabel: Bool { cardLabels.contains { $0.textContent.trimmedNil == "UP主觉得很赞" } }
    var containsGoodsPromotion: Bool {
        content?.containsGoodsPromotion == true
    }
    var pinnedDynamicLinkTargets: PinnedDynamicLinkTargets {
        guard isPinned else { return PinnedDynamicLinkTargets(dynamicIDs: [], shortURLs: []) }
        return BiliContentFilter.extractDynamicLinkTargets(from: content)
    }
    var containsPinnedLotteryDynamic: Bool {
        guard isPinned else { return false }
        if content?.containsLotteryMetadata == true { return true }
        if cardLabels.contains(where: {
            BiliContentFilter.isLotteryMetadataText($0.textContent)
                || ($0.jumpURL.map(BiliContentFilter.isLotteryMetadataText) == true)
        }) { return true }
        let titles = BiliContentFilter.jumpURLTitles(in: content?.jumpURLs)
        if titles.contains(where: BiliContentFilter.isLotteryMetadataText) { return true }
        let targets = BiliContentFilter.extractDynamicLinkTargets(from: content)
        let combinedText = ([content?.message] + titles.map(Optional.some))
            .compactMap { $0?.trimmedNil }
            .joined(separator: "\n")
        if targets.hasAnyCandidate {
            return !combinedText.isEmpty && BiliContentFilter.isPinnedLotteryLinkContextText(combinedText)
        }
        guard let message = content?.message?.trimmedNil else { return false }
        return BiliContentFilter.isStrictPinnedLotteryText(message)
    }
    enum CodingKeys: String, CodingKey {
        case rpid, member, content, like, ctime, replies, action, rootID = "root", parentID = "parent"
        case dialogID = "dialog", replyCount = "rcount", likeState = "like_state", isPinned = "is_pinned"
        case isUpLiked = "is_up_liked", isUpReplied = "is_up_replied", upAction = "up_action"
        case replyControl = "reply_control"
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        rpid = c.lossyInt(.rpid) ?? 0
        rootID = c.lossyInt(.rootID)
        parentID = c.lossyInt(.parentID)
        dialogID = c.lossyInt(.dialogID)
        member = try c.opt(.member)
        content = try c.opt(.content)
        like = c.lossyInt(.like)
        ctime = c.lossyInt(.ctime)
        replies = try c.opt(.replies)
        replyCount = c.lossyInt(.replyCount)
        likeState = c.lossyInt(.action, .likeState)
        let upAction: CommentUpAction? = c.soft(.upAction)
        let rc: CommentReplyControl? = c.soft(.replyControl)
        isPinned = (c.lossyBool(.isPinned) ?? false) || (rc?.isUpTop ?? false)
            || (rc?.isAdminTop ?? false) || (rc?.isVoteTop ?? false)
        isUpLiked = (c.lossyBool(.isUpLiked) ?? false) || (upAction?.like ?? false) || (rc?.upLike ?? false)
        isUpReplied = (c.lossyBool(.isUpReplied) ?? false) || (upAction?.reply ?? false) || (rc?.upReply ?? false)
        translationSwitch = rc?.translationSwitch.flatMap(CommentTranslationSwitch.init(rawValue:)) ?? .unspecified
        cardLabels = rc?.cardLabels?.filter { !$0.textContent.isEmpty } ?? []
        voteOption = rc?.voteOption
        isNote = (rc?.isNote ?? false) || (rc?.isNoteV2 ?? false)
    }
    init(rpid: Int, rootID: Int? = nil, parentID: Int? = nil, dialogID: Int? = nil, member: CommentMember? = nil,
        content: CommentContent? = nil, like: Int? = nil, ctime: Int? = nil, replies: [Comment]? = nil,
        replyCount: Int? = nil, likeState: Int? = nil, isPinned: Bool = false, isUpLiked: Bool = false,
        isUpReplied: Bool = false, translationSwitch: CommentTranslationSwitch = .unspecified,
        cardLabels: [CommentCardLabel] = [], voteOption: CommentVoteOption? = nil, isNote: Bool = false) {
        self.rpid = rpid
        self.rootID = rootID
        self.parentID = parentID
        self.dialogID = dialogID
        self.member = member
        self.content = content
        self.like = like
        self.ctime = ctime
        self.replies = replies
        self.replyCount = replyCount
        self.likeState = likeState
        self.isPinned = isPinned
        self.isUpLiked = isUpLiked
        self.isUpReplied = isUpReplied
        self.translationSwitch = translationSwitch
        self.cardLabels = cardLabels
        self.voteOption = voteOption
        self.isNote = isNote
    }
    private func copy(replies: [Comment]?, replyCount: Int?, isPinned: Bool) -> Comment {
        Comment(rpid: rpid, rootID: rootID, parentID: parentID, dialogID: dialogID, member: member, content: content,
            like: like, ctime: ctime, replies: replies, replyCount: replyCount, likeState: likeState,
            isPinned: isPinned, isUpLiked: isUpLiked, isUpReplied: isUpReplied, translationSwitch: translationSwitch,
            cardLabels: cardLabels, voteOption: voteOption, isNote: isNote)
    }
    func markingPinned() -> Comment { withPinned(true) }
    func withPinned(_ pinned: Bool) -> Comment {
        isPinned == pinned ? self : copy(replies: replies, replyCount: replyCount, isPinned: pinned)
    }
    func withReplies(_ updatedReplies: [Comment]?) -> Comment {
        replies == updatedReplies ? self : copy(replies: updatedReplies, replyCount: replyCount, isPinned: isPinned)
    }
    func withInsertedSubReply(_ reply: Comment) -> Comment {
        var existing = replies ?? []
        if !existing.contains(where: { $0.id == reply.id }) { existing.insert(reply, at: 0) }
        return copy(replies: existing, replyCount: max((replyCount ?? (replies?.count ?? 0)) + 1, existing.count),
            isPinned: isPinned)
    }
    func removingReplies(matching targetRPID: Int) -> Comment {
        guard let existing = replies, existing.contains(where: { $0.id == targetRPID }) else { return self }
        let remaining = existing.filter { $0.id != targetRPID }
        let nextCount = replyCount.map { max(remaining.count, $0 - (existing.count - remaining.count)) }
        return copy(replies: remaining, replyCount: nextCount, isPinned: isPinned)
    }
}

private nonisolated struct CommentUpAction: Decodable, Sendable {
    let like, reply: Bool?
    enum CodingKeys: String, CodingKey { case like, reply }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        like = c.lossyBool(.like)
        reply = c.lossyBool(.reply)
    }
}

private nonisolated struct CommentReplyControl: Decodable, Sendable {
    let upLike, upReply, isUpTop, isAdminTop, isVoteTop, isNote, isNoteV2: Bool?
    let cardLabels: [CommentCardLabel]?
    let voteOption: CommentVoteOption?
    let translationSwitch: Int?
    enum CodingKeys: String, CodingKey {
        case upLike = "up_like", upReply = "up_reply", isUpTop = "is_up_top", isAdminTop = "is_admin_top"
        case isVoteTop = "is_vote_top", isNote = "is_note", isNoteV2 = "is_note_v2", cardLabels = "card_labels"
        case voteOption = "vote_option", translationSwitch = "translation_switch"
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        upLike = c.lossyBool(.upLike)
        upReply = c.lossyBool(.upReply)
        isUpTop = c.lossyBool(.isUpTop)
        isAdminTop = c.lossyBool(.isAdminTop)
        isVoteTop = c.lossyBool(.isVoteTop)
        isNote = c.lossyBool(.isNote)
        isNoteV2 = c.lossyBool(.isNoteV2)
        cardLabels = c.soft(.cardLabels)
        voteOption = c.soft(.voteOption)
        translationSwitch = c.lossyInt(.translationSwitch)
    }
}

nonisolated struct CommentMember: Decodable, Hashable, Sendable {
    let mid, uname, avatar: String?
    let levelInfo: CommentLevelInfo?
    let isSeniorMember: Bool
    let vipType, vipStatus: Int
    let nicknameColor: String?
    enum CodingKeys: String, CodingKey {
        case mid, uname, avatar, vip, levelInfo = "level_info", isSeniorMember = "is_senior_member"
    }
    init(mid: String?, uname: String?, avatar: String?, levelInfo: CommentLevelInfo? = nil,
        isSeniorMember: Bool = false, vipType: Int = 0, vipStatus: Int = 0, nicknameColor: String? = nil) {
        self.mid = mid
        self.uname = uname
        self.avatar = avatar
        self.levelInfo = levelInfo
        self.isSeniorMember = isSeniorMember
        self.vipType = vipType
        self.vipStatus = vipStatus
        self.nicknameColor = nicknameColor
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mid = c.lossyStr(.mid)
        uname = try c.opt(.uname)
        avatar = try c.opt(.avatar)
        levelInfo = try c.opt(.levelInfo)
        isSeniorMember = c.lossyInt(.isSeniorMember) == 1
        let vip: CommentMemberVIP? = c.soft(.vip)
        vipType = vip?.vipType ?? 0
        vipStatus = vip?.vipStatus ?? 0
        nicknameColor = vip?.nicknameColor
    }
    nonisolated var hasVIPNicknameColor: Bool { nicknameColor?.trimmedNil != nil || (vipStatus == 1 && vipType >= 2) }
    nonisolated var videoOwner: VideoOwner? {
        guard let numericMID = mid?.trimmedNil.flatMap(Int.init), numericMID > 0 else { return nil }
        return VideoOwner(mid: numericMID, name: uname?.trimmedNil ?? "用户 \(numericMID)", face: avatar)
    }
}

private nonisolated struct CommentMemberVIP: Decodable, Sendable {
    let vipType, vipStatus: Int?
    let nicknameColor: String?
    enum CodingKeys: String, CodingKey {
        case vipType, type, vipStatus, status, nicknameColorSnake = "nickname_color"
        case nicknameColorCamel = "nicknameColor"
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        vipType = c.lossyInt(.vipType, .type)
        vipStatus = c.lossyInt(.vipStatus, .status)
        nicknameColor = try c.firstOpt(.nicknameColorSnake, .nicknameColorCamel)
    }
}

nonisolated struct CommentLevelInfo: Hashable, Sendable {
    let currentLevel: Int?
}

nonisolated extension CommentLevelInfo: Decodable {
    enum CodingKeys: String, CodingKey { case currentLevel = "current_level" }
    init(from decoder: Decoder) throws {
        currentLevel = try decoder.container(keyedBy: CodingKeys.self).lossyInt(.currentLevel)
    }
}

private nonisolated struct CommentWebRichText: Decodable, Sendable { let note: CommentRichNote? }

nonisolated struct CommentContent: Decodable, Hashable, Sendable {
    let message: String?
    let emotes: [String: CommentEmote]
    let pictures: [DynamicImageItem]
    let jumpURLs: DynamicJSONValue?
    let mentions: [BiliMention]
    let topics: [String: CommentTopic]
    let vote: CommentVoteRef?
    let richNote: CommentRichNote?
    private let hasGoodsMetadata: Bool
    private let hasLotteryMetadata: Bool
    enum CodingKeys: String, CodingKey {
        case message, emote, emotes, urls, pictures, pics, images, topics, vote, jumpURL = "jump_url"
        case jumpURLs = "jump_urls", richText = "rich_text"
    }
    init(message: String?, emotes: [String: CommentEmote] = [:], pictures: [DynamicImageItem] = [],
        jumpURLs: DynamicJSONValue? = nil, mentions: [BiliMention] = [], topics: [String: CommentTopic] = [:],
        vote: CommentVoteRef? = nil, richNote: CommentRichNote? = nil, hasGoodsMetadata: Bool = false,
        hasLotteryMetadata: Bool = false) {
        self.message = message
        self.emotes = emotes
        self.pictures = pictures
        self.jumpURLs = jumpURLs
        self.mentions = mentions
        self.topics = topics
        self.vote = vote
        self.richNote = richNote
        self.hasGoodsMetadata = hasGoodsMetadata
        self.hasLotteryMetadata = hasLotteryMetadata
    }
    private static let fastPathSafeKeys: Set<String> = [
        "message", "emote", "emotes", "jump_url", "jump_urls", "urls",
        "pictures", "pics", "images", "topics", "vote", "max_line", "plat", "device",
    ]
    private static let jumpURLKeyNames: Set<String> = [
        "jump_url", "jump_urls", "urls",
    ]
    private static let emptySkippableArrayKeys: Set<String> = [
        "members", "member", "at_members", "atMembers", "users", "user",
    ]
    private static let emptySkippableObjectKeys: Set<String> = [
        "at_name_to_mid", "atNameToMid", "at_name_to_mid_map", "atNameToMidMap",
    ]
    private static func needsRawMetadataScan(in container: KeyedDecodingContainer<DynamicCodingKey>) -> Bool {
        var jumpURLKeyCount = 0
        for key in container.allKeys {
            let name = key.stringValue
            if jumpURLKeyNames.contains(name) {
                jumpURLKeyCount += 1
                if jumpURLKeyCount > 1 { return true }
                continue
            }
            if fastPathSafeKeys.contains(name) { continue }
            if emptySkippableArrayKeys.contains(name) {
                if (try? container.decodeNil(forKey: key)) == true { continue }
                if let unkeyed = try? container.nestedUnkeyedContainer(forKey: key), unkeyed.isAtEnd { continue }
                return true
            }
            if emptySkippableObjectKeys.contains(name) {
                if (try? container.decodeNil(forKey: key)) == true { continue }
                if let nested = try? container.nestedContainer(keyedBy: DynamicCodingKey.self, forKey: key),
                    nested.allKeys.isEmpty
                {
                    continue
                }
                return true
            }
            return true
        }
        return false
    }
    init(from decoder: Decoder) throws {
        let allKeysContainer = try? decoder.container(keyedBy: DynamicCodingKey.self)
        let shouldScanRaw = allKeysContainer.map(Self.needsRawMetadataScan(in:)) ?? true
        var raw = shouldScanRaw ? (try? DynamicJSONValue(from: decoder)) : nil
        let c = try decoder.container(keyedBy: CodingKeys.self)
        message = c.lossyStr(.message)
        emotes = try c.firstOpt(.emote, .emotes) ?? [:]
        jumpURLs = c.soft(.jumpURL, .jumpURLs, .urls)
        if raw == nil, jumpURLs == nil, c.contains(.jumpURL) || c.contains(.jumpURLs) || c.contains(.urls) {
            let isExplicitNil =
                (c.contains(.jumpURL) && ((try? c.decodeNil(forKey: .jumpURL)) == true))
                || (c.contains(.jumpURLs) && ((try? c.decodeNil(forKey: .jumpURLs)) == true))
                || (c.contains(.urls) && ((try? c.decodeNil(forKey: .urls)) == true))
            if !isExplicitNil {
                raw = try? DynamicJSONValue(from: decoder)
            }
        }
        pictures = c.soft(.pictures, .pics, .images) ?? []
        mentions = BiliMentionExtractor.commentMentions(raw: raw, message: message, jumpURLs: jumpURLs)
        topics = c.soft(.topics) ?? [:]
        vote = c.soft(.vote)
        richNote = (c.soft(.richText) as CommentWebRichText?)?.note
        if let raw {
            hasGoodsMetadata = raw.containsGoodsMetadata
            hasLotteryMetadata = raw.containsLotteryMetadata
        } else {
            let topicGoods =
                topics.keys.contains(where: BiliContentFilter.isGoodsText)
                || topics.values.contains(where: {
                    BiliContentFilter.isGoodsText($0.title) || ($0.link.map(BiliContentFilter.isGoodsText) == true)
                })
            let pictureGoods = pictures.contains(where: { BiliContentFilter.isGoodsText($0.url) })
            let emoteGoods =
                emotes.keys.contains(where: BiliContentFilter.isGoodsText)
                || emotes.values.contains(where: {
                    ($0.jumpTitle.map(BiliContentFilter.isGoodsText) == true)
                        || ($0.jumpURL.map(BiliContentFilter.isGoodsText) == true)
                        || ($0.text.map(BiliContentFilter.isGoodsText) == true)
                        || ($0.url.map(BiliContentFilter.isGoodsText) == true)
                        || ($0.gifURL.map(BiliContentFilter.isGoodsText) == true)
                        || ($0.webpURL.map(BiliContentFilter.isGoodsText) == true)
                })
            let voteGoods = vote.map { BiliContentFilter.isGoodsText($0.title) } == true
            hasGoodsMetadata = topicGoods || pictureGoods || emoteGoods || voteGoods

            let messageLottery = message.map(BiliContentFilter.isLotteryMetadataText) == true
            let pictureLottery = pictures.contains(where: { BiliContentFilter.isLotteryMetadataText($0.url) })
            let emoteLottery =
                emotes.keys.contains(where: BiliContentFilter.isLotteryMetadataText)
                || emotes.values.contains(where: {
                    ($0.jumpTitle.map(BiliContentFilter.isLotteryMetadataText) == true)
                        || ($0.jumpURL.map(BiliContentFilter.isLotteryMetadataText) == true)
                        || ($0.text.map(BiliContentFilter.isLotteryMetadataText) == true)
                        || ($0.url.map(BiliContentFilter.isLotteryMetadataText) == true)
                        || ($0.gifURL.map(BiliContentFilter.isLotteryMetadataText) == true)
                        || ($0.webpURL.map(BiliContentFilter.isLotteryMetadataText) == true)
                })
            let voteLottery = vote.map { BiliContentFilter.isLotteryMetadataText($0.title) } == true
            hasLotteryMetadata = messageLottery || pictureLottery || emoteLottery || voteLottery
        }
    }
    func emote(for text: String) -> CommentEmote? { emotes[text] ?? emotes.values.first { $0.text == text } }
    var containsGoodsPromotion: Bool {
        hasGoodsMetadata || message.map(BiliContentFilter.isGoodsText) == true
            || jumpURLs?.containsGoodsMetadata == true
    }
    var containsLotteryMetadata: Bool {
        hasLotteryMetadata
            || jumpURLs?.containsLotteryMetadata == true
            || topics.keys.contains(where: BiliContentFilter.isLotteryMetadataText)
            || topics.values.contains {
                BiliContentFilter.isLotteryMetadataText($0.title)
                    || ($0.link.map(BiliContentFilter.isLotteryMetadataText) == true)
            }
    }
}

private nonisolated struct CommentEmoteMeta: Decodable, Sendable { let size: Int? }

nonisolated struct CommentEmote: Decodable, Hashable, Sendable {
    let text, url, gifURL, webpURL: String?
    let width, height, size: Int?
    let jumpURL, jumpTitle: String?
    enum CodingKeys: String, CodingKey {
        case text, url, width, height, size, meta, gifUrl, webpUrl, jumpUrl, gifURL = "gif_url", webpURL = "webp_url"
        case jumpURL = "jump_url", jumpTitle = "jump_title", jumpTitleCamel = "jumpTitle"
    }
    init(text: String?, url: String?, gifURL: String? = nil, webpURL: String? = nil, width: Int? = nil,
        height: Int? = nil, size: Int? = nil, jumpURL: String? = nil, jumpTitle: String? = nil) {
        self.text = text
        self.url = url
        self.gifURL = gifURL
        self.webpURL = webpURL
        self.width = width
        self.height = height
        self.size = size
        self.jumpURL = jumpURL
        self.jumpTitle = jumpTitle
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        text = c.lossyStr(.text)
        url = c.lossyStr(.url)
        gifURL = c.lossyStr(.gifURL, .gifUrl)
        webpURL = c.lossyStr(.webpURL, .webpUrl)
        width = c.lossyInt(.width)
        height = c.lossyInt(.height)
        size = c.lossyInt(.size) ?? (c.soft(.meta) as CommentEmoteMeta?)?.size
        jumpURL = c.lossyStr(.jumpURL, .jumpUrl)
        jumpTitle = c.lossyStr(.jumpTitle, .jumpTitleCamel)
    }
    var displayURL: String? { (url ?? webpURL ?? gifURL)?.normalizedBiliURL() }
    var animatedPreviewURL: String? { (webpURL ?? gifURL ?? url)?.normalizedBiliURL() }
    var effectiveSizeScale: Int { max(size ?? 1, 1) }
}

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
        guard let playbackTime, playbackTime >= TimeInterval(LibraryStore.defaultPlaybackHistorySyncThresholdSeconds)
        else { return nil }
        if let d = playbackDuration, d > 0, d - playbackTime <= 15 || playbackTime / d >= 0.96 { return nil }
        return playbackTime
    }
    var playbackProgress: Double? {
        guard let playbackTime, playbackTime > 0, let playbackDuration, playbackDuration > 0 else { return nil }
        return min(max(playbackTime / playbackDuration, 0), 1)
    }
}

nonisolated struct VideoHistoryProgress: Decodable, Hashable {
    let progress: TimeInterval?
    let lastPlayCid: Int?
    enum CodingKeys: String, CodingKey { case progress, cid, lastPlayCid = "last_play_cid" }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        progress = c.lossyDouble(.progress)
        lastPlayCid = c.lossyInt(.lastPlayCid, .cid)
    }
    func resumeTime(duration: TimeInterval?,
        minimumProgress: TimeInterval = TimeInterval(LibraryStore.defaultPlaybackHistorySyncThresholdSeconds)
    ) -> TimeInterval? {
        guard let progress, progress >= minimumProgress else { return nil }
        if let duration, duration > 0, duration - progress <= 15 || progress / duration >= 0.96 { return nil }
        return progress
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

nonisolated struct EmptyBiliPayload: Decodable, Sendable {}

nonisolated struct VideoInteractionState: Hashable, Sendable {
    var isLiked = false
    var coinCount = 0
    var isFavorited = false
    var isFollowing = false
    var isCoined: Bool { coinCount > 0 }
}

nonisolated struct VideoArchiveRelationState: Decodable, Hashable {
    let isLiked: Bool
    let coinCount: Int
    let isFavorited, isFollowing: Bool
    private enum CodingKeys: String, CodingKey { case like, coin, favorite, attention }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        isLiked = c.lossyBool(.like) ?? false
        coinCount = c.lossyInt(.coin) ?? 0
        isFavorited = c.lossyBool(.favorite) ?? false
        isFollowing = c.lossyBool(.attention) ?? false
    }
    var interactionState: VideoInteractionState {
        VideoInteractionState(isLiked: isLiked, coinCount: coinCount, isFavorited: isFavorited,
            isFollowing: isFollowing)
    }
}

nonisolated struct VideoCoinState: Decodable, Hashable {
    let multiply: Int?
    private enum CodingKeys: String, CodingKey { case multiply }
    init(from decoder: Decoder) throws { multiply =
        try decoder.container(keyedBy: CodingKeys.self).lossyInt(.multiply) }
}

nonisolated struct VideoFavoriteState: Decodable, Hashable {
    let favoured: Bool?
    private enum CodingKeys: String, CodingKey { case favoured }
    init(from decoder: Decoder) throws { favoured =
        try decoder.container(keyedBy: CodingKeys.self).lossyBool(.favoured) }
}

nonisolated struct FavoriteFolderListData: Decodable, Hashable { let list: [FavoriteFolder]? }

nonisolated struct FavoriteFolder: Identifiable, Decodable, Hashable {
    let id: Int
    let ownerMID: Int?
    let title: String?
    let favState, mediaCount: Int?
    let cover, intro: String?
    let attr, state, ctime, mtime: Int?
    enum CodingKeys: String, CodingKey {
        case id, title, cover, intro, attr, state, ctime, mtime, ownerMID = "mid", mediaID = "media_id"
        case favState = "fav_state", mediaCount = "media_count"
    }
    init(
        id: Int, ownerMID: Int? = nil, title: String? = nil, favState: Int? = nil, mediaCount: Int? = nil,
        cover: String? = nil, intro: String? = nil, attr: Int? = nil, state: Int? = nil, ctime: Int? = nil,
        mtime: Int? = nil
    ) {
        self.id = id
        self.ownerMID = ownerMID
        self.title = title
        self.favState = favState
        self.mediaCount = mediaCount
        self.cover = cover
        self.intro = intro
        self.attr = attr
        self.state = state
        self.ctime = ctime
        self.mtime = mtime
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.lossyInt(.mediaID, .id) ?? 0
        ownerMID = c.lossyInt(.ownerMID)
        title = try c.opt(.title)
        favState = c.lossyInt(.favState)
        mediaCount = c.lossyInt(.mediaCount)
        cover = try c.opt(.cover)
        intro = try c.opt(.intro)
        attr = c.lossyInt(.attr)
        state = c.lossyInt(.state)
        ctime = c.lossyInt(.ctime)
        mtime = c.lossyInt(.mtime)
    }
    var displayTitle: String { title?.trimmedNil ?? "未命名收藏夹" }
    var isDefaultFolder: Bool { attr.map { ($0 & 2) == 0 } ?? false }
    var isPrivateFolder: Bool { attr.map { ($0 & 1) != 0 } ?? false }
    func canManage(accountMID: Int?) -> Bool { id > 0 && attr != nil && accountMID != nil && ownerMID == accountMID }
    var isFavorited: Bool { favState == 1 }
    func updatingFavorited(_ isFavorited: Bool) -> FavoriteFolder {
        let wasFavorited = self.isFavorited
        let nextFavState = isFavorited ? 1 : 0
        let nextMediaCount: Int?
        if let mediaCount {
            if isFavorited && !wasFavorited {
                nextMediaCount = mediaCount + 1
            } else if !isFavorited && wasFavorited {
                nextMediaCount = max(0, mediaCount - 1)
            } else {
                nextMediaCount = mediaCount
            }
        } else {
            nextMediaCount = nil
        }
        return FavoriteFolder(
            id: id, ownerMID: ownerMID, title: title, favState: nextFavState, mediaCount: nextMediaCount,
            cover: cover, intro: intro, attr: attr, state: state, ctime: ctime, mtime: mtime)
    }
}

nonisolated struct BiliCommentFilterPolicy: Equatable, Sendable {
    let blocksGoodsComments, blocksPinnedLotteryComments, blocksAtOnlyComments: Bool
    let blockedAtMentionLimit: Int
    let blockedKeywords: [String]
    let blockedAuthorMIDs: Set<Int64>
    init(blocksGoodsComments: Bool = true, blocksPinnedLotteryComments: Bool = false,
        blocksAtOnlyComments: Bool = false, blockedAtMentionLimit: Int = 0,
        blockedKeywords: [String] = [], blockedAuthorMIDs: Set<Int64> = []) {
        self.blocksGoodsComments = blocksGoodsComments
        self.blocksPinnedLotteryComments = blocksPinnedLotteryComments
        self.blocksAtOnlyComments = blocksAtOnlyComments
        self.blockedAtMentionLimit = max(0, blockedAtMentionLimit)
        self.blockedKeywords = blockedKeywords.compactMap(\.trimmedNil)
        self.blockedAuthorMIDs = blockedAuthorMIDs
    }
    func shouldHide(_ comment: Comment) -> Bool {
        if let mid = comment.member?.mid?.trimmedNil.flatMap(Int64.init),
            blockedAuthorMIDs.contains(mid) { return true }
        if blocksGoodsComments, comment.containsGoodsPromotion { return true }
        if blocksPinnedLotteryComments, comment.containsPinnedLotteryDynamic { return true }
        if blocksAtOnlyComments, Self.isAtOnlyComment(comment) { return true }
        if blockedAtMentionLimit > 0, (comment.content?.mentions.count ?? 0) >= blockedAtMentionLimit { return true }
        if !blockedKeywords.isEmpty, let message = comment.content?.message, !message.isEmpty,
            Self.matchesBlockedKeywords(blockedKeywords, in: message)
        { return true }
        return false
    }
    func filter(_ comments: [Comment]) -> [Comment] {
        comments.compactMap { comment in
            guard !shouldHide(comment) else { return nil }
            guard let nested = comment.replies, !nested.isEmpty else { return comment }
            let filteredNested = nested.filter { !shouldHide($0) }
            guard filteredNested.count != nested.count else { return comment }
            return comment.withReplies(filteredNested)
        }
    }
    private final class RegexLRUCache {
        private final class Node {
            let key: String
            let value: NSRegularExpression?
            var prev: Node?
            var next: Node?
            init(key: String, value: NSRegularExpression?) {
                self.key = key
                self.value = value
            }
        }
        private struct State {
            var nodesByKey: [String: Node] = [:]
            var head: Node?
            var tail: Node?
        }
        private let countLimit: Int
        private let state = OSAllocatedUnfairLock(initialState: State())
        init(countLimit: Int) { self.countLimit = max(1, countLimit) }
        func lookupOrBuild(_ pattern: String, build: (String) -> NSRegularExpression?) -> NSRegularExpression? {
            if let existing = state.withLock({ s -> NSRegularExpression?? in
                guard let node = s.nodesByKey[pattern] else { return nil }
                Self.moveToHead(node, state: &s)
                return .some(node.value)
            }) {
                return existing
            }
            let compiled = build(pattern)
            state.withLock { s in
                if let existing = s.nodesByKey[pattern] {
                    Self.moveToHead(existing, state: &s)
                    return
                }
                let node = Node(key: pattern, value: compiled)
                s.nodesByKey[pattern] = node
                Self.insertAtHead(node, state: &s)
                while s.nodesByKey.count > countLimit, let oldest = s.tail, oldest !== s.head {
                    Self.remove(oldest, state: &s)
                }
            }
            return compiled
        }
        func contains(_ pattern: String) -> Bool {
            state.withLock { $0.nodesByKey[pattern] != nil }
        }
        func removeAll() {
            state.withLock { s in
                s.nodesByKey.removeAll(keepingCapacity: false)
                s.head = nil
                s.tail = nil
            }
        }
        private static func insertAtHead(_ node: Node, state: inout State) {
            node.prev = nil
            node.next = state.head
            state.head?.prev = node
            state.head = node
            if state.tail == nil { state.tail = node }
        }
        private static func moveToHead(_ node: Node, state: inout State) {
            guard state.head !== node else { return }
            if node === state.tail { state.tail = node.prev }
            node.prev?.next = node.next
            node.next?.prev = node.prev
            node.prev = nil
            node.next = state.head
            state.head?.prev = node
            state.head = node
            if state.tail == nil { state.tail = node }
        }
        private static func remove(_ node: Node, state: inout State) {
            state.nodesByKey.removeValue(forKey: node.key)
            if node === state.head { state.head = node.next }
            if node === state.tail { state.tail = node.prev }
            node.prev?.next = node.next
            node.next?.prev = node.prev
            node.prev = nil
            node.next = nil
        }
    }
    private static let regexLRUCache = RegexLRUCache(countLimit: 128)
    private static func cachedRegex(forPattern pattern: String) -> NSRegularExpression? {
        regexLRUCache.lookupOrBuild(pattern) {
            try? NSRegularExpression(pattern: $0, options: [.caseInsensitive])
        }
    }
    static func isRegexCachedForTesting(pattern: String) -> Bool {
        regexLRUCache.contains(pattern)
    }
    static func clearRegexCacheForTesting() {
        regexLRUCache.removeAll()
    }
    static func matchesBlockedKeywords(_ keywords: [String], in message: String) -> Bool {
        var cachedSearchRange: NSRange?
        for keyword in keywords {
            if keyword.count >= 2, keyword.hasPrefix("/"), keyword.hasSuffix("/") {
                let pattern = String(keyword.dropFirst().dropLast())
                if !pattern.isEmpty, let regex = cachedRegex(forPattern: pattern) {
                    let searchRange = cachedSearchRange ?? {
                        let range = NSRange(message.startIndex..<message.endIndex, in: message)
                        cachedSearchRange = range
                        return range
                    }()
                    if regex.firstMatch(in: message, range: searchRange) != nil { return true }
                }
            }
            if message.range(of: keyword, options: [.caseInsensitive, .widthInsensitive]) != nil { return true }
        }
        return false
    }
    static func isAtOnlyComment(_ comment: Comment) -> Bool {
        guard let content = comment.content, !content.mentions.isEmpty, content.emotes.isEmpty,
            content.pictures.isEmpty, let message = content.message, !message.isEmpty
        else { return false }
        let mentionNames = Set(content.mentions.compactMap { m -> String? in
            guard let trimmed = m.text.trimmedNil else { return nil }
            return trimmed.hasPrefix("@") ? String(trimmed.dropFirst()) : trimmed
        })
        guard !mentionNames.isEmpty else { return false }
        var index = message.startIndex
        if let rootID = comment.rootID, let parentID = comment.parentID, rootID != parentID {
            guard let colonIndex = message.firstIndex(of: ":") else { return false }
            index = message.index(after: colonIndex)
        }
        var hasAtToken = false
        while index < message.endIndex {
            let ch = message[index]
            if ch == " " || ch == "\n" || ch == "\r" || ch == "\t" {
                index = message.index(after: index)
                continue
            }
            guard ch == "@" else { return false }
            index = message.index(after: index)
            let nameStart = index
            while index < message.endIndex, !" @\n\r\t".contains(message[index]) {
                index = message.index(after: index)
            }
            guard index > nameStart, mentionNames.contains(String(message[nameStart..<index])) else { return false }
            hasAtToken = true
        }
        return hasAtToken
    }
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
