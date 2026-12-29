import XCTest
import os

@testable import bili

final class PlaybackCDNProbeIsolationTests: XCTestCase {
    func testEphemeralDisplayIdentityDoesNotMutateOwnerAndSeparatesSameClassEpochs() {
        let a=SharedPlaybackCDNLiveProbeOwner.Context(scope:.init(networkClass:"wifi",networkGeneration:1),
            accountScope:"a",settingsConfigToken:"mode",usesAutomaticCDN:true)
        let b=SharedPlaybackCDNLiveProbeOwner.Context(scope:.init(networkClass:"wifi",networkGeneration:2),
            accountScope:"a",settingsConfigToken:"mode",usesAutomaticCDN:true)
        var owner=SharedPlaybackCDNLiveProbeOwner()
        let initial=owner.displayIdentity(context:a)
        XCTAssertEqual(a.contextKey,b.contextKey)
        XCTAssertNotEqual(initial,owner.displayIdentity(context:b))
        XCTAssertEqual(initial,owner.displayIdentity(context:a))
        let first=owner.begin(a),active=owner.displayIdentity(context:a)
        XCTAssertNotEqual(initial,active)
        XCTAssertTrue(owner.isCurrent(first,context:a))
        // Merely computing a new identity must not synchronize or retire the live owner.
        _ = owner.displayIdentity(context:b)
        XCTAssertTrue(owner.isCurrent(first,context:a))
        owner.invalidate()
        XCTAssertNotEqual(active,owner.displayIdentity(context:a))
        XCTAssertFalse(owner.isCurrent(first,context:a))
    }
    @MainActor func testSettingsRowsDoNotOverridePersistedHistoryAfterSameClassGenerationChange() throws {
        let suite="ProbeDisplayGeneration.\(UUID().uuidString)"
        let defaults=try XCTUnwrap(UserDefaults(suiteName:suite));defer{defaults.removePersistentDomain(forName:suite)}
        let generation=OSAllocatedUnfairLock(initialState:UInt64(100))
        let store=LibraryStore(userDefaults:defaults,networkGenerationProvider:{generation.withLock{$0}})
        let token=store.beginPlaybackCDNProbeAttempt(),historical=snapshot(recommended:.cos,results:[result(.cos,elapsed:150)])
        XCTAssertTrue(store.commitPlaybackCDNProbeSnapshot(historical,displaySnapshot:historical,token:token))
        let vm=PlaybackCDNSelectionViewModel()
        let old=store.currentPlaybackCDNProbeDisplayIdentity
        vm.bindLiveResults(to:old)
        XCTAssertTrue(vm.receiveLiveResult(result(.ali,elapsed:10),identity:old,current:old,authorized:true))
        XCTAssertEqual(vm.fastestActionableResult(libraryStore:store)?.preference,.ali)
        generation.withLock{$0+=1}
        let current=store.currentPlaybackCDNProbeDisplayIdentity
        XCTAssertNotEqual(old,current)
        // Even before SwiftUI's onChange consumes it, the getter must not consult old live rows.
        XCTAssertNil(vm.result(for:.ali,libraryStore:store))
        let existing=store.playbackCDNProbeSnapshotForCurrentContext
        XCTAssertEqual(vm.fastestActionableResult(libraryStore:store)?.preference,existing?.recommendedPreference)
        vm.resetForChangedContext(current)
        XCTAssertTrue(vm.currentLiveResults(libraryStore:store).isEmpty)
        XCTAssertEqual(store.playbackCDNProbeSnapshotForCurrentContext,existing)
    }
    @MainActor func testHostAndAccountRoundTripCannotRebindOldRowsOrOverwriteSuccessor() throws {
        let suite="ProbeDisplayABA.\(UUID().uuidString)"
        let defaults=try XCTUnwrap(UserDefaults(suiteName:suite));defer{defaults.removePersistentDomain(forName:suite)}
        let store=LibraryStore(userDefaults:defaults,networkGenerationProvider:{11})
        store.setPlaybackCDNPreference(.automatic)
        store.updatePlaybackCDNProbeSessionScope("a")
        let oldToken=store.beginPlaybackCDNProbeAttempt(),old=store.currentPlaybackCDNProbeDisplayIdentity
        let vm=PlaybackCDNSelectionViewModel();vm.bindLiveResults(to:old)
        XCTAssertTrue(vm.receiveLiveResult(result(.ali,elapsed:10),identity:old,current:old,authorized:true))
        store.setPlaybackCustomCDNHost("fixture.example.com")
        store.setPlaybackCustomCDNHost(nil)
        store.updatePlaybackCDNProbeSessionScope("b")
        store.updatePlaybackCDNProbeSessionScope("a")
        let nextToken=store.beginPlaybackCDNProbeAttempt(),next=store.currentPlaybackCDNProbeDisplayIdentity
        XCTAssertNotEqual(old,next)
        XCTAssertFalse(store.isPlaybackCDNProbeAttemptCurrent(oldToken))
        XCTAssertTrue(store.isPlaybackCDNProbeAttemptCurrent(nextToken))
        XCTAssertNil(vm.result(for:.ali,libraryStore:store))
        vm.resetForChangedContext(next)
        vm.bindLiveResults(to:next)
        XCTAssertTrue(vm.receiveLiveResult(result(.hw,elapsed:200),identity:next,current:next,authorized:true))
        // Simulate playback demand revoking the coordinator's manual lease before
        // a child publishes a late completion. Scope and live issue may still match.
        XCTAssertFalse(vm.receiveLiveResult(result(.cos,elapsed:0),identity:next,current:next,authorized:false))
        XCTAssertNil(vm.result(for:.cos,libraryStore:store))
        XCTAssertFalse(vm.receiveLiveResult(result(.ali,elapsed:1),identity:old,current:next,authorized:true))
        vm.resetForChangedContext(next)
        XCTAssertEqual(vm.fastestActionableResult(libraryStore:store)?.preference,.hw)
        XCTAssertNil(vm.result(for:.ali,libraryStore:store))
    }

    @MainActor func testCommittedProbeSnapshotUsesCanonicalPolicyKeyAndRejectsOldOwner() throws {
        let suite = "MCDNProbeContextTest.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = LibraryStore(userDefaults: defaults, networkGenerationProvider: { 11 })
        let blockedToken = store.beginPlaybackCDNProbeAttempt()
        let data = snapshot(recommended: .cos, results: [result(.cos, elapsed: 150)])
        XCTAssertEqual(blockedToken.capturedContextKey, store.currentPlaybackCDNProbeContextKey)
        XCTAssertTrue(store.commitPlaybackCDNProbeSnapshot(data, displaySnapshot: data, token: blockedToken))
        XCTAssertEqual(store.playbackCDNProbeSnapshotForCurrentContext, data)
        store.setExcludeBiliMCDN(false)
        XCTAssertNil(store.playbackCDNProbeSnapshotForCurrentContext)
        XCTAssertFalse(store.commitPlaybackCDNProbeSnapshot(data, token: blockedToken))
        let optedOutToken = store.beginPlaybackCDNProbeAttempt()
        XCTAssertEqual(optedOutToken.capturedContextKey, store.currentPlaybackCDNProbeContextKey)
        XCTAssertNotEqual(blockedToken.capturedContextKey, optedOutToken.capturedContextKey)
        XCTAssertTrue(store.commitPlaybackCDNProbeSnapshot(data, displaySnapshot: data, token: optedOutToken))
        XCTAssertEqual(store.playbackCDNProbeSnapshotForCurrentContext, data)
    }

    @MainActor func testMCDNPreferenceDefaultsToExcludedAndScopesProbeEvidence() throws {
        let suite = "MCDNPreferenceTest.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = LibraryStore(userDefaults: defaults)
        XCTAssertTrue(store.excludeBiliMCDN)
        let initialKey = store.currentPlaybackCDNProbeContextKey
        let initialConfig = store.currentPlaybackCDNProbeSettingsConfigToken
        store.setExcludeBiliMCDN(false)
        XCTAssertFalse(SharedDeclaredPlaybackNetworkSelection.current(defaults: defaults).excludeBiliMCDN)
        XCTAssertNotEqual(store.currentPlaybackCDNProbeContextKey, initialKey)
        XCTAssertNotEqual(store.currentPlaybackCDNProbeSettingsConfigToken, initialConfig)
        XCTAssertFalse(LibraryStore(userDefaults: defaults).excludeBiliMCDN)
        store.setExcludeBiliMCDN(true)
        XCTAssertEqual(store.currentPlaybackCDNProbeContextKey, initialKey)
    }

    func testMCDNPolicyChangeInvalidatesPreloadScopeWithoutChangingAccountOrNetwork() async {
        let exclusion = OSAllocatedUnfairLock(initialState: true)
        let center = VideoPreloadCenter(excludeMCDNProvider: { exclusion.withLock { $0 } }, networkEpochProvider: { 7 })
        let blocked = await center.currentScopeToken(accountScope: "fixture")
        exclusion.withLock { $0 = false }
        let allowed = await center.currentScopeToken()
        XCTAssertTrue(blocked.excludeBiliMCDN)
        XCTAssertFalse(allowed.excludeBiliMCDN)
        XCTAssertEqual(blocked.accountScope, allowed.accountScope)
        XCTAssertEqual(blocked.networkEpoch, allowed.networkEpoch)
        XCTAssertGreaterThan(allowed.scopeGeneration, blocked.scopeGeneration)
        exclusion.withLock { $0 = true }
        let blockedAgain = await center.currentScopeToken()
        XCTAssertNotEqual(blocked, blockedAgain)
    }

    func testNetworkTransitionAndABERejectStaleProbeContexts() {
        var gate = PlaybackCDNProbeEpochGate()
        let wifi = "wifi|automatic"
        let cellular = "cellular|automatic"
        let first = gate.makeContext(contextKey: wifi, networkGeneration: 0)
        XCTAssertTrue(gate.accepts(first, currentContextKey: wifi, currentNetworkGeneration: 0))
        XCTAssertFalse(gate.accepts(first, currentContextKey: cellular, currentNetworkGeneration: 1))
        XCTAssertFalse(gate.accepts(first, currentContextKey: wifi, currentNetworkGeneration: 2))
        let next = gate.makeContext(contextKey: wifi, networkGeneration: 2)
        XCTAssertTrue(gate.accepts(next, currentContextKey: wifi, currentNetworkGeneration: 2))
        XCTAssertFalse(gate.accepts(next, currentContextKey: wifi, currentNetworkGeneration: 3))
    }

    func testContextEpochChangeRejectsOldContext() {
        var gate = PlaybackCDNProbeEpochGate()
        let before = gate.makeContext(contextKey: "wifi|automatic", networkGeneration: 3)
        gate.noteNetworkContextChange()
        let after = gate.makeContext(contextKey: "wifi|ipv6Only", networkGeneration: 3)
        XCTAssertFalse(gate.accepts(before, currentContextKey: "wifi|ipv6Only", currentNetworkGeneration: 3))
        XCTAssertTrue(gate.accepts(after, currentContextKey: "wifi|ipv6Only", currentNetworkGeneration: 3))
    }

    func testSelectedAndServingStaySeparateAndNeverStoreSignedQuery() throws {
        let signedVideo = try XCTUnwrap(
            URL(string: "https://upos-sz-mirrorali.bilivideo.com/upgcxcode/a.m4s?deadline=1&sign=video-secret"))
        let signedAudio = try XCTUnwrap(
            URL(string: "https://upos-tf-all-hz.bilivideo.com/upgcxcode/a.m4s?sign=audio-secret"))
        let attribution = PlaybackCDNRouteAttribution(
            engineName: "MPV", selectedVideoURL: signedVideo, selectedAudioURL: signedAudio,
            observedVideoServingURL: URL(string: "https://upos-sz-mirror08h.bilivideo.com/v?sign=x"))
        XCTAssertEqual(attribution.selectedVideo.host, "upos-sz-mirrorali.bilivideo.com")
        XCTAssertEqual(attribution.selectedAudio.host, "upos-tf-all-hz.bilivideo.com")
        XCTAssertEqual(attribution.selectedVideo.evidence, .selected)
        XCTAssertEqual(attribution.servingVideo.evidence, .unknown)
        XCTAssertNil(attribution.servingVideo.host)
        XCTAssertTrue(attribution.servingVideoText.contains("未观测"))
        XCTAssertFalse(attribution.selectedVideoText.contains("sign"))
        XCTAssertFalse(attribution.selectedAudioText.contains("sign"))
    }

    func testObservedServingKeepsAudioAndVideoSeparateWithoutQuery() throws {
        let video = try XCTUnwrap(URL(string: "https://upos-sz-mirrorali.bilivideo.com/v.m4s?sign=v-secret"))
        let audio = try XCTUnwrap(URL(string: "https://upos-tf-all-hz.bilivideo.com/a.m4s?sign=a-secret"))
        let servingVideo = try XCTUnwrap(
            URL(string: "https://upos-sz-mirror08h.bilivideo.com/redirected.m4s?deadline=2&sign=secret"))
        let attribution = PlaybackCDNRouteAttribution(
            engineName: "AVPlayer / 系统解码", selectedVideoURL: video, selectedAudioURL: audio,
            observedVideoServingURL: servingVideo)
        XCTAssertEqual(attribution.servingVideo.host, "upos-sz-mirror08h.bilivideo.com")
        XCTAssertEqual(attribution.servingVideo.evidence, .observedServing)
        XCTAssertEqual(attribution.servingAudio.evidence, .unknown)
        XCTAssertFalse(attribution.servingVideoText.contains("sign"))
        XCTAssertFalse(attribution.servingVideoText.contains("deadline"))
    }

    func testOfflineControlsSingleBadAllBadAndHealthyKeepsRecommendationStable() {
        let previous = snapshot(recommended: .ali, results: [result(.ali, elapsed: 180)])
        let singleBad = snapshot(
            recommended: .cos, results: [result(.cos, elapsed: 210), result(.ali, elapsed: 180, succeeded: false)])
        XCTAssertEqual(singleBad.stabilizedRecommendation(previous: previous).recommendedPreference, .cos)

        let allBad = snapshot(
            recommended: nil,
            results: [result(.ali, elapsed: 120, succeeded: false), result(.cos, elapsed: 130, succeeded: false)])
        let allBadStabilized = allBad.stabilizedRecommendation(previous: previous)
        XCTAssertEqual(allBadStabilized.recommendedPreference, .ali)
        XCTAssertTrue(allBadStabilized.result(for: .ali)?.isActionableForPlaybackRecommendation == true)

        let healthy = snapshot(recommended: .cos, results: [result(.cos, elapsed: 165), result(.ali, elapsed: 180)])
        XCTAssertEqual(healthy.stabilizedRecommendation(previous: previous).recommendedPreference, .ali)
    }

    private func snapshot(recommended: PlaybackCDNPreference?, results: [PlaybackCDNProbeResult])
        -> PlaybackCDNProbeSnapshot
    {
        PlaybackCDNProbeSnapshot(
            probedAt: Date(timeIntervalSince1970: 1_000), recommendedPreference: recommended, results: results)
    }

    private func result(_ preference: PlaybackCDNPreference, elapsed: Int, succeeded: Bool = true)
        -> PlaybackCDNProbeResult
    {
        PlaybackCDNProbeResult(
            preference: preference, elapsedMilliseconds: elapsed, didSucceed: succeeded,
            errorDescription: succeeded ? nil : "failed", probeMode: .realPlaybackURL)
    }
}
