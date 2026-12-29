import Foundation
import XCTest
#if os(macOS)
@testable import CiliciliMac
#else
@testable import bili
#endif

final class MPVAudioRelayBindingExperimentTests:XCTestCase {
    private typealias Binding=MPVAudioRelayBindingExperiment
    private typealias State=SharedAudioStartupState

    func testOrdinaryAudioInspectionPreservesNativeGetterOrderAndReducerEffects() {
        let load = DispatchTime(uptimeNanoseconds: 10_000_000_000)
        let now = load + 1
        let readyState: State = {
            var state = State()
            state.begin(mediaURL: "video", primary: "a", deferred: nil,
                fallback: ["b"], outerBudget: 6.7, isPrimary: true)
            state.loadStart = load
            _ = state.reduce(.fileLoaded(selected: true, now: now))
            return state
        }()
        func check(_ input: State, time: DispatchTime, path: Bool, ready: Bool, selected: Bool,
            expectedReads: [String], expectedEffect: State.Effect?,
            file: StaticString = #filePath, line: UInt = #line) {
            var reads = [String]()
            var liveState = input
            let snapshot = liveState
            let event = snapshot.inspectOrdinaryAudio(now: time,
                pathMatches: { media in
                    // Exercise a callback which reads the live owner as in native adapters,
                    // without passing an inout reference to that owner.
                    XCTAssertEqual(media, liveState.mediaURL, file: file, line: line)
                    reads.append("path"); return path
                },
                exactReady: { url in
                    XCTAssertEqual(url, liveState.expectedURL, file: file, line: line)
                    reads.append("exact"); return ready
                },
                audioSelected: { reads.append("selected"); return selected })
            let effect = event.map { liveState.reduce($0) }
            XCTAssertEqual(effect, expectedEffect, file: file, line: line)
            XCTAssertEqual(reads, expectedReads, file: file, line: line)
        }
        check(State(), time: now, path: true, ready: true, selected: true,
            expectedReads: [], expectedEffect: nil)
        check(readyState, time: now, path: false, ready: true, selected: true,
            expectedReads: ["path"], expectedEffect: .wait)
        check(readyState, time: now, path: true, ready: false, selected: false,
            expectedReads: ["path", "exact"], expectedEffect: .wait)
        check(readyState, time: now, path: true, ready: true, selected: false,
            expectedReads: ["path", "exact"], expectedEffect: .ready(url: "a", primary: true))
        check(readyState, time: now + 1, path: true, ready: false, selected: false,
            expectedReads: ["path", "exact", "selected"], expectedEffect: .retry(url: "a", reason: "noTrack"))
        check(readyState, time: now + 1, path: true, ready: false, selected: true,
            expectedReads: ["path", "exact", "selected"], expectedEffect: .retry(url: "a", reason: "noSampleRate"))
        guard let deadline = readyState.deadline else { return XCTFail("missing deadline") }
        check(readyState, time: deadline, path: true, ready: true, selected: true,
            expectedReads: [], expectedEffect: .exhausted(url: "a", reason: "timeout"))

        var pending = State()
        pending.begin(mediaURL: "video", primary: nil, deferred: "a", fallback: ["b"],
            outerBudget: 6.7, isPrimary: true)
        pending.loadStart = load
        _ = pending.reduce(.fileLoaded(selected: false, now: now))
        let command = pending.nextCommand()
        _ = pending.reduce(.deferredSubmit(id: command, status: 0, now: now, verifiedBackup: nil))
        check(pending, time: now + 0.1, path: true, ready: true, selected: true,
            expectedReads: [], expectedEffect: .wait)
    }

    private struct Fixture {
        let upstream:String
        let backup:String
        let token:URL
        let owner:Binding.Owner
        let receipt:SharedAudioAttemptReceipt
        let now:DispatchTime
    }
    private func fixture() throws -> Fixture {
        let upstream="https://upos-sz-mirrorali.bilivideo.com/fixture?sig=one"
        let backup="https://upos-sz-mirrorhw.bilivideo.com/fixture?sig=two"
        let track=try JSONDecoder().decode(DASHStream.self,from:JSONSerialization.data(withJSONObject:[
            "id":30280,"baseUrl":upstream,"backupUrl":[backup],"codecs":"mp4a.40.2","bandwidth":192000]))
        let attempt=UUID()
        let scope=MPVStableVideoRangeRelayScope(sessionID:attempt.uuidString,accountScope:"fixture-account",
            representationID:"audio-30280",approvedURLs:[URL(string:upstream)!])
        let context=PlaybackSourceContextScope(accountScope:"fixture-account",networkGeneration:8,probeConfiguration:"fixture-auto")
        let owner=Binding.Owner(attempt:.desktop(attempt),seekEpoch:0,mediaBVID:"fixture",cid:42,
            sourceScope:context,relayScope:scope,selectedAudio:track,reusableUntil:Date().addingTimeInterval(120))
        let token=URL(string:"http://127.0.0.1:8080/mpv-audio/fixture-token.m4s")!
        return .init(upstream:upstream,backup:backup,token:token,owner:owner,
            receipt:.init(admitted:[URL(string:upstream)!,URL(string:backup)!]),now:.now())
    }
    private func initial(_ f:Fixture,outerBudget:TimeInterval=6.7)->State {
        var state=State()
        state.begin(mediaURL:"fixture-video",primary:nil,deferred:f.upstream,
            fallback:[f.backup],outerBudget:outerBudget,isPrimary:true,receipt:f.receipt)
        state.loadStart=f.now
        XCTAssertEqual(state.reduce(.fileLoaded(selected:false,now:f.now+0.01)),.attachDeferred(f.upstream))
        return state
    }
    private func begin(_ state:inout State,_ f:Fixture)->UInt64 {
        let effect=state.beginExperimentalRelay(owner:f.owner,current:f.owner,token:f.token,now:f.now+0.01,
            enabled:true,authorizesAudioToken:{url,owner in url==f.token && owner==f.owner})
        guard case .submitLocal(let token,let id)=effect else{XCTFail("Expected local submit");return 0}
        XCTAssertEqual(token,f.token)
        XCTAssertEqual(state.expectedURL,f.upstream)
        return id
    }
    private func relay(_ state:inout State,_ event:State.RelayEvent,_ f:Fixture,id:UInt64,
        elapsed:TimeInterval=0.1,current:Binding.Owner?=nil,matches:Bool=true,authorized:Bool=true)->State.RelayEffect {
        state.reduceExperimentalRelay(event,id:id,now:f.now+elapsed,current:current ?? f.owner,mediaMatches:matches,
            matchesCurrentToken:{url,owner in authorized && url==f.token && owner==f.owner})
    }
    private func assertNoRawFailure(_ state:State,file:StaticString=#filePath,line:UInt=#line) {
        XCTAssertTrue(state.attemptReceipt?.exactFailedURLs.isEmpty==true,file:file,line:line)
        XCTAssertTrue(state.attemptReceipt?.nativeSubmittedURLs.isEmpty==true,file:file,line:line)
        XCTAssertFalse(state.attemptReceipt?.hasExhaustedEligible==true,file:file,line:line)
    }
    func testDefaultOffAndBindingAdmissionRequiresRealExactAuthorizedWinner() throws {
        let f=try fixture()
        var state=initial(f)
        XCTAssertEqual(state.beginExperimentalRelay(owner:f.owner,current:f.owner,token:f.token,now:f.now+0.01,
            authorizesAudioToken:{_,_ in true}),.ignore)
        XCTAssertNil(Binding.admit(owner:f.owner,current:f.owner,upstreamRaw:f.backup,nativeURL:f.token,
            commandID:10,receipt:f.receipt,authorizesAudioToken:{_,_ in true}))
        XCTAssertNil(Binding.admit(owner:f.owner,current:f.owner,upstreamRaw:f.upstream,nativeURL:f.token,
            commandID:10,receipt:f.receipt,authorizesAudioToken:{_,_ in false}))
        XCTAssertEqual(state.reduce(.deferredSubmit(id:state.nextCommandID+1,status:0,now:f.now+0.1,verifiedBackup:nil)),.wait)
        XCTAssertEqual(state.attemptReceipt?.nativeSubmittedURLs,[URL(string:f.upstream)!])
    }

    func testSynchronousNotEnqueuedRetriesRawOnceWithinOriginalDeadlineAndKeepsBackup() throws {
        let f=try fixture();var state=initial(f,outerBudget:2)
        let local=begin(&state,f)
        XCTAssertEqual(relay(&state,.submit(status:-12),f,id:local,elapsed:1.8),
            .submitOriginalDirect(raw:f.upstream,id:local+1))
        assertNoRawFailure(state)
        XCTAssertEqual(state.remaining,[f.backup])
        XCTAssertEqual(state.deadline,f.now+2)
        XCTAssertEqual(state.reduce(.check(now:f.now+1.81,mediaMatches:true,exactReady:false,selected:false)),.ignore)
        XCTAssertEqual(state.reduce(.deferredSubmit(id:local,status:0,now:f.now+1.82,verifiedBackup:nil)),.ignore)
        XCTAssertEqual(state.reduce(.deferredSubmit(id:local+1,status:0,now:f.now+1.83,verifiedBackup:nil)),.wait)
        XCTAssertEqual(state.attemptReceipt?.nativeSubmittedURLs,[URL(string:f.upstream)!])
        XCTAssertEqual(state.deadline,f.now+2)
        _=state.reduce(.commandReply(id:local+1,status:0,now:f.now+1.95,verifiedBackup:nil,policy:.preserveRecordedReason))
        XCTAssertEqual(state.deadline,f.now+2) // no extra grace/outer budget
        XCTAssertEqual(state.reduce(.check(now:f.now+2.01,mediaMatches:true,exactReady:true,selected:true)),
            .exhausted(url:f.upstream,reason:"timeout"))
        XCTAssertTrue(state.attemptReceipt?.exactFailedURLs.isEmpty==true)
    }

    func testNegativeActualACKRequiresCompleteEmptyInventoryBeforeDirectRetry() throws {
        let f=try fixture();var state=initial(f);let local=begin(&state,f)
        XCTAssertEqual(relay(&state,.submit(status:0),f,id:local),.wait)
        assertNoRawFailure(state)
        XCTAssertEqual(state.pendingCommand,local)
        // Generic reducer must never terminal-mark the logical raw URL on local failure.
        XCTAssertEqual(state.reduce(.commandReply(id:local,status:-12,now:f.now+0.2,verifiedBackup:nil,
            policy:.preserveRecordedReason)),.ignore)
        XCTAssertEqual(relay(&state,.commandReply(status:-12),f,id:local,elapsed:0.2),
            .awaitExactNegativeRetirement(id:local))
        assertNoRawFailure(state)
        XCTAssertNil(state.pendingCommand)
        XCTAssertEqual(relay(&state,.commandReply(status:-12),f,id:local,elapsed:0.21),.ignore)
        let stale=Binding.Owner(attempt:f.owner.attempt,seekEpoch:1,mediaBVID:f.owner.mediaBVID,cid:f.owner.cid,
            sourceScope:f.owner.sourceScope,relayScope:f.owner.relayScope,selectedAudio:f.owner.selectedAudio,reusableUntil:f.owner.reusableUntil)
        XCTAssertEqual(relay(&state,.negativeRetirement(completeExternalAudioFilenames:[]),f,id:local,current:stale),.ignore)
        XCTAssertEqual(relay(&state,.negativeRetirement(completeExternalAudioFilenames:[]),f,id:local,elapsed:0.3),
            .submitOriginalDirect(raw:f.upstream,id:local+1))
        XCTAssertEqual(relay(&state,.negativeRetirement(completeExternalAudioFilenames:[]),f,id:local),.ignore)
        assertNoRawFailure(state)
        XCTAssertEqual(state.remaining,[f.backup])
    }

    func testNegativeNoInventoryOrAnyResidualExternalTrackRequiresWholeHandleRebuild() throws {
        let f=try fixture()
        for filenames in [nil,[f.token.absoluteString],["other-external-audio"]] as [[String]?] {
            var state=initial(f);let local=begin(&state,f)
            _=relay(&state,.submit(status:0),f,id:local)
            _=relay(&state,.commandReply(status:-12),f,id:local)
            XCTAssertEqual(relay(&state,.negativeRetirement(completeExternalAudioFilenames:filenames),f,id:local),.rebuildInconclusive)
            assertNoRawFailure(state)
            XCTAssertEqual(state.reduce(.deferredSubmit(id:local+1,status:0,now:f.now+0.2,verifiedBackup:nil)),.ignore)
            XCTAssertEqual(relay(&state,.negativeRetirement(completeExternalAudioFilenames:[]),f,id:local),.ignore)
        }
    }

    func testPositiveACKNeedsExactSameTokenSelectedFiniteSampleAndLiveAcceptedOwner() throws {
        let f=try fixture();var state=initial(f);let local=begin(&state,f)
        _=relay(&state,.submit(status:0),f,id:local)
        XCTAssertEqual(relay(&state,.readiness(observedFilename:f.token.absoluteString,selected:true,sampleRate:48_000),f,id:local),.wait)
        _=relay(&state,.commandReply(status:0),f,id:local,elapsed:0.2)
        for observed in [f.upstream,f.token.absoluteString] {
            XCTAssertEqual(relay(&state,.readiness(observedFilename:observed,selected:false,sampleRate:48_000),f,id:local,elapsed:0.25),.wait)
        }
        for sample in [nil,0,.infinity] as [Double?] {
            XCTAssertEqual(relay(&state,.readiness(observedFilename:f.token.absoluteString,selected:true,sampleRate:sample),f,id:local,elapsed:0.25),.wait)
        }
        XCTAssertEqual(relay(&state,.readiness(observedFilename:f.token.absoluteString,selected:true,sampleRate:48_000),
            f,id:local,elapsed:0.25,authorized:false),.wait)
        assertNoRawFailure(state)
        XCTAssertEqual(relay(&state,.readiness(observedFilename:f.token.absoluteString,selected:true,sampleRate:48_000),
            f,id:local,elapsed:0.3),.ready(raw:f.upstream))
        XCTAssertEqual(state.attemptReceipt?.decodedURL,URL(string:f.upstream))
        XCTAssertEqual(state.attemptReceipt?.nativeSubmittedURLs,[URL(string:f.upstream)!])
        XCTAssertFalse(state.attemptReceipt?.nativeSubmittedURLs.contains(f.token)==true)
        XCTAssertTrue(state.attemptReceipt?.exactFailedURLs.isEmpty==true)
        XCTAssertEqual(relay(&state,.readiness(observedFilename:f.token.absoluteString,selected:true,sampleRate:48_000),f,id:local),.ignore)
        XCTAssertEqual(state.acceptedExperimentalRelay?.owner,f.owner)
        XCTAssertEqual(state.acceptedExperimentalRelay?.token,f.token)
        XCTAssertEqual(state.clearAbortIntent(),.rebuildInconclusive)
        XCTAssertEqual(state.acceptedExperimentalRelay?.owner,f.owner) // remains until actual destroy
        XCTAssertFalse(state.attemptReceipt?.isValid==true)
        XCTAssertTrue(state.attemptReceipt?.exactFailedURLs.isEmpty==true)
        state.reset()
        XCTAssertNil(state.acceptedExperimentalRelay)
    }

    func testTimeoutIsAbortIntentOnlyAndPositiveACKMayStillWin() throws {
        let f=try fixture();var state=initial(f);let local=begin(&state,f)
        _=relay(&state,.submit(status:0),f,id:local)
        XCTAssertEqual(relay(&state,.timeout,f,id:local,elapsed:1.8),.abort(id:local))
        XCTAssertEqual(relay(&state,.timeout,f,id:local,elapsed:1.9),.wait)
        XCTAssertEqual(relay(&state,.negativeRetirement(completeExternalAudioFilenames:[]),f,id:local,elapsed:1.9),.ignore)
        assertNoRawFailure(state)
        XCTAssertEqual(relay(&state,.commandReply(status:0),f,id:local,elapsed:2),.wait)
        XCTAssertEqual(relay(&state,.readiness(observedFilename:f.token.absoluteString,selected:true,sampleRate:48_000),
            f,id:local,elapsed:2.1),.ready(raw:f.upstream))
    }

    func testPositiveACKNoSampleOrHardDeadlineIsInconclusiveNeverRawRetry() throws {
        let f=try fixture()
        var state=initial(f);let local=begin(&state,f)
        _=relay(&state,.submit(status:0),f,id:local)
        _=relay(&state,.commandReply(status:0),f,id:local,elapsed:0.2)
        XCTAssertEqual(relay(&state,.readiness(observedFilename:f.token.absoluteString,selected:true,sampleRate:0),
            f,id:local,elapsed:1.2),.rebuildInconclusive)
        assertNoRawFailure(state)
        XCTAssertEqual(relay(&state,.negativeRetirement(completeExternalAudioFilenames:[]),f,id:local),.ignore)
        var hung=initial(f);let hungID=begin(&hung,f)
        _=relay(&hung,.submit(status:0),f,id:hungID)
        XCTAssertEqual(relay(&hung,.timeout,f,id:hungID,elapsed:6.8),.rebuildInconclusive)
        assertNoRawFailure(hung)
    }

    func testWholeHandleRawReplacementInheritsAbsoluteDeadlineAndCannotTrialSecondLocalToken() throws {
        let f=try fixture()
        var rebuilt=initial(f)
        rebuilt.constrainExperimentalRawRebuild(to:f.now+2)
        XCTAssertEqual(rebuilt.beginExperimentalRelay(owner:f.owner,current:f.owner,token:f.token,
            now:f.now+0.1,enabled:true,authorizesAudioToken:{_,_ in true}),.ignore)
        let direct=rebuilt.nextCommand()
        XCTAssertEqual(rebuilt.reduce(.deferredSubmit(id:direct,status:0,now:f.now+1.7,verifiedBackup:nil)),.wait)
        XCTAssertEqual(rebuilt.deadline,f.now+2)
        _=rebuilt.reduce(.commandReply(id:direct,status:0,now:f.now+1.9,verifiedBackup:nil,policy:.preserveRecordedReason))
        XCTAssertEqual(rebuilt.deadline,f.now+2)
        XCTAssertEqual(rebuilt.reduce(.check(now:f.now+2.01,mediaMatches:true,exactReady:true,selected:true)),
            .exhausted(url:f.upstream,reason:"timeout"))
        XCTAssertFalse(rebuilt.attemptReceipt?.hasExhaustedEligible==true)
    }

    func testSeekOwnerInvalidationCannotConsumeLateACKOrReservedDirectCommand() throws {
        let f=try fixture()
        var state=initial(f);let local=begin(&state,f)
        _=relay(&state,.submit(status:0),f,id:local)
        XCTAssertEqual(state.invalidateExperimentalRelayOwner(),.rebuildInconclusive)
        XCTAssertFalse(state.attemptReceipt?.isValid==true)
        XCTAssertEqual(relay(&state,.commandReply(status:-12),f,id:local),.ignore)
        XCTAssertEqual(state.reduce(.deferredSubmit(id:local+1,status:0,now:f.now+0.3,verifiedBackup:nil)),.ignore)

        var reserved=initial(f);let local2=begin(&reserved,f)
        _=relay(&reserved,.submit(status:-12),f,id:local2)
        XCTAssertEqual(reserved.clearAbortIntent(),.rebuildInconclusive)
        XCTAssertEqual(reserved.reduce(.deferredSubmit(id:local2+1,status:0,now:f.now+0.3,verifiedBackup:nil)),.ignore)
        XCTAssertFalse(reserved.attemptReceipt?.isValid==true)
    }

    func testPositiveLocalReplyOpensImmediateReadinessInspectionWithoutWeakeningGate() throws {
        let f=try fixture()
        var state=initial(f);let local=begin(&state,f)
        XCTAssertFalse(state.shouldInspectExperimentalRelayAfterReply(id:local,effect:.wait))
        XCTAssertEqual(relay(&state,.submit(status:0),f,id:local),.wait)
        XCTAssertFalse(state.shouldInspectExperimentalRelayAfterReply(id:local,effect:.wait))

        let replyEffect=relay(&state,.commandReply(status:0),f,id:local,elapsed:0.05)
        XCTAssertEqual(replyEffect,.wait)
        XCTAssertFalse(state.shouldInspectExperimentalRelayAfterReply(id:local+1,effect:replyEffect))
        XCTAssertTrue(state.shouldInspectExperimentalRelayAfterReply(id:local,effect:replyEffect))

        // Immediate inspection after positive ACK still requires selected + finite positive sample rate + live owner.
        XCTAssertEqual(relay(&state,.readiness(observedFilename:f.token.absoluteString,selected:true,sampleRate:0),
            f,id:local,elapsed:0.05),.wait)
        XCTAssertEqual(relay(&state,.readiness(observedFilename:f.token.absoluteString,selected:false,sampleRate:48_000),
            f,id:local,elapsed:0.05),.wait)
        XCTAssertEqual(relay(&state,.readiness(observedFilename:f.token.absoluteString,selected:true,sampleRate:48_000),
            f,id:local,elapsed:0.05,authorized:false),.wait)
        XCTAssertEqual(relay(&state,.readiness(observedFilename:f.token.absoluteString,selected:true,sampleRate:48_000),
            f,id:local,elapsed:0.05),.ready(raw:f.upstream))
        XCTAssertFalse(state.shouldInspectExperimentalRelayAfterReply(id:local,effect:.wait))

        var failed=initial(f);let failedID=begin(&failed,f)
        _=relay(&failed,.submit(status:0),f,id:failedID)
        let negEffect=relay(&failed,.commandReply(status:-12),f,id:failedID,elapsed:0.05)
        XCTAssertEqual(negEffect,.awaitExactNegativeRetirement(id:failedID))
        XCTAssertFalse(failed.shouldInspectExperimentalRelayAfterReply(id:failedID,effect:negEffect))
        XCTAssertFalse(failed.shouldInspectExperimentalRelayAfterReply(id:failedID,effect:.wait))
    }
}
