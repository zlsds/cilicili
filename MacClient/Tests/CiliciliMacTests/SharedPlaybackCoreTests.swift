import XCTest
@testable import CiliciliMac

final class SharedPlaybackCoreTests: XCTestCase {

    func testNativeLaunchOwnershipFencesPrepareSubmitAndCapture() {
        var state=MacNativeLaunchOwnership<Int>()
        let a=UUID(), b=UUID()
        XCTAssertTrue(state.begin(a))
        XCTAssertFalse(state.begin(b))
        XCTAssertFalse(state.prepare(1,for:b))
        XCTAssertTrue(state.prepare(2,for:a))
        XCTAssertFalse(state.prepare(3,for:a))
        XCTAssertNil(state.take(for:a,surfaceReady:false))
        XCTAssertNil(state.take(for:b,surfaceReady:true))
        XCTAssertEqual(state.take(for:a,surfaceReady:true),2)
        XCTAssertNil(state.take(for:a,surfaceReady:true))
        XCTAssertEqual(state.submittedAttempt,a)
        XCTAssertEqual(state.beginCapture(),a)
        XCTAssertNil(state.attempt)
        XCTAssertFalse(state.canStart)
        XCTAssertTrue(state.ownsCapture(a))
        XCTAssertFalse(state.ownsCapture(b))
        XCTAssertNil(state.beginCapture())
        XCTAssertFalse(state.begin(b))
        state.reset(to:.idle)
        XCTAssertFalse(state.ownsCapture(a))
        XCTAssertTrue(state.begin(b))
        XCTAssertFalse(state.prepare(4,for:a))
    }

    func testNativeLaunchOwnershipWaitForSurfaceAndTerminalReattachment() {
        var state=MacNativeLaunchOwnership<Int>()
        let a=UUID(),b=UUID()
        XCTAssertTrue(state.begin(a))
        XCTAssertTrue(state.prepare(1,for:a))
        state.reset(to:.waitingForSurface)
        XCTAssertTrue(state.waitingForSurface)
        XCTAssertNil(state.attempt)
        XCTAssertTrue(state.canStart)
        XCTAssertTrue(state.begin(b))
        XCTAssertFalse(state.waitingForSurface)
        XCTAssertFalse(state.prepare(2,for:a))
        state.reset(to:.terminal)
        XCTAssertFalse(state.canStart)
        XCTAssertFalse(state.begin(a))
        state.reset(to:.idle)
        XCTAssertTrue(state.begin(a))
    }
    private typealias Startup = SharedPlaybackStartupPolicy
    private typealias Refresh = SharedPlaybackRefreshPolicy
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testStartupSeedRequiresExactBVAndAuthoritativeCID() {
        let bv = "BV17x411w7KC"
        XCTAssertEqual(SharedStartupSeedCID.requestHint(bvid: bv, seedCID: 42, selectedCID: nil), 42)
        XCTAssertEqual(SharedStartupSeedCID.requestHint(bvid: bv, seedCID: 42, selectedCID: 42), 42)
        XCTAssertNil(SharedStartupSeedCID.requestHint(bvid: bv, seedCID: 42, selectedCID: 43))
        XCTAssertNil(SharedStartupSeedCID.requestHint(bvid: bv, seedCID: 0, selectedCID: nil))
        XCTAssertNil(SharedStartupSeedCID.requestHint(bvid: "https://www.bilibili.com/video/" + bv, seedCID: 42, selectedCID: nil))
        XCTAssertTrue(SharedStartupSeedCID.canConsume(hint: 42, bvid: bv, authoritativeBVID: bv, authoritativeCID: 42))
        XCTAssertFalse(SharedStartupSeedCID.canConsume(hint: 42, bvid: bv, authoritativeBVID: bv, authoritativeCID: 43))
        XCTAssertFalse(SharedStartupSeedCID.canConsume(hint: 42, bvid: bv, authoritativeBVID: nil, authoritativeCID: 42))
        XCTAssertFalse(SharedStartupSeedCID.canConsume(hint: 42, bvid: bv, authoritativeBVID: "BV1J7UXzHEmh", authoritativeCID: 42))
        XCTAssertEqual(SharedStartupSeedCID.maximumSpeculativeJoinNanoseconds, 350_000_000)
    }

    func testLatestRootDemandRejectsReorderedAdmissionsAndTabCancellation() {
        let fence = RootPlaybackDemandFence()
        func identity(_ bv: String, scope: String = "acct") -> RootPlaybackDemandFence.Identity {
            .init(bvid: bv, cid: 42, accountScope: scope, quality: 112, cdnKey: "automatic")
        }
        let a = identity("BV17x411w7KC"), b = identity("BV1J7UXzHEmh")
        let tapA = fence.begin(a, now: now)
        let tapB = fence.begin(b, now: now.addingTimeInterval(0.1))
        var enqueued = [String]()
        XCTAssertTrue(tapA.isNew)
        XCTAssertTrue(tapB.isNew)
        XCTAssertTrue(tapB.lease.performIfCurrent { enqueued.append("B") })
        XCTAssertFalse(tapA.lease.performIfCurrent { enqueued.append("stale A") })
        let duplicateB = fence.begin(b, now: now.addingTimeInterval(0.2))
        XCTAssertFalse(duplicateB.isNew)
        XCTAssertTrue(tapB.lease.performIfCurrent { enqueued.append("B detail continuation") })
        let returnA = fence.begin(a, now: now.addingTimeInterval(0.3))
        XCTAssertTrue(returnA.isNew)
        XCTAssertFalse(tapB.lease.performIfCurrent { enqueued.append("stale B") })
        XCTAssertTrue(returnA.lease.performIfCurrent { enqueued.append("A new") })
        let switchAccount = fence.begin(identity(a.bvid, scope: "other"), now: now.addingTimeInterval(0.4))
        XCTAssertTrue(switchAccount.isNew)
        XCTAssertFalse(returnA.lease.performIfCurrent { enqueued.append("old account") })
        fence.invalidate()
        XCTAssertFalse(switchAccount.lease.performIfCurrent { enqueued.append("stale after tab switch") })
        XCTAssertEqual(enqueued, ["B", "B detail continuation", "A new"])
    }

    func testStartupMovieProjectionKeepsCIDAndOldSnapshotsDecode() throws {
        let data = Data(#"{"bvid":"BV17x411w7KC","title":"sample","cid":42}"#.utf8)
        let video = try JSONDecoder.bili.decode(VideoItem.self, from: data)
        XCTAssertEqual(Movie(video).startupCID, 42)
        let old = try JSONDecoder.bili.decode(Movie.self, from: Data(#"{"bvid":"BV17x411w7KC","title":"sample"}"#.utf8))
        XCTAssertNil(old.startupCID)
    }

    private func key(
        contentMID: Int = 1, contentVersion: Int = 3, playbackMID: Int = 2, playbackVersion: Int = 4,
        accountGeneration: UInt64 = 1, networkGeneration: UInt64 = 7, bvid: String = "BV1",
        cid: Int = 15, page: Int? = 2, quality: Int = 112, codec: String = "hevc",
        backupAudio: Bool = true, networkProtocol: String = "ipv4", streamSource: String = "web",
        cdn: String = "automatic", hardware: Bool = true, cellularCompatibility: Bool = false
    ) throws -> Startup.Key {
        try XCTUnwrap(Startup.Key(media: .init(bvid: bvid, cid: cid, page: page), scope: .init(
            content: .init(accountMID: contentMID, version: contentVersion, isLoggedIn: true),
            playback: .init(accountMID: playbackMID, version: playbackVersion, isLoggedIn: true),
            accountGeneration: accountGeneration, networkGeneration: networkGeneration,
            networkClass: "wifi", networkProtocol: networkProtocol, requestedQuality: quality,
            codecPolicy: codec, streamSource: streamSource, cdnPreference: cdn,
            prefersBackupAudio: backupAudio, requiresHardwareDecode: hardware,
            usesCellularCompatibility: cellularCompatibility)))
    }

    func testStartupColdMissAndReadyHitUseExactUnexpiredReceipt() throws {
        let expected = try key()
        let pending = Startup.Pending(key: expected, ownerID: UUID(), beganAt: now)
        XCTAssertNil(Startup.Key(media: .init(bvid: expected.media.bvid, cid: 0, page: nil), scope: expected.scope))
        XCTAssertNil(pending.join(current: nil, expected: expected, now: now))
        XCTAssertNil(pending.promote(current: nil, expected: expected, expiresAt: now.addingTimeInterval(90), now: now))

        let expiry = now.addingTimeInterval(90)
        let ready = try XCTUnwrap(pending.promote(current: pending, expected: expected, expiresAt: expiry, now: now))
        XCTAssertFalse(ready.canReopen(current: nil, expected: expected, now: now))
        XCTAssertTrue(ready.canReopen(current: ready, expected: expected, now: now.addingTimeInterval(74)))
        XCTAssertFalse(ready.canReopen(current: ready, expected: expected, now: now.addingTimeInterval(75)))
        XCTAssertFalse(ready.canReopen(current: ready, expected: expected, now: expiry))
        XCTAssertNil(pending.promote(current: pending, expected: expected, expiresAt: expiry, now: expiry))
    }

    func testPendingClaimRevalidatesOwnerAfterAwaitAndCannotExtendExpiry() throws {
        let expected = try key()
        let pending = Startup.Pending(key: expected, ownerID: UUID(), beganAt: now)
        let replacement = Startup.Pending(key: expected, ownerID: UUID(), beganAt: now)
        let expiry = now.addingTimeInterval(90)
        let join = try XCTUnwrap(pending.join(current: pending, expected: expected, now: now.addingTimeInterval(2)))
        XCTAssertNil(pending.join(current: pending, expected: expected, now: now.addingTimeInterval(2.01)))
        XCTAssertNil(pending.join(current: pending, expected: expected, now: now.addingTimeInterval(-1)))
        XCTAssertNil(pending.join(current: replacement, expected: expected, now: now))
        XCTAssertNil(pending.promote(current: replacement, expected: expected, expiresAt: expiry, now: now))

        let completedAt = now.addingTimeInterval(3)
        let result = try XCTUnwrap(pending.promote(current: pending, expected: expected, expiresAt: expiry, now: completedAt))
        XCTAssertTrue(join.canClaim(result, current: result, expected: expected, now: completedAt))
        let replaced = try XCTUnwrap(replacement.promote(
            current: replacement, expected: expected, expiresAt: expiry, now: completedAt))
        XCTAssertFalse(join.canClaim(result, current: replaced, expected: expected, now: completedAt))
        XCTAssertFalse(join.canClaim(replaced, current: replaced, expected: expected, now: completedAt))
        let extended = Startup.Receipt(key: expected, ownerID: pending.ownerID, expiresAt: expiry.addingTimeInterval(60))
        XCTAssertFalse(join.canClaim(result, current: extended, expected: expected, now: completedAt))
        XCTAssertFalse(join.canClaim(result, current: result, expected: expected, now: expiry))
    }

    func testOwnershipRejectsEveryChangedRequestDimension() throws {
        let expected = try key()
        let pending = Startup.Pending(key: expected, ownerID: UUID(), beganAt: now)
        let expiry = now.addingTimeInterval(90)
        let join = try XCTUnwrap(pending.join(current: pending, expected: expected, now: now))
        let completed = try XCTUnwrap(pending.promote(current: pending, expected: expected, expiresAt: expiry, now: now))
        let mismatches = try [
            key(contentMID: 9), key(contentVersion: 8), key(playbackMID: 9), key(playbackVersion: 8),
            key(accountGeneration: 2), key(networkGeneration: 8), key(bvid: "BV2"), key(cid: 16), key(page: 3),
            key(quality: 64), key(codec: "av1"), key(backupAudio: false), key(networkProtocol: "ipv6"),
            key(streamSource: "app"), key(cdn: "manual"), key(hardware: false), key(cellularCompatibility: true)
        ]
        for mismatch in mismatches {
            XCTAssertNil(pending.join(current: pending, expected: mismatch, now: now))
            XCTAssertNil(pending.promote(current: pending, expected: mismatch, expiresAt: expiry, now: now))
            XCTAssertFalse(join.canClaim(completed, current: completed, expected: mismatch, now: now))
            XCTAssertFalse(completed.canReopen(current: completed, expected: mismatch, now: now))
        }
    }

    func testIOSPageLookupMatchesFormerGuards() {
        let identities = [
            StartupPlayURLLookupIdentity(bvid: "BV1", cid: 15, page: nil),
            .init(bvid: "BV1", cid: 15, page: 1),
            .init(bvid: "BV1", cid: 15, page: 2),
            .init(bvid: "BV1", cid: 15, page: 3),
            .init(bvid: "BV1", cid: 16, page: 2),
            .init(bvid: "BV2", cid: 15, page: 2)
        ]
        for entry in identities {
            for lookup in identities {
                for fallback in [nil] + identities.map(Optional.some) {
                    for hasCIDProof in [false, true] {
                        for isExact in [false, true] {
                            let matchesCID = entry.bvid == lookup.bvid && entry.cid == lookup.cid
                            let matchesProof = fallback.map { $0 == entry } ?? true
                            let matchesPage = entry == lookup || (entry.page == nil && lookup.page != nil
                                && !isExact && fallback == nil && hasCIDProof)
                            XCTAssertEqual(entry.allowsLookup(lookup, verifiedFallback: fallback,
                                hasCIDBoundProof: hasCIDProof, exactVerifiedFallback: isExact),
                                matchesCID && matchesProof && matchesPage)
                        }
                    }
                }
            }
        }
    }

    func testTypedLoadsAdvanceMediaGenerationAndFencePriorCallbacks() throws {
        var state = SharedPlaybackGenerations(ownerID: UUID())
        var other = SharedPlaybackGenerations(ownerID: UUID())
        var prior: SharedPlaybackGenerations.OperationToken?
        let operations: [SharedPlaybackGenerations.Operation] = [
            .coldStart, .resume(at: 22), .routeRevalidation(resumeAt: 34), .reload(resumeAt: 45)
        ]
        XCTAssertNil(state.begin(.seek(.absolute(10))))
        XCTAssertNil(state.begin(.resume(at: .infinity)))
        let foreign = try XCTUnwrap(other.begin(.coldStart))
        for (index, operation) in operations.enumerated() {
            let token = try XCTUnwrap(state.begin(operation))
            XCTAssertEqual(token.operation, operation)
            XCTAssertEqual(token.mediaGeneration, UInt64(index + 1))
            XCTAssertEqual(token.operationGeneration, UInt64(index + 1))
            XCTAssertFalse(state.mediaLoaded(foreign))
            XCTAssertNil(state.cacheToken)
            if let prior { XCTAssertFalse(state.mediaLoaded(prior)) }
            XCTAssertTrue(state.mediaLoaded(token))
            XCTAssertFalse(state.mediaLoaded(token))
            prior = token
        }
        let sample = try XCTUnwrap(state.cacheToken)
        state.invalidate()
        XCTAssertFalse(state.acceptsCache(sample))
        let next = try XCTUnwrap(state.begin(.coldStart))
        XCTAssertGreaterThan(next.mediaGeneration, sample.operation.mediaGeneration)
    }

    func testSeekRejectsStaleCallbacksAndCacheWrites() throws {
        var state = SharedPlaybackGenerations(ownerID: UUID())
        let load = try XCTUnwrap(state.begin(.coldStart))
        XCTAssertTrue(state.mediaLoaded(load))
        let beforeSeek = try XCTUnwrap(state.cacheToken)
        XCTAssertNil(state.begin(.seek(.relative(.nan))))
        XCTAssertNil(state.begin(.seek(.absolute(-1))))
        XCTAssertTrue(state.acceptsCache(beforeSeek))

        let first = try XCTUnwrap(state.begin(.seek(.absolute(30))))
        XCTAssertTrue(state.seekSubmitted(first, succeeded: true))
        XCTAssertTrue(state.seekStarted(first))
        let second = try XCTUnwrap(state.begin(.seek(.relative(-10))))
        XCTAssertEqual(first.mediaGeneration, second.mediaGeneration)
        XCTAssertLessThan(first.operationGeneration, second.operationGeneration)
        XCTAssertFalse(state.seekRestarted(first))
        XCTAssertFalse(state.seekSubmitted(first, succeeded: false))
        XCTAssertFalse(state.invalidateCache(for: first))
        XCTAssertNil(state.cacheToken)
        XCTAssertFalse(state.acceptsCache(beforeSeek))

        XCTAssertTrue(state.seekSubmitted(second, succeeded: true))
        XCTAssertFalse(state.seekStarted(first))
        XCTAssertFalse(state.seekRestarted(second))
        XCTAssertTrue(state.seekStarted(second))
        XCTAssertTrue(state.seekRestarted(second))
        let fresh = try XCTUnwrap(state.cacheToken)
        XCTAssertGreaterThan(fresh.revision, beforeSeek.revision)
        XCTAssertTrue(state.acceptsCache(fresh))
        XCTAssertTrue(state.invalidateCache(for: second))
        XCTAssertFalse(state.acceptsCache(fresh))
        let rejectedSeek = try XCTUnwrap(state.begin(.seek(.absolute(75))))
        XCTAssertTrue(state.seekSubmitted(rejectedSeek, succeeded: false))
        XCTAssertNotNil(state.cacheToken)
        XCTAssertFalse(state.acceptsCache(fresh))
    }

    func testRefreshBudgetBackoffAndSameRepresentationEligibility() {
        for count in 0...3 {
            for limit in 0...3 {
                for isLoading in [false, true] {
                    XCTAssertEqual(Refresh.hasPlayURLBudget(attemptCount: count, limit: limit, isLoading: isLoading),
                        count < limit && !isLoading)
                }
            }
        }
        let retryAt = now.addingTimeInterval(12)
        for (attempt, loading, current, unavailable, time, allowed) in [
            (0, false, true, false, retryAt, true),
            (1, false, true, false, retryAt, true),
            (2, false, true, false, retryAt, false),
            (0, true, true, false, retryAt, false),
            (0, false, false, false, retryAt, false),
            (0, false, true, true, retryAt, false),
            (0, false, true, false, now, false)
        ] {
            XCTAssertEqual(Refresh.canStartPlayURLRefresh(attemptCount: attempt, isLoading: loading,
                isCurrent: current, isNetworkUnavailable: unavailable, retryNotBefore: retryAt, now: time), allowed)
        }
        let reason = HLSBridgeFailureReason(layer: .stream, category: .openFailureUnknownTrack,
            statusCode: nil, urlHost: nil, rangeDescription: nil, underlyingDescription: nil)
        func permitsRoute(spent: Bool = false, automatic: Bool = true, presented: Bool = false,
                          reason: HLSBridgeFailureReason? = reason) -> Bool {
            VideoDetailPlaybackRecoveryCoordinator.allowsSameRepresentationRouteRetry(
                reason: reason, hasAttemptedBefore: spent, usesAutomaticCDNSelection: automatic,
                isVideoMode: true, isOffline: false, isLiveStream: false, isMPVEngine: true,
                hasPresentedPlayback: presented)
        }
        XCTAssertTrue(permitsRoute())
        XCTAssertFalse(permitsRoute(spent: true))
        XCTAssertFalse(permitsRoute(automatic: false))
        XCTAssertFalse(permitsRoute(presented: true))
        XCTAssertFalse(permitsRoute(reason: nil))
        XCTAssertFalse(VideoDetailPlaybackRecoveryCoordinator.shouldRefreshCDN(for: reason))
    }

    func testProactiveCDNProbeCooldownAndLeaseEligibilityMatchesIOS() {
        let last = now.addingTimeInterval(-600)
        XCTAssertTrue(Refresh.canStartCDNPressureProbe(usesAutomaticCDN: true, isNetworkUnavailable: false,
            last: last, now: now))
        XCTAssertFalse(Refresh.canStartCDNPressureProbe(usesAutomaticCDN: true, isNetworkUnavailable: false,
            last: last, now: now.addingTimeInterval(-1)))
        XCTAssertFalse(Refresh.canStartCDNPressureProbe(usesAutomaticCDN: false, isNetworkUnavailable: false,
            last: nil, now: now))
        XCTAssertFalse(Refresh.canStartCDNPressureProbe(usesAutomaticCDN: true, isNetworkUnavailable: true,
            last: nil, now: now))
        for running in [false, true] {
            for realProbe in [false, true] {
                for lease in [false, true] {
                    XCTAssertEqual(Refresh.canStartCDNProbe(isRunning: running, runningUsesPlaybackURLs: realProbe,
                        hasPlaybackURLs: lease), !running || (!realProbe && lease))
                    for verified in [false, true] {
                        for degraded in [false, true] {
                            for due in [false, true] {
                                XCTAssertEqual(Refresh.canProbeAfterFirstFrame(usesAutomaticCDN: true,
                                    hasPlaybackURLs: lease, hasVerifiedHint: verified, isHintDegraded: degraded,
                                    isRefreshDue: due), lease && (!verified || degraded || due))
                            }
                        }
                    }
                }
            }
        }
    }

    func testWBIRefreshMatchesIOSEpochAndCooldown() {
        XCTAssertTrue(SharedWBIRefreshPolicy.isRiskControlError(BiliAPIError.api(code: -352, message: nil)))
        XCTAssertFalse(SharedWBIRefreshPolicy.isRiskControlError(BiliAPIError.api(code: -351, message: nil)))
        XCTAssertFalse(SharedWBIRefreshPolicy.isRiskControlError(CancellationError()))
        for epoch: UInt64 in 1...3 {
            for lastRefresh in [nil, now, now.addingTimeInterval(-4), now.addingTimeInterval(-5)] {
                let coolingDown = epoch == 2 && (lastRefresh.map { now.timeIntervalSince($0) < 5 } ?? false)
                XCTAssertEqual(SharedWBIRefreshPolicy.isCoolingDown(
                    epoch: epoch, lastEpoch: 2, lastRefresh: lastRefresh, now: now), coolingDown)
                XCTAssertEqual(SharedWBIRefreshPolicy.canRefresh(
                    epoch: epoch, lastEpoch: 2, lastRefresh: lastRefresh, now: now), epoch >= 2 && !coolingDown)
            }
        }
    }
}
