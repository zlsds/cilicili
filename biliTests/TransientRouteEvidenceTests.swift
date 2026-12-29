import Foundation
import XCTest
#if os(macOS)
@testable import CiliciliMac
#else
@testable import bili
#endif

final class TransientRouteEvidenceTests: XCTestCase {
    private let first = URL(string: "https://upos-sz-mirrorbd.bilivideo.com/upgcxcode/fixture/audio.m4s")!
    private let second = URL(string: "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/fixture/audio.m4s")!

    private final class CallbackCount: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func increment() { lock.withLock { count += 1 } }
        func value() -> Int { lock.withLock { count } }
    }

    func testVideoTemporaryFailuresSkipOnlyThisAttemptAndRemainEligibleOnNewAttempt() {
        typealias Relay = MPVStableVideoRangeRelay
        for code: URLError.Code in [.cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
                                    .networkConnectionLost, .notConnectedToInternet] {
            let raw = Relay.classifyProbeError(URLError(code), isDeterministicIdentity: false)
            XCTAssertEqual(raw.disposition, .transientUnavailable)
            let wrapped = HLSBridgeRemoteFailure.urlSession(URLError(code), url: first, range: nil)
            XCTAssertEqual(Relay.classifyProbeError(wrapped, isDeterministicIdentity: false).disposition,
                .transientUnavailable)
        }
        for status in [408, 500, 502, 503, 504] {
            let failure = HLSBridgeRemoteFailure.httpStatus(status, url: first, range: nil)
            XCTAssertEqual(Relay.classifyProbeError(failure, isDeterministicIdentity: false).disposition,
                .transientUnavailable)
        }
        let failure = Relay.classifyProbeError(URLError(.cannotConnectToHost), isDeterministicIdentity: false)
        let evidence = Dictionary(uniqueKeysWithValues: [first, second].map { url in
            (url, Relay.RelayStartCandidateEvidence(url: url, disposition: failure.disposition,
                reason: failure.reason, statusCode: failure.statusCode))
        })
        let persistedFailures = Set(evidence.values.filter { $0.disposition == .confirmedUnplayable }.map(\.url))
        XCTAssertTrue(persistedFailures.isEmpty)
        XCTAssertNil(Relay.selectDirectFallbackURL(primaryURL: first, approvedURLs: [first, second],
            evidence: evidence, excludedURLs: persistedFailures, isAutomaticSelection: true, excludeBiliMCDN: true))
        XCTAssertEqual(Relay.selectDirectFallbackURL(primaryURL: first, approvedURLs: [first, second],
            evidence: [first: evidence[first]!], excludedURLs: persistedFailures,
            isAutomaticSelection: true, excludeBiliMCDN: true), second)
        XCTAssertEqual(Relay.selectDirectFallbackURL(primaryURL: first, approvedURLs: [first, second],
            evidence: [:], excludedURLs: persistedFailures, isAutomaticSelection: true, excludeBiliMCDN: true), first)
    }

    func testTemporaryEvidenceDoesNotWeakenHardRouteRejection() {
        typealias Relay = MPVStableVideoRangeRelay
        for status in [401, 403, 404, 410, 429, 451] {
            let failure = HLSBridgeRemoteFailure.httpStatus(status, url: first, range: nil)
            XCTAssertEqual(Relay.classifyProbeError(failure, isDeterministicIdentity: false).disposition,
                .confirmedUnplayable)
            XCTAssertEqual(MPVAudioStartupPrecheck.classify(statusCode: status, count: 0, host: first.host),
                .httpFailure(host: first.host!, statusCode: status))
        }
        let validator = HLSBridgeRemoteFailure.httpStatus(416, url: first, range: nil)
        XCTAssertEqual(Relay.classifyProbeError(validator, isDeterministicIdentity: false).disposition,
            .validatorIncompatible)
        let certificate = URLError(.serverCertificateUntrusted)
        XCTAssertEqual(Relay.classifyProbeError(certificate, isDeterministicIdentity: false).disposition,
            .confirmedUnplayable)
        XCTAssertEqual(Relay.classifyProbeError(HLSBridgeRemoteFailure.urlSession(certificate, url: first, range: nil),
            isDeterministicIdentity: false).disposition, .confirmedUnplayable)
        if case .transportFailure = MPVAudioStartupPrecheck.classify(error: certificate, host: first.host) {} else {
            XCTFail("certificate failure must not become transient")
        }
        XCTAssertEqual(MPVAudioStartupPrecheck.classify(error: URLError(.badURL), host: first.host,
            confirmedRedirectStatus: 302), .httpFailure(host: first.host!, statusCode: 302))
        XCTAssertEqual(MPVAudioStartupPrecheck.classify(error: URLError(.timedOut), host: first.host), .unconfirmed)
        XCTAssertEqual(Relay.classifyProbeError(URLError(.timedOut), isDeterministicIdentity: false).disposition,
            .timedOut)
    }

    func testAllTemporaryAudioRoutesFailCurrentAttemptWithoutConfirmedExhaustionOrHostPenalty() async {
        let callbacks = CallbackCount()
        let a = first, b = second
        let outcome = await MPVAudioStartupPrecheck.run(runnableURLs: [a, b], knownFailedURLs: [],
            budgetSeconds: 1.0, excludeBiliMCDN: true,
            probe: { url in
                if url == a { return MPVAudioStartupPrecheck.classify(error: URLError(.cannotConnectToHost), host: url.host) }
                return MPVAudioStartupPrecheck.classify(statusCode: 503, count: 0, host: url.host)
            }, onTransportFailure: { _, _ in callbacks.increment() })
        XCTAssertEqual(outcome.probedCount, 2)
        XCTAssertTrue(outcome.noUsableAudioThisAttempt)
        XCTAssertFalse(outcome.allConfirmedUnavailable)
        XCTAssertEqual(outcome.transientUnavailableURLs, Set([a, b]))
        XCTAssertTrue(outcome.confirmedFailedURLs.isEmpty)
        XCTAssertTrue(outcome.audioFiles.isEmpty)
        XCTAssertTrue(outcome.fallbackAudio?.isEmpty ?? true)
        XCTAssertEqual(callbacks.value(), 0)
        let receipt = SharedAudioAttemptReceipt(admitted: [a, b], confirmed: outcome.confirmedFailedURLs)
        XCTAssertFalse(receipt.hasExhaustedEligible)

        // Current attempt is over. A new owned, explicitly requested probe can
        // verify the same server-declared address; no host/receipt exclusion remains.
        let next = await MPVAudioStartupPrecheck.run(runnableURLs: [a], knownFailedURLs: [],
            budgetSeconds: 1.0, excludeBiliMCDN: true, probe: { _ in .playable })
        XCTAssertEqual(next.audioFiles, [a.absoluteString])
        XCTAssertFalse(next.noUsableAudioThisAttempt)
    }

    func testMixedTemporaryAndHardAudioFailuresCannotAuthorizeCompatibility() async {
        let a = first, b = second
        let outcome = await MPVAudioStartupPrecheck.run(runnableURLs: [a, b], knownFailedURLs: [],
            budgetSeconds: 1.0, excludeBiliMCDN: true,
            probe: { url in MPVAudioStartupPrecheck.classify(statusCode: url == a ? 403 : 408,
                count: 0, host: url.host) })
        XCTAssertTrue(outcome.noUsableAudioThisAttempt)
        XCTAssertFalse(outcome.allConfirmedUnavailable)
        XCTAssertEqual(outcome.confirmedFailedURLs, Set([a]))
        XCTAssertEqual(outcome.transientUnavailableURLs, Set([b]))
        XCTAssertFalse(SharedAudioAttemptReceipt(admitted: [a, b], confirmed: outcome.confirmedFailedURLs)
            .hasExhaustedEligible)

        let alreadyKnown = await MPVAudioStartupPrecheck.run(runnableURLs: [], knownFailedURLs: [a],
            budgetSeconds: 1.0, excludeBiliMCDN: true, probe: { _ in .unconfirmed })
        XCTAssertTrue(alreadyKnown.allConfirmedUnavailable)
        XCTAssertTrue(alreadyKnown.noUsableAudioThisAttempt)
        XCTAssertEqual(alreadyKnown.probedCount, 0)
        XCTAssertTrue(alreadyKnown.transientUnavailableURLs.isEmpty)
    }

    func testTransientSpeedProbeDoesNotCreateHostHardExclusion() {
        func result(_ code: URLError.Code) -> PlaybackCDNProbeResult {
            .init(preference: .automatic, elapsedMilliseconds: nil, didSucceed: false, errorDescription: nil,
                probeMode: .realPlaybackURL, probedHost: first.host,
                failureKind: PlaybackCDNProbeService.classifyProbeFailureKind(URLError(code)))
        }
        XCTAssertEqual(result(.cannotConnectToHost).failureKind, .transportTransientFailure)
        XCTAssertFalse(result(.cannotConnectToHost).isHostLevelTransportFailure)
        XCTAssertTrue(result(.serverCertificateUntrusted).isHostLevelTransportFailure)
        XCTAssertFalse(result(.timedOut).isHostLevelTransportFailure)
    }
}
