import XCTest
@testable import CiliciliMac

final class MacStartupMetadataExperimentTests:XCTestCase {
    private func candidate(_ id:String,_ distance:Double,first:Double=10)->MacFeedPreloadCandidate{
        .init(bvid:id,visibleRatio:0.9,centerDistanceNormalized:distance,
            signedCenterOffsetNormalized:distance,firstVisibleAt:first)
    }

    func testEligibilityBeforeTopTwoRetainsRankAndDwell(){
        let cards=[candidate("openedA",0),candidate("readyB",0.01),candidate("cooldownC",0.1),
                   candidate("eligibleD",0.2),candidate("eligibleE",0.3),candidate("eligibleF",0.4)]
        let covered:Set<String>=["openedA","readyB","cooldownC"]
        XCTAssertEqual(MacFeedPreloadRanker.eligibleTopTwo(candidates:cards,scrollState:.settled,now:11){
            !covered.contains($0)
        },["eligibleD","eligibleE"])
        XCTAssertEqual(MacFeedPreloadRanker.eligibleTopTwo(candidates:cards,
            scrollState:.init(velocityPointsPerSecond:900,lastChangedAt:11),now:11){_ in true},[])
        XCTAssertEqual(MacFeedPreloadRanker.remainingDwellNanoseconds(firstVisibleAt:10,now:10),350_000_000)
        XCTAssertEqual(Double(MacFeedPreloadRanker.remainingDwellNanoseconds(firstVisibleAt:10,now:10.2)),150_000_000,accuracy:2)
        XCTAssertEqual(MacFeedPreloadRanker.remainingDwellNanoseconds(firstVisibleAt:10,now:10.6),0)
        // A newly visible/re-entered card cannot spend earlier residency.
        XCTAssertEqual(MacFeedPreloadRanker.remainingDwellNanoseconds(firstVisibleAt:11,now:11),350_000_000)
    }

    func testRollingBudgetStillLimitsEligibleAdvance(){
        var budget=StableVisiblePreloadBudget()
        for i in 1...5{
            let id=String(i)
            XCTAssertTrue(budget.canRecord(id,now:100))
            budget.recordAdmission(.admitted,for:id,now:100)
        }
        XCTAssertTrue(MacFeedPreloadRanker.eligibleTopTwo(candidates:[candidate("next",0)],
            scrollState:.settled,now:101){budget.canRecord($0,now:101)}.isEmpty)
        XCTAssertTrue(budget.canRecord("next",now:130))
    }

    private func key(account:Int=7,generation:UInt64=10,quality:Int=112,
        bvid:String="BV1Fixture",exclude:Bool=true)->DesktopCatalog.StartupWarmKey{
        let scope=DesktopCatalog.StartupWarmScope(accountVersion:account,accountMID:account,loggedIn:true,purposeEnabled:true,
            network:.init(networkClass:"wifi",networkGeneration:generation),codec:.preferHEVC,
            backupAudio:false,requiresHardwareDecode:true,isCellularNetwork:false,
            networkSelection:.init(mode:PlaybackCDNPreference.automatic.rawValue,customHost:nil,
                protocolFamily:PlaybackNetworkAddressFamilyPreference.automatic.rawValue,excludeBiliMCDN:exclude),
            streamSource:.web,fallbackDeadlineEnabled:false)
        return .init(bvid:bvid,cid:nil,page:nil,preferredQuality:quality,codecPolicy:scope.codec.rawValue,scope:scope)
    }

    @MainActor func testClaimedPendingDetailRequiresExactOwnerAndKeyAndDefaultPart(){
        let id=UUID(),expected=key(),now=Date(timeIntervalSince1970:1_000)
        let receipt=DesktopCatalog.PendingStartupDetail(key:expected,owner:id)
        let detail=DesktopCatalog.Details(cid:21,desc:nil,pages:nil,dimension:nil,aid:7,bvid:expected.bvid)
        XCTAssertNil(receipt.take(expectedKey:expected,owner:id,selectedCID:nil,now:now))
        receipt.record(.init(cid:10,desc:nil,pages:nil,dimension:nil,aid:nil,bvid:"wrong"),elapsed:1,now:now)
        XCTAssertNil(receipt.take(expectedKey:expected,owner:id,selectedCID:nil,now:now))
        receipt.record(detail,elapsed:22,now:now)
        XCTAssertNil(receipt.take(expectedKey:expected,owner:UUID(),selectedCID:nil,now:now))
        for wrong in [key(account:8),key(generation:11),key(quality:80),key(bvid:"different"),key(exclude:false)]{
            XCTAssertNil(receipt.take(expectedKey:wrong,owner:id,selectedCID:nil,now:now))
        }
        XCTAssertNil(receipt.take(expectedKey:expected,owner:id,selectedCID:22,now:now))
        XCTAssertNil(receipt.take(expectedKey:expected,owner:id,selectedCID:nil,now:now.addingTimeInterval(-1)))
        XCTAssertNil(receipt.take(expectedKey:expected,owner:id,selectedCID:nil,now:now.addingTimeInterval(91)))
        let result=receipt.take(expectedKey:expected,owner:id,selectedCID:nil,now:now.addingTimeInterval(1))
        XCTAssertEqual(result?.0.cid,21);XCTAssertEqual(result?.1,22)
        receipt.record(detail,elapsed:22,now:now)
        XCTAssertNil(receipt.take(expectedKey:expected,owner:id,selectedCID:nil,now:now))
    }

    func testSurfaceReadinessRequiresCurrentEarlyAdmissionOwnerAndActualGeometry(){
        let owner=UUID(),old=UUID()
        typealias State=MacStartupSurfaceAdmissionState
        XCTAssertEqual(State.resolve(mediaOwner:owner,earlyOwner:owner,attachedOwner:old,
            hasHost:true,attached:true,validGeometry:true),.awaitingEarlyAdmissionOwner)
        XCTAssertEqual(State.resolve(mediaOwner:owner,earlyOwner:owner,attachedOwner:nil,
            hasHost:false,attached:false,validGeometry:false),.awaitingEarlyAdmissionOwner)
        XCTAssertEqual(State.resolve(mediaOwner:owner,earlyOwner:owner,attachedOwner:owner,
            hasHost:true,attached:true,validGeometry:false),.invalidGeometry)
        XCTAssertEqual(State.resolve(mediaOwner:owner,earlyOwner:owner,attachedOwner:owner,
            hasHost:true,attached:false,validGeometry:false),.detached)
        XCTAssertEqual(State.resolve(mediaOwner:owner,earlyOwner:owner,attachedOwner:owner,
            hasHost:true,attached:true,validGeometry:true),.ready)
        XCTAssertEqual(State.resolve(mediaOwner:owner,earlyOwner:nil,attachedOwner:nil,
            hasHost:false,attached:false,validGeometry:false),.missingHost)
        XCTAssertEqual(State.resolve(mediaOwner:owner,earlyOwner:nil,attachedOwner:nil,
            hasHost:true,attached:true,validGeometry:true),.ready)
    }

    func testExperimentFlagBitmaskHasStableDocumentedPositions(){
        typealias Snapshot=MacStartupExperimentFlagSnapshot
        XCTAssertEqual(Snapshot.mask([]),0)
        XCTAssertEqual(Snapshot.mask([.audioPrefix,.audioOwner,.audioNative]),7)
        XCTAssertEqual(Snapshot.mask([.viewport,.immediateAdmission,.pendingDetailReuse]),448)
        XCTAssertEqual(Snapshot.mask([.rawDrawable]),512)
        XCTAssertEqual(Snapshot.mask(Snapshot.Flag.allCases.filter{$0 != .earlyTerminalAudioFirst && $0 != .audioLateReadyHandoff}),1023)
        XCTAssertEqual(Snapshot.mask([.earlyTerminalAudioFirst]),1024)
        XCTAssertEqual(Snapshot.mask([.rawDrawable,.earlyTerminalAudioFirst]),1536)
        XCTAssertEqual(Snapshot.mask([.audioLateReadyHandoff]),32768)
        XCTAssertEqual(Snapshot.mask([.audioPrefix,.audioOwner,.audioNative,.audioLateReadyHandoff]),32775)
        XCTAssertEqual(Snapshot.mask(Snapshot.Flag.allCases),34815)
        XCTAssertEqual(Snapshot.mask([.rawDrawable,.rawDrawable]),512)
    }

    func testCloseReceiptOnlyPublishesRealFirstDrain(){
        let receipt=MacCloseDrainReceipt()
        XCTAssertNil(receipt.completedAt)
        receipt.complete(at:14)
        receipt.complete(at:30)
        XCTAssertEqual(receipt.completedAt,14)
        XCTAssertNil(MacCloseDrainReceipt().completedAt)
    }
}
