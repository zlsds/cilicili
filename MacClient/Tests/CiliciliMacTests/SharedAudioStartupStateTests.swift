import XCTest
@testable import CiliciliMac

/// Expected traces preserve native readiness/ACK/deadline invariants. The
/// 1155 reducer already waits on a pending ACK and may abort the exact owned
/// initial command even without a verified backup; both cases are asserted
/// separately below. No SDK handles, sockets, or user media.
func sharedAudioStartupTraceFixtures(_ check: (Bool, String) -> Void) {
    typealias State = SharedAudioStartupState
    let t=DispatchTime(uptimeNanoseconds:10_000_000_000)
    func legacyDeadline(_ load:DispatchTime,_ now:DispatchTime,_ backups:Bool,
                        _ floor:DispatchTime?=nil,_ outer:TimeInterval=6.7)->DispatchTime {
        let target=load+MPVAudioRecoveryTiming.totalFromLoad
        let grace=now+MPVAudioRecoveryTiming.minimumPostFileLoadedGrace(hasBackup:backups)
        if let floor {return max(min(max(target,grace),load+outer),floor)}
        return max(target,grace)
    }
    var s=State()
    func expect(_ actual:State.Effect,_ wanted:State.Effect,_ label:String){check(actual==wanted,label)}
    expect(s.reduce(.fileLoaded(selected:true,now:t)),.ignore,"no external gate")
    check(!s.needsFileLoadedSelection,"inactive skips MPV read")
    for backup in [false,true] {
        let now=t+1,deadline=legacyDeadline(t,now,backup)
        s.begin(mediaURL:"video",primary:"a",deferred:nil,fallback:backup ? ["b"]:[],outerBudget:6.7,isPrimary:true)
        s.loadStart=t
        check(s.needsFileLoadedSelection,"sync first FILE_LOADED samples selected")
        expect(s.reduce(.fileLoaded(selected:true,now:now)),.armDeadline(deadline),"sync file/deadline")
        check(s.nextCheck==now+MPVAudioRecoveryTiming.primaryVerification,"sync grace")
        check(!s.needsFileLoadedSelection,"duplicate FILE_LOADED skips MPV read")
        check(!s.needsFailureSelection(now:now,mediaMatches:true,exactReady:false),"verification grace skips read")
        check(!s.needsFailureSelection(now:deadline,mediaMatches:true,exactReady:false),"hard deadline skips read")
        check(!s.needsFailureSelection(now:now+1,mediaMatches:false,exactReady:false),"foreign path skips read")
        check(!s.needsFailureSelection(now:now+1,mediaMatches:true,exactReady:true),"ready skips read")
        check(s.needsFailureSelection(now:now+1,mediaMatches:true,exactReady:false),"expired grace needs failure classification")
        expect(s.reduce(.check(now:now,mediaMatches:false,exactReady:true,selected:true)),.wait,"foreign path")
        expect(s.reduce(.check(now:now,mediaMatches:true,exactReady:false,selected:true)),.wait,"not decoded")
        expect(s.reduce(.check(now:now+0.1,mediaMatches:true,exactReady:true,selected:true)),.ready(url:"a",primary:true),"strict ready bypasses remaining grace")
        expect(s.reduce(.check(now:deadline,mediaMatches:true,exactReady:true,selected:true)),.exhausted(url:"a",reason:"timeout"),"inclusive hard deadline")
        s.markReady()
        expect(s.reduce(.check(now:now,mediaMatches:true,exactReady:true,selected:true)),.ignore,"ready gate closed")
        s.reset()
    }
    s.begin(mediaURL:"video",primary:"a",deferred:nil,fallback:["b"],outerBudget:6.7,isPrimary:true)
    s.loadStart=t
    expect(s.reduce(.fileLoaded(selected:false,now:t+1)),.armDeadline(legacyDeadline(t,t+1,true)),"no selected track arms normal deadline")
    check(!s.needsFailureSelection(now:t+1,mediaMatches:true,exactReady:false),"known noTrack reason skips duplicate read")
    expect(s.reduce(.check(now:t+1,mediaMatches:true,exactReady:false,selected:false)),.retry(url:"a",reason:"noTrack"),"noTrack immediate alternate")
    s.begin(mediaURL:"video",primary:nil,deferred:"a",fallback:["a","c","b"],outerBudget:6.7,isPrimary:true)
    s.loadStart=t
    check(s.remaining==["c","b"],"drop deferred primary duplicate")
    check(!s.needsFileLoadedSelection,"deferred FILE_LOADED does not query selected")
    expect(s.reduce(.fileLoaded(selected:false,now:t+1)),.attachDeferred("a"),"deferred exact media")
    expect(s.reduce(.fileLoaded(selected:false,now:t+1)),.ignore,"fileloaded duplicate")
    let command=s.nextCommand()
    expect(s.reduce(.deferredSubmit(id:command,status:0,now:t+1,verifiedBackup:nil)),.wait,"deferred receipt waits for reply")
    check(!s.needsFailureSelection(now:t+1.1,mediaMatches:true,exactReady:false),"pending ACK skips read")
    expect(s.reduce(.check(now:t+1.1,mediaMatches:true,exactReady:true,selected:true)),.wait,"pending cannot ready before exact ACK")
    expect(s.reduce(.commandReply(id:command+1,status:0,now:t+1.2,verifiedBackup:nil,policy:.preserveTimeoutOnly)),.ignore,"stale command")
    let timeout=t+2.7
    let originalDeadline=s.deadline
    check(originalDeadline==legacyDeadline(t,t+1,true,t+1+MPVAudioRecoveryTiming.attachCommandTimeout),"initial submit established original bounded deadline")
    expect(s.reduce(.initialTimeout(id:command,now:timeout,verifiedBackup:nil)),.abort(id:command,deadline:nil,failedURL:nil),"timeout without verified backup requests abort without failure")
    check(s.deadline==originalDeadline,"abort does not extend established deadline")
    check(s.remaining==["c","b"],"unverified backup order unchanged")
    expect(s.reduce(.initialTimeout(id:command,now:timeout,verifiedBackup:"b")),.ignore,"duplicate abort cannot reorder pending candidates")
    check(s.remaining==["c","b"],"duplicate abort leaves original backup order")
    expect(s.reduce(.commandReply(id:command,status:0,now:timeout+0.01,verifiedBackup:nil,policy:.preserveTimeoutOnly)),.receipt(failedURL:nil,reason:nil,disposeLease:false,deadline:nil),"successful reply wins no-backup abort race")
    // A fresh initial timeout may promote a verified backup before aborting;
    // this is a separate command, not a second abort of the previous owner.
    s.begin(mediaURL:"video",primary:nil,deferred:"a",fallback:["c","b"],outerBudget:6.7,isPrimary:true)
    s.loadStart=t
    expect(s.reduce(.fileLoaded(selected:false,now:t+1)),.attachDeferred("a"),"verified backup fixture starts fresh command")
    let verifiedCommand=s.nextCommand()
    check(verifiedCommand>command,"fresh command has new ownership")
    expect(s.reduce(.deferredSubmit(id:verifiedCommand,status:0,now:t+1,verifiedBackup:nil)),.wait,"verified backup fixture waits for ACK")
    let verifiedDeadline=s.deadline
    expect(s.reduce(.initialTimeout(id:verifiedCommand,now:timeout,verifiedBackup:"b")),.abort(id:verifiedCommand,deadline:nil,failedURL:nil),"abort verified backup without failure")
    check(s.deadline==verifiedDeadline && verifiedDeadline != nil,"verified-backup abort retains existing deadline")
    check(s.remaining==["b","c"],"promote verified backup")
    expect(s.reduce(.commandReply(id:verifiedCommand,status:0,now:timeout+0.01,verifiedBackup:nil,policy:.preserveTimeoutOnly)),.receipt(failedURL:nil,reason:nil,disposeLease:false,deadline:nil),"successful reply wins abort race")
    expect(s.reduce(.check(now:timeout+0.02,mediaMatches:true,exactReady:true,selected:true)),.ready(url:"a",primary:true),"success retained primary")
    s.begin(mediaURL:"video",primary:nil,deferred:"a",fallback:["c","b"],outerBudget:6.7,isPrimary:true)
    s.loadStart=t
    _=s.reduce(.fileLoaded(selected:false,now:t+1))
    let cmd2=s.nextCommand()
    check(cmd2>verifiedCommand,"command IDs monotonic across media")
    _=s.reduce(.deferredSubmit(id:cmd2,status:0,now:t+1,verifiedBackup:nil))
    _=s.reduce(.initialTimeout(id:cmd2,now:timeout,verifiedBackup:"b"))
    expect(s.reduce(.commandReply(id:cmd2,status:-1,now:timeout+0.01,verifiedBackup:"b",policy:.preserveRecordedReason)),.receipt(failedURL:"a",reason:"timeout",disposeLease:true,deadline:nil),"negative reply after abort records exact primary")
    expect(s.reduce(.check(now:timeout+0.02,mediaMatches:true,exactReady:false,selected:false)),.retry(url:"a",reason:"timeout"),"retry after negative receipt")
    let cmd3=s.nextCommand()
    s.commitBackup(remaining:["c"],nextID:cmd3,attachedURL:"b",command:cmd3)
    check(s.expectedURL=="b" && !s.isPrimary,"backup identity")
    expect(s.reduce(.check(now:timeout+0.03,mediaMatches:true,exactReady:true,selected:true)),.wait,"attachment ACK required")
    expect(s.reduce(.commandReply(id:cmd2,status:0,now:timeout+0.04,verifiedBackup:nil,policy:.preserveTimeoutOnly)),.ignore,"old ACK ignored")
    expect(s.reduce(.commandReply(id:cmd3,status:0,now:timeout+0.05,verifiedBackup:nil,policy:.preserveTimeoutOnly)),.receipt(failedURL:nil,reason:nil,disposeLease:false,deadline:nil),"backup succeeds")
    expect(s.reduce(.check(now:timeout+0.06,mediaMatches:true,exactReady:true,selected:true)),.ready(url:"b",primary:false),"verified backup")
    s.begin(mediaURL:"new",primary:nil,deferred:"fresh",fallback:["d"],outerBudget:17,isPrimary:true)
    s.loadStart=t
    _=s.reduce(.fileLoaded(selected:false,now:t+8))
    let cmd4=s.nextCommand()
    let rejected=t+8
    let rejectedFloor=rejected+MPVAudioRecoveryTiming.attachCommandTimeout+MPVAudioRecoveryTiming.backupVerification
    expect(s.reduce(.deferredSubmit(id:cmd4,status:-4,now:rejected,verifiedBackup:nil)),.receipt(failedURL:"fresh",reason:"err=-4",disposeLease:true,deadline:legacyDeadline(t,rejected,true,rejectedFloor,17)),"HDR deferred submit rejection")
    expect(s.reduce(.check(now:rejected,mediaMatches:true,exactReady:false,selected:false)),.retry(url:"fresh",reason:"err=-4"),"immediate reject retry")
    let cmd5=s.nextCommand()
    s.commitBackup(remaining:[],nextID:cmd5,attachedURL:"d",command:cmd5)
    expect(s.reduce(.backupTimeout(id:cmd5)),.abort(id:cmd5,deadline:nil,failedURL:nil),"backup timeout is abort intent only")
    expect(s.reduce(.commandReply(id:cmd5,status:-2,now:rejected+0.1,verifiedBackup:nil,policy:.preserveTimeoutOnly)),.receipt(failedURL:"d",reason:"timeout",disposeLease:false,deadline:nil),"backup timeout reason retained")
    s.reset()
    expect(s.reduce(.commandReply(id:cmd5,status:0,now:rejected+0.2,verifiedBackup:nil,policy:.preserveTimeoutOnly)),.ignore,"cancel invalidates ACK")
    check(s.remaining.isEmpty && !s.active && s.deadline==nil && s.expectedURL==nil,"cancel clears attempt")
    s.begin(mediaURL:"manual",primary:"manualAudio",deferred:nil,fallback:[],outerBudget:6.7,isPrimary:true)
    check(s.expectedURL=="manualAudio" && s.nextCommandID==cmd5,"manual fresh retains sequence only")
}
final class SharedAudioStartupStateTests: XCTestCase {
    private func pendingSoleBackup() -> (SharedAudioStartupState,DispatchTime,UInt64,URL,Set<URL>) {
        let clean=Set([
            URL(string:"https://upos-sz-mirrorhw.bilivideo.com/audio?sign=old")!,
            URL(string:"https://upos-sz-mirrorcos.bilivideo.com/audio?sign=old")!
        ])
        let old=URL(string:"https://xy1.mcdn.bilivideo.cn:8443/audio?sign=old")!
        let receipt=SharedAudioAttemptReceipt(admitted:Array(clean)+[old],confirmed:clean,redirects:clean,unconfirmed:[old])
        let now=DispatchTime(uptimeNanoseconds:20_000_000_000)
        var state=SharedAudioStartupState()
        state.begin(mediaURL:"video",primary:nil,deferred:nil,fallback:[old.absoluteString],outerBudget:6.7,isPrimary:false,receipt:receipt)
        state.loadStart=now
        _=state.reduce(.fileLoaded(selected:false,now:now))
        let id=state.nextCommand()
        state.commitBackup(remaining:[],nextID:id,attachedURL:old.absoluteString,command:id)
        return (state,now,id,old,clean)
    }

    func testEarlySupersessionWaitsForOwnedNegativeACKWithoutPoisoningRoute() {
        var (state,now,id,old,clean)=pendingSoleBackup()
        XCTAssertEqual(state.reduce(.supersedeBackup(id:id+1,now:now+0.1,oldURL:old.absoluteString)),.ignore)
        XCTAssertEqual(state.reduce(.supersedeBackup(id:id,now:now+0.1,oldURL:"different")),.ignore)
        XCTAssertEqual(state.reduce(.supersedeBackup(id:id,now:now+0.1,oldURL:old.absoluteString)),.abort(id:id,deadline:nil,failedURL:nil))
        XCTAssertEqual(state.reduce(.backupTimeout(id:id)),.ignore)
        XCTAssertEqual(state.reduce(.commandReply(id:id+1,status:-12,now:now+0.2,verifiedBackup:nil,policy:.preserveRecordedReason)),.ignore)
        XCTAssertEqual(state.pendingCommand,id)
        XCTAssertEqual(state.attemptReceipt?.exactFailedURLs,clean)
        XCTAssertEqual(state.reduce(.commandReply(id:id,status:-12,now:now+0.2,verifiedBackup:nil,policy:.preserveRecordedReason)),.superseded)
        XCTAssertNil(state.pendingCommand)
        XCTAssertEqual(state.attemptReceipt?.exactFailedURLs,clean)
        XCTAssertEqual(state.attemptReceipt?.hasExhaustedEligible,false)
        XCTAssertFalse(state.attemptReceipt!.nativeTerminalFailures.contains(old))
    }

    func testPositiveACKWinsEarlySupersessionAndResetRejectsLateACK() {
        var (state,now,id,old,_)=pendingSoleBackup()
        _=state.reduce(.supersedeBackup(id:id,now:now+0.1,oldURL:old.absoluteString))
        XCTAssertEqual(state.reduce(.commandReply(id:id,status:0,now:now+0.2,verifiedBackup:nil,policy:.preserveRecordedReason)),
            .receipt(failedURL:nil,reason:nil,disposeLease:false,deadline:nil))
        XCTAssertEqual(state.reduce(.check(now:now+0.21,mediaMatches:true,exactReady:true,selected:true)),.ready(url:old.absoluteString,primary:false))
        state.reset()
        XCTAssertEqual(state.reduce(.commandReply(id:id,status:-12,now:now+0.3,verifiedBackup:nil,policy:.preserveRecordedReason)),.ignore)
    }

    func testFreshCandidateAndOwnerAreExactAndVerified() {
        let old=URL(string:"https://upos-sz-mirrorhw.bilivideo.com/audio?sign=old")!
        let fresh=URL(string:"https://upos-sz-mirrorhw.bilivideo.com/audio?sign=new")!
        typealias Policy=MacEarlyAudioRefreshOwnership
        XCTAssertFalse(Policy.maySupersede(verified:nil,previous:[old],admitted:[fresh]))
        XCTAssertFalse(Policy.maySupersede(verified:old,previous:[old],admitted:[old]))
        XCTAssertFalse(Policy.maySupersede(verified:fresh,previous:[old],admitted:[old]))
        XCTAssertTrue(Policy.maySupersede(verified:fresh,previous:[old],admitted:[fresh]))
        var owner=Policy()
        let attempt=UUID(),newAttempt=UUID()
        let token=owner.reserve(attempt:attempt)!
        XCTAssertNil(owner.transfer(attempt:newAttempt))
        XCTAssertTrue(owner.owns(token))
        owner.cancelUntransferred()
        XCTAssertFalse(owner.owns(token))
        XCTAssertNil(owner.transfer(attempt:attempt))
    }

    func testCompatibilityPreparationIsNotProofOfExhaustionOrCommit() throws {
        var (state,now,id,old,clean)=pendingSoleBackup()
        let receipt=try XCTUnwrap(state.attemptReceipt)
        let audioJSON=try JSONSerialization.data(withJSONObject:[
            "id":30280,"baseUrl":old.absoluteString,"backupUrl":clean.map(\.absoluteString),
            "bandwidth":192_000,"codecs":"mp4a.40.2","mimeType":"audio/mp4"])
        let stream=try JSONDecoder.bili.decode(DASHStream.self,from:audioJSON)
        typealias Budget=MacAudioCompatibilityRecoveryBudget
        func prepare(first:Bool=true,fresh:Int=1,spent:Bool=false,url:URL?=nil)->Bool {
            Budget.allowsPreparation(firstExhausted:first,freshAttempts:fresh,compatibilityAttempts:0,
                spent:spent,receipt:receipt,stream:stream,pendingURL:url ?? old)
        }
        XCTAssertTrue(prepare())
        XCTAssertFalse(prepare(first:false))
        XCTAssertFalse(prepare(fresh:0))
        XCTAssertFalse(prepare(spent:true))
        XCTAssertFalse(prepare(url:clean.first))
        // A positive compatible probe cannot authorize a downgrade while this
        // high-spec command is pending. Only owned terminal evidence can.
        func canCommit(_ evidence:SharedAudioAttemptReceipt)->Bool {
            Budget.allows(freshAttempts:1,compatibilityAttempts:0,current:evidence.isValid,
                automatic:true,networkUnavailable:false,runnable:Array(evidence.admittedURLs),
                attemptedFailures:evidence.exactFailedURLs,knownFailed:[])
        }
        XCTAssertFalse(receipt.hasExhaustedEligible)
        XCTAssertFalse(canCommit(receipt))
        _=state.reduce(.backupTimeout(id:id))
        XCTAssertFalse(canCommit(try XCTUnwrap(state.attemptReceipt)))
        XCTAssertEqual(state.reduce(.commandReply(id:id+1,status:-12,now:now+0.2,verifiedBackup:nil,policy:.preserveRecordedReason)),.ignore)
        XCTAssertFalse(canCommit(try XCTUnwrap(state.attemptReceipt)))
        _=state.reduce(.commandReply(id:id,status:-12,now:now+0.3,verifiedBackup:nil,policy:.preserveRecordedReason))
        let exhausted=try XCTUnwrap(state.attemptReceipt)
        XCTAssertTrue(exhausted.hasExhaustedEligible)
        XCTAssertTrue(canCommit(exhausted))
        var stale=exhausted
        stale.invalidate()
        XCTAssertFalse(canCommit(stale))
        state.reset()
        XCTAssertEqual(state.reduce(.commandReply(id:id,status:-12,now:now+0.4,verifiedBackup:nil,policy:.preserveRecordedReason)),.ignore)
    }

    func testCompatibilityPreparationOwnerAndOldSuccessStaySeparate() {
        let current=UUID(),other=UUID()
        XCTAssertNotEqual(MacEarlyAudioRefreshOwnership.PreparedOwner.compatibility(current),.compatibility(other))
        XCTAssertNotEqual(MacEarlyAudioRefreshOwnership.PreparedOwner.compatibility(current),.fresh(current))
        var (state,now,id,old,_)=pendingSoleBackup()
        _=state.reduce(.commandReply(id:id,status:0,now:now+0.1,verifiedBackup:nil,policy:.preserveRecordedReason))
        XCTAssertEqual(state.reduce(.check(now:now+0.2,mediaMatches:true,exactReady:true,selected:true)),.ready(url:old.absoluteString,primary:false))
        state.markReady()
        XCTAssertFalse(state.attemptReceipt!.hasExhaustedEligible)
    }

    func testLateTransferredMetadataRemainsOwnedWithoutNewPreparation() {
        var owner=MacEarlyAudioRefreshOwnership()
        let attempt=UUID(),replacement=UUID()
        let token=owner.reserve(attempt:attempt)!
        XCTAssertTrue(owner.canStartOrConsume(attempt:attempt))
        XCTAssertFalse(owner.canStartOrConsume(attempt:replacement))
        XCTAssertEqual(owner.transfer(attempt:attempt),token)
        // Late fresh metadata remains consumable by recovery, but cannot
        // launch a new preparation task into the replacement's shared slot.
        XCTAssertTrue(owner.owns(token))
        XCTAssertFalse(owner.canStartOrConsume(attempt:attempt))
        XCTAssertFalse(owner.canStartOrConsume(attempt:replacement))
        owner.finish(token)
        XCTAssertFalse(owner.owns(token))
    }

    func testLegacyEventTrace() { sharedAudioStartupTraceFixtures { XCTAssertTrue($0, $1) } }

    func testRetainedFirstAttachPreservesVerifiedPrimaryAndPromotesOnlyAfterFailure() throws {
        let primary=try XCTUnwrap(URL(string:"https://primary.invalid/audio")),alternate=try XCTUnwrap(URL(string:"https://alternate.invalid/audio")),verified=try XCTUnwrap(URL(string:"https://verified.invalid/audio"))
        let ordered=[primary,alternate,verified],urls=ordered.map(\.absoluteString)
        let t=DispatchTime(uptimeNanoseconds:10_000_000_000)
        var state=SharedAudioStartupState()
        state.begin(mediaURL:"video",primary:nil,deferred:nil,fallback:urls,outerBudget:6.7,isPrimary:false,
                    receipt:SharedAudioAttemptReceipt(admitted:ordered))
        state.loadStart=t
        _=state.reduce(.fileLoaded(selected:false,now:t))
        XCTAssertEqual(state.reduce(.check(now:t,mediaMatches:true,exactReady:false,selected:false)),.retry(url:nil,reason:"noTrack"))
        state.promoteVerifiedBackupAfterFailure(verified.absoluteString,failedURL:nil)
        XCTAssertEqual(state.remaining,urls,"late verified backup must not jump ahead on the first attach")
        XCTAssertTrue(state.attemptReceipt?.exactFailedURLs.isEmpty == true)

        let id=state.nextCommand()
        state.commitBackup(remaining:Array(urls.dropFirst()),nextID:id,attachedURL:primary.absoluteString,command:id)
        state.promoteVerifiedBackupAfterFailure(verified.absoluteString,failedURL:primary.absoluteString)
        XCTAssertEqual(state.remaining,Array(urls.dropFirst()),"pending ACK is not failure")
        XCTAssertEqual(state.reduce(.commandReply(id:id+1,status:-1,now:t+0.1,verifiedBackup:nil,policy:.preserveRecordedReason)),.ignore)
        XCTAssertTrue(state.attemptReceipt?.exactFailedURLs.isEmpty == true)
        _=state.reduce(.commandReply(id:id,status:-1,now:t+0.2,verifiedBackup:nil,policy:.preserveRecordedReason))
        XCTAssertEqual(state.reduce(.check(now:t+0.2,mediaMatches:true,exactReady:false,selected:false)),.retry(url:primary.absoluteString,reason:"err=-1"))
        state.promoteVerifiedBackupAfterFailure(verified.absoluteString,failedURL:alternate.absoluteString)
        XCTAssertEqual(state.remaining,Array(urls.dropFirst()),"foreign failure must not reorder current plan")
        state.promoteVerifiedBackupAfterFailure(verified.absoluteString,failedURL:primary.absoluteString)
        XCTAssertEqual(state.remaining,[verified.absoluteString,alternate.absoluteString])
        XCTAssertEqual(state.attemptReceipt?.exactFailedURLs,Set([primary]))
        state.begin(mediaURL:"another",primary:nil,deferred:nil,fallback:urls,outerBudget:6.7,isPrimary:false,
                    receipt:SharedAudioAttemptReceipt(admitted:ordered))
        state.promoteVerifiedBackupAfterFailure(verified.absoluteString,failedURL:primary.absoluteString)
        XCTAssertEqual(state.remaining,urls,"stale receipt cannot reorder next attempt")
    }

    func testInitialAttachmentKeepsVerifiedProbeUntilFirstActualFailure() {
        let first="primary",backup="verified"
        XCTAssertTrue(SharedAudioStartupState.keepsBackupProbeAfterAttach(failedURL:nil,firstCandidate:first,attachedURL:first))
        XCTAssertFalse(SharedAudioStartupState.keepsBackupProbeAfterAttach(failedURL:nil,firstCandidate:first,attachedURL:backup),"immediate submit failure skipped primary")
        XCTAssertFalse(SharedAudioStartupState.keepsBackupProbeAfterAttach(failedURL:first,firstCandidate:backup,attachedURL:backup),"actual prior failure")
        XCTAssertFalse(SharedAudioStartupState.keepsBackupProbeAfterAttach(failedURL:nil,firstCandidate:nil,attachedURL:backup),"no known first candidate")
    }

    func testSelectedReceiptIndexRequiresCurrentSubmittedCandidate() throws {
        let first=try XCTUnwrap(URL(string:"https://first.invalid/audio")),second=try XCTUnwrap(URL(string:"https://second.invalid/audio"))
        let ordered=[first,second]
        var receipt=SharedAudioAttemptReceipt(admitted:ordered)
        receipt.submitted(first.absoluteString)
        XCTAssertNil(MacNativeAudioEvidence.selectedReceiptIndex(of:second.absoluteString,in:ordered,selected:true,receipt:receipt))
        receipt.submitted(second.absoluteString)
        XCTAssertEqual(MacNativeAudioEvidence.selectedReceiptIndex(of:first.absoluteString,in:ordered,selected:true,receipt:receipt),0)
        XCTAssertEqual(MacNativeAudioEvidence.selectedReceiptIndex(of:second.absoluteString,in:ordered,selected:true,receipt:receipt),1)
        XCTAssertNil(MacNativeAudioEvidence.selectedReceiptIndex(of:first.absoluteString,in:ordered,selected:false,receipt:receipt))
        XCTAssertNil(MacNativeAudioEvidence.selectedReceiptIndex(of:"https://foreign.invalid/audio",in:ordered,selected:true,receipt:receipt))
        receipt.invalidate()
        XCTAssertNil(MacNativeAudioEvidence.selectedReceiptIndex(of:first.absoluteString,in:ordered,selected:true,receipt:receipt))
    }

    func testAwaitingPrecheckStaysPausedUntilOutcomeAndDeliversBeforeOrAfterFileLoaded() throws {
        let primary = try XCTUnwrap(URL(string: "https://upos-sz-mirrorcos.bilivideo.com/a1.m4s?deadline=4100000000"))
        let backup = try XCTUnwrap(URL(string: "https://upos-sz-mirrorhw.bilivideo.com/a2.m4s?deadline=4100000000"))
        let receipt = SharedAudioAttemptReceipt(admitted: [primary, backup])
        let t0 = DispatchTime(uptimeNanoseconds: 20_000_000_000)

        var before = SharedAudioStartupState()
        before.beginAwaitingPrecheck(mediaURL: "video", outerBudget: 6.7)
        before.loadStart = t0
        XCTAssertEqual(before.deliverAudioPrecheckOutcome(
            primary: nil, deferred: primary.absoluteString, fallback: [backup.absoluteString],
            receipt: receipt, exhausted: false, now: t0 + 0.04), .storedForFileLoaded)
        XCTAssertEqual(before.reduce(.fileLoaded(selected: false, now: t0 + 0.08)), .attachDeferred(primary.absoluteString))

        var after = SharedAudioStartupState()
        after.beginAwaitingPrecheck(mediaURL: "video", outerBudget: 6.7)
        after.loadStart = t0
        if case .armDeadline(let dl) = after.reduce(.fileLoaded(selected: false, now: t0 + 0.04)) {
            XCTAssertNotNil(dl)
        } else {
            XCTFail("Expected .armDeadline while awaitingPrecheck")
        }
        XCTAssertEqual(after.reduce(.check(now: t0 + 0.06, mediaMatches: true, exactReady: false, selected: false)), .wait)
        XCTAssertEqual(after.deliverAudioPrecheckOutcome(
            primary: nil, deferred: primary.absoluteString, fallback: [backup.absoluteString],
            receipt: receipt, exhausted: false, now: t0 + 0.09), .attachNow(primary: primary.absoluteString, isDeferredPrimary: true))
        XCTAssertEqual(after.expectedURL, primary.absoluteString)
        XCTAssertEqual(after.remaining, [backup.absoluteString])
    }
}


final class SharedForegroundStartupAdmissionParityTests: XCTestCase {
    func testMacColdReadyPendingSupersedeUsesSharedDecision() {
        let bvid = "BV1xx411c7mD", cid = 342
        let tap = StartupTapIntent(id:UUID(),bvid:bvid,cid:cid,at:100,source:"macSearchSubmission")
        for (cache, matches) in [("miss", true), ("ready", true), ("joined", true), ("miss", false)] {
            let actual = MacReadyAudioHandoffPolicy.coldDemandDisposition(entry:.manualPage,cache:cache,
                source:.foreground,response:.wbi,completedAt:101,tap:tap,bvid:matches ? bvid : "BV1HkUUzUEdf",cid:cid,
                requestedCID:cid,consumedSearchReceipt:true)
            let expected = SharedForegroundStartupAdmission.disposition(entryAllowed:true,cacheMiss:cache == "miss",
                foreground:true,responseIsWBI:true,identityMatches:matches)
            XCTAssertEqual(actual,expected)
        }
        XCTAssertEqual(MacReadyAudioHandoffPolicy.coldDemandDisposition(entry:.manualPage,cache:"miss",source:.foreground,
            response:.wbi,completedAt:101,tap:tap,bvid:bvid,cid:cid,requestedCID:cid,consumedSearchReceipt:false),.entryIneligible)
    }

    func testOverlapAudioPrecheckBudgetAndHedgePolicyOnMac() {
        XCTAssertEqual(MPVAudioStartupPrecheck.overlapSingleOpenRound1BudgetSeconds, 0.65, accuracy: 1e-9)
        let fastPrimary = URL(string: "https://upos-sz-mirrorhw.bilivideo.com/a1.m4s?deadline=4100000000")!
        let distinctBackup = URL(string: "https://upos-sz-mirrorcos.bilivideo.com/a2.m4s?deadline=4100000000")!
        let fastHealth = PlaybackCDNRouteHealthSummary(
            host: "upos-sz-mirrorhw.bilivideo.com", trustedSamples: 4, recentFailures: 0, goodStartups: 4,
            slowStartups: 0, bufferingEvents: 0, recentBufferingEvents: 0, averageStartupMilliseconds: 75,
            score: 50, isDegraded: false, isTrustedCandidate: true)
        XCTAssertEqual(
            MPVAudioStartupPrecheck.HedgeSchedulePolicy.hedgeDelayNanoseconds(
                primaryURL: fastPrimary, secondaryURL: distinctBackup, primaryHealth: fastHealth),
            110_000_000)
        XCTAssertEqual(
            MPVAudioStartupPrecheck.HedgeSchedulePolicy.hedgeDelayNanoseconds(
                primaryURL: fastPrimary, secondaryURL: distinctBackup, primaryHealth: nil),
            0)
    }

    func testResumeExperimentalVerificationDeadlineExtendedAndClampedByHardOnMac() throws {
        XCTAssertEqual(MPVAudioRecoveryTiming.primaryVerification, 0.65, accuracy: 1e-9)
        XCTAssertEqual(MPVAudioRecoveryTiming.resumeExperimentalVerification, 1.8, accuracy: 1e-9)

        let primaryRaw = "https://upos-sz-mirrorcos.bilivideo.com/mac-resume-primary.m4s"
        let backupRaw = "https://upos-sz-mirrorhw.bilivideo.com/mac-resume-backup.m4s"
        let primaryURL = try XCTUnwrap(URL(string: primaryRaw))
        let backupURL = try XCTUnwrap(URL(string: backupRaw))
        let stream = try JSONDecoder().decode(
            DASHStream.self,
            from: Data("""
            {"id":30280,"baseUrl":"\(primaryRaw)","backupUrl":["\(backupRaw)"],"bandwidth":128000,"codecs":"mp4a.40.2"}
            """.utf8))
        let tokenURL = try XCTUnwrap(URL(string: "http://127.0.0.1:43003/mpv-audio/mac-resume-token"))
        let nativeID = UUID()
        let owner = MPVAudioRelayBindingExperiment.Owner(
            attempt: .desktop(nativeID),
            seekEpoch: 0,
            mediaBVID: "BV1macResume",
            cid: 1181,
            sourceScope: PlaybackSourceContextScope(accountScope: "acct-mac", networkGeneration: 1),
            relayScope: MPVStableVideoRangeRelayScope(
                sessionID: nativeID.uuidString,
                accountScope: "acct-mac",
                representationID: "audio-30280",
                approvedURLs: [primaryURL],
                isAutomaticSelection: true),
            selectedAudio: stream,
            reusableUntil: Date().addingTimeInterval(600))
        let receipt = SharedAudioAttemptReceipt(admitted: [primaryURL, backupURL])

        func runPositiveACK(isResume: Bool, outerBudget: TimeInterval, ackOffset: TimeInterval) throws -> (SharedAudioStartupState, UInt64, DispatchTime, DispatchTime) {
            var state = SharedAudioStartupState()
            let t0 = DispatchTime(uptimeNanoseconds: 70_000_000_000)
            state.beginAwaitingPrecheck(mediaURL: "http://127.0.0.1:43003/video", outerBudget: outerBudget, isResume: isResume)
            state.loadStart = t0
            XCTAssertEqual(state.deliverAudioPrecheckOutcome(
                primary: nil, deferred: primaryRaw, fallback: [backupRaw],
                receipt: receipt, exhausted: false, now: t0 + 0.02), .storedForFileLoaded)
            XCTAssertEqual(state.reduce(.fileLoaded(selected: false, now: t0 + 0.05)), .attachDeferred(primaryRaw))
            guard case .submitLocal(_, let cmdID) = state.beginExperimentalRelay(
                owner: owner, current: owner, token: tokenURL, now: t0 + 0.05, enabled: true,
                authorizesAudioToken: { url, current in url == tokenURL && current == owner })
            else {
                XCTFail("Expected .submitLocal")
                throw CancellationError()
            }
            XCTAssertEqual(
                state.reduceExperimentalRelay(.submit(status: 0), id: cmdID, now: t0 + 0.06, current: owner, mediaMatches: true),
                .wait)
            let ackAt = t0 + ackOffset
            XCTAssertEqual(
                state.reduceExperimentalRelay(.commandReply(status: 0), id: cmdID, now: ackAt, current: owner, mediaMatches: true),
                .wait)
            return (state, cmdID, t0, ackAt)
        }

        // Cold start stays strictly 0.65 s.
        var (coldState, coldCmd, _, coldAck) = try runPositiveACK(isResume: false, outerBudget: 6.7, ackOffset: 0.1)
        XCTAssertEqual(coldState.verificationDeadline, coldAck + 0.65)
        XCTAssertEqual(
            coldState.reduceExperimentalRelay(.readiness(observedFilename: tokenURL.absoluteString, selected: true, sampleRate: nil),
                id: coldCmd, now: coldAck + 0.66, current: owner, mediaMatches: true),
            .rebuildInconclusive)

        // Resume extends to 1.8 s post-ACK.
        var (resumeState, resumeCmd, _, resumeAck) = try runPositiveACK(isResume: true, outerBudget: 6.7, ackOffset: 0.1)
        XCTAssertEqual(resumeState.verificationDeadline, resumeAck + 1.8)
        XCTAssertEqual(
            resumeState.reduceExperimentalRelay(.readiness(observedFilename: tokenURL.absoluteString, selected: true, sampleRate: nil),
                id: resumeCmd, now: resumeAck + 1.2, current: owner, mediaMatches: true),
            .wait)
        XCTAssertEqual(
            resumeState.reduceExperimentalRelay(.readiness(observedFilename: tokenURL.absoluteString, selected: true, sampleRate: nil),
                id: resumeCmd, now: resumeAck + 1.81, current: owner, mediaMatches: true),
            .rebuildInconclusive)

        // Resume clamped strictly by hard outer budget.
        let (clampedState, _, clampedT0, _) = try runPositiveACK(isResume: true, outerBudget: 1.0, ackOffset: 0.25)
        XCTAssertEqual(clampedState.verificationDeadline, clampedT0 + 1.0)
    }

    func testMacDesktopResumeTransportPolicySeparatesTransportFromColdProofAndHealth() {
        // Transport optimizations: allowed on resume (resume > 0) when playback is active.
        XCTAssertTrue(MacDesktopResumeTransportPolicy.allowsOpenAudioPreflight(
            resumePaused: false, editingSeek: false, manualSwitchPending: false))
        XCTAssertFalse(MacDesktopResumeTransportPolicy.allowsOpenAudioPreflight(
            resumePaused: true, editingSeek: false, manualSwitchPending: false))
        XCTAssertFalse(MacDesktopResumeTransportPolicy.allowsOpenAudioPreflight(
            resumePaused: false, editingSeek: true, manualSwitchPending: false))

        XCTAssertTrue(MacDesktopResumeTransportPolicy.allowsExperimentalAudioTransport(
            resumePaused: false, editingSeek: false, manualSwitchPending: false))
        XCTAssertTrue(MacDesktopResumeTransportPolicy.allowsExperimentalAudioRelayIntent(
            relayEnabled: true, hasLateHistory: false, gesturePreviewActive: false,
            ready: false, usesCompatibilityFallback: false))
        XCTAssertFalse(MacDesktopResumeTransportPolicy.allowsExperimentalAudioRelayIntent(
            relayEnabled: true, hasLateHistory: true, gesturePreviewActive: false,
            ready: false, usesCompatibilityFallback: false))

        XCTAssertTrue(MacDesktopResumeTransportPolicy.allowsHistoryContinuationOpenAudioTransport(
            entryIntent: .historyContinuation, resumeTime: 188.0))
        XCTAssertFalse(MacDesktopResumeTransportPolicy.allowsHistoryContinuationOpenAudioTransport(
            entryIntent: .newOpen, resumeTime: 188.0))
        XCTAssertFalse(MacDesktopResumeTransportPolicy.allowsHistoryContinuationOpenAudioTransport(
            entryIntent: .historyContinuation, resumeTime: .nan))

        XCTAssertTrue(MacDesktopResumeTransportPolicy.allowsCompatibleHedgeTransport(
            editingSeek: false, usesCompatibilityFallback: false))
        XCTAssertTrue(MacDesktopResumeTransportPolicy.allowsReferenceOverlapForegroundProof(
            appActive: true, resumePaused: false))
        XCTAssertTrue(MacDesktopResumeTransportPolicy.allowsEarlyTerminalAudioRecovery(
            editingSeek: false, manualSwitchPending: false, resumePaused: false, ready: false))

        // Late openAudio take: allowed on resume when NOT backed by a zero-start confirmedReadyColdProof,
        // but still rejected if a confirmedReadyColdProof saw non-zero resumeTime.
        XCTAssertTrue(MacDesktopResumeTransportPolicy.allowsAdmittingLateOpenAudioTake(
            hasConfirmedReadyColdProof: false, resumeTime: 42.0, resumePaused: false,
            editingSeek: false, gesturePreviewActive: false, surfaceVisible: true, localAdmissionAllowed: true))
        XCTAssertFalse(MacDesktopResumeTransportPolicy.allowsAdmittingLateOpenAudioTake(
            hasConfirmedReadyColdProof: true, resumeTime: 42.0, resumePaused: false,
            editingSeek: false, gesturePreviewActive: false, surfaceVisible: true, localAdmissionAllowed: true))
        XCTAssertTrue(MacDesktopResumeTransportPolicy.allowsAdmittingLateOpenAudioTake(
            hasConfirmedReadyColdProof: true, resumeTime: 0.0, resumePaused: false,
            editingSeek: false, gesturePreviewActive: false, surfaceVisible: true, localAdmissionAllowed: true))

        // Strict zero-start cold-cohort proof, body health, and raw-drawable telemetry gates:
        // NEVER pollute with resume samples!
        XCTAssertTrue(MacDesktopResumeTransportPolicy.allowsConfirmedReadyColdProof(
            resumeTime: 0.0, entryIntent: .newOpen))
        XCTAssertFalse(MacDesktopResumeTransportPolicy.allowsConfirmedReadyColdProof(
            resumeTime: 15.0, entryIntent: .newOpen))
        XCTAssertFalse(MacDesktopResumeTransportPolicy.allowsConfirmedReadyColdProof(
            resumeTime: 0.0, entryIntent: .historyContinuation))

        XCTAssertTrue(MacDesktopResumeTransportPolicy.allowsColdRawDrawableObservation(
            resumeTime: 0.0, resumePaused: false, editingSeek: false, gesturePreviewActive: false))
        XCTAssertTrue(MacDesktopResumeTransportPolicy.allowsColdRawDrawableObservation(
            resumeTime: 0.25, resumePaused: false, editingSeek: false, gesturePreviewActive: false))
        XCTAssertFalse(MacDesktopResumeTransportPolicy.allowsColdRawDrawableObservation(
            resumeTime: 0.26, resumePaused: false, editingSeek: false, gesturePreviewActive: false))
        XCTAssertFalse(MacDesktopResumeTransportPolicy.allowsColdRawDrawableObservation(
            resumeTime: 120.0, resumePaused: false, editingSeek: false, gesturePreviewActive: false))

        XCTAssertTrue(MacDesktopResumeTransportPolicy.allowsNativeBodyHealthSample(
            resumeTime: 0.0, resumePaused: false, editingSeek: false))
        XCTAssertTrue(MacDesktopResumeTransportPolicy.allowsNativeBodyHealthSample(
            resumeTime: 0.25, resumePaused: false, editingSeek: false))
        XCTAssertFalse(MacDesktopResumeTransportPolicy.allowsNativeBodyHealthSample(
            resumeTime: 0.26, resumePaused: false, editingSeek: false))
        XCTAssertFalse(MacDesktopResumeTransportPolicy.allowsNativeBodyHealthSample(
            resumeTime: 188.0, resumePaused: false, editingSeek: false))
    }
}
