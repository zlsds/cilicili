import Combine
import Foundation
import SwiftUI

enum SearchSortOrder: String, CaseIterable, Identifiable, Hashable {
    case comprehensive, mostPlayed, newest, mostSaved
    var id: String { rawValue }
    var title: String {
        switch self {
        case .comprehensive: "综合排序"
        case .mostPlayed: "最多播放"
        case .newest: "最新发布"
        case .mostSaved: "最多收藏"
        }
    }
    var apiValue: String? {
        switch self {
        case .comprehensive: nil
        case .mostPlayed: "click"
        case .newest: "pubdate"
        case .mostSaved: "stow"
        }
    }
}

enum SearchScope: String, CaseIterable, Identifiable, Hashable, Sendable {
    case video, live, bangumi, movie, article, user
    var id: String { rawValue }
    var title: String {
        switch self {
        case .video: "视频"
        case .live: "直播"
        case .bangumi: "番剧"
        case .movie: "影视"
        case .article: "专栏"
        case .user: "UP主"
        }
    }
    var systemImage: String {
        switch self {
        case .video: "play.rectangle"
        case .live: "dot.radiowaves.left.and.right"
        case .bangumi: "play.tv"
        case .movie: "film"
        case .article: "doc.text"
        case .user: "person.crop.circle"
        }
    }
    var supportsOrder: Bool { self == .video }
}

enum SearchResultItem: Identifiable, Hashable, Sendable {
    case video(VideoItem)
    case live(SearchLiveRoomItem)
    case user(SearchUserItem)
    case bangumi(SearchMediaItem)
    case movie(SearchMediaItem)
    case article(SearchArticleItem)
    private var scope: SearchScope {
        switch self {
        case .video: .video
        case .live: .live
        case .user: .user
        case .bangumi: .bangumi
        case .movie: .movie
        case .article: .article
        }
    }
    var id: String {
        switch self {
        case .video(let video): "video-\(video.id)"
        case .live(let room): "live-\(room.roomID)"
        case .user(let user): "user-\(user.id)"
        case .bangumi(let media): "bangumi-\(media.id)"
        case .movie(let media): "movie-\(media.id)"
        case .article(let article): "article-\(article.id)"
        }
    }
    var sectionTitle: String { scope.title }
    var sectionSystemImage: String { scope.systemImage }
}

nonisolated struct SearchSuggestionEntry: Identifiable, Hashable, Sendable {
    enum Source: Hashable, Sendable { case history, remote }
    let value: String
    let highlightedMarkup: String?
    let source: Source
    var id: String { "\(source)-\(value)" }
}

nonisolated protocol SearchAPIProviding: Sendable {
    func fetchHotSearch() async throws -> [HotSearchItem]
    func fetchSearchSuggest(term: String) async throws -> [SearchSuggestItem]
    func searchVideos(keyword: String, page: Int, order: String?) async throws -> [VideoItem]
    func searchLiveRooms(keyword: String, page: Int) async throws -> [SearchLiveRoomItem]
    func searchUsers(keyword: String, page: Int) async throws -> [SearchUserItem]
    func searchBangumi(keyword: String, page: Int) async throws -> [SearchMediaItem]
    func searchMovies(keyword: String, page: Int) async throws -> [SearchMediaItem]
    func searchArticles(keyword: String, page: Int) async throws -> [SearchArticleItem]
}

extension BiliAPIClient: SearchAPIProviding {}

@MainActor final class SearchViewModel: ObservableObject {
    @Published var query = ""
    @Published var selectedScope: SearchScope = .video
    @Published var selectedOrder: SearchSortOrder = .comprehensive
    @Published var hotSearches: [HotSearchItem] = []
    @Published var suggestions: [SearchSuggestItem] = []
    @Published var results: [SearchResultItem] = []
    @Published var state: LoadingState = .idle
    @Published var hotSearchState: LoadingState = .idle
    @Published private(set) var searchHistory: [String] = []
    private(set) var hotSearchesRevision = 0
    private(set) var suggestionsRevision = 0
    private(set) var resultsRevision = 0
    static let maxSearchHistoryCount = 10
    static let suggestionDebounceDelay: Duration = .milliseconds(120)
    static let maxDisplayedSuggestions = 8
    static let maxMatchedHistorySuggestions = 2
    private static let searchHistoryStorageKey = "bili.search.recentHistory"
    private static let paginationPrefetchWindow = 4
    private static let scopeResultCacheLimit = 12
    private static let scopeResultCacheTTL: TimeInterval = 120
    private struct ScopeResultCacheKey: Hashable {
        let keyword: String
        let scope: SearchScope
        let order: SearchSortOrder
    }
    private struct ScopeResultCacheEntry {
        let results: [SearchResultItem]
        let page: Int
        let hasMore: Bool
        let cachedAt: Date
    }
    private let api: any SearchAPIProviding
    private let historyDefaults: UserDefaults
    private let debouncer = TaskDebouncer()
    private var activeSearchTask, activeLoadMoreTask, coverPrefetchTask: Task<Void, Never>?
    private var scopeResultCache: [ScopeResultCacheKey: ScopeResultCacheEntry] = [:]
    private var scopeResultCacheOrder: [ScopeResultCacheKey] = []
    private var page = 1
    private var lastKeyword = ""
    @Published private(set) var hasMore = false
    private var searchGeneration = 0
    private var coverPrefetchAspectRatio: VideoCoverAspectRatio = .defaultValue
    private var coverPrefetchDisplayScale: CGFloat = 3
    init(api: any SearchAPIProviding, historyDefaults: UserDefaults = .standard) {
        self.api = api
        self.historyDefaults = historyDefaults
        self.searchHistory = Self.loadSearchHistory(from: historyDefaults)
    }
    var showsDiscovery: Bool { results.isEmpty && lastKeyword.isEmpty }
    var showsSuggestions: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && lastKeyword.isEmpty }
    var showsEmptyResults: Bool { results.isEmpty && !lastKeyword.isEmpty && state == .loaded }
    var searchPrompt: String { "搜索\(selectedScope.title)" }
    var emptyResultsTitle: String { "没有找到\(selectedScope.title)" }
    var displayedSuggestions: [SearchSuggestionEntry] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return [] }
        let lower = term.lowercased()
        let prefix = searchHistory.filter { $0.lowercased().hasPrefix(lower) }
        let contains = searchHistory.filter { !$0.lowercased().hasPrefix(lower) && $0.lowercased().contains(lower) }
        var combined = (prefix + contains).prefix(Self.maxMatchedHistorySuggestions).map {
            SearchSuggestionEntry(value: $0, highlightedMarkup: nil, source: .history)
        }
        var seen = Set(combined.map { $0.value.lowercased() })
        for item in suggestions where seen.insert(item.value.lowercased()).inserted {
            combined.append(SearchSuggestionEntry(value: item.value, highlightedMarkup: item.name, source: .remote))
            if combined.count >= Self.maxDisplayedSuggestions { break }
        }
        return combined
    }
    func loadHotSearch() async {
        guard !hotSearchState.isLoading else { return }
        hotSearchState = .loading
        do {
            let values = try await api.fetchHotSearch()
            if hotSearches != values {
                hotSearches = values
                hotSearchesRevision &+= 1
            }
            hotSearchState = .loaded
        } catch is CancellationError {
            hotSearchState = .idle
        } catch {
            hotSearchState = Task.isCancelled ? .idle : .failed(error.localizedDescription)
        }
    }
    func restoreDiscoveryState(loadHotSearches: Bool = true) async {
        guard showsDiscovery, loadHotSearches, hotSearches.isEmpty, hotSearchState != .loaded else { return }
        await loadHotSearch()
    }
    func queryChanged() {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else {
            debouncer.cancel()
            resetSearchState(clearSuggestions: true)
            return
        }
        if BiliSearchSubmission.classify(term) != .keyword {
            debouncer.cancel()
            resetSearchState(clearSuggestions:true)
            return
        }
        if term != lastKeyword { resetSearchState(clearSuggestions: false) }
        debouncer.schedule(delay: Self.suggestionDebounceDelay) { [weak self] in await self?.loadSuggestions(term: term)
        }
    }
    func clearQuery() {
        debouncer.cancel()
        query = ""
        resetSearchState(clearSuggestions: true)
    }
    func search(_ keyword: String? = nil, preservesExistingResults: Bool = false) async {
        let term = (keyword ?? query).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return }
        recordSearchHistory(term)
        debouncer.cancel()
        invalidateSearchRequests()
        let generation = searchGeneration
        query = term
        page = 1
        lastKeyword = term
        hasMore = false
        updateSuggestions([])
        if !preservesExistingResults {
            updateResults([])
        }
        state = .loading
        let scope = selectedScope
        let order = selectedOrder
        let task = Task<Void, Never> { [weak self] in
            await self?.performSearch(
                keyword: term, generation: generation, scope: scope, order: order,
                preservesExistingResults: preservesExistingResults)
        }
        activeSearchTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }
    func searchHotSearch(_ item: HotSearchItem) async {
        selectedScope = .video
        selectedOrder = .comprehensive
        await search(item.keyword)
    }
    func searchSuggestion(_ item: SearchSuggestItem) async { await search(item.value) }
    func searchSuggestion(_ entry: SearchSuggestionEntry) async { await search(entry.value) }
    func applySuggestionToQuery(_ text: String) {
        query = text
        queryChanged()
    }
    func searchHistoryItem(_ keyword: String) async { await search(keyword) }
    func removeSearchHistoryItem(_ keyword: String) {
        searchHistory.removeAll { $0 == keyword }
        historyDefaults.set(searchHistory, forKey: Self.searchHistoryStorageKey)
    }
    func clearSearchHistory() {
        searchHistory = []
        historyDefaults.removeObject(forKey: Self.searchHistoryStorageKey)
    }
    func selectScope(_ scope: SearchScope, animation: Animation? = nil) async {
        guard selectedScope != scope else { return }
        cacheCurrentScopeResults()
        if let animation { withAnimation(animation) { selectedScope = scope } } else { selectedScope = scope }
        guard !lastKeyword.isEmpty else { return }
        if restoreCachedScopeResults(keyword: lastKeyword, scope: scope, order: selectedOrder) {
            return
        }
        await search(lastKeyword, preservesExistingResults: false)
    }
    func selectOrder(_ order: SearchSortOrder) async {
        guard selectedOrder != order else { return }
        cacheCurrentScopeResults()
        selectedOrder = order
        guard selectedScope.supportsOrder, !lastKeyword.isEmpty else { return }
        if restoreCachedScopeResults(keyword: lastKeyword, scope: selectedScope, order: order) {
            return
        }
        await search(lastKeyword, preservesExistingResults: true)
    }
    func retryLoadMore() async {
        await loadMoreIfNeeded(current: results.last)
    }
    func updateCoverPrefetchProfile(coverAspectRatio: VideoCoverAspectRatio, displayScale: CGFloat) {
        let normalizedScale = max(displayScale, 1)
        guard coverPrefetchAspectRatio != coverAspectRatio || abs(coverPrefetchDisplayScale - normalizedScale) > 0.01
        else { return }
        coverPrefetchAspectRatio = coverAspectRatio
        coverPrefetchDisplayScale = normalizedScale
        if !results.isEmpty {
            scheduleCoverPrefetch(for: results)
        }
    }
    func loadMoreIfNeeded(
        current item: SearchResultItem?, prefetchWindow: Int = SearchViewModel.paginationPrefetchWindow
    ) async {
        let effectiveWindow = max(Self.paginationPrefetchWindow, prefetchWindow)
        guard let item, !state.isLoading, !lastKeyword.isEmpty, hasMore,
            let index = results.lastIndex(where: { $0.id == item.id }),
            index >= max(0, results.count - effectiveWindow)
        else { return }
        let generation = searchGeneration
        let keyword = lastKeyword
        let nextPage = page + 1
        let scope = selectedScope
        let order = selectedOrder
        page = nextPage
        state = .loading
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            defer {
                if self.searchGeneration == generation {
                    self.activeLoadMoreTask = nil
                    if self.state.isLoading {
                        self.page = max(1, self.page - 1)
                        self.state = .loaded
                    }
                }
            }
            do {
                let more = try await self.fetchResults(keyword: keyword, page: nextPage, scope: scope, order: order)
                try Task.checkCancellation()
                guard generation == self.searchGeneration else { return }
                let existing = Set(self.results.map(\.id))
                let unique = more.filter { !existing.contains($0.id) }
                if more.isEmpty || unique.isEmpty { self.hasMore = false }
                if !unique.isEmpty {
                    self.results.append(contentsOf: unique)
                    self.resultsRevision &+= 1
                    self.scheduleCoverPrefetch(for: unique)
                }
                self.state = .loaded
                self.cacheCurrentScopeResults()
            } catch is CancellationError {
                guard generation == self.searchGeneration else { return }
                self.page = max(1, self.page - 1)
                self.state = .loaded
            } catch {
                guard generation == self.searchGeneration else { return }
                self.page = max(1, self.page - 1)
                self.state = .failed(error.localizedDescription)
            }
        }
        activeLoadMoreTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }
    private func performSearch(
        keyword: String, generation: Int, scope: SearchScope, order: SearchSortOrder,
        preservesExistingResults: Bool = false
    ) async {
        do {
            let fetched = try await fetchResults(keyword: keyword, page: 1, scope: scope, order: order)
            try Task.checkCancellation()
            guard generation == searchGeneration else { return }
            updateResults(fetched)
            scheduleCoverPrefetch(for: fetched)
            hasMore = !fetched.isEmpty
            state = .loaded
            cacheCurrentScopeResults()
        } catch is CancellationError {
            if generation == searchGeneration { state = results.isEmpty ? .idle : .loaded }
        } catch {
            if generation == searchGeneration {
                if !preservesExistingResults {
                    updateResults([])
                    hasMore = false
                }
                state = .failed(error.localizedDescription)
            }
        }
    }
    private func fetchResults(keyword: String, page: Int, scope: SearchScope, order: SearchSortOrder) async throws
        -> [SearchResultItem]
    {
        switch scope {
        case .video:
            try await api.searchVideos(keyword: keyword, page: page, order: order.apiValue).map(SearchResultItem.video)
        case .live: try await api.searchLiveRooms(keyword: keyword, page: page).map(SearchResultItem.live)
        case .bangumi: try await api.searchBangumi(keyword: keyword, page: page).map(SearchResultItem.bangumi)
        case .movie: try await api.searchMovies(keyword: keyword, page: page).map(SearchResultItem.movie)
        case .article: try await api.searchArticles(keyword: keyword, page: page).map(SearchResultItem.article)
        case .user: try await api.searchUsers(keyword: keyword, page: page).map(SearchResultItem.user)
        }
    }
    private func loadSuggestions(term: String) async {
        let generation = searchGeneration
        let fetched = try? await api.fetchSearchSuggest(term: term)
        guard generation == searchGeneration, lastKeyword.isEmpty,
            query.trimmingCharacters(in: .whitespacesAndNewlines) == term
        else { return }
        updateSuggestions(fetched ?? [])
    }
    private func recordSearchHistory(_ keyword: String) {
        let next = Array(([keyword] + searchHistory.filter { $0 != keyword }).prefix(Self.maxSearchHistoryCount))
        searchHistory = next
        historyDefaults.set(next, forKey: Self.searchHistoryStorageKey)
    }
    private static func loadSearchHistory(from defaults: UserDefaults) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for item in defaults.stringArray(forKey: searchHistoryStorageKey) ?? [] {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
            if result.count >= maxSearchHistoryCount { break }
        }
        return result
    }
    private func resetSearchState(clearSuggestions: Bool) {
        invalidateSearchRequests()
        if clearSuggestions { updateSuggestions([]) }
        updateResults([])
        lastKeyword = ""
        hasMore = false
        state = .idle
    }
    private func updateSuggestions(_ values: [SearchSuggestItem]) {
        guard suggestions != values else { return }
        suggestions = values
        suggestionsRevision &+= 1
    }
    private func updateResults(_ values: [SearchResultItem]) {
        guard results != values else { return }
        results = values
        resultsRevision &+= 1
    }
    private func cacheCurrentScopeResults() {
        guard !lastKeyword.isEmpty, state == .loaded else { return }
        let effectiveOrder: SearchSortOrder = selectedScope.supportsOrder ? selectedOrder : .comprehensive
        let key = ScopeResultCacheKey(keyword: lastKeyword, scope: selectedScope, order: effectiveOrder)
        scopeResultCache[key] = ScopeResultCacheEntry(
            results: results, page: page, hasMore: hasMore, cachedAt: Date())
        scopeResultCacheOrder.removeAll { $0 == key }
        scopeResultCacheOrder.append(key)
        while scopeResultCacheOrder.count > Self.scopeResultCacheLimit {
            let evicted = scopeResultCacheOrder.removeFirst()
            scopeResultCache.removeValue(forKey: evicted)
        }
    }
    private func restoreCachedScopeResults(keyword: String, scope: SearchScope, order: SearchSortOrder) -> Bool {
        let effectiveOrder: SearchSortOrder = scope.supportsOrder ? order : .comprehensive
        let key = ScopeResultCacheKey(keyword: keyword, scope: scope, order: effectiveOrder)
        guard let entry = scopeResultCache[key] else { return false }
        guard Date().timeIntervalSince(entry.cachedAt) <= Self.scopeResultCacheTTL else {
            scopeResultCache.removeValue(forKey: key)
            scopeResultCacheOrder.removeAll { $0 == key }
            return false
        }
        invalidateSearchRequests()
        page = entry.page
        hasMore = entry.hasMore
        updateResults(entry.results)
        state = .loaded
        scheduleCoverPrefetch(for: entry.results)
        return true
    }
    private func invalidateSearchRequests() {
        activeSearchTask?.cancel()
        activeSearchTask = nil
        activeLoadMoreTask?.cancel()
        activeLoadMoreTask = nil
        coverPrefetchTask?.cancel()
        coverPrefetchTask = nil
        searchGeneration &+= 1
    }
    private func scheduleCoverPrefetch(for items: [SearchResultItem]) {
        let isConservative = PlaybackEnvironment.current.shouldPreferConservativePlayback
        let aspectRatio = coverPrefetchAspectRatio
        let displayScale = coverPrefetchDisplayScale
        var groupedSources: [Int: [RemoteImageSource]] = [:]
        var seenURLs = Set<URL>()
        for item in items.prefix(isConservative ? 4 : 14) {
            guard let request = SearchThumbnailRequestSizing.request(
                for: item, coverAspectRatio: aspectRatio, displayScale: displayScale),
                seenURLs.insert(request.source.url).inserted
            else { continue }
            groupedSources[request.targetPixelSize, default: []].append(request.source)
        }
        guard !groupedSources.isEmpty else { return }
        let batches = groupedSources.map { (targetPixelSize: $0.key, sources: $0.value) }
        let concurrency = isConservative ? 2 : 5
        coverPrefetchTask?.cancel()
        coverPrefetchTask = Task(priority: .utility) {
            for batch in batches {
                guard !Task.isCancelled else { return }
                await RemoteImageCache.shared.prefetch(
                    batch.sources, targetPixelSize: batch.targetPixelSize, maximumConcurrentLoads: concurrency)
            }
        }
    }
}

@MainActor final class SearchViewModelHolder: ObservableObject {
    @Published var viewModel: SearchViewModel?
    private var scopeCancellable: AnyCancellable?
    func configure(api: BiliAPIClient) {
        guard viewModel == nil else { return }
        let viewModel = SearchViewModel(api: api)
        self.viewModel = viewModel
        scopeCancellable = viewModel.$selectedScope.removeDuplicates().dropFirst().sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }
}

@MainActor final class SearchBottomAccessoryStore: ObservableObject {
    @Published private(set) var viewModel: SearchViewModel?
    @Published var isSearchFocused = false
    var usesKeyboardControls: Bool { isSearchFocused }
    func attach(_ viewModel: SearchViewModel) { if self.viewModel !== viewModel { self.viewModel = viewModel } }
}

enum SearchSuggestionHighlightFormatter {
    struct Segment: Equatable, Sendable {
        let text: String
        let isHighlighted: Bool
    }
    static func segments(value: String, markup: String?, query: String) -> [Segment] {
        if let markup, !markup.isEmpty {
            let parsed = parseEmMarkup(markup)
            if parsed.contains(where: \.isHighlighted) { return parsed }
        }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
            let range = value.range(of: trimmed, options: [.caseInsensitive, .diacriticInsensitive])
        else { return [Segment(text: value, isHighlighted: false)] }
        var out: [Segment] = []
        if range.lowerBound > value.startIndex {
            out.append(Segment(text: String(value[..<range.lowerBound]), isHighlighted: false))
        }
        out.append(Segment(text: String(value[range]), isHighlighted: true))
        if range.upperBound < value.endIndex {
            out.append(Segment(text: String(value[range.upperBound...]), isHighlighted: false))
        }
        return out
    }
    static func attributedText(value: String, markup: String?, query: String) -> AttributedString {
        var result = AttributedString()
        for segment in segments(value: value, markup: markup, query: query) {
            var part = AttributedString(segment.text)
            part.foregroundColor = segment.isHighlighted ? .accentColor : .primary
            part.font = segment.isHighlighted ? .body.weight(.semibold) : .body
            result.append(part)
        }
        return result
    }
    private static func parseEmMarkup(_ markup: String) -> [Segment] {
        var segments: [Segment] = []
        var cursor = markup.startIndex
        while cursor < markup.endIndex {
            guard let openStart = markup.range(of: "<em", options: .caseInsensitive, range: cursor..<markup.endIndex),
                let openEnd = markup[openStart.upperBound...].firstIndex(of: ">")
            else {
                let tail = decodeEntities(String(markup[cursor..<markup.endIndex]))
                if !tail.isEmpty { segments.append(Segment(text: tail, isHighlighted: false)) }
                break
            }
            if openStart.lowerBound > cursor {
                let plain = decodeEntities(String(markup[cursor..<openStart.lowerBound]))
                if !plain.isEmpty { segments.append(Segment(text: plain, isHighlighted: false)) }
            }
            let contentStart = markup.index(after: openEnd)
            if let closeRange = markup.range(
                of: "</em>", options: .caseInsensitive, range: contentStart..<markup.endIndex)
            {
                let highlighted = decodeEntities(String(markup[contentStart..<closeRange.lowerBound]))
                if !highlighted.isEmpty { segments.append(Segment(text: highlighted, isHighlighted: true)) }
                cursor = closeRange.upperBound
            } else {
                let rest = decodeEntities(String(markup[contentStart..<markup.endIndex]))
                if !rest.isEmpty { segments.append(Segment(text: rest, isHighlighted: false)) }
                break
            }
        }
        return segments
    }
    private static func decodeEntities(_ text: String) -> String {
        text.replacingOccurrences(of: "&amp;", with: "&").replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">").replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
    }
}
