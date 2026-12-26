import Foundation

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
    let hasInteractionFields: Bool
    private enum CodingKeys: String, CodingKey { case like, coin, favorite, attention }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let like = c.lossyBool(.like), coin = c.lossyInt(.coin), favorite = c.lossyBool(.favorite)
        hasInteractionFields = like != nil && coin != nil && favorite != nil
        isLiked = like ?? false
        coinCount = coin ?? 0
        isFavorited = favorite ?? false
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

nonisolated struct VideoCoinResponseData: Decodable, Sendable {
    private struct GaiaData: Decodable, Sendable { let decisions: [String]? }
    let requiresVerification: Bool
    let like: Bool?
    private enum CodingKeys: String, CodingKey { case gaData = "ga_data", like }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let gaData: GaiaData? = c.soft(.gaData)
        requiresVerification = gaData?.decisions?.contains("verify_captcha_level2") == true
        like = c.lossyBool(.like)
    }
}

nonisolated enum CommentSort: String, CaseIterable, Identifiable, Hashable, Sendable {
    case hot, time
    static let storageKey = "cc.bili.comments.defaultSort.v1"
    static func readDefault(_ defaults: UserDefaults = .standard) -> Self {
        defaults.string(forKey: storageKey).flatMap(Self.init(rawValue:)) ?? .hot
    }
    var id: Self { self }
    var title: String { self == .hot ? "最热" : "最新" }
    var shortSortLabel: String { self == .hot ? "热度" : "时间" }
    var menuItemTitle: String { self == .hot ? "按热度排序" : "按时间排序" }
    var symbolName: String { self == .hot ? "flame" : "clock" }
    var toggled: CommentSort { self == .hot ? .time : .hot }
}

nonisolated struct CommentReplyPagination: Decodable, Sendable {
    let num, size, count: Int?

    func hasMore(requestedPage: Int) -> Bool? {
        guard let size, let num, let count, size > 0, num > 0, count >= 0 else { return nil }
        return count > 0 && max(requestedPage, num) <= (count - 1) / size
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
