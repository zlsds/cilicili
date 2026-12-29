import XCTest
@testable import bili

final class MPVAudioRankedCompatibilityRecoveryTests: XCTestCase {
    private func fixture() throws -> (PlayURLData, DASHStream, DASHStream, DASHStream) {
        let json = """
        {"dash":{"audio":[
          {"id":30280,"bandwidth":320000,"codecs":"mp4a.40.2","baseUrl":"https://upos-sz-mirrorbd.bilivideo.com/upgcxcode/fixture/30280.m4s"},
          {"id":30250,"bandwidth":160000,"codecs":"mp4a.40.2","baseUrl":"https://fixture.mcdn.bilivideo.cn/upgcxcode/fixture/30250.m4s"},
          {"id":30232,"bandwidth":128000,"codecs":"mp4a.40.2","baseUrl":"https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/fixture/30232.m4s","backupUrl":["https://upos-sz-mirrorcoso1.bilivideo.com/upgcxcode/fixture/30232.m4s"]},
          {"id":30216,"bandwidth":64000,"codecs":"mp4a.40.2","baseUrl":"https://upos-sz-mirroralib.bilivideo.com/upgcxcode/fixture/30216.m4s"}
        ]}}
        """
        let data = try JSONDecoder().decode(PlayURLData.self, from: Data(json.utf8))
        let streams = try XCTUnwrap(data.dash?.audio)
        return (data, try XCTUnwrap(streams.first{ $0.id == 30280 }),
            try XCTUnwrap(streams.first{ $0.id == 30232 }),
            try XCTUnwrap(streams.first{ $0.id == 30216 }))
    }

    private func candidate(_ data:PlayURLData, _ failed:DASHStream, excluded:Set<URL>)
        -> (stream:DASHStream,url:URL)? {
        MPVAudioCompatibilityPolicy.candidate(in:data,excluding:failed,
            scope:.init(networkClass:"ranked-fixture",networkGeneration:9_999_999),
            knownFailedHosts:[],preferredVideoHost:nil,isCellularNetwork:false,excludeBiliMCDN:true,
            excludedExactURLs:excluded)
    }

    func testExhaustedFirstCompatibleSpecDoesNotHideLaterDeclaredSpec() throws {
        let (data,failed,first,later) = try fixture()
        let firstPrimary = try XCTUnwrap(URL(string:first.baseURL))
        let backup = try XCTUnwrap(first.backupPlayURLs.first)
        let laterPrimary = try XCTUnwrap(URL(string:later.baseURL))
        let ordinary = try XCTUnwrap(candidate(data,failed,excluded:[]))
        XCTAssertEqual(ordinary.stream.id,first.id) // Not policy-excluded MCDN.
        let surviving = try XCTUnwrap(candidate(data,failed,excluded:[firstPrimary]))
        XCTAssertEqual(surviving.stream,first)
        XCTAssertEqual(surviving.url,backup)
        let next = try XCTUnwrap(candidate(data,failed,excluded:[firstPrimary,backup]))
        XCTAssertEqual(next.stream,later)
        XCTAssertEqual(next.url,laterPrimary)
        XCTAssertNil(candidate(data,failed,excluded:[firstPrimary,backup,laterPrimary]))
    }

    func testCompatibilityReceiptRequiresMatchingActualExhaustion() throws {
        let (_,failed,first,_) = try fixture()
        let url = try XCTUnwrap(URL(string:failed.baseURL))
        var receipt = SharedAudioAttemptReceipt(admitted:[url],unconfirmed:[url])
        XCTAssertFalse(receipt.authorizesCompatibleAudio(for:failed))
        receipt.submitted(url.absoluteString)
        XCTAssertFalse(receipt.authorizesCompatibleAudio(for:failed))
        receipt.terminal(url.absoluteString)
        XCTAssertTrue(receipt.authorizesCompatibleAudio(for:failed))
        XCTAssertFalse(receipt.authorizesCompatibleAudio(for:first))
        var decoded = receipt
        decoded.ready(url.absoluteString)
        XCTAssertFalse(decoded.authorizesCompatibleAudio(for:failed))
        receipt.invalidate()
        XCTAssertFalse(receipt.authorizesCompatibleAudio(for:failed))
    }

    @MainActor func testCompatibilityBudgetRejectsStaleOwnerAndDuplicateConsumption() throws {
        let (_,failed,first,later) = try fixture()
        let video = try XCTUnwrap(URL(string:"https://upos-sz-mirrorbd.bilivideo.com/upgcxcode/fixture/video.m4s"))
        let variant = PlayVariant(quality:126,title:"fixture",videoURL:video,
            audioURL:URL(string:failed.baseURL),videoStream:nil,audioStream:failed,
            codec:"HEVC",resolution:"3840x2160",frameRate:"60",bandwidth:5000000,isHDR:true,badge:nil)
        let firstVariant=variant.replacingAudio(stream:first,url:try XCTUnwrap(URL(string:first.baseURL)))
        let secondVariant=variant.replacingAudio(stream:later,url:try XCTUnwrap(URL(string:later.baseURL)))
        func redirected(_ stream:DASHStream)->SharedAudioAttemptReceipt {
            let urls=[URL(string:stream.baseURL)].compactMap{$0}+stream.backupPlayURLs
            return .init(admitted:urls,confirmed:Set(urls),redirects:Set(urls))
        }
        let receipt=redirected(failed),secondReceipt=redirected(first)
        let owner = MPVNoDeclaredCandidatesAttemptOwner()
        let oldKey = owner.syncContext(bvid:"fixture",cid:1,quality:126,accountScope:"old",networkGeneration:1)
        let oldScope = PlaybackSourceContextScope(accountScope:"old",networkGeneration:1)
        _ = owner.consumeRefresh(for:oldKey)
        owner.markFreshExactAudio(for:oldKey,scope:oldScope,variant:variant)
        let newKey = owner.syncContext(bvid:"fixture",cid:1,quality:126,accountScope:"new",networkGeneration:2)
        let scope = PlaybackSourceContextScope(accountScope:"new",networkGeneration:2)
        XCTAssertFalse(owner.consumeAudioCompatibility(for:oldKey,scope:oldScope,variant:variant,replacement:firstVariant,receipt:receipt))
        XCTAssertFalse(owner.consumeAudioCompatibility(for:newKey,scope:scope,variant:variant,replacement:firstVariant,receipt:receipt))
        _ = owner.consumeRefresh(for:newKey)
        owner.markFreshExactAudio(for:newKey,scope:scope,variant:variant)
        XCTAssertFalse(owner.consumeAudioCompatibility(for:newKey,scope:oldScope,variant:variant,replacement:firstVariant,receipt:receipt))
        XCTAssertTrue(owner.consumeAudioCompatibility(for:newKey,scope:scope,variant:variant,replacement:firstVariant,receipt:receipt))
        XCTAssertFalse(owner.consumeAudioCompatibility(for:newKey,scope:scope,variant:variant,replacement:firstVariant,receipt:receipt))
        XCTAssertFalse(owner.consumeAudioCompatibility(for:newKey,scope:scope,variant:firstVariant,replacement:variant,receipt:secondReceipt))
        XCTAssertTrue(owner.consumeAudioCompatibility(for:newKey,scope:scope,variant:firstVariant,replacement:secondVariant,receipt:secondReceipt))
        XCTAssertFalse(owner.consumeAudioCompatibility(for:newKey,scope:scope,variant:secondVariant,replacement:firstVariant,receipt:redirected(later)))
        XCTAssertEqual(owner.compatibilityHistory(for:newKey,scope:scope,variant:secondVariant)?.attempts,2)
    }

    func testSecondDistinctCompatibilityRequiresAllDeniedBeforeNativeAndNoRevisit() throws {
        let (data,failed,first,later)=try fixture()
        let oldURL=try XCTUnwrap(URL(string:failed.baseURL))
        let firstURLs=[try XCTUnwrap(URL(string:first.baseURL))]+first.backupPlayURLs
        let prior=SharedAudioAttemptReceipt(admitted:[oldURL],confirmed:[oldURL],redirects:[oldURL])
        var chain=MPVAudioCompatibilityHistory()
        XCTAssertTrue(chain.commit(failed:failed,replacement:first,receipt:prior))
        var native=SharedAudioAttemptReceipt(admitted:firstURLs)
        for url in firstURLs{native.submitted(url.absoluteString);native.terminal(url.absoluteString)}
        XCTAssertTrue(native.authorizesCompatibleAudio(for:first))
        XCTAssertFalse(chain.mayCommit(failed:first,replacement:later,receipt:native))
        let partial=SharedAudioAttemptReceipt(admitted:firstURLs,confirmed:[firstURLs[0]],redirects:[firstURLs[0]],unconfirmed:[firstURLs[1]])
        XCTAssertFalse(chain.mayCommit(failed:first,replacement:later,receipt:partial))
        let denied=SharedAudioAttemptReceipt(admitted:firstURLs,confirmed:Set(firstURLs),redirects:Set(firstURLs))
        XCTAssertFalse(chain.mayCommit(failed:first,replacement:failed,receipt:denied))
        XCTAssertFalse(chain.mayCommit(failed:failed,replacement:later,receipt:prior))
        var summaries=[String]()
        let next=try XCTUnwrap(MPVAudioCompatibilityPolicy.candidate(in:data,excluding:first,
            scope:.init(networkClass:"ranked-fixture",networkGeneration:9_999_999),knownFailedHosts:[],
            preferredVideoHost:"upos-sz-mirrorcoso1.bilivideo.com",isCellularNetwork:false,excludeBiliMCDN:true,
            excludedExactURLs:chain.failedURLs.union(denied.exactFailedURLs),excludedSpecs:chain.visitedSpecs,
            requireDisjointFailedAddresses:true,reportEligibility:{summaries.append($0)}))
        XCTAssertEqual(next.stream,later)
        XCTAssertTrue(summaries.contains(where:{$0.contains("id=30250") && $0.contains("permitted=0")}))
        XCTAssertFalse(summaries.contains(where:{$0.contains("https://") || $0.contains("bilivideo")}))
        XCTAssertTrue(chain.commit(failed:first,replacement:later,receipt:denied))
        XCTAssertEqual(chain.attempts,2)
        XCTAssertFalse(chain.mayConsider(failed:later,receipt:.init(admitted:[next.url],confirmed:[next.url],redirects:[next.url])))
    }

    func testSameVideoHostRanksOnlyDeclaredHealthyAudioWithoutFabricatingURL() throws {
        let (_,_,first,_)=try fixture()
        let primary=try XCTUnwrap(URL(string:first.baseURL)),sameHost=try XCTUnwrap(first.backupPlayURLs.first)
        func order(_ host:String,known:Set<String>=[])->[URL] {
            MPVDeclaredAudioCandidatePlanner.plan(selectedStream:first,selectedURL:primary,
                advertised:[first],isAutomaticSelection:true,
                scope:.init(networkClass:"ranked-fixture",networkGeneration:9_999_999),knownFailedHosts:known,
                preferredHealthyVideoHost:host,healthSummary:{host,_ in .empty(host:host)},
                isCellularNetwork:false,excludeBiliMCDN:true).runnableURLs
        }
        let host=try XCTUnwrap(sameHost.host)
        XCTAssertEqual(order(host),[sameHost,primary])
        XCTAssertEqual(order("upos-sz-mirrorbd.bilivideo.com"),[primary,sameHost])
        XCTAssertEqual(order(host,known:[host]),[primary])
    }
}
