import Foundation
import QuartzCore
import XCTest
import os
#if os(macOS)
@testable import CiliciliMac
#else
@testable import bili
#endif

/// Offline deterministic ASCII only. All request/response plumbing is injected.
final class VerifiedStartupPrefixExperimentTests: XCTestCase {
    private typealias Prefix = HLSVerifiedStartupPrefix
    private let primary = URL(string: "https://upos-sz-mirrorali.bilivideo.com/fixture?sig=one")!
    private let alternate = URL(string: "https://upos-sz-mirrorhw.bilivideo.com/fixture?sig=two")!
    private let etag = "\"asset-A\""
    private let payload = Data((0..<(96 * 1024)).map { UInt8(65 + ($0 % 26)) })
    private let prefixLength = 32 * 1024

    private func owner(
        session: String = "session-one", account: String? = "account-one",
        network: UInt64 = 3, seek: UInt64 = 9, expiry: Date,
        urls: [URL]? = nil
    ) -> Prefix.Owner {
        .init(scope: .init(sessionID: session, accountScope: account,
            representationID: "synthetic-video-A", approvedURLs: urls ?? [primary, alternate],
            isAutomaticSelection: true),
            networkGeneration: network, seekGeneration: seek, reusableUntil: expiry)
    }

    private func proof(
        owner: Prefix.Owner, scripted: PrefixExperimentTransport.Reply? = nil,
        live: @escaping @Sendable () -> Bool = { true }, deadline: CFTimeInterval? = nil,
        count: Int? = nil, start: Int = 0,
        network: (@Sendable () -> UInt64)? = nil
    ) async throws -> Prefix? {
        let url = primary
        let count = count ?? prefixLength
        let range = HTTPByteRange(start: Int64(start), endInclusive: Int64(start + count - 1))
        let request = HLSRemoteRangeStreamer.makeRangeRequest(url: url, range: range, headers: [:],
            ifRangeStrongETag: etag, forceIdentityEncoding: true)
        let reply = scripted ?? .init(etag: etag, total: Int64(payload.count),
            chunks: [Data(payload[start..<(start + count)])])
        let transport = PrefixExperimentTransport { _, _, _ in reply }
        let prefix = try await Prefix.verify(stream: transport.start(request: request),
            request: request, owner: owner, totalLength: Int64(payload.count), strongETag: etag,
            deadlineAt: deadline ?? CACurrentMediaTime() + 1, isCurrentOwner: live,
            currentNetworkGeneration: network ?? { owner.networkGeneration })
        XCTAssertEqual(transport.requests.count, 1)
        if prefix != nil { XCTAssertEqual(transport.cancelCount, 0, "Clean exact EOF must not be cancelled") }
        return prefix
    }

    private func policy(owner: Prefix.Owner, evidence: PrefixExperimentEvidence? = nil) -> HLSRemoteIdentityPolicy {
        .init(expectedTotalLength: Int64(payload.count), expectedStrongETag: etag,
            currentNetworkGeneration: { owner.networkGeneration },
            isCandidateRejectedInEpoch: { url, _ in evidence?.rejected.withLock { $0.contains(url) } ?? false },
            onDeterministicIdentityFailure: { url, _, _ in evidence?.rejected.withLock { $0.insert(url) }; },
            onBeforeResumeAttempt: { _ in evidence?.resumes.withLock { $0 += 1 }; return true },
            onVerifiedLegDelivered: { url, _, _, _ in evidence?.delivered.withLock { $0.append(url) } })
    }

    private func header(for range: HTTPByteRange) -> Data {
        Data("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(range.start)-\(range.endInclusive)/\(payload.count)\r\nContent-Length: \(range.length)\r\nETag: \(etag)\r\n\r\n".utf8)
    }

    private func transport() -> PrefixExperimentTransport {
        let payload = payload, etag = etag
        return PrefixExperimentTransport { _, range, _ in
            .init(etag: etag, total: Int64(payload.count),
                chunks: [Data(payload[Int(range.start)...Int(range.endInclusive)])])
        }
    }

    private func stream(
        range: HTTPByteRange, owner: Prefix.Owner, prefix: Prefix, sink: PrefixExperimentSink,
        transport: PrefixExperimentTransport, evidence: PrefixExperimentEvidence = .init(),
        primary: URL? = nil, fallbacks: [URL] = [], live: @escaping @Sendable () -> Bool = { true }
    ) async throws -> HLSRemoteRangeStreamer.StreamResult {
        try await HLSRemoteRangeStreamer.streamResilient(range: range, from: primary ?? self.primary, fallbackURLs: fallbacks,
            headers: [:], responseHeader: header(for: range), sink: sink, cacheLimit: 0,
            closesConnection: true, transport: transport, identityPolicy: policy(owner: owner, evidence: evidence),
            onFirstByteReceived: { _, _, _, _ in evidence.networkFirstBytes.withLock { $0 += 1 } },
            onFirstChunkSent: { _ in evidence.networkFirstChunks.withLock { $0 += 1 } },
            experimentalPrefix: .init(prefix: prefix, currentOwner: owner, isCurrentOwner: live))
    }

    private func assertResponse(_ sink: PrefixExperimentSink, range: HTTPByteRange,
                                file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(sink.bytes, header(for: range) + payload[Int(range.start)...Int(range.endInclusive)],
            file: file, line: line)
        XCTAssertTrue(sink.closed, file: file, line: line)
    }

    func testContainedAndDuplicateRequestsUseIndependentOffsetsWithoutNetworkOrHealthEvidence() async throws {
        let owner = owner(expiry: Date().addingTimeInterval(120))
        let verified = try await proof(owner: owner)
        let prefix = try XCTUnwrap(verified)
        let range = HTTPByteRange(start: 13, endInclusive: Int64(prefixLength - 100))
        let upstream = transport(), evidence = PrefixExperimentEvidence()
        for _ in 0..<2 {
            let sink = PrefixExperimentSink()
            let result = try await stream(range: range, owner: owner, prefix: prefix,
                sink: sink, transport: upstream, evidence: evidence)
            XCTAssertEqual(result.verifiedPrefixBytes, Int(range.length))
            XCTAssertEqual(result.bytesReceived, Int(range.length))
            XCTAssertNil(result.responderURL)
            XCTAssertEqual(result.finalLegBytes, 0)
            XCTAssertEqual(result.resumedCount, 0)
            XCTAssertEqual(sink.writes, 1)
            assertResponse(sink, range: range)
        }
        XCTAssertTrue(upstream.requests.isEmpty)
        XCTAssertTrue(evidence.delivered.withLock { $0.isEmpty })
        XCTAssertEqual(evidence.networkFirstBytes.withLock { $0 }, 0)
        XCTAssertEqual(evidence.networkFirstChunks.withLock { $0 }, 0)
    }

    func testOpenEndedResolvedRangeAndPartialOverlapUseOneHeaderAndExactIfRangeTail() async throws {
        let owner = owner(expiry: Date().addingTimeInterval(120))
        let verified = try await proof(owner: owner)
        let prefix = try XCTUnwrap(verified)
        for start in [0, prefixLength / 2] {
            // Relay resolves GET bytes=start- against the pinned object length.
            let raw = HTTPByteRange(start: Int64(start), endInclusive: .max)
            let range = try XCTUnwrap(MPVStableVideoRangeRelay.resolveRange(raw, totalLength: Int64(payload.count)))
            let upstream = transport(), sink = PrefixExperimentSink(), evidence = PrefixExperimentEvidence()
            let result = try await stream(range: range, owner: owner, prefix: prefix,
                sink: sink, transport: upstream, evidence: evidence)
            XCTAssertEqual(result.verifiedPrefixBytes, prefixLength - start)
            XCTAssertEqual(result.bytesReceived, Int(range.length))
            XCTAssertEqual(result.finalLegBytes, Int64(payload.count - prefixLength))
            XCTAssertEqual(upstream.requests.count, 1)
            XCTAssertEqual(upstream.requests.first?.value(forHTTPHeaderField: "Range"),
                "bytes=\(prefixLength)-\(payload.count - 1)")
            XCTAssertEqual(upstream.requests.first?.value(forHTTPHeaderField: "If-Range"), etag)
            XCTAssertEqual(upstream.requests.first?.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
            XCTAssertEqual(evidence.delivered.withLock { $0 }, [primary]) // real tail only
            XCTAssertEqual(evidence.networkFirstBytes.withLock { $0 }, 1)
            XCTAssertEqual(evidence.networkFirstChunks.withLock { $0 }, 1)
            assertResponse(sink, range: range)
        }
    }

    func testRejectedProofIncludesShortOversizedHeaderIdentityRedirectAndExpiredOwner() async throws {
        let expiry = Date().addingTimeInterval(120)
        let current = owner(expiry: expiry)
        let exact = Data(payload.prefix(prefixLength))
        let total = Int64(payload.count)
        enum Failure: Equatable { case body, identity, responder, status(Int), network }
        let invalid: [(PrefixExperimentTransport.Reply, Failure)] = [
            (.init(etag: etag, total: total, chunks: [Data(exact.dropLast())]), .body),
            (.init(etag: etag, total: total, chunks: [exact + Data([65])]), .body),
            (.init(etag: "\"wrong\"", total: total, chunks: [exact]), .identity),
            (.init(etag: "W/\(etag)", total: total, chunks: [exact]), .identity),
            (.init(etag: etag, total: total + 1, chunks: [exact]), .identity),
            (.init(etag: etag, total: total, chunks: [exact], responseURL: alternate), .responder),
            (.init(etag: etag, total: total, chunks: [exact], responseStatus: 302), .status(302)),
            (.init(etag: etag, total: total, chunks: [exact], responseStatus: 200), .identity),
            (.init(etag: etag, total: total, chunks: [exact], contentEncoding: "gzip"), .identity),
            (.init(etag: etag, total: total, chunks: [exact], terminalError: URLError(.networkConnectionLost)), .network),
        ]
        for (scripted, expected) in invalid {
            do {
                _ = try await proof(owner: current, scripted: scripted)
                XCTFail("Expected classified rejection, not a usable proof")
            } catch Prefix.VerificationFailure.bodyLengthMismatch {
                XCTAssertEqual(expected, .body)
            } catch Prefix.VerificationFailure.responderMismatch {
                XCTAssertEqual(expected, .responder)
            } catch is HLSRemoteDeterministicIdentityError {
                XCTAssertEqual(expected, .identity)
            } catch let failure as HLSBridgeRemoteFailure {
                XCTAssertEqual(expected, .status(failure.statusCode ?? -1))
            } catch let error as URLError {
                XCTAssertEqual(expected, .network)
                XCTAssertEqual(error.code, .networkConnectionLost)
            } catch { XCTFail("Unclassified proof error: \(error)") }
        }
        let missing = try await proof(owner: owner(account: nil, expiry: expiry))
        XCTAssertNil(missing)
        let stale = try await proof(owner: owner(expiry: Date().addingTimeInterval(-1)))
        XCTAssertNil(stale)
        let timed = try await proof(owner: current, deadline: CACurrentMediaTime() - 1)
        XCTAssertNil(timed)
        let cancelledOwner = try await proof(owner: current, live: { false })
        XCTAssertNil(cancelledOwner)
    }

    func testOwnerOrSignatureMismatchFallsBackToWholeRangeWithoutInjectingOldBytes() async throws {
        let expiry = Date().addingTimeInterval(120)
        let current = owner(expiry: expiry)
        let verified = try await proof(owner: current)
        let prefix = try XCTUnwrap(verified)
        let range = HTTPByteRange(start: 0, endInclusive: Int64(payload.count - 1))
        let changed: [Prefix.Owner] = [
            owner(session: "session-two", expiry: expiry),
            owner(account: "account-two", expiry: expiry),
            owner(network: 4, expiry: expiry), owner(seek: 10, expiry: expiry),
            owner(expiry: Date().addingTimeInterval(-1)),
        ]
        for newOwner in changed {
            let sink = PrefixExperimentSink(), upstream = transport()
            let result = try await stream(range: range, owner: newOwner, prefix: prefix, sink: sink, transport: upstream)
            XCTAssertEqual(result.verifiedPrefixBytes, 0)
            XCTAssertEqual(upstream.requests.first?.value(forHTTPHeaderField: "Range"), "bytes=0-\(payload.count - 1)")
            assertResponse(sink, range: range)
        }
        let newSignature = URL(string: "https://upos-sz-mirrorali.bilivideo.com/fixture?sig=new")!
        let newOwner = owner(expiry: expiry, urls: [newSignature, alternate])
        let sink = PrefixExperimentSink(), upstream = transport()
        let result = try await stream(range: range, owner: newOwner, prefix: prefix,
            sink: sink, transport: upstream, primary: newSignature)
        XCTAssertEqual(result.verifiedPrefixBytes, 0)
        XCTAssertEqual(upstream.requests.first?.url, newSignature)
        XCTAssertEqual(upstream.requests.first?.value(forHTTPHeaderField: "Range"), "bytes=0-\(payload.count - 1)")
        assertResponse(sink, range: range)
    }

    func testNonOverlappingRangeNeverInjectsPrefixAndLiveNetworkMismatchAborts() async throws {
        let owner = owner(expiry: Date().addingTimeInterval(120))
        let verified = try await proof(owner: owner)
        let prefix = try XCTUnwrap(verified)
        let range = HTTPByteRange(start: Int64(prefixLength + 100), endInclusive: Int64(payload.count - 1))
        let upstream = transport(), sink = PrefixExperimentSink()
        let result = try await stream(range: range, owner: owner, prefix: prefix, sink: sink, transport: upstream)
        XCTAssertEqual(result.verifiedPrefixBytes, 0)
        XCTAssertEqual(upstream.requests.first?.value(forHTTPHeaderField: "Range"),
            "bytes=\(prefixLength + 100)-\(payload.count - 1)")
        assertResponse(sink, range: range)

        let invalidated = PrefixExperimentSink(), unused = transport()
        var changedNetwork = policy(owner: owner)
        changedNetwork.currentNetworkGeneration = { owner.networkGeneration + 1 }
        do {
            _ = try await HLSRemoteRangeStreamer.streamResilient(range: range, from: primary,
                headers: [:], responseHeader: header(for: range), sink: invalidated, cacheLimit: 0,
                transport: unused, identityPolicy: changedNetwork,
                experimentalPrefix: .init(prefix: prefix, currentOwner: owner, isCurrentOwner: { true }))
            XCTFail("Underlying network epoch changed; must not send or fetch for the old owner")
        } catch is CancellationError {
            XCTAssertTrue(invalidated.closed)
            XCTAssertTrue(invalidated.bytes.isEmpty)
            XCTAssertTrue(unused.requests.isEmpty)
        }
    }

    func testIdentityMismatchAfterPrefixClosesWithoutSecondHeaderOrBody() async throws {
        let owner = owner(expiry: Date().addingTimeInterval(120))
        let verified = try await proof(owner: owner)
        let prefix = try XCTUnwrap(verified)
        let range = HTTPByteRange(start: 0, endInclusive: Int64(payload.count - 1))
        let total = Int64(payload.count), bad = "\"bad\""
        let upstream = PrefixExperimentTransport { _, _, _ in
            .init(etag: bad, total: total, chunks: [Data([66])])
        }
        let sink = PrefixExperimentSink()
        do {
            _ = try await stream(range: range, owner: owner, prefix: prefix, sink: sink, transport: upstream)
            XCTFail("A verified prefix is not authorization to append a different object")
        } catch HLSRangeStreamError.responseAlreadyStarted {
            XCTAssertTrue(sink.closed)
            XCTAssertEqual(sink.writes, 1)
            XCTAssertEqual(sink.bytes, header(for: range) + payload.prefix(prefixLength))
            XCTAssertEqual(upstream.requests.count, 1)
        } catch { XCTFail("Must signal responseAlreadyStarted, not a second HTTP response: \(error)") }
    }

    func testRedirectedFirstTailUsesOnlyDeclaredExactAlternateAtSameOffset() async throws {
        let owner = owner(expiry: Date().addingTimeInterval(120))
        let verified = try await proof(owner: owner)
        let prefix = try XCTUnwrap(verified)
        let range = HTTPByteRange(start: 0, endInclusive: Int64(payload.count - 1))
        let payload = payload, etag = etag, alternate = alternate
        let upstream = PrefixExperimentTransport { _, requested, index in
            if index == 0 {
                // Even an existing approved responder is not the proof's exact request URL.
                return .init(etag: etag, total: Int64(payload.count), chunks: [Data([66])], responseURL: alternate)
            }
            return .init(etag: etag, total: Int64(payload.count),
                chunks: [Data(payload[Int(requested.start)...Int(requested.endInclusive)])])
        }
        let sink = PrefixExperimentSink(), evidence = PrefixExperimentEvidence()
        let result = try await stream(range: range, owner: owner, prefix: prefix,
            sink: sink, transport: upstream, evidence: evidence, fallbacks: [alternate])
        XCTAssertEqual(result.resumedCount, 1)
        XCTAssertEqual(evidence.resumes.withLock { $0 }, 1)
        XCTAssertEqual(upstream.requests.compactMap(\.url), [primary, alternate])
        XCTAssertEqual(upstream.requests.map { $0.value(forHTTPHeaderField: "Range") },
            Array(repeating: "bytes=\(prefixLength)-\(payload.count - 1)", count: 2))
        XCTAssertTrue(upstream.requests.allSatisfy { $0.value(forHTTPHeaderField: "If-Range") == etag })
        XCTAssertEqual(evidence.delivered.withLock { $0 }, [alternate])
        XCTAssertTrue(evidence.rejected.withLock { $0.isEmpty })
        XCTAssertTrue(result.stalledURLs.isEmpty)
        assertResponse(sink, range: range)
    }

    func testShortRealTailResumesSameOriginExactlyAfterMemoryAndDeliveredNetworkBytes() async throws {
        let owner = owner(expiry: Date().addingTimeInterval(120))
        let verified = try await proof(owner: owner)
        let prefix = try XCTUnwrap(verified)
        let range = HTTPByteRange(start: 0, endInclusive: Int64(payload.count - 1))
        let payload = payload, etag = etag, received = 4 * 1024
        let upstream = PrefixExperimentTransport { _, requested, index in
            let start = Int(requested.start)
            let end = index == 0 ? start + received : Int(requested.endInclusive) + 1
            return .init(etag: etag, total: Int64(payload.count), chunks: [Data(payload[start..<end])])
        }
        let sink = PrefixExperimentSink()
        let result = try await stream(range: range, owner: owner, prefix: prefix, sink: sink, transport: upstream)
        XCTAssertEqual(result.resumedCount, 1)
        XCTAssertEqual(result.verifiedPrefixBytes, prefixLength)
        XCTAssertEqual(upstream.requests.compactMap(\.url), [primary, primary])
        XCTAssertEqual(upstream.requests.map { $0.value(forHTTPHeaderField: "Range") }, [
            "bytes=\(prefixLength)-\(payload.count - 1)",
            "bytes=\(prefixLength + received)-\(payload.count - 1)"
        ])
        assertResponse(sink, range: range)
    }

    func testOwnerInvalidationAfterPrefixWriteCancelsBeforeAnyTail() async throws {
        let owner = owner(expiry: Date().addingTimeInterval(120))
        let verified = try await proof(owner: owner)
        let prefix = try XCTUnwrap(verified)
        let range = HTTPByteRange(start: 0, endInclusive: Int64(payload.count - 1))
        let live = OSAllocatedUnfairLock(initialState: true)
        let sink = PrefixExperimentSink(onWrite: { live.withLock { $0 = false } }), upstream = transport()
        do {
            _ = try await stream(range: range, owner: owner, prefix: prefix, sink: sink,
                transport: upstream, live: { live.withLock { $0 } })
            XCTFail("Old owner cannot continue after seek/navigation")
        } catch HLSRangeStreamError.responseAlreadyStarted {
            XCTAssertTrue(sink.closed)
            XCTAssertEqual(sink.bytes, header(for: range) + payload.prefix(prefixLength))
            XCTAssertTrue(upstream.requests.isEmpty)
        } catch { XCTFail("Must abort already-started response: \(error)") }
    }

    func testOwnerChangesDuringFirstRealTailWriteSuppressesOldRouteHealth() async throws {
        let owner = owner(expiry: Date().addingTimeInterval(120))
        let verified = try await proof(owner: owner)
        let prefix = try XCTUnwrap(verified)
        let range = HTTPByteRange(start: 0, endInclusive: Int64(payload.count - 1))
        let live = OSAllocatedUnfairLock(initialState: true)
        let writes = OSAllocatedUnfairLock(initialState: 0)
        let sink = PrefixExperimentSink(onWrite: {
            if writes.withLock({ $0 += 1; return $0 }) == 2 { live.withLock { $0 = false } }
        })
        let upstream = transport(), evidence = PrefixExperimentEvidence()
        do {
            _ = try await stream(range: range, owner: owner, prefix: prefix,
                sink: sink, transport: upstream, evidence: evidence, live: { live.withLock { $0 } })
            XCTFail("Stale connection cannot submit delivery evidence")
        } catch HLSRangeStreamError.responseAlreadyStarted {
            XCTAssertTrue(sink.closed)
            XCTAssertEqual(upstream.requests.count, 1)
            XCTAssertTrue(evidence.delivered.withLock { $0.isEmpty })
            XCTAssertEqual(evidence.resumes.withLock { $0 }, 0)
        } catch { XCTFail("Already started response must abort, not retry: \(error)") }
    }

    func testProofBoundsSensitiveHeadersAndLiveEpochRejectWithoutRead() async throws {
        let owner = owner(expiry: Date().addingTimeInterval(120))
        let atCap = try await proof(owner: owner, count: 64 * 1024)
        XCTAssertNotNil(atCap)
        let tooLarge = try await proof(owner: owner, count: 64 * 1024 + 1)
        XCTAssertNil(tooLarge)
        let shifted = try await proof(owner: owner, start: 1)
        XCTAssertNil(shifted)
        let wrongEpoch = try await proof(owner: owner, network: { owner.networkGeneration + 1 })
        XCTAssertNil(wrongEpoch)
        let range = HTTPByteRange(start: 0, endInclusive: Int64(prefixLength - 1))
        for field in ["Cookie", "Authorization", "Proxy-Authorization"] {
            var request = HLSRemoteRangeStreamer.makeRangeRequest(url: primary, range: range, headers: [:],
                ifRangeStrongETag: etag, forceIdentityEncoding: true)
            request.setValue("fixture-only", forHTTPHeaderField: field)
            let upstream = transport()
            let rejected = try await Prefix.verify(stream: upstream.start(request: request),
                request: request, owner: owner, totalLength: Int64(payload.count), strongETag: etag,
                deadlineAt: CACurrentMediaTime() + 1, isCurrentOwner: { true },
                currentNetworkGeneration: { owner.networkGeneration })
            XCTAssertNil(rejected)
            XCTAssertEqual(upstream.cancelCount, 1)
        }
        let past = Int(Date().timeIntervalSince1970 - 3_600)
        let expiredURL = URL(string: "https://upos-sz-mirrorali.bilivideo.com/fixture?deadline=\(past)")!
        let excludedURL = URL(string: "https://node.mcdn.bilivideo.cn/fixture?sig=one")!
        let expiry = Date().addingTimeInterval(120)
        XCTAssertFalse(self.owner(expiry: expiry, urls: [expiredURL]).permits(expiredURL))
        if SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN() {
            XCTAssertFalse(self.owner(expiry: expiry, urls: [excludedURL]).permits(excludedURL))
        }
    }

    func testConcurrentContainedOverlapAndBoundaryRequestsDoNotShareOffsetAndNilParity() async throws {
        let owner = owner(expiry: Date().addingTimeInterval(120))
        let verified = try await proof(owner: owner)
        let prefix = try XCTUnwrap(verified)
        let ranges = [
            HTTPByteRange(start: 11, endInclusive: Int64(prefixLength - 1)),
            HTTPByteRange(start: Int64(prefixLength / 2), endInclusive: Int64(payload.count - 1)),
            HTTPByteRange(start: Int64(prefixLength), endInclusive: Int64(payload.count - 1))
        ]
        let sinks = (0..<3).map { _ in PrefixExperimentSink() }
        let upstreams = (0..<3).map { _ in transport() }
        async let contained = stream(range: ranges[0], owner: owner, prefix: prefix, sink: sinks[0], transport: upstreams[0])
        async let overlap = stream(range: ranges[1], owner: owner, prefix: prefix, sink: sinks[1], transport: upstreams[1])
        async let boundary = stream(range: ranges[2], owner: owner, prefix: prefix, sink: sinks[2], transport: upstreams[2])
        let (containedResult, overlapResult, boundaryResult) = try await (contained, overlap, boundary)
        let results = [containedResult, overlapResult, boundaryResult]
        XCTAssertEqual(results.map(\.verifiedPrefixBytes), [prefixLength - 11, prefixLength / 2, 0])
        XCTAssertTrue(upstreams[0].requests.isEmpty)
        XCTAssertEqual(upstreams[1].requests.first?.value(forHTTPHeaderField: "Range"), "bytes=\(prefixLength)-\(payload.count - 1)")
        XCTAssertEqual(upstreams[2].requests.first?.value(forHTTPHeaderField: "Range"), "bytes=\(prefixLength)-\(payload.count - 1)")
        for index in ranges.indices { assertResponse(sinks[index], range: ranges[index]) }

        let range = HTTPByteRange(start: 0, endInclusive: Int64(payload.count - 1))
        let sink = PrefixExperimentSink(), upstream = transport(), evidence = PrefixExperimentEvidence()
        let result = try await HLSRemoteRangeStreamer.streamResilient(range: range, from: primary,
            headers: [:], responseHeader: header(for: range), sink: sink, cacheLimit: 0,
            transport: upstream, identityPolicy: policy(owner: owner, evidence: evidence),
            onFirstByteReceived: { _,_,_,_ in evidence.networkFirstBytes.withLock { $0 += 1 } },
            onFirstChunkSent: { _ in evidence.networkFirstChunks.withLock { $0 += 1 } },
            experimentalPrefix: nil)
        XCTAssertEqual(result.verifiedPrefixBytes, 0)
        XCTAssertEqual(evidence.networkFirstBytes.withLock { $0 }, 1)
        XCTAssertEqual(evidence.networkFirstChunks.withLock { $0 }, 1)
        XCTAssertEqual(upstream.requests.first?.value(forHTTPHeaderField: "Range"), "bytes=0-\(payload.count - 1)")
        assertResponse(sink, range: range)
    }

    func testCrossEpochRecoveryAndLaterAllowedResponderAfterFirstTail() async throws {
        let owner = owner(expiry: Date().addingTimeInterval(120))
        let verified = try await proof(owner: owner)
        let prefix = try XCTUnwrap(verified)
        let range = HTTPByteRange(start: 0, endInclusive: Int64(payload.count - 1))
        let payload = payload, etag = etag, primary = primary, received = 4 * 1024
        let epoch = OSAllocatedUnfairLock(initialState: owner.networkGeneration)
        let writes = OSAllocatedUnfairLock(initialState: 0)
        let sink = PrefixExperimentSink(onWrite: {
            if writes.withLock({ $0 += 1; return $0 }) == 2 { epoch.withLock { $0 += 1 } }
        })
        let upstream = PrefixExperimentTransport { _, requested, index in
            let start = Int(requested.start)
            let end = index == 0 ? start + received : Int(requested.endInclusive) + 1
            return .init(etag: etag, total: Int64(payload.count), chunks: [Data(payload[start..<end])],
                responseURL: index == 0 ? nil : primary)
        }
        var life = policy(owner: owner)
        life.currentNetworkGeneration = { epoch.withLock { $0 } }
        let result = try await HLSRemoteRangeStreamer.streamResilient(range: range, from: primary,
            fallbackURLs: [alternate], headers: [:], responseHeader: header(for: range), sink: sink,
            cacheLimit: 0, transport: upstream, identityPolicy: life,
            experimentalPrefix: .init(prefix: prefix, currentOwner: owner, isCurrentOwner: { true }))
        XCTAssertEqual(result.resumedCount, 1)
        XCTAssertEqual(upstream.requests.compactMap(\.url), [primary, alternate])
        XCTAssertEqual(upstream.requests.last?.value(forHTTPHeaderField: "Range"),
            "bytes=\(prefixLength + received)-\(payload.count - 1)")
        XCTAssertEqual(result.responderURL, primary)
        assertResponse(sink, range: range)
    }

    func testLocalExactRejectsBoundThreeRouteRecoveryWithoutExternalCallbacks() async throws {
        let third = URL(string: "https://upos-sz-mirrorcos.bilivideo.com/fixture?sig=three")!
        let owner = owner(expiry: Date().addingTimeInterval(120), urls: [primary, alternate, third])
        let verified = try await proof(owner: owner)
        let prefix = try XCTUnwrap(verified)
        let range = HTTPByteRange(start: 0, endInclusive: Int64(payload.count - 1))
        let payload = payload, etag = etag
        func script() -> PrefixExperimentTransport {
            PrefixExperimentTransport { _, requested, index in
                .init(etag: index < 2 ? "\"wrong\"" : etag, total: Int64(payload.count),
                    chunks: [Data(payload[Int(requested.start)...Int(requested.endInclusive)])])
            }
        }
        let identity = HLSRemoteIdentityPolicy(expectedTotalLength: Int64(payload.count), expectedStrongETag: etag,
            currentNetworkGeneration: { owner.networkGeneration })
        let good = script(), sink = PrefixExperimentSink()
        let result = try await HLSRemoteRangeStreamer.streamResilient(range: range, from: primary,
            fallbackURLs: [alternate, third], headers: [:], responseHeader: header(for: range),
            sink: sink, cacheLimit: 0, transport: good, identityPolicy: identity,
            experimentalPrefix: .init(prefix: prefix, currentOwner: owner, isCurrentOwner: { true }))
        XCTAssertEqual(good.requests.compactMap(\.url), [primary, alternate, third])
        XCTAssertEqual(result.resumedCount, 2)
        assertResponse(sink, range: range)
        let bad = script(), closed = PrefixExperimentSink()
        do {
            _ = try await HLSRemoteRangeStreamer.streamResilient(range: range, from: primary,
                fallbackURLs: [alternate], headers: [:], responseHeader: header(for: range),
                sink: closed, cacheLimit: 0, transport: bad, identityPolicy: identity,
                experimentalPrefix: .init(prefix: prefix, currentOwner: owner, isCurrentOwner: { true }))
            XCTFail("Both candidates rejected; must not wrap to primary")
        } catch HLSRangeStreamError.responseAlreadyStarted {
            XCTAssertEqual(bad.requests.compactMap(\.url), [primary, alternate])
            XCTAssertTrue(closed.closed)
        }
    }

    func testRedirectedHTTPFailureRetainsActualStatusWithoutDeterministicRejection() async throws {
        let owner = owner(expiry: Date().addingTimeInterval(120))
        let verified = try await proof(owner: owner)
        let prefix = try XCTUnwrap(verified)
        let range = HTTPByteRange(start: 0, endInclusive: Int64(payload.count - 1))
        let etag = etag, alternate = alternate, total = Int64(payload.count)
        for status in [503, 412] {
            let upstream = PrefixExperimentTransport { _,_,_ in
                .init(etag: etag, total: total, chunks: [], responseURL: alternate, responseStatus: status)
            }
            let evidence = PrefixExperimentEvidence(), sink = PrefixExperimentSink()
            do {
                _ = try await stream(range: range, owner: owner, prefix: prefix,
                    sink: sink, transport: upstream, evidence: evidence)
                XCTFail("Expected HTTP failure")
            } catch HLSRangeStreamError.responseAlreadyStarted(let error) {
                XCTAssertEqual((error as? HLSBridgeRemoteFailure)?.statusCode, status)
                XCTAssertTrue(evidence.rejected.withLock { $0.isEmpty })
                XCTAssertTrue(sink.closed)
            }
        }
    }

    func testAsyncProofCancellationAndDeadlineCancelStalledTransport() async throws {
        let owner = owner(expiry: Date().addingTimeInterval(120))
        let range = HTTPByteRange(start: 0, endInclusive: Int64(prefixLength - 1))
        let request = HLSRemoteRangeStreamer.makeRangeRequest(url: primary, range: range, headers: [:],
            ifRangeStrongETag: etag, forceIdentityEncoding: true)
        let total = Int64(payload.count), etag = etag
        for cancel in [true, false] {
            let gate = PrefixExperimentGate()
            let upstream = PrefixExperimentTransport { _,_,_ in
                .init(etag: etag, total: total, chunks: [Data([65])], holdBeforeEOF: gate)
            }
            let input = upstream.start(request: request)
            let task = Task {
                try await Prefix.verify(stream: input, request: request, owner: owner,
                    totalLength: total, strongETag: etag, deadlineAt: CACurrentMediaTime() + 0.4,
                    isCurrentOwner: { true }, currentNetworkGeneration: { owner.networkGeneration })
            }
            await gate.waitForArrival()
            if cancel { task.cancel() }
            do {
                let result = try await task.value
                XCTAssertFalse(cancel)
                XCTAssertNil(result, "A deadline is not proof of EOF")
            } catch is CancellationError {
                XCTAssertTrue(cancel)
            } catch { XCTFail("Unexpected async proof error: \(error)") }
            XCTAssertEqual(upstream.cancelCount, 1)
            gate.release()
        }
    }

    func testCancellationAtSameOriginRetryDelayClosesStartedResponseWithoutSecondRequest() async throws {
        let owner = owner(expiry: Date().addingTimeInterval(120))
        let verified = try await proof(owner: owner)
        let prefix = try XCTUnwrap(verified)
        let range = HTTPByteRange(start: 0, endInclusive: Int64(payload.count - 1))
        let payload = payload, etag = etag
        let upstream = PrefixExperimentTransport { _, requested, _ in
            .init(etag: etag, total: Int64(payload.count),
                chunks: [Data(payload[Int(requested.start)..<(Int(requested.start) + 4096)])])
        }
        let signal = PrefixExperimentGate(), sink = PrefixExperimentSink()
        let primary = primary, header = header(for: range), policy = policy(owner: owner)
        let task = Task {
            try await HLSRemoteRangeStreamer.streamResilient(range: range, from: primary,
                headers: [:], responseHeader: header, sink: sink, cacheLimit: 0, transport: upstream,
                identityPolicy: policy, onStartupLegObservation: { leg in
                    if leg.phase == .terminal { signal.arrive() }
                }, experimentalPrefix: .init(prefix: prefix, currentOwner: owner, isCurrentOwner: { true }))
        }
        await signal.waitForArrival()
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled same-origin retry must not open another leg")
        } catch HLSRangeStreamError.responseAlreadyStarted(let error) {
            XCTAssertTrue(error is CancellationError)
            XCTAssertTrue(sink.closed)
            XCTAssertEqual(upstream.requests.count, 1)
        } catch { XCTFail("Must close and classify cancellation after bytes: \(error)") }
    }

    func testSameListenerAudioAdmissionRequiresExactBoundOwnerAndIndependentRepresentation() async throws {
        let audio=try JSONDecoder().decode(DASHStream.self,from:JSONSerialization.data(withJSONObject:[
            "id":30280,"baseUrl":primary.absoluteString,"backupUrl":[alternate.absoluteString],
            "codecs":"mp4a.40.2","bandwidth":192000]))
        let expiry=Date().addingTimeInterval(120)
        let videoScope=owner(expiry:expiry).scope
        let audioScope=MPVStableVideoRangeRelayScope(sessionID:videoScope.sessionID,accountScope:videoScope.accountScope,
            representationID:MPVStableVideoRangeRelay.experimentalAudioRepresentationID(audio),approvedURLs:[primary])
        let scope=PlaybackSourceContextScope(accountScope:try XCTUnwrap(videoScope.accountScope),networkGeneration:3)
        let bound=Prefix.Owner(scope:audioScope,networkGeneration:3,seekGeneration:9,reusableUntil:expiry)
        let result=try await proof(owner:bound,count:1024)
        let prefix=try XCTUnwrap(result)
        func binding(seek:UInt64=9,sourceScope:PlaybackSourceContextScope?=nil,relayScope:MPVStableVideoRangeRelayScope?=nil)
            ->MPVAudioRelayBindingExperiment.Owner {
            .init(attempt:.mobile(10),seekEpoch:seek,mediaBVID:"fixture",cid:44,
                sourceScope:sourceScope ?? scope,relayScope:relayScope ?? audioScope,selectedAudio:audio,reusableUntil:expiry)
        }
        XCTAssertTrue(MPVStableVideoRangeRelay.permitsExperimentalAudioPrefix(prefix,owner:binding(),videoScope:videoScope))
        XCTAssertFalse(MPVStableVideoRangeRelay.permitsExperimentalAudioPrefix(prefix,owner:binding(seek:10),videoScope:videoScope))
        XCTAssertFalse(MPVStableVideoRangeRelay.permitsExperimentalAudioPrefix(prefix,
            owner:binding(sourceScope:.init(accountScope:"other",networkGeneration:3)),videoScope:videoScope))
        XCTAssertFalse(MPVStableVideoRangeRelay.permitsExperimentalAudioPrefix(prefix,
            owner:binding(sourceScope:.init(accountScope:scope.accountScope,networkGeneration:4)),videoScope:videoScope))
        XCTAssertFalse(MPVStableVideoRangeRelay.permitsExperimentalAudioPrefix(prefix,
            owner:binding(relayScope:videoScope),videoScope:videoScope))
        XCTAssertFalse(MPVStableVideoRangeRelay.permitsExperimentalAudioPrefix(prefix,owner:binding(),
            videoScope:owner(session:"foreign",expiry:expiry).scope))
        XCTAssertFalse(MPVStableVideoRangeRelay.permitsExperimentalAudioPrefix(prefix,owner:binding(),
            videoScope:videoScope,now:expiry))
    }

    private func audioProbeAndTail(
        owner: Prefix.Owner, base: PrefixExperimentTransport, epoch: OSAllocatedUnfairLock<UInt64>,
        live: OSAllocatedUnfairLock<Bool>
    ) async throws -> (Prefix,HLSAudioTailHandoffExperiment) {
        let range=HTTPByteRange(start:0,endInclusive:1023)
        let request=HLSRemoteRangeStreamer.makeRangeRequest(url:primary,range:range,headers:[:],forceIdentityEncoding:true)
        let input=base.start(request:request)
        let verified=try await Prefix.verifyInitialAudioProbe(stream:input,request:request,owner:owner,
            deadlineAt:CACurrentMediaTime()+1,isCurrentOwner:{live.withLock{$0}},
            currentNetworkGeneration:{epoch.withLock{$0}})
        let prefix=try XCTUnwrap(verified)
        let prepared=try await HLSAudioTailHandoffExperiment.prepare(prefix:prefix,headers:[:],base:base,
            deadlineAt:CACurrentMediaTime()+1,isCurrentOwner:{live.withLock{$0}},
            currentNetworkGeneration:{epoch.withLock{$0}})
        return (prefix,try XCTUnwrap(prepared))
    }

    func testAcceptedAudioRouteSeekEpochIsMonotonicAndNeverReadmitsStartupPrefix() {
        var lifetime=MPVExperimentalAudioRouteLifetime(seekEpoch:0)
        XCTAssertTrue(lifetime.mayAdmitStartupPrefix)
        XCTAssertFalse(lifetime.advanceSeek(to:1))
        XCTAssertTrue(lifetime.markAccepted())
        XCTAssertFalse(lifetime.markAccepted())
        XCTAssertFalse(lifetime.mayAdmitStartupPrefix)
        XCTAssertFalse(lifetime.advanceSeek(to:0))
        XCTAssertTrue(lifetime.advanceSeek(to:1))
        XCTAssertFalse(lifetime.advanceSeek(to:1))
        XCTAssertFalse(lifetime.advanceSeek(to:0))
        XCTAssertTrue(lifetime.advanceSeek(to:2))
        XCTAssertEqual(lifetime.seekEpoch,2)
        XCTAssertFalse(lifetime.mayAdmitStartupPrefix)
    }

    func testAcceptedColdAudioRequestCancelsUnclaimedTailAndOldSeekCannotOpen() async throws {
        let owner=owner(expiry:Date().addingTimeInterval(120))
        let base=transport(),live=OSAllocatedUnfairLock(initialState:true)
        let epoch=OSAllocatedUnfairLock(initialState:owner.networkGeneration)
        let (_,handoff)=try await audioProbeAndTail(owner:owner,base:base,epoch:epoch,live:live)
        let oldTailRequest=try XCTUnwrap(base.requests.last)
        XCTAssertEqual(base.requests.count,2)
        let seek=OSAllocatedUnfairLock(initialState:UInt64(1))
        let old=MPVExperimentalAudioRequestTransport(tail:handoff,coldOnly:false,
            ownsRequest:{seek.withLock{$0==0}})
        do {
            _=try await old.start(request:oldTailRequest).response()
            XCTFail("Stale seek must not claim prepared transport or start upstream")
        }catch is CancellationError{}
        XCTAssertEqual(base.requests.count,2)
        let current=MPVExperimentalAudioRequestTransport(tail:handoff,coldOnly:true,
            ownsRequest:{seek.withLock{$0==1}})
        let cold=current.start(request:oldTailRequest)
        let headers=try await cold.response()
        XCTAssertEqual(headers.url,oldTailRequest.url)
        XCTAssertEqual(base.requests.count,3) // exact Range still opens strictly cold
        XCTAssertEqual(base.cancelCount,1) // only unused prepared stream retired
        XCTAssertFalse(handoff.hasUnclaimedPreparedStream)
        seek.withLock{$0=2}
        do{
            _=try await current.start(request:oldTailRequest).response()
            XCTFail("An older accepted seek must not start another upstream leg")
        }catch is CancellationError{}
        XCTAssertEqual(base.requests.count,3)
        // A refused later request must not itself cancel the prior body; the
        // relay explicitly retires only its old audio connection IDs on seek.
        _=try await cold.response()
        cold.cancel()
    }

    func testAudioProbeAndEarlyTailHandoffUsesTwoTotalUpstreamOpensNotThree() async throws {
        let owner=owner(expiry:Date().addingTimeInterval(120))
        let base=transport(),live=OSAllocatedUnfairLock(initialState:true),epoch=OSAllocatedUnfairLock(initialState:owner.networkGeneration)
        let (prefix,handoff)=try await audioProbeAndTail(owner:owner,base:base,epoch:epoch,live:live)
        XCTAssertEqual(prefix.byteCount,1024)
        XCTAssertEqual(prefix.strongETag,etag)
        XCTAssertEqual(prefix.totalLength,Int64(payload.count))
        XCTAssertEqual(base.requests.count,2) // already started before native demand
        XCTAssertNil(base.requests.first?.value(forHTTPHeaderField:"If-Range"))
        XCTAssertEqual(base.requests.last?.value(forHTTPHeaderField:"If-Range"),etag)
        XCTAssertEqual(base.cancelCount,0)
        let range=HTTPByteRange(start:0,endInclusive:Int64(payload.count-1))
        let sink=PrefixExperimentSink(),evidence=PrefixExperimentEvidence()
        let result=try await HLSRemoteRangeStreamer.streamResilient(range:range,from:primary,
            headers:[:],responseHeader:header(for:range),sink:sink,cacheLimit:0,transport:handoff,
            identityPolicy:policy(owner:owner,evidence:evidence),
            experimentalPrefix:.init(prefix:prefix,currentOwner:owner,isCurrentOwner:{live.withLock{$0}}))
        XCTAssertEqual(result.verifiedPrefixBytes,1024)
        XCTAssertEqual(base.requests.count,2) // exact request claims its original task
        XCTAssertEqual(evidence.delivered.withLock{$0},[primary])
        assertResponse(sink,range:range)
    }

    func testNewAudioHeadAndTokenAdmissionRejectsStaleEpochWithoutOpeningTransport() async throws {
        let owner=owner(expiry:Date().addingTimeInterval(120))
        let base=transport(),live=OSAllocatedUnfairLock(initialState:true),epoch=OSAllocatedUnfairLock(initialState:owner.networkGeneration)
        let (prefix,handoff)=try await audioProbeAndTail(owner:owner,base:base,epoch:epoch,live:live)
        // These are the same admission predicates before the listener writes a HEAD
        // header or authorizes a fresh token. No extra upstream is opened.
        XCTAssertTrue(MPVStableVideoRangeRelay.permitsNewExperimentalAudioRequest(prefix,
            currentNetworkGeneration:owner.networkGeneration,isCurrentOwner:true))
        let claimed=handoff.start(request:try XCTUnwrap(base.requests.last))
        _=try await claimed.response()
        epoch.withLock{$0 += 1}
        XCTAssertFalse(MPVStableVideoRangeRelay.permitsNewExperimentalAudioRequest(prefix,
            currentNetworkGeneration:epoch.withLock{$0},isCurrentOwner:true))
        XCTAssertFalse(MPVStableVideoRangeRelay.permitsNewExperimentalAudioRequest(prefix,
            currentNetworkGeneration:owner.networkGeneration,isCurrentOwner:true,now:owner.reusableUntil))
        XCTAssertFalse(MPVStableVideoRangeRelay.permitsNewExperimentalAudioRequest(prefix,
            currentNetworkGeneration:owner.networkGeneration,isCurrentOwner:false))
        XCTAssertEqual(base.requests.count,2)
        XCTAssertEqual(base.cancelCount,0) // the accepted body remains owned
        _=try await claimed.response()
        claimed.cancel()
    }

    func testColdNonOverlapAudioRangeRefusesWrongActualResponderBeforeWritingBytes() async throws {
        let owner=owner(expiry:Date().addingTimeInterval(120))
        let payload=payload,etag=etag
        // A different allowed origin, or the same origin with a different
        // signed query, is not the exact pinned responder even if ETag/length match.
        let sameHostDifferentQuery=URL(string:"https://upos-sz-mirrorali.bilivideo.com/fixture?sig=other")!
        for redirected in [alternate,sameHostDifferentQuery] {
            let base=PrefixExperimentTransport{_,range,index in
                .init(etag:etag,total:Int64(payload.count),
                    chunks:[Data(payload[Int(range.start)...Int(range.endInclusive)])],
                    responseURL:index>=2 ? redirected:nil)
            }
            let live=OSAllocatedUnfairLock(initialState:true),epoch=OSAllocatedUnfairLock(initialState:owner.networkGeneration)
            let (prefix,handoff)=try await audioProbeAndTail(owner:owner,base:base,epoch:epoch,live:live)
            // First claim transfers the preopened stream. It must not be cancelled
            // by a separate later cold Range's local origin refusal.
            let claimed=handoff.start(request:try XCTUnwrap(base.requests.last))
            _=try await claimed.response()
            let range=HTTPByteRange(start:2048,endInclusive:3071)
            let sink=PrefixExperimentSink(),evidence=PrefixExperimentEvidence()
            do {
                _=try await HLSRemoteRangeStreamer.streamResilient(range:range,from:primary,
                    headers:[:],responseHeader:header(for:range),sink:sink,cacheLimit:0,transport:handoff,
                    identityPolicy:policy(owner:owner,evidence:evidence),
                    experimentalPrefix:.init(prefix:prefix,currentOwner:owner,isCurrentOwner:{live.withLock{$0}}))
                XCTFail("A cold GET must not accept a different actual responder")
            } catch {
                XCTAssertTrue(sink.bytes.isEmpty)
                XCTAssertTrue(evidence.rejected.withLock{$0.isEmpty}) // local refusal, no CDN rejection
                XCTAssertTrue(evidence.delivered.withLock{$0.isEmpty})
                XCTAssertEqual(evidence.resumes.withLock{$0},0)
                XCTAssertEqual(base.requests.count,3)
                XCTAssertEqual(base.cancelCount,1) // only refused cold leg
            }
            _=try await claimed.response()
            claimed.cancel()
        }
    }

    func testAudioTailClaimSingleUseAndCancelUnusedDoesNotCancelClaimedStream() async throws {
        let owner=owner(expiry:Date().addingTimeInterval(120))
        let base=transport(),live=OSAllocatedUnfairLock(initialState:true),epoch=OSAllocatedUnfairLock(initialState:owner.networkGeneration)
        let (_,handoff)=try await audioProbeAndTail(owner:owner,base:base,epoch:epoch,live:live)
        let first=try XCTUnwrap(base.requests.last)
        XCTAssertTrue(handoff.hasUnclaimedPreparedStream)
        XCTAssertEqual(base.parkedLimits,[HLSAudioTailHandoffExperiment.maximumParkedBytes])
        XCTAssertEqual(base.parkedReleaseCount,0)
        let claimed=handoff.start(request:first)
        XCTAssertFalse(handoff.hasUnclaimedPreparedStream)
        XCTAssertEqual(base.parkedReleaseCount,1)
        XCTAssertEqual(base.requests.count,2)
        handoff.cancelUnused()
        XCTAssertEqual(base.cancelCount,0)
        _ = try await claimed.response()
        let repeated=handoff.start(request:first)
        XCTAssertEqual(base.requests.count,3) // second real GET needs independent stream
        _=try await repeated.response()
        claimed.cancel();repeated.cancel()
        XCTAssertEqual(base.cancelCount,2)
    }

    func testParkedAudioCapRejectionOpensColdOnlyOnActualClaim() async throws {
        let owner=owner(expiry:Date().addingTimeInterval(120))
        let base=transport(),live=OSAllocatedUnfairLock(initialState:true),epoch=OSAllocatedUnfairLock(initialState:owner.networkGeneration)
        base.failParkedRelease=true
        let (_,handoff)=try await audioProbeAndTail(owner:owner,base:base,epoch:epoch,live:live)
        XCTAssertEqual(base.parkedLimits,[128*1024])
        XCTAssertEqual(base.requests.count,2)
        let request=try XCTUnwrap(base.requests.last)
        let claimed=handoff.start(request:request)
        XCTAssertEqual(base.requests.count,3) // bounded parked stream not reused
        XCTAssertEqual(base.cancelCount,1)
        XCTAssertFalse(handoff.hasUnclaimedPreparedStream)
        _=try await claimed.response();claimed.cancel()
    }

    func testExpiredOrInvalidNewAudioRequestAfterClaimNeverStartsUpstream() async throws {
        let owner=owner(expiry:Date().addingTimeInterval(120))
        let base=transport(),live=OSAllocatedUnfairLock(initialState:true),epoch=OSAllocatedUnfairLock(initialState:owner.networkGeneration)
        let (_,handoff)=try await audioProbeAndTail(owner:owner,base:base,epoch:epoch,live:live)
        let request=try XCTUnwrap(base.requests.last)
        let claimed=handoff.start(request:request)
        _=try await claimed.response()
        for mutate: (inout URLRequest)->Void in [
            {$0.allowsCellularAccess.toggle()},
            {$0.allowsExpensiveNetworkAccess.toggle()},
            {$0.allowsConstrainedNetworkAccess.toggle()},
            {$0.assumesHTTP3Capable.toggle()},
            {$0.httpBody=Data([0x41])},
            {$0.httpBodyStream=InputStream(data:Data([0x41]))}
        ] {
            var different=request
            mutate(&different)
            let declined=handoff.start(request:different)
            do{_=try await declined.response();XCTFail("Inexact profile must be refused")}catch is CancellationError{}
        }
        for badRange:String? in [nil,"bytes=bad","bytes=0-","bytes=-1024","bytes=0-0,2-3",
                                 "bytes=00-01","bytes=2-1","bytes=0-\(payload.count)"] {
            var different=request
            different.setValue(badRange,forHTTPHeaderField:"Range")
            let declined=handoff.start(request:different)
            do{_=try await declined.response();XCTFail("Invalid Range must be refused")}catch is CancellationError{}
        }
        let expired=handoff.start(request:request,now:owner.reusableUntil)
        do{_=try await expired.response();XCTFail("Expired declaration cannot open another upstream")}catch is CancellationError{}
        XCTAssertEqual(base.requests.count,2)
        XCTAssertEqual(base.cancelCount,0) // already accepted body remains owned by streamer
        claimed.cancel()
    }

    func testAudioTailPreparationRechecksDeclarationImmediatelyBeforeOpening() async throws {
        let initial=Date(),owner=owner(expiry:initial.addingTimeInterval(120))
        let base=transport(),range=HTTPByteRange(start:0,endInclusive:1023)
        let request=HLSRemoteRangeStreamer.makeRangeRequest(url:primary,range:range,headers:[:],forceIdentityEncoding:true)
        let input=base.start(request:request)
        let verified=try await Prefix.verifyInitialAudioProbe(stream:input,request:request,owner:owner,
            deadlineAt:CACurrentMediaTime()+1,isCurrentOwner:{true},currentNetworkGeneration:{owner.networkGeneration})
        let prefix=try XCTUnwrap(verified)
        let checks=OSAllocatedUnfairLock(initialState:0)
        let result=try await HLSAudioTailHandoffExperiment.prepare(prefix:prefix,headers:[:],base:base,
            deadlineAt:CACurrentMediaTime()+1,isCurrentOwner:{true},currentNetworkGeneration:{owner.networkGeneration},
            admissionDate:{
                checks.withLock{count in
                    count += 1
                    return count==1 ? initial : owner.reusableUntil
                }
            })
        XCTAssertNil(result)
        XCTAssertEqual(checks.withLock{$0},2)
        XCTAssertEqual(base.requests.count,1) // only the original bounded proof
    }

    func testLateAudioAdmissionRevokedBeforeSocketOrAfterHeaderCannotPublishTail() async throws {
        let owner=owner(expiry:Date().addingTimeInterval(120))
        for revokeAt in [2,3] {
            let base=transport(),range=HTTPByteRange(start:0,endInclusive:1023)
            let request=HLSRemoteRangeStreamer.makeRangeRequest(url:primary,range:range,headers:[:],forceIdentityEncoding:true)
            let verified=try await Prefix.verifyInitialAudioProbe(stream:base.start(request:request),request:request,owner:owner,
                deadlineAt:CACurrentMediaTime()+1,isCurrentOwner:{true},currentNetworkGeneration:{owner.networkGeneration})
            let prefix=try XCTUnwrap(verified)
            let checks=OSAllocatedUnfairLock(initialState:0)
            let result=try await HLSAudioTailHandoffExperiment.prepare(prefix:prefix,headers:[:],base:base,
                deadlineAt:CACurrentMediaTime()+1,isCurrentOwner:{true},currentNetworkGeneration:{owner.networkGeneration},
                isCurrentAdmission:{
                    checks.withLock {count in count += 1;return count<revokeAt}
                })
            XCTAssertNil(result)
            XCTAssertEqual(checks.withLock{$0},revokeAt)
            XCTAssertEqual(base.requests.count,revokeAt==2 ? 1:2)
            XCTAssertEqual(base.cancelCount,revokeAt==2 ? 0:1)
        }
    }

    func testUnusedAudioTailResidenceReapsOnlyUnclaimedStream() async throws {
        let owner=owner(expiry:Date().addingTimeInterval(120))
        let base=transport(),live=OSAllocatedUnfairLock(initialState:true),epoch=OSAllocatedUnfairLock(initialState:owner.networkGeneration)
        let (_,handoff)=try await audioProbeAndTail(owner:owner,base:base,epoch:epoch,live:live)
        let request=try XCTUnwrap(base.requests.last)
        handoff.expireUnused(now:.greatestFiniteMagnitude)
        handoff.cancelUnused()
        XCTAssertEqual(base.cancelCount,1)
        let expired=handoff.start(request:request,now:owner.reusableUntil)
        do{_=try await expired.response();XCTFail("Lease gone; expired request must stay fenced")}catch is CancellationError{}
        XCTAssertEqual(base.requests.count,2)
    }

    func testUnmatchedAudioRangeAndEpochChangeCancelUnusedBeforeColdRequest() async throws {
        let owner=owner(expiry:Date().addingTimeInterval(120))
        for changeEpoch in [false,true] {
            let base=transport(),live=OSAllocatedUnfairLock(initialState:true),epoch=OSAllocatedUnfairLock(initialState:owner.networkGeneration)
            let (_,handoff)=try await audioProbeAndTail(owner:owner,base:base,epoch:epoch,live:live)
            var request=try XCTUnwrap(base.requests.last)
            if changeEpoch{epoch.withLock{$0 += 1}}else{request.setValue("bytes=2048-\(payload.count-1)",forHTTPHeaderField:"Range")}
            let cold=handoff.start(request:request)
            XCTAssertEqual(base.requests.count,3)
            XCTAssertEqual(base.cancelCount,1)
            _=try await cold.response()
            cold.cancel()
        }
    }

    func testStaleOrForeignAudioClaimCancelsUnusedWithoutStartingNetwork() async throws {
        let owner=owner(expiry:Date().addingTimeInterval(120))
        for stale in [false,true] {
            let base=transport(),live=OSAllocatedUnfairLock(initialState:true),epoch=OSAllocatedUnfairLock(initialState:owner.networkGeneration)
            let (_,handoff)=try await audioProbeAndTail(owner:owner,base:base,epoch:epoch,live:live)
            var request=try XCTUnwrap(base.requests.last)
            if stale{live.withLock{$0=false}}else{request.url=alternate}
            let refused=handoff.start(request:request)
            do{_=try await refused.response();XCTFail("No old or foreign owner may open another request")}
            catch is CancellationError {}
            XCTAssertEqual(base.requests.count,2)
            XCTAssertEqual(base.cancelCount,1)
        }
    }

    func testCancelledBeforeProofCannotProducePrefix() async {
        let owner = owner(expiry: Date().addingTimeInterval(120))
        let range = HTTPByteRange(start: 0, endInclusive: Int64(prefixLength - 1))
        let request = HLSRemoteRangeStreamer.makeRangeRequest(url: primary, range: range, headers: [:],
            ifRangeStrongETag: etag, forceIdentityEncoding: true)
        let upstream = transport(), stream = upstream.start(request: request)
        let total = Int64(payload.count), etag = etag
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await Prefix.verify(stream: stream, request: request, owner: owner,
                totalLength: total, strongETag: etag, deadlineAt: CACurrentMediaTime() + 1, isCurrentOwner: { true },
                currentNetworkGeneration: { owner.networkGeneration })
        }
        do {
            _ = try await task.value
            XCTFail("Cancelled proof must not be accepted")
        } catch is CancellationError { }
        catch { XCTFail("Expected cancellation, got \(error)") }
    }
}

private final class PrefixExperimentEvidence: @unchecked Sendable {
    let delivered = OSAllocatedUnfairLock(initialState: [URL]())
    let rejected = OSAllocatedUnfairLock(initialState: Set<URL>())
    let resumes = OSAllocatedUnfairLock(initialState: 0)
    let networkFirstBytes = OSAllocatedUnfairLock(initialState: 0)
    let networkFirstChunks = OSAllocatedUnfairLock(initialState: 0)
}

private final class PrefixExperimentSink: HLSRangeOutputSink, @unchecked Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (bytes: Data(), writes: 0, closed: false))
    private let onWrite: (@Sendable () -> Void)?
    init(onWrite: (@Sendable () -> Void)? = nil) { self.onWrite = onWrite }
    func write(_ data: Data) async throws {
        state.withLock { $0.bytes.append(data); $0.writes += 1 }
        onWrite?()
    }
    func close() { state.withLock { $0.closed = true } }
    var bytes: Data { state.withLock { $0.bytes } }
    var writes: Int { state.withLock { $0.writes } }
    var closed: Bool { state.withLock { $0.closed } }
}

private final class PrefixExperimentGate: @unchecked Sendable {
    private let reached = AsyncStream<Void>.makeStream()
    private let resume = AsyncStream<Void>.makeStream()
    func arrive() { reached.continuation.yield(()); reached.continuation.finish() }
    func waitForArrival() async { var iterator = reached.stream.makeAsyncIterator(); _ = await iterator.next() }
    func hold() async { arrive(); var iterator = resume.stream.makeAsyncIterator(); _ = await iterator.next() }
    func release() { resume.continuation.yield(()); resume.continuation.finish() }
}

private final class PrefixExperimentTransport: HLSRemoteRangeTransport, @unchecked Sendable {
    struct Reply: Sendable {
        let etag: String
        let total: Int64
        let chunks: [Data]
        var responseURL: URL? = nil
        var responseStatus = 206
        var contentEncoding = "identity"
        var terminalError: URLError? = nil
        var holdBeforeEOF: PrefixExperimentGate? = nil
    }
    private final class Stream: HLSRemoteRangeTransportStream, @unchecked Sendable {
        let reply: HTTPURLResponse
        let chunks: AsyncThrowingStream<Data, Error>
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        private let continuation: AsyncThrowingStream<Data, Error>.Continuation
        private let producer: Task<Void, Never>
        private let releaseAllowed:Bool
        let wasReleased=OSAllocatedUnfairLock(initialState:false)
        init(reply: HTTPURLResponse, parts: [Data], error: URLError?, holdBeforeEOF: PrefixExperimentGate?,releaseAllowed:Bool=false) {
            self.releaseAllowed=releaseAllowed
            self.reply = reply
            let pair = AsyncThrowingStream<Data, Error>.makeStream()
            self.chunks = pair.stream
            self.continuation = pair.continuation
            self.producer = Task {
                parts.forEach { pair.continuation.yield($0) }
                await holdBeforeEOF?.hold()
                if !Task.isCancelled { pair.continuation.finish(throwing: error) }
            }
        }
        func response() async throws -> URLResponse {
            try Task.checkCancellation()
            if cancelled.withLock({ $0 }) { throw CancellationError() }
            return reply
        }
        func releaseParkedLimit()->Bool {
            guard releaseAllowed,!cancelled.withLock({$0}) else{return false}
            return wasReleased.withLock{v in guard !v else{return false};v=true;return true}
        }
        func cancel() {
            let first = cancelled.withLock { value in
                guard !value else { return false }; value = true; return true
            }
            if first {
                producer.cancel()
                continuation.finish(throwing: CancellationError())
            }
        }
    }
    private let streams = OSAllocatedUnfairLock(initialState: [Stream]())
    var cancelCount: Int { streams.withLock { $0.filter { $0.cancelled.withLock { $0 } }.count } }
    private let stored = OSAllocatedUnfairLock(initialState: [URLRequest]())
    private let parked=OSAllocatedUnfairLock(initialState:[Int]())
    private let releaseFailure=OSAllocatedUnfairLock(initialState:false)
    var parkedLimits:[Int]{parked.withLock{$0}}
    var parkedReleaseCount:Int{streams.withLock{$0.filter{$0.wasReleased.withLock{$0}}.count}}
    var failParkedRelease:Bool{
        get{releaseFailure.withLock{$0}}
        set{releaseFailure.withLock{$0=newValue}}
    }
    private let reply: @Sendable (URLRequest, HTTPByteRange, Int) -> Reply
    init(reply: @escaping @Sendable (URLRequest, HTTPByteRange, Int) -> Reply) { self.reply = reply }
    var requests: [URLRequest] { stored.withLock { $0 } }
    func start(request: URLRequest) -> any HLSRemoteRangeTransportStream{
        makeStream(request:request,releaseAllowed:false)
    }
    func startParked(request:URLRequest,maximumBytes:Int)->(any HLSRemoteRangeTransportStream)?{
        parked.withLock{$0.append(maximumBytes)}
        return makeStream(request:request,releaseAllowed:!failParkedRelease)
    }
    private func makeStream(request:URLRequest,releaseAllowed:Bool)->any HLSRemoteRangeTransportStream{
        let attempt = stored.withLock { rows in rows.append(request); return rows.count - 1 }
        let range = HTTPByteRange(httpHeaderValue: request.value(forHTTPHeaderField: "Range"))!
        let scripted = reply(request, range, attempt)
        let response = HTTPURLResponse(url: scripted.responseURL ?? request.url!,
            statusCode: scripted.responseStatus, httpVersion: "HTTP/1.1", headerFields: [
                "Content-Range": "bytes \(range.start)-\(range.endInclusive)/\(scripted.total)",
                "Content-Length": "\(range.length)", "ETag": scripted.etag, "Content-Encoding": scripted.contentEncoding,
            ])!
        let stream = Stream(reply: response, parts: scripted.chunks, error: scripted.terminalError,
            holdBeforeEOF: scripted.holdBeforeEOF,releaseAllowed:releaseAllowed)
        streams.withLock { $0.append(stream) }
        return stream
    }
}
