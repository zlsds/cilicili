import AVFoundation
import Combine
import CryptoKit
import ImageIO
import OSLog
import SwiftUI
import UIKit
import os

enum VideoPreloadMediaWarmupMode: Sendable {
    case full, routePlanOnly
    nonisolated var isRoutePlanOnly: Bool { self == .routePlanOnly }
}

enum VideoStartupPackageWarmupWaitResult: String, Sendable {
    case ready, timeout, missing, deferred
}

nonisolated enum StartupMediaWarmupGatePolicy {
    static var hasLibmpv: Bool {
        #if canImport(Libmpv)
            true
        #else
            false
        #endif
    }
    static func shouldSkipLocalHLSWarmup(
        enginePreference: PlaybackEnginePreference,
        hasLibmpv: Bool = Self.hasLibmpv,
        isAirPlayRouteActive: Bool,
        isHDRorDolby: Bool,
        isLiveStream: Bool = false,
        isAudioOnly: Bool = false,
        requiresLocalHLS: Bool = false
    ) -> Bool {
        guard hasLibmpv, enginePreference == .mpv else { return false }
        guard !requiresLocalHLS, !isAirPlayRouteActive, !isHDRorDolby, !isLiveStream, !isAudioOnly else {
            return false
        }
        return true
    }
}

/// Opaque receipt for one exact existing cache entry and its validated scope.
nonisolated struct StartupPlayURLCacheReceipt: Hashable, Sendable {
    fileprivate let stamp: SharedPlaybackCacheReceipt<PlaybackRequestIdentity<VideoPreloadCenter.ScopeToken>>
    var scope: VideoPreloadCenter.ScopeToken { stamp.key.scope }
    func isReusable(at now: Date) -> Bool {
        PlayURLMediaExpiration.isReusable(expirationDate: stamp.expiresAt, now: now)
    }
    let exactVerifiedFallback: Bool
    let entryIdentity, lookupIdentity: StartupPlayURLLookupIdentity
}
nonisolated struct StartupOwnedPlayURL:Sendable {
    let data:PlayURLData
    let receipt:StartupPlayURLCacheReceipt
    let warmProvenance:StartupTapWarmProvenance?
    var publishedAt:CFTimeInterval?=nil
}
nonisolated struct StartupPlayURLCacheLookup: Sendable {
    let pendingOrCached: PlayURLData?
    let playable: PlayURLData?
    let stored: PlayURLData?
    var pendingDisposition: String = "unknown"
    var warmProvenance: StartupTapWarmProvenance? = nil
    var pendingReceipt:StartupPlayURLCacheReceipt?=nil
    var playableReceipt:StartupPlayURLCacheReceipt?=nil
    var storedReceipt:StartupPlayURLCacheReceipt?=nil
    var pendingJoinBeginAt: Double? = nil
    var pendingJoinEndAt: Double? = nil
    var pendingPublishedAt: Double? = nil
    var playablePublishedAt: Double? = nil
    var storedPublishedAt: Double? = nil
}

nonisolated enum PlaybackAccountScopeIdentity {
    static func make(
        guestModeEnabled: Bool,
        playbackCredentialVersion: Int,
        playbackAccountCredentialVersion: Int,
        accountConfigurationVersion: Int,
        multiAccountEnabled: Bool
    ) -> String {
        "\(guestModeEnabled ? "guest" : "acct")-\(playbackCredentialVersion)-\(playbackAccountCredentialVersion)-\(accountConfigurationVersion)-\(multiAccountEnabled ? 1 : 0)"
    }

    static func currentRequestKey(libraryStore:LibraryStore,sessionStore:SessionStore)->String {
        let settings=libraryStore.threadSafeRequestSettings()
        return sessionStore.threadSafePlaybackAccountScopeKey(multiAccountEnabled:settings.multiAccountEnabled,
            guestModeEnabled:settings.guestModeEnabled)
    }
    @MainActor
    static func make(libraryStore: LibraryStore, sessionStore: SessionStore) -> String {
        make(
            guestModeEnabled: libraryStore.guestModeEnabled,
            playbackCredentialVersion: sessionStore.playbackCredentialVersion,
            playbackAccountCredentialVersion: sessionStore.playbackAccountCredentialVersion,
            accountConfigurationVersion: sessionStore.accountConfigurationVersion,
            multiAccountEnabled: libraryStore.multiAccountEnabled)
    }
}

actor VideoPreloadCenter {
    static let shared = VideoPreloadCenter()
    private let maxConcurrentPreloads = 4
    private let cachedPlayURLTTL: TimeInterval = 12 * 60
    private let stalePlayablePlayURLTTL: TimeInterval = 20 * 60
    private let maxCachedPlayURLCount = 64
    private let cachedDetailTTL: TimeInterval = 240
    private let maxCachedDetailCount = 64
    private let relatedTraceTTL: TimeInterval = 20 * 60
    private let maxRelatedTraceCount = 32
    private let mediaWarmupTTL: TimeInterval = 180
    private let maxMediaWarmupCount = 64
    private var defaultPreferredQuality, defaultTargetPreferredQuality: Int?
    private typealias RequestKey = PlaybackRequestIdentity<ScopeToken>
    private typealias StartupBroker = SharedStartupRequestBroker<RequestKey, PlayURLData?, CachedPlayURLPayload, Never, PendingMediaWarmupRequest>
    private var startupBroker = StartupBroker()
    private var detailBroker = SharedStartupRequestBroker<String, VideoItem, VideoItem, Error, Void>()
    private let relatedBroker = SharedRelatedVideoBroker<VideoItem>(identity: { $0.bvid })
    private typealias WarmupKey = PlaybackWarmupIdentity<ScopeToken>
    private var mediaWarmupBroker = SharedStartupRequestBroker<WarmupKey, Void, Void, Never, MediaWarmupRecord>()
    private var cloudHistoryBroker = SharedCloudHistoryReadBroker()
    nonisolated struct ScopeToken: Hashable, Sendable {
        let accountScope: String
        let scopeGeneration, networkEpoch: UInt64
        let cdnKey, codecKey: String
        let streamSource:PlaybackStreamSourcePreference
        let prefersBackupAudioURL: Bool
        let excludeBiliMCDN: Bool
        let networkProtocolKey: String
        let networkClass: String
        let requiresHardwareDecode, usesCellularCompatibility: Bool
    }
    private let networkEpochProvider: @Sendable () -> UInt64
    private let excludeMCDNProvider: @Sendable () -> Bool
    private var scopeGeneration: UInt64 = 0
    private var accountScope: String?
    private var networkEpoch: UInt64
    private var cdnKey = PlaybackCDNPreference.automatic.cacheKey
    private var codecKey = VideoCodecPreference.stored().rawValue
    private var streamSource=PlaybackStreamSourcePreference.stored()
    private var audioPolicy = PlaybackAudioURLPolicy.stored()
    private var excludeMCDN: Bool
    private var protocolKey = PlaybackCDNRouteHealthScope.current().protocolFamily
    private var speculativeCandidate: (bvid: String, intent: PlaybackEntryIntent, startedAt: Date, owner: UUID?)?
    private var speculationPressureUntil: Date?
    private var detailCache: [String: CachedVideoDetail] = [:]
    private var relatedEarlyPlayURLPrefetchTraces: [String: RelatedPlaybackEarlyPlayURLPrefetchTrace] = [:]
    private var relatedStartupPackageWarmupTraces: [String: RelatedPlaybackStartupPackageWarmupTrace] = [:]
    #if DEBUG
        private var relatedRowPlayURLPrefetchAttempts: [String: RelatedRowPlayURLPrefetchAttempt] = [:]
        private var relatedRowPlayURLPrefetchAttemptOrder: [String] = []
    #endif
    private var mediaWarmupCache: [WarmupKey: Date] = [:]
    private var focusedPlaybackBVID: String?
    private var focusedPlaybackUntil: Date?
    private var latestPlaybackPriorityUptime: TimeInterval = -1
    private var defaultCDNPreference: PlaybackCDNPreference = .automatic
    init(excludeMCDNProvider: @escaping @Sendable () -> Bool = { SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN() },
        networkEpochProvider: @escaping @Sendable () -> UInt64 = { NetworkPathSnapshot.shared.networkGeneration }) {
        self.excludeMCDNProvider = excludeMCDNProvider
        self.networkEpochProvider = networkEpochProvider
        excludeMCDN = excludeMCDNProvider()
        networkEpoch = networkEpochProvider()
    }

    // Bind the account before starting the request. Completions only compare their captured token.
    @discardableResult
    func currentScopeToken(accountScope: String? = nil, cdnPreference: PlaybackCDNPreference? = nil) -> ScopeToken {
        let epoch = networkEpochProvider()
        if let cdnPreference { defaultCDNPreference = cdnPreference }
        let cdn = defaultCDNPreference.cacheKey
        let codec = VideoCodecPreference.stored().rawValue
        let audio = PlaybackAudioURLPolicy.stored()
        let exclusion = excludeMCDNProvider()
        let selectedSource=PlaybackStreamSourcePreference.stored()
        let selectedProtocol = PlaybackCDNRouteHealthScope.current().protocolFamily
        var accountChanged = false
        if let requestedAccount = accountScope {
            if let boundAccount = self.accountScope {
                if requestedAccount != boundAccount {
                    self.accountScope = requestedAccount
                    accountChanged = true
                }
            } else {
                // Bind initial unbound state without wiping preloads captured for the same launch scope.
                self.accountScope = requestedAccount
            }
        }
        if accountChanged || epoch != networkEpoch || cdn != cdnKey || codec != codecKey || audio != audioPolicy || exclusion != excludeMCDN || selectedProtocol != protocolKey || selectedSource != streamSource {
            networkEpoch = epoch
            cdnKey = cdn
            codecKey = codec
            audioPolicy = audio
            excludeMCDN = exclusion
            protocolKey = selectedProtocol
            streamSource=selectedSource
            clearPlayURLCache(clearsDetails: accountChanged)
        }
        return boundScopeToken()
    }
    private func boundScopeToken() -> ScopeToken {
        ScopeToken(accountScope: self.accountScope ?? "", scopeGeneration: scopeGeneration,
            networkEpoch: networkEpoch, cdnKey: cdnKey, codecKey: codecKey, streamSource:streamSource,prefersBackupAudioURL: audioPolicy,
            excludeBiliMCDN: excludeMCDN, networkProtocolKey: protocolKey, networkClass: PlaybackEnvironment.current.networkClass.rawValue,
            requiresHardwareDecode: PlaybackHardwareDecodePolicy.stored(),
            usesCellularCompatibility: CellularBiliTrafficCompatibility.currentState.isCellularNetwork)
    }
    @discardableResult
    func bindAuthoritativeAccountScope(_ accountScope: String, onlyIfUnbound: Bool = false) -> ScopeToken {
        if onlyIfUnbound, self.accountScope != nil {
            return currentScopeToken()
        }
        return currentScopeToken(accountScope: accountScope)
    }
    // Foreground detail work is a consumer of an authoritative account/CDN
    // binding, not an authority to rebind it after a different navigation wins.
    func foregroundScopeSnapshot(accountScope expected: String, cdnPreference: PlaybackCDNPreference) -> ScopeToken {
        if accountScope == nil {
            return currentScopeToken(accountScope: expected, cdnPreference: cdnPreference)
        }
        return currentScopeToken()
    }
    func updateOwnedPlaybackPreferences(preferredQuality: Int?, targetPreferredQuality: Int?,
        scopeToken: ScopeToken) {
        guard validatedScope(scopeToken) != nil else { return }
        defaultPreferredQuality = Self.effectiveStartupQuality(preferredQuality)
        defaultTargetPreferredQuality = targetPreferredQuality ?? preferredQuality
    }
    private func admissionScope(
        for expectedAccountScope: String?, cdnPreference: PlaybackCDNPreference? = nil
    ) -> ScopeToken? {
        if let expectedAccountScope {
            if let boundAccount = self.accountScope {
                guard expectedAccountScope == boundAccount else { return nil }
            } else {
                self.accountScope = expectedAccountScope
            }
        }
        return currentScopeToken(cdnPreference: cdnPreference)
    }
    func resetForAccountChange(accountScope: String) {
        self.accountScope = accountScope
        clearPlayURLCache(clearsDetails: true)
    }
    private func validatedScope(_ captured: ScopeToken?) -> ScopeToken? {
        guard !Task.isCancelled else { return nil }
        let current = currentScopeToken()
        return captured == nil || captured == current ? current : nil
    }
    func updatePlaybackPreferences(preferredQuality: Int?, targetPreferredQuality: Int? = nil,
        cdnPreference: PlaybackCDNPreference = .automatic, expectedAccountScope: String? = nil) {
        guard admissionScope(for: expectedAccountScope, cdnPreference: cdnPreference) != nil else { return }
        defaultPreferredQuality = Self.effectiveStartupQuality(preferredQuality)
        defaultTargetPreferredQuality = targetPreferredQuality ?? preferredQuality
    }

    func updatePreferencesAndPrioritizePlayback(
        for video: VideoItem,
        preferredQuality: Int?,
        targetPreferredQuality: Int? = nil,
        cdnPreference: PlaybackCDNPreference = .automatic,
        expectedAccountScope: String,
        rootDemandLease: RootPlaybackDemandFence.Lease
    ) {
        rootDemandLease.performIfCurrent {
            guard rootDemandLease.issuedUptime >= latestPlaybackPriorityUptime,
                  admissionScope(for: expectedAccountScope, cdnPreference: cdnPreference) != nil else { return }
            defaultPreferredQuality = Self.effectiveStartupQuality(preferredQuality)
            defaultTargetPreferredQuality = targetPreferredQuality ?? preferredQuality
            prioritizePlayback(for: video, expectedAccountScope: expectedAccountScope,
                rootDemandLease: rootDemandLease, requestedAt: rootDemandLease.issuedUptime)
        }
    }

    func admitRootPlaybackDemand(_ video: VideoItem, api: BiliAPIClient, preferredQuality: Int?,
        cdnPreference: PlaybackCDNPreference, historyRequest: CloudHistoryReadRequest?,
        accountScope: String, lease: RootPlaybackDemandFence.Lease, source: String = "manual") {
        guard !MacReferencePlaybackMode.isEnabled else{return}
        let intent = PlaybackEntryIntent.confirmedDemand
        lease.performIfCurrent {
            let authorityFirst=SharedColdForegroundDemandAdmission.allows(bvid:video.bvid,
                seedCID:video.cid ?? video.pages?.first?.cid,selectedCID:video.historyCID,isPGC:video.isPGCEpisode)
            // A stale click must not bind the center or admit work for a new account,
            // even before the asynchronous actor-scope reset reaches this center.
            if authorityFirst,PlaybackAccountScopeIdentity.currentRequestKey(libraryStore:api.libraryStore,
                sessionStore:api.sessionStore) != accountScope{return}
            guard lease.issuedUptime >= latestPlaybackPriorityUptime,
                  admissionScope(for: accountScope, cdnPreference: cdnPreference) != nil else { return }
            updatePlaybackPreferences(preferredQuality: preferredQuality, cdnPreference: cdnPreference,
                expectedAccountScope: accountScope)
            prioritizePlayback(for: video, expectedAccountScope: accountScope, rootDemandLease: lease, requestedAt: lease.issuedUptime)
            if let historyRequest, let aid = video.aid, aid > 0 {
                prefetchCloudHistoryProgress(aid: aid, request: historyRequest, api: api)
            }
            if authorityFirst,api.matchingAuthoritativeDemandCredentialVersion() != nil {
                // The click is demand, not a new speculative PlayURL. Start or
                // join the existing scoped detail owner only, while navigation
                // proceeds. VideoDetailViewModel owns the subsequent PlayURL.
                // A pre-click prediction may still complete and publish normally.
                if let cached=cachedDetail(for:video.bvid) {
                    promoteStartupWarmupIfPossible(for:cached,rootDemandLease:lease,requestedAt:lease.issuedUptime)
                } else if detailBroker.pending(for:video.bvid) != nil {
                    detailBroker.promote(video.bvid)
                } else {
                    _=startDetailRequest(for:video.bvid,api:api,priority:intent.priority,
                        expectedForegroundAccount:accountScope)
                }
                return
            }
            preloadPlayInfo(video, api: api, preferredQuality: preferredQuality, cdnPreference: cdnPreference,
                priority: intent.priority, warmsMedia: intent.warmsMedia, mediaWarmupMode: .full, mediaWarmupDelay: 0,
                preloadSource: source, expectedAccountScope: accountScope, rootDemandLease: lease)
        }
    }

    // A visible/pressed card is speculative until navigation is committed. It may
    // share metadata and PlayURL work, but cannot promote a player, fetch media,
    // or cancel the demand owner's work. One ordinary candidate at a time.
    @discardableResult func preloadSpeculativeStartup(_ video: VideoItem, api: BiliAPIClient,
        preferredQuality: Int?, cdnPreference: PlaybackCDNPreference,
        intent: PlaybackEntryIntent, expectedAccountScope: String?, source: String, relatedPrefetchID: String? = nil,
        speculationOwner: UUID? = nil, sequential:Bool=false, admissionID:UUID?=nil) async -> StartupSpeculativeAdmission {
        func report(_ outcome: StartupSpeculativeAdmission, _ reason:String) -> StartupSpeculativeAdmission {
            PlayerMetricsLog.logger.info("preloadCandidateV1 phase=\(outcome.rawValue,privacy:.public) reason=\(reason,privacy:.public) bvid=\(video.bvid,privacy:.public) source=\(source,privacy:.public) ticket=\(admissionID?.uuidString ?? "-",privacy:.public)")
            return outcome
        }
        guard !MacReferencePlaybackMode.isEnabled else{return report(.declined,"macReferenceColdBackend")}
        guard intent.isSpeculative, !Task.isCancelled, !video.bvid.isEmpty,
              !video.bvid.hasPrefix("av"), !video.isPGCEpisode else { return report(.declined,"invalidIntentOrIdentity") }
        let live = await MainActor.run {
            (PlaybackAccountScopeIdentity.make(libraryStore: api.libraryStore, sessionStore: api.sessionStore),
                api.libraryStore.effectivePlaybackCDNPreference.cacheKey, UIApplication.shared.applicationState == .active,
                api.libraryStore.effectivePreferredVideoQuality)
        }
        guard !Task.isCancelled, live.2, live.0 == expectedAccountScope, live.1 == cdnPreference.cacheKey,
            (!source.hasPrefix("dailyPicks") || live.3 == preferredQuality),
            let scope = admissionScope(for: expectedAccountScope, cdnPreference: cdnPreference)
        else { return report(.declined,"scopeOrAppInactive") }
        let environment = PlaybackEnvironment.current
        let now = Date()
        guard StartupSpeculationPolicy.allowsMetadata(
            wifi: environment.networkClass == .wifi, lowPower: environment.isLowPowerModeEnabled,
            thermal: environment.isThermallyConstrained,
            focusedOther: !shouldAllowPreload(bvid: video.bvid, priority: .utility),
            pressureUntil: speculationPressureUntil,
            lowDataMode: environment.isLowDataModeEnabled,
            now: now) else { return report(.declined,"environmentOrPlayback") }
        if let existing = speculativeCandidate, existing.bvid != video.bvid {
            // A passive successor cannot evict an in-flight ordinary package.
            // Press demand and confirmed demand keep their pre-existing priority.
            if (sequential || intent == .visibleCandidate),
                startupBroker.pendingKeys.contains(where:{$0.bvid==existing.bvid}) || detailBroker.pending(for:existing.bvid) != nil {
                return report(.declined,"sequentialBusy")
            }
            guard StartupSpeculationPolicy.mayReplace(currentIsPressed: existing.intent.isPressed,
                nextIsPressed: intent.isPressed, currentAge: now.timeIntervalSince(existing.startedAt)) else { return report(.declined,"pressedHold") }
            cancelOrdinarySpeculation(for: existing.bvid)
        }
        if speculativeCandidate?.bvid != video.bvid || (intent.isPressed && speculativeCandidate?.intent.isPressed != true) {
            speculativeCandidate = (video.bvid, intent, now, speculationOwner)
        } else if let existing = speculativeCandidate {
            // The same candidate has a new visible owner; retain its in-flight fetch.
            speculativeCandidate = (existing.bvid, existing.intent, existing.startedAt, speculationOwner)
        }
        // The actor observes actual broker owner admission in the same turn.
        // Mere selection, duplicate join or an environment decline cannot spend
        // the visible-page admission budget.
        func pendingOwners() -> Set<UUID> {
            var owners=Set(startupBroker.pendingKeys.filter{$0.bvid==video.bvid && $0.scope==scope}
                .compactMap{startupBroker.pending(for:$0)?.ownerID})
            if let owner=detailBroker.pending(for:video.bvid)?.ownerID{owners.insert(owner)}
            return owners
        }
        let before=pendingOwners()
        // Known CID: PlayURL and metadata can proceed together. Unknown CID:
        // existing detail owner resolves it once, then starts the same PlayURL path.
        preloadPlayInfo(video, api: api, preferredQuality: preferredQuality, cdnPreference: cdnPreference,
            priority: intent.priority, warmsMedia: intent.warmsMedia, mediaWarmupMode: .routePlanOnly,
            relatedPrefetchID: relatedPrefetchID, preloadSource: source, expectedAccountScope: expectedAccountScope,
            retentionClass:.unopenedPrediction)
        if video.cid != nil, validatedScope(scope) != nil, speculativeCandidate?.bvid==video.bvid,
            shouldAllowPreload(bvid:video.bvid,priority:.utility),cachedDetail(for:video.bvid)==nil,
            detailBroker.pending(for:video.bvid)==nil {
            // Install the existing detail owner synchronously so this admission
            // includes the actual metadata request, not a speculative Task shell.
            _=startDetailRequest(for:video.bvid,api:api,priority:.utility)
        }
        let after=pendingOwners()
        if !after.subtracting(before).isEmpty{return report(.admitted,"newOwner")}
        if !after.isEmpty{return report(.joined,"pendingOwner")}
        if let cid=video.cid ?? cachedDetail(for:video.bvid)?.cid,
            cachedPlayURL(for:video.bvid,cid:cid,page:nil,preferredQuality:Self.effectiveStartupQuality(preferredQuality),scopeToken:scope) != nil,
            !cachedPlayURLMissingPreferredQuality(for:video.bvid,cid:cid,page:nil,preferredQuality:Self.effectiveStartupQuality(preferredQuality)){
            return report(.ready,"reusable")
        }
        return report(.declined,"noReusableOrPendingOwner")
    }
    /// Wait for this speculative owner to actually publish its cached metadata
    /// and PlayURL. Unknown-CID detail may submit the single PlayURL task before
    /// completing. No polling, media warmup, or second network request here.
    func awaitVisibleSpeculationReady(_ video:VideoItem,owner:UUID,expectedAccountScope:String,
        preferredQuality:Int?,cdnPreference:PlaybackCDNPreference) async->Bool {
        let scope=currentScopeToken(),source=PlaybackStreamSourcePreference.stored()
        guard let beganAt=speculativeCandidate?.startedAt else{return false}
        func owns()->Bool{
            !Task.isCancelled && validatedScope(scope) != nil && scope.accountScope==expectedAccountScope
                && scope.cdnKey==cdnPreference.cacheKey && speculativeCandidate?.bvid==video.bvid
                && speculativeCandidate?.owner==owner && speculativeCandidate?.startedAt==beganAt
                && PlaybackStreamSourcePreference.stored()==source && shouldAllowPreload(bvid:video.bvid,priority:.utility)
        }
        guard owns() else{return false}
        if let detail=detailBroker.pending(for:video.bvid){
            guard !detail.demand else{return false}
            _=try? await detail.task.value
        }
        guard owns(),let cid=video.cid ?? cachedDetail(for:video.bvid)?.cid ?? cachedDetail(for:video.bvid)?.pages?.first?.cid else{return false}
        let quality=Self.effectiveStartupQuality(preferredQuality)
        let key=requestKey(bvid:video.bvid,cid:cid,page:nil,preferredQuality:quality,scope:scope)
        if let pending=startupBroker.pending(for:key){
            guard !pending.demand else{return false}
            _=await pending.task.value
        }
        guard owns(),!startupBroker.pendingKeys.contains(where:{$0.bvid==video.bvid}),
            detailBroker.pending(for:video.bvid)==nil,
            let ready=cachedPlayURL(for:video.bvid,cid:cid,page:nil,preferredQuality:quality,scopeToken:scope),
            ready.hasPlayableStreamPayload,
            !cachedPlayURLMissingPreferredQuality(for:video.bvid,cid:cid,page:nil,preferredQuality:quality) else{return false}
        return true
    }
    func cancelOrdinarySpeculation(ownedBy owner: UUID, preserving bvid: String? = nil) {
        guard let candidate = speculativeCandidate,
            DailyPicksPreloadLifecycle.ownsCancellableCandidate(candidateOwner: candidate.owner,
                requestedOwner: owner, candidateBVID: candidate.bvid, preserving: bvid) else { return }
        cancelOrdinarySpeculation(for: candidate.bvid, owner: owner)
    }
    func cancelOrdinarySpeculation(for bvid: String, owner: UUID? = nil) {
        guard let candidate = speculativeCandidate, candidate.bvid == bvid,
            DailyPicksPreloadLifecycle.mayCancel(candidateOwner: candidate.owner, requestedOwner: owner) else { return }
        speculativeCandidate = nil
        for key in startupBroker.pendingKeys where key.bvid == bvid && startupBroker.pending(for: key)?.demand != true {
            startupBroker.cancel(key)
        }
        if detailBroker.pending(for: bvid)?.demand != true { detailBroker.cancel(bvid) }
    }
    private func clearScopedDetails() {
        detailBroker.cancelAllPending()
        detailCache.removeAll()
        speculativeCandidate = nil
    }

    func cachedPlayURLMissingPreferredQuality(for bvid: String, cid: Int, page: Int?, preferredQuality: Int?) -> Bool {
        guard let preferredQuality,
            let owned = ownedCachedPlayURL(for: bvid, cid: cid, page: page, preferredQuality: preferredQuality,
                scopeToken: nil, playableOnly: false)
        else { return false }
        if owned.receipt.exactVerifiedFallback,
           let proof = owned.data.verifiedStartupFallback,
           proof.requiresHardwareDecode == PlaybackHardwareDecodePolicy.stored(),
           proof.prefersBackupAudioURL == PlaybackAudioURLPolicy.stored() {
            return false
        }
        let playableVariants = owned.data.playVariants.filter(\.isPlayable)
        return !playableVariants.isEmpty
            && !playableVariants.contains { $0.satisfiesPreferredQuality(preferredQuality) }
    }
    func preloadPlayInfo(_ video: VideoItem, api: BiliAPIClient, preferredQuality: Int?,
        targetPreferredQuality: Int? = nil, cdnPreference: PlaybackCDNPreference = .automatic,
        priority: TaskPriority = .utility, warmsMedia: Bool = false,
        mediaWarmupMode: VideoPreloadMediaWarmupMode = .full, mediaWarmupDelay: TimeInterval = 0,
        relatedPrefetchID: String? = nil, preloadSource: String = "other",
        expectedAccountScope: String? = nil, rootDemandLease: RootPlaybackDemandFence.Lease? = nil,
        retentionClass:StartupReadyRetentionClass = .other) {
        guard !MacReferencePlaybackMode.isEnabled,!Task.isCancelled else { return }
        guard admissionScope(for: expectedAccountScope, cdnPreference: cdnPreference) != nil else {
            PlayerMetricsLog.logger.info(
                "playInfoPreloadSkipped reason=staleAccountScope source=\(preloadSource, privacy: .public) bvid=\(video.bvid, privacy: .public)"
            )
            return
        }
        guard warmsMedia || !PlaybackEnvironment.current.shouldPreferConservativePlayback || priority == .userInitiated
        else {
            #if DEBUG
                if let relatedPrefetchID {
                    recordRelatedRowPrefetchEvent(id: relatedPrefetchID, bvid: video.bvid, cid: video.cid,
                        preferredQuality: preferredQuality, state: "skipped", reason: "conservativeNetwork")
                    let timestamp = CACurrentMediaTime()
                    Task { @MainActor in
                        PlayerMetricsLog.updateRelatedCandidateTrace(
                            traceID: relatedPrefetchID, event: "prefetchNotScheduled", state: "notScheduled",
                            fields: ["preloadSource": preloadSource, "reason": "conservativeNetwork"], at: timestamp)
                    }
                }
            #endif
            PlayerMetricsLog.logger.info(
                "playInfoPreloadSkipped reason=conservative bvid=\(video.bvid, privacy: .public) preferred=\(preferredQuality ?? 0, privacy: .public)"
            )
            return
        }
        let effectivePreferredQuality = Self.effectiveStartupQuality(preferredQuality)
        let effectiveTargetPreferredQuality =
            targetPreferredQuality ?? preferredQuality ?? defaultTargetPreferredQuality ?? defaultPreferredQuality
        defaultPreferredQuality = effectivePreferredQuality
        defaultTargetPreferredQuality = effectiveTargetPreferredQuality
        guard let cid = video.cid else {
            #if DEBUG
                if let relatedPrefetchID {
                    recordRelatedRowPrefetchEvent(id: relatedPrefetchID, bvid: video.bvid, cid: nil,
                        preferredQuality: effectivePreferredQuality, state: "awaitingCID")
                }
            #endif
            PlayerMetricsLog.logger.info(
                "playInfoPreloadDetailStart bvid=\(video.bvid, privacy: .public) preferred=\(effectivePreferredQuality ?? 0, privacy: .public) priority=\(String(describing: priority), privacy: .public)"
            )
            preloadDetailAndPlayback(video, api: api, preferredQuality: effectivePreferredQuality,
                targetPreferredQuality: effectiveTargetPreferredQuality, cdnPreference: cdnPreference,
                warmsMedia: warmsMedia, mediaWarmupMode: mediaWarmupMode, mediaWarmupDelay: mediaWarmupDelay,
                priority: priority, preloadSource: preloadSource, expectedAccountScope: expectedAccountScope,
                rootDemandLease: rootDemandLease,retentionClass:retentionClass)
            return
        }
        preloadPlayURL(bvid: video.bvid, cid: cid, page: nil, preferredQuality: effectivePreferredQuality,
            targetPreferredQuality: effectiveTargetPreferredQuality, cdnPreference: cdnPreference, api: api,
            warmsMedia: warmsMedia, mediaWarmupMode: mediaWarmupMode, mediaWarmupDelay: mediaWarmupDelay,
            priority: priority, relatedPrefetchID: relatedPrefetchID, preloadSource: preloadSource,
            expectedAccountScope: expectedAccountScope,retentionClass:retentionClass)
    }
    func preloadPlayInfo(bvid: String, cid: Int, page: Int?, api: BiliAPIClient, preferredQuality: Int?,
        targetPreferredQuality: Int? = nil, cdnPreference: PlaybackCDNPreference = .automatic,
        priority: TaskPriority = .utility, preloadSource: String = "other",
        expectedAccountScope: String? = nil) {
        preloadPlayURL(bvid: bvid, cid: cid, page: page, preferredQuality: preferredQuality,
            targetPreferredQuality: targetPreferredQuality, cdnPreference: cdnPreference, api: api, warmsMedia: false,
            mediaWarmupMode: .routePlanOnly, mediaWarmupDelay: 0, priority: priority, preloadSource: preloadSource,
            expectedAccountScope: expectedAccountScope)
    }
    func preloadRelatedPlayURLAfterFirstFrame(_ video: VideoItem, api: BiliAPIClient, preferredQuality: Int?,
        targetPreferredQuality: Int? = nil, cdnPreference: PlaybackCDNPreference = .automatic,
        relatedPrefetchID: String? = nil) -> RelatedPlaybackEarlyPlayURLPrefetchDisposition? {
        guard !MacReferencePlaybackMode.isEnabled,!Task.isCancelled, !video.bvid.isEmpty, let cid = video.cid else { return nil }
        currentScopeToken(cdnPreference: cdnPreference)
        let effectivePreferredQuality = Self.effectiveStartupQuality(preferredQuality ?? defaultPreferredQuality)
        let effectiveTargetPreferredQuality =
            targetPreferredQuality ?? defaultTargetPreferredQuality ?? preferredQuality ?? defaultPreferredQuality
        let key = requestKey(bvid: video.bvid, cid: cid, page: nil, preferredQuality: effectivePreferredQuality)
        let missesPreferred = cachedPlayURLMissingPreferredQuality(
            for: video.bvid, cid: cid, page: nil, preferredQuality: effectivePreferredQuality)
        let disposition: RelatedPlaybackEarlyPlayURLPrefetchDisposition =
            (cachedPlayURL(for: video.bvid, cid: cid, page: nil, preferredQuality: effectivePreferredQuality) != nil
                && !missesPreferred) ? .cacheHit : (startupBroker.pending(for: key) != nil ? .joined : .started)
        trimRelatedEarlyPlayURLPrefetchTraces()
        relatedEarlyPlayURLPrefetchTraces[video.bvid] = RelatedPlaybackEarlyPlayURLPrefetchTrace(
            disposition: disposition, startedAt: Date())
        preloadPlayURL(bvid: video.bvid, cid: cid, page: nil, preferredQuality: effectivePreferredQuality,
            targetPreferredQuality: effectiveTargetPreferredQuality, cdnPreference: cdnPreference, api: api,
            warmsMedia: false, mediaWarmupMode: .routePlanOnly, mediaWarmupDelay: 0, priority: .userInitiated,
            relatedPrefetchID: relatedPrefetchID, preloadSource: "relatedStartup")
        return disposition
    }
    func takeRelatedEarlyPlayURLPrefetchTrace(for bvid: String) -> RelatedPlaybackEarlyPlayURLPrefetchTrace? {
        trimRelatedEarlyPlayURLPrefetchTraces()
        return relatedEarlyPlayURLPrefetchTraces.removeValue(forKey: bvid)
    }
    func preloadRelatedStartupPackageAfterFirstFrame(
        _ video: VideoItem, preferredQuality: Int?, targetPreferredQuality: Int? = nil,
        cdnPreference: PlaybackCDNPreference = .automatic) async -> RelatedPlaybackStartupPackageWarmupDisposition {
        guard !MacReferencePlaybackMode.isEnabled,!Task.isCancelled, !video.bvid.isEmpty, let cid = video.cid else { return .missingPlayURL }
        currentScopeToken(cdnPreference: cdnPreference)
        let effectivePreferredQuality = Self.effectiveStartupQuality(preferredQuality ?? defaultPreferredQuality)
        let effectiveTargetPreferredQuality =
            targetPreferredQuality ?? defaultTargetPreferredQuality ?? preferredQuality ?? defaultPreferredQuality
        let missesPreferred = cachedPlayURLMissingPreferredQuality(
            for: video.bvid, cid: cid, page: nil, preferredQuality: effectivePreferredQuality)
        let playURLKey = requestKey(bvid: video.bvid, cid: cid, page: nil, preferredQuality: effectivePreferredQuality)
        let data = cachedPlayURL(for: video.bvid, cid: cid, page: nil, preferredQuality: effectivePreferredQuality)
        if data == nil || missesPreferred {
            guard let pendingTask = startupBroker.pending(for: playURLKey)?.task else { return .missingPlayURL }
            startupBroker.setContext(.init(targetPreferredQuality: effectiveTargetPreferredQuality, cdnPreference: cdnPreference,
                mediaWarmupMode: .full, mediaWarmupDelay: 0), for: playURLKey)
            let disposition = RelatedPlaybackStartupPackageWarmupDisposition.joined
            trimRelatedStartupPackageWarmupTraces()
            relatedStartupPackageWarmupTraces[video.bvid] = RelatedPlaybackStartupPackageWarmupTrace(
                disposition: disposition, startedAt: Date())
            observePromotedRelatedStartupPackageWarmup(pendingTask, targetBVID: video.bvid, cid: cid,
                preferredQuality: effectivePreferredQuality, targetPreferredQuality: effectiveTargetPreferredQuality,
                cdnPreference: cdnPreference, disposition: disposition)
            return disposition
        }
        guard let data, let source = Self.startupMediaSource(data, preferredQuality: effectivePreferredQuality,
            cdnPreference: cdnPreference) else { return .missingPlayURL }
        let warmupKey = startupWarmupKey(
            bvid: video.bvid, cid: cid, page: nil, preferredQuality: effectivePreferredQuality,
            targetPreferredQuality: effectiveTargetPreferredQuality, cdnPreference: cdnPreference, routePlanOnly: false, source: source.identity)
        trimExpiredMediaWarmups()
        let disposition: RelatedPlaybackStartupPackageWarmupDisposition
        let warmupTask: Task<Void, Never>?
        if mediaWarmupCache[warmupKey] != nil {
            disposition = .cacheHit
            warmupTask = nil
        } else if let existingTask = mediaWarmupBroker.pending(for: warmupKey)?.task {
            disposition = .joined
            warmupTask = existingTask
        } else if shouldSkipStartupPackageWarmupForMPV(
            data, preferredQuality: effectivePreferredQuality, cdnPreference: cdnPreference)
        {
            PlayerMetricsLog.logger.info(
                "playInfoStartupWarmupSkipped reason=skippedDirectMPV bvid=\(video.bvid, privacy: .public) preferred=\(effectivePreferredQuality ?? 0, privacy: .public)"
            )
            return .notApplicable
        } else {
            scheduleStartupPackageWarmup(data, bvid: video.bvid, cid: cid, preferredQuality: effectivePreferredQuality,
                targetPreferredQuality: effectiveTargetPreferredQuality, page: nil, cdnPreference: cdnPreference,
                mediaWarmupMode: .full)
            if mediaWarmupCache[warmupKey] != nil {
                disposition = .cacheHit
                warmupTask = nil
            } else if let scheduledTask = mediaWarmupBroker.pending(for: warmupKey)?.task {
                disposition = .started
                warmupTask = scheduledTask
            } else { return .budgetSkipped }
        }
        trimRelatedStartupPackageWarmupTraces()
        relatedStartupPackageWarmupTraces[video.bvid] = RelatedPlaybackStartupPackageWarmupTrace(
            disposition: disposition, startedAt: Date())
        if disposition == .cacheHit {
            await recordRelatedStartupPackageMetric(bvid: video.bvid, disposition: disposition, isReady: true)
        } else if let warmupTask {
            let targetBVID = video.bvid
            Task { [warmupTask] in
                await warmupTask.value
                self.trimExpiredMediaWarmups()
                let isReady = self.validatedScope(warmupKey.request.scope) != nil && self.mediaWarmupCache[warmupKey] != nil
                if !isReady { self.relatedStartupPackageWarmupTraces[targetBVID] = nil }
                await self.recordRelatedStartupPackageMetric(
                    bvid: targetBVID, disposition: disposition, isReady: isReady)
            }
        }
        return disposition
    }
    func takeRelatedStartupPackageWarmupTrace(for bvid: String) -> RelatedPlaybackStartupPackageWarmupTrace? {
        trimRelatedStartupPackageWarmupTraces()
        return relatedStartupPackageWarmupTraces.removeValue(forKey: bvid)
    }
    private func observePromotedRelatedStartupPackageWarmup(
        _ pendingTask: Task<PlayURLData?, Never>, targetBVID: String, cid: Int, preferredQuality: Int?,
        targetPreferredQuality: Int?, cdnPreference: PlaybackCDNPreference,
        disposition: RelatedPlaybackStartupPackageWarmupDisposition) {
        let scope = currentScopeToken()
        Task { [pendingTask] in
            guard let data = await pendingTask.value, self.validatedScope(scope) != nil,
                  let source = Self.startupMediaSource(data, preferredQuality: preferredQuality, cdnPreference: cdnPreference)
            else { return }
            let key = self.startupWarmupKey(bvid: targetBVID, cid: cid, page: nil, preferredQuality: preferredQuality,
                targetPreferredQuality: targetPreferredQuality, cdnPreference: cdnPreference, routePlanOnly: false,
                source: source.identity, scope: scope)
            self.trimExpiredMediaWarmups()
            let isReady: Bool
            if self.mediaWarmupCache[key] != nil {
                isReady = true
            } else if let task = self.mediaWarmupBroker.pending(for: key)?.task {
                await task.value
                self.trimExpiredMediaWarmups()
                isReady = self.validatedScope(key.request.scope) != nil && self.mediaWarmupCache[key] != nil
            } else { isReady = false }
            if !isReady { self.relatedStartupPackageWarmupTraces[targetBVID] = nil }
            await self.recordRelatedStartupPackageMetric(bvid: targetBVID, disposition: disposition, isReady: isReady)
        }
    }
    private func recordRelatedStartupPackageMetric(bvid: String,
        disposition: RelatedPlaybackStartupPackageWarmupDisposition, isReady: Bool) async {
        await PlayerMetricsLog.record(
            .manifestStage, metricsID: bvid, message: RelatedPlaybackStartupPackageWarmupPolicy.diagnosticMessage(
                event: isReady ? "ready" : "cancelled", targetBVID: bvid, result: disposition.rawValue,
                packageState: (isReady ? VideoStartupPackageWarmupWaitResult.ready : .missing).rawValue))
    }
    private func preloadPlayURL(bvid: String, cid: Int, page: Int?, preferredQuality: Int? = nil,
        targetPreferredQuality: Int? = nil, cdnPreference: PlaybackCDNPreference? = nil, api: BiliAPIClient,
        warmsMedia: Bool, mediaWarmupMode: VideoPreloadMediaWarmupMode, mediaWarmupDelay: TimeInterval,
        priority: TaskPriority, relatedPrefetchID: String? = nil, preloadSource: String = "other",
        expectedAccountScope: String? = nil,retentionClass:StartupReadyRetentionClass = .other) {
        guard !MacReferencePlaybackMode.isEnabled else{return}
        let effectivePreferredQuality = Self.effectiveStartupQuality(preferredQuality ?? defaultPreferredQuality)
        let effectiveTargetPreferredQuality =
            targetPreferredQuality ?? defaultTargetPreferredQuality ?? preferredQuality ?? defaultPreferredQuality
        guard !Task.isCancelled else { return }
        let effectiveCDNPreference = cdnPreference ?? defaultCDNPreference
        guard let scope = admissionScope(for: expectedAccountScope, cdnPreference: effectiveCDNPreference) else {
            return
        }
        let key = requestKey(bvid: bvid, cid: cid, page: page, preferredQuality: effectivePreferredQuality, scope: scope)
        guard key.isAdmissible else { return }
        #if DEBUG
            let relatedAttempt = relatedPrefetchID.map {
                beginRelatedRowPlayURLPrefetchAttempt(id: $0, bvid: bvid, cid: cid, page: page,
                    preferredQuality: effectivePreferredQuality, preloadSource: preloadSource)
            }
        #endif
        guard shouldAllowPreload(bvid: bvid, priority: priority) else {
            #if DEBUG
                if let relatedAttempt {
                    updateRelatedRowPlayURLPrefetchAttempt(
                        id: relatedAttempt.id, state: "cancelled", cacheExpiresAt: nil, details: "focusedPlayback")
                }
            #endif
            PlayerMetricsLog.logger.info(
                "playInfoPreloadSkipped reason=focusedPlayback bvid=\(bvid, privacy: .public) preferred=\(effectivePreferredQuality ?? 0, privacy: .public)"
            )
            return
        }
        let cachedDataMissesPreferredQuality = cachedPlayURLMissingPreferredQuality(
            for: bvid, cid: cid, page: page, preferredQuality: effectivePreferredQuality)
        let start = CACurrentMediaTime()
        if startupBroker.pending(for: key) != nil {
            #if DEBUG
                if let relatedAttempt {
                    updateRelatedRowPlayURLPrefetchAttempt(
                        id: relatedAttempt.id, state: "joinedPending", cacheExpiresAt: nil)
                }
            #endif
            guard priority == .userInitiated, startupBroker.promote(key) else { return }
            PlayerMetricsLog.logger.info(
                "playInfoPreloadPromotePending bvid=\(bvid, privacy: .public) cid=\(cid, privacy: .public) preferred=\(effectivePreferredQuality ?? 0, privacy: .public)"
            )
            return
        }
        if let owned = ownedCachedPlayURL(for:bvid,cid:cid,page:page,preferredQuality:effectivePreferredQuality,
            scopeToken:scope,playableOnly:false), !cachedDataMissesPreferredQuality {
            let cachedData = owned.data
            #if DEBUG
                if let relatedAttempt {
                    updateRelatedRowPlayURLPrefetchAttempt(id: relatedAttempt.id, state: "cacheAlreadyPresent",
                        cacheExpiresAt: startupBroker.ready(for: key)?.expiresAt)
                }
            #endif
            let playableCount = cachedData.playVariants.filter(\.isPlayable).count
            PlayerMetricsLog.logger.info(
                "playInfoPreloadCacheHit bvid=\(bvid, privacy: .public) cid=\(cid, privacy: .public) preferred=\(effectivePreferredQuality ?? 0, privacy: .public) playable=\(playableCount, privacy: .public) warmsMedia=\(warmsMedia, privacy: .public)"
            )
            if warmsMedia {
                // Warming an existing response is not a new PlayURL publication.
                // Keep its owner, original timestamps, retention class and receipt.
                // If the original passive warm hit came from a base-only raw
                // response, keep its useful exact quality alias without creating
                // any new proof or rebinding page/scope/codec policy.
                if priority != .userInitiated, let q = effectivePreferredQuality,
                    owned.receipt.lookupIdentity == owned.receipt.entryIdentity,
                    owned.receipt.stamp.key.preferredQuality == nil,
                    startupBroker.ready(for:owned.receipt.stamp.key)?.retentionClass == .other,
                    cachedData.verifiedStartupFallback == nil,cachedData.hasPlayableQuality(q) {
                    _ = startupBroker.addReadyAlias(key,from:owned.receipt.stamp,now:Date(),otherTTL:cachedPlayURLTTL) { source, alias in
                        source.scope == alias.scope && source.bvid == alias.bvid && source.cid == alias.cid
                            && source.page == alias.page && source.codecPolicy == alias.codecPolicy
                            && source.preferredQuality == nil && alias.preferredQuality == q
                    }
                }
                scheduleStartupPackageWarmup(cachedData, bvid: bvid, cid: cid, preferredQuality: effectivePreferredQuality,
                    targetPreferredQuality: effectiveTargetPreferredQuality, page: page,
                    cdnPreference: effectiveCDNPreference, mediaWarmupMode: mediaWarmupMode, delay: mediaWarmupDelay)
            }
            return
        }
        guard startupBroker.trimPendingForAdmission(capacity: maxConcurrentPreloads) else {
            PlayerMetricsLog.logger.info("playInfoPreloadSkipped reason=demandBudget bvid=\(bvid, privacy: .public)")
            return
        }
        #if DEBUG
            if let relatedAttempt {
                updateRelatedRowPlayURLPrefetchAttempt(id: relatedAttempt.id, state: "running", cacheExpiresAt: nil)
            }
        #endif
        PlayerMetricsLog.logger.info(
            "playInfoPreloadStart source=\(preloadSource, privacy: .public) bvid=\(bvid, privacy: .public) cid=\(cid, privacy: .public) preferred=\(effectivePreferredQuality ?? 0, privacy: .public) warmsMedia=\(warmsMedia, privacy: .public) priority=\(String(describing: priority), privacy: .public)"
        )
        let ownerID = UUID()
        let task = Task(priority: priority) { () -> PlayURLData? in
            do {
                let data = try await api.fetchStartupPlayURL(bvid: bvid, cid: cid, page: page,
                    preferredQuality: effectivePreferredQuality, requestSource: .preload)
                guard self.startupBroker.owns(key, owner: ownerID), self.validatedScope(scope) != nil else {
                    #if DEBUG
                        if let relatedAttempt {
                            self.updateRelatedRowPlayURLPrefetchAttempt(
                                id: relatedAttempt.id, state: "cancelled", cacheExpiresAt: nil)
                        }
                    #endif
                    self.startupBroker.finish(key, owner: ownerID)
                    return nil
                }
                let pendingReq = self.startupBroker.takeContext(for: key, owner: ownerID)
                // Promotion to a confirmed but not-yet-applied request does not
                // claim an opened slot, nor evict an unopened prediction.
                let storedRetention:StartupReadyRetentionClass = self.startupBroker.pending(for:key)?.demand == true
                    ? .other:retentionClass
                let isSpeculative=["homeInitial","homeVisible","homePress","dailyPicksVisible","dailyPicksPress","routePress","dynamicPress","dynamicVisible","relatedRow","portraitFeed","portraitFeedLookahead","relatedStartup"].contains(preloadSource)
                let provenance=isSpeculative ? StartupTapWarmProvenance(source:preloadSource,begunAt:start,completedAt:CACurrentMediaTime()):nil
                self.store(data, bvid: bvid, cid: cid, page: page, preferredQuality: effectivePreferredQuality,
                    targetPreferredQuality: pendingReq?.targetPreferredQuality ?? effectiveTargetPreferredQuality,
                    cdnPreference: pendingReq?.cdnPreference ?? effectiveCDNPreference,
                    warmsMedia: warmsMedia || pendingReq != nil,
                    mediaWarmupMode: pendingReq?.mediaWarmupMode ?? mediaWarmupMode,
                    mediaWarmupDelay: pendingReq?.mediaWarmupDelay ?? mediaWarmupDelay, scopeToken: scope,
                    warmProvenance:provenance,retentionClass:storedRetention,pendingOwner:ownerID)
                #if DEBUG
                    if let relatedAttempt {
                        let variants = data.playVariants.filter(\.isPlayable)
                        let qualities = Array(Set(variants.map(\.quality))).sorted().map(String.init)
                            .joined(separator: ",")
                        let codecs = Array(Set(variants.compactMap(\.codec))).sorted().joined(separator: ",")
                        self.updateRelatedRowPlayURLPrefetchAttempt(
                            id: relatedAttempt.id,
                            state: self.startupBroker.ready(for: key) == nil ? "completedUncached" : "completed",
                            cacheExpiresAt: self.startupBroker.ready(for: key)?.expiresAt, details:
                                "available=\(variants.map { "q\($0.quality):\($0.codec ?? "-")" }.joined(separator: ","))",
                            traceFields: ["prefetchResolvedQualities": qualities, "prefetchResolvedCodecs": codecs])
                    }
                #endif
                let playableCount = data.playVariants.filter(\.isPlayable).count
                PlayerMetricsLog.logger.info(
                    "playInfoPreloadComplete source=\(preloadSource, privacy: .public) bvid=\(bvid, privacy: .public) cid=\(cid, privacy: .public) preferred=\(effectivePreferredQuality ?? 0, privacy: .public) elapsedMs=\(PlayerMetricsLog.elapsedMilliseconds(since: start), format: .fixed(precision: 1), privacy: .public) playable=\(playableCount, privacy: .public) qualities=\(Self.qualitySummary(data.playVariants), privacy: .public)"
                )
                self.startupBroker.finish(key, owner: ownerID)
                return data
            } catch {
                #if DEBUG
                    if let relatedAttempt {
                        self.updateRelatedRowPlayURLPrefetchAttempt(
                            id: relatedAttempt.id, state: "failed", cacheExpiresAt: nil)
                    }
                #endif
                PlayerMetricsLog.logger.info(
                    "playInfoPreloadFailed source=\(preloadSource, privacy: .public) bvid=\(bvid, privacy: .public) cid=\(cid, privacy: .public) preferred=\(effectivePreferredQuality ?? 0, privacy: .public) elapsedMs=\(PlayerMetricsLog.elapsedMilliseconds(since: start), format: .fixed(precision: 1), privacy: .public) error=\(error.localizedDescription, privacy: .public)"
                )
                self.startupBroker.finish(key, owner: ownerID)
                return nil
            }
        }
        startupBroker.start(key: key, owner: ownerID, task: task, demand: priority == .userInitiated)
    }
    func preloadDetailAndPlayback(_ video: VideoItem, api: BiliAPIClient, preferredQuality: Int? = nil,
        targetPreferredQuality: Int? = nil, cdnPreference: PlaybackCDNPreference? = nil, warmsMedia: Bool = true,
        mediaWarmupMode: VideoPreloadMediaWarmupMode = .full, mediaWarmupDelay: TimeInterval = 1.25,
        priority: TaskPriority = .utility, preloadSource: String = "other",
        expectedAccountScope: String? = nil, rootDemandLease: RootPlaybackDemandFence.Lease? = nil,retentionClass:StartupReadyRetentionClass = .other) {
        guard !MacReferencePlaybackMode.isEnabled,!Task.isCancelled, shouldAllowPreload(bvid: video.bvid, priority: priority) else { return }
        guard let scope = admissionScope(for: expectedAccountScope, cdnPreference: cdnPreference) else { return }
        let effectivePreferredQuality = Self.effectiveStartupQuality(preferredQuality ?? defaultPreferredQuality)
        let effectiveTargetPreferredQuality =
            targetPreferredQuality ?? defaultTargetPreferredQuality ?? preferredQuality ?? defaultPreferredQuality
        if let cid = video.cid {
            preloadPlayURL(bvid: video.bvid, cid: cid, page: nil, preferredQuality: effectivePreferredQuality,
                targetPreferredQuality: effectiveTargetPreferredQuality, cdnPreference: cdnPreference, api: api,
                warmsMedia: warmsMedia, mediaWarmupMode: mediaWarmupMode, mediaWarmupDelay: mediaWarmupDelay,
                priority: priority, preloadSource: preloadSource, expectedAccountScope: expectedAccountScope,retentionClass:retentionClass)
            return
        }
        guard !video.bvid.isEmpty else { return }
        if let cached = cachedDetail(for: video.bvid) {
            guard let cid = cached.cid ?? cached.pages?.first?.cid else { return }
            preloadPlayURL(bvid: cached.bvid, cid: cid, page: nil, preferredQuality: effectivePreferredQuality,
                targetPreferredQuality: effectiveTargetPreferredQuality, cdnPreference: cdnPreference, api: api,
                warmsMedia: warmsMedia, mediaWarmupMode: mediaWarmupMode, mediaWarmupDelay: mediaWarmupDelay,
                priority: priority, preloadSource: preloadSource, expectedAccountScope: expectedAccountScope,retentionClass:retentionClass)
            return
        }
        if let detailTask = detailBroker.pending(for: video.bvid)?.task {
            if priority == .userInitiated { detailBroker.promote(video.bvid) }
            PlayerMetricsLog.logger.info(
                "playInfoPreloadJoinDetail bvid=\(video.bvid, privacy: .public) preferred=\(preferredQuality ?? self.defaultPreferredQuality ?? 0, privacy: .public) priority=\(String(describing: priority), privacy: .public)"
            )
            preloadPlayURLAfterDetail(detailTask, api: api, preferredQuality: effectivePreferredQuality,
                targetPreferredQuality: effectiveTargetPreferredQuality, cdnPreference: cdnPreference,
                warmsMedia: warmsMedia, mediaWarmupMode: mediaWarmupMode, mediaWarmupDelay: mediaWarmupDelay,
                priority: priority, preloadSource: preloadSource, expectedAccountScope: expectedAccountScope,
                rootDemandLease: rootDemandLease,retentionClass:retentionClass)
            return
        }
        let detailOwner = UUID()
        let task = Task(priority: priority) { [bvid = video.bvid] in
            do {
                let detail = try await api.fetchVideoDetail(bvid: bvid)
                try Task.checkCancellation()
                guard self.detailBroker.owns(bvid, owner: detailOwner),
                    self.validatedScope(scope) != nil else { throw CancellationError() }
                self.detailBroker.finish(bvid, owner: detailOwner)
                self.storeDetail(detail)
                if let cid = detail.cid ?? detail.pages?.first?.cid {
                    // Resolve CID from metadata before starting PlayURL. Its CID-bound API
                    // pipeline already hedges/falls back to the webpage when WBI cannot play.
                    let enqueue = {
                        self.preloadPlayURL(
                            bvid: detail.bvid, cid: cid, page: nil, preferredQuality: effectivePreferredQuality,
                            targetPreferredQuality: effectiveTargetPreferredQuality, cdnPreference: cdnPreference,
                            api: api, warmsMedia: warmsMedia, mediaWarmupMode: mediaWarmupMode,
                            mediaWarmupDelay: mediaWarmupDelay, priority: priority, preloadSource: preloadSource,
                            expectedAccountScope: expectedAccountScope,retentionClass:retentionClass)
                    }
                    if let rootDemandLease { rootDemandLease.performIfCurrent(enqueue) } else { enqueue() }
                }
                return detail
            } catch {
                self.detailBroker.finish(bvid, owner: detailOwner)
                throw error
            }
        }
        detailBroker.start(key: video.bvid, owner: detailOwner, task: task, demand: priority == .userInitiated)
    }
    private func preloadPlayURLAfterDetail(_ detailTask: Task<VideoItem, Error>, api: BiliAPIClient,
        preferredQuality: Int?, targetPreferredQuality: Int?, cdnPreference: PlaybackCDNPreference?, warmsMedia: Bool,
        mediaWarmupMode: VideoPreloadMediaWarmupMode, mediaWarmupDelay: TimeInterval, priority: TaskPriority,
        preloadSource: String = "other", expectedAccountScope: String? = nil,
        rootDemandLease: RootPlaybackDemandFence.Lease? = nil,retentionClass:StartupReadyRetentionClass = .other) {
        let scope = currentScopeToken()
        Task(priority: priority) {
            do {
                let detail = try await detailTask.value
                guard self.validatedScope(scope) != nil, let cid = detail.cid ?? detail.pages?.first?.cid else { return }
                let enqueue = {
                    self.preloadPlayURL(bvid: detail.bvid, cid: cid, page: nil, preferredQuality: preferredQuality,
                        targetPreferredQuality: targetPreferredQuality, cdnPreference: cdnPreference, api: api,
                        warmsMedia: warmsMedia, mediaWarmupMode: mediaWarmupMode, mediaWarmupDelay: mediaWarmupDelay,
                        priority: priority, preloadSource: preloadSource, expectedAccountScope: expectedAccountScope,retentionClass:retentionClass)
                }
                if let rootDemandLease { rootDemandLease.performIfCurrent(enqueue) } else { enqueue() }
            } catch {
                guard !Task.isCancelled else { return }
                PlayerMetricsLog.logger.info(
                    "playInfoPreloadJoinDetailFailed preferred=\(preferredQuality ?? self.defaultPreferredQuality ?? 0, privacy: .public) error=\(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }
    private nonisolated static func effectiveStartupQuality(_ preferredQuality: Int?) -> Int? {
        preferredQuality ?? LibraryStore.defaultPreferredVideoQuality
    }
    func prefetchCloudHistoryProgress(aid: Int, request: CloudHistoryReadRequest, api: BiliAPIClient) {
        prefetchCloudHistoryProgress(aid: aid, identity: request.identity,
            isCurrent: { api.cloudHistoryReadRequest()?.identity == request.identity },
            fetch: { try? await api.fetchVideoHistoryProgress(aid: aid, request: request) })
    }
    @discardableResult
    func prefetchCloudHistoryProgress(aid: Int, identity: CloudHistoryReadIdentity,
        isCurrent: @escaping @Sendable () -> Bool, fetch: @escaping @Sendable () async -> VideoHistoryProgress?
    ) -> Task<VideoHistoryProgress?, Never>? {
        guard aid > 0, isCurrent() else { return nil }
        return cloudHistoryBroker.claim(aid:aid,identity:identity,now:CACurrentMediaTime()){id in
            Task(priority:.userInitiated){[weak self] in
                let progress=isCurrent() ? await fetch() : nil
                return await self?.finishCloudHistoryPrefetch(aid:aid,identity:identity,id:id,
                    progress:progress,isCurrent:isCurrent)
            }
        }
    }
    func cloudHistoryProgress(for aid: Int, request: CloudHistoryReadRequest, api: BiliAPIClient) async
        -> VideoHistoryProgress? {
        await cloudHistoryProgress(for: aid, identity: request.identity,
            isCurrent: { api.cloudHistoryReadRequest()?.identity == request.identity },
            fetch: { try? await api.fetchVideoHistoryProgress(aid: aid, request: request) })
    }
    func cloudHistoryProgress(for aid: Int, identity: CloudHistoryReadIdentity,
        isCurrent: @escaping @Sendable () -> Bool, fetch: @escaping @Sendable () async -> VideoHistoryProgress?
    ) async -> VideoHistoryProgress? {
        guard aid > 0, !Task.isCancelled, isCurrent() else { return nil }
        if let cached=cloudHistoryBroker.cached(aid:aid,identity:identity,now:CACurrentMediaTime()){return cached}
        let task=prefetchCloudHistoryProgress(aid:aid,identity:identity,isCurrent:isCurrent,fetch:fetch)
        let progress=await task?.value
        return !Task.isCancelled && isCurrent() ? progress : nil
    }
    private func finishCloudHistoryPrefetch(aid:Int,identity:CloudHistoryReadIdentity,id:UUID,
        progress:VideoHistoryProgress?,isCurrent:@Sendable ()->Bool)->VideoHistoryProgress? {
        cloudHistoryBroker.finish(aid:aid,identity:identity,id:id,progress:progress,
            isCurrent:!Task.isCancelled && isCurrent(),now:CACurrentMediaTime())
    }
    func cachedDetail(for bvid: String) -> VideoItem? {
        _ = currentScopeToken()
        trimExpiredDetails()
        return detailCache[bvid]?.detail
    }
    func detail(for bvid: String, api: BiliAPIClient, priority: TaskPriority = .userInitiated) async throws -> VideoItem
    {
        try await fetchDetail(for: bvid, api: api, priority: priority, allowsRetryOnSpeculativeCancel: true)
    }
    private func fetchDetail(
        for bvid: String, api: BiliAPIClient, priority: TaskPriority, allowsRetryOnSpeculativeCancel: Bool
    ) async throws -> VideoItem {
        if let cached = cachedDetail(for: bvid) { return cached }
        if let pending = detailBroker.pending(for: bvid) {
            let task = pending.task
            let wasUserInitiated = pending.demand
            if priority == .userInitiated { detailBroker.promote(bvid) }
            do {
                return try await task.value
            } catch is CancellationError where priority == .userInitiated && !wasUserInitiated
                && allowsRetryOnSpeculativeCancel && !Task.isCancelled
            {
                return try await fetchDetail(
                    for: bvid, api: api, priority: .userInitiated, allowsRetryOnSpeculativeCancel: false)
            }
        }
        return try await startDetailRequest(for:bvid,api:api,priority:priority).value
    }
    private func startDetailRequest(for bvid:String,api:BiliAPIClient,priority:TaskPriority,
        expectedForegroundAccount:String?=nil)->Task<VideoItem,Error>{
        let boundAccount = currentScopeToken().accountScope, ownerID = UUID()
        let task = Task(priority: priority) { [bvid] in
            defer { self.detailBroker.finish(bvid, owner: ownerID) }
            func foregroundAccountMatches()->Bool {
                expectedForegroundAccount.map { $0==boundAccount && $0==PlaybackAccountScopeIdentity.currentRequestKey(
                    libraryStore:api.libraryStore,sessionStore:api.sessionStore) } ?? true
            }
            try Task.checkCancellation()
            guard foregroundAccountMatches() else{throw CancellationError()}
            let detail = try await api.fetchVideoDetail(bvid: bvid)
            try Task.checkCancellation()
            guard self.detailBroker.owns(bvid, owner: ownerID), (self.accountScope ?? "") == boundAccount,
                foregroundAccountMatches() else {
                throw CancellationError()
            }
            self.storeDetail(detail)
            return detail
        }
        detailBroker.start(key: bvid, owner: ownerID, task: task, demand: priority == .userInitiated)
        return task
    }
    func storeDetail(_ detail: VideoItem) {
        guard !detail.bvid.isEmpty else { return }
        detailCache[detail.bvid] = CachedVideoDetail(detail: detail, date: Date())
        trimDetailCacheIfNeeded()
    }
    static let freshRelatedCacheTTL: TimeInterval = 90
    private nonisolated static func relatedScope(_ api: BiliAPIClient) -> SharedRelatedScope {
        // fetchVideoRelated uses videoContentRequestContext -> default .main or guest anonymous.
        let snapshot = api.requestSnapshot(purpose: .main)
        let identifiable = snapshot.guestModeEnabled || !snapshot.isLoggedIn || (snapshot.currentUserMID ?? 0) > 0
        return SharedRelatedScope(purpose: "main", identity: identifiable ? snapshot.homeRecommendIdentityKey
            : "opaque-client-\(ObjectIdentifier(api))", credentialVersion: snapshot.playbackCredentialVersion,
            guest: snapshot.guestModeEnabled, networkGeneration: NetworkPathSnapshot.shared.networkGeneration,
            cacheable: identifiable)
    }
    func cachedRelatedVideos(for bvid: String, api: BiliAPIClient, limit: Int? = nil) async -> [VideoItem]? {
        let scope = Self.relatedScope(api)
        let videos = await relatedBroker.cached(SharedRelatedKey(scope: scope, mediaID: bvid), limit: limit)
        return Self.relatedScope(api) == scope && !Task.isCancelled ? videos : nil
    }
    func hasFreshCachedRelatedVideos(for bvid: String, api: BiliAPIClient, maxAge: TimeInterval = freshRelatedCacheTTL) async -> Bool {
        let scope = Self.relatedScope(api)
        let fresh = await relatedBroker.isFresh(SharedRelatedKey(scope: scope, mediaID: bvid), maxAge: maxAge)
        return fresh && Self.relatedScope(api) == scope && !Task.isCancelled
    }
    func fallbackRelatedVideos(excluding bvid: String, api: BiliAPIClient, limit: Int? = nil) async -> [VideoItem] {
        let scope = Self.relatedScope(api)
        let videos = await relatedBroker.fallback(scope: scope, excluding: bvid, limit: limit)
        return Self.relatedScope(api) == scope && !Task.isCancelled ? videos : []
    }
    func relatedVideos(for bvid: String, api: BiliAPIClient, priority: TaskPriority = .utility, limit: Int? = nil)
        async throws -> [VideoItem] {
        try await refreshRelatedVideos(for: bvid, api: api, priority: priority, limit: limit, forceRefresh: false)
    }
    func refreshRelatedVideos(for bvid: String, api: BiliAPIClient, priority: TaskPriority = .utility,
        limit: Int? = nil, forceRefresh: Bool = true) async throws -> [VideoItem] {
        let scope = Self.relatedScope(api)
        return try await relatedBroker.load(SharedRelatedKey(scope: scope, mediaID: bvid),
            forceRefresh: forceRefresh, limit: limit, priority: priority,
            isCurrent: { Self.relatedScope(api) == scope },
            fetch: { try await api.fetchVideoRelated(bvid: bvid, forceRefresh: forceRefresh, sharedBrokerOwnsCache: true) })
    }
    func storeRelatedVideos(_ videos: [VideoItem], for bvid: String, api: BiliAPIClient) async {
        await relatedBroker.store(videos, for: SharedRelatedKey(scope: Self.relatedScope(api), mediaID: bvid))
    }
    private func ownedCachedPlayURL(for bvid:String,cid:Int,page:Int?,preferredQuality:Int?,scopeToken:ScopeToken?,playableOnly:Bool)->StartupOwnedPlayURL?{
        guard let scope=validatedScope(scopeToken) else{return nil}
        return ownedCachedPlayURL(for:bvid,cid:cid,page:page,preferredQuality:preferredQuality,
            validatedScope:scope,keys:pendingRequestKeys(bvid:bvid,cid:cid,page:normalizedPage(page),
                preferredQuality:preferredQuality,scope:scope),playableOnly:playableOnly)
    }
    // Only call from an uninterrupted actor turn after validating the immutable
    // scope. Both cache projections use the same exact alias key order.
    private func ownedCachedPlayURL(for bvid:String,cid:Int,page:Int?,preferredQuality:Int?,
        validatedScope scope:ScopeToken,keys:[RequestKey],playableOnly:Bool)->StartupOwnedPlayURL?{
        let now = Date()
        let otherTTL = playableOnly ? stalePlayablePlayURLTTL : cachedPlayURLTTL
        trimStartupRetention(otherTTL:otherTTL,now:now)
        for key in keys{
            guard let entry=startupBroker.freshReady(for:key,now:now,otherTTL:otherTTL) else{continue}
            let lookupIdentity=StartupPlayURLLookupIdentity(bvid:bvid,cid:cid,page:page)
            // An ordinary WBI response can prove its CID even when its cache entry has no page.
            guard entry.value.identity.allowsLookup(lookupIdentity,
                verifiedFallback: entry.value.data.verifiedStartupFallback.map {
                    StartupPlayURLLookupIdentity(bvid: $0.bvid, cid: $0.cid, page: $0.page)
                },
                hasCIDBoundProof: entry.value.data.startupCIDBoundIdentity?.matches(bvid: bvid, cid: cid) == true)
            else { continue }
            if playableOnly {guard entry.value.data.hasPlayableStreamPayload else{continue}}
            else if let preferredQuality,entry.value.data.shouldRefetchForPreferredQuality(preferredQuality){continue}
            let exactVerifiedFallback = preferredQuality.map { q in
                entry.value.identity==lookupIdentity
                    && keys.first == key // exact requested-quality, normalized-page key is first
                    && entry.value.data.verifiedStartupFallback?.matches(bvid: bvid, cid: cid, page: page,
                        requestedQuality: q, networkGeneration: scope.networkEpoch) == true
            } ?? false
            return StartupOwnedPlayURL(data:entry.value.data,receipt:.init(stamp:entry.receipt(key:key),
                exactVerifiedFallback:exactVerifiedFallback,
                entryIdentity:entry.value.identity,lookupIdentity:lookupIdentity),
                warmProvenance:entry.value.warmProvenance,publishedAt:entry.value.publishedAt)
        }
        return nil
    }
    func cachedPlayURL(for bvid: String, cid: Int, page: Int?, preferredQuality: Int? = nil,
        scopeToken: ScopeToken? = nil) -> PlayURLData? {
        ownedCachedPlayURL(for:bvid,cid:cid,page:page,preferredQuality:preferredQuality,scopeToken:scopeToken,playableOnly:false)?.data
    }
    func cachedPlayablePlayURL(for bvid: String, cid: Int, page: Int?, preferredQuality: Int? = nil,
        scopeToken: ScopeToken? = nil) -> PlayURLData? {
        ownedCachedPlayablePlayURL(for:bvid,cid:cid,page:page,preferredQuality:preferredQuality,scopeToken:scopeToken)?.data
    }
    func ownedCachedPlayablePlayURL(for bvid:String,cid:Int,page:Int?,preferredQuality:Int?=nil,scopeToken:ScopeToken?)->StartupOwnedPlayURL?{
        ownedCachedPlayURL(for:bvid,cid:cid,page:page,preferredQuality:preferredQuality,scopeToken:scopeToken,playableOnly:true)
    }
    /// Revalidate identity/expiry after awaits without a network request, new
    /// owner, scope rebinding, or extending the existing entry's lifetime.
    func reopenStartupPlayURL(_ receipt:StartupPlayURLCacheReceipt,expected:StartupPlayURLLookupIdentity)->PlayURLData?{
        let now=Date()
        guard receipt.lookupIdentity==expected,
              validatedScope(receipt.scope) != nil,
              let entry=startupBroker.reopenReady(receipt.stamp,now:now),
              entry.value.identity == receipt.entryIdentity,
              entry.value.identity.allowsLookup(expected,
                  verifiedFallback: entry.value.data.verifiedStartupFallback.map {
                      StartupPlayURLLookupIdentity(bvid: $0.bvid, cid: $0.cid, page: $0.page)
                  },
                  hasCIDBoundProof: entry.value.data.startupCIDBoundIdentity?.matches(bvid: expected.bvid, cid: expected.cid) == true,
                  exactVerifiedFallback: receipt.exactVerifiedFallback),
              entry.value.data.hasPlayableStreamPayload else { return nil }
        return entry.value.data
    }
    func cachedOrPendingPlayURL(for bvid: String, cid: Int, page: Int?, waitsForPending: Bool = true,
        preferredQuality: Int? = nil, maximumPendingWait: UInt64? = nil,
        scopeToken: ScopeToken? = nil) async -> PlayURLData? {
        guard let scope = validatedScope(scopeToken) else { return nil }
        if let cached = cachedPlayURL(for: bvid, cid: cid, page: page, preferredQuality: preferredQuality,
            scopeToken: scope) {
            return preferredQuality.map { cached.shouldRefetchForPreferredQuality($0) } == true ? nil : cached
        }
        guard waitsForPending else { return nil }
        guard let task = matchingPendingPlayURLTask(bvid: bvid, cid: cid, page: page,
            preferredQuality: preferredQuality)
        else { return nil }
        if let maximumPendingWait {
            guard maximumPendingWait > 0, await PendingTaskDeadline.finishes(task, within: maximumPendingWait) else {
                return nil
            }
        }
        _ = await task.value
        return cachedPlayURL(for: bvid, cid: cid, page: page, preferredQuality: preferredQuality, scopeToken: scope)
    }
    nonisolated struct ForegroundStartupCacheAdmission: Sendable {
        let scope: ScopeToken
        let scopeEnterAt, scopeExitAt: Double
        let cacheEnterAt, cacheExitAt: Double?
        let lookup: StartupPlayURLCacheLookup?
    }
    /// Match desktop's single owner-turn scope + cache admission. No network
    /// request, media warmup or new ownership is created here. The UI must
    /// revalidate its exact logical owner after this await before applying any
    /// receipt. Account binding remains the existing foreground consumer rule.
    func foregroundStartupCacheAdmission(for bvid: String, cid: Int, page: Int?,
        context: VideoDetailCacheApplyContext, cdnPreference: PlaybackCDNPreference,
        usesStartupCache: Bool, maximumPendingWait: UInt64?) async -> ForegroundStartupCacheAdmission {
        let scopeEnterAt = CACurrentMediaTime()
        let scope = foregroundScopeSnapshot(accountScope:context.playbackScope.accountScope,cdnPreference:cdnPreference)
        let scopeExitAt = CACurrentMediaTime()
        guard !Task.isCancelled, usesStartupCache, context.matches(scope) else {
            return .init(scope:scope,scopeEnterAt:scopeEnterAt,scopeExitAt:scopeExitAt,
                cacheEnterAt:nil,cacheExitAt:nil,lookup:nil)
        }
        let cacheEnterAt = CACurrentMediaTime()
        // No suspension or mutation of scope between the snapshot above and
        // the initial lookup. Revalidation is mandatory after a pending wait.
        let lookup = await startupPlayURLCacheLookup(for:bvid,cid:cid,page:page,
            preferredQuality:context.preferredQuality,maximumPendingWait:maximumPendingWait,
            validatedScope:scope)
        return .init(scope:scope,scopeEnterAt:scopeEnterAt,scopeExitAt:scopeExitAt,
            cacheEnterAt:cacheEnterAt,cacheExitAt:CACurrentMediaTime(),lookup:lookup)
    }
    func startupPlayURLCacheLookup(
        for bvid: String, cid: Int, page: Int?, preferredQuality: Int? = nil,
        maximumPendingWait: UInt64? = nil, scopeToken: ScopeToken? = nil
    ) async -> StartupPlayURLCacheLookup {
        let miss = StartupPlayURLCacheLookup(pendingOrCached:nil,playable:nil,stored:nil)
        guard let scope = validatedScope(scopeToken) else { return miss }
        return await startupPlayURLCacheLookup(for:bvid,cid:cid,page:page,
            preferredQuality:preferredQuality,maximumPendingWait:maximumPendingWait,validatedScope:scope)
    }
    private func startupPlayURLCacheLookup(
        for bvid:String,cid:Int,page:Int?,preferredQuality:Int?,maximumPendingWait:UInt64?,
        validatedScope scope:ScopeToken
    ) async -> StartupPlayURLCacheLookup {
        let effectivePage = normalizedPage(page)
        var keys = pendingRequestKeys(bvid:bvid,cid:cid,page:effectivePage,preferredQuality:preferredQuality,scope:scope)
        var stored = ownedCachedPlayURL(for:bvid,cid:cid,page:page,preferredQuality:preferredQuality,
            validatedScope:scope,keys:keys,playableOnly:false)
        let alreadyReady = stored != nil
        var joinedPending = false
        var pendingJoinBeginAt: Double?
        var pendingJoinEndAt: Double?
        if !alreadyReady {
            let pendingKeys = effectivePage == page ? keys
                : pendingRequestKeys(bvid:bvid,cid:cid,page:page,preferredQuality:preferredQuality,scope:scope)
            if let task = matchingPendingPlayURLTask(keys:pendingKeys,preferredQuality:preferredQuality) {
                pendingJoinBeginAt = CACurrentMediaTime()
                if let maximumPendingWait {
                    if maximumPendingWait > 0,
                        let _ = try? await PendingTaskDeadline.result(of: task, within: maximumPendingWait) {
                        // A finished nil payload is still a finished owner, not a
                        // cache hit; reopen exact authority just as on the old path.
                        joinedPending = true
                    }
                } else {
                    _ = await task.value
                    joinedPending = true
                }
                pendingJoinEndAt = CACurrentMediaTime()
                guard validatedScope(scope) != nil else {
                    // Diagnostic evidence of the wait survives account/network
                    // invalidation; no stale candidate or receipt survives it.
                    return StartupPlayURLCacheLookup(pendingOrCached:nil,playable:nil,stored:nil,
                        pendingJoinBeginAt:pendingJoinBeginAt,pendingJoinEndAt:pendingJoinEndAt)
                }
                // Rebuild from current validated scope after suspension, then
                // share the same keys within this uninterrupted actor turn.
                keys = pendingRequestKeys(bvid:bvid,cid:cid,page:effectivePage,preferredQuality:preferredQuality,scope:scope)
                stored = ownedCachedPlayURL(for:bvid,cid:cid,page:page,preferredQuality:preferredQuality,
                    validatedScope:scope,keys:keys,playableOnly:false)
            }
        }
        let pending = alreadyReady || joinedPending ? stored : nil
        let playable = ownedCachedPlayURL(for:bvid,cid:cid,page:page,preferredQuality:preferredQuality,
            validatedScope:scope,keys:keys,playableOnly:true)
        return StartupPlayURLCacheLookup(pendingOrCached:pending?.data,playable:playable?.data,stored:stored?.data,
            pendingDisposition:pending==nil ? "miss" : alreadyReady ? "ready" : "joined",
            warmProvenance:pending?.warmProvenance,pendingReceipt:pending?.receipt,playableReceipt:playable?.receipt,storedReceipt:stored?.receipt,
            pendingJoinBeginAt: pendingJoinBeginAt, pendingJoinEndAt: pendingJoinEndAt,
            pendingPublishedAt: pending?.publishedAt, playablePublishedAt: playable?.publishedAt, storedPublishedAt: stored?.publishedAt)
    }
    /// The UI calls only after committed default-part playback. Reopen the exact
    /// receipt and classify its actual aliases, without extending date or expiry.
    @discardableResult func markCommittedStartupCache(_ receipt:StartupPlayURLCacheReceipt)->Bool{
        guard !Task.isCancelled,validatedScope(receipt.scope) != nil,
            receipt.lookupIdentity.page==nil,receipt.lookupIdentity==receipt.entryIdentity,
            reopenStartupPlayURL(receipt,expected:receipt.lookupIdentity) != nil else{return false}
        let key=receipt.stamp.key
        let marked=startupBroker.markReadyOpened(receipt.stamp,now:Date()) { alias in
            alias.scope==key.scope && alias.bvid==key.bvid && alias.cid==key.cid && alias.page==key.page
        }
        if marked{trimPlayURLCacheIfNeeded()}
        return marked
    }
    func pendingPlayURL(for bvid: String, cid: Int, page: Int?, preferredQuality: Int? = nil,
        maximumPendingWait: UInt64, scopeToken: ScopeToken? = nil) async -> PlayURLData? {
        guard maximumPendingWait > 0, let scope = validatedScope(scopeToken),
            let task = matchingPendingPlayURLTask(bvid: bvid, cid: cid, page: page, preferredQuality: preferredQuality),
            await PendingTaskDeadline.finishes(task, within: maximumPendingWait)
        else { return nil }
        return cachedPlayURL(for: bvid, cid: cid, page: page, preferredQuality: preferredQuality, scopeToken: scope)
    }
    private func matchingPendingPlayURLTask(bvid: String, cid: Int, page: Int?, preferredQuality: Int?) -> Task<
        PlayURLData?, Never
    >? {
        matchingPendingPlayURLTask(keys:pendingRequestKeys(bvid:bvid,cid:cid,page:page,preferredQuality:preferredQuality),
            preferredQuality:preferredQuality)
    }
    private func matchingPendingPlayURLTask(keys:[RequestKey],preferredQuality:Int?) -> Task<PlayURLData?,Never>? {
        for key in keys {
            guard let task = startupBroker.pending(for: key)?.task, preferredQuality == nil || key.preferredQuality == preferredQuality
            else { continue }
            return task
        }
        return nil
    }
    func store(_ data: PlayURLData, bvid: String, cid: Int, page: Int?, preferredQuality: Int? = nil,
        targetPreferredQuality: Int? = nil, cdnPreference: PlaybackCDNPreference? = nil, warmsMedia: Bool = true,
        mediaWarmupMode: VideoPreloadMediaWarmupMode = .full, mediaWarmupDelay: TimeInterval = 0,
        scopeToken: ScopeToken? = nil, warmProvenance: StartupTapWarmProvenance? = nil,
        retentionClass:StartupReadyRetentionClass = .other,pendingOwner:UUID? = nil,admissionOrder:UInt64? = nil) {
        // A legacy writer cannot prove its origin after the first scope invalidation.
        guard !Task.isCancelled, let scope = validatedScope(scopeToken),
            scopeToken != nil || scope.scopeGeneration == 0, data.hasPlayableStreamPayload else { return }
        let effectivePage = normalizedPage(page)
        let effectiveCDNPreference = cdnPreference ?? defaultCDNPreference
        guard effectiveCDNPreference.cacheKey == scope.cdnKey else { return }
        let effectiveTargetPreferredQuality =
            targetPreferredQuality ?? defaultTargetPreferredQuality ?? preferredQuality ?? defaultPreferredQuality
        let now = Date()
        let ttl=retentionClass == .other ? cachedPlayURLTTL:StartupSpeculationPolicy.readyTTL
        let expiresAt = PlayURLMediaExpiration.expirationDate(for: data, storedAt: now, fallbackTTL: ttl)
        guard PlayURLMediaExpiration.isReusable(expirationDate: expiresAt, now: now) else { return }
        guard !Task.isCancelled else { return }
        let entry = StartupBroker.Ready(ownerID:pendingOwner ?? UUID(),value: .init(identity:.init(bvid:bvid,cid:cid,page:effectivePage),
            data: data, warmProvenance: warmProvenance, publishedAt: CACurrentMediaTime()), date: now, expiresAt: expiresAt,
            retentionClass:retentionClass,admissionOrder:admissionOrder)
        let baseKey = requestKey(bvid: bvid, cid: cid, page: effectivePage, scope: scope)
        guard baseKey.isAdmissible else { return }
        let key = requestKey(bvid:bvid,cid:cid,page:effectivePage,preferredQuality:preferredQuality,scope:scope)
        let aliases = baseKey == key ? [] : [baseKey]
        let stored: Bool
        if let pendingOwner {
            // Same exact owner transaction as DesktopCatalog; publication of
            // the quality-scoped and base aliases is decided in one turn;
            // an older completion cannot overwrite a newer base alias.
            stored = startupBroker.publish(entry,for:key,owner:pendingOwner,now:now,aliases:aliases,otherTTL:ttl)
        } else if retentionClass == .openedStartup {
            stored = startupBroker.commitOpened(entry,for:[key]+aliases,now:now)
        } else {
            stored = startupBroker.storeFreshReady(entry,for:[key]+aliases,now:now,otherTTL:ttl)
        }
        guard stored else { return }
        if warmsMedia {
            scheduleStartupPackageWarmup(data, bvid: bvid, cid: cid, preferredQuality: preferredQuality,
                targetPreferredQuality: effectiveTargetPreferredQuality, page: effectivePage,
                cdnPreference: effectiveCDNPreference, mediaWarmupMode: mediaWarmupMode, delay: mediaWarmupDelay)
        }
        trimPlayURLCacheIfNeeded()
    }
    @discardableResult func warmVariantAndWait(_ variant: PlayVariant, bvid: String, timeout: TimeInterval = 1.2) async
        -> Bool {
        guard let source = PlayableMediaWarmupSource(variant: variant) else { return false }
        _ = currentScopeToken()
        return await runTimedMediaWarmup(
            key: WarmupKey(request: requestKey(bvid: bvid, cid: nil, page: nil),
                kind: .manual(quality: variant.quality, source: source.identity)), timeout: timeout,
            operation: { await Self.warmPlayableMedia(source, bvid: bvid) })
    }
    @discardableResult func warmVariantAndWaitCached(
        _ variant: PlayVariant, bvid: String, cid: Int, page: Int?, delay: TimeInterval = 0, timeout: TimeInterval = 1.2
    ) async -> Bool {
        guard let source = PlayableMediaWarmupSource(variant: variant) else { return false }
        _ = currentScopeToken()
        let key = WarmupKey(request: requestKey(bvid: bvid, cid: cid, page: page),
            kind: .variant(quality: variant.quality, source: source.identity))
        trimExpiredMediaWarmups()
        if mediaWarmupCache[key] != nil { return true }
        if mediaWarmupBroker.pending(for: key) == nil { scheduleMediaWarmup(source, bvid: bvid, key: key, delay: delay) }
        guard let task = mediaWarmupBroker.pending(for: key)?.task,
            await PendingTaskDeadline.finishes(task, within: UInt64(max(timeout, 0) * 1_000_000_000))
        else { return false }
        return validatedScope(key.request.scope) != nil && mediaWarmupCache[key] != nil
    }
    func warmVariant(_ variant: PlayVariant, bvid: String, cid: Int, page: Int?, delay: TimeInterval = 0) {
        guard let source = PlayableMediaWarmupSource(variant: variant) else { return }
        _ = currentScopeToken()
        let key = WarmupKey(request: requestKey(bvid: bvid, cid: cid, page: page),
            kind: .variant(quality: variant.quality, source: source.identity))
        scheduleMediaWarmup(source, bvid: bvid, key: key, delay: delay)
    }
    private func waitForStartupPackageWarmup(key: WarmupKey, timeout: TimeInterval) async -> VideoStartupPackageWarmupWaitResult {
        guard validatedScope(key.request.scope) != nil else { return .missing }
        trimExpiredMediaWarmups()
        if mediaWarmupCache[key] != nil { return .ready }
        guard let task = mediaWarmupBroker.pending(for: key)?.task else { return .missing }
        let timeoutSeconds = max(timeout, 0)
        guard timeoutSeconds > 0 else { return .deferred }
        guard await PendingTaskDeadline.finishes(task, within: UInt64((timeoutSeconds * 1_000_000_000).rounded()))
        else { return .timeout }
        guard validatedScope(key.request.scope) != nil else { return .missing }
        trimExpiredMediaWarmups()
        return mediaWarmupCache[key] != nil ? .ready : .missing
    }
    /// An uncommitted cache apply may only observe/join a preexisting scoped
    /// warmup. It never creates a shared relay or cancels another attempt's work.
    func waitForOwnedStartupPackageWarmup(receipt:StartupPlayURLCacheReceipt,variant:PlayVariant,bvid:String,cid:Int,page:Int?,
        preferredQuality:Int,targetPreferredQuality:Int,cdnPreference:PlaybackCDNPreference,timeout:TimeInterval
    ) async -> VideoStartupPackageWarmupWaitResult {
        let expected=StartupPlayURLLookupIdentity(bvid:bvid,cid:cid,page:page)
        guard reopenStartupPlayURL(receipt,expected:expected) != nil,receipt.scope.cdnKey==cdnPreference.cacheKey,
              let source = PlayableMediaWarmupSource(variant: variant) else { return .missing }
        trimExpiredMediaWarmups()
        let key=startupWarmupKey(bvid:bvid,cid:cid,page:page,preferredQuality:preferredQuality,
            targetPreferredQuality:targetPreferredQuality,cdnPreference:cdnPreference,routePlanOnly:false,
            source: source.identity, scope: receipt.scope)
        if mediaWarmupCache[key] != nil{return .ready}
        guard let task=mediaWarmupBroker.pending(for: key)?.task else{return .missing}
        guard timeout>0 else{return .deferred}
        let finished=await PendingTaskDeadline.finishes(task,within:UInt64((timeout*1_000_000_000).rounded()))
        guard reopenStartupPlayURL(receipt,expected:expected) != nil else{return .missing}
        guard finished else{return .timeout}
        trimExpiredMediaWarmups()
        return mediaWarmupCache[key] != nil ? .ready : .missing
    }
    private func startupPackageResultWithoutWaiting(key: WarmupKey) -> VideoStartupPackageWarmupWaitResult {
        guard validatedScope(key.request.scope) != nil else { return .missing }
        trimExpiredMediaWarmups()
        if mediaWarmupCache[key] != nil { return .ready }
        return mediaWarmupBroker.pending(for: key) == nil ? .missing : .deferred
    }
    private nonisolated static func recordStartupPackageAdmissionWithoutWaiting(bvid: String, message: String) {
        // Admission evidence is not a tap performance event: the caller records
        // the owner-scoped startupWarmWait/StartupWarmEarly result. Do not await
        // MainActor or attach an admission log to whichever tap is active later.
        PlayerMetricsLog.diagnostic("startupPackageAdmission bvid=\(bvid) \(message)")
    }
    private nonisolated static func supportsStartupPackage(_ source: PlayableMediaWarmupSource) -> Bool {
        source.videoTrack != nil && source.audioTrack != nil && source.audioURL != nil
    }
    #if DEBUG
    /// A non-networking test can seed a true pending owner and exercise the
    /// normal zero/positive timeout branches without allowing packets to escape.
    func seedPendingStartupPackageForTesting(variant: PlayVariant, bvid: String, cid: Int,
        task: Task<Void, Never>) -> Bool {
        guard cid > 0, variant.isPlayable, let source = PlayableMediaWarmupSource(variant: variant),
            Self.supportsStartupPackage(source) else { return false }
        let scope = currentScopeToken()
        let key = startupWarmupKey(bvid: bvid, cid: cid, page: nil, preferredQuality: variant.quality,
            targetPreferredQuality: variant.quality, cdnPreference: defaultCDNPreference,
            routePlanOnly: false, source: source.identity, scope: scope)
        guard validatedScope(scope) != nil, key.request.isAdmissible, mediaWarmupBroker.pending(for: key) == nil else {
            return false
        }
        let record = MediaWarmupRecord(bvid: bvid, countsAgainstFullBudget: true, startedAt: Date())
        mediaWarmupBroker.start(key: key, owner: UUID(), task: task, demand: true, context: record)
        return true
    }
    #endif
    func prebuildStartupPackageAndWait(variant: PlayVariant, targetVariant: PlayVariant?, bvid: String, cid: Int,
        page: Int?, durationHint: TimeInterval?, cdnPreference: PlaybackCDNPreference, timeout: TimeInterval
    ) async -> VideoStartupPackageWarmupWaitResult {
        // Both manifest and packet warmup require this exact DASH pair. Avoid
        // queueing a task which can only fail for progressive/incomplete input.
        guard cid > 0, variant.isPlayable, let source = PlayableMediaWarmupSource(variant: variant),
            Self.supportsStartupPackage(source) else { return .missing }
        _ = currentScopeToken()
        let preferredQuality = variant.quality
        let targetPreferredQuality = targetVariant?.quality ?? variant.quality
        let key = startupWarmupKey(bvid: bvid, cid: cid, page: page, preferredQuality: preferredQuality,
            targetPreferredQuality: targetPreferredQuality, cdnPreference: cdnPreference, routePlanOnly: false, source: source.identity)
        trimExpiredMediaWarmups()
        if mediaWarmupCache[key] != nil {
            let message = "startupPrebuild=hit variant=q\(variant.quality) targetQ=q\(targetPreferredQuality) cdnPreference=\(cdnPreference.cacheKey) key=exact"
            if timeout <= 0 {
                let result = startupPackageResultWithoutWaiting(key: key)
                Self.recordStartupPackageAdmissionWithoutWaiting(bvid: bvid, message: message)
                return result
            }
            await PlayerMetricsLog.record(.manifestStage, metricsID: bvid, message: message)
            return validatedScope(key.request.scope) != nil && mediaWarmupCache[key] != nil ? .ready : .missing
        }
        let didCreateWarmup: Bool
        if mediaWarmupBroker.pending(for: key) == nil {
            guard let record = reserveMediaWarmupSlot(key: key, bvid: bvid, countsAgainstFullBudget: true) else { return .missing }
            didCreateWarmup = true
            let owner = UUID(), scope = key.request.scope
            let task = Task(priority: .userInitiated) {
                async let prebuild = Self.prebuildPlayableManifest(
                    source, bvid: bvid, durationHint: durationHint, cdnPreference: cdnPreference, buildsBridge: true,
                    waitsForDemuxWarmup: false)
                async let packets = Self.warmStartupPackets(source, bvid: bvid, cdnPreference: cdnPreference)
                let (didPrebuild, packetWarmup) = await (prebuild, packets)
                let didWarmPackets = packetWarmup.isReady
                let didComplete = didPrebuild && didWarmPackets
                guard self.finishMediaWarmup(key, owner: owner, scope: scope, didWarm: didComplete) else { return }
                await PlayerMetricsLog.record(.manifestStage, metricsID: bvid,
                    message: "startupPrebuild=\(didPrebuild ? "ready" : "skip") variant=q\(variant.quality)")
                await PlayerMetricsLog.record(
                    .manifestStage, metricsID: bvid, message:
                        "startupRanges=\(didWarmPackets ? "ready" : "skip") packets=\(packetWarmup.diagnosticState) variant=q\(variant.quality)"
                )
            }
            mediaWarmupBroker.start(key: key, owner: owner, task: task, demand: true, context: record)
        } else { didCreateWarmup = false }
        let effectiveTimeout =
            didCreateWarmup ? timeout : Self.joinedStartupPackageWarmupWait(for: variant, requestedTimeout: timeout)
        let message = [
            "startupPrebuild=\(didCreateWarmup ? "queued" : "join")", "variant=q\(variant.quality)",
            "targetQ=q\(targetPreferredQuality)", "cdnPreference=\(cdnPreference.cacheKey)", "key=exact",
            "wait=\(Int((effectiveTimeout * 1000).rounded()))ms", ].joined(separator: " ")
        if effectiveTimeout <= 0 {
            // Snapshot while the actor still owns this request. No suspension
            // can let a fast finishing task turn an admitted warmup into a miss.
            let result = startupPackageResultWithoutWaiting(key: key)
            Self.recordStartupPackageAdmissionWithoutWaiting(bvid: bvid, message: message)
            return result
        }
        await PlayerMetricsLog.record(.manifestStage, metricsID: bvid, message: message)
        return await waitForStartupPackageWarmup(key: key, timeout: effectiveTimeout)
    }
    @discardableResult func warmVariantAroundSeek(_ variant: PlayVariant, bvid: String, cid: Int, page: Int?,
        playbackTime: TimeInterval, timeout: TimeInterval = 0.9) async -> Bool {
        guard let source = PlayableMediaWarmupSource(variant: variant), playbackTime.isFinite, playbackTime > 0 else {
            return false
        }
        _ = currentScopeToken()
        let seekBucket = Int(max(0, playbackTime) / 30)
        let key = WarmupKey(request: requestKey(bvid: bvid, cid: cid, page: page),
            kind: .seek(bucket: seekBucket, quality: variant.quality, source: source.identity))
        trimExpiredMediaWarmups()
        if mediaWarmupCache[key] != nil { return true }
        return await runTimedMediaWarmup(
            key: key, timeout: timeout,
            operation: { await Self.warmPlayableMedia(source, bvid: bvid, around: playbackTime) })
    }
    private func runTimedMediaWarmup(key: WarmupKey, timeout: TimeInterval,
        operation: @escaping @Sendable () async -> Bool) async -> Bool {
        let scope = key.request.scope
        guard validatedScope(scope) != nil else { return false }
        let warmupTask = Task(priority: .userInitiated) { await operation() }
        let finished = await withTaskCancellationHandler {
            await PendingTaskDeadline.finishes(warmupTask, within: UInt64(max(timeout, 0) * 1_000_000_000))
        } onCancel: { warmupTask.cancel() }
        guard finished, validatedScope(scope) != nil else {
            warmupTask.cancel()
            return false
        }
        let didWarm = await warmupTask.value
        guard validatedScope(scope) != nil else { return false }
        if didWarm { markMediaWarmupReady(key) }
        return didWarm
    }
    func cancelAll() {
        clearPlayURLTasksAndState()
        detailBroker.cancelAllPending()
        speculativeCandidate = nil
        cancelMediaWarmups(clearCache: true)
    }
    func clearPlayURLCache(clearsDetails: Bool = false) {
        scopeGeneration += 1
        if clearsDetails { clearScopedDetails() }
        else { speculativeCandidate = nil }
        startupBroker.clearReady()
        clearPlayURLTasksAndState()
        cancelMediaWarmups(clearCache: false)
        mediaWarmupCache.removeAll()
    }
    func clearAll() async {
        await clearMemoryCache()
    }
    func clearMemoryCache() async {
        speculationPressureUntil = Date().addingTimeInterval(StartupSpeculationPolicy.pressureCooldown)
        clearPlayURLCache(clearsDetails: true)
        cloudHistoryBroker.clearReady()
        relatedEarlyPlayURLPrefetchTraces.removeAll()
        relatedStartupPackageWarmupTraces.removeAll()
        #if DEBUG
            relatedRowPlayURLPrefetchAttempts.removeAll()
            relatedRowPlayURLPrefetchAttemptOrder.removeAll()
        #endif
        await relatedBroker.invalidate()
    }
    private func clearPlayURLTasksAndState() { startupBroker.cancelAllPending() }
    func invalidatePlayURLCache(for bvid: String, cid: Int? = nil) {
        guard !bvid.isEmpty else { return }
        if cid == nil {
            relatedEarlyPlayURLPrefetchTraces[bvid] = nil
            relatedStartupPackageWarmupTraces[bvid] = nil
        }
        for key in startupBroker.allKeys where key.bvid == bvid && (cid == nil || key.cid == cid) {
            startupBroker.remove(key)
        }
    }
    func invalidatePerformanceTestCaches(for bvid: String) async {
        guard !bvid.isEmpty else { return }
        invalidatePlayURLCache(for: bvid)
        detailBroker.cancel(bvid)
        detailCache[bvid] = nil
        for key in mediaWarmupBroker.pendingKeys where mediaWarmupBroker.pending(for: key)?.context?.bvid == bvid {
            mediaWarmupBroker.cancel(key)
            mediaWarmupCache[key] = nil
        }
        if focusedPlaybackBVID == bvid {
            focusedPlaybackBVID = nil
            focusedPlaybackUntil = nil
        }
        await relatedBroker.invalidate(mediaID: bvid)
    }
    func performanceTestMediaURLs(for bvid: String) -> Set<String> {
        var urls = Set<String>()
        for (key, entry) in startupBroker.readyEntries where key.bvid == bvid {
            urls.formUnion(entry.value.data.playbackMediaURLStrings)
        }
        return urls
    }
    func cancelMediaWarmups(clearCache: Bool = false) {
        mediaWarmupBroker.cancelAllPending()
        if clearCache {
            mediaWarmupCache.removeAll()
            Task { await LocalHLSBridge.clearWarmupCache() }
        }
    }
    func cancelMediaWarmups(except video: VideoItem) {
        guard !video.bvid.isEmpty else {
            cancelMediaWarmups(clearCache: false)
            return
        }
        for key in mediaWarmupBroker.pendingKeys where key.request.bvid != video.bvid {
            mediaWarmupBroker.cancel(key)
        }
    }
    func prioritizePlayback(for video: VideoItem, expectedAccountScope: String? = nil,
        rootDemandLease: RootPlaybackDemandFence.Lease? = nil,
        requestedAt: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard !Task.isCancelled, requestedAt >= latestPlaybackPriorityUptime,
              !video.bvid.isEmpty, admissionScope(for: expectedAccountScope) != nil else { return }
        latestPlaybackPriorityUptime = requestedAt
        if let candidate = speculativeCandidate, candidate.bvid != video.bvid { cancelOrdinarySpeculation(for: candidate.bvid) }
        speculativeCandidate = nil
        focusedPlaybackBVID = video.bvid
        focusedPlaybackUntil = Date().addingTimeInterval(5)
        for key in startupBroker.pendingKeys where key.bvid != video.bvid { startupBroker.cancel(key) }
        for key in detailBroker.pendingKeys where key != video.bvid { detailBroker.cancel(key) }
        cancelMediaWarmups(except: video)
        promoteStartupWarmupIfPossible(for: video, rootDemandLease: rootDemandLease, requestedAt: requestedAt)
    }
    private func promoteStartupWarmupIfPossible(for video: VideoItem, rootDemandLease: RootPlaybackDemandFence.Lease? = nil, requestedAt: TimeInterval) {
        guard let cid = video.cid else { return }
        let preferredQuality = defaultPreferredQuality
        let targetQuality = defaultTargetPreferredQuality ?? preferredQuality
        let cdn = defaultCDNPreference
        promoteCachedStartupWarmupIfPossible(bvid: video.bvid, cid: cid, page: nil, preferredQuality: preferredQuality,
            targetPreferredQuality: targetQuality, cdnPreference: cdn, source: "focusCache")
        guard let task = matchingPendingPlayURLTask(
            bvid: video.bvid, cid: cid, page: nil, preferredQuality: preferredQuality)
        else { return }
        let scope = currentScopeToken()
        Task(priority: .userInitiated) { [task, bvid = video.bvid] in
            guard await task.value != nil, requestedAt == self.latestPlaybackPriorityUptime,
                  self.validatedScope(scope) != nil else { return }
            let promote = {
                self.promoteCachedStartupWarmupIfPossible(
                    bvid: bvid, cid: cid, page: nil, preferredQuality: preferredQuality,
                    targetPreferredQuality: targetQuality, cdnPreference: cdn, source: "focusPending")
            }
            if let rootDemandLease { rootDemandLease.performIfCurrent(promote) } else { promote() }
        }
    }
    private func promoteCachedStartupWarmupIfPossible(
        bvid: String, cid: Int, page: Int?, preferredQuality: Int?, targetPreferredQuality: Int?,
        cdnPreference: PlaybackCDNPreference, source: String) {
        guard isFocusedPlayback(bvid),
            let data = cachedPlayablePlayURL(for: bvid, cid: cid, page: page, preferredQuality: preferredQuality)
        else { return }
        scheduleStartupPackageWarmup(data, bvid: bvid, cid: cid, preferredQuality: preferredQuality,
            targetPreferredQuality: targetPreferredQuality, page: page, cdnPreference: cdnPreference,
            mediaWarmupMode: .full, delay: 0)
        PlayerMetricsLog.logger.info(
            "playInfoStartupWarmupPromote bvid=\(bvid, privacy: .public) cid=\(cid, privacy: .public) preferred=\(preferredQuality ?? 0, privacy: .public) source=\(source, privacy: .public)"
        )
        Task { @MainActor in
            PlayerMetricsLog.record(
                .manifestStage, metricsID: bvid, message: "startupPromote=\(source) q\(preferredQuality ?? 0)")
        }
    }
    private func shouldAllowPreload(bvid: String, priority: TaskPriority) -> Bool {
        guard priority != .userInitiated, let focusedPlaybackBVID, let focusedPlaybackUntil else { return true }
        if Date() >= focusedPlaybackUntil {
            self.focusedPlaybackBVID = nil
            self.focusedPlaybackUntil = nil
            return true
        }
        return bvid == focusedPlaybackBVID
    }
    private nonisolated static func trimTimedMap<K: Hashable, V>(
        _ map: inout [K: V], maxCount: Int, keep: (V) -> Bool, date: (V) -> Date) {
        map = map.filter { keep($0.value) }
        guard map.count > maxCount else { return }
        let keptKeys = Set(map.sorted { date($0.value) > date($1.value) }.prefix(maxCount).map(\.key))
        map = map.filter { keptKeys.contains($0.key) }
    }
    private func trimRelatedEarlyPlayURLPrefetchTraces() {
        let cutoff = Date().addingTimeInterval(-relatedTraceTTL)
        Self.trimTimedMap(
            &relatedEarlyPlayURLPrefetchTraces, maxCount: maxRelatedTraceCount, keep: { $0.startedAt >= cutoff },
            date: \.startedAt)
    }
    private func trimRelatedStartupPackageWarmupTraces() {
        let cutoff = Date().addingTimeInterval(-relatedTraceTTL)
        Self.trimTimedMap(
            &relatedStartupPackageWarmupTraces, maxCount: maxRelatedTraceCount, keep: { $0.startedAt >= cutoff },
            date: \.startedAt)
    }
    @discardableResult private func finishMediaWarmup(_ key: WarmupKey, owner: UUID, scope: ScopeToken, didWarm: Bool) -> Bool {
        guard mediaWarmupBroker.owns(key, owner: owner) else { return false }
        guard validatedScope(scope) != nil else {
            mediaWarmupBroker.finish(key, owner: owner)
            return false
        }
        mediaWarmupBroker.finish(key, owner: owner)
        if didWarm { markMediaWarmupReady(key) } else { trimMediaWarmupCacheIfNeeded() }
        return true
    }
    private func markMediaWarmupReady(_ key: WarmupKey) {
        mediaWarmupCache[key] = Date()
        trimMediaWarmupCacheIfNeeded()
    }
    private var activeFullMediaWarmupCount: Int {
        mediaWarmupBroker.pendingKeys.filter { mediaWarmupBroker.pending(for: $0)?.context?.countsAgainstFullBudget == true }.count
    }
    private func reserveMediaWarmupSlot(key: WarmupKey, bvid: String, countsAgainstFullBudget: Bool) -> MediaWarmupRecord? {
        guard key.request.isAdmissible, validatedScope(key.request.scope) != nil else { return nil }
        let record = MediaWarmupRecord(bvid: bvid, countsAgainstFullBudget: countsAgainstFullBudget, startedAt: Date())
        guard countsAgainstFullBudget else { return record }
        let budget = Self.mediaWarmupBudget()
        let isProtected = isFocusedPlayback(bvid)
        enforceMediaWarmupBudget(budget)
        if !isProtected && !budget.allowsBackgroundFullWarmup {
            logMediaWarmupBudgetDecision("skip", key: key, bvid: bvid, reason: budget.reason)
            return nil
        }
        if activeFullMediaWarmupCount >= budget.maximumFullWarmups, isProtected {
            cancelOldestBackgroundFullWarmup(reason: "focusedPlayback")
        }
        guard activeFullMediaWarmupCount < budget.maximumFullWarmups else {
            logMediaWarmupBudgetDecision("skip", key: key, bvid: bvid, reason: "fullWarmupBudget")
            return nil
        }
        return record
    }
    private func enforceMediaWarmupBudget(_ budget: MediaWarmupBudget) {
        if !budget.allowsBackgroundFullWarmup {
            for key in mediaWarmupBroker.pendingKeys {
                if let record = mediaWarmupBroker.pending(for: key)?.context,
                    record.countsAgainstFullBudget && !isFocusedPlayback(record.bvid) {
                    cancelMediaWarmup(key: key, reason: budget.reason)
                }
            }
        }
        while activeFullMediaWarmupCount > budget.maximumFullWarmups {
            guard cancelOldestBackgroundFullWarmup(reason: "fullWarmupBudget") else { break }
        }
    }
    @discardableResult private func cancelOldestBackgroundFullWarmup(reason: String) -> Bool {
        let candidates = mediaWarmupBroker.pendingKeys.compactMap { key -> (WarmupKey, MediaWarmupRecord)? in
            guard let record = mediaWarmupBroker.pending(for: key)?.context,
                  record.countsAgainstFullBudget && !isFocusedPlayback(record.bvid) else { return nil }
            return (key, record)
        }
        guard let candidate = candidates.min(by: { $0.1.startedAt < $1.1.startedAt }) else { return false }
        cancelMediaWarmup(key: candidate.0, reason: reason)
        return true
    }
    private func cancelMediaWarmup(key: WarmupKey, reason: String) {
        mediaWarmupBroker.cancel(key)
        logMediaWarmupBudgetDecision("cancel", key: key, bvid: nil, reason: reason)
    }
    private func isFocusedPlayback(_ bvid: String) -> Bool {
        guard focusedPlaybackBVID == bvid, let focusedPlaybackUntil else { return false }
        if Date() < focusedPlaybackUntil { return true }
        self.focusedPlaybackBVID = nil
        self.focusedPlaybackUntil = nil
        return false
    }
    private func logMediaWarmupBudgetDecision(_ action: String, key: WarmupKey?, bvid: String?, reason: String) {
        PlayerMetricsLog.logger.info(
            "mediaWarmupBudget action=\(action, privacy: .public) reason=\(reason, privacy: .public) bvid=\(bvid ?? "-", privacy: .public) key=\(key?.request.bvid ?? "-", privacy: .public)"
        )
    }
    private func normalizedPage(_ page: Int?) -> Int? { (page ?? 0) > 1 ? page : nil }
    private nonisolated static func playURLCodecCachePolicyToken(preferredQuality: Int?,
        preference: VideoCodecPreference = VideoCodecPreference.stored()) -> String {
        let policy = preferredQuality == 126
            ? "dolbyAutoStrictV4" : (preference.codecOrder.first == .av1 && PlaybackCodecPolicy.canDecodeAV1
                ? "av1FirstHardwareV1" : "hevcFirstV2")
        return "codec-\(preference.rawValue)-\(policy)"
    }
    private func requestKey(bvid: String, cid: Int?, page: Int?, preferredQuality: Int? = nil,
        scope: ScopeToken? = nil) -> RequestKey {
        RequestKey(bvid: bvid, cid: cid, page: page, preferredQuality: preferredQuality,
            codecPolicy: Self.playURLCodecCachePolicyToken(preferredQuality: preferredQuality), scope: scope ?? boundScopeToken())
    }
    private func pendingRequestKeys(bvid: String, cid: Int, page: Int?, preferredQuality: Int?,
        scope: ScopeToken? = nil) -> [RequestKey] {
        // All aliases are a single same-turn projection. Reuse one captured
        // preference and scope instead of four reads of app settings/network.
        let captured = scope ?? boundScopeToken()
        let preference = VideoCodecPreference.stored()
        let requestedCodec = Self.playURLCodecCachePolicyToken(preferredQuality:preferredQuality,preference:preference)
        let defaultCodec = preferredQuality == nil ? requestedCodec
            : Self.playURLCodecCachePolicyToken(preferredQuality:nil,preference:preference)
        func key(_ page: Int?, quality: Int?, codec: String) -> RequestKey {
            RequestKey(bvid:bvid,cid:cid,page:page,preferredQuality:quality,codecPolicy:codec,scope:captured)
        }
        var keys = [key(page,quality:preferredQuality,codec:requestedCodec),key(page,quality:nil,codec:defaultCodec)]
        if page != nil {
            keys.append(key(nil,quality:preferredQuality,codec:requestedCodec))
            keys.append(key(nil,quality:nil,codec:defaultCodec))
        }
        var seen = Set<RequestKey>()
        return keys.filter { seen.insert($0).inserted }
    }
    private func shouldSkipStartupPackageWarmupForMPV(
        _ data: PlayURLData, preferredQuality: Int?, cdnPreference: PlaybackCDNPreference
    ) -> Bool {
        let enginePreference = PlaybackEnginePreference.stored()
        guard enginePreference == .mpv else { return false }
        let selectedVariant = Self.preferredPlayableVariant(
            in: data.playVariants(cdnPreference: cdnPreference), preferredQuality: preferredQuality)
        let isHDRorDolby = selectedVariant.map {
            $0.dynamicRange.isHDR || $0.videoStream?.isDolbyVisionVideoCodec == true
        } ?? false
        return StartupMediaWarmupGatePolicy.shouldSkipLocalHLSWarmup(
            enginePreference: enginePreference,
            isAirPlayRouteActive: DLNACastSessionManager.isAirPlayRouteActiveSnapshot,
            isHDRorDolby: isHDRorDolby)
    }
    private func scheduleStartupPackageWarmup(_ data: PlayURLData, bvid: String, cid: Int, preferredQuality: Int?,
        targetPreferredQuality: Int?, page: Int?, cdnPreference: PlaybackCDNPreference,
        mediaWarmupMode: VideoPreloadMediaWarmupMode, delay: TimeInterval = 0) {
        if shouldSkipStartupPackageWarmupForMPV(data, preferredQuality: preferredQuality, cdnPreference: cdnPreference) {
            PlayerMetricsLog.logger.info(
                "playInfoStartupWarmupSkipped reason=skippedDirectMPV bvid=\(bvid, privacy: .public) preferred=\(preferredQuality ?? 0, privacy: .public)"
            )
            return
        }
        let routePlanOnly =
            mediaWarmupMode.isRoutePlanOnly || shouldUseRoutePlanOnlyStartupWarmup(for: bvid, delay: delay)
            || shouldDowngradeStartupWarmupToRoutePlan(bvid: bvid)
        guard cid > 0, let source = Self.startupMediaSource(data, preferredQuality: preferredQuality,
            cdnPreference: cdnPreference) else { return }
        let key = startupWarmupKey(bvid: bvid, cid: cid, page: page, preferredQuality: preferredQuality,
            targetPreferredQuality: targetPreferredQuality, cdnPreference: cdnPreference, routePlanOnly: routePlanOnly,
            source: source.identity)
        trimExpiredMediaWarmups()
        guard mediaWarmupBroker.pending(for: key) == nil, mediaWarmupCache[key] == nil,
            let record = reserveMediaWarmupSlot(key: key, bvid: bvid, countsAgainstFullBudget: !routePlanOnly)
        else { return }
        let priority: TaskPriority = delay <= 0 ? .userInitiated : .utility
        PlayerMetricsLog.logger.info(
            "playInfoStartupWarmupScheduled bvid=\(bvid, privacy: .public) mode=\(routePlanOnly ? "routePlanOnly" : "full", privacy: .public) preferred=\(preferredQuality ?? 0, privacy: .public) target=\(targetPreferredQuality ?? 0, privacy: .public) delayMs=\(Int((delay * 1000).rounded()), privacy: .public)"
        )
        let owner = UUID(), scope = key.request.scope
        let task = Task(priority: priority) {
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            guard !Task.isCancelled else {
                self.finishMediaWarmup(key, owner: owner, scope: scope, didWarm: false)
                return
            }
            async let prebuild = Self.prebuildPlayableManifest(source, bvid: bvid,
                durationHint: data.dash?.duration.map(TimeInterval.init), cdnPreference: cdnPreference,
                buildsBridge: !routePlanOnly, waitsForDemuxWarmup: false)
            async let packets: HLSStartupPacketWarmupResult? = {
                guard !routePlanOnly, !Task.isCancelled else { return nil }
                return await Self.warmStartupPackets(
                    source, bvid: bvid, cdnPreference: cdnPreference)
            }()
            let (didPrebuild, packetWarmup) = await (prebuild, packets)
            let didWarmPackets = packetWarmup?.isReady == true
            let didComplete = didPrebuild && didWarmPackets
            guard self.finishMediaWarmup(key, owner: owner, scope: scope, didWarm: didComplete) else { return }
            let packetState = routePlanOnly ? "deferred" : (packetWarmup?.diagnosticState ?? "video=skip audio=skip")
            let rangeState = didWarmPackets ? "ready" : (routePlanOnly ? "deferred" : "skip")
            await PlayerMetricsLog.record(.manifestStage, metricsID: bvid,
                message: "startupPackage routePlan=\(didPrebuild ? "ready" : "skip") ranges=\(rangeState) packets=\(packetState)"
            )
            PlayerMetricsLog.logger.info(
                "playInfoStartupWarmupComplete bvid=\(bvid, privacy: .public) mode=\(routePlanOnly ? "routePlanOnly" : "full", privacy: .public) routePlan=\(didPrebuild ? "ready" : "skip", privacy: .public) ranges=\(rangeState, privacy: .public) packets=\(packetState, privacy: .public)"
            )
        }
        mediaWarmupBroker.start(key: key, owner: owner, task: task, demand: priority == .userInitiated, context: record)
    }
    private func startupWarmupKey(bvid: String, cid: Int, page: Int?, preferredQuality: Int?,
        targetPreferredQuality: Int?, cdnPreference: PlaybackCDNPreference, routePlanOnly: Bool, source: String, scope: ScopeToken? = nil) -> WarmupKey {
        WarmupKey(request: requestKey(bvid: bvid, cid: cid, page: page, preferredQuality: preferredQuality, scope: scope),
            kind: .startup(targetQuality: targetPreferredQuality, cdnKey: cdnPreference.cacheKey, routePlanOnly: routePlanOnly,
                source: source))
    }
    private struct PendingMediaWarmupRequest: Sendable {
        let targetPreferredQuality: Int?
        let cdnPreference: PlaybackCDNPreference
        let mediaWarmupMode: VideoPreloadMediaWarmupMode
        let mediaWarmupDelay: TimeInterval
    }
    private func shouldUseRoutePlanOnlyStartupWarmup(for bvid: String, delay: TimeInterval) -> Bool {
        delay > 0.2 && isFocusedPlayback(bvid)
    }
    private func shouldDowngradeStartupWarmupToRoutePlan(bvid: String) -> Bool {
        let budget = Self.mediaWarmupBudget()
        let isProtected = isFocusedPlayback(bvid)
        enforceMediaWarmupBudget(budget)
        if !isProtected && !budget.allowsBackgroundFullWarmup {
            logMediaWarmupBudgetDecision("downgrade", key: nil, bvid: bvid, reason: budget.reason)
            return true
        }
        if !isProtected && activeFullMediaWarmupCount >= budget.maximumFullWarmups {
            logMediaWarmupBudgetDecision("downgrade", key: nil, bvid: bvid, reason: "fullWarmupBudget")
            return true
        }
        return false
    }
    private nonisolated static func joinedStartupPackageWarmupWait(
        for variant: PlayVariant, requestedTimeout: TimeInterval) -> TimeInterval {
        guard requestedTimeout > 0 else { return 0 }
        let maxWait: TimeInterval = videoCodecFamily(variant) == "av1"
            ? (PlaybackEnvironment.current.shouldPreferConservativePlayback ? 0.34 : 0.84)
            : (requestedTimeout > 0.14 ? 0.32 : 0.14)
        return min(requestedTimeout, maxWait)
    }
    private func scheduleMediaWarmup(_ source: PlayableMediaWarmupSource, bvid: String, key: WarmupKey,
        delay: TimeInterval = 0) {
        trimExpiredMediaWarmups()
        guard mediaWarmupBroker.pending(for: key) == nil, mediaWarmupCache[key] == nil,
            let record = reserveMediaWarmupSlot(key: key, bvid: bvid, countsAgainstFullBudget: true)
        else { return }
        let priority: TaskPriority = delay <= 0 ? .userInitiated : .utility
        let owner = UUID(), scope = key.request.scope
        let task = Task(priority: priority) {
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            guard !Task.isCancelled else {
                self.finishMediaWarmup(key, owner: owner, scope: scope, didWarm: false)
                return
            }
            let didWarm = await Self.warmPlayableMedia(source, bvid: bvid)
            self.finishMediaWarmup(key, owner: owner, scope: scope, didWarm: didWarm)
        }
        mediaWarmupBroker.start(key: key, owner: owner, task: task, demand: priority == .userInitiated, context: record)
    }
    private func trimPlayURLCacheIfNeeded() {
        trimStartupRetention(otherTTL:cachedPlayURLTTL,capacity:maxCachedPlayURLCount)
    }
    private func trimStartupRetention(otherTTL:TimeInterval,capacity:Int?=nil,now:Date=Date()){
        for eviction in startupBroker.trimStartupReady(now:now,otherTTL:otherTTL,absoluteCapacity:capacity)
            where eviction.retentionClass != .other {
            PlayerMetricsLog.logger.info("startupRetentionEvicted bvid=\(eviction.key.bvid,privacy:.public) lane=\(eviction.retentionClass.rawValue,privacy:.public) reason=\(eviction.reason.rawValue,privacy:.public)")
        }
    }
    #if DEBUG
        func relatedRowPlayURLPrefetchStateAtClick(bvid: String, cid: Int, page: Int?, preferredQuality: Int?,
            relatedTraceID: String? = nil, clickAt: CFTimeInterval? = nil, stateBeforePreload: String? = nil,
            relatedPreloadSource: String? = nil) async -> String {
            trimRelatedRowPlayURLPrefetchAttempts()
            let timestamp = clickAt ?? CACurrentMediaTime()
            let normalizedPage = normalizedPage(page)
            let codecPolicy = Self.playURLCodecCachePolicyToken(preferredQuality: preferredQuality)
            let candidateKeys = pendingRequestKeys(
                bvid: bvid, cid: cid, page: normalizedPage, preferredQuality: preferredQuality)
            let exactAttempts = relatedRowPlayURLPrefetchAttempts.values.filter { attempt in
                if let relatedTraceID { return attempt.id == relatedTraceID }
                return attempt.bvid == bvid && attempt.cid == cid && attempt.preferredQuality == preferredQuality
                    && attempt.codecPolicy == codecPolicy && candidateKeys.contains(attempt.cacheKey)
            }.sorted { $0.scheduledAt > $1.scheduledAt }
            if let attempt = exactAttempts.first {
                let identityMatches = attempt.bvid == bvid && attempt.cid == cid
                let qualityMatches = attempt.preferredQuality == preferredQuality
                let codecMatches = attempt.codecPolicy == codecPolicy
                let pendingKey = candidateKeys.first { startupBroker.pending(for: $0) != nil }
                let cachedData = cachedPlayURL(
                    for: bvid, cid: cid, page: normalizedPage, preferredQuality: preferredQuality)
                let reason: String
                if !identityMatches {
                    reason = "prefetchMissDifferentIdentity"
                } else if !qualityMatches {
                    reason = "prefetchMissDifferentQuality"
                } else if !codecMatches {
                    reason = "prefetchMissDifferentCodec"
                } else if pendingKey != nil {
                    reason = "prefetchStillRunningAtClick"
                } else if cachedData != nil {
                    reason = attempt.state == "cacheAlreadyPresent" ? "cachePredatesRelatedPrefetch"
                        : (attempt.state == "joinedPending" ? "relatedPrefetchJoinedExistingRequest" : "none")
                } else if attempt.state == "failed" || attempt.state == "cancelled" {
                    reason = "prefetchDidNotProduceCache"
                } else if attempt.state == "completedUncached" {
                    reason = "playURLNotReusable"
                } else if let cacheExpiresAt = attempt.cacheExpiresAt, timestamp >= cacheExpiresAt {
                    reason = "prefetchExpired"
                } else if attempt.state == "completed" || attempt.state == "cacheAlreadyPresent" {
                    reason = "cacheMissingBeforeExpiry"
                } else { reason = "prefetchNotReady" }
                let eventState = reason == "cacheMissingBeforeExpiry" ? "evicted" : attempt.state
                let state = RelatedPrefetchDiagnostics.stateAtClick(
                    storedState: eventState, scheduledAt: attempt.scheduledAt, startedAt: attempt.startedAt,
                    completedAt: attempt.completedAt, clickAt: timestamp, cacheExpiresAt: attempt.cacheExpiresAt
                ).rawValue
                let lead = RelatedPrefetchDiagnostics.leadMilliseconds(startedAt: attempt.startedAt, clickAt: timestamp)
                let consume = RelatedPrefetchDiagnostics.consumeResult(
                    cacheSource: identityMatches && qualityMatches && codecMatches
                        ? (pendingKey != nil ? "pendingCache" : (cachedData != nil ? "completedCache" : nil)) : nil,
                    stateAtClick: RelatedPrefetchClickState(rawValue: state) ?? .unknown, missReason: reason
                ).rawValue
                await PlayerMetricsLog.recordRelatedCandidateClickResolution(
                    traceID: attempt.id, stateAtClick: state, consumeResult: consume,
                    leadBucket: RelatedPrefetchDiagnostics.leadBucket(for: lead), qualityMatch: qualityMatches,
                    codecPolicyMatch: codecMatches, preloadSource: attempt.preloadSource, at: timestamp)
                return relatedRowPrefetchClickSummary(
                    attempt: attempt, state: state, reason: reason, requestedQuality: preferredQuality,
                    requestedCodecPolicy: codecPolicy, leadMilliseconds: lead, consumeResult: consume)
            }
            if let relatedTraceID {
                let clickState: RelatedPrefetchClickState =
                    switch stateBeforePreload {
                    case "notScheduled", "visible", "selected": .notScheduled
                    default: stateBeforePreload.flatMap(RelatedPrefetchClickState.init(rawValue:)) ?? .unknown
                    }
                let missReason: String =
                    switch clickState {
                    case .notScheduled: "prefetchNotScheduled"
                    case .failed, .cancelled: "prefetchDidNotProduceCache"
                    case .completedUncached: "playURLNotReusable"
                    case .expired: "prefetchExpired"
                    case .evicted: "cacheMissingBeforeExpiry"
                    default: "prefetchNotReady"
                    }
                let consumeResult = RelatedPrefetchDiagnostics.consumeResult(
                    cacheSource: nil, stateAtClick: clickState, missReason: missReason).rawValue
                await PlayerMetricsLog.recordRelatedCandidateClickResolution(
                    traceID: relatedTraceID, stateAtClick: clickState.rawValue, consumeResult: consumeResult,
                    leadBucket: "unknown", qualityMatch: nil, codecPolicyMatch: nil,
                    preloadSource: relatedPreloadSource ?? "relatedRow", at: timestamp)
                return ["prefetchID=\(relatedTraceID)", "stateAtClick=\(clickState.rawValue)",
                    "missReason=\(missReason)", "prefetchSource=\(relatedPreloadSource ?? "relatedRow")",
                    "prefetchQ=0", "clickQ=\(preferredQuality ?? 0)", "prefetchCodec=unknown",
                    "clickCodec=\(codecPolicy)", "prefetchLeadTimeAtClickMs=-", "prefetchLeadTimeBucket=unknown",
                    "consumeResult=\(consumeResult)"].joined(separator: " ")
            }
            let candidates = relatedRowPlayURLPrefetchAttempts.values.filter { $0.bvid == bvid }.sorted {
                $0.scheduledAt > $1.scheduledAt
            }
            let sameCIDAndQuality = candidates.first { $0.cid == cid && $0.preferredQuality == preferredQuality }
            let sameCID = candidates.first { $0.cid == cid }
            let sameQuality = candidates.first { $0.preferredQuality == preferredQuality }
            let (mismatch, reason): (RelatedRowPlayURLPrefetchAttempt?, String) =
                if let sameCIDAndQuality, sameCIDAndQuality.codecPolicy != codecPolicy {
                    (sameCIDAndQuality, "prefetchMissDifferentCodec")
                } else if let sameCID, sameCID.preferredQuality != preferredQuality {
                    (sameCID, "prefetchMissDifferentQuality")
                } else if let sameQuality, sameQuality.cid != cid {
                    (sameQuality, "prefetchMissDifferentCID")
                } else { (nil, "prefetchNotStarted") }
            guard let mismatch else {
                return
                    "stateAtClick=notScheduled missReason=\(reason) clickQ=\(preferredQuality ?? 0) clickCodec=\(codecPolicy) consumeResult=missNoPrefetch"
            }
            return relatedRowPrefetchClickSummary(
                attempt: mismatch, state: "mismatch", reason: reason, requestedQuality: preferredQuality,
                requestedCodecPolicy: codecPolicy, leadMilliseconds: nil,
                consumeResult: RelatedPrefetchDiagnostics.consumeResult(
                    cacheSource: nil, stateAtClick: .notScheduled, missReason: reason
                ).rawValue)
        }
        private func relatedRowPrefetchClickSummary(attempt: RelatedRowPlayURLPrefetchAttempt, state: String,
            reason: String, requestedQuality: Int?, requestedCodecPolicy: String, leadMilliseconds: Double?,
            consumeResult: String) -> String {
            ["prefetchID=\(attempt.id)", "stateAtClick=\(state)", "missReason=\(reason)",
                "prefetchSource=\(attempt.preloadSource)", "prefetchQ=\(attempt.preferredQuality ?? 0)",
                "clickQ=\(requestedQuality ?? 0)", "prefetchCodec=\(attempt.codecPolicy)",
                "clickCodec=\(requestedCodecPolicy)",
                "prefetchLeadTimeAtClickMs=\(leadMilliseconds.map { String(Int($0.rounded())) } ?? "-")",
                "prefetchLeadTimeBucket=\(RelatedPrefetchDiagnostics.leadBucket(for: leadMilliseconds))",
                "qualityMatch=\(attempt.preferredQuality.map { $0 == requestedQuality ? "true" : "false" } ?? "unknown")",
                "codecMatch=\(attempt.codecPolicy == requestedCodecPolicy ? "true" : "false")",
                "consumeResult=\(consumeResult)"].joined(separator: " ")
        }
        private func beginRelatedRowPlayURLPrefetchAttempt(
            id: String, bvid: String, cid: Int, page: Int?, preferredQuality: Int?, preloadSource: String = "relatedRow"
        ) -> RelatedRowPlayURLPrefetchAttempt {
            trimRelatedRowPlayURLPrefetchAttempts()
            let codecPolicy = Self.playURLCodecCachePolicyToken(preferredQuality: preferredQuality)
            let expectedCacheKey = requestKey(bvid: bvid, cid: cid, page: page, preferredQuality: preferredQuality)
            if let existing = relatedRowPlayURLPrefetchAttempts[id], existing.cacheKey == expectedCacheKey,
                existing.codecPolicy == codecPolicy {
                let cacheIsReusable =
                    cachedPlayURL(for: bvid, cid: cid, page: page, preferredQuality: preferredQuality) != nil
                    && !cachedPlayURLMissingPreferredQuality(
                        for: bvid, cid: cid, page: page, preferredQuality: preferredQuality)
                if startupBroker.pending(for: expectedCacheKey) != nil || cacheIsReusable {
                    recordRelatedRowPrefetchEvent(
                        id: id, bvid: bvid, cid: cid, preferredQuality: preferredQuality, state: "observedExisting",
                        reason: "state=\(existing.state) originalSource=\(existing.preloadSource)",
                        preloadSource: preloadSource)
                    return existing
                }
            }
            let attempt = RelatedRowPlayURLPrefetchAttempt(
                id: id, bvid: bvid, cid: cid, preferredQuality: preferredQuality, codecPolicy: codecPolicy,
                cacheKey: expectedCacheKey, startedAt: nil, scheduledAt: CACurrentMediaTime(), completedAt: nil,
                preloadSource: preloadSource, state: "scheduled", cacheExpiresAt: nil)
            relatedRowPlayURLPrefetchAttempts[id] = attempt
            relatedRowPlayURLPrefetchAttemptOrder.removeAll { $0 == id }
            relatedRowPlayURLPrefetchAttemptOrder.append(id)
            recordRelatedRowPrefetchEvent(id: id, bvid: bvid, cid: cid, preferredQuality: preferredQuality,
                state: "scheduled", reason: "codecPolicy=\(attempt.codecPolicy)", preloadSource: attempt.preloadSource)
            return attempt
        }
        private func updateRelatedRowPlayURLPrefetchAttempt(
            id: String, state: String, cacheExpiresAt: Date?, details: String? = nil,
            traceFields: [String: String] = [:]) {
            guard var attempt = relatedRowPlayURLPrefetchAttempts[id] else { return }
            let stateTimestamp = CACurrentMediaTime()
            attempt.state = state
            if state == "running" || state == "joinedPending" {
                attempt.startedAt = attempt.startedAt ?? stateTimestamp
            }
            if ["cacheAlreadyPresent", "completed", "completedUncached", "failed", "cancelled"].contains(state) {
                attempt.completedAt = stateTimestamp
            }
            attempt.cacheExpiresAt = cacheExpiresAt.map { stateTimestamp + max($0.timeIntervalSinceNow, 0) }
            relatedRowPlayURLPrefetchAttempts[id] = attempt
            let elapsedMs = Int(max((CACurrentMediaTime() - attempt.scheduledAt) * 1000, 0).rounded())
            let eventDetails = [
                "elapsedMs=\(elapsedMs)",
                cacheExpiresAt.map { "cacheExpiresInMs=\(Int($0.timeIntervalSinceNow * 1000))" }, details,
            ].compactMap { $0 }.joined(separator: " ")
            recordRelatedRowPrefetchEvent(
                id: id, bvid: attempt.bvid, cid: attempt.cid, preferredQuality: attempt.preferredQuality, state: state,
                reason: eventDetails, preloadSource: attempt.preloadSource)
            let (traceEvent, traceState): (String?, String) =
                switch state {
                case "running", "joinedPending": ("prefetchStarted", "running")
                case "cacheAlreadyPresent", "completed", "completedUncached":
                    ("prefetchCompleted", state == "completedUncached" ? "completedUncached" : "completed")
                case "failed": ("prefetchFailed", "failed")
                case "cancelled": ("prefetchCancelled", "cancelled")
                default: (nil, state)
                }
            if let traceEvent {
                let fields = traceFields.merging(["preloadSource": attempt.preloadSource, "result": state]) { _, new in
                    new
                }
                Task { @MainActor in
                    PlayerMetricsLog.updateRelatedCandidateTrace(
                        traceID: id, event: traceEvent, state: traceState, fields: fields, at: stateTimestamp)
                }
            }
        }
        private func recordRelatedRowPrefetchEvent(id: String, bvid: String, cid: Int?, preferredQuality: Int?,
            state: String, reason: String? = nil, preloadSource: String = "relatedRow") {
            PlayerMetricsLog.diagnostic(
                [
                    "event=relatedPlayURLPrefetch", "traceID=\(id)", "metricsID=\(bvid)", "cid=\(cid ?? 0)",
                    "q=\(preferredQuality ?? 0)", "preloadSource=\(preloadSource)",
                    "monoMs=\(String(format: "%.3f", CACurrentMediaTime() * 1_000))", "state=\(state)",
                    reason.map { "detail=\($0)" },
                ].compactMap { $0 }.joined(separator: " "))
        }
        private func trimRelatedRowPlayURLPrefetchAttempts() {
            let expiry = CACurrentMediaTime() - 20 * 60
            relatedRowPlayURLPrefetchAttempts = relatedRowPlayURLPrefetchAttempts.filter {
                $0.value.scheduledAt >= expiry
            }
            relatedRowPlayURLPrefetchAttemptOrder.removeAll { relatedRowPlayURLPrefetchAttempts[$0] == nil }
            while relatedRowPlayURLPrefetchAttemptOrder.count > 64 {
                relatedRowPlayURLPrefetchAttempts[relatedRowPlayURLPrefetchAttemptOrder.removeFirst()] = nil
            }
        }
    #endif
    private struct CachedPlayURLPayload: Sendable {
        let identity: StartupPlayURLLookupIdentity
        let data: PlayURLData
        let warmProvenance: StartupTapWarmProvenance?
        let publishedAt: CFTimeInterval
    }
    #if DEBUG
        private struct RelatedRowPlayURLPrefetchAttempt: Sendable {
            let id, bvid: String
            let cid: Int
            let preferredQuality: Int?
            let codecPolicy: String
            let cacheKey: RequestKey
            var startedAt: CFTimeInterval?
            let scheduledAt: CFTimeInterval
            var completedAt: CFTimeInterval?
            let preloadSource: String
            var state: String
            var cacheExpiresAt: CFTimeInterval?
        }
    #endif
    private func trimExpiredDetails() {
        let expiry = Date().addingTimeInterval(-cachedDetailTTL)
        detailCache = detailCache.filter { $0.value.date >= expiry }
    }
    private func trimDetailCacheIfNeeded() {
        let expiry = Date().addingTimeInterval(-cachedDetailTTL)
        Self.trimTimedMap(&detailCache, maxCount: maxCachedDetailCount, keep: { $0.date >= expiry }, date: \.date)
    }
    private func trimExpiredMediaWarmups() {
        let expiry = Date().addingTimeInterval(-mediaWarmupTTL)
        mediaWarmupCache = mediaWarmupCache.filter { $0.value >= expiry }
    }
    private func trimMediaWarmupCacheIfNeeded() {
        let expiry = Date().addingTimeInterval(-mediaWarmupTTL)
        Self.trimTimedMap(&mediaWarmupCache, maxCount: maxMediaWarmupCount, keep: { $0 >= expiry }, date: { $0 })
    }
    private nonisolated static func mediaWarmupBudget(environment: PlaybackEnvironment = .current) -> MediaWarmupBudget
    {
        if environment.isLowPowerModeEnabled { return MediaWarmupBudget(maximumFullWarmups: 1, allowsBackgroundFullWarmup: false, reason: "lowPower") }
        if environment.isThermallyElevated { return MediaWarmupBudget(maximumFullWarmups: 1, allowsBackgroundFullWarmup: false, reason: "thermal") }
        switch environment.networkClass {
        case .wifi: return MediaWarmupBudget(maximumFullWarmups: 1, allowsBackgroundFullWarmup: true, reason: "wifi")
        case .unknown: return MediaWarmupBudget(maximumFullWarmups: 1, allowsBackgroundFullWarmup: false, reason: "unknownNetwork")
        case .cellular, .constrained: return MediaWarmupBudget(maximumFullWarmups: 1, allowsBackgroundFullWarmup: false, reason: "constrainedNetwork")
        }
    }
    private struct MediaWarmupBudget: Sendable {
        let maximumFullWarmups: Int
        let allowsBackgroundFullWarmup: Bool
        let reason: String
    }
    private struct MediaWarmupRecord: Sendable {
        let bvid: String
        let countsAgainstFullBudget: Bool
        let startedAt: Date
    }
    private struct CachedVideoDetail {
        let detail: VideoItem
        let date: Date
    }
    private nonisolated static func warmAsset(url: URL) async -> Bool {
        let asset = AVURLAsset(url: url)
        let playable = (try? await asset.load(.isPlayable)) ?? false
        _ = try? await asset.load(.duration)
        return playable
    }
    private nonisolated static func startupMediaSource(_ data: PlayURLData,
        preferredQuality: Int?, cdnPreference: PlaybackCDNPreference) -> PlayableMediaWarmupSource? {
        preferredPlayableVariant(in: data.playVariants(cdnPreference: cdnPreference),
            preferredQuality: preferredQuality).flatMap(PlayableMediaWarmupSource.init(variant:))
    }
    private nonisolated static func bridgedTracks(_ source: PlayableMediaWarmupSource,
        cdnPreference: PlaybackCDNPreference) -> (video: HLSBridgeTrack, audio: HLSBridgeTrack)? {
        guard let vt = source.videoTrack, let at = source.audioTrack, let audioURL = source.audioURL else { return nil }
        return (
            HLSBridgeTrack(
                url: source.videoURL, fallbackURLs: vt.backupPlayURLs(cdnPreference: cdnPreference), stream: vt,
                mediaType: .video, dynamicRange: source.dynamicRange),
            HLSBridgeTrack(
                url: audioURL, fallbackURLs: at.fallbackPlayURLs(cdnPreference: cdnPreference, selectedURL: audioURL),
                stream: at, mediaType: .audio)
        )
    }
    private nonisolated static func prebuildPlayableManifest(
        _ source: PlayableMediaWarmupSource, bvid: String, durationHint: TimeInterval?,
        cdnPreference: PlaybackCDNPreference, buildsBridge: Bool, waitsForDemuxWarmup: Bool = true) async -> Bool {
        guard let pair = bridgedTracks(source, cdnPreference: cdnPreference) else { return false }
        let headers = Self.httpHeaders(referer: "https://www.bilibili.com/video/\(bvid)")
        return buildsBridge ? await LocalHLSBridge.prebuildBridge(
                videoTracks: [pair.video], audioTrack: pair.audio, durationHint: durationHint, headers: headers,
                metricsID: bvid, waitsForDemuxWarmup: waitsForDemuxWarmup)
            : await LocalHLSBridge.prebuildRoutePlan(videoTracks: [pair.video], audioTrack: pair.audio,
                durationHint: durationHint, headers: headers, metricsID: bvid)
    }
    private nonisolated static func warmStartupPackets(
        _ source: PlayableMediaWarmupSource, bvid: String, cdnPreference: PlaybackCDNPreference
    ) async -> HLSStartupPacketWarmupResult {
        guard let pair = bridgedTracks(source, cdnPreference: cdnPreference) else {
            return HLSStartupPacketWarmupResult(videoReady: false, audioReady: false)
        }
        return await LocalHLSBridge.warmStartupPackets(videoTrack: pair.video, audioTrack: pair.audio,
            headers: Self.httpHeaders(referer: "https://www.bilibili.com/video/\(bvid)"))
    }
    private nonisolated static func warmPlayableMedia(
        _ source: PlayableMediaWarmupSource, bvid: String, around playbackTime: TimeInterval? = nil,
        cdnPreference: PlaybackCDNPreference = .automatic) async -> Bool {
        if let videoTrack = source.videoTrack {
            let audioTrack = source.audioTrack.flatMap { track in
                source.audioURL.map {
                    HLSBridgeTrack(url: $0, fallbackURLs: track.backupPlayURLs(cdnPreference: cdnPreference),
                        stream: track, mediaType: .audio)
                }
            }
            return await LocalHLSBridge.warmup(
                videoTrack: HLSBridgeTrack(
                    url: source.videoURL, fallbackURLs: videoTrack.backupPlayURLs(cdnPreference: cdnPreference),
                    stream: videoTrack, mediaType: .video, dynamicRange: source.dynamicRange),
                audioTrack: audioTrack, headers: Self.httpHeaders(referer: "https://www.bilibili.com/video/\(bvid)"),
                around: playbackTime)
        }
        async let videoAssetWarmup = warmAsset(url: source.videoURL)
        if let audioURL = source.audioURL {
            async let audioAssetWarmup = warmAsset(url: audioURL)
            let results = await (videoAssetWarmup, audioAssetWarmup)
            return results.0 || results.1
        }
        return await videoAssetWarmup
    }
    private nonisolated static func preferredPlayableVariant(in variants: [PlayVariant], preferredQuality: Int?)
        -> PlayVariant? {
        let playable = sortedPlayableVariants(variants)
        guard let preferredQuality else { return playable.first }
        return SharedPlaybackVariantSelection.preferredPlayableVariant(in: playable, preferredQuality: preferredQuality)
    }
    private nonisolated static func sortedPlayableVariants(_ variants: [PlayVariant]) -> [PlayVariant] {
        SharedPlaybackVariantSelection.sortedPlayVariants(variants.filter(\.isPlayable), shouldPreferEfficientVideo: false)
    }
    private nonisolated static func videoCodecFamily(_ variant: PlayVariant) -> String? {
        switch variant.videoStream?.codecid {
        case 7: return "avc"
        case 12: return "hevc"
        case 13: return "av1"
        default: break
        }
        let codec = (variant.videoStream?.codecs ?? variant.codec ?? "").lowercased()
        if codec.contains("avc1") || codec.contains("avc3") { return "avc" }
        if codec.contains("hvc1") || codec.contains("hev1") || codec.contains("dvh1") || codec.contains("dvhe") {
            return "hevc"
        }
        return codec.contains("av01") ? "av1" : nil
    }
    private nonisolated static func qualitySummary(_ variants: [PlayVariant]) -> String {
        let summary = variants.filter(\.isPlayable).map { "\($0.quality)\($0.isProgressiveFastStart ? "p" : "d")" }
            .joined(separator: ",")
        return summary.isEmpty ? "-" : summary
    }
    private nonisolated static func httpHeaders(referer: String) -> [String: String] {
        ["User-Agent": BiliURLSessionFactory.mobileUserAgent, "Referer": referer, "Origin": "https://www.bilibili.com",
            "Accept": "*/*", "Accept-Language": "zh-CN,zh;q=0.9"]
    }
}

private struct PlayableMediaWarmupSource: Sendable {
    let videoURL: URL
    let audioURL: URL?
    let videoTrack, audioTrack: DASHStream?
    let dynamicRange: BiliVideoDynamicRange
    nonisolated var identity: String {
        [videoURL.absoluteString, audioURL?.absoluteString ?? "", "\(videoTrack?.id ?? 0)",
            "\(videoTrack?.bandwidth ?? 0)", videoTrack?.codecs ?? "", "\(audioTrack?.bandwidth ?? 0)",
            dynamicRange.rawValue].joined(separator: "|")
    }
    nonisolated init?(variant: PlayVariant) {
        guard let videoURL = variant.videoURL else { return nil }
        self.videoURL = videoURL
        self.audioURL = variant.audioURL
        self.videoTrack = variant.videoStream
        self.audioTrack = variant.audioStream
        self.dynamicRange = variant.dynamicRange
    }
}

@MainActor enum Haptics {
    private static let lightImpactGenerator = UIImpactFeedbackGenerator(style: .light)
    private static let mediumImpactGenerator = UIImpactFeedbackGenerator(style: .medium)
    private static let notificationGenerator = UINotificationFeedbackGenerator()
    static func prepareForSpeedBoost() {
        mediumImpactGenerator.prepare()
        lightImpactGenerator.prepare()
    }
    static func light() {
        lightImpactGenerator.impactOccurred(intensity: 0.65)
        lightImpactGenerator.prepare()
    }
    static func medium() {
        mediumImpactGenerator.impactOccurred(intensity: 0.75)
        mediumImpactGenerator.prepare()
    }
    static func success() {
        notificationGenerator.notificationOccurred(.success)
        notificationGenerator.prepare()
    }
}

nonisolated enum RemoteImageCachePolicy: Hashable, Sendable {
    case standard, reloadIgnoringLocalCacheData
    var requestCachePolicy: URLRequest.CachePolicy {
        self == .standard ? .returnCacheDataElseLoad : .reloadIgnoringLocalCacheData
    }
}

nonisolated enum RemoteImageLoadPriority: Sendable, Equatable {
    case visible, prefetch
    var taskPriority: TaskPriority { self == .visible ? .userInitiated : .utility }
    var networkTaskPriority: Float { self == .visible ? URLSessionTask.highPriority : 0.25 }
}

nonisolated enum RemoteImageDisplayCachePolicy: Hashable, Sendable {
    case retained, transient
    var retainsImage: Bool { self == .retained }
}

nonisolated enum RemoteImageQualityPreference: String, CaseIterable, Identifiable, Codable, Sendable {
    case automatic, dataSaver, balanced, high
    static let storageKey = "cc.bili.display.remoteImageQualityPreference.v1"
    var id: String { rawValue }
    static func effectiveMaximumPixelLength(_ requested: Int) -> Int {
        RemoteImageClarityPreset.stored().sizePreference.effectiveMaximumPixelLength(requested)
    }
    func effectiveMaximumPixelLength(_ requested: Int) -> Int {
        let requested = max(96, requested)
        let cap: Int
        switch self {
        case .automatic:
            let env = PlaybackEnvironment.current
            cap = (env.isLowPowerModeEnabled || env.isThermallyConstrained)
                ? 640 : ((env.networkClass == .wifi || env.networkClass == .unknown) ? 1280 : 760)
        case .dataSaver: cap = 560
        case .balanced: cap = 960
        case .high: cap = 2600
        }
        return min(requested, cap)
    }
    static func effectiveThumbnailSize(width: Int, height: Int) -> (width: Int, height: Int) {
        let width = max(1, width)
        let height = max(1, height)
        let maxSide = max(width, height)
        let effectiveMaxSide = effectiveMaximumPixelLength(maxSide)
        guard effectiveMaxSide < maxSide else { return (width, height) }
        let ratio = Double(effectiveMaxSide) / Double(maxSide)
        return (max(1, Int((Double(width) * ratio).rounded())), max(1, Int((Double(height) * ratio).rounded())))
    }
}

nonisolated enum RemoteImageClarityPreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case automatic, dataSaver, high, original
    static let storageKey = "cc.bili.display.imageClarityPreset.v1"
    static let defaultValue: RemoteImageClarityPreset = .automatic
    var id: String { rawValue }
    var title: String {
        switch self {
        case .automatic: "自动"
        case .dataSaver: "省流"
        case .high: "高清"
        case .original: "原图"
        }
    }
    var detail: String {
        switch self {
        case .automatic: "按网络和电量自动调节，兼顾清晰与流量。推荐大多数情况使用。"
        case .dataSaver: "更小的图、更强的压缩，最省流量，适合流量紧张时。"
        case .high: "更大的图、更少的压缩，画面更清晰，适合 Wi-Fi。"
        case .original: "接近原图的画质，最清晰，流量和缓存占用最大。"
        }
    }
    var sizePreference: RemoteImageQualityPreference {
        switch self {
        case .automatic: .automatic
        case .dataSaver: .dataSaver
        case .high, .original: .high
        }
    }
    var quality: Int? {
        switch self {
        case .automatic: nil
        case .dataSaver: 60
        case .high: 90
        case .original: 100
        }
    }
    static func stored(in userDefaults: UserDefaults = .standard) -> RemoteImageClarityPreset {
        if userDefaults === UserDefaults.standard {
            return RemoteImageClarityPresetCache.shared.current()
        }
        return resolveStored(in: userDefaults)
    }
    fileprivate static func resolveStored(in userDefaults: UserDefaults) -> RemoteImageClarityPreset {
        if let rawValue = userDefaults.string(forKey: storageKey),
            let preset = RemoteImageClarityPreset(rawValue: rawValue)
        { return preset }
        if let legacy = userDefaults.string(forKey: RemoteImageQualityPreference.storageKey),
            let legacyPreference = RemoteImageQualityPreference(rawValue: legacy) {
            switch legacyPreference {
            case .automatic, .balanced: return .automatic
            case .dataSaver: return .dataSaver
            case .high: return .high
            }
        }
        return defaultValue
    }
}

nonisolated final class RemoteImageClarityPresetCache: @unchecked Sendable {
    static let shared = RemoteImageClarityPresetCache()
    private struct CacheState {
        var version: UInt64 = 0
        var preset: RemoteImageClarityPreset?
    }
    private let state = OSAllocatedUnfairLock(initialState: CacheState())
    private init() {}
    func current() -> RemoteImageClarityPreset {
        let version = BiliStandardUserDefaultsVersion.shared.current
        if let cached = state.withLock({ $0.version == version ? $0.preset : nil }) { return cached }
        let resolved = RemoteImageClarityPreset.resolveStored(in: .standard)
        state.withLock {
            $0.version = version
            $0.preset = resolved
        }
        return resolved
    }
    func update(_ preset: RemoteImageClarityPreset) {
        let version = BiliStandardUserDefaultsVersion.shared.current
        state.withLock {
            $0.version = version
            $0.preset = preset
        }
    }
    func invalidate() { state.withLock { $0.preset = nil } }
}

nonisolated final class RemoteImageDecodedMemoryStore: @unchecked Sendable {
    static let shared = RemoteImageDecodedMemoryStore()
    private struct BucketEntry: Equatable {
        let pixelSize: Int
        let cacheKey: String
    }
    private struct MetadataState {
        var keys = Set<String>()
        var bucketsByIdentity: [String: [BucketEntry]] = [:]
        var sourcePixelSizes = BoundedLRUDictionary<String, CGSize>(maxCount: 2_048)
    }
    private let cache = NSCache<NSString, UIImage>()
    private let metadataLock = OSAllocatedUnfairLock<MetadataState>(initialState: MetadataState())
    init() {
        let initialBudget = RemoteImageAdaptiveBudget.current
        cache.countLimit = initialBudget.memoryEntryLimit
        cache.totalCostLimit = initialBudget.memoryCostLimit
    }
    var totalCostLimit: Int { cache.totalCostLimit }
    var trackedEntryCount: Int { metadataLock.withLock { $0.keys.count } }
    func applyLimits(countLimit: Int, costLimit: Int) {
        cache.countLimit = countLimit
        cache.totalCostLimit = costLimit
    }
    func image(forCacheKey key: String) -> UIImage? { cache.object(forKey: key as NSString) }
    func image(
        for url: URL, scale: CGFloat = 1, targetPixelSize: Int? = nil,
        decodePolicy: RemoteImageDecodePolicy = .standard
    ) -> UIImage? {
        let effectivePixelSize = RemoteImageDecodeSizing.effectiveTargetPixelSize(
            targetPixelSize, scale: scale, policy: decodePolicy, environment: PlaybackEnvironment.current)
        let rawURL = url.absoluteString
        let identity = rawURL.biliImageCacheIdentityURLString()
        let scopedIdentity = Self.exactScopedIdentity(
            identity: identity, sourceMaxSide: rawURL.biliImageSourceMaxPixelSide)
        let exactKey = "\(scopedIdentity)#px=\(effectivePixelSize)"
        if let exact = cache.object(forKey: exactKey as NSString) { return exact }
        guard decodePolicy == .standard, effectivePixelSize > 0 else { return nil }
        let groupKey = Self.coalescingGroupKey(forIdentity: identity)
        let buckets = metadataLock.withLock { $0.bucketsByIdentity[groupKey] }
        guard let buckets, !buckets.isEmpty else { return nil }
        let minimumAcceptable = Int((Double(effectivePixelSize) * 0.90).rounded(.down))
        let liveBuckets = buckets.compactMap { bucket -> (pixelSize: Int, image: UIImage)? in
            guard let candidateImage = cache.object(forKey: bucket.cacheKey as NSString) else { return nil }
            return (bucket.pixelSize, candidateImage)
        }
        guard !liveBuckets.isEmpty else { return nil }
        if let largerPixelSize = RemoteImageBucketCoalescingPolicy.reusableLargerBucket(
            requestedPixelSize: effectivePixelSize, availablePixelSizes: liveBuckets.map(\.pixelSize)),
            let matched = liveBuckets.first(where: { $0.pixelSize == largerPixelSize })
        {
            return matched.image
        }
        var bestEntry: (pixelSize: Int, image: UIImage)?
        for bucket in liveBuckets {
            guard bucket.pixelSize >= minimumAcceptable else { continue }
            if let existing = bestEntry {
                if abs(bucket.pixelSize - effectivePixelSize) < abs(existing.pixelSize - effectivePixelSize) {
                    bestEntry = bucket
                }
            } else {
                bestEntry = bucket
            }
        }
        return bestEntry?.image
    }
    func sourcePixelSize(forIdentity identity: String) -> CGSize? {
        metadataLock.withLock { $0.sourcePixelSizes.value(forKey: identity) }
    }
    func store(_ image: UIImage, forCacheKey key: String, identity: String, sourcePixelSize: CGSize?) {
        let parsedPixelSize = Self.parsedPixelSize(fromCacheKey: key)
        let groupKey = Self.coalescingGroupKey(forIdentity: identity)
        cache.setObject(image, forKey: key as NSString, cost: image.memoryCost)
        var keysSnapshotForPruning: [String]?
        metadataLock.withLock { state in
            if let sourcePixelSize {
                state.sourcePixelSizes.setValue(sourcePixelSize, forKey: identity)
            }
            state.keys.insert(key)
            if let parsedPixelSize {
                let effectiveBucketPixelSize: Int
                if let sourcePixelSize {
                    let sourceMax = Int(max(sourcePixelSize.width, sourcePixelSize.height).rounded())
                    if sourceMax > 0 {
                        effectiveBucketPixelSize = parsedPixelSize > 0 ? min(parsedPixelSize, sourceMax) : sourceMax
                    } else {
                        effectiveBucketPixelSize = parsedPixelSize
                    }
                } else {
                    effectiveBucketPixelSize = parsedPixelSize
                }
                var list = state.bucketsByIdentity[groupKey] ?? []
                if !list.contains(where: { $0.cacheKey == key }) {
                    list.append(BucketEntry(pixelSize: effectiveBucketPixelSize, cacheKey: key))
                    if list.count > 6 { list.removeFirst(list.count - 6) }
                    state.bucketsByIdentity[groupKey] = list
                }
            }
            if state.keys.count > 4_096 {
                keysSnapshotForPruning = Array(state.keys)
            }
        }
        if let keysSnapshotForPruning {
            var deadKeys = Set<String>()
            deadKeys.reserveCapacity(keysSnapshotForPruning.count / 2)
            for candidate in keysSnapshotForPruning where cache.object(forKey: candidate as NSString) == nil {
                deadKeys.insert(candidate)
            }
            guard !deadKeys.isEmpty else { return }
            metadataLock.withLock { state in
                state.keys.subtract(deadKeys)
                var emptyGroups: [String] = []
                for (bucketGroup, list) in state.bucketsByIdentity {
                    let live = list.filter { !deadKeys.contains($0.cacheKey) }
                    if live.isEmpty {
                        emptyGroups.append(bucketGroup)
                    } else if live.count != list.count {
                        state.bucketsByIdentity[bucketGroup] = live
                    }
                }
                for emptyGroup in emptyGroups {
                    state.bucketsByIdentity.removeValue(forKey: emptyGroup)
                }
            }
        }
    }
    @discardableResult func clear() -> Int {
        cache.removeAllObjects()
        return metadataLock.withLock { state in
            let count = state.keys.count
            state.keys.removeAll()
            state.bucketsByIdentity.removeAll()
            return count
        }
    }
    static func exactScopedIdentity(identity: String, sourceMaxSide: Int?) -> String {
        if let sourceMaxSide, sourceMaxSide > 0, sourceMaxSide < 160 {
            return "\(identity)#exact=\(sourceMaxSide)"
        }
        return identity
    }
    static func cacheKeyString(
        for url: URL, scale: CGFloat, targetPixelSize: Int?, decodePolicy: RemoteImageDecodePolicy
    ) -> String {
        let effectivePixelSize = RemoteImageDecodeSizing.effectiveTargetPixelSize(
            targetPixelSize, scale: scale, policy: decodePolicy, environment: PlaybackEnvironment.current)
        let rawURL = url.absoluteString
        let scopedIdentity = exactScopedIdentity(
            identity: rawURL.biliImageCacheIdentityURLString(), sourceMaxSide: rawURL.biliImageSourceMaxPixelSide)
        return "\(scopedIdentity)#px=\(effectivePixelSize)"
    }
    static func coalescingGroupKey(forIdentity identity: String) -> String {
        var working = identity[...]
        if let exactRange = working.range(of: "#exact=", options: .backwards) {
            let suffix = working[exactRange.upperBound...]
            if !suffix.isEmpty, suffix.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) {
                working = working[..<exactRange.lowerBound]
            }
        }
        if let markerRange = working.range(of: "#src-", options: .backwards) {
            let suffix = working[markerRange.upperBound...]
            if !suffix.isEmpty, suffix.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) {
                working = working[..<markerRange.lowerBound]
            }
        }
        return String(working)
    }
    private static func parsedPixelSize(fromCacheKey key: String) -> Int? {
        guard let markerRange = key.range(of: "#px=", options: .backwards) else { return nil }
        return Int(key[markerRange.upperBound...])
    }
}

nonisolated enum RemoteImageDecodePool {
    struct ExecutionProfile: Equatable, Sendable {
        let maxConcurrentOperations: Int
        let visibleQualityOfService: QualityOfService
        let prefetchQualityOfService: QualityOfService
        static func resolved(
            for environment: PlaybackEnvironment,
            processorCount: Int = ProcessInfo.processInfo.activeProcessorCount
        ) -> ExecutionProfile {
            if environment.isLowPowerModeEnabled || environment.isThermallyConstrained {
                return ExecutionProfile(
                    maxConcurrentOperations: 2,
                    visibleQualityOfService: .utility,
                    prefetchQualityOfService: .background)
            }
            let concurrencyCap = (environment.networkClass == .wifi || environment.networkClass == .unknown) ? 6 : 4
            return ExecutionProfile(
                maxConcurrentOperations: max(2, min(processorCount, concurrencyCap)),
                visibleQualityOfService: .userInitiated,
                prefetchQualityOfService: .utility)
        }
    }
    private static let profileLock = OSAllocatedUnfairLock(
        initialState: ExecutionProfile.resolved(for: PlaybackEnvironment.current))
    private static let queue: OperationQueue = {
        let q = OperationQueue()
        q.name = "cc.bili.remote-image-decode"
        let initial = profileLock.withLock { $0 }
        q.qualityOfService = initial.visibleQualityOfService
        q.maxConcurrentOperationCount = initial.maxConcurrentOperations
        return q
    }()
    static var currentProfile: ExecutionProfile { profileLock.withLock { $0 } }
    static var currentMaxConcurrentOperationCount: Int { queue.maxConcurrentOperationCount }
    @discardableResult
    static func applyAdaptiveEnvironment(
        _ environment: PlaybackEnvironment = PlaybackEnvironment.current,
        processorCount: Int = ProcessInfo.processInfo.activeProcessorCount
    ) -> ExecutionProfile {
        let next = ExecutionProfile.resolved(for: environment, processorCount: processorCount)
        let changed = profileLock.withLock { state -> Bool in
            guard state != next else { return false }
            state = next
            return true
        }
        if changed {
            queue.maxConcurrentOperationCount = next.maxConcurrentOperations
            queue.qualityOfService = next.visibleQualityOfService
        }
        return next
    }
    private final class LockedDecodeBox: Sendable {
        private struct State: @unchecked Sendable {
            var cancelled = false
            var operation: BlockOperation?
            var continuation: CheckedContinuation<(image: UIImage, sourcePixelSize: CGSize?)?, Never>?
        }
        private let state = OSAllocatedUnfairLock(initialState: State())
        var isCancelled: Bool { state.withLock(\.cancelled) }
        func install(
            operation: BlockOperation,
            continuation: CheckedContinuation<(image: UIImage, sourcePixelSize: CGSize?)?, Never>
        ) -> Bool {
            let shouldResumeNil = state.withLock { box -> Bool in
                if box.cancelled { return true }
                box.operation = operation
                box.continuation = continuation
                return false
            }
            if shouldResumeNil {
                operation.cancel()
                continuation.resume(returning: nil)
                return false
            }
            return true
        }
        func finish(with result: (image: UIImage, sourcePixelSize: CGSize?)?) {
            let continuation = state.withLock { box -> CheckedContinuation<(image: UIImage, sourcePixelSize: CGSize?)?, Never>? in
                box.operation = nil
                let cont = box.continuation
                box.continuation = nil
                return cont
            }
            continuation?.resume(returning: result)
        }
        func cancel() {
            let (operation, continuation) = state.withLock {
                box -> (BlockOperation?, CheckedContinuation<(image: UIImage, sourcePixelSize: CGSize?)?, Never>?) in
                box.cancelled = true
                let op = box.operation
                box.operation = nil
                let cont = box.continuation
                box.continuation = nil
                return (op, cont)
            }
            operation?.cancel()
            continuation?.resume(returning: nil)
        }
    }
    static func decode(
        data: Data, scale: CGFloat, targetPixelSize: Int?, priority: RemoteImageLoadPriority
    ) async -> (image: UIImage, sourcePixelSize: CGSize?)? {
        guard !Task.isCancelled else { return nil }
        let profile = currentProfile
        let box = LockedDecodeBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let operation = BlockOperation {
                    guard !box.isCancelled,
                        let decodedResult = UIImage.downsampledImageWithSourcePixelSize(
                            data: data, scale: scale, targetPixelSize: targetPixelSize)
                    else {
                        box.finish(with: nil)
                        return
                    }
                    guard !box.isCancelled else {
                        box.finish(with: nil)
                        return
                    }
                    let decoded = decodedResult.image
                    let displayImage = (decodedResult.didDecodeImmediately || decoded.hasAlphaChannel)
                        ? decoded : (decoded.preparingForDisplay() ?? decoded)
                    box.finish(with: (displayImage, decodedResult.sourcePixelSize))
                }
                operation.queuePriority = priority == .visible ? .veryHigh : .normal
                operation.qualityOfService =
                    priority == .visible ? profile.visibleQualityOfService : profile.prefetchQualityOfService
                guard box.install(operation: operation, continuation: continuation) else { return }
                queue.addOperation(operation)
            }
        } onCancel: {
            box.cancel()
        }
    }
    static func readAndDecodeFromDisk(
        fileURL: URL, scale: CGFloat, targetPixelSize: Int?, priority: RemoteImageLoadPriority
    ) async -> (image: UIImage, sourcePixelSize: CGSize?)? {
        guard !Task.isCancelled else { return nil }
        let profile = currentProfile
        let box = LockedDecodeBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let operation = BlockOperation {
                    guard !box.isCancelled,
                        let data = try? Data(contentsOf: fileURL, options: .mappedIfSafe), !data.isEmpty,
                        let decodedResult = UIImage.downsampledImageWithSourcePixelSize(
                            data: data, scale: scale, targetPixelSize: targetPixelSize)
                    else {
                        box.finish(with: nil)
                        return
                    }
                    guard !box.isCancelled else {
                        box.finish(with: nil)
                        return
                    }
                    let decoded = decodedResult.image
                    let displayImage = (decodedResult.didDecodeImmediately || decoded.hasAlphaChannel)
                        ? decoded : (decoded.preparingForDisplay() ?? decoded)
                    box.finish(with: (displayImage, decodedResult.sourcePixelSize))
                }
                operation.queuePriority = priority == .visible ? .veryHigh : .normal
                operation.qualityOfService =
                    priority == .visible ? profile.visibleQualityOfService : profile.prefetchQualityOfService
                guard box.install(operation: operation, continuation: continuation) else { return }
                queue.addOperation(operation)
            }
        } onCancel: {
            box.cancel()
        }
    }
}

nonisolated enum RemoteImageResponseCachePolicy {
    static let maximumDownloadedBytes = 24 * 1024 * 1024

    static func acceptsDownloadedByteCount(_ byteCount: Int, maxBytes: Int = maximumDownloadedBytes) -> Bool {
        byteCount > 0 && byteCount <= maxBytes
    }

    static func allowsDiskPersistence(
        statusCode: Int, headers: [String: String], byteCount: Int, maxBytes: Int = maximumDownloadedBytes
    ) -> Bool {
        guard (200..<300).contains(statusCode), acceptsDownloadedByteCount(byteCount, maxBytes: maxBytes) else {
            return false
        }
        var cacheControl: String?
        for (key, value) in headers {
            let lowerKey = key.lowercased()
            if lowerKey == "set-cookie" {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return false }
            } else if lowerKey == "cache-control" {
                cacheControl = value
            }
        }
        if let cacheControl {
            let directives = cacheControl.lowercased().split(separator: ",").map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if directives.contains(where: { $0 == "no-store" }) {
                return false
            }
        }
        return true
    }

    static func allowsDiskPersistence(
        response: HTTPURLResponse, byteCount: Int, maxBytes: Int = maximumDownloadedBytes
    ) -> Bool {
        var headers: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            if let k = key as? String, let v = value as? String {
                headers[k] = v
            }
        }
        return allowsDiskPersistence(
            statusCode: response.statusCode, headers: headers, byteCount: byteCount, maxBytes: maxBytes)
    }
}

nonisolated enum RemoteImageBucketCoalescingPolicy {
    /// Selects the smallest available pixel-size bucket that satisfies `requestedPixelSize`
    /// without downscaling below it. Bucket `0` represents the original full-resolution asset.
    static func reusableLargerBucket(requestedPixelSize: Int, availablePixelSizes: [Int]) -> Int? {
        guard requestedPixelSize > 0 else {
            return availablePixelSizes.contains(0) ? 0 : nil
        }
        var bestSized: Int?
        var hasFullSize = false
        for candidate in availablePixelSizes {
            if candidate == 0 {
                hasFullSize = true
            } else if candidate >= requestedPixelSize {
                if let current = bestSized {
                    if candidate < current { bestSized = candidate }
                } else {
                    bestSized = candidate
                }
            }
        }
        return bestSized ?? (hasFullSize ? 0 : nil)
    }
}

nonisolated final class RemoteImageFastDiskCache: @unchecked Sendable {
    static let shared = RemoteImageFastDiskCache()
    private struct Entry {
        var bytes: Int
        var lastAccess: TimeInterval
    }
    private struct IndexState {
        var isIndexed = false
        var entries: [String: Entry] = [:]
        var totalBytes = 0
        var capacityBytes: Int
    }
    let directoryURL: URL
    private let state: OSAllocatedUnfairLock<IndexState>
    private let ioQueue = DispatchQueue(label: "cc.bili.remote-image-fast-disk", qos: .utility)
    private let hasPreparedDirectory = OSAllocatedUnfairLock(initialState: false)
    init(
        directoryURL: URL = URL.cachesDirectory.appending(path: "BiliRemoteImageFastDisk", directoryHint: .isDirectory),
        capacityBytes: Int = 512 * 1024 * 1024
    ) {
        self.directoryURL = directoryURL
        self.state = OSAllocatedUnfairLock(initialState: IndexState(capacityBytes: max(capacityBytes, 16 * 1024 * 1024)))
        ioQueue.async { [weak self] in self?.buildInitialIndex() }
    }
    var currentDiskUsage: Int { state.withLock(\.totalBytes) }
    var currentCapacityBytes: Int { state.withLock(\.capacityBytes) }
    func updateCapacity(_ capacityBytes: Int) {
        let clamped = max(capacityBytes, 16 * 1024 * 1024)
        let needsTrim = state.withLock { s -> Bool in
            s.capacityBytes = clamped
            return s.isIndexed && s.totalBytes > clamped + 32 * 1024 * 1024
        }
        if needsTrim { ioQueue.async { [weak self] in self?.trimIfNeededOnIOQueue(targetBytes: clamped) } }
    }
    func existingFileURL(forIdentity identity: String) -> URL? {
        let fileKey = Self.fileKey(for: identity)
        let now = Date().timeIntervalSinceReferenceDate
        let lookup: (indexed: Bool, found: Bool) = state.withLock { s in
            if s.entries[fileKey] != nil {
                s.entries[fileKey]?.lastAccess = now
                return (s.isIndexed, true)
            }
            return (s.isIndexed, false)
        }
        if lookup.found { return directoryURL.appending(path: fileKey) }
        if lookup.indexed { return nil }
        let candidate = directoryURL.appending(path: fileKey)
        guard FileManager.default.fileExists(atPath: candidate.path) else { return nil }
        let size = (try? candidate.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        state.withLock { s in
            if s.entries[fileKey] == nil {
                s.entries[fileKey] = Entry(bytes: max(size, 0), lastAccess: now)
                s.totalBytes += max(size, 0)
            }
        }
        return candidate
    }
    func store(_ data: Data, forIdentity identity: String) {
        guard !data.isEmpty, data.count <= 24 * 1024 * 1024 else { return }
        let fileKey = Self.fileKey(for: identity)
        let byteCount = data.count
        ioQueue.async { [weak self] in
            guard let self else { return }
            self.writeEntryOnIOQueue(data: data, fileKey: fileKey, byteCount: byteCount)
        }
    }
    func storeAndReturnFileURL(_ data: Data, forIdentity identity: String) async -> URL? {
        guard !data.isEmpty, data.count <= 24 * 1024 * 1024 else { return nil }
        let fileKey = Self.fileKey(for: identity)
        let byteCount = data.count
        return await withCheckedContinuation { continuation in
            ioQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: nil)
                    return
                }
                let url = self.writeEntryOnIOQueue(data: data, fileKey: fileKey, byteCount: byteCount)
                continuation.resume(returning: url)
            }
        }
    }
    @discardableResult
    private func writeEntryOnIOQueue(data: Data, fileKey: String, byteCount: Int) -> URL? {
        ensureDirectoryOnIOQueue()
        let fileURL = directoryURL.appending(path: fileKey)
        do {
            try data.write(to: fileURL, options: .atomic)
            let now = Date().timeIntervalSinceReferenceDate
            let trimTarget: Int? = state.withLock { s in
                if let previous = s.entries[fileKey] { s.totalBytes = max(0, s.totalBytes - previous.bytes) }
                s.entries[fileKey] = Entry(bytes: byteCount, lastAccess: now)
                s.totalBytes += byteCount
                return s.totalBytes > s.capacityBytes + 32 * 1024 * 1024 ? s.capacityBytes : nil
            }
            if let trimTarget { trimIfNeededOnIOQueue(targetBytes: trimTarget) }
            return fileURL
        } catch {
            return nil
        }
    }
    func trim(to targetBytes: Int) {
        let clamped = max(0, targetBytes)
        ioQueue.async { [weak self] in self?.trimIfNeededOnIOQueue(targetBytes: clamped) }
    }
    func clear() async {
        await withCheckedContinuation { continuation in
            ioQueue.async { [weak self] in
                if let self {
                    try? FileManager.default.removeItem(at: self.directoryURL)
                    self.hasPreparedDirectory.withLock { $0 = false }
                    self.state.withLock { s in
                        s.entries.removeAll()
                        s.totalBytes = 0
                        s.isIndexed = true
                    }
                    Self.fileKeyMemo.withLock { $0.removeAll(keepingCapacity: false) }
                }
                continuation.resume()
            }
        }
    }
    func waitForPendingWrites() async {
        await withCheckedContinuation { continuation in ioQueue.async { continuation.resume() } }
    }
    private static let fileKeyMemo = OSAllocatedUnfairLock<BoundedLRUDictionary<String, String>>(
        initialState: BoundedLRUDictionary(maxCount: 2_048))
    static func fileKey(for identity: String) -> String {
        if let cached = fileKeyMemo.withLock({ $0.value(forKey: identity) }) { return cached }
        let computed = BiliFastHexEncoder.sha256LowercaseHex(identity, prefixBytes: 16)
        fileKeyMemo.withLock { cache in
            cache.setValue(computed, forKey: identity)
        }
        return computed
    }
    private func ensureDirectoryOnIOQueue() {
        guard !hasPreparedDirectory.withLock({ $0 }) else { return }
        let fm = FileManager.default
        if !fm.fileExists(atPath: directoryURL.path) {
            try? fm.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        }
        var url = directoryURL
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        hasPreparedDirectory.withLock { $0 = true }
    }
    private func buildInitialIndex() {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directoryURL, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles])
        else {
            state.withLock { $0.isIndexed = true }
            return
        }
        var loaded: [String: Entry] = [:]
        loaded.reserveCapacity(urls.count)
        var total = 0
        for fileURL in urls {
            let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = max(values?.fileSize ?? 0, 0)
            let mtime = values?.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0
            loaded[fileURL.lastPathComponent] = Entry(bytes: size, lastAccess: mtime)
            total += size
        }
        let trimTarget: Int? = state.withLock { s in
            for (k, v) in loaded where s.entries[k] == nil {
                s.entries[k] = v
                s.totalBytes += v.bytes
            }
            s.isIndexed = true
            return s.totalBytes > s.capacityBytes + 32 * 1024 * 1024 ? s.capacityBytes : nil
        }
        if let trimTarget { trimIfNeededOnIOQueue(targetBytes: trimTarget) }
    }
    private func trimIfNeededOnIOQueue(targetBytes: Int) {
        let evictionKeys: [(key: String, bytes: Int)] = state.withLock { s in
            guard s.totalBytes > targetBytes else { return [] }
            let sorted = s.entries.sorted { $0.value.lastAccess < $1.value.lastAccess }
            var remaining = s.totalBytes
            var victims: [(String, Int)] = []
            for (key, entry) in sorted {
                guard remaining > targetBytes else { break }
                victims.append((key, entry.bytes))
                remaining -= entry.bytes
            }
            for (key, bytes) in victims {
                s.entries.removeValue(forKey: key)
                s.totalBytes = max(0, s.totalBytes - bytes)
            }
            return victims
        }
        guard !evictionKeys.isEmpty else { return }
        let fm = FileManager.default
        for (key, _) in evictionKeys { try? fm.removeItem(at: directoryURL.appending(path: key)) }
    }
}

nonisolated struct RemoteImageSource: Hashable, Sendable {
    let url: URL
    let fallbackURL: URL?
    init(url: URL, fallbackURL: URL? = nil) {
        self.url = url
        self.fallbackURL = fallbackURL
    }
    var urls: [URL] { uniqueRemoteImageURLs([url, fallbackURL]) }
}

enum RemoteImageLoadingPhase: Equatable {
    case idle, loading, loaded, failed
}

@MainActor final class RemoteImageDisplayMemoryCache {
    static let shared = RemoteImageDisplayMemoryCache()
    private let cache = NSCache<NSString, UIImage>()
    private var appliedBudget: (countLimit: Int, costLimit: Int)?
    private var loadHits = 0, loadMisses = 0
    private var environmentObservers: [NSObjectProtocol] = []
    var currentBudgetLimits: (countLimit: Int, costLimit: Int) { (cache.countLimit, cache.totalCostLimit) }
    private init() {
        refreshAdaptiveBudget()
        let center = NotificationCenter.default
        environmentObservers = [
            center.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) {
                [weak self] _ in MainActor.assumeIsolated { self?.refreshAdaptiveBudget() }
            },
            center.addObserver(forName: Notification.Name.NSProcessInfoPowerStateDidChange, object: nil, queue: .main) {
                [weak self] _ in MainActor.assumeIsolated { self?.refreshAdaptiveBudget() }
            },
        ]
    }
    func image(for identity: String) -> UIImage? { cache.object(forKey: identity as NSString) }
    func imageForLoad(for identity: String) -> UIImage? {
        if let image = cache.object(forKey: identity as NSString) {
            if RemoteImageDiagnosticsSettings.isRecordingEnabled { loadHits += 1 }
            return image
        }
        if RemoteImageDiagnosticsSettings.isRecordingEnabled { loadMisses += 1 }
        return nil
    }
    func recordSyncDisplayHitIfRecording() { if RemoteImageDiagnosticsSettings.isRecordingEnabled { loadHits += 1 } }
    func store(_ image: UIImage, for identity: String) {
        cache.setObject(image, forKey: identity as NSString, cost: image.memoryCost)
    }
    func clear() { cache.removeAllObjects() }
    func statistics() -> RemoteImageDisplayCacheStatistics {
        RemoteImageDisplayCacheStatistics(hits: loadHits, misses: loadMisses)
    }
    func resetDiagnostics() {
        loadHits = 0
        loadMisses = 0
    }
    func refreshAdaptiveBudget(isLowPowerModeEnabled: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled,
        thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState) {
        let constrained = isLowPowerModeEnabled || thermalState == .serious || thermalState == .critical
        let budget: (countLimit: Int, costLimit: Int) = constrained ? (80, 12 * 1024 * 1024) : (360, 64 * 1024 * 1024)
        guard appliedBudget?.countLimit != budget.countLimit || appliedBudget?.costLimit != budget.costLimit else {
            return
        }
        appliedBudget = budget
        cache.countLimit = budget.countLimit
        cache.totalCostLimit = budget.costLimit
        if constrained { cache.removeAllObjects() }
    }
}

struct CachedRemoteImage<Content: View, Placeholder: View>: View {
    let url, fallbackURL: URL?
    let scale: CGFloat
    let targetPixelSize: Int?
    let cachePolicy: RemoteImageCachePolicy
    let displayCachePolicy: RemoteImageDisplayCachePolicy
    let animatesAppearance: Bool
    let allowsAnimatedGIF: Bool
    private let resolvedURLs: [URL]
    private let cacheIdentity: String
    private let mayBeAnimatedGIF: Bool
    @ViewBuilder let content: (Image) -> Content
    @ViewBuilder let placeholder: (RemoteImageLoadingPhase, @escaping () -> Void) -> Placeholder
    init(url: URL?, fallbackURL: URL? = nil, scale: CGFloat = 1, targetPixelSize: Int? = nil,
        cachePolicy: RemoteImageCachePolicy = .standard, displayCachePolicy: RemoteImageDisplayCachePolicy = .retained,
        animatesAppearance: Bool = true, allowsAnimatedGIF: Bool = true,
        @ViewBuilder content: @escaping (Image) -> Content,
        @ViewBuilder placeholder: @escaping () -> Placeholder) {
        self.init(
            url: url, fallbackURL: fallbackURL, scale: scale, targetPixelSize: targetPixelSize,
            cachePolicy: cachePolicy, displayCachePolicy: displayCachePolicy, animatesAppearance: animatesAppearance,
            allowsAnimatedGIF: allowsAnimatedGIF,
            content: content, phasePlaceholder: { _, _ in placeholder() })
    }
    init(url: URL?, fallbackURL: URL? = nil, scale: CGFloat = 1, targetPixelSize: Int? = nil,
        cachePolicy: RemoteImageCachePolicy = .standard, displayCachePolicy: RemoteImageDisplayCachePolicy = .retained,
        animatesAppearance: Bool = true, allowsAnimatedGIF: Bool = true,
        @ViewBuilder content: @escaping (Image) -> Content,
        @ViewBuilder phasePlaceholder: @escaping (RemoteImageLoadingPhase, @escaping () -> Void) -> Placeholder) {
        self.url = url
        self.fallbackURL = fallbackURL
        self.scale = scale
        self.targetPixelSize = targetPixelSize
        self.cachePolicy = cachePolicy
        self.displayCachePolicy = displayCachePolicy
        self.animatesAppearance = animatesAppearance
        self.allowsAnimatedGIF = allowsAnimatedGIF
        let urls = Self.resolveUniquePair(url: url, fallbackURL: fallbackURL)
        self.resolvedURLs = urls
        self.mayBeAnimatedGIF = allowsAnimatedGIF
            && urls.contains { SharedBiliImageTransport.isGIFURLPath($0.absoluteString) }
        self.cacheIdentity = Self.makeCacheIdentity(
            urls: urls, targetPixelSize: targetPixelSize, scale: scale, cachePolicy: cachePolicy)
        self.content = content
        self.placeholder = phasePlaceholder
    }
    var body: some View {
        if !mayBeAnimatedGIF,
           let cached = Self.syncMemoryCachedImage(
            urls: resolvedURLs, identity: cacheIdentity, scale: scale, targetPixelSize: targetPixelSize,
            cachePolicy: cachePolicy, displayCachePolicy: displayCachePolicy)
        {
            content(Image(uiImage: cached)).onAppear {
                if RemoteImageDiagnosticsSettings.isRecordingEnabled {
                    RemoteImageDisplayMemoryCache.shared.recordSyncDisplayHitIfRecording()
                }
            }
        } else {
            CachedRemoteImageAsyncLoaderView(
                resolvedURLs: resolvedURLs, cacheIdentity: cacheIdentity, scale: scale,
                targetPixelSize: targetPixelSize, cachePolicy: cachePolicy, displayCachePolicy: displayCachePolicy,
                animatesAppearance: animatesAppearance, mayBeAnimatedGIF: mayBeAnimatedGIF,
                content: content, placeholder: placeholder)
        }
    }
    nonisolated static func resolveUniquePair(url: URL?, fallbackURL: URL?) -> [URL] {
        switch (url, fallbackURL) {
        case (.none, .none): return []
        case (.some(let primary), .none): return [primary]
        case (.none, .some(let fallback)): return [fallback]
        case (.some(let primary), .some(let fallback)):
            return primary == fallback ? [primary] : [primary, fallback]
        }
    }
    nonisolated static func makeCacheIdentity(urls: [URL], targetPixelSize: Int?, scale: CGFloat,
        cachePolicy: RemoteImageCachePolicy) -> String {
        let pixel = targetPixelSize ?? 0
        switch urls.count {
        case 0:
            return "|\(pixel)|\(scale)|\(cachePolicy)"
        case 1:
            return "\(urls[0].absoluteString)|\(pixel)|\(scale)|\(cachePolicy)"
        case 2:
            return "\(urls[0].absoluteString)|\(urls[1].absoluteString)|\(pixel)|\(scale)|\(cachePolicy)"
        default:
            return "\(urls.map(\.absoluteString).joined(separator: "|"))|\(pixel)|\(scale)|\(cachePolicy)"
        }
    }
    static func syncMemoryCachedImage(
        urls: [URL], identity: String, scale: CGFloat, targetPixelSize: Int?,
        cachePolicy: RemoteImageCachePolicy, displayCachePolicy: RemoteImageDisplayCachePolicy
    ) -> UIImage? {
        guard cachePolicy == .standard else { return nil }
        if displayCachePolicy.retainsImage,
            let image = RemoteImageDisplayMemoryCache.shared.image(for: identity)
        {
            return image
        }
        for candidateURL in urls {
            if let image = RemoteImageDecodedMemoryStore.shared.image(
                for: candidateURL, scale: scale, targetPixelSize: targetPixelSize)
            {
                if displayCachePolicy.retainsImage {
                    RemoteImageDisplayMemoryCache.shared.store(image, for: identity)
                }
                return image
            }
        }
        return nil
    }
}

nonisolated enum RemoteImageDeliverySource: Equatable, Sendable {
    case displayMemory
    case decodedMemory
    case disk
    case network
}

nonisolated struct RemoteImageLoadResult: Sendable {
    let image: UIImage
    let source: RemoteImageDeliverySource
}

nonisolated struct RemoteImageAnimatedAsset: Sendable {
    let image: UIImage
    let fileURL: URL?
    let frameCount: Int
    let sourcePixelSize: CGSize?
    let didFallbackToStatic: Bool
    var canAutoplay: Bool { fileURL != nil && frameCount > 1 && !didFallbackToStatic }
}

nonisolated enum RemoteImageAppearancePolicy {
    /// Crisp ease-out opacity fade reserved strictly for cold network fetches.
    static let coldNetworkFadeDuration: Double = 0.085

    static func shouldAnimateAppearance(
        animatesAppearance: Bool,
        reduceMotion: Bool,
        isFastScrolling: Bool,
        deliverySource: RemoteImageDeliverySource?
    ) -> Bool {
        guard animatesAppearance, !reduceMotion, !isFastScrolling,
              deliverySource == .network else { return false }
        return true
    }
}

private struct CachedRemoteImageAsyncLoaderView<Content: View, Placeholder: View>: View {
    private struct LoadTaskKey: Equatable {
        let identity: String
        let reloadToken: Int
        let needsLoad: Bool
    }
    let resolvedURLs: [URL]
    let cacheIdentity: String
    let scale: CGFloat
    let targetPixelSize: Int?
    let cachePolicy: RemoteImageCachePolicy
    let displayCachePolicy: RemoteImageDisplayCachePolicy
    let animatesAppearance: Bool
    let mayBeAnimatedGIF: Bool
    @ViewBuilder let content: (Image) -> Content
    @ViewBuilder let placeholder: (RemoteImageLoadingPhase, @escaping () -> Void) -> Placeholder
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var loader = CachedRemoteImageLoader()
    @State private var animatedAsset: RemoteImageAnimatedAsset?
    @State private var animatedAssetIdentity: String?
    @State private var reloadToken = 0
    @State private var automaticRetryTask: Task<Void, Never>?
    var body: some View {
        let activeAnimatedAsset = animatedAssetIdentity == cacheIdentity ? animatedAsset : nil
        let displayed = displayedImageWithFadePolicy
        let image = activeAnimatedAsset?.image ?? displayed?.image
        let needsLoad = image == nil
        let taskKey = LoadTaskKey(identity: cacheIdentity, reloadToken: reloadToken, needsLoad: needsLoad)
        let shouldAnimateColdLoad = RemoteImageAppearancePolicy.shouldAnimateAppearance(
            animatesAppearance: animatesAppearance,
            reduceMotion: reduceMotion,
            isFastScrolling: displayed.map { !$0.allowsColdNetworkFade } ?? false,
            deliverySource: displayed?.source)
        let shouldStreamGIF: Bool = {
            guard mayBeAnimatedGIF, !reduceMotion, let asset = activeAnimatedAsset, asset.canAutoplay,
                  asset.fileURL != nil
            else { return false }
            let meta = AnimatedImageMetadata(
                frameCount: asset.frameCount,
                width: Int(asset.sourcePixelSize?.width ?? asset.image.size.width),
                height: Int(asset.sourcePixelSize?.height ?? asset.image.size.height))
            return AnimatedImageAutoplayPolicy.allowsInlineAutoplay(
                metadata: meta, isConstrained: AnimatedImageAutoplayPolicy.isCurrentlyConstrained)
        }()
        Group {
            if shouldStreamGIF, let asset = activeAnimatedAsset, let fileURL = asset.fileURL {
                StreamingAnimatedImageRepresentable(
                    fileURL: fileURL,
                    fallbackImage: asset.image,
                    maxPixelSize: AnimatedImageAutoplayPolicy.inlineMaxPixelSize(
                        requested: targetPixelSize, isConstrained: AnimatedImageAutoplayPolicy.isCurrentlyConstrained),
                    contentMode: .scaleAspectFill,
                    isActive: true)
            } else if let image {
                content(Image(uiImage: image)).transition(shouldAnimateColdLoad ? .opacity : .identity)
            } else { placeholder(loader.phase == .failed && reloadToken == 0 ? .loading : loader.phase, retry) }
        }.animation(
            shouldAnimateColdLoad ? .easeOut(duration: RemoteImageAppearancePolicy.coldNetworkFadeDuration) : nil,
            value: image != nil
        ).onChange(
            of: loader.phase
        ) { _, phase in scheduleAutomaticRetryIfNeeded(for: phase) }.task(id: taskKey) {
            if mayBeAnimatedGIF && activeAnimatedAsset == nil {
                var loadedAsset: RemoteImageAnimatedAsset?
                for candidateURL in resolvedURLs {
                    guard !Task.isCancelled else { return }
                    if let asset = await RemoteImageCache.shared.loadAnimatedAsset(
                        url: candidateURL, scale: scale, targetPixelSize: targetPixelSize, priority: .visible)
                    {
                        loadedAsset = asset
                        break
                    }
                }
                guard !Task.isCancelled else { return }
                if let loadedAsset {
                    animatedAsset = loadedAsset
                    animatedAssetIdentity = cacheIdentity
                    return
                }
            }
            guard needsLoad else {
                if loader.cachedImage(for: cacheIdentity) == nil {
                    RemoteImageDisplayMemoryCache.shared.recordSyncDisplayHitIfRecording()
                }
                return
            }
            await loader.loadResolved(
                urls: resolvedURLs, identity: cacheIdentity, scale: scale, targetPixelSize: targetPixelSize,
                cachePolicy: cachePolicy, displayCachePolicy: displayCachePolicy, clearsFailedMarkers: reloadToken > 0)
        }.onDisappear {
            automaticRetryTask?.cancel()
            automaticRetryTask = nil
            animatedAsset = nil
            animatedAssetIdentity = nil
            loader.cancel()
            if loader.image == nil && loader.phase != .idle { loader.reset() }
        }
    }
    private var displayedImageWithFadePolicy: (
        image: UIImage, source: RemoteImageDeliverySource, allowsColdNetworkFade: Bool
    )? {
        if let image = loader.cachedImage(for: cacheIdentity) {
            return (
                image,
                loader.deliverySource(for: cacheIdentity) ?? .decodedMemory,
                loader.allowsAppearanceAnimation(for: cacheIdentity))
        }
        guard reloadToken == 0 else { return nil }
        if let image = CachedRemoteImage<Content, Placeholder>.syncMemoryCachedImage(
            urls: resolvedURLs, identity: cacheIdentity, scale: scale, targetPixelSize: targetPixelSize,
            cachePolicy: cachePolicy, displayCachePolicy: displayCachePolicy)
        {
            return (image, .decodedMemory, false)
        }
        return nil
    }
    private func retry() {
        automaticRetryTask?.cancel()
        automaticRetryTask = nil
        loader.reset()
        reloadToken &+= 1
    }
    private func scheduleAutomaticRetryIfNeeded(for phase: RemoteImageLoadingPhase) {
        guard phase == .failed, reloadToken == 0, automaticRetryTask == nil else {
            if phase != .failed {
                automaticRetryTask?.cancel()
                automaticRetryTask = nil
            }
            return
        }
        automaticRetryTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 900_000_000)
            guard !Task.isCancelled else { return }
            loader.reset()
            reloadToken &+= 1
            automaticRetryTask = nil
        }
    }
}

nonisolated enum AvatarRemoteImageURLCache {
    private struct CacheKey: Hashable, Sendable {
        let rawURL: String
        let pixelSize: Int
        let clarityPreset: RemoteImageClarityPreset
    }
    struct ResolvedPair: Equatable, Sendable {
        let thumbnailURL: URL?
        let sourceURL: URL?
    }
    private struct State {
        var entries = BoundedLRUDictionary<CacheKey, ResolvedPair>(maxCount: AvatarRemoteImageURLCache.maximumEntries)
        var missCount = 0
    }
    private static let maximumEntries = 512
    private static let lock = OSAllocatedUnfairLock(initialState: State())
    static func resolve(
        urlString: String?, pixelSize: Int, clarityPreset: RemoteImageClarityPreset = RemoteImageClarityPreset.stored()
    ) -> ResolvedPair {
        guard let urlString, !urlString.isEmpty else { return ResolvedPair(thumbnailURL: nil, sourceURL: nil) }
        let key = CacheKey(rawURL: urlString, pixelSize: pixelSize, clarityPreset: clarityPreset)
        if let cached = lock.withLock({ $0.entries.value(forKey: key) }) { return cached }
        let normalized = urlString.normalizedBiliURL()
        let pair = ResolvedPair(
            thumbnailURL: URL(string: normalized.biliAvatarThumbnailURL(size: pixelSize)),
            sourceURL: URL(string: normalized))
        lock.withLock { state in
            state.entries.setValue(pair, forKey: key)
            state.missCount += 1
        }
        return pair
    }
    static var missCountForTesting: Int { lock.withLock(\.missCount) }
    static func clear() {
        lock.withLock { state in
            state.entries.removeAll(keepingCapacity: true)
            state.missCount = 0
        }
    }
}

struct AvatarRemoteImage<Placeholder: View>: View {
    let urlString: String?
    let pixelSize: Int
    let displayCachePolicy: RemoteImageDisplayCachePolicy
    let animatesAppearance: Bool
    private let thumbnailURL, sourceURL: URL?
    @ViewBuilder let placeholder: () -> Placeholder
    init(urlString: String?, pixelSize: Int, displayCachePolicy: RemoteImageDisplayCachePolicy = .retained,
        animatesAppearance: Bool = false, @ViewBuilder placeholder: @escaping () -> Placeholder) {
        self.urlString = urlString
        self.pixelSize = pixelSize
        self.displayCachePolicy = displayCachePolicy
        self.animatesAppearance = animatesAppearance
        let resolved = AvatarRemoteImageURLCache.resolve(urlString: urlString, pixelSize: pixelSize)
        self.sourceURL = resolved.sourceURL
        self.thumbnailURL = resolved.thumbnailURL
        self.placeholder = placeholder
    }
    var body: some View {
        CachedRemoteImage(
            url: thumbnailURL, fallbackURL: sourceURL, targetPixelSize: pixelSize,
            displayCachePolicy: displayCachePolicy, animatesAppearance: animatesAppearance
        ) { $0.renderingMode(.original).resizable().scaledToFill() } placeholder: { placeholder() }
    }
}

@MainActor final class CachedRemoteImageLoader: ObservableObject {
    private struct RenderState {
        var image: UIImage?
        var phase: RemoteImageLoadingPhase = .idle
        var deliverySource: RemoteImageDeliverySource?
        var allowsAppearanceAnimation = false
    }
    @Published private var renderState = RenderState()
    var image: UIImage? { renderState.image }
    var phase: RemoteImageLoadingPhase { renderState.phase }
    var deliverySource: RemoteImageDeliverySource? { renderState.deliverySource }
    private var task: Task<Void, Never>?
    private var loadIdentity, imageIdentity: String?
    func cachedImage(for identity: String) -> UIImage? { imageIdentity == identity ? image : nil }
    func deliverySource(for identity: String) -> RemoteImageDeliverySource? {
        imageIdentity == identity ? renderState.deliverySource : nil
    }
    func allowsAppearanceAnimation(for identity: String) -> Bool {
        imageIdentity == identity && renderState.allowsAppearanceAnimation
    }
    func load(url: URL?, fallbackURL: URL? = nil, scale: CGFloat, targetPixelSize: Int?,
        cachePolicy: RemoteImageCachePolicy = .standard, displayCachePolicy: RemoteImageDisplayCachePolicy = .retained,
        priority: RemoteImageLoadPriority = .visible, clearsFailedMarkers: Bool = false) async {
        let urls = uniqueRemoteImageURLs([url, fallbackURL])
        let identity = CachedRemoteImage<EmptyView, EmptyView>.makeCacheIdentity(
            urls: urls, targetPixelSize: targetPixelSize, scale: scale, cachePolicy: cachePolicy)
        await loadResolved(
            urls: urls, identity: identity, scale: scale, targetPixelSize: targetPixelSize, cachePolicy: cachePolicy,
            displayCachePolicy: displayCachePolicy, priority: priority, clearsFailedMarkers: clearsFailedMarkers)
    }
    func loadResolved(urls: [URL], identity: String, scale: CGFloat, targetPixelSize: Int?,
        cachePolicy: RemoteImageCachePolicy = .standard, displayCachePolicy: RemoteImageDisplayCachePolicy = .retained,
        priority: RemoteImageLoadPriority = .visible, clearsFailedMarkers: Bool = false) async {
        guard !urls.isEmpty else {
            reset()
            return
        }
        if loadIdentity == identity, imageIdentity == identity, image != nil {
            if renderState.phase != .loaded { renderState.phase = .loaded }
            return
        }
        if loadIdentity == identity, let task {
            await task.value
            return
        }
        task?.cancel()
        loadIdentity = identity
        let needsClearImage = imageIdentity != identity
        if needsClearImage { imageIdentity = nil }
        if cachePolicy == .standard, displayCachePolicy.retainsImage,
            let cachedImage = RemoteImageDisplayMemoryCache.shared.imageForLoad(for: identity) {
            assignLoaded(cachedImage, identity: identity, source: .displayMemory, storeInDisplayCache: false)
            return
        }
        if cachePolicy == .standard {
            for candidateURL in urls {
                if let cachedImage = RemoteImageDecodedMemoryStore.shared.image(
                    for: candidateURL, scale: scale, targetPixelSize: targetPixelSize)
                {
                    assignLoaded(
                        cachedImage, identity: identity, source: .decodedMemory,
                        storeInDisplayCache: displayCachePolicy.retainsImage)
                    return
                }
            }
        }
        if (needsClearImage && renderState.image != nil) || renderState.phase != .loading {
            renderState = RenderState(image: needsClearImage ? nil : renderState.image, phase: .loading)
        }
        if clearsFailedMarkers {
            for candidateURL in urls {
                await RemoteImageCache.shared.clearFailure(
                    for: candidateURL, scale: scale, targetPixelSize: targetPixelSize)
            }
        }
        task = Task(priority: .userInitiated) { [weak self, identity, urls, cachePolicy, displayCachePolicy] in
            for candidateURL in urls {
                guard !Task.isCancelled else { return }
                let loadedResult = await RemoteImageCache.shared.loadWithSource(
                    url: candidateURL, scale: scale, targetPixelSize: targetPixelSize, cachePolicy: cachePolicy,
                    priority: priority)
                guard !Task.isCancelled else { return }
                guard let loadedResult else { continue }
                await MainActor.run {
                    guard let self, self.loadIdentity == identity else { return }
                    self.assignLoaded(
                        loadedResult.image, identity: identity, source: loadedResult.source,
                        storeInDisplayCache: displayCachePolicy.retainsImage)
                }
                return
            }
            await MainActor.run {
                guard let self, self.loadIdentity == identity else { return }
                if self.renderState.phase != .failed { self.renderState.phase = .failed }
                self.task = nil
            }
        }
        await task?.value
    }
    private func assignLoaded(
        _ loadedImage: UIImage,
        identity: String,
        source: RemoteImageDeliverySource,
        storeInDisplayCache: Bool
    ) {
        imageIdentity = identity
        if storeInDisplayCache { RemoteImageDisplayMemoryCache.shared.store(loadedImage, for: identity) }
        let allowsAnimation = source == .network && !RemoteImageLoadSuppressionGate.isFastScrollingNow
        renderState = RenderState(
            image: loadedImage,
            phase: .loaded,
            deliverySource: source,
            allowsAppearanceAnimation: allowsAnimation)
        task = nil
    }
    func cancel() {
        task?.cancel()
        task = nil
    }
    func reset() {
        cancel()
        loadIdentity = nil
        imageIdentity = nil
        if renderState.image != nil || renderState.phase != .idle {
            renderState = RenderState(image: nil, phase: .idle)
        }
    }
}

nonisolated private func uniqueRemoteImageURLs(_ urls: [URL?]) -> [URL] {
    urls.compactMap { $0 }.removingDuplicates()
}

actor RemoteImageCache {
    static let shared = RemoteImageCache()
    private let decodedMemoryStore: RemoteImageDecodedMemoryStore
    private let fastDiskCache: RemoteImageFastDiskCache?
    private enum ImageTaskResult {
        case image(
            UIImage,
            sourcePixelSize: CGSize?,
            allowsCaching: Bool = true,
            source: RemoteImageDeliverySource = .network)
        case failed(formatUnsupported: Bool)
        case cancelled
    }
    private struct ImageLoadWaiter {
        let priority: RemoteImageLoadPriority
        let continuation: CheckedContinuation<ImageTaskResult, Never>
    }
    private struct InFlightImageLoad {
        let id: UUID
        let task: Task<Void, Never>
        let priorityHandle: BiliNetworkTaskPriorityHandle?
        var priority: RemoteImageLoadPriority
        var waiters: [UUID: ImageLoadWaiter]
    }
    private var inFlight: [ImageCacheKey: InFlightImageLoad] = [:]
    private var inFlightKeysByIdentity: [String: Set<ImageCacheKey>] = [:]
    private var inFlightAnimatedLoads: [String: Task<RemoteImageAnimatedAsset?, Never>] = [:]
    private var hits = 0, misses = 0, stores = 0, evictions = 0, inFlightReuseCount = 0, loadTaskCount = 0
    private var failedLoads: [ImageCacheKey: Date] = [:]
    private var avifUnsupportedBaseIdentities = Set<String>()
    private var appliedBudget: RemoteImageAdaptiveBudget?
    private var lastAdaptiveBudgetCheckUptime: TimeInterval = 0
    private let adaptiveBudgetCheckInterval: TimeInterval = 2.0
    private var diskTrimTask, preconnectTask: Task<Void, Never>?
    private var session: URLSession
    private let makeSession: @Sendable () -> URLSession
    private let failedLoadTTL: TimeInterval = 2
    private let diskTrimDelayNanoseconds: UInt64 = 1_500_000_000
    private init() {
        let sessionFactory: @Sendable () -> URLSession = { BiliURLSessionFactory.makeImageSession() }
        makeSession = sessionFactory
        session = sessionFactory()
        decodedMemoryStore = RemoteImageDecodedMemoryStore.shared
        fastDiskCache = RemoteImageFastDiskCache.shared
        let initialBudget = RemoteImageAdaptiveBudget.current
        appliedBudget = initialBudget
        decodedMemoryStore.applyLimits(
            countLimit: initialBudget.memoryEntryLimit, costLimit: initialBudget.memoryCostLimit)
        fastDiskCache?.updateCapacity(initialBudget.diskCapacity)
        BiliURLSessionFactory.imageURLCache.memoryCapacity = initialBudget.urlCacheMemoryCapacity
        BiliURLSessionFactory.imageURLCache.diskCapacity = 0
        let legacyURL = BiliURLSessionFactory.legacyImageURLCacheDirectoryURL
        if FileManager.default.fileExists(atPath: legacyURL.path) {
            Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: legacyURL)
            }
        }
    }
    #if DEBUG
        init(
            sessionFactory: @escaping @Sendable () -> URLSession,
            decodedMemoryStore: RemoteImageDecodedMemoryStore = RemoteImageDecodedMemoryStore(),
            fastDiskCache: RemoteImageFastDiskCache? = nil
        ) {
            makeSession = sessionFactory
            session = sessionFactory()
            self.decodedMemoryStore = decodedMemoryStore
            self.fastDiskCache = fastDiskCache
            let initialBudget = RemoteImageAdaptiveBudget.current
            appliedBudget = initialBudget
            decodedMemoryStore.applyLimits(
                countLimit: initialBudget.memoryEntryLimit, costLimit: initialBudget.memoryCostLimit)
            fastDiskCache?.updateCapacity(initialBudget.diskCapacity)
        }
    #endif
    func applyAdaptiveBudget() { applyAdaptiveBudgetIfNeeded(force: true) }
    func clearMemoryCache(cancelInFlight: Bool = false) {
        let evicted = decodedMemoryStore.clear()
        if RemoteImageDiagnosticsSettings.isRecordingEnabled { evictions += evicted }
        if cancelInFlight { cancelAllInFlightLoads() }
    }
    func preconnectImageHost(force: Bool = false) async {
        let activeSession = session
        preconnectTask?.cancel()
        let task = Task(priority: .utility) {
            guard !Task.isCancelled else { return }
            _ = await BiliNetworkPreconnectCoordinator.shared.preconnect(
                urls: [BiliURLSessionFactory.preconnectImageURL], using: activeSession, assumesHTTP3: true, force: force)
        }
        preconnectTask = task
        await task.value
    }
    func refreshNetworkSessionForPathChange() {
        applyAdaptiveBudgetIfNeeded(force: true)
        RemoteImageCDNHealthMemory.shared.reset()
        preconnectTask?.cancel()
        preconnectTask = nil
        let oldSession = session
        session = makeSession()
        oldSession.finishTasksAndInvalidate()
        cancelAllInFlightLoads()
    }
    private func cancelAllInFlightLoads() {
        let activeLoads = Array(inFlight.values)
        inFlight.removeAll()
        inFlightKeysByIdentity.removeAll()
        let activeAnimated = Array(inFlightAnimatedLoads.values)
        inFlightAnimatedLoads.removeAll()
        failedLoads.removeAll()
        for load in activeLoads {
            load.task.cancel()
            load.waiters.values.forEach { $0.continuation.resume(returning: .cancelled) }
        }
        for task in activeAnimated {
            task.cancel()
        }
    }
    func image(for url: URL, scale: CGFloat = 1, targetPixelSize: Int? = nil,
        decodePolicy: RemoteImageDecodePolicy = .standard) -> UIImage? {
        if let image = cachedImage(
            for: url, scale: scale, targetPixelSize: targetPixelSize, decodePolicy: decodePolicy) {
            if RemoteImageDiagnosticsSettings.isRecordingEnabled { hits += 1 }
            return image
        }
        if RemoteImageDiagnosticsSettings.isRecordingEnabled { misses += 1 }
        return nil
    }
    func sourcePixelSize(for url: URL) -> CGSize? {
        decodedMemoryStore.sourcePixelSize(forIdentity: url.absoluteString.biliImageCacheIdentityURLString())
    }
    func existingDiskFileURL(for url: URL) -> URL? {
        let rawURL = url.absoluteString
        let identity = rawURL.biliImageCacheIdentityURLString()
        let exactIdentity = RemoteImageDecodedMemoryStore.exactScopedIdentity(
            identity: identity, sourceMaxSide: rawURL.biliImageSourceMaxPixelSide)
        if let found = fastDiskCache?.existingFileURL(forIdentity: exactIdentity) {
            return found
        }
        if rawURL.biliImageSourceMaxPixelSide != nil {
            let unscopedIdentity = RemoteImageDecodedMemoryStore.exactScopedIdentity(
                identity: identity, sourceMaxSide: nil)
            return fastDiskCache?.existingFileURL(forIdentity: unscopedIdentity)
        }
        return nil
    }
    func loadAnimatedAsset(
        url: URL,
        scale: CGFloat = 1,
        targetPixelSize: Int? = nil,
        maxBytes: Int? = nil,
        priority: RemoteImageLoadPriority = .visible
    ) async -> RemoteImageAnimatedAsset? {
        let isConstrained = AnimatedImageAutoplayPolicy.isCurrentlyConstrained
        let resolvedMaxBytes = maxBytes ?? AnimatedImageAutoplayPolicy.inlineMaxBytes(isConstrained: isConstrained)
        let effectiveTargetPixelSize = effectiveTargetPixelSize(
            targetPixelSize, scale: scale, decodePolicy: .standard)
        let rawURL = url.absoluteString
        let identity = rawURL.biliImageCacheIdentityURLString()
        let diskIdentity = RemoteImageDecodedMemoryStore.exactScopedIdentity(
            identity: identity, sourceMaxSide: rawURL.biliImageSourceMaxPixelSide)
        let animatedInFlightKey = "\(diskIdentity)#px=\(effectiveTargetPixelSize)#max=\(resolvedMaxBytes)"
        if let existingTask = inFlightAnimatedLoads[animatedInFlightKey] {
            return await existingTask.value
        }
        let existingURL = fastDiskCache?.existingFileURL(forIdentity: diskIdentity)
        let activeSession = session
        let activeFastDiskCache = fastDiskCache
        let activeDecodedMemoryStore = decodedMemoryStore
        let storeKey = cacheKey(for: url, scale: scale, targetPixelSize: targetPixelSize)
        let task = Task.detached(priority: priority.taskPriority) { () -> RemoteImageAnimatedAsset? in
            if let existingURL {
                let fileBytes = (try? existingURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                let metadata = AnimatedImageMetadata.inspect(fileURL: existingURL)
                if let decoded = await RemoteImageDecodePool.readAndDecodeFromDisk(
                    fileURL: existingURL, scale: scale, targetPixelSize: effectiveTargetPixelSize, priority: priority)
                {
                    let frameCount = metadata?.frameCount ?? 1
                    let withinLimit = fileBytes <= 0 || fileBytes <= resolvedMaxBytes
                    activeDecodedMemoryStore.store(
                        decoded.image, forCacheKey: storeKey.stringKey, identity: storeKey.identity,
                        sourcePixelSize: decoded.sourcePixelSize)
                    return RemoteImageAnimatedAsset(
                        image: decoded.image,
                        fileURL: withinLimit ? existingURL : nil,
                        frameCount: frameCount,
                        sourcePixelSize: decoded.sourcePixelSize,
                        didFallbackToStatic: !withinLimit)
                }
                guard !Task.isCancelled else { return nil }
            }
            var request = URLRequest(url: url)
            request.cachePolicy = .returnCacheDataElseLoad
            for (headerKey, headerValue) in BiliURLSessionFactory.imageHeaders() {
                request.setValue(headerValue, forHTTPHeaderField: headerKey)
            }
            let outcome = await Self.fetchDataWithByteLimit(
                session: activeSession, request: request, maxBytes: resolvedMaxBytes,
                priority: priority.networkTaskPriority)
            switch outcome {
            case .oversized:
                guard !Task.isCancelled,
                      let fallbackString = SharedBiliImageTransport.staticThumbnailFallbackURL(
                        for: rawURL, maxSide: targetPixelSize ?? 480),
                      let fallbackURL = URL(string: fallbackString),
                      fallbackURL != url,
                      let fallbackImage = await self.load(
                        url: fallbackURL, scale: scale, targetPixelSize: targetPixelSize, priority: priority)
                else { return nil }
                let fallbackPixelSize = await self.sourcePixelSize(for: fallbackURL)
                return RemoteImageAnimatedAsset(
                    image: fallbackImage, fileURL: nil, frameCount: 1,
                    sourcePixelSize: fallbackPixelSize, didFallbackToStatic: true)
            case .cancelled, .failed:
                return nil
            case .data(let data, let response):
                guard !Task.isCancelled else { return nil }
                let metadata = AnimatedImageMetadata.inspect(data: data)
                guard let decoded = await RemoteImageDecodePool.decode(
                    data: data, scale: scale, targetPixelSize: effectiveTargetPixelSize, priority: priority)
                else { return nil }
                let allowsCaching = RemoteImageResponseCachePolicy.allowsDiskPersistence(
                    response: response, byteCount: data.count, maxBytes: max(resolvedMaxBytes, 24 * 1024 * 1024))
                var persistedURL: URL?
                if allowsCaching {
                    persistedURL = await activeFastDiskCache?.storeAndReturnFileURL(data, forIdentity: diskIdentity)
                    if let persistedURL, let metadata {
                        AnimatedImageMetadata.storeCached(metadata, forFileURL: persistedURL)
                    }
                }
                activeDecodedMemoryStore.store(
                    decoded.image, forCacheKey: storeKey.stringKey, identity: storeKey.identity,
                    sourcePixelSize: decoded.sourcePixelSize)
                return RemoteImageAnimatedAsset(
                    image: decoded.image,
                    fileURL: persistedURL,
                    frameCount: metadata?.frameCount ?? 1,
                    sourcePixelSize: decoded.sourcePixelSize,
                    didFallbackToStatic: false)
            }
        }
        inFlightAnimatedLoads[animatedInFlightKey] = task
        let result = await task.value
        if inFlightAnimatedLoads[animatedInFlightKey] == task {
            inFlightAnimatedLoads.removeValue(forKey: animatedInFlightKey)
        }
        return result
    }
    private enum StreamingImageDownloadOutcome: Sendable {
        case data(Data, HTTPURLResponse)
        case oversized
        case failed
        case cancelled
    }
    private final class BoundedImageDataDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        let maxBytes: Int
        private let lock = NSLock()
        private var exceededLimit = false
        private var receivedBytes = 0

        init(maxBytes: Int) { self.maxBytes = maxBytes }

        var didExceedLimit: Bool { lock.withLock { exceededLimit } }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            guard let http = response as? HTTPURLResponse else {
                completionHandler(.cancel)
                return
            }
            let expected = http.expectedContentLength
            if expected > 0 && expected > Int64(maxBytes) {
                lock.withLock { exceededLimit = true }
                completionHandler(.cancel)
                return
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let shouldCancel = lock.withLock { () -> Bool in
                if exceededLimit || receivedBytes + data.count > maxBytes {
                    exceededLimit = true
                    return true
                }
                receivedBytes += data.count
                return false
            }
            if shouldCancel { dataTask.cancel() }
        }
    }
    private static func fetchDataWithByteLimit(
        session: URLSession, request: URLRequest, maxBytes: Int, priority: Float
    ) async -> StreamingImageDownloadOutcome {
        let delegate = BoundedImageDataDelegate(maxBytes: maxBytes)
        do {
            let (data, response) = try await session.data(for: request, delegate: delegate)
            if delegate.didExceedLimit { return .oversized }
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return .failed
            }
            guard data.count <= maxBytes else { return .oversized }
            guard !data.isEmpty else { return .failed }
            return .data(data, http)
        } catch {
            if delegate.didExceedLimit { return .oversized }
            if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                return .cancelled
            }
            return .failed
        }
    }
    func clearDiskCache() async {
        diskTrimTask?.cancel()
        diskTrimTask = nil
        BiliURLSessionFactory.imageURLCache.removeAllCachedResponses()
        avifUnsupportedBaseIdentities.removeAll()
        await fastDiskCache?.clear()
        let legacyURL = BiliURLSessionFactory.legacyImageURLCacheDirectoryURL
        if FileManager.default.fileExists(atPath: legacyURL.path) {
            await Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: legacyURL)
            }.value
        }
    }
    func clearFailure(for url: URL, scale: CGFloat = 1, targetPixelSize: Int? = nil,
        decodePolicy: RemoteImageDecodePolicy = .standard) {
        let key = cacheKey(for: url, scale: scale, targetPixelSize: targetPixelSize, decodePolicy: decodePolicy)
        failedLoads[key] = nil
        avifUnsupportedBaseIdentities.remove(url.absoluteString.biliImageOriginalURL())
    }
    func statistics() -> RemoteImageCacheStatistics {
        applyAdaptiveBudgetIfNeeded()
        let budget = appliedBudget ?? RemoteImageAdaptiveBudget.current
        trimDiskCacheIfNeeded(budget: budget)
        let fastDiskUsage = fastDiskCache?.currentDiskUsage ?? 0
        let reportedDiskCapacity = fastDiskCache?.currentCapacityBytes ?? budget.diskCapacity
        return RemoteImageCacheStatistics(memoryEntryCount: decodedMemoryStore.trackedEntryCount,
            inFlightCount: inFlight.count, memoryCostLimit: decodedMemoryStore.totalCostLimit,
            diskUsage: fastDiskUsage + BiliURLSessionFactory.imageURLCache.currentDiskUsage,
            diskCapacity: reportedDiskCapacity, hits: hits, misses: misses, stores: stores,
            evictions: evictions, inFlightReuseCount: inFlightReuseCount, loadTaskCount: loadTaskCount)
    }
    func resetDiagnostics() {
        hits = 0
        misses = 0
        stores = 0
        evictions = 0
        inFlightReuseCount = 0
        loadTaskCount = 0
        RemoteImageCDNHealthMemory.shared.resetDiagnostics()
    }
    func prefetch(_ urls: [URL], scale: CGFloat = 1, targetPixelSize: Int? = 760, maximumConcurrentLoads: Int = 3,
        decodePolicy: RemoteImageDecodePolicy = .standard) async {
        await prefetch(
            urls.map { RemoteImageSource(url: $0) }, scale: scale, targetPixelSize: targetPixelSize,
            maximumConcurrentLoads: maximumConcurrentLoads, decodePolicy: decodePolicy)
    }
    func prefetch(_ sources: [RemoteImageSource], scale: CGFloat = 1, targetPixelSize: Int? = 760,
        maximumConcurrentLoads: Int = 3, decodePolicy: RemoteImageDecodePolicy = .standard) async {
        await RemoteImageLoadSuppressionGate.shared.waitUntilAllowed(priority: .prefetch)
        guard !Task.isCancelled else { return }
        applyAdaptiveBudgetIfNeeded()
        let imageBudget = RemoteImagePrefetchBudget.current
        var seen = Set<String>()
        let uniqueSources = sources.filter {
            let id = $0.urls.map(\.absoluteString).joined(separator: "|")
            return !id.isEmpty && seen.insert(id).inserted
        }
        let candidates = uniqueSources.prefix(imageBudget.maximumURLs).filter { source in
            source.urls.contains { url in
                let key = cacheKey(for: url, scale: scale, targetPixelSize: targetPixelSize, decodePolicy: decodePolicy)
                return cachedImage(for: url, scale: scale, targetPixelSize: targetPixelSize, decodePolicy: decodePolicy)
                    == nil && inFlight[key] == nil && !isTemporarilyFailed(key)
            }
        }
        guard !candidates.isEmpty else { return }
        let concurrentLoads = min(max(maximumConcurrentLoads, 1), imageBudget.maximumConcurrentLoads)
        await withTaskGroup(of: Void.self) { group in
            var iterator = candidates.makeIterator()
            for _ in 0..<concurrentLoads {
                guard let source = iterator.next() else { break }
                group.addTask {
                    await self.prefetchOne(
                        source, scale: scale, targetPixelSize: targetPixelSize, decodePolicy: decodePolicy)
                }
            }
            while await group.next() != nil {
                guard !Task.isCancelled else {
                    group.cancelAll()
                    return
                }
                if let source = iterator.next() {
                    group.addTask {
                        await self.prefetchOne(
                            source, scale: scale, targetPixelSize: targetPixelSize, decodePolicy: decodePolicy)
                    }
                }
            }
        }
    }
    func load(url: URL, scale: CGFloat, targetPixelSize: Int? = nil, cachePolicy: RemoteImageCachePolicy = .standard,
        priority: RemoteImageLoadPriority = .visible, decodePolicy: RemoteImageDecodePolicy = .standard
    ) async -> UIImage? {
        await loadWithSource(
            url: url, scale: scale, targetPixelSize: targetPixelSize, cachePolicy: cachePolicy,
            priority: priority, decodePolicy: decodePolicy)?.image
    }
    func loadWithSource(
        url: URL, scale: CGFloat, targetPixelSize: Int? = nil, cachePolicy: RemoteImageCachePolicy = .standard,
        priority: RemoteImageLoadPriority = .visible, decodePolicy: RemoteImageDecodePolicy = .standard
    ) async -> RemoteImageLoadResult? {
        if cachePolicy == .standard,
            let cached = cachedImage(
                for: url, scale: scale, targetPixelSize: targetPixelSize, decodePolicy: decodePolicy) {
            if RemoteImageDiagnosticsSettings.isRecordingEnabled { hits += 1 }
            return RemoteImageLoadResult(image: cached, source: .decodedMemory)
        }
        applyAdaptiveBudgetIfNeeded()
        if priority != .visible || RemoteImageDiagnosticsSettings.isRecordingEnabled {
            await RemoteImageLoadSuppressionGate.shared.waitUntilAllowed(priority: priority)
        }
        guard !Task.isCancelled else { return nil }
        let webpFallbackURL = url.absoluteString.biliResizeWebPFallbackURLString().flatMap(URL.init(string:))
        let baseIdentity = webpFallbackURL != nil ? url.absoluteString.biliImageOriginalURL() : nil
        let primaryURL: URL
        let secondaryFallbackURL: URL?
        if let webpFallbackURL, let baseIdentity, avifUnsupportedBaseIdentities.contains(baseIdentity) {
            primaryURL = webpFallbackURL
            secondaryFallbackURL = nil
        } else {
            primaryURL = url
            secondaryFallbackURL = webpFallbackURL
        }
        let primaryOutcome = await loadCandidateChain(
            for: primaryURL, scale: scale, targetPixelSize: targetPixelSize, cachePolicy: cachePolicy,
            priority: priority, decodePolicy: decodePolicy, allowsImmediateFormatFallback: secondaryFallbackURL != nil)
        switch primaryOutcome {
        case .image(let image, _, _, let source):
            return RemoteImageLoadResult(image: image, source: source)
        case .cancelled: return nil
        case .failed(let formatUnsupported):
            if formatUnsupported, let baseIdentity { recordAVIFUnsupported(baseIdentity: baseIdentity) }
            guard let secondaryFallbackURL, !Task.isCancelled else { return nil }
            let fallbackKey = cacheKey(
                for: secondaryFallbackURL, scale: scale, targetPixelSize: targetPixelSize, decodePolicy: decodePolicy)
            failedLoads[fallbackKey] = nil
            let fallbackOutcome = await loadCandidateChain(
                for: secondaryFallbackURL, scale: scale, targetPixelSize: targetPixelSize, cachePolicy: cachePolicy,
                priority: priority, decodePolicy: decodePolicy, allowsImmediateFormatFallback: false)
            if case .image(let image, _, _, let source) = fallbackOutcome {
                return RemoteImageLoadResult(image: image, source: source)
            }
            return nil
        }
    }
    private func loadCandidateChain(
        for url: URL, scale: CGFloat, targetPixelSize: Int?, cachePolicy: RemoteImageCachePolicy,
        priority: RemoteImageLoadPriority, decodePolicy: RemoteImageDecodePolicy, allowsImmediateFormatFallback: Bool
    ) async -> ImageTaskResult {
        let candidateURLs = imageCandidateURLs(for: url)
        var lastFormatUnsupported = false
        for candidateURL in candidateURLs {
            guard !Task.isCancelled else { return .cancelled }
            var result = await loadSingle(
                url: candidateURL, originalURL: url, scale: scale, targetPixelSize: targetPixelSize,
                cachePolicy: cachePolicy, priority: priority, decodePolicy: decodePolicy)
            assertIsolated()
            if case .cancelled = result {
                guard !Task.isCancelled else { return .cancelled }
                result = await loadSingle(
                    url: candidateURL, originalURL: url, scale: scale, targetPixelSize: targetPixelSize,
                    cachePolicy: cachePolicy, priority: priority, decodePolicy: decodePolicy)
                assertIsolated()
            }
            if Task.isCancelled { return .cancelled }
            switch result {
            case .image: return result
            case .failed(let formatUnsupported):
                lastFormatUnsupported = formatUnsupported
                if formatUnsupported && allowsImmediateFormatFallback { return .failed(formatUnsupported: true) }
                continue
            case .cancelled: return .cancelled
            }
        }
        return .failed(formatUnsupported: lastFormatUnsupported)
    }
    private func recordAVIFUnsupported(baseIdentity: String) {
        if avifUnsupportedBaseIdentities.count >= 512 { avifUnsupportedBaseIdentities.removeAll(keepingCapacity: true) }
        avifUnsupportedBaseIdentities.insert(baseIdentity)
    }
    private func loadSingle(url: URL, originalURL: URL, scale: CGFloat, targetPixelSize: Int?,
        cachePolicy: RemoteImageCachePolicy, priority: RemoteImageLoadPriority, decodePolicy: RemoteImageDecodePolicy
    ) async -> ImageTaskResult {
        let key = cacheKey(for: url, scale: scale, targetPixelSize: targetPixelSize, decodePolicy: decodePolicy)
        if cachePolicy == .standard, let cached = cachedImage(
                for: url, scale: scale, targetPixelSize: targetPixelSize, decodePolicy: decodePolicy) {
            if RemoteImageDiagnosticsSettings.isRecordingEnabled { hits += 1 }
            return .image(cached, sourcePixelSize: sourcePixelSize(for: url), source: .decodedMemory)
        }
        guard !isTemporarilyFailed(key) else {
            if RemoteImageDiagnosticsSettings.isRecordingEnabled { misses += 1 }
            return .failed(formatUnsupported: false)
        }
        guard !Task.isCancelled else { return .cancelled }
        let waiterID = UUID()
        let result = await withTaskCancellationHandler {
            await self.awaitSingleLoadWaiter(waiterID: waiterID, key: key, url: url, originalURL: originalURL,
                scale: scale, targetPixelSize: targetPixelSize, cachePolicy: cachePolicy, priority: priority,
                decodePolicy: decodePolicy)
        } onCancel: {
            Task { await self.cancelWaiter(waiterID, for: key) }
        }
        assertIsolated()
        return result
    }
    @inline(never) private func awaitSingleLoadWaiter(
        waiterID: UUID, key: ImageCacheKey, url: URL, originalURL: URL, scale: CGFloat, targetPixelSize: Int?,
        cachePolicy: RemoteImageCachePolicy, priority: RemoteImageLoadPriority, decodePolicy: RemoteImageDecodePolicy
    ) async -> ImageTaskResult {
        let result: ImageTaskResult = await withCheckedContinuation { continuation in
            assertIsolated()
            if Task.isCancelled {
                continuation.resume(returning: .cancelled)
                return
            }
            if cachePolicy == .standard, let targetKey = reusableInFlightKey(for: key), var load = inFlight[targetKey] {
                if RemoteImageDiagnosticsSettings.isRecordingEnabled { inFlightReuseCount += 1 }
                load.waiters[waiterID] = ImageLoadWaiter(priority: priority, continuation: continuation)
                if priority == .visible, load.priority == .prefetch {
                    load.priority = .visible
                    load.priorityHandle?.promote(to: priority.networkTaskPriority)
                    ResourceLoadingDiagnostics.shared.record(.visibleImagePromoted)
                }
                inFlight[targetKey] = load
                return
            }
            insertInFlight(makeLoadTask(key: key, url: url, originalURL: originalURL, scale: scale,
                targetPixelSize: targetPixelSize, cachePolicy: cachePolicy, priority: priority,
                decodePolicy: decodePolicy, initialWaiterID: waiterID, initialContinuation: continuation), for: key)
        }
        assertIsolated()
        return result
    }
    private func insertInFlight(_ load: InFlightImageLoad, for key: ImageCacheKey) {
        inFlight[key] = load
        inFlightKeysByIdentity[key.coalescingGroupKey, default: []].insert(key)
    }
    private func removeInFlight(for key: ImageCacheKey) {
        inFlight[key] = nil
        let groupKey = key.coalescingGroupKey
        guard var keys = inFlightKeysByIdentity[groupKey] else { return }
        keys.remove(key)
        if keys.isEmpty {
            inFlightKeysByIdentity.removeValue(forKey: groupKey)
        } else {
            inFlightKeysByIdentity[groupKey] = keys
        }
    }
    private func reusableInFlightKey(for key: ImageCacheKey) -> ImageCacheKey? {
        if inFlight[key] != nil { return key }
        guard let requestedPixelSize = key.targetPixelSize,
            let candidateKeys = inFlightKeysByIdentity[key.coalescingGroupKey],
            !candidateKeys.isEmpty
        else { return nil }
        let matchingSizes = candidateKeys.map(\.coalescingPixelSize)
        guard let bestPixelSize = RemoteImageBucketCoalescingPolicy.reusableLargerBucket(
            requestedPixelSize: requestedPixelSize, availablePixelSizes: matchingSizes)
        else { return nil }
        return candidateKeys.first { $0.coalescingPixelSize == bestPixelSize }
    }
    private func cancelWaiter(_ waiterID: UUID, for key: ImageCacheKey) {
        let resolvedKey: ImageCacheKey
        if inFlight[key]?.waiters[waiterID] != nil {
            resolvedKey = key
        } else if let candidateKeys = inFlightKeysByIdentity[key.coalescingGroupKey],
            let coalesced = candidateKeys.first(where: { inFlight[$0]?.waiters[waiterID] != nil })
        {
            resolvedKey = coalesced
        } else if let coalesced = inFlight.first(where: { $0.value.waiters[waiterID] != nil })?.key {
            resolvedKey = coalesced
        } else {
            return
        }
        guard var load = inFlight[resolvedKey], let waiter = load.waiters.removeValue(forKey: waiterID) else { return }
        if load.waiters.isEmpty {
            removeInFlight(for: resolvedKey)
            load.task.cancel()
        } else {
            let remainingPriority: RemoteImageLoadPriority =
                load.waiters.values.contains { $0.priority == .visible } ? .visible : .prefetch
            if load.priority != remainingPriority {
                load.priority = remainingPriority
                load.priorityHandle?.setPriority(remainingPriority.networkTaskPriority)
            }
            inFlight[resolvedKey] = load
        }
        waiter.continuation.resume(returning: .cancelled)
    }
    private func finish(key: ImageCacheKey, loadID: UUID, result: ImageTaskResult) {
        guard let load = inFlight[key], load.id == loadID else { return }
        removeInFlight(for: key)
        switch result {
        case .image(let image, let sourcePixelSize, let allowsCaching, _):
            failedLoads[key] = nil
            if allowsCaching {
                decodedMemoryStore.store(image, forCacheKey: key.stringKey, identity: key.identity,
                    sourcePixelSize: sourcePixelSize)
                if RemoteImageDiagnosticsSettings.isRecordingEnabled { stores += 1 }
                scheduleDiskTrimIfNeeded()
                ResourceCacheAutoTrim.schedule()
            }
        case .cancelled:
            failedLoads[key] = nil
        case .failed(let formatUnsupported):
            if !formatUnsupported { failedLoads[key] = Date() }
        }
        for waiter in load.waiters.values { waiter.continuation.resume(returning: result) }
    }
    private func prefetchOne(_ source: RemoteImageSource, scale: CGFloat, targetPixelSize: Int?,
        decodePolicy: RemoteImageDecodePolicy) async {
        guard !Task.isCancelled else { return }
        for url in source.urls {
            if await load(url: url, scale: scale, targetPixelSize: targetPixelSize, cachePolicy: .standard,
                priority: .prefetch, decodePolicy: decodePolicy) != nil
            { return }
        }
    }
    private func makeLoadTask(key: ImageCacheKey, url: URL, originalURL: URL, scale: CGFloat, targetPixelSize: Int?,
        cachePolicy: RemoteImageCachePolicy, priority: RemoteImageLoadPriority, decodePolicy: RemoteImageDecodePolicy,
        initialWaiterID: UUID, initialContinuation: CheckedContinuation<ImageTaskResult, Never>) -> InFlightImageLoad {
        let session = session
        let fastDiskCache = fastDiskCache
        let effectiveTargetPixelSize = effectiveTargetPixelSize(
            targetPixelSize, scale: scale, decodePolicy: decodePolicy)
        let isAVIFThumbnail = url.absoluteString.biliResizeWebPFallbackURLString() != nil
        var request = URLRequest(url: url)
        request.cachePolicy = cachePolicy.requestCachePolicy
        for (headerKey, headerValue) in BiliURLSessionFactory.imageHeaders() {
            request.setValue(headerValue, forHTTPHeaderField: headerKey)
        }
        let retryPolicy: BiliNetworkRetryPolicy =
            RemoteImageCDNFailoverPolicy.isEligible(url) ? .imageFailover : .image
        if RemoteImageDiagnosticsSettings.isRecordingEnabled { loadTaskCount += 1 }
        let loadID = UUID()
        let networkPriority = priority.networkTaskPriority
        let priorityHandle = BiliNetworkTaskPriorityHandle(priority: networkPriority)
        let diskIdentity = RemoteImageDecodedMemoryStore.exactScopedIdentity(
            identity: key.identity, sourceMaxSide: key.sourceMaxSide)
        let task = Task.detached(priority: priority.taskPriority) { [weak self] in
            let result: ImageTaskResult = await {
                guard !Task.isCancelled else {
                    RemoteImageCDNHealthMemory.shared.recordCancellation(for: url)
                    return .cancelled
                }
                if cachePolicy == .standard, let diskFileURL = fastDiskCache?.existingFileURL(forIdentity: diskIdentity) {
                    if let decoded = await RemoteImageDecodePool.readAndDecodeFromDisk(
                        fileURL: diskFileURL, scale: scale, targetPixelSize: effectiveTargetPixelSize,
                        priority: priority)
                    {
                        return .image(decoded.image, sourcePixelSize: decoded.sourcePixelSize, source: .disk)
                    }
                    guard !Task.isCancelled else { return .cancelled }
                }
                RemoteImageCDNHealthMemory.shared.recordRequest(for: url, originalURL: originalURL)
                do {
                    let (data, response) = try await BiliNetworkRetry.data(
                        session: session, request: request, priority: networkPriority, priorityHandle: priorityHandle,
                        policy: retryPolicy)
                    guard !Task.isCancelled else {
                        RemoteImageCDNHealthMemory.shared.recordCancellation(for: url)
                        return .cancelled
                    }
                    guard let response = response as? HTTPURLResponse else {
                        RemoteImageCDNHealthMemory.shared.recordOtherFailure(for: url)
                        return .failed(formatUnsupported: false)
                    }
                    guard (200..<300).contains(response.statusCode) else {
                        if isAVIFThumbnail && [400, 404, 415, 422].contains(response.statusCode) {
                            return .failed(formatUnsupported: true)
                        }
                        if RemoteImageCDNFailoverPolicy.shouldDemote(statusCode: response.statusCode) {
                            RemoteImageCDNHealthMemory.shared.recordTransientFailure(for: url)
                        } else { RemoteImageCDNHealthMemory.shared.recordHTTPFailure(for: url) }
                        return .failed(formatUnsupported: false)
                    }
                    guard RemoteImageResponseCachePolicy.acceptsDownloadedByteCount(data.count) else {
                        RemoteImageCDNHealthMemory.shared.recordDecodeFailure(for: url)
                        return .failed(formatUnsupported: false)
                    }
                    RemoteImageCDNHealthMemory.shared.recordSuccess(for: url)
                    guard let decoded = await RemoteImageDecodePool.decode(
                        data: data, scale: scale, targetPixelSize: effectiveTargetPixelSize, priority: priority)
                    else {
                        guard !Task.isCancelled else {
                            RemoteImageCDNHealthMemory.shared.recordCancellation(for: url)
                            return .cancelled
                        }
                        if isAVIFThumbnail { return .failed(formatUnsupported: true) }
                        RemoteImageCDNHealthMemory.shared.recordDecodeFailure(for: url)
                        return .failed(formatUnsupported: false)
                    }
                    let allowsCaching = RemoteImageResponseCachePolicy.allowsDiskPersistence(
                        response: response, byteCount: data.count)
                    if cachePolicy == .standard, allowsCaching {
                        fastDiskCache?.store(data, forIdentity: diskIdentity)
                    }
                    return .image(
                        decoded.image, sourcePixelSize: decoded.sourcePixelSize, allowsCaching: allowsCaching,
                        source: .network)
                } catch {
                    if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                        RemoteImageCDNHealthMemory.shared.recordCancellation(for: url)
                        return .cancelled
                    } else if RemoteImageCDNFailoverPolicy.shouldDemote(error: error) {
                        RemoteImageCDNHealthMemory.shared.recordTransientFailure(for: url)
                    } else { RemoteImageCDNHealthMemory.shared.recordOtherFailure(for: url) }
                    return .failed(formatUnsupported: false)
                }
            }()
            await self?.finish(key: key, loadID: loadID, result: result)
        }
        return InFlightImageLoad(id: loadID, task: task, priorityHandle: priorityHandle, priority: priority,
            waiters: [initialWaiterID: ImageLoadWaiter(priority: priority, continuation: initialContinuation)])
    }
    private func cacheKey(for url: URL, scale: CGFloat, targetPixelSize: Int?,
        decodePolicy: RemoteImageDecodePolicy = .standard) -> ImageCacheKey {
        let rawURL = url.absoluteString
        return ImageCacheKey(
            identity: rawURL.biliImageCacheIdentityURLString(),
            targetPixelSize: effectiveTargetPixelSize(targetPixelSize, scale: scale, decodePolicy: decodePolicy),
            sourceMaxSide: rawURL.biliImageSourceMaxPixelSide)
    }
    private func cachedImage(for url: URL, scale: CGFloat, targetPixelSize: Int?,
        decodePolicy: RemoteImageDecodePolicy = .standard) -> UIImage? {
        decodedMemoryStore.image(
            for: url, scale: scale, targetPixelSize: targetPixelSize, decodePolicy: decodePolicy
        )
    }
    private func imageCandidateURLs(for url: URL) -> [URL] {
        RemoteImageCDNHealthMemory.shared.orderedCandidates(for: [url])
    }
    private func isTemporarilyFailed(_ key: ImageCacheKey) -> Bool {
        guard let failedAt = failedLoads[key] else { return false }
        if Date().timeIntervalSince(failedAt) < failedLoadTTL { return true }
        failedLoads[key] = nil
        return false
    }
    private func applyAdaptiveBudgetIfNeeded(force: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        if !force, appliedBudget != nil, now - lastAdaptiveBudgetCheckUptime < adaptiveBudgetCheckInterval {
            return
        }
        lastAdaptiveBudgetCheckUptime = now
        RemoteImageDecodePool.applyAdaptiveEnvironment(PlaybackEnvironment.current)
        let budget = RemoteImageAdaptiveBudget.current
        guard appliedBudget != budget else { return }
        appliedBudget = budget
        decodedMemoryStore.applyLimits(countLimit: budget.memoryEntryLimit, costLimit: budget.memoryCostLimit)
        fastDiskCache?.updateCapacity(budget.diskCapacity)
        BiliURLSessionFactory.imageURLCache.memoryCapacity = budget.urlCacheMemoryCapacity
        BiliURLSessionFactory.imageURLCache.diskCapacity = 0
        if budget.trimsMemoryImmediately { clearMemoryCache(cancelInFlight: false) }
        trimDiskCacheIfNeeded(budget: budget)
    }
    private func scheduleDiskTrimIfNeeded() {
        guard diskTrimTask == nil else { return }
        diskTrimTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: self.diskTrimDelayNanoseconds)
            guard !Task.isCancelled else { return }
            await self.performScheduledDiskTrim()
        }
    }
    private func performScheduledDiskTrim() {
        diskTrimTask = nil
        applyAdaptiveBudgetIfNeeded()
        trimDiskCacheIfNeeded(budget: appliedBudget ?? RemoteImageAdaptiveBudget.current)
    }
    private func trimDiskCacheIfNeeded(budget: RemoteImageAdaptiveBudget) {
        if budget.trimsDiskWhenOverBudget, let fastDiskCache,
            fastDiskCache.currentDiskUsage > budget.diskCapacity + budget.diskTrimSlackBytes
        {
            fastDiskCache.trim(to: max(0, budget.diskCapacity - budget.diskTrimSlackBytes / 2))
        }
    }
    private func effectiveTargetPixelSize(_ targetPixelSize: Int?, scale: CGFloat,
        decodePolicy: RemoteImageDecodePolicy = .standard) -> Int {
        RemoteImageDecodeSizing.effectiveTargetPixelSize(
            targetPixelSize, scale: scale, policy: decodePolicy, environment: PlaybackEnvironment.current)
    }
}

nonisolated private struct RemoteImagePrefetchBudget: Sendable {
    let maximumURLs, maximumConcurrentLoads: Int
    nonisolated static var current: RemoteImagePrefetchBudget {
        let env = PlaybackEnvironment.current
        if env.isLowPowerModeEnabled || env.isThermallyConstrained {
            return RemoteImagePrefetchBudget(maximumURLs: 4, maximumConcurrentLoads: 1)
        }
        return (env.networkClass == .wifi || env.networkClass == .unknown)
            ? RemoteImagePrefetchBudget(maximumURLs: 16, maximumConcurrentLoads: 6)
            : RemoteImagePrefetchBudget(maximumURLs: 8, maximumConcurrentLoads: 3)
    }
}

nonisolated private struct RemoteImageAdaptiveBudget: Equatable, Sendable {
    let memoryEntryLimit, memoryCostLimit, urlCacheMemoryCapacity, diskCapacity, diskTrimSlackBytes: Int
    let trimsMemoryImmediately, trimsDiskWhenOverBudget: Bool
    nonisolated static var current: RemoteImageAdaptiveBudget {
        let env = PlaybackEnvironment.current
        if env.isLowPowerModeEnabled || env.isThermallyConstrained {
            return RemoteImageAdaptiveBudget(memoryEntryLimit: 160, memoryCostLimit: 28 * 1024 * 1024,
                urlCacheMemoryCapacity: 12 * 1024 * 1024, diskCapacity: 192 * 1024 * 1024,
                diskTrimSlackBytes: 24 * 1024 * 1024, trimsMemoryImmediately: true, trimsDiskWhenOverBudget: true)
        }
        return (env.networkClass == .wifi || env.networkClass == .unknown)
            ? RemoteImageAdaptiveBudget(memoryEntryLimit: 420, memoryCostLimit: 72 * 1024 * 1024,
                urlCacheMemoryCapacity: 32 * 1024 * 1024, diskCapacity: 512 * 1024 * 1024,
                diskTrimSlackBytes: 64 * 1024 * 1024, trimsMemoryImmediately: false, trimsDiskWhenOverBudget: true)
            : RemoteImageAdaptiveBudget(memoryEntryLimit: 240, memoryCostLimit: 40 * 1024 * 1024,
                urlCacheMemoryCapacity: 18 * 1024 * 1024, diskCapacity: 256 * 1024 * 1024,
                diskTrimSlackBytes: 32 * 1024 * 1024, trimsMemoryImmediately: false, trimsDiskWhenOverBudget: true)
    }
}

nonisolated private struct ImageCacheKey: Hashable, Sendable {
    let identity: String
    let targetPixelSize: Int?
    let sourceMaxSide: Int?
    nonisolated var coalescingGroupKey: String {
        RemoteImageDecodedMemoryStore.coalescingGroupKey(forIdentity: identity)
    }
    nonisolated var coalescingPixelSize: Int {
        guard let targetPixelSize, targetPixelSize > 0 else {
            if let sourceMaxSide, sourceMaxSide > 0 { return sourceMaxSide }
            return 0
        }
        if let sourceMaxSide, sourceMaxSide > 0 { return min(sourceMaxSide, targetPixelSize) }
        return targetPixelSize
    }
    nonisolated var stringKey: String {
        let scopedIdentity = RemoteImageDecodedMemoryStore.exactScopedIdentity(
            identity: identity, sourceMaxSide: sourceMaxSide)
        return "\(scopedIdentity)#px=\(targetPixelSize ?? 0)"
    }
    nonisolated var nsKey: NSURL {
        let cacheString = stringKey
        return NSURL(string: cacheString) ?? NSURL(fileURLWithPath: cacheString)
    }
}

extension UIImage {
    private nonisolated static func pixelSize(of source: CGImageSource) -> CGSize? {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = props[kCGImagePropertyPixelWidth] as? NSNumber,
            let height = props[kCGImagePropertyPixelHeight] as? NSNumber,
            width.doubleValue > 0, height.doubleValue > 0
        else { return nil }
        return CGSize(width: width.doubleValue, height: height.doubleValue)
    }
    nonisolated static func sourcePixelSize(data: Data) -> CGSize? {
        CGImageSourceCreateWithData(data as CFData, nil).flatMap(pixelSize(of:))
    }
    nonisolated static func downsampledImageWithSourcePixelSize(data: Data, scale: CGFloat, targetPixelSize: Int?) -> (
        image: UIImage, sourcePixelSize: CGSize?, didDecodeImmediately: Bool)? {
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false, kCGImageSourceShouldCacheImmediately: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, options as CFDictionary) else {
            return UIImage(data: data, scale: scale).map { ($0, nil, false) }
        }
        let sourceSize = pixelSize(of: source)
        let thumbnailOptions: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(96, targetPixelSize ?? Int(1200 * max(scale, 1)))]
        if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) {
            return (UIImage(cgImage: cgImage, scale: scale, orientation: .up), sourceSize, true)
        }
        return UIImage(data: data, scale: scale).map { ($0, sourceSize, false) }
    }
    nonisolated static func downsampledImage(data: Data, scale: CGFloat, targetPixelSize: Int?) -> UIImage? {
        downsampledImageWithSourcePixelSize(data: data, scale: scale, targetPixelSize: targetPixelSize)?.image
    }
    nonisolated var memoryCost: Int { cgImage.map { max($0.bytesPerRow * $0.height, 1) } ?? 1 }
    nonisolated var hasAlphaChannel: Bool {
        guard let cgImage else { return false }
        switch cgImage.alphaInfo {
        case .first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly: return true
        case .none, .noneSkipFirst, .noneSkipLast: return false
        @unknown default: return false
        }
    }
}

nonisolated enum RemoteImageDiagnosticsSettings {
    static let storageKey = "cc.bili.display.remoteImageDiagnosticsEnabled.v1"
    static let defaultIsEnabled = false
    static func isEnabled(in userDefaults: UserDefaults = .standard) -> Bool {
        userDefaults.object(forKey: storageKey) as? Bool ?? defaultIsEnabled
    }
    static var isRecordingEnabled: Bool { RemoteImageDiagnosticsRuntime.shared.isEnabled }
    static func setEnabled(_ isEnabled: Bool, in userDefaults: UserDefaults = .standard) {
        userDefaults.set(isEnabled, forKey: storageKey)
        if userDefaults === UserDefaults.standard { RemoteImageDiagnosticsRuntime.shared.setEnabled(isEnabled) }
    }
}

nonisolated final class RemoteImageDiagnosticsRuntime: @unchecked Sendable {
    static let shared = RemoteImageDiagnosticsRuntime()
    private let lock = NSLock()
    private var enabled = RemoteImageDiagnosticsSettings.isEnabled()
    var isEnabled: Bool { lock.withLock { enabled } }
    func setEnabled(_ isEnabled: Bool) { lock.withLock { enabled = isEnabled } }
}

nonisolated enum RemoteImageCDNFailoverPolicy {
    static let failureTTL: TimeInterval = 30
    static let failureThreshold = 2
    static let interchangeableHosts = ["i0.hdslb.com", "i1.hdslb.com", "i2.hdslb.com"]
    static func isEligible(_ url: URL) -> Bool {
        guard let host = url.host else { return false }
        if host == "i0.hdslb.com" || host == "i1.hdslb.com" || host == "i2.hdslb.com" { return true }
        return interchangeableHosts.contains(host.lowercased())
    }
    static func candidateURLs(for url: URL) -> [URL] {
        let raw = url.absoluteString
        if url.port == nil, url.user == nil, url.password == nil,
            raw.hasPrefix("https://i"), raw.utf8.count >= 20
        {
            let restStart = raw.index(raw.startIndex, offsetBy: 20)
            let hostSlice = raw[raw.index(raw.startIndex, offsetBy: 8)..<restStart]
            if (hostSlice == "i0.hdslb.com" || hostSlice == "i1.hdslb.com" || hostSlice == "i2.hdslb.com"),
                restStart == raw.endIndex || raw[restStart] == "/" || raw[restStart] == "?" || raw[restStart] == "#"
            {
                let rest = raw[restStart...]
                var result: [URL] = []
                result.reserveCapacity(3)
                for host in interchangeableHosts {
                    if host == hostSlice {
                        result.append(url)
                    } else if let candidate = URL(string: "https://\(host)\(rest)") {
                        result.append(candidate)
                    }
                }
                return result
            }
        }
        guard let sourceHost = url.host?.lowercased(), interchangeableHosts.contains(sourceHost) else { return [url] }
        return interchangeableHosts.compactMap { host in
            guard host != sourceHost else { return url }
            var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            components?.host = host
            return components?.url
        }
    }
    static func shouldDemote(statusCode: Int) -> Bool {
        BiliNetworkRetryPolicy.image.shouldRetry(statusCode: statusCode)
    }
    static func shouldDemote(error: Error) -> Bool {
        guard !(error is CancellationError), let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .networkConnectionLost,
            .cannotLoadFromNetwork, .badServerResponse, .resourceUnavailable:
            return true
        default: return false
        }
    }
}

nonisolated struct RemoteImageCDNHostDiagnostics: Sendable, Equatable, Identifiable {
    let host: String
    let requestCount, successCount, transientFailureCount, httpFailureCount, decodeFailureCount, otherFailureCount: Int
    let cancellationCount: Int
    var id: String { host }
}

nonisolated struct RemoteImageCDNDegradedHost: Sendable, Equatable, Identifiable {
    let host: String
    let remainingTime: TimeInterval
    var id: String { host }
}

nonisolated struct RemoteImageCDNDiagnosticsSnapshot: Sendable, Equatable {
    let requestCount, successCount, transientFailureCount, httpFailureCount, decodeFailureCount, otherFailureCount: Int
    let cancellationCount, automaticSwitchCount: Int
    let hosts: [RemoteImageCDNHostDiagnostics]
    let degradedHosts: [RemoteImageCDNDegradedHost]
}

nonisolated final class RemoteImageCDNHealthMemory: @unchecked Sendable {
    static let shared = RemoteImageCDNHealthMemory()
    private struct HostCounters {
        var requestCount = 0, successCount = 0, transientFailureCount = 0, httpFailureCount = 0
        var decodeFailureCount = 0, otherFailureCount = 0, cancellationCount = 0
    }
    private let lock = NSLock()
    private let failureTTL: TimeInterval
    private let failureThreshold: Int
    private var unhealthyUntilByHost: [String: Date] = [:]
    private var consecutiveFailuresByHost: [String: (count: Int, lastAt: Date)] = [:]
    private var totals = HostCounters()
    private var automaticSwitchCount = 0
    private var countersByHost: [String: HostCounters] = [:]
    init(failureTTL: TimeInterval = RemoteImageCDNFailoverPolicy.failureTTL,
        failureThreshold: Int = RemoteImageCDNFailoverPolicy.failureThreshold) {
        self.failureTTL = max(failureTTL, 1)
        self.failureThreshold = max(failureThreshold, 1)
    }
    func orderedCandidates(for urls: [URL], now: Date = Date()) -> [URL] {
        let candidates = urls.removingDuplicates().flatMap(RemoteImageCDNFailoverPolicy.candidateURLs)
            .removingDuplicates()
        let unhealthyHosts = lock.withLock { () -> Set<String> in
            unhealthyUntilByHost = unhealthyUntilByHost.filter { $0.value > now }
            return Set(unhealthyUntilByHost.keys)
        }
        guard !unhealthyHosts.isEmpty else { return candidates }
        let isUnhealthy: (URL) -> Bool = { $0.host.map { unhealthyHosts.contains($0.lowercased()) } ?? false }
        return candidates.filter { !isUnhealthy($0) } + candidates.filter(isUnhealthy)
    }
    func recordRequest(for url: URL, originalURL: URL) {
        guard RemoteImageCDNFailoverPolicy.isEligible(url), let host = url.host?.lowercased(),
            RemoteImageDiagnosticsSettings.isRecordingEnabled
        else { return }
        let originalHost = originalURL.host?.lowercased()
        lock.withLock {
            totals.requestCount += 1
            countersByHost[host, default: HostCounters()].requestCount += 1
            if RemoteImageCDNFailoverPolicy.isEligible(originalURL), originalHost != host { automaticSwitchCount += 1 }
        }
    }
    func recordTransientFailure(for url: URL, now: Date = Date()) {
        guard RemoteImageCDNFailoverPolicy.isEligible(url), let host = url.host?.lowercased() else { return }
        lock.withLock {
            if RemoteImageDiagnosticsSettings.isRecordingEnabled {
                totals.transientFailureCount += 1
                countersByHost[host, default: HostCounters()].transientFailureCount += 1
            }
            let previous = consecutiveFailuresByHost[host]
            let nextCount =
                (previous.map { now.timeIntervalSince($0.lastAt) <= failureTTL } ?? false) ? (previous?.count
                    ?? 0) + 1 : 1
            if nextCount >= failureThreshold {
                unhealthyUntilByHost[host] = now.addingTimeInterval(failureTTL)
                consecutiveFailuresByHost[host] = nil
            } else { consecutiveFailuresByHost[host] = (count: nextCount, lastAt: now) }
        }
    }
    func recordHTTPFailure(for url: URL) { recordCounter(for: url, \.httpFailureCount) }
    func recordDecodeFailure(for url: URL) { recordCounter(for: url, \.decodeFailureCount) }
    func recordOtherFailure(for url: URL) { recordCounter(for: url, \.otherFailureCount) }
    func recordCancellation(for url: URL) { recordCounter(for: url, \.cancellationCount) }
    func recordSuccess(for url: URL) {
        guard RemoteImageCDNFailoverPolicy.isEligible(url), let host = url.host?.lowercased() else { return }
        lock.withLock {
            if RemoteImageDiagnosticsSettings.isRecordingEnabled {
                totals.successCount += 1
                countersByHost[host, default: HostCounters()].successCount += 1
            }
            unhealthyUntilByHost[host] = nil
            consecutiveFailuresByHost[host] = nil
        }
    }
    func diagnostics(now: Date = Date()) -> RemoteImageCDNDiagnosticsSnapshot {
        lock.withLock {
            unhealthyUntilByHost = unhealthyUntilByHost.filter { $0.value > now }
            let hosts = RemoteImageCDNFailoverPolicy.interchangeableHosts.map { host in
                let c = countersByHost[host, default: HostCounters()]
                return RemoteImageCDNHostDiagnostics(host: host, requestCount: c.requestCount,
                    successCount: c.successCount, transientFailureCount: c.transientFailureCount,
                    httpFailureCount: c.httpFailureCount, decodeFailureCount: c.decodeFailureCount,
                    otherFailureCount: c.otherFailureCount, cancellationCount: c.cancellationCount)
            }
            let degradedHosts = RemoteImageCDNFailoverPolicy.interchangeableHosts.compactMap { host in
                unhealthyUntilByHost[host].map {
                    RemoteImageCDNDegradedHost(host: host, remainingTime: max(0, $0.timeIntervalSince(now)))
                }
            }
            return RemoteImageCDNDiagnosticsSnapshot(requestCount: totals.requestCount,
                successCount: totals.successCount, transientFailureCount: totals.transientFailureCount,
                httpFailureCount: totals.httpFailureCount, decodeFailureCount: totals.decodeFailureCount,
                otherFailureCount: totals.otherFailureCount, cancellationCount: totals.cancellationCount,
                automaticSwitchCount: automaticSwitchCount, hosts: hosts, degradedHosts: degradedHosts)
        }
    }
    func resetDiagnostics() {
        lock.withLock {
            totals = HostCounters()
            automaticSwitchCount = 0
            countersByHost.removeAll()
        }
    }
    func reset() {
        lock.withLock {
            unhealthyUntilByHost.removeAll()
            consecutiveFailuresByHost.removeAll()
        }
    }
    private func recordCounter(for url: URL, _ keyPath: WritableKeyPath<HostCounters, Int>) {
        guard RemoteImageCDNFailoverPolicy.isEligible(url), let host = url.host?.lowercased(),
            RemoteImageDiagnosticsSettings.isRecordingEnabled
        else { return }
        lock.withLock {
            totals[keyPath: keyPath] += 1
            countersByHost[host, default: HostCounters()][keyPath: keyPath] += 1
        }
    }
}

nonisolated enum RemoteImageDecodePolicy: Hashable, Sendable {
    case standard, highQualityViewer
}

nonisolated enum RemoteImageDecodeSizing {
    static let highQualityViewerMaximumPixelSize = 16_000
    static func effectiveTargetPixelSize(_ targetPixelSize: Int?, scale: CGFloat, policy: RemoteImageDecodePolicy,
        environment: PlaybackEnvironment) -> Int {
        let requested = targetPixelSize ?? Int((1_200 * max(scale, 1)).rounded(.up))
        if policy == .highQualityViewer { return max(96, min(requested, highQualityViewerMaximumPixelSize)) }
        let constrained = environment.isLowPowerModeEnabled || environment.isThermallyConstrained
        let wifiOrUnknown = environment.networkClass == .wifi || environment.networkClass == .unknown
        let maximumPixelSize = targetPixelSize == nil ? (constrained ? 640 : (wifiOrUnknown ? 1_280 : 760))
            : (constrained ? 960 : (wifiOrUnknown ? 2_600 : 1_024))
        return max(96, min(requested, maximumPixelSize))
    }
}

enum FastScrollImageLoadSuppression { static let resumeDelayNanoseconds: UInt64 = 40_000_000 }

enum FastScrollImageLoadSuppressionPolicy {
    nonisolated static func suppressesNetworkLoads(phase: ScrollPhase) -> Bool {
        phase == .interacting || phase == .decelerating
    }
    nonisolated static func shouldWaitForNetwork(hasCachedImage: Bool, suppressionActive: Bool) -> Bool {
        !hasCachedImage && suppressionActive
    }
}

nonisolated struct RemoteImageScrollLoadSuppressionStatistics: Sendable, Equatable {
    let visibleBypassCount, deferredPrefetchCount, activeScopeCount: Int
    static let empty = RemoteImageScrollLoadSuppressionStatistics(
        visibleBypassCount: 0, deferredPrefetchCount: 0, activeScopeCount: 0)
}

actor RemoteImageLoadSuppressionGate {
    static let shared = RemoteImageLoadSuppressionGate()
    private static let sharedFastScrollFlag = OSAllocatedUnfairLock(initialState: false)
    nonisolated static var isFastScrollingNow: Bool { sharedFastScrollFlag.withLock { $0 } }
    private var activeScopes = Set<UUID>()
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var visibleBypassCount = 0
    private var deferredPrefetchCount = 0
    func setSuppressed(_ isSuppressed: Bool, for scopeID: UUID) {
        if isSuppressed {
            activeScopes.insert(scopeID)
        } else {
            activeScopes.remove(scopeID)
            resumeWaitersIfAllowed()
        }
        if self === Self.shared {
            let hasActiveScopes = !activeScopes.isEmpty
            Self.sharedFastScrollFlag.withLock { $0 = hasActiveScopes }
        }
    }
    func waitUntilAllowed(priority: RemoteImageLoadPriority = .prefetch, hasCachedImage: Bool = false) async {
        guard !hasCachedImage else { return }
        if priority == .visible {
            if RemoteImageDiagnosticsSettings.isRecordingEnabled, !activeScopes.isEmpty { visibleBypassCount += 1 }
            return
        }
        guard FastScrollImageLoadSuppressionPolicy.shouldWaitForNetwork(
            hasCachedImage: hasCachedImage, suppressionActive: !activeScopes.isEmpty)
        else { return }
        if RemoteImageDiagnosticsSettings.isRecordingEnabled { deferredPrefetchCount += 1 }
        let waiterID = UUID()
        await withTaskCancellationHandler {
            await self.awaitUnsuppressedWaiter(id: waiterID)
        } onCancel: {
            Task { await self.cancelWaiter(waiterID) }
        }
        assertIsolated()
    }
    @inline(never) private func awaitUnsuppressedWaiter(id waiterID: UUID) async {
        await withCheckedContinuation { continuation in
            assertIsolated()
            guard !activeScopes.isEmpty, !Task.isCancelled else {
                continuation.resume()
                return
            }
            waiters[waiterID] = continuation
        }
        assertIsolated()
    }
    #if DEBUG
        func waiterCountForTesting() -> Int { waiters.count }
    #endif
    func statistics() -> RemoteImageScrollLoadSuppressionStatistics {
        RemoteImageScrollLoadSuppressionStatistics(visibleBypassCount: visibleBypassCount,
            deferredPrefetchCount: deferredPrefetchCount, activeScopeCount: activeScopes.count)
    }
    func resetDiagnostics() {
        visibleBypassCount = 0
        deferredPrefetchCount = 0
    }
    private func cancelWaiter(_ waiterID: UUID) { waiters.removeValue(forKey: waiterID)?.resume() }
    private func resumeWaitersIfAllowed() {
        guard activeScopes.isEmpty else { return }
        let continuations = Array(waiters.values)
        waiters.removeAll()
        continuations.forEach { $0.resume() }
    }
}

private struct FastScrollImageLoadSuppressionModifier: ViewModifier {
    @State private var phase: ScrollPhase = .idle
    @State private var scopeID = UUID()
    @State private var isDisappeared = false
    func body(content: Content) -> some View {
        content.onAppear {
            isDisappeared = false
        }.onScrollPhaseChange { _, newPhase in phase = newPhase }.task(id: suppressesNetworkLoads ? 1 : 2) {
            await updateGate()
        }.onDisappear {
            isDisappeared = true
            phase = .idle
            let scopeID = scopeID
            Task { await RemoteImageLoadSuppressionGate.shared.setSuppressed(false, for: scopeID) }
        }
    }
    private var suppressesNetworkLoads: Bool {
        !isDisappeared && FastScrollImageLoadSuppressionPolicy.suppressesNetworkLoads(phase: phase)
    }
    private func updateGate() async {
        if suppressesNetworkLoads {
            guard !Task.isCancelled, !isDisappeared else { return }
            await RemoteImageLoadSuppressionGate.shared.setSuppressed(true, for: scopeID)
            if isDisappeared {
                await RemoteImageLoadSuppressionGate.shared.setSuppressed(false, for: scopeID)
            }
            return
        }
        do { try await Task.sleep(nanoseconds: FastScrollImageLoadSuppression.resumeDelayNanoseconds) } catch { return }
        guard !Task.isCancelled else { return }
        await RemoteImageLoadSuppressionGate.shared.setSuppressed(false, for: scopeID)
    }
}

extension View {
    func defersRemoteImageLoadsDuringFastScroll() -> some View { modifier(FastScrollImageLoadSuppressionModifier()) }
}
