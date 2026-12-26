import XCTest
@testable import CiliciliMac

func sharedPlaybackEntryOwnershipFixtures(_ check: (Bool, String) -> Void) {
    var owner = PlayURLLoadCoordinator()
    let first=owner.begin(entryIntent:.newOpen)!
    check(owner.owns(first,entryIntent:.newOpen),"new open owns")
    check(!owner.owns(first,entryIntent:.recovery),"same ID cannot masquerade as recovery")
    check(owner.consumeRestart(.pageHydration,for:first),"consume one hydration")
    let history=owner.begin(entryIntent:.historyContinuation,continuing:first)!
    check(history != first && !owner.owns(first),"old callback retired")
    check(owner.owns(history,entryIntent:.historyContinuation),"history continuation is typed")
    check(!owner.consumeRestart(.pageHydration,for:history),"owned continuation retains budget")
    let manual=owner.begin(entryIntent:.manualPage)!
    check(!owner.owns(history) && owner.owns(manual,entryIntent:.manualPage),"explicit selection retires history")
    check(owner.consumeRestart(.pageHydration,for:manual),"explicit page obtains own budget")
    let recovery=owner.begin(entryIntent:.recovery)!
    check(!owner.owns(manual) && owner.owns(recovery,entryIntent:.recovery),"recovery retires stale URL resolution")
    check(!PlaybackLoadEntryIntent.recovery.allowsStartupCache,"recovery cannot claim prewarmed PlayURL")
    check(!PlaybackLoadEntryIntent.recovery.allowsNetworkFailureCacheFallback,"recovery cannot restore stale cached URL")
    check(!PlaybackLoadEntryIntent.recovery.allowsHistoryCIDRedirect,"recovery preserves part")
    check(PlaybackLoadEntryIntent.newOpen.allowsStartupCache,"normal open still caches")
    check(PlaybackLoadEntryIntent.manualPage.allowsStartupCache && !PlaybackLoadEntryIntent.manualPage.allowsHistoryCIDRedirect,"manual part")
    check(PlaybackLoadEntryIntent.historyContinuation.allowsStartupCache && !PlaybackLoadEntryIntent.historyContinuation.allowsHistoryCIDRedirect,"history continuation")
    owner.invalidate()
    check(!owner.owns(recovery),"close invalidates recovery callback")
    check(owner.begin(entryIntent:.recovery,continuing:recovery)==nil,"closed continuation cannot restart")
    check(!owner.consumeRestart(.scopeChange,for:recovery),"closed work cannot spend budget")
    let later=owner.begin(entryIntent:.newOpen)!
    check(later != recovery && owner.owns(later,entryIntent:.newOpen),"fresh open never reuses closed ID")
    check(!owner.owns(recovery,entryIntent:.recovery),"stale recovery cannot apply")
}
final class SharedPlaybackEntryOwnershipTests: XCTestCase {
    func testCrossPlatformEntryOwnership() {
        sharedPlaybackEntryOwnershipFixtures { XCTAssertTrue($0,$1) }
    }
}
