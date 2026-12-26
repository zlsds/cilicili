import XCTest
@testable import CiliciliMac

/// Expected traces reproduce the pre-refactor branch outcomes and deadline
/// arithmetic for native 1111. No SDK handles, sockets, or user media.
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
    expect(s.reduce(.check(now:t+1.1,mediaMatches:true,exactReady:true,selected:true)),.ignore,"pending cannot ready")
    expect(s.reduce(.commandReply(id:command+1,status:0,now:t+1.2,verifiedBackup:nil,policy:.preserveTimeoutOnly)),.ignore,"stale command")
    expect(s.reduce(.initialTimeout(id:command,now:t+2.7,verifiedBackup:nil)),.ignore,"no verified backup no abort")
    let timeout=t+2.7
    let floor=timeout+MPVAudioRecoveryTiming.attachCommandTimeout+MPVAudioRecoveryTiming.backupVerification
    expect(s.reduce(.initialTimeout(id:command,now:timeout,verifiedBackup:"b")),.abort(id:command,deadline:legacyDeadline(t,timeout,true,floor),failedURL:nil),"abort verified backup without failure")
    check(s.remaining==["b","c"],"promote verified backup")
    expect(s.reduce(.commandReply(id:command,status:0,now:timeout+0.01,verifiedBackup:nil,policy:.preserveTimeoutOnly)),.receipt(failedURL:nil,reason:nil,disposeLease:false,deadline:nil),"successful reply wins abort race")
    expect(s.reduce(.check(now:timeout+0.02,mediaMatches:true,exactReady:true,selected:true)),.ready(url:"a",primary:true),"success retained primary")
    s.begin(mediaURL:"video",primary:nil,deferred:"a",fallback:["c","b"],outerBudget:6.7,isPrimary:true)
    s.loadStart=t
    _=s.reduce(.fileLoaded(selected:false,now:t+1))
    let cmd2=s.nextCommand()
    check(cmd2>command,"command IDs monotonic across media")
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
    expect(s.reduce(.backupTimeout(id:cmd5)),.abort(id:cmd5,deadline:nil,failedURL:"d"),"backup timeout records exact candidate")
    expect(s.reduce(.commandReply(id:cmd5,status:-2,now:rejected+0.1,verifiedBackup:nil,policy:.preserveTimeoutOnly)),.receipt(failedURL:"d",reason:"timeout",disposeLease:false,deadline:nil),"backup timeout reason retained")
    s.reset()
    expect(s.reduce(.commandReply(id:cmd5,status:0,now:rejected+0.2,verifiedBackup:nil,policy:.preserveTimeoutOnly)),.ignore,"cancel invalidates ACK")
    check(s.remaining.isEmpty && !s.active && s.deadline==nil && s.expectedURL==nil,"cancel clears attempt")
    s.begin(mediaURL:"manual",primary:"manualAudio",deferred:nil,fallback:[],outerBudget:6.7,isPrimary:true)
    check(s.expectedURL=="manualAudio" && s.nextCommandID==cmd5,"manual fresh retains sequence only")
}
final class SharedAudioStartupStateTests: XCTestCase {
    func testLegacyEventTrace() { sharedAudioStartupTraceFixtures { XCTAssertTrue($0, $1) } }
}
