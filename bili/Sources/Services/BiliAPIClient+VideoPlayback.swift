import Foundation
import OSLog
import QuartzCore
import UIKit
import os

nonisolated final class StartupPlayURLAppSuspensionTracker: @unchecked Sendable {
    static let shared = StartupPlayURLAppSuspensionTracker()
    struct Snapshot: Equatable, Sendable {
        let transitionCount: UInt64
        let isInBackground: Bool?
    }
    private struct State: Sendable {
        var transitionCount: UInt64 = 0
        var isInBackground: Bool? = nil
    }
    private let stateLock = OSAllocatedUnfairLock(initialState: State())
    private var tokens: [NSObjectProtocol] = []
    private init() {
        let center = NotificationCenter.default
        tokens.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { [weak self] _ in
            self?.recordBackgroundTransition(isInBackground: true)
        })
        tokens.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { [weak self] _ in
            self?.recordBackgroundTransition(isInBackground: false)
        })
        tokens.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil) { [weak self] _ in
            self?.recordBackgroundTransition(isInBackground: false)
        })
    }
    func recordBackgroundTransition(isInBackground: Bool) {
        stateLock.withLock { state in
            if isInBackground && state.isInBackground != true {
                state.transitionCount &+= 1
            }
            state.isInBackground = isInBackground
        }
    }
    func capture() -> Snapshot {
        stateLock.withLock { Snapshot(transitionCount: $0.transitionCount, isInBackground: $0.isInBackground) }
    }
    func backgroundOverlap(since start: Snapshot) -> String {
        let current = capture()
        if start.isInBackground == true || current.isInBackground == true || current.transitionCount != start.transitionCount {
            return "1"
        }
        if start.isInBackground == nil || current.isInBackground == nil {
            return "unknown"
        }
        return "0"
    }
}

nonisolated final class StartupPlayURLWBIStageTracker: Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: "init")
    func set(_ stage: String) { lock.withLock { $0 = stage } }
    var current: String { lock.withLock { $0 } }
}

nonisolated struct VideoContentRequestContext: Equatable, Sendable {
    let cookieHeader: String
    let guestModeCookieHeader: String?
    let credentialVersion: Int
    let identityKey:String
    var contentCookieHeader:String {guestModeCookieHeader ?? cookieHeader}
    var taskScope:String {"credential:\(credentialVersion)|identity:\(identityKey)|guest:\(guestModeCookieHeader != nil)"}
}

nonisolated struct PlaybackAPIRequestContext: Sendable {
    let cookieHeader, anonymousCookieHeader: String
    let appAccessKey: String?
    let effectivePreferredVideoQuality: Int?
    let playbackStreamSourcePreference: PlaybackStreamSourcePreference
    let isLoggedIn: Bool
    let currentUserMID: Int?
    let guestModeEnabled: Bool
    let playbackCredentialVersion: Int
    let isAccountPurposeEnabled: Bool
}

private actor PendingPlayURLRequestStartGate {
    private var isOpen = false
    private var waiters = [CheckedContinuation<Void, Never>]()
    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            if isOpen { continuation.resume() } else { waiters.append(continuation) }
        }
    }
    func open() {
        guard !isOpen else { return }
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}


extension BiliAPIClient {
    private static let historyLogger = Logger(subsystem: "cc.bili", category: "History")
    typealias TargetQualityUnavailableError = SharedPlayURLTargetUnavailableError
    // MARK: - Video Content, Subtitles & Listen Playlist
    func videoContentListTask(for key: String) async -> Task<[VideoItem], Error>? {
        await state.videoListTask(for: key)
    }
    func setVideoContentListTask(_ task: Task<[VideoItem], Error>, for key: String) async {
        await state.setVideoListTask(task, for: key)
    }
    func clearVideoContentListTask(for key: String) async { await state.clearVideoListTask(for: key) }
    func videoContentDetailTask(for key: String) async -> Task<VideoItem, Error>? {
        await state.videoDetailTask(for: key)
    }
    func setVideoContentDetailTask(_ task: Task<VideoItem, Error>, for key: String) async {
        await state.setVideoDetailTask(task, for: key)
    }
    func clearVideoContentDetailTask(for key: String) async { await state.clearVideoDetailTask(for: key) }
    func fetchPopularVideos(page: Int = 1, bypassCache: Bool = false) async throws -> [VideoItem] {
        let context=await videoContentRequestContext()
        let taskKey = "popular|\(page)|\(bypassCache ? "fresh":"cached")|\(context.taskScope)"
        if let task = await videoContentListTask(for: taskKey) {
            let videos=try await task.value
            try await validateVideoContentContext(context)
            return videos
        }
        let task = Task<[VideoItem], Error>(priority: .userInitiated) { [self] in
            try await validateVideoContentContext(context)
            let response: BiliResponse<BiliPage<VideoItem>> = try await get(
                base: baseURL, path: BiliContentEndpoint.popularPath, query: BiliContentEndpoint.popularQuery(page: page),
                cookieHeader:context.contentCookieHeader,
                cachePolicy: bypassCache ? .reloadIgnoringLocalCacheData : .useProtocolCachePolicy,
                responseCachePolicy: bypassCache ? nil : .brief)
            try response.checkCode()
            try await validateVideoContentContext(context)
            return response.payload?.list ?? []
        }
        await setVideoContentListTask(task, for: taskKey)
        do {
            let videos = try await task.value
            try await validateVideoContentContext(context)
            await clearVideoContentListTask(for: taskKey)
            return videos
        } catch {
            await clearVideoContentListTask(for: taskKey)
            throw error
        }
    }
    private func validateVideoContentContext(_ expected:VideoContentRequestContext) async throws {
        try Task.checkCancellation()
        guard await videoContentRequestContext()==expected else{throw CancellationError()}
    }
    private func coalescedVideoDetail(taskKey: String, priority: TaskPriority, query: [String: String],
        context: VideoContentRequestContext, urlPriority: Float = URLSessionTask.defaultPriority) async throws -> VideoItem {
        if let task = await videoContentDetailTask(for: taskKey) {
            let item=try await task.value
            try await validateVideoContentContext(context)
            return item
        }
        let task = Task<VideoItem, Error>(priority: priority) { [self] in
            try await validateVideoContentContext(context)
            let item:VideoItem=try await getPayload(path:BiliContentEndpoint.detailPath,query:query,cookieHeader:context.contentCookieHeader,
                responseCachePolicy:.detail,priority:urlPriority)
            try await validateVideoContentContext(context)
            return item
        }
        await setVideoContentDetailTask(task, for: taskKey)
        do {
            let item = try await task.value
            try await validateVideoContentContext(context)
            await clearVideoContentDetailTask(for: taskKey)
            return item
        } catch {
            await clearVideoContentDetailTask(for: taskKey)
            throw error
        }
    }
    func fetchVideoDetail(bvid: String, bypassesCache: Bool = false) async throws -> VideoItem {
        let context = await videoContentRequestContext()
        let idParam = BiliVideoID.webViewIdentifierQueryItem(for: bvid)
        if bypassesCache {
            try await validateVideoContentContext(context)
            let item:VideoItem=try await getPayload(
                path:BiliContentEndpoint.detailPath,query:[idParam.key:idParam.value],cookieHeader:context.contentCookieHeader,
                cachePolicy:.reloadIgnoringLocalCacheData,priority:URLSessionTask.highPriority)
            try await validateVideoContentContext(context)
            return item
        }
        return try await coalescedVideoDetail(
            taskKey:"\(idParam.key):\(idParam.value)|\(context.taskScope)",
            priority:.userInitiated,query:[idParam.key:idParam.value],context:context)
    }
    func fetchVideoDetail(aid: Int, priority: Float = URLSessionTask.defaultPriority) async throws -> VideoItem {
        let context = await videoContentRequestContext()
        return try await coalescedVideoDetail(taskKey:"aid:\(aid)|\(context.taskScope)",
            priority:priority <= URLSessionTask.lowPriority ? .utility : .userInitiated,query:["aid":String(aid)],
            context:context,urlPriority:priority)
    }
    func fetchVideoRelated(bvid: String, forceRefresh: Bool = false, sharedBrokerOwnsCache: Bool = false)
        async throws -> [VideoItem] {
        let context = await videoContentRequestContext()
        let idParam = BiliVideoID.webViewIdentifierQueryItem(for: bvid)
        let response: BiliResponse<[VideoItem]> = try await get(
            base: baseURL, path: BiliContentEndpoint.relatedPath,
            query: [idParam.key: idParam.value, "pn": "1", "ps": "40"], userAgent: Self.webUserAgent,
            cookieHeader: context.guestModeCookieHeader,
            cachePolicy: forceRefresh || sharedBrokerOwnsCache ? .reloadIgnoringLocalCacheData : .useProtocolCachePolicy,
            // The shared broker owns the scoped cache and refresh epochs. A
            // retired request must not populate an unversioned API cache.
            responseCachePolicy: sharedBrokerOwnsCache ? nil : .short,
            // Broker owners already coalesce within one refresh epoch. Rejoining
            // a generic request by URL here would resurrect a hung older epoch.
            coalesceRead: !sharedBrokerOwnsCache)
        try response.checkCode()
        return response.payload ?? []
    }
    func fetchVideoShot(bvid: String, cid: Int) async throws -> VideoShotMetadata {
        let normalizedBVID = BiliVideoID.canonicalPlayableID(bvid)
        guard !normalizedBVID.isEmpty, cid > 0 else { throw BiliAPIError.missingPayload }
        let idParam = BiliVideoID.webViewIdentifierQueryItem(for: normalizedBVID)
        let context = await playbackAPIRequestContext()
        let metadata: VideoShotMetadata = try await getPayload(
            path: "/x/player/videoshot", query: [idParam.key: idParam.value, "cid": String(cid), "index": "1"],
            referer: "https://www.bilibili.com/video/\(normalizedBVID)", userAgent: Self.webUserAgent,
            cookieHeader: context.cookieHeader, responseCachePolicy: .long, priority: URLSessionTask.defaultPriority)
        guard metadata.isUsable else { throw BiliAPIError.missingPayload }
        return metadata
    }
    func fetchOfficialVideoListenPlaylist(aid: Int, cid: Int?, cursor: String? = nil,
        sortOrder: VideoListenPlaylistSortOrder = .normal) async throws -> BiliListenerPlaylistPage {
        guard aid > 0 else { throw BiliListenerPlaylistError.invalidAnchor }
        let normalizedCursor = cursor?.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalizedCursor?.isEmpty != false, (cid ?? 0) <= 0 { throw BiliListenerPlaylistError.invalidAnchor }
        let context = await videoListenPlaylistRequestContext()
        guard !context.guestModeEnabled, let accessKey = context.appAccessKey?.trimmedNil else {
            throw BiliListenerPlaylistError.missingAccessKey
        }
        let profile = BiliAppSigner.Profile.androidHD
        let buvid = Self.cookieValue(named: "buvid3", in: context.cookieHeader)
            ?? Self.cookieValue(named: "buvid4", in: context.cookieHeader)
            ?? Self.cookieValue(named: "buvid3", in: context.anonymousCookieHeader)
            ?? Self.cookieValue(named: "buvid4", in: context.anonymousCookieHeader) ?? ""
        let headers = BiliListenerPlaylistCodec.grpcHeaders(
            accessKey: accessKey, buvid: buvid, networkClass: PlaybackEnvironment.current.networkClass,
            traceID: Self.piliPlusTraceID())
        let message = try BiliListenerPlaylistCodec.encodeRequest(
            aid: aid, cid: cid, cursor: normalizedCursor, sortOrder: sortOrder)
        var request = try await makeRequest(base: appURL, path: BiliListenerPlaylistCodec.endpointPath, query: [:],
            referer: "https://www.bilibili.com/video/av\(aid)", userAgent: profile.userAgent,
            cookieHeader: context.cookieHeader, additionalHeaders: headers, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "POST"
        request.httpBody = BiliListenerPlaylistCodec.frame(message)
        let (data, response) = try await self.data(
            for: request, priority: URLSessionTask.highPriority, retryPolicy: .api)
        guard let httpResponse = response as? HTTPURLResponse else { throw BiliListenerPlaylistError.invalidResponse }
        guard (200..<300).contains(httpResponse.statusCode) else {
            throw BiliListenerPlaylistError.invalidHTTPStatus(httpResponse.statusCode)
        }
        if let biliStatus = httpResponse.value(forHTTPHeaderField: "bili-status-code")?.trimmedNil.flatMap(Int.init),
            biliStatus != 0 {
            let msg = httpResponse.value(forHTTPHeaderField: "bili-status-message")
                ?? httpResponse.value(forHTTPHeaderField: "grpc-message")
            throw BiliListenerPlaylistError.grpcStatus(biliStatus, msg?.removingPercentEncoding ?? msg)
        }
        if let grpcStatus = httpResponse.value(forHTTPHeaderField: "grpc-status")?.trimmedNil.flatMap(Int.init),
            grpcStatus != 0 {
            let msg = httpResponse.value(forHTTPHeaderField: "grpc-message")
            throw BiliListenerPlaylistError.grpcStatus(grpcStatus, msg?.removingPercentEncoding ?? msg)
        }
        guard !data.isEmpty else { throw BiliListenerPlaylistError.invalidResponse }
        return try BiliListenerPlaylistCodec.decodeResponse(try BiliListenerPlaylistCodec.unframe(data))
    }
    func fetchVideoPlayerSupplementalInfo(aid: Int?, cid: Int, bvid: String?) async throws -> VideoPlayerSupplementalInfo {
        let query=try VideoSupplementalRequest.query(aid:aid,cid:cid,bvid:bvid)
        let purpose=BiliRequestAccountUse.commentWeb.purpose
        let auth=requestSnapshot(purpose:purpose)
        let scope=PlaybackCDNRouteHealthScope.current()
        func validate() throws {
            try Task.checkCancellation()
            let now=requestSnapshot(purpose:purpose)
            guard scope.isCurrent(),now.currentUserMID==auth.currentUserMID,
                  now.playbackCredentialVersion==auth.playbackCredentialVersion,
                  now.isAccountPurposeEnabled==auth.isAccountPurposeEnabled,
                  now.guestModeEnabled==auth.guestModeEnabled,now.cookieHeader==auth.cookieHeader else {
                throw CancellationError()
            }
        }
        let signed = try await signedWBIQuery(query)
        try validate()
        let response: BiliResponse<VideoPlayerSubtitlePayload> = try await get(
            base: baseURL, path: VideoSupplementalRequest.path, query: signed, cookieHeader: auth.cookieHeader)
        try validate()
        return try VideoSupplementalRequest.decode(response)
    }
    func fetchVideoSubtitleTracks(aid: Int, cid: Int, bvid: String?) async throws -> [VideoSubtitleTrack] {
        try await fetchVideoPlayerSupplementalInfo(aid: aid, cid: cid, bvid: bvid).subtitles
    }
    nonisolated static let subtitleFetchRetryPolicy=VideoSubtitleCueTransport.retryPolicy
    func fetchVideoSubtitleCues(subtitleURL:String,declaredTrack:VideoSubtitleTrack,cid:Int,expectedScope:VideoSubtitleCacheScope,
        cache:VideoSubtitleCueCache = .shared,coalescer:BiliReadRequestCoalescer = .shared,
        retryPolicy:BiliNetworkRetryPolicy = BiliAPIClient.subtitleFetchRetryPolicy,
        transport:VideoSubtitleCueTransport = .shared) async throws->[VideoSubtitleCue] {
        let purpose=BiliRequestAccountUse.commentWeb.purpose
        let auth=requestSnapshot(purpose:purpose)
        let scope=VideoSubtitleCacheScope(accountMID:auth.currentUserMID,credentialVersion:auth.playbackCredentialVersion,
            guestMode:auth.guestModeEnabled,network:.current(),cid:cid)
        guard scope==expectedScope else{throw CancellationError()}
        return try await transport.cues(raw:subtitleURL,track:declaredTrack,scope:scope,cache:cache,
            coalescer:coalescer,retryPolicy:retryPolicy,isCurrent:{[self] in
                let now=requestSnapshot(purpose:purpose)
                return now.currentUserMID==auth.currentUserMID && now.playbackCredentialVersion==auth.playbackCredentialVersion
                    && now.isAccountPurposeEnabled==auth.isAccountPurposeEnabled && now.guestModeEnabled==auth.guestModeEnabled
                    && now.cookieHeader==auth.cookieHeader
            })
    }
    static func normalizedSubtitleURL(_ raw:String)->String {VideoSubtitleURLPolicy.normalized(raw)}
    // MARK: - PGC Playback
    nonisolated func fetchPgcSeasonInfo(seasonID: Int?, epID: Int? = nil,
        priority: Float = URLSessionTask.defaultPriority) async throws -> PgcSeasonInfo {
        let candidates=BiliSharedPGCRequest.seasonCandidates(seasonID:seasonID,epID:epID)
        guard !candidates.isEmpty else { throw BiliAPIError.missingPayload }
        var lastError: Error?
        for candidate in candidates {
            do {
                return try await getPayload(path: BiliSharedPGCRequest.seasonPath, query: candidate.query,
                    referer: candidate.referer, responseCachePolicy: .detail, priority: priority)
            } catch is CancellationError { throw CancellationError() } catch { lastError = error }
        }
        throw lastError ?? BiliAPIError.missingPayload
    }
    nonisolated func fetchPgcPlayURL(bvid: String, cid: Int, seasonID: Int?, epID: Int?, qn: Int = 112,
        preferredQuality: Int? = nil) async throws -> PlayURLData {
        let context = await playbackAPIRequestContext()
        let requestedQuality = preferredQuality ?? context.effectivePreferredVideoQuality ?? qn
        let streamSource = context.playbackStreamSourcePreference
        var keys = try await fetchWBIKeys(priority: URLSessionTask.highPriority)
        var didRefreshWBIForRiskControl = false
        let referer=BiliSharedPGCRequest.referer(seasonID:seasonID,epID:epID)
        var lastError: Error?
        var bestFallbackData: PlayURLData?
        for codecPreference in PlayURLCodecPreference.extendedPlaybackOrder(requestedQuality: requestedQuality) {
            do {
                let query=BiliSharedPGCRequest.playQuery(bvid:bvid,cid:cid,seasonID:seasonID,epID:epID,
                    requestedQuality:requestedQuality,platform:streamSource.playURLPlatform,codec:codecPreference)
                let response: BiliResponse<PgcPlayURLResult>
                do {
                    let initialResponse: BiliResponse<PgcPlayURLResult> = try await get(
                        base: baseURL, path: BiliSharedPGCRequest.playURLPath, query: WBISigner.sign(query, keys: keys),
                        referer: referer, userAgent: userAgent(for: streamSource), cookieHeader: context.cookieHeader,
                        cachePolicy: .reloadIgnoringLocalCacheData, priority: URLSessionTask.highPriority)
                    try initialResponse.checkCode()
                    response = initialResponse
                } catch where !didRefreshWBIForRiskControl && Self.isWBIRiskControlError(error) {
                    didRefreshWBIForRiskControl = true
                    keys = try await refreshWBIKeysAfterRiskControl()
                    let retriedResponse: BiliResponse<PgcPlayURLResult> = try await get(
                        base: baseURL, path: BiliSharedPGCRequest.playURLPath, query: WBISigner.sign(query, keys: keys),
                        referer: referer, userAgent: userAgent(for: streamSource), cookieHeader: context.cookieHeader,
                        cachePolicy: .reloadIgnoringLocalCacheData, priority: URLSessionTask.highPriority)
                    try retriedResponse.checkCode()
                    response = retriedResponse
                }
                let requestedData=try BiliSharedPGCRequest.validatedData(response.payload,codec:codecPreference,requestedQuality:requestedQuality)
                if Self.shouldContinueCodecFallback(for: requestedData, requestedQuality: requestedQuality,
                    requestedCodecFamily: codecPreference.selectionCodecFamily,
                    allowsUnavailableQualityFallback: codecPreference.allowsUnavailableQualityFallback) {
                    bestFallbackData = preferredStartupCandidate(
                        bestFallbackData, requestedData, requestedQuality: requestedQuality)
                    continue
                }
                return await applyingConfiguredHistoryAccount(
                    to: requestedData, playbackUserMID: context.currentUserMID)
            } catch {
                guard !Task.isCancelled else { throw error }
                lastError = error
                guard shouldTryAlternatePlayURLCodec(after: error) else { break }
            }
        }
        if let bestFallbackData {
            return await applyingConfiguredHistoryAccount(to: bestFallbackData, playbackUserMID: context.currentUserMID)
        }
        throw lastError ?? BiliAPIError.emptyPlayURL
    }
    // MARK: - Playback History
    func applyingConfiguredHistoryAccount(to data: PlayURLData, playbackUserMID: Int?) async -> PlayURLData {
        let historySnapshot = await requestSnapshot(purpose: .historyRead)
        return historySnapshot.currentUserMID == playbackUserMID ? data : data.removingHistoryMetadata()
    }
    func reportVideoHistory(_ report: SharedPlaybackHistoryReport, owner: SharedPlaybackHistoryWriteOwner) async throws {
        try await report.submit(owner: owner,
            validate: { [self] in try validatePlaybackHistoryWriteOwner(owner) },
            send: { [self] submission in try await submitHistoryForm(submission, owner: owner) })
    }
    private func submitHistoryForm(_ submission: SharedPlaybackHistorySubmission,
        owner: SharedPlaybackHistoryWriteOwner) async throws {
        let auth = owner.scope.credential
        let fence: @Sendable () throws -> Void = { [self] in try validatePlaybackHistoryWriteOwner(owner) }
        try fence()
        let profile = submission.profile
        let headers = profile.map {
            Self.piliPodStyleAppRecommendHeaders(cookieHeader: auth.cookieHeader, profile: $0).headers
        } ?? [:]
        var request = try await makeRequest(base: baseURL, path: submission.path, query: [:],
            referer: submission.referer, userAgent: profile?.userAgent ?? Self.webUserAgent,
            cookieHeader: auth.cookieHeader, additionalHeaders: headers,
            cachePolicy: profile == nil ? .useProtocolCachePolicy : .reloadIgnoringLocalCacheData)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try submission.encodedBody()
        let (bytes, response) = try await data(for: request, priority: URLSessionTask.highPriority, beforeStart: fence)
        try fence()
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            Self.historyLogger.info("historyReport HTTP rejection code=\(http.statusCode, privacy: .public)")
            throw BiliAPIError.api(code: http.statusCode, message: nil)
        }
        let envelope = try JSONDecoder.bili.decode(BiliResponse<EmptyBiliPayload>.self, from: bytes)
        try fence()
        if envelope.code != 0 {
            Self.historyLogger.info("historyReport API rejection code=\(envelope.code, privacy: .public)")
        }
        try envelope.checkCode()
    }
    // MARK: - Quality Selection & Codec Support
    nonisolated static func canUseUnavailablePreferredStartupFallback(
        _ data:PlayURLData,requestedQuality:Int,isAuthoritativeSource:Bool)->Bool {
        SharedPlayURLCodecPolicy.canUseUnavailablePreferredStartupFallback(data,
            requestedQuality:requestedQuality,isAuthoritativeSource:isAuthoritativeSource)
    }
    nonisolated static func canUsePiliPlusCompatibilityResponse(_ data:PlayURLData,requestedQuality:Int)->Bool {
        SharedPlayURLCodecPolicy.canUsePiliPlusCompatibilityResponse(data,requestedQuality:requestedQuality)
    }
    nonisolated func userAgent(for streamSource:PlaybackStreamSourcePreference)->String {
        BiliSharedPlayURLQuery.userAgent(for:streamSource)
    }
    nonisolated func preferredStartupCandidate(_ lhs: PlayURLData?, _ rhs: PlayURLData, requestedQuality: Int)
        -> PlayURLData? {
        SharedPlayURLCodecPolicy.preferredStartupCandidate(lhs,rhs,requestedQuality:requestedQuality)
    }
    nonisolated func requireRequestedQualityIfNeeded(_ data: PlayURLData, requestedQuality: Int) throws -> PlayURLData {
        try SharedPlayURLCodecPolicy.requireRequestedQualityIfNeeded(data,requestedQuality:requestedQuality)
    }
    nonisolated func shouldTryAlternatePlayURLCodec(after error: Error) -> Bool {
        SharedPlayURLCodecPolicy.shouldTryAlternatePlayURLCodec(after:error)
    }
    nonisolated static func hasPlayableDASHMedia(in data: PlayURLData, quality: Int, codecFamily: VideoCodecFamily)
        -> Bool {
        SharedPlayURLCodecPolicy.hasPlayableDASHMedia(in:data,quality:quality,codecFamily:codecFamily)
    }
    nonisolated func shouldAcceptPlayURLData(_ data: PlayURLData, requestedQuality: Int) -> Bool {
        data.hasPlayableMediaQuality(requestedQuality)
    }
    nonisolated func preferredPlayURLCandidate(_ lhs:PlayURLData?,_ rhs:PlayURLData,requestedQuality:Int)->PlayURLData{
        SharedPlayURLCodecPolicy.preferredPlayURLCandidate(lhs,rhs,requestedQuality:requestedQuality)
    }
    func logPreferredQualityMiss(stage: String, bvid: String, cid: Int, requestedQuality: Int, data: PlayURLData) {
        let qualities = data.playVariants.filter(\.isPlayable).map {
            "\($0.quality)\($0.audioURL == nil ? "p" : "d")"
        }.joined(separator: ",")
        PlayerMetricsLog.logger.info(
            "preferredQualityMiss stage=\(stage, privacy: .public) bvid=\(bvid, privacy: .public) cid=\(cid, privacy: .public) requested=\(requestedQuality, privacy: .public) available=\(qualities.isEmpty ? "-" : qualities, privacy: .public)"
        )
    }
    nonisolated static func requiresAutomaticCodecNegotiation(requestedQuality: Int) -> Bool {
        SharedPlayURLCodecPolicy.requiresAutomaticCodecNegotiation(requestedQuality:requestedQuality)
    }
    nonisolated static func shouldContinueCodecFallback(
        for data: PlayURLData, requestedQuality: Int, requestedCodecFamily: VideoCodecFamily? = nil,
        allowsUnavailableQualityFallback: Bool = false) -> Bool {
        SharedPlayURLCodecPolicy.shouldContinueCodecFallback(for:data,requestedQuality:requestedQuality,requestedCodecFamily:requestedCodecFamily,allowsUnavailableQualityFallback:allowsUnavailableQualityFallback)
    }
    nonisolated static func startupCandidateQuality(in data: PlayURLData, requestedQuality: Int) -> Int? {
        SharedPlayURLCodecPolicy.startupCandidateQuality(in:data,requestedQuality:requestedQuality)
    }
    nonisolated static func nextLowerVideoQuality(after quality: Int) -> Int? {
        BiliVideoQuality.supportedQualities.first { $0 < quality }
    }
    // MARK: - PlayURL Cache & Codec Fallbacks
    nonisolated func logPlayURLStage(_ stage: String, bvid: String, cid: Int, start: CFTimeInterval,
        data: PlayURLData? = nil, error: Error? = nil) {
        let elapsed = PlayerMetricsLog.elapsedMilliseconds(since: start)
        if let error {
            PlayerMetricsLog.logger.error(
                "playURLStage stage=\(stage, privacy: .public) bvid=\(bvid, privacy: .public) cid=\(cid, privacy: .public) elapsedMs=\(elapsed, format: .fixed(precision: 1), privacy: .public) error=\(error.localizedDescription, privacy: .public)"
            )
            return
        }
        let variants = data?.playVariants ?? []
        let playableVariants = variants.filter(\.isPlayable)
        let highest = playableVariants.map(\.quality).max() ?? 0
        let qualities = playableVariants.map { "\($0.quality)\($0.audioURL == nil ? "p" : "d")" }.joined(separator: ",")
        PlayerMetricsLog.logger.info(
            "playURLStage stage=\(stage, privacy: .public) bvid=\(bvid, privacy: .public) cid=\(cid, privacy: .public) elapsedMs=\(elapsed, format: .fixed(precision: 1), privacy: .public) variants=\(variants.count, privacy: .public) playable=\(playableVariants.count, privacy: .public) highest=\(highest, privacy: .public) durl=\((data?.durl?.isEmpty == false), privacy: .public) dash=\((data?.dash?.video?.isEmpty == false), privacy: .public) qualities=\(qualities.isEmpty ? "-" : qualities, privacy: .public) raw=\(data?.rawPlayURLSummary ?? "-", privacy: .public)"
        )
    }
    func clearCachedPlayURLFailures(bvid: String, cid: Int? = nil) async {
        await state.clearPlayURLFailuresAndTasks(containing: bvid, cid: cid)
    }
    func clearPlaybackPerformanceTestState(bvid: String) async {
        await state.clearPlayURLFailuresAndTasks(containing: bvid)
        await state.clearVideoDetailTasks(containing: bvid)
    }
    func cachedPlayablePlayURLFallback(bvid: String, cid: Int) async -> PlayURLData? {
        let context = await playbackAPIRequestContext()
        let scope = PlayURLCacheLoginScope(isLoggedIn: context.isLoggedIn, userMID: context.currentUserMID,
            guestModeEnabled: context.guestModeEnabled, credentialVersion: context.playbackCredentialVersion)
        guard let data = await playURLCache.playableFallback(bvid: bvid, cid: cid, platform: nil, scope: scope) else {
            return nil
        }
        return await applyingConfiguredHistoryAccount(to: data, playbackUserMID: context.currentUserMID)
    }
    func cachedPlayURL(for key: PlayURLCacheKey, scope: PlayURLCacheLoginScope, requiredQuality: Int) async
        -> PlayURLData?
    { await playURLCache.value(for: key, scope: scope, requiredQuality: requiredQuality) }
    func fetchPlayURLWithPendingRequest(cacheKey: PlayURLCacheKey, scope: PlayURLCacheLoginScope, bvid: String,
        cid: Int, requestedQuality: Int, source: String, cachePlatform: String, isStartup: Bool,
        operation: @escaping () async throws -> PlayURLData) async throws -> PlayURLData {
        let coordinatorStart = CACurrentMediaTime()
        let pendingKey = PendingPlayURLRequestKey(cacheKey: cacheKey, scope: scope)
        if let existingRequest = await state.pendingPlayURLRequest(for: pendingKey) {
            PlayerMetricsLog.logger.info(
                "playURLRequestJoined source=\(source, privacy: .public) bvid=\(bvid, privacy: .public) cid=\(cid, privacy: .public) qn=\(requestedQuality, privacy: .public)"
            )
            let joinBeginAt = CACurrentMediaTime()
            let joinedData = try await awaitPendingPlayURLRequest(existingRequest, role: "joined", source: source,
                bvid: bvid, cid: cid, requestID: existingRequest.id, requestedQuality: requestedQuality,
                isStartup: isStartup, coordinatorStart: coordinatorStart)
            BiliPlayURLRequestTraceContext.current?.recordCoordinatorPendingJoin(
                bvid: bvid, cid: cid, beginAt: joinBeginAt, endAt: CACurrentMediaTime())
            return joinedData
        }
        let requestID = UUID()
        let authority=SharedPlaybackFlightAuthority(id:requestID)
        let startGate = PendingPlayURLRequestStartGate()
        let task = Task<PlayURLData, Error>(priority: .userInitiated) {
            await startGate.wait()
            do {
                try Task.checkCancellation()
                let data = try await operation()
                let storageKey: PlayURLCacheKey
                let projection = data.canonicalVariantProjection()
                if projection.hasPlayableMediaQuality(requestedQuality) {
                    storageKey = cacheKey
                } else if let actualQuality = projection.startupCandidateQuality(
                    requestedQuality: requestedQuality), actualQuality < requestedQuality {
                    if isStartup, PiliPlusStylePlayURLSelectionExperiment.stored(),
                        projection.canUseUnavailablePreferredStartupFallback(
                            requestedQuality: requestedQuality, isAuthoritativeSource: true) {
                        storageKey = cacheKey
                    } else {
                        storageKey = PlayURLCacheKey(
                            bvid: bvid, cid: cid, requestedQuality: actualQuality,
                            audioLanguage: cacheKey.audioLanguage, fnval: cacheKey.fnval, fnver: cacheKey.fnver,
                            platform: Self.playURLCachePlatform(
                                cachePlatform, requestedQuality: actualQuality, isStartup: isStartup),
                            startupPage:cacheKey.startupPage)
                    }
                } else { storageKey = cacheKey }
                try Task.checkCancellation()
                guard authority.permitsConsumption else{throw CancellationError()}
                await self.playURLCache.store(data, for: storageKey, scope: scope,publicationAuthority:authority)
                try Task.checkCancellation()
                guard authority.permitsConsumption else{throw CancellationError()}
                await self.state.clearPendingPlayURLRequest(for: pendingKey, id: requestID)
                BiliPlayURLRequestTraceContext.current?.recordOwnerStage(.coordinatorPublish,bvid:bvid,cid:cid)
                return data
            } catch {
                await self.state.clearPendingPlayURLRequest(for: pendingKey, id: requestID)
                throw error
            }
        }
        let request = PendingPlayURLRequest(authority:authority,task:task)
        if let existingRequest = await state.insertPendingPlayURLRequestIfAbsent(request, for: pendingKey) {
            request.retire()
            await startGate.open()
            PlayerMetricsLog.logger.info(
                "playURLRequestJoinedAfterRace source=\(source, privacy: .public) bvid=\(bvid, privacy: .public) cid=\(cid, privacy: .public) qn=\(requestedQuality, privacy: .public)"
            )
            let joinBeginAt = CACurrentMediaTime()
            let joinedData = try await awaitPendingPlayURLRequest(existingRequest, role: "raceJoined", source: source,
                bvid: bvid, cid: cid, requestID: existingRequest.id, requestedQuality: requestedQuality,
                isStartup: isStartup, coordinatorStart: coordinatorStart)
            BiliPlayURLRequestTraceContext.current?.recordCoordinatorPendingJoin(
                bvid: bvid, cid: cid, beginAt: joinBeginAt, endAt: CACurrentMediaTime())
            return joinedData
        }
        BiliPlayURLRequestTraceContext.current?.recordCoordinatorOwnerRequest(bvid: bvid, cid: cid)
        await startGate.open()
        return try await awaitPendingPlayURLRequest(
            request, role: "owner", source: source, bvid: bvid, cid: cid, requestID: requestID,
            requestedQuality: requestedQuality, isStartup: isStartup, coordinatorStart: coordinatorStart)
    }
    private func awaitPendingPlayURLRequest(_ flight: PendingPlayURLRequest, role: String, source: String,
        bvid: String, cid: Int, requestID: UUID, requestedQuality: Int, isStartup: Bool,
        coordinatorStart: CFTimeInterval) async throws -> PlayURLData {
        let lookupMilliseconds = Int(PlayerMetricsLog.elapsedMilliseconds(since: coordinatorStart).rounded())
        let waitStart = CACurrentMediaTime()
        func recordResult(_ result: String) {
            guard isStartup else { return }
            let waitMs = Int(PlayerMetricsLog.elapsedMilliseconds(since: waitStart).rounded())
            let totalMs = Int(PlayerMetricsLog.elapsedMilliseconds(since: coordinatorStart).rounded())
            let message =
                "playURLPending source=\(source) role=\(role) request=\(requestID.uuidString.prefix(8)) cid=\(cid) result=\(result) q=\(requestedQuality) lookup=\(lookupMilliseconds)ms wait=\(waitMs)ms total=\(totalMs)ms"
            Task(priority: .utility) { [self] in await recordStartupSchedulerMessage(message, bvid: bvid) }
        }
        do {
            let data = try await flight.retainedValue()
            if role=="owner" {
                BiliPlayURLRequestTraceContext.current?.recordOwnerStage(.coordinatorResume,bvid:bvid,cid:cid)
            }
            recordResult("success")
            return data
        } catch {
            recordResult(
                error is CancellationError || (error as? URLError)?.code == .cancelled ? "cancelled" : "failure")
            throw error
        }
    }
    nonisolated static func playURLCachePlatform(_ basePlatform: String, requestedQuality: Int?,
        isStartup: Bool = false) -> String {
        let base = isStartup ? "startup-\(basePlatform)" : basePlatform
        let strategy = isStartup && PiliPlusStylePlayURLSelectionExperiment.stored()
            ? PiliPlusStylePlayURLSelectionExperiment.currentStrategyKey : "strictTargetQualityV1"
        return "\(base)-\(strategy)-\(playURLCodecCachePolicyToken(requestedQuality: requestedQuality))"
    }
    nonisolated static func playURLCodecCachePolicyToken(requestedQuality: Int?) -> String {
        let preference = VideoCodecPreference.stored()
        let policy =
            requestedQuality.map({ Self.requiresAutomaticCodecNegotiation(requestedQuality: $0) }) == true
            ? "hdrAutoStrictV2" : (preference.codecOrder.first == .av1 && PlaybackCodecPolicy.canDecodeAV1
                ? "av1FirstHardwareV1" : "hevcFirstV2")
        return "codec-\(preference.rawValue)-\(policy)"
    }
    func runCachedPlayURLStage(_ stage: String, bvid: String, cid: Int, qn: Int, cookieMode: String,
        credentialVersion: Int, start: CFTimeInterval, operation: @escaping () async throws -> PlayURLData
    ) async throws -> PlayURLData {
        let cacheKey = Self.playURLFailureCacheKey(
            stage: stage, bvid: bvid, cid: cid, qn: qn, cookieMode: cookieMode, credentialVersion: credentialVersion)
        if let cachedFailure = await state.cachedPlayURLFailure(for: cacheKey) {
            logPlayURLStage("\(stage)CachedFailure", bvid: bvid, cid: cid, start: start, error: cachedFailure)
            throw cachedFailure
        }
        // Do not join an operation issued on the old path. Service cooldowns
        // deliberately retain their credential-scoped key across path changes.
        let stageKey = cacheKey + "|net=\(NetworkPathSnapshot.shared.networkGeneration)"
        if let existingTask = await state.playURLStageTask(for: stageKey) {
            logPlayURLStage("\(stage)Joined", bvid: bvid, cid: cid, start: start)
            return try await existingTask.retainedValue()
        }
        let requestID = UUID()
        let authority=SharedPlaybackFlightAuthority(id:requestID)
        let startGate = PendingPlayURLRequestStartGate()
        let task = Task<PlayURLData, Error>(priority: .userInitiated) { [self] in
            await startGate.wait()
            try Task.checkCancellation()
            do {
                let value = try await operation()
                try Task.checkCancellation()
                guard authority.permitsConsumption else{throw CancellationError()}
                await state.clearPlayURLStageTask(for: stageKey, id: requestID)
                return value
            } catch {
                await state.clearPlayURLStageTask(for: stageKey, id: requestID)
                logPlayURLStage(stage, bvid: bvid, cid: cid, start: start, error: error)
                await state.storePlayURLFailure(error, for: cacheKey)
                throw error
            }
        }
        let request = PendingPlayURLStageRequest(authority:authority,task:task)
        if let existingTask = await state.insertPlayURLStageTaskIfAbsent(request, for: stageKey) {
            request.retire()
            await startGate.open()
            logPlayURLStage("\(stage)JoinedAfterRace", bvid: bvid, cid: cid, start: start)
            return try await existingTask.retainedValue()
        }
        await startGate.open()
        return try await request.retainedValue()
    }
    nonisolated static func playURLFailureCacheKey(
        stage: String, bvid: String, cid: Int, qn: Int, cookieMode: String, credentialVersion: Int
    ) -> String { "\(stage)|\(bvid)|\(cid)|\(qn)|\(cookieMode)|credential=\(credentialVersion)" }
    nonisolated static func cacheablePlayURLFailure(_ error: Error) -> BiliAPIError? {
        guard let biliError = SharedFullPlayURLFallbackTransaction.serviceDenial(error),
            case .api(let code, _) = biliError, code == -351
        else { return nil }
        return biliError
    }
    nonisolated static func playURLFailureTTL(for error: BiliAPIError) -> CFTimeInterval {
        switch error {
        case .api(let code, _) where code == -351: 45
        case .emptyPlayURL: 10
        default: 6
        }
    }
    nonisolated func requirePlayURLData(_ response:BiliResponse<PlayURLData>,requirePlayablePayload:Bool=false)throws->PlayURLData {
        try SharedPlayURLCodecPolicy.requirePlayablePayload(response.unwrap(),required:requirePlayablePayload)
    }
    nonisolated static func playURLQuery(bvid:String,cid:Int,qn:Int,streamSource:PlaybackStreamSourcePreference,
        codecPreference:PlayURLCodecPreference = .hevc,tryLook:Bool=true)->[String:String] {
        BiliSharedPlayURLQuery.standard(bvid:bvid,cid:cid,qn:qn,streamSource:streamSource,
            codecPreference:codecPreference,tryLook:tryLook)
    }
    /// Only the existing authenticating playback account, exact owner and
    /// distinct DASH lane. Do not invoke normal cached/coalesced full fallback
    /// or automatic codec/risk retries for this last-resort request.
    func fetchAlternateExhaustedAudioPlayURL(bvid:String,cid:Int,quality:Int,
        reservation:MPVExhaustedAudioLaneRecovery.Reservation,origin:RequestSnapshot,
        networkGeneration:UInt64) async throws -> PlayURLData {
        let validate:@Sendable () throws->Void={[self] in
            try Task.checkCancellation()
            let current=requestSnapshot(purpose:.playback)
            guard let scope=MPVExhaustedAudioLaneRecovery.OriginScope(bvid:bvid,cid:cid,
                    accountMID:origin.currentUserMID,credentialVersion:origin.playbackCredentialVersion,
                    networkGeneration:networkGeneration,configured:origin.playbackStreamSourcePreference,
                    authenticated:origin.isLoggedIn && !origin.guestModeEnabled),scope==reservation.originScope,
                  origin.isLoggedIn,!origin.guestModeEnabled,current.isLoggedIn,!current.guestModeEnabled,
                  origin.playbackStreamSourcePreference==reservation.configuredSource,
                  current.playbackStreamSourcePreference==origin.playbackStreamSourcePreference,
                  current.currentUserMID==origin.currentUserMID,current.playbackCredentialVersion==origin.playbackCredentialVersion,
                  current.isAccountPurposeEnabled==origin.isAccountPurposeEnabled,
                  NetworkPathSnapshot.shared.networkGeneration==networkGeneration
            else{throw CancellationError()}
        }
        try validate()
        let lane=reservation.lane
        var query=BiliSharedPlayURLQuery.standard(bvid:bvid,cid:cid,qn:quality,streamSource:lane.source,
            codecPreference:.automatic,tryLook:false)
        if lane.requiresWBI {
            let keys=try await fetchWBIKeys(priority:URLSessionTask.highPriority)
            try validate()
            query=WBISigner.sign(query,keys:keys)
        }
        var request=try await makeRequest(base:baseURL,path:lane.path,query:query,
            referer:"https://www.bilibili.com/video/\(BiliVideoID.canonicalPlayableID(bvid))",
            userAgent:userAgent(for:lane.source),cookieHeader:origin.cookieHeader,
            cachePolicy:.reloadIgnoringLocalCacheData)
        request.timeoutInterval=12
        let (bytes,response)=try await data(for:request,priority:URLSessionTask.highPriority,
            retryPolicy:.init(label:"audioAlternateLane",attempts:1,baseDelayNanoseconds:0,maxDelayNanoseconds:0,jitterNanoseconds:0),
            beforeStart:validate)
        try validate()
        guard let http=response as? HTTPURLResponse,http.statusCode==200,!bytes.isEmpty else{throw BiliAPIError.emptyPlayURL}
        let envelope:BiliResponse<PlayURLData>=try await Self.decode(bytes,priority:URLSessionTask.highPriority)
        try validate()
        if envelope.code != 0,let endpoint=BiliAPIReadEndpointDiagnostics.endpoint(for:request){
            BiliAPIReadEndpointDiagnostics.recordAPIRejection(endpoint:endpoint,code:envelope.code,stage:.apiResponse)
        }
        return try requirePlayURLData(envelope,requirePlayablePayload:false)
    }

    nonisolated static func piliPlusCompatibilityPlayURLQuery(
        bvid: String, cid: Int, qn: Int, streamSource: PlaybackStreamSourcePreference, tryLook: Bool
    ) -> [String: String] {
        playURLQuery(
            bvid: bvid, cid: cid, qn: qn, streamSource: streamSource, codecPreference: .automatic, tryLook: tryLook)
    }
    nonisolated static func piliPlusStylePlayURLQuery(bvid:String,cid:Int,qn:Int,tryLook:Bool)->[String:String] {
        BiliSharedPlayURLQuery.piliPlusStyle(bvid:bvid,cid:cid,qn:qn,tryLook:tryLook)
    }
    nonisolated func fetchLegacyPlayURLWithCodecFallbacks(
        bvid:String,cid:Int,requestedQuality:Int,referer:String,cookieHeader:String,
        streamSource:PlaybackStreamSourcePreference,priority:Float,
        codecPreferences:[PlayURLCodecPreference]?=nil,allowsCodecFallbackAfterAnyError:Bool=false) async throws->PlayURLData{
        let configured=VideoCodecPreference.stored()
        let ordered=codecPreferences.flatMap{$0.isEmpty ? nil:$0}
            ?? PlayURLCodecPreference.playbackOrder(for:configured,requestedQuality:requestedQuality)
        // Preserve the legacy path's existing typed-codec-only continuation.
        return try await SharedPlayURLCodecFallbackTransaction.run(requestedQuality:requestedQuality,
            codecPreference:configured,ordered:ordered,initialState:()){[self] codec,_ in
                let query=Self.playURLQuery(bvid:bvid,cid:cid,qn:requestedQuality,streamSource:streamSource,codecPreference:codec)
                let response:BiliResponse<PlayURLData>=try await get(base:baseURL,path:BiliContentEndpoint.playURLPath,
                    query:query,referer:referer,userAgent:userAgent(for:streamSource),cookieHeader:cookieHeader,
                    cachePolicy:.reloadIgnoringLocalCacheData,priority:priority)
                let requested=try requireRequestedQualityIfNeeded(try requirePlayURLData(response,requirePlayablePayload:true),requestedQuality:requestedQuality)
                guard codec.accepts(requested) else{throw BiliAPIError.emptyPlayURL}
                return(requested,())
            }
    }
    nonisolated func fetchWBIPlayURLWithCodecFallbacks(
        bvid:String,cid:Int,requestedQuality:Int,keys:WBIKeys,referer:String,cookieHeader:String,
        stagePrefix:String,cookieModePrefix:String,credentialVersion:Int,
        streamSource:PlaybackStreamSourcePreference,priority:Float,
        codecPreferences:[PlayURLCodecPreference]?=nil,requiresRequestedQuality:Bool=true,tryLook:Bool=true,
        allowsCodecFallbackAfterAnyError:Bool=false,
        actualAuthenticatedScope:MPVExhaustedAudioLaneRecovery.OriginScope?=nil) async throws->PlayURLData{
        let configured=VideoCodecPreference.stored()
        let ordered=codecPreferences.flatMap{$0.isEmpty ? nil:$0}
            ?? PlayURLCodecPreference.playbackOrder(for:configured,requestedQuality:requestedQuality)
        // Only this already-authorized genuine redirect recovery may bypass
        // the lower HTTP read coalescer. A stage/cache join still carries its
        // original proof, never a newly stamped caller time.
        let uncoalescedFresh:Bool = {
            guard let proof=actualAuthenticatedScope,let recovery=PlaybackRecoveryLoad.request,
                  recovery.bvid==bvid,recovery.cid==cid,proof.bvid==bvid,proof.cid==cid,
                  proof.configured==streamSource,let scope=recovery.audioExhaustionScope,
                  scope.accountScope==recovery.account,scope.networkGeneration==proof.networkGeneration,
                  let previous=recovery.confirmedAudioExhaustionVariant?.audioStream,
                  let receipt=recovery.audioExhaustionReceipt,receipt.authorizesSecondCompatibleAudio(for:previous)
            else{return false}
            return true
        }()
        return try await SharedPlayURLCodecFallbackTransaction.run(requestedQuality:requestedQuality,
            codecPreference:configured,ordered:ordered,initialState:SharedPlayURLCodecFallbackTransaction.WBIState(keys:keys),
            allowsCodecFallbackAfterAnyError:allowsCodecFallbackAfterAnyError){[self] codec,current in
                let stage="\(stagePrefix)\(codec.stageSuffix)"
                let currentKeys=current.keys,allowRiskRefresh = !current.didRefreshRiskControl
                let fetchStage: @Sendable () async throws -> PlayURLData = { [self] in
                    let query=Self.playURLQuery(bvid:bvid,cid:cid,qn:requestedQuality,streamSource:streamSource,
                        codecPreference:codec,tryLook:tryLook)
                    let base:PlayURLData
                    let requestStartedAt=DispatchTime.now().uptimeNanoseconds
                    let foregroundLease = StartupPlayURLRequestLease.foregroundTransportOwner
                    let ownerProof = OSAllocatedUnfairLock<MPVExhaustedAudioLaneRecovery.ForegroundTransportOwnerProof?>(initialState:nil)
                    let observeOwner: @Sendable (UInt64) -> Void = { startedAt in
                        guard let lease = foregroundLease, lease.isActive else { return }
                        ownerProof.withLock { $0 = .init(ownerID:lease.ownerID,startedAt:startedAt) }
                    }
                    do{
                        let response:BiliResponse<PlayURLData>=try await get(base:baseURL,path:"/x/player/wbi/playurl",
                            query:WBISigner.sign(query,keys:currentKeys),referer:referer,userAgent:userAgent(for:streamSource),
                            cookieHeader:cookieHeader,cachePolicy:.reloadIgnoringLocalCacheData,priority:priority,coalesceRead:!uncoalescedFresh,
                            onTransportOwnerSuccess:observeOwner)
                        base=try requirePlayURLData(response,requirePlayablePayload:true)
                    }catch where allowRiskRefresh && Self.isWBIRiskControlError(error){
                        // Any adopted retry must prove its own physical read owner.
                        ownerProof.withLock { $0 = nil }
                        let refreshedKeys=try await refreshWBIKeysAfterRiskControl()
                        let response:BiliResponse<PlayURLData>=try await get(base:baseURL,path:"/x/player/wbi/playurl",
                            query:WBISigner.sign(query,keys:refreshedKeys),referer:referer,userAgent:userAgent(for:streamSource),
                            cookieHeader:cookieHeader,cachePolicy:.reloadIgnoringLocalCacheData,priority:priority,coalesceRead:!uncoalescedFresh,
                            onTransportOwnerSuccess:observeOwner)
                        base=try requirePlayURLData(response,requirePlayablePayload:true)
                    }
                    var requested=requiresRequestedQuality ? try requireRequestedQualityIfNeeded(base,requestedQuality:requestedQuality):base
                    guard codec.accepts(requested) else{throw BiliAPIError.emptyPlayURL}
                    if let scope=actualAuthenticatedScope,scope.configured==streamSource {
                        requested.audioRecoveryLaneOrigin = .init(scope:scope,profile:.standardWBI(streamSource),
                            requestStartedAt:requestStartedAt,transportUncoalesced:uncoalescedFresh,
                            foregroundTransportOwner:ownerProof.withLock { $0 })
                    }
                    return requested
                }
                let data: PlayURLData
                if uncoalescedFresh {
                    data = try await fetchStage()
                } else {
                    data = try await runCachedPlayURLStage(stage,bvid:bvid,cid:cid,qn:requestedQuality,
                        cookieMode:"\(cookieModePrefix)-\(codec.rawValue)",credentialVersion:credentialVersion,start:CACurrentMediaTime(),
                        operation:fetchStage)
                }
                var next=current
                if allowRiskRefresh,let latest=await state.freshCachedWBIKeys(),
                    latest.imgKey != currentKeys.imgKey || latest.subKey != currentKeys.subKey{
                    next.keys=latest;next.didRefreshRiskControl=true
                }
                if codec != .hevc{logPlayURLStage(stage,bvid:bvid,cid:cid,start:CACurrentMediaTime(),data:data)}
                return(data,next)
            }
    }
    nonisolated func shouldRefreshWBIKeys(after error: Error) -> Bool {
        // The inner signed request already owns its single bounded -352 key refresh.
        shouldTryAlternatePlayURLCodec(after: error)
    }
    nonisolated func shouldRetryWBIAnonymously(after error: Error) -> Bool {
        guard let biliError = error as? BiliAPIError else { return false }
        switch biliError {
        case .emptyPlayURL, .unsupportedHardwarePlayback: return true
        default: return false
        }
    }
    nonisolated func shouldTryExtendedPlayURLCodecFallback(after error: Error) -> Bool {
        if case .unsupportedHardwarePlayback = error as? BiliAPIError { return true }
        return false
    }
    // MARK: - Video Playback Core & App Endpoint Rescue
    func fetchPlayURL(bvid: String, cid: Int, qn: Int = 112, page: Int? = nil, preferredQuality: Int? = nil,
        allowsWebpageFallback: Bool? = nil,preservesServiceDenialWithCandidate: Bool = false)
        async throws -> PlayURLData {
        let context = await playbackAPIRequestContext()
        let requestedQuality = preferredQuality ?? context.effectivePreferredVideoQuality ?? qn
        let key = PlayURLCacheKey(
            bvid: bvid, cid: cid, requestedQuality: requestedQuality, audioLanguage: "default", fnval: "4048",
            fnver: "0", platform: Self.playURLCachePlatform(
                context.playbackStreamSourcePreference.cachePlatform, requestedQuality: requestedQuality),
            startupPage: (page ?? 0) > 1 ? page : nil)
        let scope = PlayURLCacheLoginScope(isLoggedIn: context.isLoggedIn, userMID: context.currentUserMID,
            guestModeEnabled: context.guestModeEnabled, credentialVersion: context.playbackCredentialVersion)
        if let cached = await cachedPlayURL(for: key, scope: scope, requiredQuality: requestedQuality) {
            PlayerMetricsLog.logger.info(
                "playURLMemoryCacheHit bvid=\(bvid, privacy: .public) cid=\(cid, privacy: .public) qn=\(requestedQuality, privacy: .public)"
            )
            return await applyingConfiguredHistoryAccount(to: cached, playbackUserMID: context.currentUserMID)
        }
        let data:PlayURLData
        do {
            data = try await fetchPlayURLWithPendingRequest(
            cacheKey: key, scope: scope, bvid: bvid, cid: cid, requestedQuality: requestedQuality, source: "playURL",
            cachePlatform: context.playbackStreamSourcePreference.cachePlatform, isStartup: false
        ) { [self] in
            try await fetchPlayURLUncached(bvid: bvid, cid: cid, qn: qn, page: page, preferredQuality: preferredQuality,
                allowsWebpageFallback: allowsWebpageFallback,preservesServiceDenialWithCandidate:true)
            }
        } catch let held as SharedFullPlayURLFallbackTransaction.ServiceDeniedWithCandidate {
            if preservesServiceDenialWithCandidate {
                let candidate=await applyingConfiguredHistoryAccount(to:held.candidate,playbackUserMID:context.currentUserMID)
                throw SharedFullPlayURLFallbackTransaction.ServiceDeniedWithCandidate(denial:held.denial,candidate:candidate)
            }
            data=held.candidate
        }
        return await applyingConfiguredHistoryAccount(to: data, playbackUserMID: context.currentUserMID)
    }
    func fetchPlayURLUncached(bvid:String,cid:Int,qn:Int=112,page:Int?=nil,preferredQuality:Int?=nil,
        allowsWebpageFallback:Bool?=nil,preservesServiceDenialWithCandidate:Bool=false) async throws->PlayURLData{
        let canUseWebpage = allowsWebpageFallback ?? (cid <= 0 || page != nil)
        let requestStart=CACurrentMediaTime(),referer="https://www.bilibili.com/video/\(bvid)"
        let snapshot=await requestSnapshot(purpose:.playback)
        let requestedQuality=preferredQuality ?? snapshot.effectivePreferredVideoQuality ?? qn
        let streamSource=snapshot.playbackStreamSourcePreference
        let proofScope=MPVExhaustedAudioLaneRecovery.OriginScope(bvid:bvid,cid:cid,accountMID:snapshot.currentUserMID,
            credentialVersion:snapshot.playbackCredentialVersion,networkGeneration:NetworkPathSnapshot.shared.networkGeneration,
            configured:streamSource,authenticated:snapshot.isLoggedIn && !snapshot.guestModeEnabled)
        let initialCodecPreference=PlayURLCodecPreference.primaryPlaybackOrder(requestedQuality:requestedQuality).first ?? .hevc
        let query=Self.playURLQuery(bvid:bvid,cid:cid,qn:requestedQuality,streamSource:streamSource,codecPreference:initialCodecPreference)
        logPlayURLStage("start",bvid:bvid,cid:cid,start:requestStart)
        do{
            return try await SharedFullPlayURLFallbackTransaction.run(source:streamSource,requestedQuality:requestedQuality,
                admission:.establishedMobile,preservesServiceDenialWithCandidate:preservesServiceDenialWithCandidate,
                request:{[self] stage in
                    let source=stage.source(configured:streamSource)
                    let started=CACurrentMediaTime(),mode:String
                    switch stage{
                    case .configuredWBI:mode="auth-wbi-\(source.cachePlatform)"
                    case .webWBI:mode="auth-wbi-webQualityProbe-\(source.cachePlatform)"
                    case .configuredLegacy:mode="auth-legacy-\(source.cachePlatform)"
                    case .anonymousMetadata:mode="anon-metadata-\(source.cachePlatform)"
                    case .anonymousLegacy:mode="anon-legacy-\(source.cachePlatform)"
                    case .webpage:mode="auth-webpage-\(source.cachePlatform)"
                    }
                    let data=try await runCachedPlayURLStage(stage.rawValue,bvid:bvid,cid:cid,qn:requestedQuality,
                        cookieMode:mode,credentialVersion:snapshot.playbackCredentialVersion,start:started){[self] in
                            switch stage{
                            case .configuredWBI,.webWBI:
                                let keys=try await fetchWBIKeys(priority:URLSessionTask.highPriority)
                                return try await fetchWBIPlayURLWithCodecFallbacks(bvid:bvid,cid:cid,requestedQuality:requestedQuality,
                                    keys:keys,referer:referer,cookieHeader:snapshot.cookieHeader,stagePrefix:stage.rawValue,
                                    cookieModePrefix:mode,credentialVersion:snapshot.playbackCredentialVersion,streamSource:source,
                                    priority:URLSessionTask.highPriority,actualAuthenticatedScope:stage == .configuredWBI ? proofScope:nil)
                            case .configuredLegacy,.anonymousLegacy:
                                return try await fetchLegacyPlayURLWithCodecFallbacks(bvid:bvid,cid:cid,requestedQuality:requestedQuality,
                                    referer:referer,cookieHeader:stage.usesAuthenticatedCookie ? snapshot.cookieHeader:snapshot.anonymousCookieHeader,
                                    streamSource:source,priority:URLSessionTask.highPriority)
                            case .anonymousMetadata:
                                return try await fetchAnonymousPlayURLMetadata(bvid:bvid,cid:cid,referer:referer,query:query,streamSource:source)
                            case .webpage:
                                guard canUseWebpage else { throw BiliAPIError.emptyPlayURL }
                                return try await fetchWebPagePlayInfo(bvid:bvid,page:page,referer:referer,cookieHeader:snapshot.cookieHeader)
                            }
                        }
                    logPlayURLStage(stage.rawValue,bvid:bvid,cid:cid,start:started,data:data)
                    return data
                },onFeedback:{[self] feedback in
                    switch feedback.disposition{
                    case .qualityMiss:
                        if let data=feedback.data{logPreferredQualityMiss(stage:feedback.stage.rawValue,bvid:bvid,cid:cid,requestedQuality:requestedQuality,data:data)}
                    case .target:
                        let name="complete"+feedback.stage.rawValue.prefix(1).uppercased()+String(feedback.stage.rawValue.dropFirst())
                        logPlayURLStage(name,bvid:bvid,cid:cid,start:requestStart,data:feedback.data)
                    case .webpage,.webpageMerged,.bestFallback:
                        let name:String
                        switch feedback.disposition{case .webpage:name="completeWebpage";case .webpageMerged:name="completeWebpageMerged";default:name="completeBestFallback"}
                        if let error=feedback.error{logPlayURLStage("webpagePlayInfo",bvid:bvid,cid:cid,start:requestStart,error:error)}
                        logPlayURLStage(name,bvid:bvid,cid:cid,start:requestStart,data:feedback.data)
                    case .observed,.failed:break
                    }
                })
        }catch{
            logPlayURLStage("completeFailed",bvid:bvid,cid:cid,start:requestStart,error:error)
            throw error
        }
    }
    func appEndpointPlayURLRescue(bvid: String, cid: Int, requestedQuality: Int, raceStart: CFTimeInterval,
        lastError: Error?) async throws -> StartupPlayURLRaceResult? {
        let start = CACurrentMediaTime()
        let context = await playbackAPIRequestContext()
        guard let accessKey = context.appAccessKey, !accessKey.isEmpty else {
            await recordStartupSchedulerMessage(
                "startupAppEndpointRescue skipped reason=noAccessKey bvid=\(bvid)", bvid: bvid)
            return nil
        }
        do {
            let data = try await fetchAppEndpointPlayURL(bvid: bvid, cid: cid, requestedQuality: requestedQuality,
                accessKey: accessKey, cookieHeader: context.cookieHeader)
            let hasPlayable =
                data.dash?.video?.contains(where: { $0.playURL(cdnPreference: .automatic) != nil }) == true
                ? data.dash?.bestAudioStream?.playURL(cdnPreference: .automatic) != nil : !(data.durl ?? []).isEmpty
            guard hasPlayable else { throw BiliAPIError.emptyPlayURL }
            await recordStartupSchedulerMessage(
                Self.appEndpointRescueMessage(
                    result: "success", requestedQuality: requestedQuality,
                    elapsedMilliseconds: PlayerMetricsLog.elapsedMilliseconds(since: start), lastError: lastError,
                    data: data), bvid: bvid)
            logPlayURLStage("startupAppEndpointRescue", bvid: bvid, cid: cid, start: raceStart, data: data)
            return StartupPlayURLRaceResult(data: data, isVerifiedUnavailablePreferredFallback: false)
        } catch {
            await recordStartupSchedulerMessage(
                Self.appEndpointRescueMessage(
                    result: "failure", requestedQuality: requestedQuality,
                    elapsedMilliseconds: PlayerMetricsLog.elapsedMilliseconds(since: start), lastError: error,
                    data: nil), bvid: bvid)
            if let denial = SharedFullPlayURLFallbackTransaction.serviceDenial(error) { throw denial }
            return nil
        }
    }
    func fetchAppEndpointPlayURL(bvid: String, cid: Int, requestedQuality: Int, accessKey: String,
        cookieHeader: String?) async throws -> PlayURLData {
        let profile = BiliAppSigner.Profile.androidLogin
        let idParam = BiliVideoID.playURLIdentifierQueryItem(for: bvid)
        let query = BiliAppSigner.sign(
            [
                "access_key": accessKey, idParam.key: idParam.value, "cid": String(cid), "fnval": "4048", "fnver": "0",
                "fourk": "1", "mobi_app": profile.mobiApp, "platform": profile.platform, "build": profile.build,
                "qn": String(requestedQuality), ], profile: profile)
        let response: BiliResponse<PlayURLData> = try await get(
            base: baseURL, path: BiliContentEndpoint.playURLPath, query: query, userAgent: profile.userAgent,
            cookieHeader: cookieHeader)
        try response.checkCode()
        guard let data = response.payload else { throw BiliAPIError.emptyPlayURL }
        return data
    }
    struct CastResolvedMedia: Equatable, Sendable {
        let url: URL
        let backupURLs: [URL]
        let title: String
        let mimeType: String
        let headers: [String: String]
        let requiresHeaderProxyByDefault: Bool
        let isLive: Bool
        let qualityTitle: String?
        let actualQuality: Int?
        let availableQualities: [CastQualityOption]
        let referenceCastPermit:ReferenceCastPermit?
        @MainActor var isReferenceCastAuthorized:Bool {referenceCastPermit?.isCurrent() ?? true}

        var actualQualityDescription: String? { qualityTitle }

        init(
            url: URL,
            backupURLs: [URL],
            title: String,
            mimeType: String,
            headers: [String: String],
            requiresHeaderProxyByDefault: Bool,
            isLive: Bool,
            qualityTitle: String?,
            actualQuality: Int? = nil,
            availableQualities: [CastQualityOption] = [],
            referenceCastPermit:ReferenceCastPermit?=nil
        ) {
            self.url = url
            self.backupURLs = backupURLs
            self.title = title
            self.mimeType = mimeType
            self.headers = headers
            self.requiresHeaderProxyByDefault = requiresHeaderProxyByDefault
            self.isLive = isLive
            self.qualityTitle = qualityTitle
            self.actualQuality = actualQuality
            self.availableQualities = availableQualities
            self.referenceCastPermit=referenceCastPermit
        }
    }
    func fetchCastPlayURL(
        bvid: String,
        aid: Int?,
        cid: Int,
        pgcEpisodeID: Int?,
        title: String,
        preferredQuality: Int?,
        cdnPreference: PlaybackCDNPreference
    ) async throws -> CastResolvedMedia {
        let snapshot = requestSnapshot(purpose: .playback)
        let requestedQuality = preferredQuality ?? snapshot.effectivePreferredVideoQuality ?? 80
        let referer: String = if !bvid.isEmpty {
            "https://www.bilibili.com/video/\(bvid)"
        } else if let aid, aid > 0 {
            "https://www.bilibili.com/video/av\(aid)"
        } else {
            "https://www.bilibili.com"
        }
        let webHeaders = [
            "Referer": referer,
            "User-Agent": userAgent(for: .web),
        ]
        // 1. Primary: Bilibili TV projection playurl (/x/tv/playurl, is_proj=1), matching PiliPlus.
        if let objectID = pgcEpisodeID ?? aid ?? BiliVideoID.bvToAV(bvid), objectID > 0 {
            let profile = BiliAppSigner.Profile.androidLogin
            var rawParams: [String: String] = [
                "actionKey": "appkey",
                "cid": String(cid),
                "fourk": "1",
                "is_proj": "1",
                "object_id": String(objectID),
                "mobi_app": "android",
                "platform": "android",
                "playurl_type": pgcEpisodeID != nil ? "2" : "1",
                "protocol": "0",
                "qn": String(requestedQuality),
            ]
            if let accessKey = snapshot.appAccessKey, !accessKey.isEmpty {
                rawParams["access_key"] = accessKey
                rawParams["mobile_access_key"] = accessKey
            }
            let signedQuery = BiliAppSigner.sign(rawParams, profile: profile)
            if let response: BiliResponse<PlayURLData> = try? await get(
                base: baseURL,
                path: "/x/tv/playurl",
                query: signedQuery,
                userAgent: profile.userAgent,
                cookieHeader: snapshot.cookieHeader,
                cachePolicy: .reloadIgnoringLocalCacheData
            ),
               response.code == 0,
               let data = response.payload,
               let firstSegment = data.durl?.first,
               let resolvedURLs = Self.resolvedCastURLs(from: firstSegment, cdnPreference: cdnPreference)
            {
                let actualQuality = data.quality ?? requestedQuality
                let qualityTitle = Self.castQualityTitle(for: actualQuality, data: data)
                let availableQualities = CastQualityOption.vodOptions(
                    from: data,
                    fallbackQuality: actualQuality,
                    fallbackTitle: qualityTitle
                )
                return CastResolvedMedia(
                    url: resolvedURLs.primary,
                    backupURLs: resolvedURLs.backups,
                    title: title,
                    mimeType: "video/mp4",
                    headers: webHeaders,
                    requiresHeaderProxyByDefault: false,
                    isLive: false,
                    qualityTitle: qualityTitle,
                    actualQuality: actualQuality,
                    availableQualities: availableQualities
                )
            }
        }
        // 2. Fallback: Web WBI single-stream MP4 (fnval=1) with optional LAN proxy for Referer header.
        let idParam = BiliVideoID.playURLIdentifierQueryItem(for: bvid)
        let rawQuery: [String: String] = [
            idParam.key: idParam.value,
            "cid": String(cid),
            "qn": String(requestedQuality),
            "fnval": "1",
            "fnver": "0",
            "fourk": "1",
            "platform": "html5",
            "high_quality": "1",
        ]
        let signedQuery: [String: String]
        let path: String
        if let keys = try? await fetchWBIKeys() {
            signedQuery = WBISigner.sign(rawQuery, keys: keys)
            path = "/x/player/wbi/playurl"
        } else {
            signedQuery = rawQuery
            path = BiliContentEndpoint.playURLPath
        }
        let response: BiliResponse<PlayURLData> = try await get(
            base: baseURL,
            path: path,
            query: signedQuery,
            referer: referer,
            userAgent: userAgent(for: .web),
            cookieHeader: snapshot.cookieHeader,
            cachePolicy: .reloadIgnoringLocalCacheData
        )
        try response.checkCode()
        guard let data = response.payload,
              let firstSegment = data.durl?.first,
              let resolvedURLs = Self.resolvedCastURLs(from: firstSegment, cdnPreference: cdnPreference)
        else {
            throw BiliAPIError.emptyPlayURL
        }
        let actualQuality = data.quality ?? requestedQuality
        let qualityTitle = Self.castQualityTitle(for: actualQuality, data: data)
        let availableQualities = CastQualityOption.vodOptions(
            from: data,
            fallbackQuality: actualQuality,
            fallbackTitle: qualityTitle
        )
        return CastResolvedMedia(
            url: resolvedURLs.primary,
            backupURLs: resolvedURLs.backups,
            title: title,
            mimeType: "video/mp4",
            headers: webHeaders,
            requiresHeaderProxyByDefault: true,
            isLive: false,
            qualityTitle: qualityTitle,
            actualQuality: actualQuality,
            availableQualities: availableQualities
        )
    }
    nonisolated static func resolvedCastURLs(
        from segment: PlayDURL,
        cdnPreference: PlaybackCDNPreference,
        excludeBiliMCDN:Bool=SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN()
    ) -> (primary: URL, backups: [URL])? {
        func allowed(_ url:URL)->Bool { SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL(url,excludeBiliMCDN:excludeBiliMCDN) }
        let primaryCandidate = URL(string: segment.url).flatMap { allowed($0) ? $0 : nil }
        let backupCandidates = (segment.backupURL?.compactMap(URL.init(string:)) ?? []).filter(allowed)
        let resolved = cdnPreference.preferredURLs(primary: primaryCandidate, backups: backupCandidates,excludeBiliMCDN:excludeBiliMCDN)
        guard let primary = resolved.primary ?? primaryCandidate ?? backupCandidates.first else { return nil }
        return (primary, resolved.backups.filter { $0 != primary && allowed($0) })
    }
    nonisolated static func castQualityTitle(for quality: Int, data: PlayURLData) -> String? {
        if let qualities = data.acceptQuality, let descriptions = data.acceptDescription,
           let index = qualities.firstIndex(of: quality), descriptions.indices.contains(index)
        {
            let cleaned = descriptions[index].trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty { return cleaned }
        }
        if let matched = data.supportFormats?.first(where: { $0.quality == quality })?.title {
            return matched
        }
        return quality > 0 ? CastQualityOption.defaultVODTitle(for: quality) : nil
    }
    private nonisolated static func appEndpointRescueMessage(
        result: String, requestedQuality: Int, elapsedMilliseconds: Double?, lastError: Error?, data: PlayURLData?
    ) -> String {
        var parts = ["startupAppEndpointRescue", "result=\(result)", "target=\(requestedQuality)"]
        if let elapsedMilliseconds { parts.append("elapsed=\(Int(elapsedMilliseconds.rounded()))ms") }
        if let data {
            parts.append("qualities=\(data.advertisedQualities.sorted().map(String.init).joined(separator: ","))")
        }
        if let lastError { parts.append("priorError=\(String(describing: lastError).prefix(160))") }
        return parts.joined(separator: " ")
    }
    // MARK: - Startup, PiliPlus Selection, Race & Webpage Hedge
    func fetchStartupPlayURL(bvid: String, cid: Int, page: Int? = nil, preferredQuality: Int? = nil,
        requestLease: StartupPlayURLRequestLease? = nil, requestSource: StartupPlayURLRequestSource = .preload,
        allowsWebpageFallback: Bool? = nil
    ) async throws -> PlayURLData {
        let snapshot = await requestSnapshot(purpose: .playback)
        let requestedQuality =
            (preferredQuality ?? snapshot.effectivePreferredVideoQuality) ?? LibraryStore.defaultPreferredVideoQuality
        let key = PlayURLCacheKey(
            bvid: bvid, cid: cid, requestedQuality: requestedQuality, audioLanguage: "default", fnval: "4048",
            fnver: "0", platform: Self.playURLCachePlatform(
                snapshot.playbackStreamSourcePreference.cachePlatform, requestedQuality: requestedQuality,
                isStartup: true),startupPage:(page ?? 0)>1 ? page:nil)
        let scope = PlayURLCacheLoginScope(isLoggedIn: snapshot.isLoggedIn, userMID: snapshot.currentUserMID,
            guestModeEnabled: snapshot.guestModeEnabled, credentialVersion: snapshot.playbackCredentialVersion)
        if let cached = await playURLCache.value(for: key, scope: scope, requiredQuality: requestedQuality,
            allowsVerifiedLowerQualityFallback: PiliPlusStylePlayURLSelectionExperiment.stored()),
            cached.verifiedStartupFallback.map({
                $0.matches(bvid:bvid,cid:cid,page:page,requestedQuality:requestedQuality,
                    networkGeneration:NetworkPathSnapshot.shared.networkGeneration)
                && $0.excludeBiliMCDN == SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN()
            }) ?? true {
            PlayerMetricsLog.logger.info(
                "playURLStartupMemoryCacheHit bvid=\(bvid, privacy: .public) cid=\(cid, privacy: .public) qn=\(requestedQuality, privacy: .public)"
            )
            BiliPlayURLRequestTraceContext.current?.recordCoordinatorExactMemoryHit(bvid: bvid, cid: cid)
            let verified = cached.verifiedStartupFallback != nil
            Task(priority: .utility) { [self] in
                await recordStartupSchedulerMessage("startupAPIOrigin=exactMemory lowerProof=\(verified ? "present" : "none")", bvid: bvid)
            }
            return await applyingConfiguredHistoryAccount(to: cached, playbackUserMID: snapshot.currentUserMID)
        }
        let proofNetworkGeneration = NetworkPathSnapshot.shared.networkGeneration
        let proofRequiresHardwareDecode = PlaybackHardwareDecodePolicy.stored()
        let proofPrefersBackupAudioURL = PlaybackAudioURLPolicy.stored()
        let proofExcludeBiliMCDN = SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN()
        let data:PlayURLData
        do {
            data=try await fetchPlayURLWithPendingRequest(
            cacheKey: key, scope: scope, bvid: bvid, cid: cid, requestedQuality: requestedQuality, source: "startup",
            cachePlatform: snapshot.playbackStreamSourcePreference.cachePlatform, isStartup: true
        ) { [self] in
            try await fetchStartupPlayURLUncached(bvid: bvid, cid: cid, page: page, preferredQuality: preferredQuality,
                requestLease: requestLease, requestSource: requestSource,
                fallbackDeadlineExperimentEnabled: snapshot.playbackPlayableFallbackDeadlineExperimentEnabled,
                proofCachePlatform: key.platform,
                proofNetworkGeneration: proofNetworkGeneration,
                proofRequiresHardwareDecode: proofRequiresHardwareDecode,
                proofPrefersBackupAudioURL: proofPrefersBackupAudioURL,
                proofExcludeBiliMCDN: proofExcludeBiliMCDN,
                allowsWebpageFallback: allowsWebpageFallback)
            }
        } catch let held as SharedFullPlayURLFallbackTransaction.ServiceDeniedWithCandidate {
            if requestSource == .foreground {
                let candidate=await applyingConfiguredHistoryAccount(to:held.candidate,playbackUserMID:snapshot.currentUserMID)
                throw SharedFullPlayURLFallbackTransaction.ServiceDeniedWithCandidate(denial:held.denial,candidate:candidate)
            }
            data=held.candidate
        }
        return await applyingConfiguredHistoryAccount(to: data, playbackUserMID: snapshot.currentUserMID)
    }
    private func fetchStartupPlayURLUncached(bvid: String, cid: Int, page: Int? = nil, preferredQuality: Int? = nil,
        requestLease: StartupPlayURLRequestLease?, requestSource: StartupPlayURLRequestSource,
        fallbackDeadlineExperimentEnabled: Bool, proofCachePlatform: String, proofNetworkGeneration: UInt64,
        proofRequiresHardwareDecode: Bool, proofPrefersBackupAudioURL: Bool,
        proofExcludeBiliMCDN: Bool = SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN(),
        allowsWebpageFallback: Bool? = nil) async throws -> PlayURLData {
        let storedPreferredQuality = await requestSnapshot().effectivePreferredVideoQuality
        let requestedQuality =
            (preferredQuality ?? storedPreferredQuality) ?? LibraryStore.defaultPreferredVideoQuality
        let requestStart = CACurrentMediaTime()
        var bestStartupData: PlayURLData?
        let raceStart = CACurrentMediaTime()
        let racedStartupResult: StartupPlayURLRaceResult?
        func recordPipeline(fullFallbackStart: CFTimeInterval?, fullFallbackStatus: String, selectedData: PlayURLData?,
            outcome: String, racedData: PlayURLData?, effectiveDeadline: UInt64? = nil,
            racedQualityOverride: Int?? = nil, selectedQualityOverride: Int?? = nil) {
            let now = CACurrentMediaTime()
            let ms = { (s: CFTimeInterval, e: CFTimeInterval) in Int(((e - s) * 1_000).rounded()) }
            let raceMs = ms(raceStart, fullFallbackStart ?? now)
            let resolvedRaceQ: Int? = if let override = racedQualityOverride { override } else {
                racedData.flatMap { Self.startupCandidateQuality(in: $0, requestedQuality: requestedQuality) }
            }
            let resolvedSelectedQ: Int? = if let override = selectedQualityOverride { override } else {
                selectedData.flatMap { Self.startupCandidateQuality(in: $0, requestedQuality: requestedQuality) }
            }
            let fallbackMs = fullFallbackStart.map { "\(ms($0, now))ms" } ?? "-"
            let raceQ = resolvedRaceQ.map(String.init) ?? "-"
            let selectedQ = resolvedSelectedQ.map(String.init) ?? "-"
            let budgetText = effectiveDeadline.map { "\($0 / 1_000_000)ms" } ?? "none"
            let fallbackReason: String
            switch outcome {
            case "raceVerifiedFallback":
                fallbackReason = PlayableFallbackDeadlineExperiment.FallbackReason.verifiedUnavailable.rawValue
            case "deadlineFallback":
                fallbackReason = PlayableFallbackDeadlineExperiment.FallbackReason.experimentTimeout.rawValue
            case "bestFallback":
                fallbackReason = PlayableFallbackDeadlineExperiment.FallbackReason.automaticCompatibilityFallback.rawValue
            default:
                fallbackReason = "none"
            }
            let msg =
                "playURLPipeline cid=\(cid) source=\(requestSource.rawValue) target=\(requestedQuality) race=\(raceMs)ms raceQ=\(raceQ) fullFallback=\(fallbackMs) fullFallbackResult=\(fullFallbackStatus) selected=\(selectedQ) outcome=\(outcome) fallbackReason=\(fallbackReason) fallbackDeadline=\(effectiveDeadline != nil ? "on" : "off") fallbackDeadlineBudget=\(budgetText) total=\(ms(requestStart, now))ms"
            Task(priority: .utility) { [self] in await recordStartupSchedulerMessage(msg, bvid: bvid) }
        }
        do {
            racedStartupResult = try await fetchRacedStartupPlayURL(
                bvid: bvid, cid: cid, page: page, requestedQuality: requestedQuality, requestLease: requestLease,
                requestSource: requestSource, allowsWebpageFallback: allowsWebpageFallback)
        } catch {
            let wasCancelled =
                Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled
            if wasCancelled {
                recordPipeline(fullFallbackStart:nil,fullFallbackStatus:"notStarted",selectedData:nil,
                    outcome:"raceCancelled",racedData:nil)
                throw CancellationError()
            }
            if let held = error as? SharedFullPlayURLFallbackTransaction.ServiceDeniedWithCandidate,
               Self.startupCandidateQuality(in:held.candidate,requestedQuality:requestedQuality) != nil {
                recordPipeline(fullFallbackStart:nil,fullFallbackStatus:"serviceDenied",selectedData:held.candidate,
                    outcome:"bestFallback",racedData:held.candidate)
                throw SharedFullPlayURLFallbackTransaction.ServiceDeniedWithCandidate(
                    denial:held.denial,candidate:held.candidate.withoutAudioRecoveryLaneOrigin())
            }
            recordPipeline(fullFallbackStart: nil, fullFallbackStatus: "notStarted", selectedData: nil,
                outcome:"raceFailure", racedData: nil)
            throw error
        }
        if let racedStartupResult {
            let racedStartupData = racedStartupResult.data
            let decision = racedStartupResult.resolveDecision(requestedQuality: requestedQuality)
            let racedQ = decision.candidateQuality
            if decision.hasRequestedMedia {
                recordPipeline(fullFallbackStart: nil, fullFallbackStatus: "notStarted",
                    selectedData: racedStartupData, outcome: "raceTarget", racedData: racedStartupData,
                    racedQualityOverride: .some(racedQ), selectedQualityOverride: .some(racedQ))
                return racedStartupData
            }
            if decision.isVerifiedUnavailablePreferredFallback {
                recordPipeline(fullFallbackStart: nil, fullFallbackStatus: "notStarted",
                    selectedData: racedStartupData, outcome: "raceVerifiedFallback", racedData: racedStartupData,
                    racedQualityOverride: .some(racedQ), selectedQualityOverride: .some(racedQ))
                var verified = racedStartupData
                // The race already verified authoritative unavailability. Do not infer proof
                // from a lower-quality payload, deadline result or a memory alias.
                if let fallback = decision.verifiedFallbackCandidate,
                   NetworkPathSnapshot.shared.networkGeneration == proofNetworkGeneration,
                   PlaybackHardwareDecodePolicy.stored() == proofRequiresHardwareDecode,
                   PlaybackAudioURLPolicy.stored() == proofPrefersBackupAudioURL,
                   SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN() == proofExcludeBiliMCDN {
                    verified.verifiedStartupFallback = .init(bvid: bvid, cid: cid, page: page,
                        requestedQuality: requestedQuality, selectedQuality: fallback.selectedQuality,
                        networkGeneration: proofNetworkGeneration, cachePlatform: proofCachePlatform,
                        requiresHardwareDecode: proofRequiresHardwareDecode,
                        prefersBackupAudioURL: proofPrefersBackupAudioURL,
                        verifiedVideoStream: fallback.videoStream, verifiedAudioStream: fallback.audioStream,
                        isCIDBound:racedStartupData.startupCIDBoundIdentity?.matches(bvid:bvid,cid:cid)==true,
                        excludeBiliMCDN: proofExcludeBiliMCDN)
                }
                return verified
            }
            bestStartupData = preferredStartupCandidate(
                bestStartupData, racedStartupData, requestedQuality: requestedQuality)
        }
        let fullFallbackStart = CACurrentMediaTime()
        let effectiveDeadline = PlayableFallbackDeadlineExperiment.effectiveFullFallbackDeadlineNanoseconds(
            isEnabled: fallbackDeadlineExperimentEnabled, hasPlayableFallback: bestStartupData != nil)
        var fullFallbackStatus = "empty"
        do {
            let fullFallbackOperation: @Sendable () async throws -> PlayURLData = { [self] in
                try await fetchPlayURLUncached(
                    bvid: bvid, cid: cid, qn: requestedQuality, page: page, preferredQuality: requestedQuality,
                    allowsWebpageFallback: allowsWebpageFallback,preservesServiceDenialWithCandidate:true)
            }
            let data: PlayURLData
            if let deadlineNanoseconds = effectiveDeadline {
                guard
                    let completedData = try await PendingTaskDeadline.value(
                        within: deadlineNanoseconds,
                        operation: fullFallbackOperation)
                else {
                    guard let bestStartupData else { throw BiliAPIError.emptyPlayURL }
                    recordPipeline(
                        fullFallbackStart: fullFallbackStart, fullFallbackStatus: "deadline",
                        selectedData: bestStartupData, outcome: "deadlineFallback", racedData: racedStartupResult?.data,
                        effectiveDeadline: effectiveDeadline)
                    return bestStartupData.withoutAudioRecoveryLaneOrigin()
                }
                data = completedData
            } else { data = try await fullFallbackOperation() }
            fullFallbackStatus = "success"
            if data.hasPlayableMediaQuality(requestedQuality) {
                recordPipeline(fullFallbackStart: fullFallbackStart, fullFallbackStatus: fullFallbackStatus,
                    selectedData: data, outcome: "fullFallbackTarget", racedData: racedStartupResult?.data,
                    effectiveDeadline: effectiveDeadline)
                return data
            }
            bestStartupData = preferredStartupCandidate(bestStartupData, data, requestedQuality: requestedQuality)
            logPreferredQualityMiss(
                stage: "startupFullFallback", bvid: bvid, cid: cid, requestedQuality: requestedQuality, data: data)
        } catch {
            guard !Task.isCancelled, !(error is CancellationError), (error as? URLError)?.code != .cancelled else {
                recordPipeline(fullFallbackStart: fullFallbackStart, fullFallbackStatus: "cancelled",
                    selectedData: bestStartupData, outcome: "fullFallbackCancelled",
                    racedData: racedStartupResult?.data, effectiveDeadline: effectiveDeadline)
                throw error
            }
            if let denial = SharedFullPlayURLFallbackTransaction.serviceDenial(error) {
                if let held=error as? SharedFullPlayURLFallbackTransaction.ServiceDeniedWithCandidate {
                    bestStartupData=preferredStartupCandidate(bestStartupData,held.candidate,requestedQuality:requestedQuality)
                }
                recordPipeline(fullFallbackStart: fullFallbackStart, fullFallbackStatus:"serviceDenied",
                    selectedData:bestStartupData,outcome:bestStartupData == nil ? "serviceDenied":"bestFallback",
                    racedData:racedStartupResult?.data,effectiveDeadline:effectiveDeadline)
                if let bestStartupData {
                    throw SharedFullPlayURLFallbackTransaction.ServiceDeniedWithCandidate(
                        denial:denial,candidate:bestStartupData.withoutAudioRecoveryLaneOrigin())
                }
                throw denial
            }
            fullFallbackStatus = "failure"
            logPlayURLStage("startupFullFallback", bvid: bvid, cid: cid, start: requestStart, error: error)
        }
        guard let bestStartupData else {
            recordPipeline(fullFallbackStart: fullFallbackStart, fullFallbackStatus: fullFallbackStatus,
                selectedData: nil, outcome: "empty", racedData: racedStartupResult?.data,
                effectiveDeadline: effectiveDeadline)
            throw BiliAPIError.emptyPlayURL
        }
        recordPipeline(fullFallbackStart: fullFallbackStart, fullFallbackStatus: fullFallbackStatus,
            selectedData: bestStartupData, outcome: "bestFallback", racedData: racedStartupResult?.data,
            effectiveDeadline: effectiveDeadline)
        return bestStartupData.withoutAudioRecoveryLaneOrigin()
    }
    nonisolated static func startupWBIHealthFailureReason(for error:Error)->String? {
        SharedStartupPlayURLRace.wbiHealthFailureReason(for:error)
    }
    func fetchWBIStartupPlayURL(bvid: String, cid: Int, keys: WBIKeys, preferredQuality: Int?) async throws
        -> PlayURLData {
        let stageStart = CACurrentMediaTime()
        let referer = "https://www.bilibili.com/video/\(bvid)"
        let snapshot = await requestSnapshot(purpose: .playback)
        let requestedQuality = preferredQuality ?? snapshot.effectivePreferredVideoQuality ?? 112
        let streamSource = snapshot.playbackStreamSourcePreference
        let authCookie = snapshot.cookieHeader
        let anonCookie = snapshot.anonymousCookieHeader
        let primaryOrder = PlayURLCodecPreference.primaryPlaybackOrder(requestedQuality: requestedQuality)
        let proofScope=MPVExhaustedAudioLaneRecovery.OriginScope(bvid:bvid,cid:cid,accountMID:snapshot.currentUserMID,
            credentialVersion:snapshot.playbackCredentialVersion,networkGeneration:NetworkPathSnapshot.shared.networkGeneration,
            configured:streamSource,authenticated:snapshot.isLoggedIn && !snapshot.guestModeEnabled)
        func runStage(_ stage: String, keys: WBIKeys, cookie: String, modePrefix: String,
            codecs: [PlayURLCodecPreference],authenticated:Bool=false) async throws -> PlayURLData {
            let data = try await fetchWBIPlayURLWithCodecFallbacks(
                bvid: bvid, cid: cid, requestedQuality: requestedQuality, keys: keys, referer: referer,
                cookieHeader: cookie, stagePrefix: stage, cookieModePrefix: "\(modePrefix)-\(streamSource.cachePlatform)",
                credentialVersion: snapshot.playbackCredentialVersion, streamSource: streamSource,
                priority: URLSessionTask.highPriority, codecPreferences: codecs,
                actualAuthenticatedScope:authenticated ? proofScope:nil)
            logPlayURLStage(stage, bvid: bvid, cid: cid, start: stageStart, data: data)
            return data
        }
        var lastError: Error?
        do {
            return try await runStage(
                "startupWBI", keys: keys, cookie: authCookie, modePrefix: "auth-wbi-cached", codecs: primaryOrder,authenticated:true)
        } catch { lastError = error }
        if let error = lastError, shouldRetryWBIAnonymously(after: error), anonCookie != authCookie {
            do {
                return try await runStage("startupWBIAnonymous", keys: keys, cookie: anonCookie,
                    modePrefix: "anon-wbi-cached", codecs: primaryOrder)
            } catch { lastError = error }
        }
        guard let error = lastError, shouldRefreshWBIKeys(after: error) else {
            throw lastError ?? BiliAPIError.emptyPlayURL
        }
        let refreshedKeys = try await refreshPlaybackSigningKeys()
        do {
            return try await runStage("startupWBIRefreshed", keys: refreshedKeys, cookie: authCookie,
                modePrefix: "auth-wbi-refreshed", codecs: primaryOrder,authenticated:true)
        } catch { lastError = error }
        if let error = lastError, shouldRetryWBIAnonymously(after: error), anonCookie != authCookie {
            do {
                return try await runStage("startupWBIRefreshedAnonymous", keys: refreshedKeys, cookie: anonCookie,
                    modePrefix: "anon-wbi-refreshed", codecs: primaryOrder)
            } catch { lastError = error }
        }
        if let error = lastError, shouldTryExtendedPlayURLCodecFallback(after: error) {
            let useAuthForExtended = snapshot.isLoggedIn && !snapshot.guestModeEnabled && !authCookie.isEmpty
            let extendedCookie = useAuthForExtended ? authCookie : (anonCookie.isEmpty ? authCookie : anonCookie)
            let extendedPrefix = useAuthForExtended || anonCookie.isEmpty ? "auth-wbi-extended" : "anon-wbi-extended"
            return try await runStage("startupWBIExtended", keys: refreshedKeys,
                cookie: extendedCookie,
                modePrefix: extendedPrefix,
                codecs: PlayURLCodecPreference.extendedPlaybackOrder(requestedQuality: requestedQuality),
                authenticated: useAuthForExtended)
        }
        throw lastError ?? BiliAPIError.emptyPlayURL
    }
    func startupWBISuppressionStatus() async -> StartupWBISuppressionStatus? {
        await state.startupWBISuppressionStatus()
    }
    nonisolated static func startupWBIRouteHintKey(bvid: String, cid: Int, requestedQuality: Int, accountMID: Int?,
        credentialVersion: Int) -> StartupWBIRouteHintKey {
        StartupWBIRouteHintKey(bvid: bvid, cid: cid, requestedQuality: requestedQuality, accountMID: accountMID,
            credentialVersion: credentialVersion)
    }
    nonisolated static func admittedStartupRouteHint(_ hint: StartupWBIRouteHint?, allowsWebpageForCID: Bool) -> StartupWBIRouteHint? {
        hint == .webpageOnly && !allowsWebpageForCID ? nil : hint
    }
    nonisolated static let webpageHedgePromotionGraceNanoseconds = SharedStartupPlayURLRace.webpageHedgePromotionGraceNanoseconds
    func fetchRacedStartupPlayURL(bvid: String, cid: Int, page: Int?, requestedQuality: Int,
        requestLease: StartupPlayURLRequestLease?, requestSource: StartupPlayURLRequestSource,
        allowsWebpageFallback: Bool? = nil
    ) async throws -> StartupPlayURLRaceResult? {
        let raceStart = CACurrentMediaTime()
        let raceSuspensionStart = StartupPlayURLAppSuspensionTracker.shared.capture()
        let wbiStageTracker = StartupPlayURLWBIStageTracker()
        let suppressionStatus = await startupWBISuppressionStatus()
        let piliPlusStyleEnabled = PiliPlusStylePlayURLSelectionExperiment.stored()
        let prefetchedContext: PlaybackAPIRequestContext?
        let allowsWebpageForCID = allowsWebpageFallback ?? (cid <= 0 || page != nil)
        let routeHint: StartupWBIRouteHint?
        if piliPlusStyleEnabled {
            let context = await playbackAPIRequestContext()
            prefetchedContext = context
            let storedHint = await state.startupWBIRouteHint(
                for: Self.startupWBIRouteHintKey(
                    bvid: bvid, cid: cid, requestedQuality: requestedQuality, accountMID: context.currentUserMID,
                    credentialVersion: context.playbackCredentialVersion))
            routeHint = Self.admittedStartupRouteHint(storedHint, allowsWebpageForCID: allowsWebpageForCID)
        } else {
            prefetchedContext = nil
            routeHint = nil
        }
        let shouldRaceWBI = suppressionStatus == nil && routeHint != .webpageOnly
        guard shouldRaceWBI || allowsWebpageForCID else { return nil } // no eligible startup race route
        let playbackEnvironment = PlaybackEnvironment.current
        let startupGrace = playbackEnvironment.preferredPlayURLStartupGrace
        let schedulingDecision = await StartupPlayURLRoutePerformanceStore.shared.decision(
            networkClass: playbackEnvironment.networkClass, wbiAvailable: shouldRaceWBI
        ).preferringWBIForPiliPlus(piliPlusStyleEnabled: piliPlusStyleEnabled, wbiAvailable: shouldRaceWBI)
        let routingPlan = StartupPlayURLRoutingPlan(schedulingDecision: schedulingDecision,
            shouldRaceWBI: shouldRaceWBI, piliPlusStyleEnabled: piliPlusStyleEnabled,
            allowsWebpage: allowsWebpageForCID,
            allowsDelayedHedge: allowsWebpageForCID && requestSource.recordsSchedulerFeedback && !playbackEnvironment.shouldPreferConservativePlayback)
        let schedulerBaseMessage = shouldRaceWBI
            ? (routingPlan.defersWebpageFallbackUntilWBIFailure && !routingPlan.startsWebpageHedge
                ? "startupScheduler=adaptive mode=serial primary=wbi fallback=webpage"
                : schedulingDecision.diagnosticMessage(piliPlusStyleEnabled: piliPlusStyleEnabled))
            : startupWBISuppressionMessage(mode: "adaptive", suppressionStatus: suppressionStatus, routeHint: routeHint)
        let schedulerMessage = piliPlusStyleEnabled
            ? "\(schedulerBaseMessage) strategy=\(PiliPlusStylePlayURLSelectionExperiment.currentStrategyKey) routeHint=\(routeHint?.rawValue ?? "none")"
            : schedulerBaseMessage
        let recordsFeedback =
            requestSource.recordsSchedulerFeedback && StartupPlayURLFeedbackEligibility.allows(requestLease)
        if recordsFeedback { await recordStartupSchedulerMessage(schedulerMessage, bvid: bvid) }
        let webpageHedge = routingPlan.startsWebpageHedge ? makePiliPlusWebpageHedge(bvid:bvid,page:page,
            delayNanoseconds:SharedStartupPlayURLRace.webpageHedgeDelayNanoseconds,requestedQuality:requestedQuality):nil
        let didEmitHedgeDiagnostic=OSAllocatedUnfairLock(initialState:false)
        let emitHedgeDiagnostic:@Sendable (String,String)->Void = {[self] outcome,phase in
            guard let ready=webpageHedge?.readyState else{return}
            let claimed=didEmitHedgeDiagnostic.withLock{already->Bool in
                guard !already else{return false};already=true;return true
            }
            guard claimed else{return}
            let overlap=StartupPlayURLAppSuspensionTracker.shared.backgroundOverlap(since:raceSuspensionStart)
            let qText=ready.selectedQuality.map(String.init) ?? "-"
            let message="startupRaceHedgeDiagnostic outcome=\(outcome) phase=\(phase) source=\(requestSource.rawValue) target=\(requestedQuality) hedgeReady=1 hedgeReadyAt=\(ready.elapsedMilliseconds)ms hedgeQ=\(qText) hasTarget=\(ready.hasTarget ? 1:0) wbiStage=\(wbiStageTracker.current) backgroundOverlap=\(overlap)"
            Task(priority:.utility){[self] in await recordStartupSchedulerMessage(message,bvid:bvid)}
        }
        let outcome=await SharedStartupPlayURLRace.run(routingPlan:routingPlan,requestedQuality:requestedQuality,
            startupGrace:startupGrace,webpageHedge:webpageHedge,
            request:{[self] route,hedge in
                await startupPlayURLAttempt(route:route,bvid:bvid,cid:cid,page:page,requestedQuality:requestedQuality,
                    webpageHedge:hedge,wbiStageTracker:route == .wbi ? wbiStageTracker:nil,
                    prefetchedContext:route == .wbi ? prefetchedContext:nil,
                    prefetchedRouteHint:route == .wbi ? routeHint:nil,hasPrefetchedRouteHint:route == .wbi && piliPlusStyleEnabled,
                    allowsWebpageFallback:allowsWebpageForCID)
            },onObservation:{[self] observation in
                let attempt=observation.attempt
                if let data=attempt.data{
                    if recordsFeedback{
                        await recordStartupRouteAttempt(attempt,accepted:observation.accepted,
                            networkClass:playbackEnvironment.networkClass,requestLease:requestLease)
                        if attempt.route == .wbi{await recordStartupWBISuccess(bvid:bvid)}
                    }
                    if observation.accepted{
                        if routingPlan.defersWebpageFallbackUntilWBIFailure{
                            if attempt.route == .wbi{
                                emitHedgeDiagnostic("wbiWon",observation.hasRequestedMedia ? "target":"verifiedFallback")
                            }else if attempt.stage=="startupWebpageHedge"{
                                emitHedgeDiagnostic("hedgeWon",observation.hasRequestedMedia ? "target":"verifiedFallback")
                                if let webpageHedge{
                                    await recordStartupSchedulerMessage(Self.piliPlusWebpageHedgeDiagnosticMessage(
                                        event:"webpageHedgeWon",delayMilliseconds:Double(webpageHedge.delayNanoseconds)/1_000_000,
                                        elapsedMilliseconds:PlayerMetricsLog.elapsedMilliseconds(since:webpageHedge.scheduledAt)),bvid:bvid)
                                }
                            }
                        }
                        if recordsFeedback{
                            await recordStartupSchedulerResult(attempt,result:observation.hasRequestedMedia ? "winner":"unavailablePreferred",
                                requestedQuality:requestedQuality,bvid:bvid,fallbackStatus:observation.fallbackStatus)
                        }else if requestSource.recordsSchedulerFeedback{
                            await recordStartupSchedulerResult(attempt,result:"ignoredLate",requestedQuality:requestedQuality,bvid:bvid)
                        }
                        let prefix=observation.hasRequestedMedia ? "startupRaceWinner":"startupRaceUnavailablePreferredFallback"
                        logPlayURLStage("\(prefix).\(attempt.stage)",bvid:bvid,cid:cid,start:raceStart,data:data)
                    }else{
                        logPreferredQualityMiss(stage:attempt.stage,bvid:bvid,cid:cid,requestedQuality:requestedQuality,data:data)
                    }
                }
                if let error=attempt.error{
                    if recordsFeedback{
                        await recordStartupSchedulerResult(attempt,result:"failed",requestedQuality:requestedQuality,
                            bvid:bvid,fallbackStatus:observation.fallbackStatus)
                        if !(error is CancellationError),(error as? URLError)?.code != .cancelled{
                            await recordStartupRouteAttempt(attempt,accepted:false,networkClass:playbackEnvironment.networkClass,requestLease:requestLease)
                        }
                        if attempt.stage=="startupWBI"{await recordStartupWBIFailureIfNeeded(error,bvid:bvid)}
                    }else if requestSource.recordsSchedulerFeedback{
                        await recordStartupSchedulerResult(attempt,result:"ignoredLate",requestedQuality:requestedQuality,bvid:bvid)
                    }
                    logPlayURLStage("\(attempt.stage)Fallback",bvid:bvid,cid:cid,start:raceStart,error:error)
                }
            },onGraceExpired:{[self] in logPlayURLStage("startupRaceGraceExpired",bvid:bvid,cid:cid,start:raceStart)},
            onCancellation:{emitHedgeDiagnostic("externalCancel",$0)})
        try Task.checkCancellation()
        if let error = outcome.lastError, let denial = SharedFullPlayURLFallbackTransaction.serviceDenial(error) {
            if let held = outcome.best,
               Self.startupCandidateQuality(in:held.data,requestedQuality:requestedQuality) != nil {
                throw SharedFullPlayURLFallbackTransaction.ServiceDeniedWithCandidate(denial:denial,candidate:held.data)
            }
            throw denial
        }
        var best=outcome.best
        if let best{
            if !best.data.hasPlayableMediaQuality(requestedQuality),!best.isVerifiedUnavailablePreferredFallback{
                logPlayURLStage("startupRaceBestFallback",bvid:bvid,cid:cid,start:raceStart,data:best.data)
            }
        }else if let error=outcome.lastError{
            logPlayURLStage("startupRaceFailed",bvid:bvid,cid:cid,start:raceStart,error:error)
        }
        if best==nil,let rescue=try await appEndpointPlayURLRescue(bvid:bvid,cid:cid,requestedQuality:requestedQuality,
            raceStart:raceStart,lastError:outcome.lastError){
            logPlayURLStage("startupAppEndpointRescueAccepted",bvid:bvid,cid:cid,start:raceStart,data:rescue.data)
            best=rescue
        }
        return best
    }
    private func startupPlayURLAttempt(route: StartupPlayURLRoute, bvid: String, cid: Int, page: Int?,
        requestedQuality: Int, webpageHedge: PiliPlusWebpageHedge? = nil,
        wbiStageTracker: StartupPlayURLWBIStageTracker? = nil,
        prefetchedContext: PlaybackAPIRequestContext? = nil,
        prefetchedRouteHint: StartupWBIRouteHint? = nil,
        hasPrefetchedRouteHint: Bool = false,
        allowsWebpageFallback: Bool = false) async -> StartupPlayURLAttempt {
        let start = CACurrentMediaTime()
        let stage = route == .wbi ? "startupWBI" : "startupWebpage"
        do {
            let data: PlayURLData
            switch route {
            case .webpage:
                guard allowsWebpageFallback else { throw BiliAPIError.emptyPlayURL }
                data = PiliPlusStylePlayURLSelectionExperiment.stored()
                    ? try await fetchPiliPlusStyleStartupFallbackPlayURL(
                        bvid: bvid, cid: cid, page: page, requestedQuality: requestedQuality, webpageHedge: webpageHedge,
                        allowsWebpageFallback: allowsWebpageFallback
                    ) : try await fetchWebPagePlayURL(
                        bvid: bvid, cid: cid, page: page, preferredQuality: requestedQuality,
                        allowsWebpageFallback: allowsWebpageFallback)
            case .wbi:
                if PiliPlusStylePlayURLSelectionExperiment.stored() {
                    data = try await fetchPiliPlusStyleStartupPlayURL(
                        bvid: bvid, cid: cid, requestedQuality: requestedQuality, wbiStageTracker: wbiStageTracker,
                        prefetchedContext: prefetchedContext,
                        prefetchedRouteHint: prefetchedRouteHint,
                        hasPrefetchedRouteHint: hasPrefetchedRouteHint)
                } else {
                    let keys = try await fetchWBIKeys(priority: URLSessionTask.highPriority)
                    data = try await fetchWBIStartupPlayURL(
                        bvid: bvid, cid: cid, keys: keys, preferredQuality: requestedQuality)
                }
            }
            return StartupPlayURLAttempt(stage: stage, route: route,
                elapsedMilliseconds: max(Int(PlayerMetricsLog.elapsedMilliseconds(since: start).rounded()), 1),
                data: data, error: nil, isAuthoritativePlayURLSource: true)
        } catch {
            return StartupPlayURLAttempt(stage: stage, route: route,
                elapsedMilliseconds: max(Int(PlayerMetricsLog.elapsedMilliseconds(since: start).rounded()), 1),
                data: nil, error: error, isAuthoritativePlayURLSource: true)
        }
    }
    private func recordStartupRouteAttempt(_ attempt: StartupPlayURLAttempt, accepted: Bool,
        networkClass: PlaybackEnvironment.NetworkClass, requestLease: StartupPlayURLRequestLease?) async {
        guard let route = attempt.route, let elapsedMilliseconds = attempt.elapsedMilliseconds else { return }
        _ = await StartupPlayURLRoutePerformanceStore.shared.record(
            route: route, networkClass: networkClass, elapsedMilliseconds: elapsedMilliseconds, accepted: accepted,
            requestLease: requestLease)
    }
    private nonisolated func startupWBISuppressionMessage(
        mode: String, suppressionStatus: StartupWBISuppressionStatus?, routeHint: StartupWBIRouteHint? = nil
    ) -> String {
        if routeHint == .webpageOnly {
            return
                "startupScheduler=\(mode) mode=webpageOnly wbi=suppressed source=routeHint reason=emptyPlayURL remaining=short"
        }
        guard let suppressionStatus else {
            return
                "startupScheduler=\(mode) mode=webpageOnly wbi=suppressed source=foreground reason=unknown remaining=-"
        }
        return
            "startupScheduler=\(mode) mode=webpageOnly wbi=suppressed source=foreground reason=\(suppressionStatus.reason) remaining=\(suppressionStatus.remainingMilliseconds)ms"
    }
    private func recordStartupWBISuccess(bvid: String) async {
        guard await state.recordStartupWBISuccess() else { return }
        await recordStartupSchedulerMessage(
            "startupWBIHealth source=foreground result=success action=reset", bvid: bvid)
    }
    private func recordStartupWBIFailureIfNeeded(_ error: Error, bvid: String) async {
        guard let reason = Self.startupWBIHealthFailureReason(for: error) else { return }
        let threshold = PlaybackStartupRequestSchedulingPolicy.wbiFailureThreshold
        switch await state.recordStartupWBIFailure(reason: reason) {
        case .observed(let consecutiveFailures):
            await recordStartupSchedulerMessage(
                "startupWBIHealth source=foreground result=failure reason=\(reason) failures=\(consecutiveFailures)/\(threshold) action=observe",
                bvid: bvid)
        case .suppressed(let status):
            await recordStartupSchedulerMessage(
                "startupWBIHealth source=foreground result=failure reason=\(status.reason) failures=\(threshold)/\(threshold) action=suppress remaining=\(status.remainingMilliseconds)ms",
                bvid: bvid)
        }
    }
    func recordStartupSchedulerMessage(_ message: String, bvid: String) async {
        await MainActor.run { PlayerMetricsLog.record(.startupScheduler, metricsID: bvid, message: message) }
    }
    private func recordStartupSchedulerResult(_ attempt: StartupPlayURLAttempt, result: String, requestedQuality: Int,
        bvid: String, fallbackStatus: String? = nil) async {
        guard let route = attempt.route else { return }
        let elapsed = attempt.elapsedMilliseconds.map { "\($0)ms" } ?? "-"
        let fallback = fallbackStatus.map { " fallback=\($0)" } ?? ""
        await recordStartupSchedulerMessage(
            "startupSchedulerResult result=\(result) route=\(route.rawValue) elapsed=\(elapsed) requestedQ=\(requestedQuality)\(fallback)",
            bvid: bvid)
    }
    // MARK: - PiliPlus Selection
    func fetchPiliPlusStyleStartupPlayURL(bvid: String, cid: Int, requestedQuality: Int,
        wbiStageTracker: StartupPlayURLWBIStageTracker? = nil,
        prefetchedContext: PlaybackAPIRequestContext? = nil,
        prefetchedRouteHint: StartupWBIRouteHint? = nil,
        hasPrefetchedRouteHint: Bool = false) async throws -> PlayURLData {
        let suspensionStart = StartupPlayURLAppSuspensionTracker.shared.capture()
        let stageTracker = wbiStageTracker ?? StartupPlayURLWBIStageTracker()
        stageTracker.set("context")
        let context: PlaybackAPIRequestContext
        if let prefetchedContext {
            context = prefetchedContext
        } else {
            context = await playbackAPIRequestContext()
        }
        let routeHintKey = Self.startupWBIRouteHintKey(bvid: bvid, cid: cid, requestedQuality: requestedQuality,
            accountMID: context.currentUserMID, credentialVersion: context.playbackCredentialVersion)
        let routeHint: StartupWBIRouteHint?
        if hasPrefetchedRouteHint {
            routeHint = prefetchedRouteHint
        } else {
            routeHint = await state.startupWBIRouteHint(for: routeHintKey)
        }
        let queryQuality = Self.piliPlusPrimaryProbeQuality(requestedQuality: requestedQuality)
        let stageStart = CACurrentMediaTime()
        var keysElapsed: Double?
        var baseAttempt, rescueAttempt: PiliPlusWBIQualityAttempt?
        func recordDiagnostic(result: String, selectedQuality: Int?, availabilityData: PlayURLData?,
            availabilityProjection:PlayURLData.CanonicalVariantProjection?=nil,error: Error? = nil)
        {
            let overlap = StartupPlayURLAppSuspensionTracker.shared.backgroundOverlap(since: suspensionStart)
            var message = Self.piliPlusStylePlayURLDiagnosticMessage(
                result: result, requestedQuality: requestedQuality, queryQuality: queryQuality,
                selectedQuality: selectedQuality, requests: rescueAttempt == nil ? 1 : 2,
                keysElapsedMilliseconds: keysElapsed, requestElapsedMilliseconds: baseAttempt?.elapsedMilliseconds,
                selectionElapsedMilliseconds: (rescueAttempt ?? baseAttempt)?.selectionElapsedMilliseconds,
                totalElapsedMilliseconds: PlayerMetricsLog.elapsedMilliseconds(since: stageStart), routeHint: routeHint,
                availabilityData: availabilityData, availabilityProjection:availabilityProjection,
                targetResponseDiagnostic: baseAttempt?.responseDiagnostic,
                rescueQueryQuality: rescueAttempt?.queryQuality,
                rescueRequestElapsedMilliseconds: rescueAttempt?.elapsedMilliseconds,
                rescueResponseDiagnostic: rescueAttempt?.responseDiagnostic, error: error)
            if result != "success" || overlap != "0" {
                message += " wbiStage=\(stageTracker.current) backgroundOverlap=\(overlap)"
            }
            Task { @MainActor in PlayerMetricsLog.record(.startupScheduler, metricsID: bvid, message: message) }
        }
        do {
            stageTracker.set("keys")
            let keysStart = CACurrentMediaTime()
            let keys = try await fetchWBIKeys(priority: URLSessionTask.highPriority)
            keysElapsed = PlayerMetricsLog.elapsedMilliseconds(since: keysStart)
            let outcome = try await SharedPiliPlusWBIStartupPolicy.run(requestedQuality:requestedQuality,keys:keys,
                request:{ [self] quality, activeKeys in
                    await fetchPiliPlusWBIQualityAttempt(bvid:bvid,cid:cid,queryQuality:quality,
                        requestedQuality:requestedQuality,keys:activeKeys,context:context)
                }, refreshKeys:{ [self] in try await refreshWBIKeysAfterRiskControl() },
                onStage:{ stageTracker.set($0) })
            baseAttempt=outcome.initial;rescueAttempt=outcome.rescue
            let selectedAttempt=outcome.selected
            guard selectedAttempt.isSuccessful,let data=selectedAttempt.data,
                let selectedQuality=selectedAttempt.selectedQuality else {
                let finalError=outcome.finalError
                if Self.shouldRescuePiliPlusWBI(after: finalError) {
                    await state.storeStartupWBIRouteHint(.webpageOnly, for: routeHintKey)
                }
                throw finalError
            }
            try Task.checkCancellation()
            stageTracker.set("done")
            recordDiagnostic(result: "success", selectedQuality: selectedQuality, availabilityData: data,
                availabilityProjection:selectedAttempt.diagnosticProjection)
            PlayerMetricsLog.logger.info(
                "piliPlusStyleStartupSelection bvid=\(bvid, privacy: .public) cid=\(cid, privacy: .public) requested=\(requestedQuality, privacy: .public) query=\(queryQuality, privacy: .public) selected=\(selectedQuality, privacy: .public) requests=1 codec=automatic"
            )
            return data
        } catch {
            if Task.isCancelled {
                recordDiagnostic(
                    result: "cancelled",
                    selectedQuality: (rescueAttempt ?? baseAttempt)?.data.flatMap {
                        Self.startupCandidateQuality(in: $0, requestedQuality: requestedQuality)
                    }, availabilityData: (rescueAttempt ?? baseAttempt)?.data, error: error)
                throw error
            }
            recordDiagnostic(
                result: "failure",
                selectedQuality: (rescueAttempt ?? baseAttempt)?.data.flatMap {
                    Self.startupCandidateQuality(in: $0, requestedQuality: requestedQuality)
                }, availabilityData: (rescueAttempt ?? baseAttempt)?.data, error: error)
            throw error
        }
    }
    private func fetchPiliPlusWBIQualityAttempt(bvid: String, cid: Int, queryQuality: Int, requestedQuality: Int,
        keys: WBIKeys, context: PlaybackAPIRequestContext) async -> PiliPlusWBIQualityAttempt {
        let requestStart = CACurrentMediaTime()
        let requestStartedAt=DispatchTime.now().uptimeNanoseconds
        let proofScope=MPVExhaustedAudioLaneRecovery.OriginScope(bvid:bvid,cid:cid,accountMID:context.currentUserMID,
            credentialVersion:context.playbackCredentialVersion,networkGeneration:NetworkPathSnapshot.shared.networkGeneration,
            configured:context.playbackStreamSourcePreference,authenticated:context.isLoggedIn && !context.guestModeEnabled)
        var diagnosticData: PlayURLData?
        var selectionElapsed: Double?
        var responseDiagnostic: String?
        let foregroundLease = StartupPlayURLRequestLease.foregroundTransportOwner
        let ownerProof = OSAllocatedUnfairLock<MPVExhaustedAudioLaneRecovery.ForegroundTransportOwnerProof?>(initialState:nil)
        do {
            let requestTask = Task<BiliResponse<PlayURLData>, Error>(priority: .userInitiated) { [self] in
                let query = Self.piliPlusStylePlayURLQuery(
                    bvid: bvid, cid: cid, qn: queryQuality, tryLook: !context.isLoggedIn)
                return try await get(
                    base: baseURL, path: "/x/player/wbi/playurl", query: WBISigner.sign(query, keys: keys),
                    referer: "https://www.bilibili.com/video/\(BiliVideoID.canonicalPlayableID(bvid))",
                    userAgent: userAgent(for: .web), cookieHeader: context.cookieHeader,
                    cachePolicy: .reloadIgnoringLocalCacheData, priority: URLSessionTask.highPriority,
                    onTransportOwnerSuccess: { startedAt in
                        guard let lease = foregroundLease, lease.isActive else { return }
                        ownerProof.withLock { $0 = .init(ownerID:lease.ownerID,startedAt:startedAt) }
                    })
            }
            defer { requestTask.cancel() }
            let response = try await Self.awaitSharedTask(requestTask)
            responseDiagnostic = Self.piliPlusWBIResponseDiagnosticMessage(
                queryQuality: queryQuality, response: response, isLoggedIn: context.isLoggedIn,
                hasSESSDATA: Self.cookieValue(named: "SESSDATA", in: context.cookieHeader) != nil,
                hasDedeUserID: Self.cookieValue(named: "DedeUserID", in: context.cookieHeader) != nil,
                hasAccessKey: context.appAccessKey?.isEmpty == false,
                accountPurposeEnabled: context.isAccountPurposeEnabled)
            diagnosticData = response.payload
            let data=try response.unwrap()
            diagnosticData=data
            let selectionStart=CACurrentMediaTime()
            let prepared=try SharedPlayURLCodecPolicy.preparePiliPlusResponse(data,
                policy:.currentDefault(),requestedQuality:requestedQuality)
            selectionElapsed=PlayerMetricsLog.elapsedMilliseconds(since:selectionStart)
            let validated=try SharedPlayURLCodecPolicy.validatedPiliPlusResponse(prepared.data,projection:prepared.projection,
                selectedQuality:prepared.selectedQuality,requestedQuality:requestedQuality,bvid:bvid,cid:cid)
            BiliPlayURLRequestTraceContext.current?.recordOwnerStage(.wbiSelection,bvid:bvid,cid:cid)
            var proven=validated.data
            if let proofScope {
                proven.audioRecoveryLaneOrigin = .init(scope:proofScope,profile:.piliPlusWBI,requestStartedAt:requestStartedAt,
                    foregroundTransportOwner:ownerProof.withLock { $0 })
            }
            return PiliPlusWBIQualityAttempt(queryQuality:queryQuality,selectedQuality:validated.quality,data:proven,
                elapsedMilliseconds: PlayerMetricsLog.elapsedMilliseconds(since: requestStart),
                selectionElapsedMilliseconds: selectionElapsed, responseDiagnostic: responseDiagnostic,error:nil,
                diagnosticProjection:prepared.projection)
        } catch {
            return PiliPlusWBIQualityAttempt(queryQuality: queryQuality, selectedQuality: nil, data: diagnosticData,
                elapsedMilliseconds: PlayerMetricsLog.elapsedMilliseconds(since: requestStart),
                selectionElapsedMilliseconds: selectionElapsed, responseDiagnostic: responseDiagnostic, error: error)
        }
    }
    nonisolated static func piliPlusWBIResponseDiagnosticMessage(
        queryQuality: Int, response: BiliResponse<PlayURLData>, isLoggedIn: Bool, hasSESSDATA: Bool,
        hasDedeUserID: Bool, hasAccessKey: Bool, accountPurposeEnabled: Bool) -> String {
        func bit(_ value: Bool) -> Int { value ? 1 : 0 }
        let payload = response.payload
        return ["q\(queryQuality)", "outer\(response.code)", "inner\(payload?.code.map(String.init) ?? "-")",
            "payload\(bit(payload != nil))", "dashV\(payload?.dash?.video?.count ?? 0)",
            "dashA\(payload?.dash?.audio?.count ?? 0)", "durl\(payload?.durl?.count ?? 0)",
            "accept\(payload?.acceptQuality?.count ?? 0)", "support\(payload?.supportFormats?.count ?? 0)",
            "loggedIn\(bit(isLoggedIn))", "sess\(bit(hasSESSDATA))", "dede\(bit(hasDedeUserID))",
            "access\(bit(hasAccessKey))", "purpose\(bit(accountPurposeEnabled))"].joined(separator: ":")
    }
    nonisolated static func piliPlusStylePlayURLDiagnosticMessage(
        result: String, requestedQuality: Int, queryQuality: Int? = nil, selectedQuality: Int?, requests: Int,
        keysElapsedMilliseconds: Double?, requestElapsedMilliseconds: Double?, selectionElapsedMilliseconds: Double?,
        totalElapsedMilliseconds: Double, routeHint: StartupWBIRouteHint? = nil, availabilityData: PlayURLData? = nil,
        availabilityProjection:PlayURLData.CanonicalVariantProjection?=nil,targetResponseDiagnostic: String? = nil, rescueQueryQuality: Int? = nil,
        rescueRequestElapsedMilliseconds: Double? = nil, rescueResponseDiagnostic: String? = nil, error: Error? = nil
    ) -> String {
        let duration = { (ms: Double?) in ms.map { "\(Int($0.rounded()))ms" } ?? "-" }
        var parts = ["piliPlusStylePlayURL", "result=\(result)",
            "route=\(rescueQueryQuality == nil ? "baseQualityWBI" : "baseThenRescueWBI")",
            "strategy=\(PiliPlusStylePlayURLSelectionExperiment.currentStrategyKey)", "target=\(requestedQuality)",
            "queryQ=\(queryQuality ?? requestedQuality)", "routeHint=\(routeHint?.rawValue ?? "none")",
            "selected=\(selectedQuality.map(String.init) ?? "-")", "requests=\(requests)",
            "keys=\(duration(keysElapsedMilliseconds))", "request=\(duration(requestElapsedMilliseconds))",
            "selection=\(duration(selectionElapsedMilliseconds))", "total=\(duration(totalElapsedMilliseconds))"]
        if let availabilityData { parts.append(availabilityData.targetQualityAvailabilitySummary(requestedQuality,
            responseProjection:availabilityProjection)) }
        if let targetResponseDiagnostic { parts.append("baseResponse=\(targetResponseDiagnostic)") }
        if let rescueQueryQuality {
            parts.append("rescueQ=\(rescueQueryQuality)")
            parts.append("rescue=\(duration(rescueRequestElapsedMilliseconds))")
        }
        if let rescueResponseDiagnostic { parts.append("rescueResponse=\(rescueResponseDiagnostic)") }
        if let error { parts.append("reason=\(sanitizedPiliPlusStylePlayURLError(error))") }
        return parts.joined(separator: " ")
    }
    nonisolated static func piliPlusStartupFallbackDiagnosticMessage(
        result: String, route: String, requestedQuality: Int, selectedQuality: Int?, legacyResult: String,
        legacyElapsedMilliseconds: Double?, standardWBIResult: String = "notStarted", standardWBIQuality: Int? = nil,
        standardWBIElapsedMilliseconds: Double? = nil, webpageElapsedMilliseconds: Double?,
        totalElapsedMilliseconds: Double, legacyError: Error? = nil, standardWBIError: Error? = nil,
        webpageError: Error? = nil) -> String {
        let duration = { (ms: Double?) in ms.map { "\(Int($0.rounded()))ms" } ?? "-" }
        var parts = ["piliPlusFallback", "result=\(result)", "route=\(route)",
            "strategy=\(PiliPlusStylePlayURLSelectionExperiment.currentStrategyKey)", "target=\(requestedQuality)",
            "selected=\(selectedQuality.map(String.init) ?? "-")", "legacyResult=\(legacyResult)",
            "legacy=\(duration(legacyElapsedMilliseconds))", "wbiResult=\(standardWBIResult)",
            "wbiQ=\(standardWBIQuality.map(String.init) ?? "-")", "wbi=\(duration(standardWBIElapsedMilliseconds))",
            "webpage=\(duration(webpageElapsedMilliseconds))", "total=\(duration(totalElapsedMilliseconds))"]
        if let legacyError { parts.append("legacyReason=\(sanitizedPiliPlusStylePlayURLError(legacyError))") }
        if let standardWBIError { parts.append("wbiReason=\(sanitizedPiliPlusStylePlayURLError(standardWBIError))") }
        if let webpageError { parts.append("webpageReason=\(sanitizedPiliPlusStylePlayURLError(webpageError))") }
        return parts.joined(separator: " ")
    }
    nonisolated static func piliPlusPrimaryProbeQuality(requestedQuality: Int) -> Int {
        SharedPiliPlusWBIStartupPolicy.primaryProbeQuality(requestedQuality:requestedQuality)
    }
    nonisolated static func piliPlusCompatibilityRescueProbeQuality(requestedQuality: Int, baseQuality: Int) -> Int? {
        SharedPiliPlusWBIStartupPolicy.compatibilityRescueQuality(requestedQuality:requestedQuality,baseQuality:baseQuality)
    }
    nonisolated static func shouldRescuePiliPlusWBI(after error: Error) -> Bool {
        SharedPiliPlusWBIStartupPolicy.shouldRescue(after:error)
    }
    private nonisolated static func sanitizedPiliPlusStylePlayURLError(_ error: Error) -> String {
        if error is TargetQualityUnavailableError { return "targetQualityUnavailable" }
        if let error = error as? BiliAPIError {
            switch error {
            case .invalidURL: return "invalidURL"
            case .emptyData: return "emptyData"
            case .api(let code, _): return "api\(code)"
            case .missingPayload: return "missingPayload"
            case .missingSESSDATA: return "missingSESSDATA"
            case .missingCSRF: return "missingCSRF"
            case .emptyPlayURL: return "emptyPlayURL"
            case .unsupportedHardwarePlayback: return "unsupportedHardwarePlayback"
            }
        }
        if let error = error as? URLError { return "url\(error.errorCode)" }
        return String(describing: type(of: error)).replacingOccurrences(of: " ", with: "_")
    }
    // MARK: - Webpage PlayInfo & Hedge
    func fetchWebPagePlayURL(bvid: String, cid: Int, page: Int? = nil, preferredQuality: Int? = nil,
        allowsWebpageFallback: Bool? = nil) async throws
        -> PlayURLData {
        guard allowsWebpageFallback ?? (cid <= 0 || page != nil) else { throw BiliAPIError.emptyPlayURL }
        let stageStart = CACurrentMediaTime()
        let referer = "https://www.bilibili.com/video/\(bvid)"
        let snapshot = await requestSnapshot(purpose: .playback)
        let requestedQuality = preferredQuality ?? snapshot.effectivePreferredVideoQuality ?? 112
        let data = try await runCachedPlayURLStage(
            "webpagePlayInfo", bvid: bvid, cid: cid, qn: requestedQuality,
            cookieMode: "auth-webpage-\(snapshot.playbackStreamSourcePreference.cachePlatform)",
            credentialVersion: snapshot.playbackCredentialVersion, start: stageStart
        ) { [self] in
            try await fetchWebPagePlayInfo(
                bvid: bvid, page: page, referer: referer, cookieHeader: snapshot.cookieHeader)
        }
        logPlayURLStage("webpagePlayInfo", bvid: bvid, cid: cid, start: stageStart, data: data)
        return await applyingConfiguredHistoryAccount(to: data, playbackUserMID: snapshot.currentUserMID)
    }
    func fetchWebPagePlayInfo(bvid: String, page: Int?, referer: String, cookieHeader: String?) async throws
        -> PlayURLData {
        BiliPlayURLRequestTraceContext.current?.recordUnprovenPlayURLActivity()
        let canonicalID = BiliVideoID.canonicalPlayableID(bvid)
        guard var components = URLComponents(string: "https://www.bilibili.com/video/\(canonicalID)/") else {
            throw BiliAPIError.invalidURL
        }
        if let page, page > 1 { components.queryItems = [URLQueryItem(name: "p", value: String(page))] }
        guard let url = components.url else { throw BiliAPIError.invalidURL }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        let resolvedCookieHeader: String
        if let cookieHeader {
            resolvedCookieHeader = cookieHeader
        } else { resolvedCookieHeader = await transportRequestContext().cookieHeader }
        for header in BiliURLSessionFactory.apiHeaders(
            referer: referer, userAgent: Self.webUserAgent, cookieHeader: resolvedCookieHeader) {
            request.setValue(header.value, forHTTPHeaderField: header.key)
        }
        func extractPlayInfo(from data: Data) throws -> String {
            guard !data.isEmpty else { throw BiliAPIError.emptyData }
            guard let html = String(data: data, encoding: .utf8),
                let extractedJSON = Self.extractWebPagePlayInfoJSON(from: html)
            else { throw BiliAPIError.missingPayload }
            return extractedJSON
        }
        let json: String
        if PiliPlusStylePlayURLSelectionExperiment.stored() {
            let streamStart = CACurrentMediaTime()
            var didReceiveFullPage = false
            do {
                let result = try await webPagePlayInfoStreamFetch(request, URLSessionTask.highPriority)
                if let extractedJSON = result.json {
                    json = extractedJSON
                    await recordStartupSchedulerMessage(
                        Self.piliPlusWebpageStreamDiagnosticMessage(
                            mode: "incremental", receivedBytes: result.receivedByteCount,
                            expectedBytes: result.expectedByteCount,
                            elapsedMilliseconds: Double(result.elapsedMilliseconds)), bvid: bvid)
                } else if let data = result.fullPageData, !data.isEmpty {
                    didReceiveFullPage = true
                    json = try extractPlayInfo(from: data)
                    await recordStartupSchedulerMessage(
                        Self.piliPlusWebpageStreamDiagnosticMessage(
                            mode: "completedPage", receivedBytes: result.receivedByteCount,
                            expectedBytes: result.expectedByteCount,
                            elapsedMilliseconds: Double(result.elapsedMilliseconds)), bvid: bvid)
                } else { throw result.receivedByteCount == 0 ? BiliAPIError.emptyData : BiliAPIError.missingPayload }
            } catch {
                if didReceiveFullPage || Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                    throw error
                }
                let fallbackReason =
                    (error as? URLError).map { "network.\($0.code.rawValue)" }
                    ?? Self.startupWBIHealthFailureReason(for: error) ?? String(describing: type(of: error))
                let (data, response) = try await data(for: request, priority: URLSessionTask.highPriority)
                json = try extractPlayInfo(from: data)
                await recordStartupSchedulerMessage(
                    Self.piliPlusWebpageStreamDiagnosticMessage(
                        mode: "fullPageFallback", receivedBytes: data.count,
                        expectedBytes: response.expectedContentLength > 0 ? response.expectedContentLength : nil,
                        elapsedMilliseconds: PlayerMetricsLog.elapsedMilliseconds(since: streamStart),
                        fallbackReason: fallbackReason), bvid: bvid)
            }
        } else {
            json = try extractPlayInfo(from: try await data(for: request, priority: URLSessionTask.highPriority).0)
        }
        let response: BiliResponse<PlayURLData> = try await Self.decode(
            Data(json.utf8), priority: URLSessionTask.highPriority)
        return try requirePlayURLData(response, requirePlayablePayload: true)
    }
    func fetchAnonymousPlayURLMetadata(bvid: String, cid: Int, referer: String, query: [String: String],
        streamSource: PlaybackStreamSourcePreference) async throws -> PlayURLData {
        let response: BiliResponse<PlayURLData> = try await get(
            base: baseURL, path: BiliContentEndpoint.playURLPath, query: query, referer: referer,
            userAgent: userAgent(for: streamSource), cookieHeader: await anonymousCookieHeader(purpose: .playback),
            cachePolicy: .reloadIgnoringLocalCacheData)
        return try requirePlayURLData(response)
    }
    private static func extractWebPagePlayInfoJSON(from html: String) -> String? {
        for marker in ["window.__playinfo__=", "window.__playinfo__ =", "__playinfo__="] {
            if let range = html.range(of: marker), let json = extractBalancedJSONObject(from: html[range.upperBound...])
            { return json }
        }
        return nil
    }
    static func extractBalancedJSONObject(from source: Substring) -> String? {
        let utf8 = source.utf8
        guard let start = utf8.firstIndex(of: 0x7B) else { return nil }
        var depth = 0
        var inString = false
        var isEscaped = false
        var index = start
        while index < utf8.endIndex {
            let byte = utf8[index]
            if inString {
                if isEscaped {
                    isEscaped = false
                } else if byte == 0x5C {
                    isEscaped = true
                } else if byte == 0x22 {
                    inString = false
                }
            } else if byte == 0x22 {
                inString = true
            } else if byte == 0x7B {
                depth += 1
            } else if byte == 0x7D {
                depth -= 1
                if depth == 0 {
                    return String(decoding: utf8[start...index], as: UTF8.self)
                }
            }
            utf8.formIndex(after: &index)
        }
        return nil
    }
    func makePiliPlusWebpageHedge(bvid:String,page:Int?,delayNanoseconds:UInt64,
        requestedQuality:Int?=nil)->PiliPlusWebpageHedge {
        let delayMilliseconds=Double(delayNanoseconds)/1_000_000
        return SharedStartupPlayURLRace.makeHedge(delayNanoseconds:delayNanoseconds,requestedQuality:requestedQuality,
            request:{[self] in
                let snapshot=await requestSnapshot(purpose:.playback)
                let canonicalID=BiliVideoID.canonicalPlayableID(bvid)
                let raw=try await fetchWebPagePlayInfo(bvid:canonicalID,page:page,
                    referer:"https://www.bilibili.com/video/\(canonicalID)",cookieHeader:snapshot.cookieHeader)
                return await applyingConfiguredHistoryAccount(to:raw,playbackUserMID:snapshot.currentUserMID)
            },onEvent:{[self] event,scheduledAt in
                let elapsed=PlayerMetricsLog.elapsedMilliseconds(since:scheduledAt)
                var msg:String
                switch event{
                case .beforeStartCancelled:
                    msg=Self.piliPlusWebpageHedgeDiagnosticMessage(event:"webpageHedgeCancelled",delayMilliseconds:delayMilliseconds,
                        elapsedMilliseconds:elapsed,phase:"beforeStart")
                case .start:
                    msg=Self.piliPlusWebpageHedgeDiagnosticMessage(event:"webpageHedgeStart",delayMilliseconds:delayMilliseconds,elapsedMilliseconds:elapsed)
                case .ready(let state):
                    msg=Self.piliPlusWebpageHedgeDiagnosticMessage(event:"webpageHedgeReady",delayMilliseconds:delayMilliseconds,elapsedMilliseconds:elapsed)
                    if requestedQuality != nil{msg+=" q=\(state.selectedQuality.map(String.init) ?? "-") hasTarget=\(state.hasTarget ? 1:0)"}
                case .failed(let cancelled,let requestElapsed):
                    msg=Self.piliPlusWebpageHedgeDiagnosticMessage(event:cancelled ? "webpageHedgeCancelled":"webpageHedgeFailed",
                        delayMilliseconds:delayMilliseconds,elapsedMilliseconds:elapsed,phase:cancelled ? "inFlight":"request",
                        requestElapsedMilliseconds:requestElapsed)
                }
                await recordStartupSchedulerMessage(msg,bvid:bvid)
            })
    }
    func fetchPiliPlusStyleStartupFallbackPlayURL(bvid: String, cid: Int, page: Int?, requestedQuality: Int,
        webpageHedge: PiliPlusWebpageHedge? = nil, allowsWebpageFallback: Bool? = nil) async throws -> PlayURLData {
        // Without an authoritative page mapping, webpage HTML always returns P1's
        // __playinfo__, which would misplay and poison a multi-part target cid's cache.
        guard allowsWebpageFallback ?? (cid <= 0 || page != nil) else { throw BiliAPIError.emptyPlayURL }
        let hedge = webpageHedge ?? makePiliPlusWebpageHedge(bvid: bvid, page: page, delayNanoseconds: 0)
        await hedge.triggerImmediately()
        let webpageStart = hedge.scheduledAt
        let webpageTask = hedge.task
        defer { webpageTask.cancel() }
        do {
            let webpageData = try await Self.awaitSharedTask(webpageTask)
            await recordStartupSchedulerMessage(
                Self.piliPlusWebpageHedgeDiagnosticMessage(
                    event: "webpageHedgeWon", delayMilliseconds: Double(hedge.delayNanoseconds) / 1_000_000,
                    elapsedMilliseconds: PlayerMetricsLog.elapsedMilliseconds(since: webpageStart)), bvid: bvid)
            let elapsed = PlayerMetricsLog.elapsedMilliseconds(since: webpageStart)
            await recordStartupSchedulerMessage(
                Self.piliPlusStartupFallbackDiagnosticMessage(
                    result: "success", route: "webpage", requestedQuality: requestedQuality,
                    selectedQuality: Self.startupCandidateQuality(in: webpageData, requestedQuality: requestedQuality),
                    legacyResult: "skipped", legacyElapsedMilliseconds: nil, webpageElapsedMilliseconds: elapsed,
                    totalElapsedMilliseconds: elapsed), bvid: bvid)
            return webpageData
        } catch {
            guard !Task.isCancelled else { throw error }
            let elapsed = PlayerMetricsLog.elapsedMilliseconds(since: webpageStart)
            await recordStartupSchedulerMessage(
                Self.piliPlusStartupFallbackDiagnosticMessage(
                    result: "failure", route: "webpage", requestedQuality: requestedQuality, selectedQuality: nil,
                    legacyResult: "skipped", legacyElapsedMilliseconds: nil, webpageElapsedMilliseconds: elapsed,
                    totalElapsedMilliseconds: elapsed, webpageError: error), bvid: bvid)
            throw error
        }
    }
    nonisolated static func piliPlusWebpageHedgeDiagnosticMessage(
        event: String, delayMilliseconds: Double, elapsedMilliseconds: Double, phase: String? = nil,
        requestElapsedMilliseconds: Double? = nil) -> String {
        var parts = ["piliPlusWebpageHedge", "event=\(event)",
            "strategy=\(PiliPlusStylePlayURLSelectionExperiment.currentStrategyKey)",
            "delay=\(Int(delayMilliseconds.rounded()))ms", "elapsed=\(Int(elapsedMilliseconds.rounded()))ms"]
        if let phase { parts.append("phase=\(phase)") }
        if let requestElapsedMilliseconds { parts.append("request=\(Int(requestElapsedMilliseconds.rounded()))ms") }
        return parts.joined(separator: " ")
    }
    nonisolated static func piliPlusWebpageStreamDiagnosticMessage(
        mode: String, receivedBytes: Int, expectedBytes: Int64?, elapsedMilliseconds: Double,
        fallbackReason: String? = nil) -> String {
        var parts = ["piliPlusWebpageStream", "mode=\(mode)",
            "strategy=\(PiliPlusStylePlayURLSelectionExperiment.currentStrategyKey)", "received=\(receivedBytes)",
            "expected=\(expectedBytes.map(String.init) ?? "-")", "elapsed=\(Int(elapsedMilliseconds.rounded()))ms"]
        if let expectedBytes, expectedBytes > Int64(receivedBytes) {
            parts.append("saved=\(expectedBytes - Int64(receivedBytes))")
        }
        if let fallbackReason { parts.append("fallbackReason=\(fallbackReason)") }
        return parts.joined(separator: " ")
    }
}
