import Foundation

nonisolated struct AppQRCodeLoginAuthInfo: Decodable, Hashable, Sendable {
    let authCode, url: String
    enum CodingKeys: String, CodingKey { case authCode = "auth_code", url }
    var qrCodeInfo: QRCodeLoginInfo { QRCodeLoginInfo(url: url, qrcodeKey: authCode) }
}

nonisolated struct AppQRCodeLoginPollData: Decodable, Hashable, Sendable {
    let accessToken, refreshToken: String?
    let tokenInfo: AppLoginTokenInfo?
    let cookieInfo: AppLoginCookieInfo?
    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token", refreshToken = "refresh_token", tokenInfo = "token_info"
        case cookieInfo = "cookie_info"
    }
    var resolvedAccessKey: String? { [accessToken, tokenInfo?.accessToken].compactMap { $0?.trimmedNil }.first }
    var loginCookieValues: [String: String] {
        var values = cookieInfo?.cookieValues ?? [:]
        if let accessKey = resolvedAccessKey { values["access_key"] = accessKey }
        return values
    }
}

nonisolated struct AppLoginTokenInfo: Decodable, Hashable, Sendable {
    let accessToken, refreshToken: String?
    enum CodingKeys: String, CodingKey { case accessToken = "access_token", refreshToken = "refresh_token" }
}

nonisolated struct AppLoginCookieInfo: Decodable, Hashable, Sendable {
    let cookies: [AppLoginCookie]?
    var cookieValues: [String: String] {
        (cookies ?? []).reduce(into: [:]) { result, cookie in
            if !cookie.name.isEmpty, !cookie.value.isEmpty { result[cookie.name] = cookie.value }
        }
    }
}

nonisolated struct AppLoginCookie: Decodable, Hashable, Sendable {
    let name, value: String
}

nonisolated struct AppQRCodeLoginPollResult: Sendable {
    let status: QRCodeLoginPollStatus
    let message: String?
    let loginData: AppQRCodeLoginPollData?
}

nonisolated struct AppSMSCodeInfo: Decodable, Hashable, Sendable {
    let captchaKey, recaptchaURL: String?
    enum CodingKeys: String, CodingKey { case captchaKey = "captcha_key", recaptchaURL = "recaptcha_url" }
}

nonisolated struct AppLoginWebKeyData: Decodable, Hashable, Sendable {
    let hash: String?
    let key: String
}

nonisolated extension PgcSeasonRoute {
    init?(media: SearchMediaItem) {
        guard let seasonID = media.seasonID else { return nil }
        self.init(seasonID: seasonID, title: media.title, cover: media.cover)
    }
}

nonisolated enum UploaderSpaceSection: String, CaseIterable, Identifiable {
    case home, dynamics, videos, favorites, bangumi
    var id: String { rawValue }
    var title: String {
        switch self {
        case .home: "主页"
        case .dynamics: "动态"
        case .videos: "投稿"
        case .favorites: "收藏"
        case .bangumi: "追番"
        }
    }
}

nonisolated struct UploaderSpaceRequestIdentity: Hashable, Sendable {
    let accountMID: Int?
    let credentialVersion: Int
    let isLoggedIn, isPurposeEnabled, guestModeEnabled: Bool
    init(_ snapshot: BiliAPIClient.RequestSnapshot) {
        accountMID = snapshot.currentUserMID
        credentialVersion = snapshot.playbackCredentialVersion
        isLoggedIn = snapshot.isLoggedIn
        isPurposeEnabled = snapshot.isAccountPurposeEnabled
        guestModeEnabled = snapshot.guestModeEnabled
    }
    func ownsSpace(mid: Int) -> Bool {
        isLoggedIn && isPurposeEnabled && !guestModeEnabled && accountMID == mid && mid > 0
    }
}

nonisolated struct UploaderSpaceOverview: Decodable, Hashable, Sendable {
    let profile: UploaderProfile
    let backgroundURL, nightBackgroundURL: String?
    let level: Int?
    let vipLabel, verification, location: String?
    let availableTabIDs: [String]
    let archive, likes, coins: UploaderSpaceVideoGroup?
    let favorites: UploaderSpaceFavoriteGroup?
    let bangumi: UploaderSpaceVideoGroup?
    let favoritesDecodingFailed, bangumiDecodingFailed: Bool
    let privacy: UploaderSpacePrivacy?
    enum CodingKeys: String, CodingKey {
        case archive, season, setting, card, likes = "like_archive", coins = "coin_archive", favorites = "favourite2"
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedProfile = try (try? UploaderProfile(from: decoder)) ?? UploaderProfile(from: c.req(.card))
        let root = try DynamicJSONValue(from: decoder).objectValueForDynamicParsing ?? [:]
        let card = root["card"]?.objectValueForDynamicParsing ?? [:]
        let rootRelation = root["relation"]?.intValueForDynamicParsing
        let isFollow = card["relation"]?.objectValueForDynamicParsing?["is_follow"]?.intValueForDynamicParsing
        let following: Bool? =
            if rootRelation == -1 || rootRelation == 128 { false }
            else if isFollow == 0 || isFollow == 1 { isFollow == 1 }
            else if let rootRelation, [0, 1, 2, 4, 6].contains(rootRelation) { rootRelation != 0 }
            else { nil }
        profile = UploaderProfile(card: decodedProfile.card, follower: decodedProfile.follower, following: following,
            likeNum: decodedProfile.likeNum, archiveCount: decodedProfile.archiveCount)
        let images = root["images"]?.objectValueForDynamicParsing ?? [:]
        backgroundURL = images["imgUrl"]?.textValueForDynamicParsing
        nightBackgroundURL = images["night_imgurl"]?.textValueForDynamicParsing
        level = card["level_info"]?.objectValueForDynamicParsing?["current_level"]?.intValueForDynamicParsing
        let vip = card["vip"]?.objectValueForDynamicParsing
        vipLabel = vip?["status"]?.intValueForDynamicParsing == 1
            ? vip?["label"]?.objectValueForDynamicParsing?["text"]?.textValueForDynamicParsing : nil
        let official = card["official_verify"]?.objectValueForDynamicParsing
        verification = (official?["type"]?.intValueForDynamicParsing ?? -1) >= 0
            ? official?["desc"]?.textValueForDynamicParsing : nil
        if case .array(let tags) = card["space_tag"] {
            location = tags.compactMap(\.objectValueForDynamicParsing)
                .first { $0["type"]?.textValueForDynamicParsing == "location" }?["title"]?.textValueForDynamicParsing
        } else { location = nil }
        if case .array(let tabs) = root["tab2"] {
            availableTabIDs = tabs.compactMap { $0.objectValueForDynamicParsing?["param"]?.textValueForDynamicParsing }
        } else { availableTabIDs = [] }
        archive = c.soft(.archive)
        likes = c.soft(.likes)
        coins = c.soft(.coins)
        favorites = c.soft(.favorites)
        bangumi = c.soft(.season)
        favoritesDecodingFailed = c.contains(.favorites) && (try? c.decodeNil(forKey: .favorites)) == false
            && favorites == nil
        bangumiDecodingFailed = c.contains(.season) && (try? c.decodeNil(forKey: .season)) == false && bangumi == nil
        privacy = c.soft(.setting)
    }
    var hasPreviewContent: Bool {
        [archive, likes, coins].contains { $0?.items.contains { $0.video(defaultMID: 0) != nil } == true }
            || bangumi?.items.contains { $0.seasonID != nil } == true
            || favorites?.items.contains { $0.folder.id > 0 } == true
    }
}

nonisolated struct UploaderSpaceVideoGroup: Hashable, Sendable {
    let count: Int?
    let items: [UploaderSpaceVideoPreview]
}

nonisolated extension UploaderSpaceVideoGroup: Decodable {
    enum CodingKeys: String, CodingKey { case count, items = "item" }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        count = c.lossyInt(.count)
        items = try c.req(.items)
    }
}

nonisolated struct UploaderSpaceVideoPreview: Decodable, Hashable, Sendable {
    let archive: UploaderAppArchiveItem
    let cardGoto: String?
    let isPGC: Bool
    fileprivate let webSeasonID: Int?
    enum CodingKeys: String, CodingKey { case cardGoto = "goto", isPGC = "is_pgc", webSeasonID = "season_id" }
    init(from decoder: Decoder) throws {
        archive = try UploaderAppArchiveItem(from: decoder)
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cardGoto = c.lossyStr(.cardGoto)
        webSeasonID = c.lossyInt(.webSeasonID)
        isPGC = c.lossyBool(.isPGC) == true || webSeasonID != nil
    }
    func video(defaultMID: Int) -> VideoItem? {
        guard !isPGC, cardGoto == nil || cardGoto == "av" || cardGoto == "video" else { return nil }
        return archive.asVideoItem(defaultMID: defaultMID)
    }
    var seasonID: Int? {
        if let webSeasonID { return webSeasonID > 0 ? webSeasonID : nil }
        guard cardGoto == nil || cardGoto == "bangumi" || cardGoto == "pgc" || isPGC,
            let id = archive.param.flatMap(Int.init), id > 0
        else { return nil }
        return id
    }
}

nonisolated struct UploaderSpaceFavoriteGroup: Decodable, Hashable, Sendable {
    let count: Int?
    let items: [UploaderSpaceFavoritePreview]
    enum CodingKeys: String, CodingKey { case count, items = "item" }
    init(folders: [FavoriteFolder]) {
        count = folders.count
        items = folders.map(UploaderSpaceFavoritePreview.init(folder:))
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        count = c.lossyInt(.count)
        items = try c.req(.items)
    }
}

nonisolated struct UploaderSpaceFavoritePreview: Decodable, Hashable, Sendable {
    let folder: FavoriteFolder
    let count: Int?
    let isPublic: Bool?
    enum CodingKeys: String, CodingKey { case count, isPublic = "is_public" }
    init(folder: FavoriteFolder) {
        self.folder = folder
        count = folder.mediaCount
        isPublic = folder.attr.map { ($0 & 1) == 0 }
    }
    init(from decoder: Decoder) throws {
        folder = try FavoriteFolder(from: decoder)
        let c = try decoder.container(keyedBy: CodingKeys.self)
        count = c.lossyInt(.count)
        if let value = c.lossyInt(.isPublic), value == 0 || value == 1 {
            isPublic = value == 0
        } else {
            isPublic = folder.attr.map { ($0 & 1) == 0 }
        }
    }
}

nonisolated struct UploaderSpaceBangumiList: Decodable {
    let total: Int?
    let list: [UploaderSpaceVideoPreview]
    enum CodingKeys: String, CodingKey { case total, list }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        total = c.lossyInt(.total)
        list = try c.req(.list)
        guard list.allSatisfy({ ($0.webSeasonID ?? 0) > 0 }) else {
            throw DecodingError.dataCorruptedError(forKey: .list, in: c, debugDescription: "Missing valid season_id")
        }
    }
}

nonisolated struct UploaderSpaceFavoriteList: Decodable {
    let list: [FavoriteFolder]
    enum CodingKeys: String, CodingKey { case count, list }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let count = c.lossyInt(.count)
        if let folders: [FavoriteFolder] = try c.opt(.list), !folders.isEmpty || (count ?? 0) == 0 {
            list = folders
        } else if count == 0, c.contains(.list), try c.decodeNil(forKey: .list) {
            list = []
        } else {
            throw DecodingError.dataCorruptedError(forKey: .list, in: c, debugDescription: "Missing favorite folders")
        }
    }
}

nonisolated struct UploaderSpacePrivacy: Decodable, Hashable, Sendable {
    let favoritesVisible, likesVisible, coinsVisible, bangumiVisible: Bool?
    enum CodingKeys: String, CodingKey {
        case favoritesVisible = "fav_video", likesVisible = "likes_video", coinsVisible = "coins_video"
        case bangumiVisible = "bangumi"
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        favoritesVisible = c.lossyBool(.favoritesVisible)
        likesVisible = c.lossyBool(.likesVisible)
        coinsVisible = c.lossyBool(.coinsVisible)
        bangumiVisible = c.lossyBool(.bangumiVisible)
    }
}
