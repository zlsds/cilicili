import Combine
import CoreGraphics
import Foundation
import SwiftUI

nonisolated enum PlayerEndedOverlayLayoutMode: Equatable, Sendable {
    /// iPhone inline (`width < 500 || height < 260`), or very short landscape (`height < 330`): 1 card, 1 col.
    case compactSingle
    /// iPhone landscape fullscreen (`verticalSizeClass == .compact && height >= 330`): 3 cards, 3 cols.
    case compactWide
    /// iPad narrow split (`500 <= width < 720 && 260 <= height < 360`): 2 cards, 2 cols.
    case mediumRow
    /// iPad split taller (`500 <= width < 720 && height >= 360`): 4 cards, 2 cols.
    case mediumGrid2x2
    /// iPad wide inline (`width >= 720 && 330 <= height < 460`): 3 cards, 3 cols.
    case wideGrid3x1
    /// iPad wide tall inline (`width >= 720 && 460 <= height < 520`): 6 cards, 3 cols.
    case wideGrid3x2
    /// iPad fullscreen (`width >= 720 && height >= 520`): 6 cards, 3 cols.
    case largeGrid
}

nonisolated enum PlayerEndedOverlayPolicy {
    static let defaultCountdownSeconds = 5

    static func layout(
        for size: CGSize,
        horizontalSizeClass: UserInterfaceSizeClass? = nil,
        verticalSizeClass: UserInterfaceSizeClass? = nil
    ) -> (mode: PlayerEndedOverlayLayoutMode, maxCards: Int, columns: Int) {
        let width = size.width
        let height = size.height
        guard width >= 500, height >= 260 else {
            return (.compactSingle, 1, 1)
        }
        if verticalSizeClass == .compact {
            return height < 330 ? (.compactSingle, 1, 1) : (.compactWide, 3, 3)
        }
        if width < 720 {
            return height < 360 ? (.mediumRow, 2, 2) : (.mediumGrid2x2, 4, 2)
        }
        if height < 330 {
            return (.compactSingle, 1, 1)
        }
        if height < 460 {
            return (.wideGrid3x1, 3, 3)
        }
        if height < 520 {
            return (.wideGrid3x2, 6, 3)
        }
        return (.largeGrid, 6, 3)
    }

    static func shouldShow(
        isPlaybackEnded: Bool,
        isDismissedForCurrentEnd: Bool,
        isAudioOnly: Bool,
        isPortraitFeedPagingActive: Bool,
        hasError: Bool,
        isPictureInPictureActive: Bool,
        isExternalPlaybackActive: Bool,
        isScreenLocked: Bool,
        isBareSurfaceTransitionActive: Bool,
        isCollapsedChromeActive: Bool,
        isUserSeeking: Bool
    ) -> Bool {
        isPlaybackEnded
            && !isDismissedForCurrentEnd
            && !isAudioOnly
            && !isPortraitFeedPagingActive
            && !hasError
            && !isPictureInPictureActive
            && !isExternalPlaybackActive
            && !isScreenLocked
            && !isBareSurfaceTransitionActive
            && !isCollapsedChromeActive
            && !isUserSeeking
    }
}

nonisolated enum PlayerEndedOverlayTarget: Equatable, Sendable {
    case page(cid: Int, pageNumber: Int?, part: String?, duration: Int?)
    case ugcSeasonEpisode(VideoItem)
    case pgcEpisode(VideoItem)
    case relatedVideo(VideoItem)
}

nonisolated struct PlayerEndedOverlayCandidate: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let subtitle: String?
    let coverURLString: String?
    let durationSeconds: Int?
    let viewCount: Int?
    let durationText: String?
    let viewCountText: String?
    let badge: String?
    let target: PlayerEndedOverlayTarget

    init(
        id: String,
        title: String,
        subtitle: String? = nil,
        coverURLString: String? = nil,
        durationSeconds: Int? = nil,
        viewCount: Int? = nil,
        durationText: String? = nil,
        viewCountText: String? = nil,
        badge: String? = nil,
        target: PlayerEndedOverlayTarget
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.coverURLString = coverURLString
        self.durationSeconds = durationSeconds
        self.viewCount = viewCount
        self.durationText = durationText ?? Self.formatDuration(durationSeconds)
        self.viewCountText = viewCountText ?? Self.formatViewCount(viewCount)
        self.badge = badge
        self.target = target
    }

    private static func formatDuration(_ seconds: Int?) -> String? {
        guard let seconds, seconds > 0 else { return nil }
        return BiliFormatters.clockDuration(seconds, padLeadingMinutes: true)
    }

    private static func formatViewCount(_ count: Int?) -> String? {
        guard let count, count > 0 else { return nil }
        let compact = BiliFormatters.compactCount(count)
        return compact == "-" ? nil : compact
    }
}

enum PlayerEndedOverlayCandidateBuilder {
    static let defaultMaxCount = 6

    static func build(
        detail: VideoItem,
        selectedCID: Int?,
        pgcSeasonInfo: PgcSeasonInfo?,
        relatedVideos: [VideoItem],
        visitedKeys: Set<String> = [],
        nextAction: VideoPlaybackCompletionAction? = nil,
        maxCount: Int = defaultMaxCount
    ) -> [PlayerEndedOverlayCandidate] {
        guard maxCount > 0 else { return [] }
        if detail.isPGCEpisode {
            return buildPgcCandidates(
                detail: detail,
                selectedCID: selectedCID,
                pgcSeasonInfo: pgcSeasonInfo,
                nextAction: nextAction,
                maxCount: maxCount)
        }
        return buildUgcCandidates(
            detail: detail,
            selectedCID: selectedCID,
            relatedVideos: relatedVideos,
            visitedKeys: visitedKeys,
            nextAction: nextAction,
            maxCount: maxCount)
    }

    static func candidate(for action: VideoPlaybackCompletionAction, detail: VideoItem) -> PlayerEndedOverlayCandidate? {
        switch action {
        case .pause, .replayCurrent:
            return nil
        case .selectPage(let page):
            return makePageCandidate(page, detail: detail, badge: "下一P")
        case .selectUgcSeasonEpisode(let video):
            return makeVideoCandidate(video, badge: "下一集", target: .ugcSeasonEpisode(video))
        case .selectPgcEpisode(let video):
            return makeVideoCandidate(video, badge: "下一集", target: .pgcEpisode(video))
        case .selectRelatedVideo(let video):
            return makeVideoCandidate(video, badge: nil, target: .relatedVideo(video))
        }
    }

    private static func buildPgcCandidates(
        detail: VideoItem,
        selectedCID: Int?,
        pgcSeasonInfo: PgcSeasonInfo?,
        nextAction: VideoPlaybackCompletionAction?,
        maxCount: Int
    ) -> [PlayerEndedOverlayCandidate] {
        var results: [PlayerEndedOverlayCandidate] = []
        var seenIDs = Set<String>()

        func appendIfUnique(_ candidate: PlayerEndedOverlayCandidate) {
            guard results.count < maxCount, seenIDs.insert(candidate.id).inserted else { return }
            results.append(candidate)
        }

        if let nextAction, case .selectPgcEpisode(let nextVideo) = nextAction {
            appendIfUnique(makeVideoCandidate(nextVideo, badge: "下一集", target: .pgcEpisode(nextVideo)))
        }

        guard let season = pgcSeasonInfo else { return results }
        let playable = season.allPlayableEpisodes
        guard !playable.isEmpty else { return results }
        let currentIndex = currentPgcEpisodeIndex(in: playable, detail: detail, selectedCID: selectedCID)
        let startIndex: Int
        if let currentIndex {
            startIndex = currentIndex + 1
        } else {
            return results
        }
        guard startIndex < playable.count else { return results }
        for (offset, episode) in playable[startIndex...].enumerated() {
            guard results.count < maxCount else { break }
            guard let video = episode.videoItem(in: season) else { continue }
            if VideoListenQueueBuilder.representsSameVideo(video, detail) { continue }
            let badge = (offset == 0 && results.isEmpty) ? "下一集" : nil
            appendIfUnique(makeVideoCandidate(video, badge: badge, target: .pgcEpisode(video)))
        }
        return results
    }

    private static func buildUgcCandidates(
        detail: VideoItem,
        selectedCID: Int?,
        relatedVideos: [VideoItem],
        visitedKeys: Set<String>,
        nextAction: VideoPlaybackCompletionAction?,
        maxCount: Int
    ) -> [PlayerEndedOverlayCandidate] {
        var results: [PlayerEndedOverlayCandidate] = []
        var seenKeys = Set<String>()
        var seenIDs = Set<String>()

        func appendUniqueCandidate(_ candidate: PlayerEndedOverlayCandidate, contentKey: String? = nil) {
            guard results.count < maxCount else { return }
            if let contentKey, !contentKey.isEmpty, !seenKeys.insert(contentKey).inserted { return }
            guard seenIDs.insert(candidate.id).inserted else { return }
            results.append(candidate)
        }

        let currentKey = VideoListenQueueBuilder.contentKey(for: detail)
        if let nextAction, let primary = candidate(for: nextAction, detail: detail) {
            let primaryKey: String?
            switch nextAction {
            case .selectUgcSeasonEpisode(let video), .selectRelatedVideo(let video), .selectPgcEpisode(let video):
                primaryKey = VideoListenQueueBuilder.contentKey(for: video)
            case .selectPage, .pause, .replayCurrent:
                primaryKey = nil
            }
            appendUniqueCandidate(primary, contentKey: primaryKey)
        } else {
            let pages = detail.pages ?? []
            let effectiveCID = selectedCID ?? detail.cid ?? pages.first?.cid
            if pages.count > 1, let effectiveCID,
                let currentPageIndex = pages.firstIndex(where: { $0.cid == effectiveCID }),
                pages.indices.contains(currentPageIndex + 1)
            {
                let nextPage = pages[currentPageIndex + 1]
                appendUniqueCandidate(makePageCandidate(nextPage, detail: detail, badge: "下一P"))
            } else if let season = detail.ugcSeason {
                let seasonVideos = season.episodes.compactMap { $0.videoItem(in: season) }
                if let currentEpisodeIndex = seasonVideos.firstIndex(where: {
                    VideoListenQueueBuilder.representsSameVideo($0, detail)
                }), seasonVideos.indices.contains(currentEpisodeIndex + 1) {
                    let nextEpisode = seasonVideos[currentEpisodeIndex + 1]
                    appendUniqueCandidate(
                        makeVideoCandidate(nextEpisode, badge: "下一集", target: .ugcSeasonEpisode(nextEpisode)),
                        contentKey: VideoListenQueueBuilder.contentKey(for: nextEpisode))
                }
            }
        }

        for video in relatedVideos {
            guard results.count < maxCount else { break }
            let key = VideoListenQueueBuilder.contentKey(for: video)
            guard !key.isEmpty else { continue }
            if !currentKey.isEmpty, key == currentKey { continue }
            if VideoListenQueueBuilder.representsSameVideo(video, detail) { continue }
            if visitedKeys.contains(key) { continue }
            appendUniqueCandidate(
                makeVideoCandidate(video, badge: nil, target: .relatedVideo(video)),
                contentKey: key)
        }
        return results
    }

    private static func currentPgcEpisodeIndex(
        in playable: [PgcEpisode],
        detail: VideoItem,
        selectedCID: Int?
    ) -> Int? {
        let effectiveCID = selectedCID ?? detail.cid
        let currentEpisodeID = detail.pgcEpisodeID
        return playable.firstIndex { episode in
            if let currentEpisodeID, episode.epID == currentEpisodeID || episode.idValue == currentEpisodeID {
                return true
            }
            if let effectiveCID, episode.cid == effectiveCID {
                return true
            }
            if let bvid = episode.bvid?.trimmingCharacters(in: .whitespacesAndNewlines), !bvid.isEmpty,
                bvid.caseInsensitiveCompare(detail.bvid) == .orderedSame
            {
                return true
            }
            return false
        }
    }

    private static func makePageCandidate(
        _ page: VideoPage,
        detail: VideoItem,
        badge: String?
    ) -> PlayerEndedOverlayCandidate {
        let trimmedPart = page.part?.trimmingCharacters(in: .whitespacesAndNewlines)
        let partTitle = (trimmedPart?.isEmpty == false) ? trimmedPart! : "第 \(page.page ?? 0) P"
        let pageLabel = page.page.map { "P\($0)" }
        let ownerName = detail.owner?.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let subtitle = [pageLabel, ownerName?.isEmpty == false ? ownerName : nil]
            .compactMap { $0 }
            .joined(separator: " · ")
        return PlayerEndedOverlayCandidate(
            id: "page:\(detail.bvid):\(page.cid)",
            title: partTitle,
            subtitle: subtitle.isEmpty ? nil : subtitle,
            coverURLString: detail.pic?.normalizedBiliURL(),
            durationSeconds: page.duration,
            viewCount: nil,
            badge: badge,
            target: .page(cid: page.cid, pageNumber: page.page, part: page.part, duration: page.duration))
    }

    private static func makeVideoCandidate(
        _ video: VideoItem,
        badge: String?,
        target: PlayerEndedOverlayTarget
    ) -> PlayerEndedOverlayCandidate {
        let key = VideoListenQueueBuilder.contentKey(for: video)
        let candidateID = key.isEmpty ? video.bvid : key
        let rawOwner = video.owner?.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let ownerName = (rawOwner?.isEmpty == false && rawOwner != "Unknown") ? rawOwner : nil
        return PlayerEndedOverlayCandidate(
            id: candidateID,
            title: video.title,
            subtitle: ownerName,
            coverURLString: video.pic?.normalizedBiliURL(),
            durationSeconds: video.duration,
            viewCount: video.stat?.view,
            badge: badge,
            target: target)
    }
}

@MainActor final class PlayerEndedOverlayController: ObservableObject {
    enum Mode: Equatable {
        case hidden
        case autoAdvanceCountdown(
            target: PlayerEndedOverlayCandidate,
            candidates: [PlayerEndedOverlayCandidate],
            secondsRemaining: Int,
            totalSeconds: Int
        )
        case recommendations(candidates: [PlayerEndedOverlayCandidate], caption: String?)

        var isVisible: Bool {
            if case .hidden = self { return false }
            return true
        }

        var candidates: [PlayerEndedOverlayCandidate] {
            switch self {
            case .hidden: []
            case .autoAdvanceCountdown(_, let candidates, _, _): candidates
            case .recommendations(let candidates, _): candidates
            }
        }
    }

    @Published private(set) var mode: Mode = .hidden
    @Published private(set) var isDismissedForCurrentEnd = false
    @Published private(set) var isLoadingCandidates = false

    private var countdownTask: Task<Void, Never>?
    private var countdownToken: UUID?

    deinit {
        countdownTask?.cancel()
    }

    func showRecommendations(
        candidates: [PlayerEndedOverlayCandidate],
        caption: String? = nil,
        isLoading: Bool = false
    ) {
        cancelCountdownTask()
        isDismissedForCurrentEnd = false
        isLoadingCandidates = isLoading
        mode = .recommendations(candidates: candidates, caption: caption)
    }

    func startCountdown(
        target: PlayerEndedOverlayCandidate,
        candidates: [PlayerEndedOverlayCandidate],
        totalSeconds: Int = PlayerEndedOverlayPolicy.defaultCountdownSeconds,
        tickNanoseconds: UInt64 = 1_000_000_000,
        onAutoAdvance: @escaping @MainActor () -> Void
    ) {
        cancelCountdownTask()
        let clampedTotal = max(totalSeconds, 1)
        var orderedCandidates = candidates
        if !orderedCandidates.contains(where: { $0.id == target.id }) {
            orderedCandidates.insert(target, at: 0)
        }
        isDismissedForCurrentEnd = false
        isLoadingCandidates = false
        mode = .autoAdvanceCountdown(
            target: target,
            candidates: orderedCandidates,
            secondsRemaining: clampedTotal,
            totalSeconds: clampedTotal)

        let token = UUID()
        countdownToken = token
        countdownTask = Task { @MainActor [weak self] in
            var remaining = clampedTotal
            while remaining > 0 {
                do {
                    try await Task.sleep(nanoseconds: tickNanoseconds)
                } catch {
                    return
                }
                guard let self, !Task.isCancelled, self.countdownToken == token else { return }
                remaining -= 1
                guard case .autoAdvanceCountdown(let currentTarget, let currentCandidates, _, let total) = self.mode
                else {
                    self.cancelCountdownTask()
                    return
                }
                if remaining > 0 {
                    self.mode = .autoAdvanceCountdown(
                        target: currentTarget,
                        candidates: currentCandidates,
                        secondsRemaining: remaining,
                        totalSeconds: total)
                } else {
                    self.countdownTask = nil
                    self.countdownToken = nil
                    self.mode = .hidden
                    self.isLoadingCandidates = false
                    onAutoAdvance()
                    return
                }
            }
        }
    }

    func updateCandidates(_ candidates: [PlayerEndedOverlayCandidate], isLoading: Bool = false) {
        switch mode {
        case .hidden:
            return
        case .recommendations(_, let caption):
            isLoadingCandidates = isLoading
            mode = .recommendations(candidates: candidates, caption: caption)
        case .autoAdvanceCountdown(let target, _, let secondsRemaining, let totalSeconds):
            isLoadingCandidates = isLoading
            var merged = candidates
            if !merged.contains(where: { $0.id == target.id }) {
                merged.insert(target, at: 0)
            }
            mode = .autoAdvanceCountdown(
                target: target,
                candidates: merged,
                secondsRemaining: secondsRemaining,
                totalSeconds: totalSeconds)
        }
    }

    func cancelCountdown() {
        cancelCountdownTask()
        guard case .autoAdvanceCountdown(_, let candidates, _, _) = mode else { return }
        mode = .recommendations(candidates: candidates, caption: nil)
    }

    func dismiss() {
        cancelCountdownTask()
        mode = .hidden
        isLoadingCandidates = false
        isDismissedForCurrentEnd = true
    }

    func reset() {
        cancelCountdownTask()
        mode = .hidden
        isLoadingCandidates = false
        isDismissedForCurrentEnd = false
    }

    private func cancelCountdownTask() {
        countdownToken = nil
        countdownTask?.cancel()
        countdownTask = nil
    }
}
