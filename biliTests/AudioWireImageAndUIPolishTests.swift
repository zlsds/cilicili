import AVFoundation
import Compression
import SwiftUI
import UIKit
import XCTest

@testable import bili

final class AudioWireImageAndUIPolishTests: XCTestCase {
    // MARK: - PlaybackInterruptionIntent & Audio Session Event Decoding

    func testPlaybackInterruptionIntentResumesSameItemOnce() {
        var intent = PlaybackInterruptionIntent<String>()
        intent.play("item-A", rate: 1.5)
        XCTAssertFalse(intent.interrupted)

        intent.interrupt("item-A")
        XCTAssertTrue(intent.interrupted)

        let resumedRate = intent.finish("item-A", allowed: true)
        XCTAssertEqual(resumedRate, 1.5)
        XCTAssertFalse(intent.interrupted)
        XCTAssertNil(intent.finish("item-A", allowed: true))
    }

    func testPlaybackInterruptionIntentRejectsSwitchedItemResume() {
        var intent = PlaybackInterruptionIntent<String>()
        intent.play("item-A", rate: 1.0)
        intent.interrupt("item-A")

        // Stale recommendation for item-A after switching to item-B must not resume.
        intent.play("item-B", rate: 2.0)
        XCTAssertFalse(intent.interrupted)
        XCTAssertNil(intent.finish("item-A", allowed: true))

        // Recommendation targeting wrong item while interrupted is also rejected and cleared.
        intent.interrupt("item-B")
        XCTAssertNil(intent.finish("item-A", allowed: true))
        XCTAssertFalse(intent.interrupted)
    }

    func testPlaybackInterruptionIntentRejectsDisallowedOrInvalidRate() {
        var intent = PlaybackInterruptionIntent<String>()
        intent.play("item-A", rate: 1.25)
        intent.interrupt("item-A")
        XCTAssertNil(intent.finish("item-A", allowed: false))

        intent.play("item-A", rate: 0)
        XCTAssertNil(intent.source)
        intent.play("item-A", rate: .nan)
        XCTAssertNil(intent.source)
    }

    func testPlaybackAudioSessionEventDecoderLegacyAndRouteChange() {
        let began = PlaybackAudioSessionEventDecoder.decodeLegacyInterruption(userInfo: [
            AVAudioSessionInterruptionTypeKey: NSNumber(value: AVAudioSession.InterruptionType.began.rawValue)
        ])
        XCTAssertEqual(began, .systemInterruption)

        let endedResume = PlaybackAudioSessionEventDecoder.decodeLegacyInterruption(userInfo: [
            AVAudioSessionInterruptionTypeKey: NSNumber(value: AVAudioSession.InterruptionType.ended.rawValue),
            AVAudioSessionInterruptionOptionKey: NSNumber(
                value: AVAudioSession.InterruptionOptions.shouldResume.rawValue),
        ])
        XCTAssertEqual(endedResume, .recommendation(true))

        let routeLost = PlaybackAudioSessionEventDecoder.decodeRouteChange(userInfo: [
            AVAudioSessionRouteChangeReasonKey: NSNumber(
                value: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue)
        ])
        XCTAssertEqual(routeLost, .outputLost)
    }

    // MARK: - LiveDanmakuService Bounded Decompression

    private static func compress(_ data: Data, algorithm: compression_algorithm) -> Data? {
        guard !data.isEmpty else { return nil }
        return data.withUnsafeBytes { sourceBuffer -> Data? in
            guard let sourcePointer = sourceBuffer.bindMemory(to: UInt8.self).baseAddress else { return nil }
            let destinationCapacity = max(data.count * 2, 1_024)
            let destinationPointer = UnsafeMutablePointer<UInt8>.allocate(capacity: destinationCapacity)
            defer { destinationPointer.deallocate() }
            let encodedSize = compression_encode_buffer(
                destinationPointer, destinationCapacity, sourcePointer, data.count, nil, algorithm)
            guard encodedSize > 0 else { return nil }
            return Data(bytes: destinationPointer, count: encodedSize)
        }
    }

    func testLiveDanmakuDecompressionGuardValidZlibAndBrotli() throws {
        let payload = Data(repeating: 0x41, count: 4_096)

        let zlibData = try XCTUnwrap(Self.compress(payload, algorithm: COMPRESSION_ZLIB))
        XCTAssertEqual(
            LiveDanmakuDecompressionGuard.decompressBounded(zlibData, algorithm: COMPRESSION_ZLIB),
            payload)

        let brotliData = try XCTUnwrap(Self.compress(payload, algorithm: COMPRESSION_BROTLI))
        XCTAssertEqual(
            LiveDanmakuDecompressionGuard.decompressBounded(brotliData, algorithm: COMPRESSION_BROTLI),
            payload)
    }

    func testLiveDanmakuDecompressionGuardRejectsOversizedBomb() throws {
        let payload = Data(repeating: 0x42, count: 128 * 1024)
        let compressed = try XCTUnwrap(Self.compress(payload, algorithm: COMPRESSION_ZLIB))
        XCTAssertLessThan(compressed.count, 16 * 1024)
        XCTAssertNil(
            LiveDanmakuDecompressionGuard.decompressBounded(
                compressed, algorithm: COMPRESSION_ZLIB, maxBytes: 16 * 1024))
    }

    func testLiveDanmakuDecompressionGuardRejectsMalformedInputWithoutHanging() {
        XCTAssertNil(LiveDanmakuDecompressionGuard.decompressBounded(Data(), algorithm: COMPRESSION_BROTLI))
        XCTAssertNil(
            LiveDanmakuDecompressionGuard.decompressBounded(
                Data([0xDE, 0xAD, 0xBE, 0xEF, 0x01, 0x02]), algorithm: COMPRESSION_BROTLI))
    }

    func testLiveDanmakuParserRejectsNestingBeyondDepthThree() throws {
        let json = #"{"cmd":"DANMU_MSG","info":[[0,1,25,16777215,1700000000000,0,0,"",0,0,0,"",0,"",0,{}],"嵌套测试",[123,"测试员"]]}"#
        let baseFrame = LiveDanmakuService.encodePacketForTesting(
            operation: 5, version: 0, body: Data(json.utf8))

        // Wrap 3 times (depth 0 -> 1 -> 2 -> 3): should succeed.
        var depth3Frame = baseFrame
        for _ in 0..<3 {
            let compressed = try XCTUnwrap(Self.compress(depth3Frame, algorithm: COMPRESSION_ZLIB))
            depth3Frame = LiveDanmakuService.encodePacketForTesting(operation: 5, version: 2, body: compressed)
        }
        let validParsed = LiveDanmakuService.parseWebSocketFrame(depth3Frame, roomID: 1, startDate: .distantPast)
        XCTAssertEqual(validParsed.items.count, 1)

        // Wrap 1 more time (4 compression layers > maxNestingDepth 3): should be rejected.
        let depth4Compressed = try XCTUnwrap(Self.compress(depth3Frame, algorithm: COMPRESSION_ZLIB))
        let depth4Frame = LiveDanmakuService.encodePacketForTesting(
            operation: 5, version: 2, body: depth4Compressed)
        let rejectedParsed = LiveDanmakuService.parseWebSocketFrame(depth4Frame, roomID: 1, startDate: .distantPast)
        XCTAssertTrue(rejectedParsed.items.isEmpty)
    }

    // MARK: - Strict gRPC Framing & Status Validation

    func testGrpcWireFramePolicyStatusValidation() {
        XCTAssertNil(GrpcWireFramePolicy.nonZeroStatus(in: [:]))
        XCTAssertNil(GrpcWireFramePolicy.nonZeroStatus(in: ["grpc-status": "0", "bili-status-code": "0"]))

        let statusError = GrpcWireFramePolicy.nonZeroStatus(in: ["GRPC-Status": "12"])
        XCTAssertEqual(statusError?.header, "grpc-status")
        XCTAssertEqual(statusError?.code, 12)

        let nonNumeric = GrpcWireFramePolicy.nonZeroStatus(in: ["grpc-status": "internal"])
        XCTAssertEqual(nonNumeric?.header, "grpc-status")
        XCTAssertEqual(nonNumeric?.code, 1)
    }

    func testGrpcUnframeRejectsFramesLargerThan8MB() throws {
        var oversized = Data([0])
        var lengthBE = UInt32(GrpcWireFramePolicy.maxFrameBytes + 1).bigEndian
        withUnsafeBytes(of: &lengthBE) { oversized.append(contentsOf: $0) }
        XCTAssertThrowsError(try BiliListenerPlaylistCodec.unframe(oversized))

        let payload = Data([0x08, 0x01])
        let validFrame = BiliListenerPlaylistCodec.frame(payload)
        XCTAssertEqual(try BiliListenerPlaylistCodec.unframe(validFrame), payload)
    }

    // MARK: - RemoteImageCache Coalescing & Disk Persistence Policy

    func testRemoteImageBucketCoalescingPolicyPrefersSmallestLargerBucket() {
        XCTAssertEqual(
            RemoteImageBucketCoalescingPolicy.reusableLargerBucket(
                requestedPixelSize: 320, availablePixelSizes: [160, 480, 960, 0]),
            480)
        XCTAssertEqual(
            RemoteImageBucketCoalescingPolicy.reusableLargerBucket(
                requestedPixelSize: 640, availablePixelSizes: [320, 0]),
            0)
        XCTAssertNil(
            RemoteImageBucketCoalescingPolicy.reusableLargerBucket(
                requestedPixelSize: 640, availablePixelSizes: [160, 320, 480]))
    }

    func testDecodedMemoryStoreReusesLargerBucketBeyondDoubleTargetSize() throws {
        let store = RemoteImageDecodedMemoryStore()
        let url = try XCTUnwrap(URL(string: "https://i0.hdslb.com/bfs/archive/coalesce.jpg"))
        let image = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24)).image { ctx in
            UIColor.systemRed.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 24, height: 24))
        }
        let largeKey = RemoteImageDecodedMemoryStore.cacheKeyString(
            for: url, scale: 2, targetPixelSize: 1_200, decodePolicy: .standard)
        store.store(
            image, forCacheKey: largeKey,
            identity: url.absoluteString.biliImageCacheIdentityURLString(),
            sourcePixelSize: CGSize(width: 1_200, height: 675))

        let reused = store.image(for: url, scale: 2, targetPixelSize: 200, decodePolicy: .standard)
        XCTAssertNotNil(reused)
    }

    func testRemoteImageDiskPersistencePolicyGuardsNoStoreSetCookieAndByteCap() {
        let limit = RemoteImageResponseCachePolicy.maximumDownloadedBytes
        XCTAssertTrue(
            RemoteImageResponseCachePolicy.allowsDiskPersistence(
                statusCode: 200, headers: ["Cache-Control": "public, max-age=86400"], byteCount: 1024))
        XCTAssertFalse(
            RemoteImageResponseCachePolicy.allowsDiskPersistence(
                statusCode: 200, headers: ["Cache-Control": "no-store, max-age=0"], byteCount: 1024))
        XCTAssertFalse(
            RemoteImageResponseCachePolicy.allowsDiskPersistence(
                statusCode: 200, headers: ["Set-Cookie": "sid=abc"], byteCount: 1024))
        XCTAssertFalse(
            RemoteImageResponseCachePolicy.allowsDiskPersistence(
                statusCode: 200, headers: [:], byteCount: limit + 1))
        XCTAssertFalse(
            RemoteImageResponseCachePolicy.allowsDiskPersistence(
                statusCode: 404, headers: [:], byteCount: 1024))
    }

    // MARK: - OLED Pure-Black & Dark-Mode Cover Dimming Settings

    func testOLEDPureBlackAndCoverDimmingPolicyAndBackupRoundTrip() async throws {
        XCTAssertFalse(AppOLEDBackgroundPolicy.usesPureBlack(enabled: false, colorScheme: .dark))
        XCTAssertFalse(AppOLEDBackgroundPolicy.usesPureBlack(enabled: true, colorScheme: .light))
        XCTAssertTrue(AppOLEDBackgroundPolicy.usesPureBlack(enabled: true, colorScheme: .dark))
        XCTAssertEqual(AppOLEDBackgroundPolicy.coverDimmingOpacity(enabled: true, colorScheme: .light), 0)
        XCTAssertEqual(AppOLEDBackgroundPolicy.coverDimmingOpacity(enabled: true, colorScheme: .dark), 0.14)

        let sourceSuite = "cc.bili.tests.oled.source.\(UUID().uuidString)"
        let targetSuite = "cc.bili.tests.oled.target.\(UUID().uuidString)"
        let sourceDefaults = try XCTUnwrap(UserDefaults(suiteName: sourceSuite))
        let targetDefaults = try XCTUnwrap(UserDefaults(suiteName: targetSuite))
        defer {
            sourceDefaults.removePersistentDomain(forName: sourceSuite)
            targetDefaults.removePersistentDomain(forName: targetSuite)
        }

        await MainActor.run {
            XCTAssertTrue(SettingsBackupKeyFilter.isEligibleKey(LibraryStore.oledPureBlackEnabledKey))
            XCTAssertTrue(SettingsBackupKeyFilter.isEligibleKey(LibraryStore.darkModeCoverDimmingEnabledKey))

            let store = LibraryStore(userDefaults: sourceDefaults)
            XCTAssertFalse(store.oledPureBlackEnabled)
            XCTAssertFalse(store.darkModeCoverDimmingEnabled)

            store.setOledPureBlackEnabled(true)
            store.setDarkModeCoverDimmingEnabled(true)

            let reloaded = LibraryStore(userDefaults: sourceDefaults)
            XCTAssertTrue(reloaded.oledPureBlackEnabled)
            XCTAssertTrue(reloaded.darkModeCoverDimmingEnabled)
        }

        let archive = SettingsBackupService.exportArchive(from: sourceDefaults, appVersion: "2.1.1", buildNumber: "1050")
        let jsonData = try SettingsBackupService.encodeJSON(archive)
        let decoded = try SettingsBackupService.decodeJSON(jsonData)
        _ = try SettingsBackupService.importArchive(decoded, into: targetDefaults)

        await MainActor.run {
            let restored = LibraryStore(userDefaults: targetDefaults)
            XCTAssertTrue(restored.oledPureBlackEnabled)
            XCTAssertTrue(restored.darkModeCoverDimmingEnabled)
        }
    }
}
