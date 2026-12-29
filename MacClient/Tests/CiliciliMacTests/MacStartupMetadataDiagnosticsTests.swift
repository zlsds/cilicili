import XCTest
@testable import CiliciliMac

final class MacStartupMetadataDiagnosticsTests:XCTestCase {
    func testDetailPhaseKeysDoNotDuplicateExistingActualResume(){
        let keys=Set(MacDemandDetailPhase.allCases.map(\.rawValue))
        XCTAssertEqual(keys.count,4)
        XCTAssertFalse(keys.contains("macDetailRequestStartedMs"))
    }
    #if DEBUG
    func testViewportDiagnosticsDeduplicateSameDecisionAndFenceGeneration(){
        var budget=MacViewportStartupDiagnosticBudget()
        let old=UUID(),current=UUID(),ticket=UUID()
        XCTAssertFalse(budget.shouldEmit(generation:old,currentGeneration:current,decision:.admitted,bvid:"BVFixture",ticket:ticket))
        XCTAssertTrue(budget.shouldEmit(generation:current,currentGeneration:current,decision:.admitted,bvid:"BVFixture",ticket:ticket))
        XCTAssertFalse(budget.shouldEmit(generation:current,currentGeneration:current,decision:.admitted,bvid:"BVFixture",ticket:ticket))
        XCTAssertTrue(budget.shouldEmit(generation:current,currentGeneration:current,decision:.ready,bvid:"BVFixture",ticket:ticket))
        XCTAssertTrue(budget.shouldEmit(generation:current,currentGeneration:current,decision:.admitted,bvid:"BVFixture",ticket:UUID()))
        XCTAssertTrue(budget.shouldEmit(generation:current,currentGeneration:current,decision:.appInactive))
        XCTAssertFalse(budget.shouldEmit(generation:old,currentGeneration:current,decision:.cancelled,bvid:"BVFixture",ticket:ticket))
        XCTAssertFalse(budget.shouldEmit(generation:current,currentGeneration:current,decision:.appInactive))
    }
    func testViewportDiagnosticBudgetDoesNotCarryAcrossGenerationOrResetFromStaleCallback(){
        var budget=MacViewportStartupDiagnosticBudget()
        let generation=UUID(),next=UUID()
        for index in 0..<MacViewportStartupDiagnosticBudget.limit {
            XCTAssertTrue(budget.shouldEmit(generation:generation,currentGeneration:generation,
                decision:.dwellScheduled,bvid:"BVFixture\(index)",ticket:UUID()))
        }
        XCTAssertFalse(budget.shouldEmit(generation:generation,currentGeneration:generation,decision:.appInactive))
        XCTAssertTrue(budget.shouldEmit(generation:next,currentGeneration:next,decision:.appInactive))
        XCTAssertFalse(budget.shouldEmit(generation:generation,currentGeneration:next,decision:.cancelled))
        XCTAssertFalse(budget.shouldEmit(generation:next,currentGeneration:next,decision:.appInactive))
    }
    #endif
}
