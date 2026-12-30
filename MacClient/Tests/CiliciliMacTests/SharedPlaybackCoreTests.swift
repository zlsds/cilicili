import XCTest
import QuartzCore
@testable import CiliciliMac

final class SharedPlaybackCoreTests: XCTestCase {

    func testDASHBackupAliasesPreserveLiteralServerDeclarations() throws {
        let base = "https://upos-sz-estgoss.bilivideo.com/v.m4s?token=primary"
        let cn = "https://cn-bj-cu-bcache-01.bilivideo.com/v.m4s?token=A%2FB"
        let ec = "https://ec-jssz-ct-01-02.bilivideo.com/v.m4s?token=B%2FC"
        func decode(_ fields: [String: Any]) throws -> DASHStream {
            try JSONDecoder.bili.decode(DASHStream.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        let recovered = try decode(["id": 112, "baseUrl": base, "backupUrl": [], "backup_url": [cn, ec]])
        XCTAssertEqual(recovered.baseURL, base)
        XCTAssertEqual(recovered.backupURL, [cn, ec])
        XCTAssertEqual(recovered.backupPlayURLs.compactMap { PlaybackCDNRegionalPreference.DeclaredRegion.parse($0)?.region }, ["bj", "jssz"])

        let both = try decode(["id": 112, "baseUrl": base, "base_url": base,
                               "backupUrl": [cn], "backup_url": [cn, ec]])
        XCTAssertEqual(both.backupURL, [cn, ec])
        let conflict = try decode(["id": 112, "baseUrl": base, "base_url": ec,
                                   "backupUrl": [cn], "backup_url": [ec]])
        XCTAssertEqual(conflict.baseURL, base)
        XCTAssertEqual(conflict.backupURL, [cn])
        let malformedAlternative = try decode(["id": 112, "baseUrl": base, "base_url": 123,
                                               "backupUrl": [cn], "backup_url": "not-an-array"])
        XCTAssertEqual(malformedAlternative.backupURL, [cn])
        let validForeignBackups = try decode(["id": 112, "baseUrl": base, "base_url": 123,
                                               "backupUrl": [cn], "backup_url": [ec]])
        XCTAssertEqual(validForeignBackups.backupURL, [cn])
        let malformedCamel = try decode(["id": 112, "baseUrl": ["bad"], "base_url": base,
                                         "backupUrl": [cn], "backup_url": [ec]])
        XCTAssertEqual(malformedCamel.baseURL, base)
        XCTAssertEqual(malformedCamel.backupURL, [ec])
        let emptyCamel = try decode(["id": 112, "baseUrl": "", "base_url": base,
                                     "backupUrl": [], "backup_url": [ec]])
        XCTAssertEqual(emptyCamel.baseURL, base)
        XCTAssertEqual(emptyCamel.backupURL, [ec])
    }

    func testDASHDeclaredURLsUseLiteralUTF8Identity() throws {
        let prefix = "https://upos-sz-estgoss.bilivideo.com/v.m4s?token="
        let composed = prefix + "\u{00E9}"
        let decomposed = prefix + "e\u{0301}"
        let base = prefix + "primary"
        let cn = "https://cn-bj-cu-bcache-01.bilivideo.com/v.m4s?token=cn"
        let ec = "https://ec-jssz-ct-01-02.bilivideo.com/v.m4s?token=ec"
        XCTAssertEqual(composed, decomposed) // Swift canonical equivalence
        XCTAssertNotEqual(Data(composed.utf8), Data(decomposed.utf8))
        func decode(_ fields: [String: Any]) throws -> DASHStream {
            try JSONDecoder.bili.decode(DASHStream.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        let aliases = try decode(["id": 112, "baseUrl": composed, "base_url": decomposed,
                                  "backupUrl": [cn], "backup_url": [ec]])
        XCTAssertEqual(Data(aliases.baseURL.utf8), Data(composed.utf8))
        XCTAssertEqual(aliases.backupURL, [cn])
        let distinctBackups = try decode(["id": 112, "baseUrl": base,
                                          "backupUrl": [composed], "backup_url": [decomposed]])
        XCTAssertEqual(distinctBackups.backupURL?.map { Data($0.utf8) },
                       [Data(composed.utf8), Data(decomposed.utf8)])
        let json: [String: Any] = [
            "video": [["id": 112, "baseUrl": composed, "backupUrl": [cn]]],
            "dolby": ["video": [["id": 112, "baseUrl": decomposed, "backupUrl": [ec]]]]
        ]
        let dash = try JSONDecoder.bili.decode(DASHInfo.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(dash.video?.map { Data($0.baseURL.utf8) }, [Data(composed.utf8), Data(decomposed.utf8)])
        XCTAssertEqual(dash.video?.first?.backupURL, [cn])
        XCTAssertEqual(dash.video?.last?.backupURL, [ec])
    }

    func testIdenticalDASHRepresentationCombinesBackupsOnlyWithinResponse() throws {
        let base = "https://upos-sz-estgoss.bilivideo.com/v.m4s?token=primary"
        let cn = "https://cn-bj-cu-bcache-01.bilivideo.com/v.m4s?token=A%2FB"
        let ec = "https://ec-jssz-ct-01-02.bilivideo.com/v.m4s?token=B%2FC"
        let conflicting = "https://ec-jssz-ct-01-02.bilivideo.com/other.m4s?token=C%2FD"
        func stream(_ backup: String, bandwidth: Int = 1000) -> [String: Any] {
            ["id": 112, "baseUrl": base, "backupUrl": [backup], "codecs": "hvc1",
             "codecid": 12, "bandwidth": bandwidth, "width": 1920, "height": 1080]
        }
        func decode(_ dash: [String: Any]) throws -> DASHInfo {
            try JSONDecoder.bili.decode(DASHInfo.self, from: JSONSerialization.data(withJSONObject: dash))
        }
        let same = try decode(["video": [stream(cn), stream(ec)], "dolby": ["video": [stream(cn)]]])
        XCTAssertEqual(same.video?.count, 1)
        XCTAssertEqual(same.video?.first?.baseURL, base)
        XCTAssertEqual(same.video?.first?.backupURL, [cn, ec])
        let different = try decode(["video": [stream(cn)], "dolby": ["video": [stream(conflicting, bandwidth: 2000)]]])
        XCTAssertEqual(different.video?.first?.backupURL, [cn])
        let distinctPrimary: [String: Any] = stream(ec).merging(["baseUrl": conflicting]) { _, new in new }
        let separate = try decode(["video": [stream(cn), distinctPrimary]])
        XCTAssertEqual(separate.video?.count, 2)
        XCTAssertEqual(separate.video?.first?.backupURL, [cn])
        XCTAssertEqual(separate.video?.last?.backupURL, [ec])
        let otherResponse = try decode(["video": [stream(ec)]])
        let oldResponse = try decode(["video": [stream(cn)]])
        XCTAssertEqual(oldResponse.mergingStreams(from: otherResponse).video?.first?.backupURL, [cn])
    }

    func testStartupNativeBoundaryEvidenceIsOnceOnlyAndRedactsFormatAndCodec() {
        var timings=MacNativeStartupMilestones()
        timings.record(.cacheExit,at:100.01) // initial false is not a stall exit
        timings.record(.startFile,at:100.025)
        timings.record(.startFile,at:100.040)
        timings.record(.loadfileAck,at:100.050,rc:0)
        timings.record(.fileLoaded,at:100.125)
        timings.record(.videoReconfig,at:100.25)
        timings.record(.audioReconfig,at:.nan)
        timings.record(.cacheEnter,at:100.30)
        timings.record(.cacheExit,at:100.40)
        timings.record(.restart,at:100.50)
        let fields=timings.fields(tapAt:100)
        XCTAssertEqual(fields["nativeFirstStartFileMs"],"25.0")
        XCTAssertEqual(fields["nativeAsyncLoadfileAckMs"],"50.0")
        XCTAssertEqual(fields["nativeAsyncLoadfileAckRC"],"0")
        XCTAssertEqual(fields["nativeQueueFileLoadedMs"],"125.0")
        XCTAssertEqual(fields["nativeFirstVideoReconfigMs"],"250.0")
        XCTAssertNil(fields["nativeFirstAudioReconfigMs"])
        XCTAssertEqual(fields["nativeCacheStallEnterMs"],"300.0")
        XCTAssertEqual(fields["nativeCacheStallExitMs"],"400.0")
        XCTAssertEqual(fields["nativeQueueRestartMs"],"500.0")
        XCTAssertTrue(timings.fields(tapAt:.nan).isEmpty)
        XCTAssertEqual(MacNativeStartupMilestones.container("mov,mp4,m4a,3gp,3g2,mj2"),"isobmff")
        XCTAssertEqual(MacNativeStartupMilestones.videoCodec("hevc"),"hevc")
        XCTAssertEqual(MacNativeStartupMilestones.audioCodec("aac"),"aac")
        let arbitrary="https://example.invalid/media?private=fixture"
        XCTAssertEqual(MacNativeStartupMilestones.container(arbitrary),"unknown")
        XCTAssertEqual(MacNativeStartupMilestones.videoCodec(arbitrary),"unknown")
        XCTAssertEqual(MacNativeStartupMilestones.audioCodec(arbitrary),"unknown")
    }

    func testStartupSingleDURLCompositionAndRouteProvenance() throws {
        let data=try JSONDecoder().decode(PlayURLData.self,from:Data(#"{"quality":112,"accept_quality":[112],"durl":[{"url":"https://upos-sz-estgoss.bilivideo.com/fixture.mp4"}]}"#.utf8))
        let plan=try XCTUnwrap(MacDeclaredPlaybackPlan.resolve(data:data,
            scope:.init(networkClass:"wifi",networkGeneration:7),credentialVersion:1,accountMID:nil,
            codec:.forceHEVC,preferredQuality:112,requiresHardwareDecode:true,isCellularNetwork:false))
        XCTAssertTrue(plan.variant.isProgressiveFastStart)
        XCTAssertFalse(plan.expectsExternalAudio)
        XCTAssertEqual(plan.targetDASHCandidateCount,0)
        XCTAssertEqual(plan.targetProgressiveCandidateCount,1)
        let outcome=StartupPlayURLRaceResult(data:data,isVerifiedUnavailablePreferredFallback:false,responseRoute:.webpage)
        XCTAssertEqual(MacStartupResponseOrigin(route:outcome.responseRoute),.webpage)
        XCTAssertEqual(MacStartupResponseOrigin(route:StartupPlayURLRaceResult(data:data,
            isVerifiedUnavailablePreferredFallback:false).responseRoute),.unknown)
    }

    func testExperimentalStartupRechecksOwnerAndAbsoluteDeadlineAtEverySubmission() {
        let begin=DispatchTime(uptimeNanoseconds:1_000_000_000)
        let cap=begin + .milliseconds(100)
        XCTAssertTrue(MacExperimentalAudioRecoveryPolicy.permitsSubmission(now:begin,deadline:cap,authorized:true))
        // Initialization can outlive the originally valid account/network owner.
        XCTAssertFalse(MacExperimentalAudioRecoveryPolicy.permitsSubmission(now:begin + .milliseconds(20),deadline:cap,authorized:false))
        // FILE_LOADED/reattach/backup cannot spend a second time budget.
        XCTAssertFalse(MacExperimentalAudioRecoveryPolicy.permitsSubmission(now:cap,deadline:cap,authorized:true))
        XCTAssertFalse(MacExperimentalAudioRecoveryPolicy.permitsSubmission(now:cap + .milliseconds(1),deadline:cap,authorized:true))
        XCTAssertFalse(MacExperimentalAudioRecoveryPolicy.permitsSubmission(now:begin,deadline:nil,authorized:false))
    }

    func testExperimentalRebuildOnlyAfterTypedLocalAudioAndAffirmativeOwnedVideo() {
        let now=DispatchTime(uptimeNanoseconds:1_000_000_000),cap=DispatchTime(uptimeNanoseconds:2_000_000_000)
        func permitted(_ origin:MacExperimentalAudioRecoveryPolicy.FailureOrigin = .localAudio,
            loaded:Bool=true,match:Bool=true,healthy:Bool=true,ended:Bool=false,authorized:Bool=true,
            time:DispatchTime?=nil)->Bool {
            MacExperimentalAudioRecoveryPolicy.permitsRebuild(origin:origin,fileLoaded:loaded,pathMatches:match,
                healthyVideo:healthy,ended:ended,authorized:authorized,now:time ?? now,deadline:cap)
        }
        XCTAssertTrue(permitted())
        XCTAssertFalse(permitted(.unclassified)) // END_FILE/video/startup/unknown error
        XCTAssertFalse(permitted(loaded:false))
        XCTAssertFalse(permitted(match:false))
        XCTAssertFalse(permitted(healthy:false))
        XCTAssertFalse(permitted(ended:true))
        XCTAssertFalse(permitted(authorized:false))
        XCTAssertFalse(permitted(time:cap))
    }

    // No listener/network: the same production scheduling helper is exercised
    // with a suspended injected start and a cancellation-owned stop callback.
    private final class RelayStartFixture:@unchecked Sendable {
        private let lock=NSLock()
        private var starts=0
        private var stops=0
        func start(){lock.withLock{starts+=1}}
        func stop(){lock.withLock{stops+=1}}
        var counts:(Int,Int){lock.withLock{(starts,stops)}}
    }

    func testDetachedRelayStartCancelBeforeAdmission() async {
        let fixture = RelayStartFixture()
        let gate = AsyncStream<Void>.makeStream()
        let op = Task.detached {
            for await _ in gate.stream { break }
            return await SharedRelayStartupExecution.run(scheduledAt: 0, start: {
                fixture.start()
                return URL(string: "http://127.0.0.1:1/test")!
            }, stop: { fixture.stop() })
        }
        op.cancel()
        gate.continuation.finish()
        let result = await op.value
        XCTAssertNil(result.url)
        XCTAssertEqual(fixture.counts.0, 0)
        XCTAssertEqual(fixture.counts.1, 1)
    }

    func testDetachedRelayStartCancelWhileSuspended() async {
        let fixture = RelayStartFixture()
        let entered = AsyncStream<Void>.makeStream()
        let wait = AsyncStream<Void>.makeStream()
        let op = SharedRelayStartupExecution.launch(start: {
            fixture.start()
            entered.continuation.yield(())
            entered.continuation.finish()
            for await _ in wait.stream { break }
            return URL(string: "http://127.0.0.1:1/test")!
        }, stop: {
            fixture.stop()
            wait.continuation.finish()
        })
        for await _ in entered.stream { break }
        op.cancel()
        let result = await op.value
        XCTAssertNil(result.url)
        XCTAssertEqual(fixture.counts.0, 1)
        XCTAssertEqual(fixture.counts.1, 1)
    }

    func testDetachedRelayStartOrdinaryResultUnchanged() async {
        let fixture = RelayStartFixture()
        let url = URL(string: "http://127.0.0.1:1/test")!
        let result = await SharedRelayStartupExecution.launch(start: {
            fixture.start(); return url
        }, stop: { fixture.stop() }).value
        XCTAssertEqual(result.url, url)
        XCTAssertGreaterThanOrEqual(result.workerDoneAt, result.scheduledAt)
        XCTAssertEqual(fixture.counts.0, 1)
        XCTAssertEqual(fixture.counts.1, 0)
    }

    func testDetachedRelayStartFailurePreservesCallerOwnedFallback() async {
        let fixture = RelayStartFixture()
        let result = await SharedRelayStartupExecution.launch(start: {
            fixture.start()
            throw URLError(.cannotConnectToHost)
        }, stop: { fixture.stop() }).value
        XCTAssertNil(result.url)
        XCTAssertEqual(fixture.counts.0, 1)
        XCTAssertEqual(fixture.counts.1, 0)
    }

    func testNativeLaunchOwnershipFencesPrepareSubmitAndCapture() {
        var state=MacNativeLaunchOwnership<Int>()
        let a=UUID(), b=UUID()
        XCTAssertTrue(state.begin(a))
        XCTAssertTrue(state.ownsPreparation(a))
        XCTAssertFalse(state.ownsPreparation(b))
        XCTAssertFalse(state.begin(b))
        XCTAssertFalse(state.prepare(1,for:b))
        XCTAssertTrue(state.prepare(2,for:a))
        XCTAssertFalse(state.ownsPreparation(a))
        XCTAssertFalse(state.prepare(3,for:a))
        XCTAssertNil(state.take(for:a,surfaceReady:false))
        XCTAssertNil(state.take(for:b,surfaceReady:true))
        XCTAssertEqual(state.take(for:a,surfaceReady:true),2)
        XCTAssertNil(state.take(for:a,surfaceReady:true))
        XCTAssertEqual(state.submittedAttempt,a)
        XCTAssertFalse(state.ownsPreparation(a))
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

    func testExperimentalRetirementReplacementIsOneNewOwnerAndRejectsLateDuplicate() {
        var state=MacNativeLaunchOwnership<Int>()
        let old=UUID(),replacement=UUID(),late=UUID()
        XCTAssertFalse(state.prepareReplacementAfterRetirement(7,old:old,new:replacement))
        XCTAssertTrue(state.begin(old))
        XCTAssertTrue(state.prepare(1,for:old))
        XCTAssertFalse(state.prepareReplacementAfterRetirement(7,old:old,new:replacement))
        XCTAssertEqual(state.take(for:old,surfaceReady:true),1)
        XCTAssertFalse(state.prepareReplacementAfterRetirement(7,old:old,new:old))
        XCTAssertTrue(state.prepareReplacementAfterRetirement(7,old:old,new:replacement))
        XCTAssertFalse(state.prepareReplacementAfterRetirement(8,old:old,new:late))
        XCTAssertNil(state.take(for:old,surfaceReady:true))
        XCTAssertEqual(state.take(for:replacement,surfaceReady:true),7)
        XCTAssertFalse(state.prepareReplacementAfterRetirement(8,old:old,new:late))
        XCTAssertEqual(state.submittedAttempt,replacement)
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
        let dated = try JSONDecoder.bili.decode(VideoItem.self, from: Data(#"{"bvid":"BV17x411w7KC","title":"sample","pubdate":1700000000000,"duration":120}"#.utf8))
        XCTAssertEqual(Movie(dated).pubdate, 1_700_000_000)
        XCTAssertEqual(Movie(dated).duration, 120)
        let old = try JSONDecoder.bili.decode(Movie.self, from: Data(#"{"bvid":"BV17x411w7KC","title":"sample"}"#.utf8))
        XCTAssertNil(old.startupCID)
        XCTAssertNil(old.pubdate)
    }

    @MainActor func testSharedStartupBrokerOwnershipEvictionClaimAndAliases() {
        typealias Key = PlaybackRequestIdentity<String>
        typealias Broker = SharedStartupRequestBroker<Key, Int, Int, Never, String>
        func key(_ bvid: String, _ cid: Int?, _ q: Int?, scope: String = "acct|g1|wifi|auto") -> Key {
            Key(bvid: bvid, cid: cid, page: nil, preferredQuality: q, codecPolicy: "hevc", scope: scope)
        }
        let a = key("A", 1, 112), b = key("B", 2, 112), c = key("C", 3, 112)
        var broker = Broker()
        let ownerA = UUID(), ownerB = UUID(), ownerC = UUID(), old = UUID()
        let taskA = Task { 1 }, taskB = Task { 2 }, taskC = Task { 3 }
        broker.start(key: a, owner: ownerA, task: taskA, demand: false, beganAt: now)
        XCTAssertTrue(broker.promote(a))
        XCTAssertFalse(broker.promote(a))
        broker.setContext("warm media", for: a)
        XCTAssertNil(broker.takeContext(for: a, owner: old))
        XCTAssertEqual(broker.takeContext(for: a, owner: ownerA), "warm media")
        XCTAssertNil(broker.takeContext(for: a, owner: ownerA))
        broker.start(key: b, owner: ownerB, task: taskB, demand: false, beganAt: now)
        XCTAssertTrue(broker.trimPendingForAdmission(capacity: 2))
        XCTAssertNotNil(broker.pending(for: a)) // Accepted demand survives speculative admission.
        XCTAssertNil(broker.pending(for: b))
        broker.finish(a, owner: ownerA)
        broker.start(key: b, owner: ownerB, task: Task { 2 }, demand: false, beganAt: now)
        broker.start(key: c, owner: ownerC, task: taskC, demand: false, beganAt: now)
        let ready = Broker.Ready(ownerID: ownerB, value: 2, date: now, expiresAt: now.addingTimeInterval(90))
        XCTAssertFalse(broker.publish(ready, for: b, owner: old, now: now))
        XCTAssertTrue(broker.publish(ready, for: b, owner: ownerB, now: now))
        XCTAssertNil(broker.pending(for: b))
        let alias = key("B", 2, nil)
        broker.store(ready, for: alias)
        XCTAssertEqual(broker.ready(for: b)?.ownerID, broker.ready(for: alias)?.ownerID)
        XCTAssertNil(broker.ready(for: key("B", 2, 112, scope: "other")))
        XCTAssertNil(broker.ready(for: key("B", 99, 112)))
        let receipt = ready.receipt(key: b)
        XCTAssertTrue(receipt.canReopen(current: broker.ready(for: b)?.receipt(key: b), expected: b, now: now))
        XCTAssertFalse(receipt.canReopen(current: broker.ready(for: alias)?.receipt(key: alias), expected: alias, now: now))
        broker.trimReady(now: now.addingTimeInterval(75), ttl: 720)
        XCTAssertNil(broker.ready(for: b)) // Signed URL's 15-second margin wins over TTL.
        XCTAssertNil(broker.ready(for: alias))
        switch broker.claim(c, now: now.addingTimeInterval(1), maximumPendingAge: 2) {
        case .pending(let pending): XCTAssertEqual(pending.ownerID, ownerC)
        default: XCTFail("Expected detached pending claim")
        }
        broker.cancelAllPending()
        XCTAssertFalse(broker.publish(ready, for: c, owner: ownerC, now: now))
        XCTAssertNil(broker.ready(for: c)) // Claimed task must never repopulate speculative storage.
    }

    func testExactReadyPartClaimPreservesMismatchedDefaultAndPending() {
        struct Part: Sendable { let bvid: String; let cid: Int }
        typealias Broker = SharedStartupRequestBroker<String, Part, Part, Never, Void>
        let a = Part(bvid: "A", cid: 11)
        let owner = UUID()
        var broker = Broker()
        broker.store(.init(ownerID: owner, value: a, date: now, expiresAt: now.addingTimeInterval(90)), for: "defaultA")
        func claim(_ bvid: String, _ cid: Int) -> Broker.Claim {
            broker.claimMatchingReadyPart("defaultA", now: now, matches: { $0.bvid == bvid && $0.cid == cid })
        }
        if case .miss = claim("A", 22) {} else { XCTFail("Wrong part must miss") }
        if case .miss = claim("B", 11) {} else { XCTFail("Wrong identity must miss") }
        XCTAssertEqual(broker.ready(for: "defaultA")?.ownerID, owner)
        if case .ready(let ready) = claim("A", 11) {
            XCTAssertEqual(ready.ownerID, owner)
        } else { XCTFail("Exact ready part must claim") }
        XCTAssertNil(broker.ready(for: "defaultA"))
        broker.start(key: "defaultA", owner: owner, task: Task { a }, demand: false, beganAt: now)
        if case .miss = claim("A", 11) {} else { XCTFail("Unknown pending part must miss") }
        XCTAssertEqual(broker.pending(for: "defaultA")?.ownerID, owner)
        broker.cancelAllPending()
    }

    func testDemandBudgetAndExpiredReadyDoesNotMaskPending() {
        typealias Broker = SharedStartupRequestBroker<String, Int, Int, Never, Void>
        var broker = Broker()
        let first = UUID(), second = UUID(), refresh = UUID()
        broker.start(key: "A", owner: first, task: Task { 1 }, demand: true, beganAt: now)
        broker.start(key: "B", owner: second, task: Task { 2 }, demand: true, beganAt: now)
        XCTAssertFalse(broker.trimPendingForAdmission(capacity: 2))
        XCTAssertEqual(broker.pending(for: "A")?.ownerID, first)
        XCTAssertEqual(broker.pending(for: "B")?.ownerID, second)
        broker.finish("A", owner: first)
        let old = Broker.Ready(ownerID: first, value: 1, date: now, expiresAt: now.addingTimeInterval(14))
        broker.store(old, for: "A")
        broker.start(key: "A", owner: refresh, task: Task { 3 }, demand: false, beganAt: now)
        switch broker.claim("A", now: now.addingTimeInterval(1), maximumPendingAge: 2) {
        case .pending(let pending): XCTAssertEqual(pending.ownerID, refresh)
        default: XCTFail("Stale ready must not mask a valid pending refresh")
        }
        XCTAssertNil(broker.ready(for: "A"))
        XCTAssertEqual(broker.pending(for: "B")?.ownerID, second)
    }

    func testStartupWarmupNeverJoinsAnotherPartCodecRouteOrScope() {
        struct Scope: Hashable, Sendable {
            let credential: Int
            let protocolFamily: String
            let hardDecode, cellular: Bool
        }
        typealias Key = PlaybackWarmupIdentity<Scope>
        typealias Broker = SharedStartupRequestBroker<Key, Void, Void, Never, Void>
        func key(cid: Int? = 42, page: Int = 1, q: Int = 112, codec: String = "hevc",
            target: Int = 112, cdn: String = "automatic", routeOnly: Bool = false, source: String = "exact-v-a-signature",
            credential: Int = 1, protocolFamily: String = "auto", hardDecode: Bool = true, cellular: Bool = false) -> Key {
            Key(request: .init(bvid: "BV17x411w7KC", cid: cid, page: page, preferredQuality: q, codecPolicy: codec,
                scope: .init(credential: credential, protocolFamily: protocolFamily, hardDecode: hardDecode, cellular: cellular)),
                kind: .startup(targetQuality: target, cdnKey: cdn, routePlanOnly: routeOnly, source: source))
        }
        let exact = key(), owner = UUID()
        var broker = Broker()
        broker.start(key: exact, owner: owner, task: Task {}, demand: false)
        let otherKeys = [key(cid: 43, page: 2), key(page: 2), key(cid: nil), key(q: 80),
            key(codec: "av1"), key(target: 120), key(cdn: "manual"), key(routeOnly: true),
            key(source: "other-representation-or-new-signature"), key(credential: 2), key(protocolFamily: "ipv6"),
            key(hardDecode: false), key(cellular: true)]
        for other in otherKeys {
            XCTAssertNotEqual(other, exact)
            XCTAssertNil(broker.pending(for: other))
        }
        XCTAssertEqual(broker.pending(for: exact)?.ownerID, owner)
        let ready = Broker.Ready(ownerID: owner, value: (), date: now, expiresAt: now.addingTimeInterval(90))
        XCTAssertTrue(broker.publish(ready, for: exact, owner: owner, now: now))
        for other in otherKeys { XCTAssertNil(broker.ready(for: other)) }
        XCTAssertNotNil(broker.ready(for: exact))
    }

    func testCancelledWarmupCannotEraseReplacementAndBothChildrenStop() async {
        actor Witness {
            var started = 0, cancelled = 0
            func child() async -> Bool {
                started += 1
                do { try await Task.sleep(nanoseconds: 5_000_000_000); return true }
                catch { cancelled += 1; return false }
            }
            func counts() -> (Int, Int) { (started, cancelled) }
        }
        let witness = Witness()
        typealias Broker = SharedStartupRequestBroker<String, Void, Void, Never, Void>
        var broker = Broker()
        let old = UUID(), new = UUID()
        let oldTask = Task {
            async let prebuild = witness.child()
            async let packets = witness.child()
            _ = await (prebuild, packets)
        }
        broker.start(key: "same warmup", owner: old, task: oldTask, demand: false)
        for _ in 0..<100 {
            if await witness.counts().0 == 2 { break }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        let started = await witness.counts().0
        XCTAssertEqual(started, 2)
        broker.cancel("same warmup")
        let replacement = Task {}
        broker.start(key: "same warmup", owner: new, task: replacement, demand: true)
        await oldTask.value
        let stopped = await witness.counts().1
        XCTAssertEqual(stopped, 2)
        broker.finish("same warmup", owner: old)
        XCTAssertEqual(broker.pending(for: "same warmup")?.ownerID, new)
        XCTAssertFalse(broker.owns("same warmup", owner: old))
    }

    // Every dimension formerly tested against a test-only mirror is now exercised
    // against the same production identity and actual broker used by both clients.
    private struct TestScope: Hashable, Sendable {
        let contentMID, contentVersion, playbackMID, playbackVersion: Int
        let accountGeneration, networkGeneration: UInt64
        let networkClass, networkProtocol, streamSource, cdn: String
        let backupAudio, hardware, cellularCompatibility: Bool
    }
    private typealias Key = PlaybackRequestIdentity<TestScope>
    private typealias Broker = SharedStartupRequestBroker<Key, Int, Int, Never, Void>
    private func key(
        contentMID: Int = 1, contentVersion: Int = 3, playbackMID: Int = 2, playbackVersion: Int = 4,
        accountGeneration: UInt64 = 1, networkGeneration: UInt64 = 7, bvid: String = "BV1",
        cid: Int = 15, page: Int? = 2, quality: Int = 112, codec: String = "hevc",
        backupAudio: Bool = true, networkProtocol: String = "ipv4", streamSource: String = "web",
        cdn: String = "automatic", hardware: Bool = true, cellularCompatibility: Bool = false
    ) -> Key {
        Key(bvid: bvid, cid: cid, page: page, preferredQuality: quality, codecPolicy: codec,
            scope: .init(contentMID: contentMID, contentVersion: contentVersion, playbackMID: playbackMID,
                playbackVersion: playbackVersion, accountGeneration: accountGeneration, networkGeneration: networkGeneration,
                networkClass: "wifi", networkProtocol: networkProtocol, streamSource: streamSource, cdn: cdn,
                backupAudio: backupAudio, hardware: hardware, cellularCompatibility: cellularCompatibility))
    }
    private func pendingOwner(_ broker: Broker, _ key: Key, at time: Date) -> UUID? {
        if case .pending(let pending) = broker.eligible(key, now: time, maximumPendingAge: 2) { return pending.ownerID }
        return nil
    }
    func testStartupColdMissAndReadyHitUseExactUnexpiredReceipt() throws {
        let expected = key()
        let owner = UUID()
        var broker = Broker()
        XCTAssertFalse(key(cid: 0).isAdmissible)
        XCTAssertNil(pendingOwner(broker, expected, at: now))
        let expiry = now.addingTimeInterval(90)
        let entry = Broker.Ready(ownerID: owner, value: 1, date: now, expiresAt: expiry)
        XCTAssertFalse(broker.publish(entry, for: expected, owner: owner, now: now))
        broker.start(key: expected, owner: owner, task: Task { 1 }, demand: false, beganAt: now)
        XCTAssertTrue(broker.publish(entry, for: expected, owner: owner, now: now))
        let ready = try XCTUnwrap(broker.ready(for: expected)?.receipt(key: expected))
        XCTAssertFalse(ready.canReopen(current: nil, expected: expected, now: now))
        XCTAssertTrue(ready.canReopen(current: ready, expected: expected, now: now.addingTimeInterval(74)))
        XCTAssertFalse(ready.canReopen(current: ready, expected: expected, now: now.addingTimeInterval(75)))
        XCTAssertFalse(ready.canReopen(current: ready, expected: expected, now: expiry))
        broker.start(key: expected, owner: owner, task: Task { 1 }, demand: false, beganAt: now)
        XCTAssertFalse(broker.publish(entry, for: expected, owner: owner, now: expiry))
    }
    func testPendingClaimRevalidatesOwnerAfterAwaitAndCannotExtendExpiry() throws {
        let expected = key()
        let owner = UUID(), replacement = UUID()
        let expiry = now.addingTimeInterval(90)
        let result = Broker.Ready(ownerID: owner, value: 1, date: now, expiresAt: expiry)
        let replaced = Broker.Ready(ownerID: replacement, value: 2, date: now, expiresAt: expiry)
        var broker = Broker()
        broker.start(key: expected, owner: owner, task: Task { 1 }, demand: false, beganAt: now)
        XCTAssertEqual(pendingOwner(broker, expected, at: now.addingTimeInterval(2)), owner)
        XCTAssertNil(pendingOwner(broker, expected, at: now.addingTimeInterval(2.01)))
        XCTAssertNil(pendingOwner(broker, expected, at: now.addingTimeInterval(-1)))
        broker.start(key: expected, owner: replacement, task: Task { 2 }, demand: false, beganAt: now)
        XCTAssertEqual(pendingOwner(broker, expected, at: now), replacement)
        XCTAssertFalse(broker.publish(result, for: expected, owner: owner, now: now))
        XCTAssertFalse(broker.publish(result, for: expected, owner: replacement, now: now))
        XCTAssertEqual(pendingOwner(broker, expected, at: now), replacement)
        broker.start(key: expected, owner: owner, task: Task { 1 }, demand: false, beganAt: now)
        let completedAt = now.addingTimeInterval(3)
        XCTAssertTrue(broker.publish(result, for: expected, owner: owner, now: completedAt))
        let receipt = result.receipt(key: expected)
        XCTAssertTrue(receipt.canReopen(current: broker.ready(for: expected)?.receipt(key: expected), expected: expected, now: completedAt))
        broker.start(key: expected, owner: replacement, task: Task { 2 }, demand: false, beganAt: completedAt)
        XCTAssertTrue(broker.publish(replaced, for: expected, owner: replacement, now: completedAt))
        XCTAssertFalse(receipt.canReopen(current: broker.ready(for: expected)?.receipt(key: expected), expected: expected, now: completedAt))
        let extended = Broker.Ready(ownerID: owner, value: 1, date: now, expiresAt: expiry.addingTimeInterval(60))
        broker.store(extended, for: expected)
        XCTAssertFalse(receipt.canReopen(current: broker.ready(for: expected)?.receipt(key: expected), expected: expected, now: completedAt))
        XCTAssertFalse(receipt.canReopen(current: receipt, expected: expected, now: expiry))
    }
    func testOwnershipRejectsEveryChangedRequestDimension() {
        let expected = key(), owner = UUID()
        var broker = Broker()
        broker.start(key: expected, owner: owner, task: Task { 1 }, demand: false, beganAt: now)
        let completed = Broker.Ready(ownerID: owner, value: 1, date: now, expiresAt: now.addingTimeInterval(90))
        let mismatches = [
            key(contentMID: 9), key(contentVersion: 8), key(playbackMID: 9), key(playbackVersion: 8),
            key(accountGeneration: 2), key(networkGeneration: 8), key(bvid: "BV2"), key(cid: 16), key(page: 3),
            key(quality: 64), key(codec: "av1"), key(backupAudio: false), key(networkProtocol: "ipv6"),
            key(streamSource: "app"), key(cdn: "manual"), key(hardware: false), key(cellularCompatibility: true)
        ]
        for mismatch in mismatches {
            XCTAssertNil(pendingOwner(broker, mismatch, at: now))
            XCTAssertFalse(broker.publish(completed, for: mismatch, owner: owner, now: now))
            XCTAssertNil(broker.ready(for: mismatch))
            let receipt = completed.receipt(key: expected)
            XCTAssertFalse(receipt.canReopen(current: receipt, expected: mismatch, now: now))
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
    func testRawDrawableTracksTwoIndependentNativeGateObservationsWithoutQualifyingPixels() {
        let owner=UUID()
        var raw=MacRawDrawableObservation(id:owner,armedAt:10)
        let ticket=raw.ticket
        let first=raw.observe(ticket:ticket,checkoutAt:10.01,presentedAt:10.02,observedAt:10.03)
        XCTAssertEqual(first.map(\.kind),[.firstAfterNativeLoadfile])
        XCTAssertNil(first.first?.readyAt)
        XCTAssertEqual(MacRawDrawableObservation.Sample.presentationEvidence,"unverifiedDrawableNotVideoPTS")
        XCTAssertFalse(raw.finished)
        raw.markReady(id:UUID(),at:10.04)
        XCTAssertNil(raw.readyAt,"unrelated native ready event cannot arm this observation")
        raw.markReady(id:owner,at:10.05)
        // Already-existing drawable checked out before ready presents after
        // the gate; there is no need to wait for another newly armed frame.
        let after=raw.observe(ticket:ticket,checkoutAt:10.04,presentedAt:10.06,observedAt:10.07)
        XCTAssertEqual(after.map(\.kind),[.firstPresentedAfterNativeReady])
        XCTAssertEqual(after.first?.readyAt,10.05)
        XCTAssertTrue(raw.finished)
        XCTAssertTrue(raw.observe(ticket:ticket,checkoutAt:10.08,presentedAt:10.09,observedAt:10.10).isEmpty)
    }
    func testRawDrawableRejectsPriorOwnerCheckoutAndInvalidPresentationClock() {
        let owner=UUID()
        var raw=MacRawDrawableObservation(id:owner,armedAt:20)
        let ticket=raw.ticket
        let previous=MacRawDrawableObservation.Ticket(id:UUID(),armedAt:19)
        XCTAssertTrue(raw.observe(ticket:previous,checkoutAt:20.01,presentedAt:20.02,observedAt:20.03).isEmpty)
        XCTAssertTrue(raw.observe(ticket:ticket,checkoutAt:19.99,presentedAt:20.02,observedAt:20.03).isEmpty)
        XCTAssertTrue(raw.observe(ticket:ticket,checkoutAt:20.02,presentedAt:20.01,observedAt:20.03).isEmpty)
        XCTAssertTrue(raw.observe(ticket:ticket,checkoutAt:20.01,presentedAt:20.04,observedAt:20.03).isEmpty)
        XCTAssertTrue(raw.observe(ticket:ticket,checkoutAt:21,presentedAt:21.01,observedAt:51).isEmpty)
        raw.markReady(id:owner,at:20.01)
        let both=raw.observe(ticket:ticket,checkoutAt:20.02,presentedAt:20.03,observedAt:20.04)
        XCTAssertEqual(both.map(\.kind),[.firstAfterNativeLoadfile,.firstPresentedAfterNativeReady])
    }
    #if DEBUG
    @MainActor func testRawDrawableLayerCancellationUsesExactOwnerAndExistingSeekInvalidation() {
        let layer=MacMeasuredMetalLayer()
        let old=UUID(),next=UUID()
        layer.armRaw(id:old,at:10,handler:{_ in})
        layer.armRaw(id:next,at:11,handler:{_ in})
        layer.cancelRaw(id:old)
        XCTAssertEqual(layer.debugRawObservationTicket()?.id,next)
        // Existing seek/navigation/explicit pause calls cancelQualified;
        // raw observation must retire with it, without changing strict gate.
        layer.cancelQualified()
        XCTAssertNil(layer.debugRawObservationTicket())
        layer.armRaw(id:next,at:12,handler:{_ in})
        layer.clear()
        XCTAssertNil(layer.debugRawObservationTicket())
    }

    @MainActor func testMacMeasuredMetalLayerPrearmQualifiedCapturesInFlightDrawableOnlyAfterArm() {
        let layer = MacMeasuredMetalLayer()
        let attemptA = UUID(), attemptB = UUID()

        // 1. Pre-register at loadfile before videoAdvanceMs arms the qualified timestamp.
        layer.prearmQualified(id: attemptA)
        let inFlightCheckoutID = layer.debugCheckoutQualifiedOwnerID()
        XCTAssertEqual(inFlightCheckoutID, attemptA)

        // 2. Presentations before armQualified() must return false without consuming claim.
        XCTAssertFalse(layer.debugDeliverQualifiedPresentation(
            checkoutOwnerID: attemptA, presentedAt: 99.95, observedAt: 99.96))

        // 3. Arm with armedAt = 100.0; presentations with presentedAt < armedAt are strictly rejected.
        final class DeliveryBox: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [(UUID, Double, Double)] = []
            func append(_ item: (UUID, Double, Double)) { lock.withLock { items.append(item) } }
            var snapshot: [(UUID, Double, Double)] { lock.withLock { items } }
        }
        let delivered = DeliveryBox()
        layer.armQualified(id: attemptA, at: 100.0) { id, presentedAt, observedAt in
            delivered.append((id, presentedAt, observedAt))
        }
        XCTAssertFalse(layer.debugDeliverQualifiedPresentation(
            checkoutOwnerID: attemptA, presentedAt: 99.99, observedAt: 100.01))
        XCTAssertTrue(delivered.snapshot.isEmpty)

        // 4. First in-flight drawable checked out during pre-arm whose presentedAt >= armedAt claims once.
        XCTAssertTrue(layer.debugDeliverQualifiedPresentation(
            checkoutOwnerID: attemptA, presentedAt: 100.01, observedAt: 100.02))
        let firstSnapshot = delivered.snapshot
        XCTAssertEqual(firstSnapshot.count, 1)
        XCTAssertEqual(firstSnapshot.first?.0, attemptA)
        XCTAssertEqual(firstSnapshot.first?.1 ?? 0, 100.01, accuracy: 1e-6)
        XCTAssertEqual(firstSnapshot.first?.2 ?? 0, 100.02, accuracy: 1e-6)

        // 5. One-shot: subsequent presentations for attemptA are ignored.
        XCTAssertFalse(layer.debugDeliverQualifiedPresentation(
            checkoutOwnerID: attemptA, presentedAt: 100.05, observedAt: 100.06))
        XCTAssertEqual(delivered.snapshot.count, 1)

        // 6. Generation-scoped cancellation: cancelling old attemptA does not clear newer attemptB.
        layer.prearmQualified(id: attemptB)
        layer.cancelPrearmedQualified(id: attemptA)
        XCTAssertEqual(layer.debugCheckoutQualifiedOwnerID(), attemptB)
        layer.cancelPrearmedQualified(id: attemptB)
        XCTAssertNil(layer.debugCheckoutQualifiedOwnerID())
    }
    #endif

    @MainActor func testRawDiagnosticJoinIdentityCannotLeakAcrossNativeRetry() throws {
        let base=CACurrentMediaTime()-0.01
        var rows:[[String:String]]=[]
        let ledger=StartupTapMeasurementLedger(clock:{base+1},eventSink:{rows.append($0)})
        let owner=UUID()
        let intent=try XCTUnwrap(ledger.begin(bvid:"BVJoinFixture",cid:7,source:"homeCard",at:base,ownerID:owner))
        XCTAssertEqual(ledger.claim(bvid:intent.bvid,cid:7,at:base+0.01,ownerID:owner),intent)
        XCTAssertTrue(ledger.bind(intent,bvid:intent.bvid,cid:7))
        let first=try XCTUnwrap(ledger.beginAttempt(intent,bvid:intent.bvid))
        let media=UUID().uuidString,oldNative=UUID().uuidString,newNative=UUID().uuidString
        let oldScope=["mediaGeneration":media,"nativeAttemptID":oldNative,"networkGeneration":"9"]
        ledger.evidence(intent,attempt:first,values:oldScope)
        ledger.stage(intent,attempt:first,name:"rawFirstDrawableMs",at:base+0.04)
        let retry=try XCTUnwrap(ledger.beginAttempt(intent,bvid:intent.bvid))
        let ended=try XCTUnwrap(rows.last(where:{$0["phase"]=="attemptEnded"}))
        XCTAssertEqual(ended["nativeAttemptID"],oldNative)
        XCTAssertEqual(ended["rawFirstDrawableMs"],"40.0")
        let retryStarted=try XCTUnwrap(rows.last(where:{$0["phase"]=="attempt"}))
        XCTAssertNil(retryStarted["mediaGeneration"])
        XCTAssertNil(retryStarted["nativeAttemptID"])
        XCTAssertNil(retryStarted["networkGeneration"])
        XCTAssertNil(retryStarted["rawFirstDrawableMs"])

        ledger.evidence(intent,attempt:retry,values:["mediaGeneration":media,"nativeAttemptID":newNative,"networkGeneration":"10"])
        // Delayed old raw callbacks cannot contaminate the retry, including its
        // join keys. The offline sidecar carries old IDs and must not join.
        ledger.evidence(intent,attempt:first,values:oldScope)
        ledger.stage(intent,attempt:first,name:"rawAfterReadyDrawableMs",at:base+0.05)
        ledger.complete(intent,attempt:retry,presentedAt:base+0.2,armedAt:base+0.1,observedAt:base+0.21)
        let qualified=try XCTUnwrap(rows.last(where:{$0["phase"]=="qualifiedDrawable"}))
        XCTAssertEqual(qualified["tapID"],intent.id.uuidString)
        XCTAssertEqual(qualified["attemptID"],retry.uuidString)
        XCTAssertEqual(qualified["mediaGeneration"],media)
        XCTAssertEqual(qualified["nativeAttemptID"],newNative)
        XCTAssertEqual(qualified["networkGeneration"],"10")
        XCTAssertNil(qualified["rawFirstDrawableMs"])
        XCTAssertNil(qualified["rawAfterReadyDrawableMs"])
        XCTAssertEqual(qualified["presentationEvidence"],"postAdvanceMetalDrawableUpperBound")
        XCTAssertFalse(ledger.active(intent,attempt:retry))
    }

    func testStartupDrawableQualificationSeedBaselineNeverAdvancesAloneAndRequiresStrictProgression() {
        var q=StartupDrawableQualification()
        XCTAssertFalse(q.seedBaseline(position:0,videoReady:false))
        XCTAssertNil(q.baseline)
        XCTAssertFalse(q.seedBaseline(position:.nan,videoReady:true))
        XCTAssertFalse(q.seedBaseline(position:-0.1,videoReady:true))
        XCTAssertNil(q.baseline)

        XCTAssertTrue(q.seedBaseline(position:0.0,videoReady:true))
        XCTAssertEqual(q.baseline,0.0)
        XCTAssertNil(q.advancingAt)
        XCTAssertFalse(q.seedBaseline(position:0.5,videoReady:true),"existing baseline must not be overwritten")

        // Repeated or <=1ms stalled positions never qualify.
        XCTAssertFalse(q.observe(position:0.0,videoReady:true,at:10.01))
        XCTAssertFalse(q.observe(position:0.001,videoReady:true,at:10.02))
        XCTAssertFalse(q.observe(position:0.033,videoReady:false,at:10.03))
        XCTAssertNil(q.advancingAt)

        // First strictly advancing post-unpause sample (> baseline + 0.001) qualifies immediately.
        XCTAssertTrue(q.observe(position:0.033,videoReady:true,at:10.04))
        XCTAssertEqual(q.advancingAt,10.04)
        XCTAssertFalse(q.observe(position:0.066,videoReady:true,at:10.05))
        XCTAssertFalse(q.seedBaseline(position:0.0,videoReady:true))

        // Clock reset below seeded non-zero baseline lowers baseline without advancing.
        var reset=StartupDrawableQualification()
        XCTAssertTrue(reset.seedBaseline(position:0.042,videoReady:true))
        XCTAssertFalse(reset.observe(position:0.042,videoReady:true,at:20.01))
        XCTAssertFalse(reset.observe(position:0.0,videoReady:true,at:20.02))
        XCTAssertEqual(reset.baseline,0.0)
        XCTAssertNil(reset.advancingAt)
        XCTAssertTrue(reset.observe(position:0.017,videoReady:true,at:20.03))
        XCTAssertEqual(reset.advancingAt,20.03)
    }


    func testDeclaredAudioPlannerKeepsCleanRoutesAheadOfPCDNAndAvoidsPreflightSerialization() async {
        let scope = PlaybackCDNRouteHealthScope(networkClass: "wifi", networkGeneration: 91)
        let cleanPrimary = URL(string: "https://upos-sz-mirrorali.bilivideo.com/upgcxcode/01/audio.m4s?sig=clean-a")!
        let pcdn302 = URL(string: "https://upos-sz-302ppio.bilivideo.com/upgcxcode/01/audio.m4s?sig=pcdn-b")!
        let demotedClean = URL(string: "https://upos-sz-mirrorhw.bilivideo.com/upgcxcode/01/audio.m4s?sig=clean-c")!
        let excludedMCDN = URL(string: "https://xy1x2x3x4xy.mcdn.bilivideo.cn:4483/v1/resource/audio.m4s?sig=mcdn-d")!
        let confirmedFailed = URL(string: "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/01/audio.m4s?sig=failed-e")!
        let stream = DASHStream(
            id: 30280,
            url: cleanPrimary,
            backupURLs: [pcdn302, demotedClean, excludedMCDN, confirmedFailed],
            bandwidth: 128_000,
            codecs: "mp4a.40.2")

        let plan = MPVDeclaredAudioCandidatePlanner.plan(
            selectedStream: stream,
            selectedURL: cleanPrimary,
            advertised: [stream],
            isAutomaticSelection: true,
            scope: scope,
            knownFailedHosts: ["upos-sz-mirrorcos.bilivideo.com"],
            softDemotedHosts: ["upos-sz-mirrorhw.bilivideo.com"],
            preferredHealthyVideoHost: nil,
            healthSummary: { host, _ in .empty(host: host) },
            isCellularNetwork: false,
            excludeBiliMCDN: true)

        XCTAssertEqual(plan.runnableURLs, [cleanPrimary, demotedClean, pcdn302])
        XCTAssertEqual(plan.knownFailedURLs, [confirmedFailed])
        XCTAssertEqual(plan.sameSpecRunnableCount, 3)
        XCTAssertTrue(plan.compatibilityFallbackStreamIDs.isEmpty)

        final class CleanWaveBarrier: @unchecked Sendable {
            private let lock = NSLock()
            private var started: [URL] = []
            private var cleanEntered = 0
            private var waiter: CheckedContinuation<Void, Never>?

            func recordStart(_ url: URL) {
                lock.withLock { started.append(url) }
            }

            func awaitBothCleanRoutesEntered() async -> Bool {
                let alreadyReady: Bool = lock.withLock {
                    cleanEntered += 1
                    if cleanEntered >= 2 {
                        let pending = waiter
                        waiter = nil
                        pending?.resume()
                        return true
                    }
                    return false
                }
                if alreadyReady { return true }
                await withTaskCancellationHandler {
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        let resumeNow: Bool = lock.withLock {
                            if cleanEntered >= 2 || Task.isCancelled { return true }
                            waiter = continuation
                            return false
                        }
                        if resumeNow { continuation.resume() }
                    }
                } onCancel: {
                    let pending = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                        let current = waiter
                        waiter = nil
                        return current
                    }
                    pending?.resume()
                }
                return lock.withLock { cleanEntered >= 2 }
            }

            func snapshot() -> (started: [URL], bothEntered: Bool) {
                lock.withLock { (started, cleanEntered >= 2) }
            }
        }

        let barrier = CleanWaveBarrier()
        let outcome = await MPVAudioStartupPrecheck.run(
            runnableURLs: plan.runnableURLs,
            knownFailedURLs: plan.knownFailedURLs,
            budgetSeconds: 0.42,
            excludeBiliMCDN: true,
            probe: { url in
                barrier.recordStart(url)
                if url == cleanPrimary {
                    _ = await barrier.awaitBothCleanRoutesEntered()
                    return .httpFailure(host: url.host?.lowercased() ?? "unknown", statusCode: 302)
                }
                if url == demotedClean {
                    _ = await barrier.awaitBothCleanRoutesEntered()
                    return .playable
                }
                return .playable
            })

        let observed = barrier.snapshot()
        XCTAssertTrue(observed.bothEntered, "demoted clean route must launch concurrently with the clean wave")
        XCTAssertEqual(outcome.audioFiles, [demotedClean.absoluteString])
        XCTAssertFalse(outcome.allConfirmedUnavailable)
        XCTAssertFalse(observed.started.contains(pcdn302))
        XCTAssertFalse(observed.started.contains(excludedMCDN))
        XCTAssertFalse(observed.started.contains(confirmedFailed))
    }

    func testDeclaredAudioPlannerOrdersTrustedCleanRoutesByHealthScoreAndPreservesManualPinning() {
        let scope = PlaybackCDNRouteHealthScope(networkClass: "wifi", networkGeneration: 92)
        let videoHost = URL(string: "https://upos-sz-mirrorbd.bilivideo.com/upgcxcode/02/audio.m4s?sig=v")!
        let trustedSlow = URL(string: "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/02/audio.m4s?sig=slow")!
        let trustedTieA = URL(string: "https://upos-sz-mirrorhw.bilivideo.com/upgcxcode/02/audio.m4s?sig=tie-a")!
        let trustedTieB = URL(string: "https://upos-sz-mirrorali.bilivideo.com/upgcxcode/02/audio.m4s?sig=tie-b")!
        let unprovenClean = URL(string: "https://upos-sz-mirrorhwb.bilivideo.com/upgcxcode/02/audio.m4s?sig=neutral")!
        let degradedClean = URL(string: "https://upos-sz-mirrorcosb.bilivideo.com/upgcxcode/02/audio.m4s?sig=degraded")!
        let pcdnQuery = URL(string: "https://upos-sz-mirrorcoso1.bilivideo.com/upgcxcode/02/audio.m4s?os=mcdn&sig=pcdn")!
        let stream = DASHStream(
            id: 30280,
            url: trustedSlow,
            backupURLs: [pcdnQuery, degradedClean, trustedTieA, unprovenClean, trustedTieB, videoHost],
            bandwidth: 128_000,
            codecs: "mp4a.40.2")

        func trusted(_ host: String, score: Double) -> PlaybackCDNRouteHealthSummary {
            PlaybackCDNRouteHealthSummary(
                host: host, trustedSamples: 5, recentFailures: 0, goodStartups: 5, slowStartups: 0,
                bufferingEvents: 0, recentBufferingEvents: 0, averageStartupMilliseconds: 150,
                score: score, isDegraded: false, isTrustedCandidate: true, totalFailures: 0)
        }
        let healthByHost: [String: PlaybackCDNRouteHealthSummary] = [
            "upos-sz-mirrorbd.bilivideo.com": trusted("upos-sz-mirrorbd.bilivideo.com", score: 250.0),
            "upos-sz-mirrorcos.bilivideo.com": trusted("upos-sz-mirrorcos.bilivideo.com", score: 420.0),
            "upos-sz-mirrorhw.bilivideo.com": trusted("upos-sz-mirrorhw.bilivideo.com", score: 120.005),
            "upos-sz-mirrorali.bilivideo.com": trusted("upos-sz-mirrorali.bilivideo.com", score: 120.000),
            "upos-sz-mirrorcosb.bilivideo.com": PlaybackCDNRouteHealthSummary(
                host: "upos-sz-mirrorcosb.bilivideo.com", trustedSamples: 4, recentFailures: 2, goodStartups: 2,
                slowStartups: 0, bufferingEvents: 0, recentBufferingEvents: 0, averageStartupMilliseconds: 600,
                score: 900.0, isDegraded: true, isTrustedCandidate: true, totalFailures: 2),
        ]

        let plan = MPVDeclaredAudioCandidatePlanner.plan(
            selectedStream: stream,
            selectedURL: trustedSlow,
            advertised: [stream],
            isAutomaticSelection: true,
            scope: scope,
            knownFailedHosts: [],
            preferredHealthyVideoHost: "upos-sz-mirrorbd.bilivideo.com",
            healthSummary: { host, _ in healthByHost[host.lowercased()] ?? .empty(host: host) },
            isCellularNetwork: false,
            excludeBiliMCDN: true)

        XCTAssertEqual(
            plan.runnableURLs,
            [videoHost, trustedTieA, trustedTieB, trustedSlow, unprovenClean, degradedClean, pcdnQuery])

        let manual = MPVDeclaredAudioCandidatePlanner.plan(
            selectedStream: stream,
            selectedURL: trustedSlow,
            advertised: [stream],
            isAutomaticSelection: false,
            scope: scope,
            knownFailedHosts: [],
            preferredHealthyVideoHost: "upos-sz-mirrorbd.bilivideo.com",
            healthSummary: { host, _ in healthByHost[host.lowercased()] ?? .empty(host: host) },
            isCellularNetwork: false,
            excludeBiliMCDN: true)

        XCTAssertEqual(manual.runnableURLs, [trustedSlow])
        XCTAssertTrue(manual.knownFailedURLs.isEmpty)

        // Both routes have trustworthy health, but the explicitly requested
        // backup has the worse (higher) score. Preserve backup-first ordering.
        let backupPreferredStream = DASHStream(
            id: 30280, url: trustedTieB, backupURLs: [trustedSlow],
            bandwidth: 128_000, codecs: "mp4a.40.2")
        func trustedPair(prefersBackup: Bool) -> [URL] {
            MPVDeclaredAudioCandidatePlanner.plan(
                selectedStream: backupPreferredStream,
                selectedURL: prefersBackup ? trustedSlow : trustedTieB,
                advertised: [backupPreferredStream],
                isAutomaticSelection: true,
                scope: scope,
                knownFailedHosts: [],
                preferredHealthyVideoHost: nil,
                prefersBackupAudioURL: prefersBackup,
                healthSummary: { host, _ in healthByHost[host.lowercased()] ?? .empty(host: host) },
                isCellularNetwork: false,
                excludeBiliMCDN: true).runnableURLs
        }
        XCTAssertEqual(trustedPair(prefersBackup: false), [trustedTieB, trustedSlow])
        XCTAssertEqual(trustedPair(prefersBackup: true), [trustedSlow, trustedTieB])
    }
}
