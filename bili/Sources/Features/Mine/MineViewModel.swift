import Combine
import Foundation

nonisolated enum MineAccountStatPolicy {
    static func formattedCount(_ value: Int?) -> String {
        guard let value else { return "-" }
        return BiliFormatters.compactCount(max(0, value))
    }

    static func appendingUnique(
        _ newEntries: [MineAccountRelationUser], to existingEntries: [MineAccountRelationUser]
    ) -> [MineAccountRelationUser] {
        var result = existingEntries
        var seen = Set(existingEntries.map(\.mid))
        for entry in newEntries where entry.mid > 0 && seen.insert(entry.mid).inserted {
            result.append(entry)
        }
        return result
    }

    static func filtered(
        _ entries: [MineAccountRelationUser], query: String
    ) -> [MineAccountRelationUser] {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return entries }
        return entries.filter { user in
            user.displayName.localizedCaseInsensitiveContains(keyword)
                || user.sign.localizedCaseInsensitiveContains(keyword)
                || String(user.mid).contains(keyword)
        }
    }

    static func updatedAttribute(
        _ current: Int?, isFollowing: Bool, isKnownFollower: Bool
    ) -> Int {
        if isFollowing {
            return (isKnownFollower || current == 6) ? 6 : 2
        }
        return 0
    }
}

@MainActor final class MineViewModel: ObservableObject {
    @Published var state: LoadingState = .idle
    @Published var loginMessage = ""
    @Published var qrLoginState: QRCodeLoginState = .idle
    @Published var historyState: LoadingState = .idle
    @Published var favoriteState: LoadingState = .idle
    @Published var watchLaterState: LoadingState = .idle
    @Published private(set) var followerCount: Int?
    @Published private(set) var followingCount: Int?
    @Published private(set) var isLoadingAccountStats = false
    @Published private(set) var historyLoadMoreState: LoadingState = .idle { didSet { accountLibraryRevision &+= 1 } }
    @Published private(set) var historyHasMore = false { didSet { accountLibraryRevision &+= 1 } }
    @Published var accountHistory: [AccountVideoEntry] = [] { didSet { accountLibraryRevision &+= 1 } }
    @Published var accountFavorites: [AccountVideoEntry] = [] { didSet { accountLibraryRevision &+= 1 } }
    @Published var accountWatchLater: [AccountVideoEntry] = [] { didSet { accountLibraryRevision &+= 1 } }
    @Published var favoriteFolders: [FavoriteFolder] = [] { didSet { accountLibraryRevision &+= 1 } }
    @Published var favoriteFolderEntries: [Int: [AccountVideoEntry]] = [:] { didSet { favoriteFolderRevision &+= 1 } }
    @Published var favoriteFolderEntryStates: [Int: LoadingState] = [:] { didSet { favoriteFolderRevision &+= 1 } }
    @Published private(set) var favoriteFolderLoadMoreStates: [Int: LoadingState] = [:] {
        didSet { favoriteFolderRevision &+= 1 }
    }
    @Published private(set) var favoriteFolderHasMore: [Int: Bool] = [:] { didSet { favoriteFolderRevision &+= 1 } }
    @Published private(set) var accountLibraryRevision = 0
    @Published private(set) var favoriteFolderRevision = 0
    let libraryManagement: AccountLibraryManagementController
    let api: BiliAPIClient
    private let sessionStore: SessionStore
    private var qrLoginTask: Task<Void, Never>?
    private let accountLibraryPageSize = 20
    private struct AccountReadID: Equatable {
        let mid: Int?
        let version: Int
        let loggedIn: Bool
        init(_ snapshot: BiliAPIClient.RequestSnapshot) {
            mid = snapshot.currentUserMID
            version = snapshot.playbackCredentialVersion
            loggedIn = snapshot.isLoggedIn
        }
    }
    // A row must authorize against the identity that displayed it, never a new current account.
    private(set) var historyDisplayToken = UUID()
    private var historyDisplayReadRequest: CloudHistoryReadRequest?
    @Published private(set) var deletingHistoryID: String?
    private var lastHistoryValidation: ContinuousClock.Instant?
    private var historyReadID: AccountReadID?
    private var historyReadGeneration = 0
    private var favoriteReadGeneration = 0
    private var watchLaterReadGeneration = 0
    private var favoriteFolderReadGenerations: [Int: Int] = [:]
    private var favoriteFolderLoadMoreGenerations: [Int: Int] = [:]
    private static func isCancellation(_ error: Error) -> Bool {
        Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled
    }
    var visibleAccountHistory: [AccountVideoEntry] {
        historyReadID == AccountReadID(api.requestSnapshot(purpose: .historyRead)) ? accountHistory : []
    }
    private func synchronizeHistoryIdentity(_ identity: AccountReadID) {
        guard historyReadID != identity else { return }
        historyReadID = identity
        invalidateHistoryDisplay()
        historyReadGeneration &+= 1
        accountHistory = []
        historyCursor = nil
        historyHasMore = false
        historyState = .idle
        historyLoadMoreState = .idle
    }
    private func currentHistoryRead(_ identity: AccountReadID, generation: Int) -> Bool {
        historyReadGeneration == generation && historyReadID == identity
            && AccountReadID(api.requestSnapshot(purpose: .historyRead)) == identity
    }
    private var historyCursor: AccountHistoryCursor?
    private var favoriteFolderPages: [Int: Int] = [:]
    private var managedLibraryIdentity: [BiliAccountPurpose: String] = [:]
    private var managedLibraryRevision: [String: Int] = [:]
    private var cachedAccountStatsByMID: [Int: (follower: Int?, following: Int?)] = [:]
    private var activeRelationStatMID: Int?
    init(api: BiliAPIClient, sessionStore: SessionStore) {
        self.libraryManagement = AccountLibraryManagementController(api: api)
        self.api = api
        self.sessionStore = sessionStore
    }
    func refreshUser() async {
        guard sessionStore.isLoggedIn else {
            clearAccountRelationStats()
            return
        }
        let snapshot = api.requestSnapshot(purpose: .main)
        let currentMID = snapshot.currentUserMID ?? sessionStore.user?.mid
        restoreCachedAccountStatsIfNeeded(forMID: currentMID)
        async let statsRefresh: Void = refreshAccountStats()
        let expectedID = AccountReadID(snapshot)
        func isCurrent() -> Bool {
            !Task.isCancelled && AccountReadID(api.requestSnapshot(purpose: .main)) == expectedID
        }
        do {
            let user = try await api.fetchNavUser(cookieHeader: snapshot.cookieHeader)
            if isCurrent(), let mid = snapshot.currentUserMID, user.mid == mid {
                sessionStore.updateAccountUser(mid: mid, user: user)
            }
        } catch BiliAPIError.missingSESSDATA {
            if isCurrent() { loginMessage = "登录已失效，请重新登录" }
        } catch BiliAPIError.api(code: -101, message: _) {
            if isCurrent() { loginMessage = "登录已失效，请重新登录" }
        } catch {
            // A cancelled or transient profile read must never invalidate stored accounts.
        }
        await statsRefresh
    }
    func refreshAccountStats() async {
        guard sessionStore.isLoggedIn else {
            clearAccountRelationStats()
            return
        }
        let snapshot = api.requestSnapshot(purpose: .main)
        let expectedMID = snapshot.currentUserMID ?? sessionStore.user?.mid
        let expectedVersion = snapshot.playbackCredentialVersion
        restoreCachedAccountStatsIfNeeded(forMID: expectedMID)
        isLoadingAccountStats = true
        defer { isLoadingAccountStats = false }
        do {
            let stat = try await api.fetchMineAccountNavStat()
            guard sessionStore.isLoggedIn else { return }
            let latest = api.requestSnapshot(purpose: .main)
            guard latest.playbackCredentialVersion == expectedVersion,
                latest.currentUserMID == snapshot.currentUserMID
            else { return }
            applyAccountStats(
                follower: stat.follower, following: stat.following, forMID: latest.currentUserMID ?? expectedMID)
        } catch {
            guard sessionStore.isLoggedIn, let fallbackMID = expectedMID, fallbackMID > 0 else { return }
            do {
                let stat = try await api.fetchMineAccountRelationStat(mid: fallbackMID)
                guard sessionStore.isLoggedIn else { return }
                let latest = api.requestSnapshot(purpose: .main)
                guard latest.playbackCredentialVersion == expectedVersion,
                    latest.currentUserMID == snapshot.currentUserMID
                else { return }
                applyAccountStats(
                    follower: stat.follower, following: stat.following, forMID: latest.currentUserMID ?? fallbackMID)
            } catch {
                // Keep cached counts on transient refresh failures.
            }
        }
    }
    func updateRelationCount(kind: MineAccountRelationKind, count: Int?, expectedMID: Int? = nil) {
        guard let count, count >= 0, sessionStore.isLoggedIn else { return }
        let resolvedMID = sessionStore.mainAccountMID ?? sessionStore.user?.mid
        if let expectedMID, let resolvedMID, expectedMID > 0, resolvedMID > 0, expectedMID != resolvedMID { return }
        switch kind {
        case .followers: followerCount = count
        case .followings: followingCount = count
        }
        if let resolvedMID, resolvedMID > 0 {
            cachedAccountStatsByMID[resolvedMID] = (follower: followerCount, following: followingCount)
            activeRelationStatMID = resolvedMID
        }
    }
    func adjustFollowingCount(by delta: Int, expectedMID: Int? = nil) {
        guard delta != 0, let current = followingCount else { return }
        updateRelationCount(kind: .followings, count: max(0, current + delta), expectedMID: expectedMID)
    }
    private func restoreCachedAccountStatsIfNeeded(forMID mid: Int?) {
        guard activeRelationStatMID != mid else { return }
        activeRelationStatMID = mid
        if let mid, mid > 0, let cached = cachedAccountStatsByMID[mid] {
            followerCount = cached.follower
            followingCount = cached.following
        } else {
            followerCount = nil
            followingCount = nil
        }
    }
    private func applyAccountStats(follower: Int?, following: Int?, forMID mid: Int?) {
        let resolvedFollower = follower.map { max(0, $0) }
        let resolvedFollowing = following.map { max(0, $0) }
        guard resolvedFollower != nil || resolvedFollowing != nil else { return }
        if let resolvedFollower { followerCount = resolvedFollower }
        if let resolvedFollowing { followingCount = resolvedFollowing }
        activeRelationStatMID = mid
        if let mid, mid > 0 {
            cachedAccountStatsByMID[mid] = (follower: followerCount, following: followingCount)
        }
    }
    private func clearAccountRelationStats(clearCache: Bool = false) {
        followerCount = nil
        followingCount = nil
        activeRelationStatMID = nil
        isLoadingAccountStats = false
        if clearCache { cachedAccountStatsByMID.removeAll() }
    }
    private func invalidateHistoryDisplay() {
        historyDisplayReadRequest = nil
        historyDisplayToken = UUID()
        deletingHistoryID = nil
        lastHistoryValidation = nil
    }
    func refreshHistoryOnEntry() async {
        let identity = AccountReadID(api.requestSnapshot(purpose: .historyRead))
        if historyReadID == identity, historyState == .loaded,
            let lastHistoryValidation, lastHistoryValidation.duration(to: .now) < .seconds(30) {
            return
        }
        await refreshHistory()
    }
    /// A typed resume may only originate from the real displayed row and its
    /// captured read scope. Never retag an older row with today's credentials.
    func referenceHistoryRequest(for entry: AccountVideoEntry, displayToken: UUID) -> CloudHistoryReadRequest? {
        let snapshot = api.requestSnapshot(purpose: .historyRead)
        guard displayToken == historyDisplayToken, historyReadID == AccountReadID(snapshot),
              let request = historyDisplayReadRequest, api.cloudHistoryReadRequest() == request,
              accountHistory.contains(entry) else { return nil }
        return request
    }
    func deleteHistoryEntry(_ entry: AccountVideoEntry, displayToken: UUID) async -> Result<Void, Error> {
        let snapshot = api.requestSnapshot(purpose: .historyRead)
        let identity = AccountReadID(snapshot)
        guard displayToken == historyDisplayToken, historyReadID == identity,
            snapshot.isLoggedIn, snapshot.currentUserMID != nil, snapshot.csrfToken?.isEmpty == false,
            deletingHistoryID == nil, let kid = entry.historyDeleteKID,
            accountHistory.contains(where: { $0.id == entry.id && $0.historyDeleteKID == kid })
        else { return .failure(CancellationError()) }
        deletingHistoryID = entry.id
        defer { if displayToken == historyDisplayToken { deletingHistoryID = nil } }
        do {
            let context = LibraryManagementContext(purpose: .historyRead, snapshot: snapshot)
            try await api.deleteHistoryItem(kid: kid, context: context)
            guard displayToken == historyDisplayToken, historyReadID == identity,
                AccountReadID(api.requestSnapshot(purpose: .historyRead)) == identity
            else { throw CancellationError() }
            // Do not let an older GET/pagination put the deleted row back.
            historyReadGeneration &+= 1
            accountHistory.removeAll { $0.historyDeleteKID == kid }
            historyState = .loaded
            historyLoadMoreState = .idle
            lastHistoryValidation = nil
            return .success(())
        } catch { return .failure(error) }
    }
    func refreshHistory() async {
        let snapshot = api.requestSnapshot(purpose: .historyRead)
        let sourceRequest = api.cloudHistoryReadRequest()
        let identity = AccountReadID(snapshot)
        synchronizeHistoryIdentity(identity)
        guard snapshot.isLoggedIn, !historyState.isLoading, !historyLoadMoreState.isLoading else { return }
        historyReadGeneration &+= 1
        let generation = historyReadGeneration
        historyState = .loading
        historyLoadMoreState = .idle
        do {
            let page = try await api.fetchAccountHistoryPage(pageSize: accountLibraryPageSize, identity: snapshot)
            try Task.checkCancellation()
            guard currentHistoryRead(identity, generation: generation) else { return }
            lastHistoryValidation = .now
            historyDisplayReadRequest = sourceRequest == api.cloudHistoryReadRequest() ? sourceRequest : nil
            accountHistory = Self.uniqued(page.entries)
            historyCursor = page.nextHistoryCursor
            historyHasMore = page.hasMore
            historyState = .loaded
        } catch {
            guard currentHistoryRead(identity, generation: generation) else { return }
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                historyState = accountHistory.isEmpty ? .idle : .loaded
            } else { historyState = .failed(error.localizedDescription) }
        }
    }
    func refreshFavorites() async {
        let revision = api.libraryStore.accountFavoriteChangeRevision
        let identity = api.requestSnapshot(purpose: .interaction)
        guard sessionStore.isLoggedIn else { return }
        favoriteReadGeneration &+= 1
        let generation = favoriteReadGeneration
        favoriteState = .loading
        defer {
            if favoriteReadGeneration == generation, favoriteState.isLoading {
                favoriteState = accountFavorites.isEmpty ? .idle : .loaded
            }
        }
        do {
            let folders = try await api.fetchFavoriteFolders()
            try Task.checkCancellation()
            guard favoriteReadGeneration == generation,
                await libraryReadMayApply(identity: identity, revision: revision, purpose: .interaction)
            else {
                return
            }
            let favorites = try await api.fetchAccountFavorites(knownFolders: folders)
            try Task.checkCancellation()
            guard favoriteReadGeneration == generation,
                await libraryReadMayApply(identity: identity, revision: revision, purpose: .interaction)
            else {
                return
            }
            libraryManagement.setDisplayedContext(identity, purpose: .interaction)
            favoriteFolders = folders
            accountFavorites = favorites
            favoriteState = .loaded
        } catch {
            guard favoriteReadGeneration == generation else { return }
            if Self.isCancellation(error) {
                favoriteState = accountFavorites.isEmpty ? .idle : .loaded
            } else if await libraryReadMayApply(identity: identity, revision: revision, purpose: .interaction) {
                favoriteState = .failed(error.localizedDescription)
            }
        }
    }
    func refreshWatchLater() async {
        let revision = api.libraryStore.accountWatchLaterChangeRevision
        let identity = api.requestSnapshot(purpose: .historyRead)
        guard sessionStore.isLoggedIn else { return }
        watchLaterReadGeneration &+= 1
        let generation = watchLaterReadGeneration
        watchLaterState = .loading
        defer {
            if watchLaterReadGeneration == generation, watchLaterState.isLoading {
                watchLaterState = accountWatchLater.isEmpty ? .idle : .loaded
            }
        }
        do {
            let entries = try await api.fetchAccountWatchLater()
            try Task.checkCancellation()
            guard watchLaterReadGeneration == generation,
                await libraryReadMayApply(identity: identity, revision: revision, purpose: .historyRead)
            else {
                return
            }
            libraryManagement.setDisplayedContext(identity, purpose: .historyRead)
            accountWatchLater = Self.uniqued(entries)
            watchLaterState = .loaded
        } catch {
            guard watchLaterReadGeneration == generation else { return }
            if Self.isCancellation(error) {
                watchLaterState = accountWatchLater.isEmpty ? .idle : .loaded
            } else if await libraryReadMayApply(identity: identity, revision: revision, purpose: .historyRead) {
                watchLaterState = .failed(error.localizedDescription)
            }
        }
    }
    func refreshFavoriteFolder(_ folder: FavoriteFolder) async {
        let revision = api.libraryStore.accountFavoriteChangeRevision
        let identity = api.requestSnapshot(purpose: .interaction)
        guard sessionStore.isLoggedIn else { return }
        let generation = (favoriteFolderReadGenerations[folder.id] ?? 0) &+ 1
        favoriteFolderReadGenerations[folder.id] = generation
        favoriteFolderLoadMoreGenerations[folder.id] = (favoriteFolderLoadMoreGenerations[folder.id] ?? 0) &+ 1
        favoriteFolderEntryStates[folder.id] = .loading
        favoriteFolderLoadMoreStates[folder.id] = .idle
        let loadedPages = max(favoriteFolderPages[folder.id] ?? 1, 1)
        favoriteFolderPages[folder.id] = 1
        favoriteFolderHasMore[folder.id] = false
        let folderID = folder.id
        let pageSize = accountLibraryPageSize
        let api = api
        defer {
            if favoriteFolderReadGenerations[folderID] == generation,
               favoriteFolderEntryStates[folderID]?.isLoading == true
            {
                let hasCached = !(favoriteFolderEntries[folderID]?.isEmpty ?? true)
                favoriteFolderEntryStates[folderID] = hasCached ? .loaded : .idle
            }
        }
        do {
            async let foldersTask = api.fetchFavoriteFolders()
            let pagesByNumber: [Int: AccountVideoEntryPage] = try await withThrowingTaskGroup(
                of: (Int, AccountVideoEntryPage).self
            ) { group in
                for number in 1...loadedPages {
                    group.addTask {
                        let page = try await api.fetchFavoriteFolderVideoPage(
                            folderID: folderID, page: number, pageSize: pageSize)
                        return (number, page)
                    }
                }
                var results: [Int: AccountVideoEntryPage] = [:]
                results.reserveCapacity(loadedPages)
                for try await (number, page) in group {
                    results[number] = page
                }
                return results
            }
            let folders = try await foldersTask
            try Task.checkCancellation()
            guard favoriteFolderReadGenerations[folderID] == generation,
                await libraryReadMayApply(identity: identity, revision: revision, purpose: .interaction)
            else {
                return
            }
            var entries: [AccountVideoEntry] = []
            var more = false
            var finalPage = 1
            for number in 1...loadedPages {
                guard let page = pagesByNumber[number] else { break }
                entries = Self.appendingUnique(page.entries, to: entries)
                more = page.hasMore
                finalPage = number
                if !more { break }
            }
            favoriteFolders = folders
            libraryManagement.setDisplayedContext(identity, purpose: .interaction)
            favoriteFolderEntries[folder.id] = entries
            favoriteFolderHasMore[folder.id] = more
            favoriteFolderPages[folder.id] = finalPage
            favoriteFolderEntryStates[folder.id] = .loaded
        } catch {
            guard favoriteFolderReadGenerations[folderID] == generation else { return }
            if Self.isCancellation(error) {
                let hasCached = !(favoriteFolderEntries[folderID]?.isEmpty ?? true)
                favoriteFolderEntryStates[folderID] = hasCached ? .loaded : .idle
            } else if await libraryReadMayApply(identity: identity, revision: revision, purpose: .interaction) {
                favoriteFolderEntryStates[folder.id] = .failed(error.localizedDescription)
            }
        }
    }
    func loadMoreHistoryIfNeeded(current item: AccountVideoEntry?) async {
        guard let item, accountHistory.last?.id == item.id else { return }
        await loadMoreHistory()
    }
    func loadMoreHistory() async {
        let snapshot = api.requestSnapshot(purpose: .historyRead)
        let sourceRequest = api.cloudHistoryReadRequest()
        let identity = AccountReadID(snapshot)
        guard historyReadID == identity, snapshot.isLoggedIn, historyHasMore,
            !historyState.isLoading, !historyLoadMoreState.isLoading else {
            return
        }
        let generation = historyReadGeneration
        historyLoadMoreState = .loading
        do {
            let page = try await api.fetchAccountHistoryPage(
                cursor: historyCursor, pageSize: accountLibraryPageSize, identity: snapshot)
            try Task.checkCancellation()
            guard currentHistoryRead(identity, generation: generation) else { return }
            let previousCount = accountHistory.count
            // Never combine rows from different privacy generations into
            // one authorized display. A fresh full GET can re-establish it.
            if sourceRequest != historyDisplayReadRequest || sourceRequest != api.cloudHistoryReadRequest() {
                historyDisplayReadRequest = nil
            }
            accountHistory = Self.appendingUnique(page.entries, to: accountHistory)
            historyCursor = page.nextHistoryCursor
            historyHasMore = page.hasMore && accountHistory.count > previousCount
            historyLoadMoreState = .idle
        } catch {
            guard currentHistoryRead(identity, generation: generation) else { return }
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                historyLoadMoreState = .idle
            } else { historyLoadMoreState = .failed(error.localizedDescription) }
        }
    }
    func loadMoreFavoriteFolderIfNeeded(_ folder: FavoriteFolder, current item: AccountVideoEntry?) async {
        guard let item, favoriteFolderEntries[folder.id]?.last?.id == item.id else { return }
        await loadMoreFavoriteFolder(folder)
    }
    func loadMoreFavoriteFolder(_ folder: FavoriteFolder) async {
        let revision = api.libraryStore.accountFavoriteChangeRevision
        let identity = api.requestSnapshot(purpose: .interaction)
        let folderID = folder.id
        guard sessionStore.isLoggedIn, favoriteFolderHasMore[folderID] == true,
            !(favoriteFolderEntryStates[folderID]?.isLoading ?? false),
            !(favoriteFolderLoadMoreStates[folderID]?.isLoading ?? false)
        else { return }
        let generation = (favoriteFolderLoadMoreGenerations[folderID] ?? 0) &+ 1
        favoriteFolderLoadMoreGenerations[folderID] = generation
        let nextPage = (favoriteFolderPages[folderID] ?? 1) + 1
        favoriteFolderLoadMoreStates[folderID] = .loading
        defer {
            if favoriteFolderLoadMoreGenerations[folderID] == generation,
               favoriteFolderLoadMoreStates[folderID]?.isLoading == true
            {
                favoriteFolderLoadMoreStates[folderID] = .idle
            }
        }
        do {
            let page = try await api.fetchFavoriteFolderVideoPage(
                folderID: folderID, page: nextPage, pageSize: accountLibraryPageSize)
            try Task.checkCancellation()
            guard favoriteFolderLoadMoreGenerations[folderID] == generation,
                await libraryReadMayApply(identity: identity, revision: revision, purpose: .interaction)
            else {
                return
            }
            let previousCount = favoriteFolderEntries[folderID]?.count ?? 0
            favoriteFolderEntries[folderID] = Self.appendingUnique(
                page.entries, to: favoriteFolderEntries[folderID] ?? [])
            favoriteFolderPages[folderID] = nextPage
            favoriteFolderHasMore[folderID] =
                page.hasMore && (favoriteFolderEntries[folderID]?.count ?? 0) > previousCount
            favoriteFolderLoadMoreStates[folderID] = .idle
        } catch {
            guard favoriteFolderLoadMoreGenerations[folderID] == generation else { return }
            if Self.isCancellation(error) {
                favoriteFolderLoadMoreStates[folderID] = .idle
            } else if await libraryReadMayApply(identity: identity, revision: revision, purpose: .interaction) {
                favoriteFolderLoadMoreStates[folderID] = .failed(error.localizedDescription)
            }
        }
    }
    func completeWebLogin(with cookies: [HTTPCookie]) async {
        do {
            cancelQRCodeLogin()
            try sessionStore.saveLoginCookies(cookies, credentialKind: .web)
            loginMessage = "网页登录成功，首页推荐建议优先选择网页端。"
            await refreshUser()
        } catch { loginMessage = error.localizedDescription }
    }
    func logout() {
        cancelQRCodeLogin()
        try? sessionStore.logout()
        BiliWebCookieStore.clearLoginCookies()
        resetAccountLibraryState()
        clearAccountRelationStats(clearCache: true)
        loginMessage = ""
        qrLoginState = .idle
    }
    func startQRCodeLogin() async {
        cancelQRCodeLogin()
        qrLoginState = .loading
        loginMessage = ""
        do {
            let info = try await api.generateAppQRCodeLogin()
            guard !Task.isCancelled else { return }
            let autoConfirmMessage: String
            do {
                try await api.confirmAppQRCodeLoginWithCurrentSession(authCode: info.qrcodeKey)
                autoConfirmMessage = ""
            } catch { autoConfirmMessage = error.localizedDescription }
            guard !Task.isCancelled else { return }
            qrLoginState =
                autoConfirmMessage.isEmpty
                ? .scanned(info, "已用当前账号确认，正在获取移动端凭证") : .waiting(info, "自动确认未完成：\(autoConfirmMessage)。可用 B 站扫码或打开确认")
            qrLoginTask = Task { [weak self] in await self?.pollQRCodeLogin(info) }
        } catch { qrLoginState = .failed(error.localizedDescription) }
    }
    func cancelQRCodeLogin() {
        qrLoginTask?.cancel()
        qrLoginTask = nil
    }
    func sendAppSMSCode(phone: String, countryCode: String) async throws -> String {
        cancelQRCodeLogin()
        let info = try await api.sendAppSMSCode(
            phone: Self.normalizedPhone(phone), countryCode: Self.normalizedCountryCode(countryCode))
        guard let captchaKey = info.captchaKey, !captchaKey.isEmpty else { throw BiliAPIError.missingPayload }
        return captchaKey
    }
    func completeAppSMSLogin(phone: String, countryCode: String, code: String, captchaKey: String) async throws {
        cancelQRCodeLogin()
        let loginData = try await api.loginWithAppSMS(
            phone: Self.normalizedPhone(phone), countryCode: Self.normalizedCountryCode(countryCode),
            code: code.trimmingCharacters(in: .whitespacesAndNewlines), captchaKey: captchaKey)
        let cookieValues = loginData.loginCookieValues
        guard !cookieValues.isEmpty else { throw BiliAPIError.missingPayload }
        try sessionStore.saveLoginCookies(cookieValues, credentialKind: .appSMS)
        guard sessionStore.isLoggedIn else { throw BiliAPIError.missingSESSDATA }
        loginMessage = sessionStore.appAccessKey() == nil ? "登录成功，但没有拿到 access_key" : "短信登录成功，App 端推荐会更接近官方客户端。"
        await refreshUser()
    }
    private func pollQRCodeLogin(_ info: QRCodeLoginInfo) async {
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            do {
                let result = try await api.pollAppQRCodeLogin(authCode: info.qrcodeKey)
                switch result.status {
                case .waitingForScan:
                    if case .waiting = qrLoginState { break }
                    qrLoginState = .waiting(info, result.message ?? "请使用 B 站客户端扫码")
                case .waitingForConfirm: qrLoginState = .scanned(info, result.message ?? "已扫码，请在手机上确认")
                case .expired:
                    qrLoginState = .expired(result.message ?? "二维码已过期")
                    return
                case .confirmed:
                    guard let loginData = result.loginData else {
                        qrLoginState = .failed("登录成功但没有拿到移动端凭证，请改用网页登录。")
                        return
                    }
                    let cookieValues = loginData.loginCookieValues
                    guard !cookieValues.isEmpty else {
                        qrLoginState = .failed("登录成功但没有拿到 Cookie，请改用网页登录。")
                        return
                    }
                    try sessionStore.saveLoginCookies(cookieValues, credentialKind: .appQRCodeTV)
                    guard sessionStore.isLoggedIn else {
                        qrLoginState = .failed("登录成功但没有拿到 Cookie，请改用网页登录。")
                        return
                    }
                    if sessionStore.appAccessKey() == nil {
                        loginMessage = "登录成功，但没有拿到 access_key"
                        qrLoginState = .succeeded("登录成功，但移动端凭证缺失")
                    } else {
                        loginMessage = "扫码登录成功；如 App 端推荐不准，可改用短信登录或网页端推荐。"
                        qrLoginState = .succeeded("扫码登录成功")
                    }
                    await refreshUser()
                    return
                case .unknown(let code): qrLoginState = .waiting(info, "\(result.message ?? "未知状态") (\(code))")
                }
            } catch {
                if !Task.isCancelled, !Self.isTransientQRCodePollingError(error) {
                    qrLoginState = .waiting(info, error.localizedDescription)
                }
            }
        }
    }
    private nonisolated static func normalizedPhone(_ value: String) -> String {
        value.filter(\.isNumber).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private nonisolated static func normalizedCountryCode(_ value: String) -> String {
        let digits = value.filter(\.isNumber)
        return digits.isEmpty ? "86" : digits
    }
    private nonisolated static func isTransientQRCodePollingError(_ error: Error) -> Bool {
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else { return false }
        switch URLError.Code(rawValue: nsError.code) {
        case .networkConnectionLost, .notConnectedToInternet, .timedOut, .cancelled: return true
        default: return false
        }
    }
    func synchronizeManagedLibrary(kind: AccountLibraryKind, folder: FavoriteFolder? = nil) async {
        if kind == .history {
            synchronizeHistoryIdentity(AccountReadID(api.requestSnapshot(purpose: .historyRead)))
            return
        }
        let purpose: BiliAccountPurpose = kind == .watchLater ? .historyRead : .interaction
        let snapshot = api.requestSnapshot(purpose: purpose)
        let key = "\(snapshot.currentUserMID ?? 0)-\(snapshot.playbackCredentialVersion)-\(snapshot.isLoggedIn)"
        let changedAccount = managedLibraryIdentity[purpose] != key
        let pageKey = "\(purpose.rawValue)-\(folder?.id ?? 0)"
        let changedData = managedLibraryRevision[pageKey] != api.libraryStore.accountLibraryRevision(for: purpose)
        if changedAccount {
            libraryManagement.clearDisplayedContext(purpose: purpose)
            if purpose == .historyRead {
                accountWatchLater = []
                watchLaterState = .idle
            } else {
                resetFavoriteLibraryState()
            }
        }
        managedLibraryIdentity[purpose] = key
        managedLibraryRevision[pageKey] = api.libraryStore.accountLibraryRevision(for: purpose)
        guard snapshot.isLoggedIn, changedAccount || changedData else { return }
        if let folder {
            guard folder.canManage(accountMID: snapshot.currentUserMID) else {
                favoriteFolderEntryStates[folder.id] = .failed("该收藏夹不属于当前收藏账号")
                return
            }
            await refreshFavoriteFolder(folder)
        } else if kind == .favorites {
            await refreshFavorites()
        } else if kind == .watchLater {
            await refreshWatchLater()
        }
    }
    private func libraryReadMayApply(
        identity: BiliAPIClient.RequestSnapshot, revision: Int, purpose: BiliAccountPurpose
    ) async -> Bool {
        let current = api.requestSnapshot(purpose: purpose)
        return api.libraryStore.accountLibraryRevision(for: purpose) == revision && current.isLoggedIn
            && current.currentUserMID == identity.currentUserMID
            && current.playbackCredentialVersion == identity.playbackCredentialVersion
            && current.cookieHeader == identity.cookieHeader
    }
    private func resetFavoriteLibraryState() {
        favoriteReadGeneration &+= 1
        favoriteFolderReadGenerations.removeAll()
        favoriteFolderLoadMoreGenerations.removeAll()
        favoriteFolders = []
        accountFavorites = []
        favoriteFolderEntries = [:]
        favoriteFolderEntryStates = [:]
        favoriteFolderLoadMoreStates = [:]
        favoriteFolderPages = [:]
        favoriteFolderHasMore = [:]
        favoriteState = .idle
    }
    private func resetAccountLibraryState() {
        historyReadGeneration &+= 1
        watchLaterReadGeneration &+= 1
        historyReadID = nil
        invalidateHistoryDisplay()
        accountHistory = []
        accountWatchLater = []
        historyLoadMoreState = .idle
        historyHasMore = false
        historyCursor = nil
        historyState = .idle
        watchLaterState = .idle
        resetFavoriteLibraryState()
    }
    private nonisolated static func uniqued(_ entries: [AccountVideoEntry]) -> [AccountVideoEntry] {
        appendingUnique(entries, to: [])
    }
    private nonisolated static func appendingUnique(
        _ newEntries: [AccountVideoEntry], to existingEntries: [AccountVideoEntry]
    ) -> [AccountVideoEntry] {
        var result = existingEntries
        var seen = Set(existingEntries.map(\.id))
        for entry in newEntries where seen.insert(entry.id).inserted { result.append(entry) }
        return result
    }
}

enum QRCodeLoginState: Equatable {
    case idle
    case loading
    case waiting(QRCodeLoginInfo, String)
    case scanned(QRCodeLoginInfo, String)
    case expired(String)
    case succeeded(String)
    case failed(String)
    var codeInfo: QRCodeLoginInfo? {
        switch self {
        case .waiting(let info, _), .scanned(let info, _): return info
        default: return nil
        }
    }
    var message: String {
        switch self {
        case .idle: return ""
        case .loading: return "正在生成二维码"
        case .waiting(_, let message), .scanned(_, let message), .expired(let message), .succeeded(let message),
            .failed(let message):
            return message
        }
    }
}
