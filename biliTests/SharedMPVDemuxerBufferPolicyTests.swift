import Foundation
import XCTest
#if os(macOS)
@testable import CiliciliMac
#else
@testable import bili
#endif

final class SharedMPVDemuxerBufferPolicyTests:XCTestCase {
    func testBothNativeAdaptersUseExactExistingMobileManagedConfiguration() throws {
        let normal=try XCTUnwrap(MPVDemuxerBufferPolicy.configuration(profile:.mobile,prefersConservativePlayback:false))
        let constrained=try XCTUnwrap(MPVDemuxerBufferPolicy.configuration(profile:.mobile,prefersConservativePlayback:true))
        XCTAssertEqual(normal,MPVDemuxerBufferPolicy.configuration(prefersConservativePlayback:false))
        XCTAssertEqual(constrained,MPVDemuxerBufferPolicy.configuration(prefersConservativePlayback:true))
        XCTAssertEqual(normal,.init(maxBytes:67_108_864,maxBackBytes:16_777_216,cacheSecs:20,hysteresisSecs:13))
        XCTAssertEqual(constrained,.init(maxBytes:29_360_128,maxBackBytes:8_388_608,cacheSecs:12,hysteresisSecs:8))
        let options=Dictionary(uniqueKeysWithValues:MPVDemuxerBufferPolicy.startupOptions(configuration:normal))
        XCTAssertEqual(options,["cache":"yes","demuxer-max-bytes":"67108864","demuxer-max-back-bytes":"16777216",
                                "cache-secs":"20","demuxer-hysteresis-secs":"13"])
        XCTAssertEqual(MPVDemuxerBufferPolicy.rateTarget(profile:.mobile,playbackRate:3,prefersConservativePlayback:false),.init(cacheSecs:60,hysteresisSecs:40))
        XCTAssertEqual(MPVDemuxerBufferPolicy.rateTarget(profile:.mobile,playbackRate:3,prefersConservativePlayback:true),.init(cacheSecs:30,hysteresisSecs:20))
        XCTAssertEqual(MPVDemuxerBufferPolicy.rateTarget(profile:.mobile,playbackRate:.greatestFiniteMagnitude,prefersConservativePlayback:false),.init(cacheSecs:60,hysteresisSecs:40))
        #if os(macOS)
        // The exact real Mac option adapter consumes the same options. Default
        // control has no new native buffering keys; no libmpv defaults guessed.
        let control=Dictionary(uniqueKeysWithValues:MacMPVStartupOptions.requiredOptions(forceHardwareDecode:true,initiallyPaused:true))
        let managed=Dictionary(uniqueKeysWithValues:MacMPVStartupOptions.requiredOptions(forceHardwareDecode:true,initiallyPaused:true,demuxerBuffer:normal))
        for (key,value) in options {XCTAssertNil(control[key]);XCTAssertEqual(managed[key],value)}
        XCTAssertEqual(managed.filter{!options.keys.contains($0.key)},control)
        #endif
    }
    func testDesktopOverrideIsBoundedAndNeverOverridesConservativeBudget() throws {
        XCTAssertNil(MPVDemuxerBufferPolicy.configuration(profile:.nativeDefaults,prefersConservativePlayback:false))
        XCTAssertTrue(MPVDemuxerBufferPolicy.startupOptions(configuration:nil).isEmpty)
        XCTAssertNil(MPVDemuxerBufferPolicy.rateTarget(profile:.nativeDefaults,playbackRate:3,prefersConservativePlayback:true))
        XCTAssertEqual(MPVDemuxerBufferPolicy.desktopManagedProfile(),.mobile)
        let desktop=MPVDemuxerBufferPolicy.desktopManagedProfile(normalMaxMiB:999,normalBackMiB:999,normalSeconds:999)
        let normal=try XCTUnwrap(MPVDemuxerBufferPolicy.configuration(profile:desktop,prefersConservativePlayback:false))
        XCTAssertEqual(normal,.init(maxBytes:134_217_728,maxBackBytes:33_554_432,cacheSecs:60,hysteresisSecs:40))
        XCTAssertEqual(MPVDemuxerBufferPolicy.configuration(profile:desktop,prefersConservativePlayback:true),
                       MPVDemuxerBufferPolicy.configuration(prefersConservativePlayback:true))
        XCTAssertEqual(MPVDemuxerBufferPolicy.rateTarget(profile:desktop,playbackRate:3,prefersConservativePlayback:true),
                       MPVDemuxerBufferPolicy.rateTarget(profile:.mobile,playbackRate:3,prefersConservativePlayback:true))
    }
    func testMacControlAndExplicitManagedExperimentSelection() throws {
        let suite="cc.bili.tests.sharedDemux.\(UUID().uuidString)"
        let defaults=try XCTUnwrap(UserDefaults(suiteName:suite))
        defer{defaults.removePersistentDomain(forName:suite)}
        XCTAssertEqual(MPVDemuxerBufferPolicy.macResourceProfile(isLocal:false,defaults:defaults),.nativeDefaults)
        defaults.set(true,forKey:"experimentalMacManagedDemuxerBuffer")
        XCTAssertEqual(MPVDemuxerBufferPolicy.macResourceProfile(isLocal:true,defaults:defaults),.nativeDefaults)
        #if DEBUG
        XCTAssertEqual(MPVDemuxerBufferPolicy.macResourceProfile(isLocal:false,defaults:defaults),.mobile)
        defaults.set(96,forKey:"experimentalMacDemuxerMaxMiB");defaults.set(24,forKey:"experimentalMacDemuxerBackMiB")
        defaults.set(40,forKey:"experimentalMacDemuxerSeconds")
        XCTAssertEqual(MPVDemuxerBufferPolicy.macResourceProfile(isLocal:false,defaults:defaults),
                       MPVDemuxerBufferPolicy.desktopManagedProfile(normalMaxMiB:96,normalBackMiB:24,normalSeconds:40))
        #else
        XCTAssertEqual(MPVDemuxerBufferPolicy.macResourceProfile(isLocal:false,defaults:defaults),.nativeDefaults)
        #endif
    }
}
